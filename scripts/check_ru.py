from pathlib import Path
from ru_companions import validate, _read, SD, SS
import re,json
root=Path(__file__).resolve().parents[1]
def check():
 data=json.loads((root/'LiveContainer/Resources/Localizable.xcstrings').read_text())['strings']
 for k,entry in data.items():
  ru=json.dumps(entry['localizations']['ru'],ensure_ascii=False)
  assert not re.search('[㐀-鿿]',ru),k
  assert ru or not k,k
 for d in (SS,SD):
  items=_read(d/'Localizable.strings')
  assert not any(re.search('[㐀-鿿]',v) for v in items.values())
  print(d.parent.name,len(items))
 print('LiveContainer',len(data),'Interface Builder',len(validate()))
 for c in ('mod','theme','quick'):
  files=list((root/'dist'/(c+'-src')/'Sources').glob('*.[mh]'))
  assert files
  for p in files:
   for n,l in enumerate(p.read_text().splitlines(),1):
    if l.strip().startswith('//') or 'containsString:' in l or '我的应用' in l or '㐀-鿿' in l: continue
    if p.name=='LCMHNexusClient.m' and any(k in l for k in ['@"汉化"','@"前置"']):continue
    if re.search(r'@"(?:[^"\\]|\\.)*[㐀-鿿]',l.split(' //')[0]):print('Review:',p.name,n)
if __name__=='__main__': check()
