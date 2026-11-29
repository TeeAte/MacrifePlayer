"""Compare all six re-exported blocks with installed originals at the same grid.
Export a 576p comparison set to a temporary directory before running this.
"""
import argparse,gc,json
from pathlib import Path
import numpy as np
import coremltools as ct
p=argparse.ArgumentParser();p.add_argument('original',type=Path);p.add_argument('reexport',type=Path);p.add_argument('report',type=Path);a=p.parse_args()
rng=np.random.default_rng(123);results={}
for name in ['encode','block0','block1','block2','block3','block4']:
 channels=3 if name=='encode' else 15 if name=='block0' else 24
 x=rng.uniform(0,0.25,(1,channels,576,1024)).astype(np.float16)
 inputs={'img' if name=='encode' else 'x':x}
 if name not in ['encode','block0']:inputs['flow']=rng.uniform(-0.2,0.2,(1,4,576,1024)).astype(np.float16)
 old=ct.models.CompiledMLModel(str(a.original/f'{name}.mlmodelc'),compute_units=ct.ComputeUnit.ALL)
 new=ct.models.CompiledMLModel(str(a.reexport/f'{name}.mlmodelc'),compute_units=ct.ComputeUnit.ALL)
 original=old.predict(inputs);reexport=new.predict(inputs);metrics={}
 for output in (['feat'] if name=='encode' else ['flow','mask','feat']):
  ref=original.get(output,original.get('out_'+output,original.get('fd') if output=='flow' else None))
  value=reexport['feat' if name=='encode' else 'out_'+output]
  assert value.shape==ref.shape
  mae=float(np.abs(value.astype(np.float32)-ref.astype(np.float32)).mean())
  assert mae<0.00001,(name,output,mae)
  metrics[output]={'mae':mae,'shape':list(value.shape)}
 results[name]=metrics;print(name,metrics,flush=True)
 del old,new,original,reexport,inputs,x;gc.collect()
a.report.write_text(json.dumps(results,indent=2)+'\n')
print('PASS: re-exported CoreML blocks match original outputs at the same grid')
