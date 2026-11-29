"""Re-export fixed low grids from the installed RIFE4.26 convolution weights.

Reads the already fused FP16 conv weights from each compiled MIL program;
keeps the exact residual topology and [8,4,2,1,1] scales. No new weights/training.
Requires torch2.7/coremltools9/numpy. Original models are read-only.
"""
import argparse, hashlib, json, re, subprocess
from pathlib import Path
import numpy as np
import torch
from torch import nn
from torch.nn import functional as F
import coremltools as ct
from coremltools.libmilstoragepython import _BlobStorageReader

class Network(nn.Module):
    def __init__(self, folder, name):
        super().__init__()
        self.name=name
        text=(folder/'model.mil').read_text()
        reader=_BlobStorageReader(str(folder/'weights/weight.bin'))
        constants={}
        for m in re.finditer(r'tensor<fp16, \[([^]]+)\]> (\w+) = const\(\).*?offset = uint64\((\d+)\)',text):
            shape=tuple(map(int,m[1].split(',')))
            constants[m[2]]=np.array(reader.read_fp16_data(int(m[3])),copy=True).view(np.float16).reshape(shape).astype(np.float32)
        for m in re.finditer(r'tensor<fp16, \[([^]]+)\]> (\w+) = const\(\).*?val = tensor<fp16, \[[^]]+\]>\(\[([^]]+)\]\)',text):
            shape=tuple(map(int,m[1].split(',')))
            constants[m[2]]=np.array([float.fromhex(v.strip()) for v in m[3].split(',')],dtype=np.float32).reshape(shape)
        layers=[]
        for m in re.finditer(r'= (conv|conv_transpose)\(([^\n]+)\)\[name',text):
            args=m[2];weight=re.search(r'weight = (\w+)',args)[1];bias=re.search(r'bias = (\w+)',args)[1]
            w,b=constants[weight],constants[bias]
            if m[1]=='conv_transpose':layer=nn.ConvTranspose2d(w.shape[0],w.shape[1],4,2,1)
            else:
                stride=2 if (name=='encode' and len(layers)==0) or (name!='encode' and len(layers)<2) else 1
                layer=nn.Conv2d(w.shape[1],w.shape[0],3,stride,1)
            layer.weight.data.copy_(torch.from_numpy(w));layer.bias.data.copy_(torch.from_numpy(b));layers.append(layer)
        assert len(layers)==(4 if name=='encode' else 11),(name,len(layers))
        self.layers=nn.ModuleList(layers)
        self.scale=1 if name=='encode' else [8,4,2,1,1][int(name[-1])]
        self.eval()
        for p in self.parameters():p.requires_grad_(False)
    def forward(self,x,flow=None):
        if self.name=='encode':
            for layer in self.layers[:-1]:x=F.leaky_relu(layer(x),0.2)
            return self.layers[-1](x)
        if self.scale!=1:x=F.interpolate(x,scale_factor=1/self.scale,mode='bilinear',align_corners=False)
        if flow is not None:
            if self.scale!=1:flow=F.interpolate(flow,scale_factor=1/self.scale,mode='bilinear',align_corners=False)/self.scale
            x=torch.cat((x,flow),1)
        x=F.leaky_relu(self.layers[0](x),0.2);x=F.leaky_relu(self.layers[1](x),0.2)
        for layer in self.layers[2:-1]:x=F.leaky_relu(layer(x)+x,0.2)
        x=F.pixel_shuffle(self.layers[-1](x),2)
        if self.scale!=1:x=F.interpolate(x,scale_factor=self.scale,mode='bilinear',align_corners=False)
        return x[:,:4]*self.scale,x[:,4:5],x[:,5:]

def export(net,h,w,path):
    args=(torch.zeros(1,3 if net.name=='encode' else 15 if net.name=='block0' else 24,h,w),)
    if net.name not in ('encode','block0'):args+=(torch.zeros(1,4,h,w),)
    traced=torch.jit.trace(net,args)
    names=['img'] if net.name=='encode' else ['x'] if net.name=='block0' else ['x','flow']
    outs=['feat'] if net.name=='encode' else ['out_flow','out_mask','out_feat']
    model=ct.convert(traced,inputs=[ct.TensorType(name=n,shape=a.shape,dtype=np.float16) for n,a in zip(names,args)],
        outputs=[ct.TensorType(name=n,dtype=np.float16) for n in outs],convert_to='mlprogram',
        compute_precision=ct.precision.FLOAT16,minimum_deployment_target=ct.target.macOS15)
    model.save(str(path));return model

def main():
    p=argparse.ArgumentParser();p.add_argument('--source',type=Path,required=True);p.add_argument('--out',type=Path,required=True)
    p.add_argument('--tiers',nargs='+',type=int,default=[192,256,320,384,480]);p.add_argument('--only',default='all');a=p.parse_args()
    torch.set_num_threads(8);torch.manual_seed(123)
    a.out.mkdir(parents=True,exist_ok=True)
    manifest={'source':str(a.source),'model':'RIFE4.26 FP16','tiers':{}}
    for h in a.tiers:
        w=((h*16//9+63)//64)*64;canvasH=((h+63)//64)*64
        dest=a.out/f'rife_426_fp16_{h}p_blocks';dest.mkdir(exist_ok=True)
        manifest['tiers'][str(h)]={'width':w,'height':canvasH}
        for name in ['encode']+[f'block{i}' for i in range(5)]:
            if a.only!='all' and a.only!=name:continue
            print(f'EXPORT {h}p {w}x{canvasH} {name}',flush=True)
            net=Network(a.source/f'{name}.mlmodelc',name)
            package=dest/f'{name}.mlpackage'
            export(net,canvasH,w,package)
            subprocess.run(['xcrun','coremlcompiler','compile',str(package),str(dest)],check=True)
            import shutil;shutil.rmtree(package)
            print(f'READY {h}p {name}',flush=True)
    (a.out/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
if __name__=='__main__':main()
