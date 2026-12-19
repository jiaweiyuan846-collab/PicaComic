"""Build an exclusive, CRC-checked Windows zip from a self-contained publish directory."""
import hashlib
import json
import sys
import zipfile
from pathlib import Path

here = Path(__file__).resolve().parent
publish, notices, target = map(Path, sys.argv[1:])
assets = {}
for src in publish.rglob('*'):
    if src.is_file() and src.suffix not in ('.pdb', '.lib') and src.name not in ('DirectML.Debug.dll','createdump.exe'):
        assets[src.relative_to(publish).as_posix()] = src
for name in ['PicaHD.exe','DirectML.dll','onnxruntime.dll','anime2.onnx','QRCoder.dll','coreclr.dll']:
    if name not in assets:
        raise FileNotFoundError(name)
for name, expected in {
    'QRCoder.txt':'22e4c25e35c416b15f655a62378d964597c15c6c27fe2ff123444491eec0649b',
    'Real-ESRGAN-ncnn-vulkan.txt':'5abb941454de437b0e90d78dcb72e3688f74e14bcd4e24393273cb5cd0e9c937',
    'Real-ESRGAN.txt':'4a699ec4863d96a91fc265948a0c90033f7e8735d515524dcf3444736406e0c2'
}.items():
    src = notices/name
    if hashlib.sha256(src.read_bytes()).hexdigest()!=expected:
        raise ValueError(name)
    assets['licenses/'+name]=src
lock = json.loads((here/'packages.lock.json').read_text('utf-8-sig'))['dependencies']['net8.0-windows7.0']
packages = {name.lower():info['resolved'] for name,info in lock.items()}
packages.update({'microsoft.netcore.app.runtime.win-x64':'8.0.34','microsoft.windowsdesktop.app.runtime.win-x64':'8.0.34'})
for name,version in packages.items():
    if name=='qrcoder':
        continue
    folder = Path.home()/'.nuget/packages'/name/version
    files=[p for p in folder.iterdir() if p.name.lower().startswith(('license','third','privacy'))]
    if not files:
        raise FileNotFoundError(folder)
    for p in files:
        assets[f'licenses/{name}-{version}/{p.name}']=p
assets['使用指南.txt']=here.parent/'doc/lan-hd.md'
assets['来源与构建.txt']=here/'README.md'
assets['packages.lock.json']=here/'packages.lock.json'
with zipfile.ZipFile(target,'x',zipfile.ZIP_DEFLATED,compresslevel=6) as z:
    manifest=[]
    for name,src in sorted(assets.items()):
        data=src.read_bytes()
        z.writestr('PicaHD/'+name,data)
        manifest.append(hashlib.sha256(data).hexdigest()+'  '+name)
    z.writestr('PicaHD/SHA256SUMS.txt','\n'.join(manifest)+'\n')
with zipfile.ZipFile(target) as z:
    if z.testzip() is not None:
        raise ValueError('ZIP CRC failed')
    for row in manifest:
        digest,name=row.split('  ',1)
        if hashlib.sha256(z.read('PicaHD/'+name)).hexdigest()!=digest:
            raise ValueError(name)
print(target, len(assets),target.stat().st_size,hashlib.sha256(target.read_bytes()).hexdigest())
