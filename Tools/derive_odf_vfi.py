"""Reproduce the pinned ODF-VFI candidate without changing its official script."""
import importlib.util,json
from pathlib import Path
root=Path(__file__).resolve().parents[1]
upstream=root/'ThirdParty/ODF-VFI'
spec=importlib.util.spec_from_file_location('odf_upstream_derivation',upstream/'derive_fourstage_model.py')
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
contract=json.loads((upstream/'production-model.json').read_text())
resources=root/'ThirdParty/RifeMetal/Sources/RifeMetal/Resources'
output=module.derive((resources/'rife-v4.25.rmw').read_bytes(),contract)
(resources/'odf-vfi-fourstage.rmw').write_bytes(output)
print(json.dumps({'bytes':len(output),'sha256':contract['sha256'],'graph':contract['graph_id']}))
