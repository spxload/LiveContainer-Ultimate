"""Apply the RU edition to the pinned companion sources before clang runs."""
import re,json,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
literal=re.compile(r'@"((?:[^"\\]|\\.)*)"')
fmt=re.compile(r'%(?:%|(?:\d+\$)?[-+#0]*\d*(?:\.\d+)?(?:hh|ll|[hlLztjq])?[@diouxXfFeEgGaAcCsSp])|\\n')
def translate(component):
 base=ROOT/'dist'/(component+'-src')
 mapping=json.loads((ROOT/'scripts/ru'/(component+'.json')).read_text())
 used=set()
 def sub(m):
  key=m[1]
  if key not in mapping:return m[0]
  if component=='mod' and (key in ('汉化','前置','前置需求','前置模组','前置mod','依赖','依赖模组','安装要求','使用要求','必装','必须安装','需要先装','需要安装','需要前置','需装') or m.string[:m.start()].endswith('containsString:')):return m[0]
  t=mapping[key]
  assert fmt.findall(key)==fmt.findall(t) and not re.search(r'[㐀-鿿]|(?<!\\)"',t),(key,t)
  used.add(key)
  return '@"'+t+'"'
 if component=='mod':
  test=base/'Tests/LCModHubTests.m'
  t=test.read_text().replace('containsString:@"转PAK绕过"', 'containsString:@"Нужен PAK"').replace('containsString:@"C#托管"', 'containsString:@"C#"').replace('containsString:@"Switch2"', 'containsString:@"Switch 2"')
  test.write_text(t)
 for p in (base/'Sources').glob('*.[mh]'):
  s=literal.sub(sub,p.read_text())
  if p.name=='LCMHNexusModDetailVC.m':
   for label in ['cell.detailTextLabel','cell.textLabel','c.detailTextLabel','summaryLabel']:
    for lines in [2,3,4]:
     s=s.replace(label+'.numberOfLines = '+str(lines)+';',label+'.numberOfLines = 0;')
  if p.name=='LCMHEntry.m':
   s=s.replace('@" Mod"','@" Моды"').replace('0, 0, 78, 34','0, 0, 92, 40')
  if p.name=='LCMHHostBridge.m':
   s=s.replace('remoteHit.engineBadge.length ?', 'remoteHit.engineBadge.length && [remoteHit.engineBadge rangeOfString:@"[㐀-鿿]" options:NSRegularExpressionSearch].location == NSNotFound ?')
  if p.name=='LCMHHubViewController.m':
   s=s.replace('c.detailTextLabel.numberOfLines = 2;', 'c.detailTextLabel.numberOfLines = 0; c.textLabel.numberOfLines = 0;')
   s=s.replace('@"Установлено", @"Мастерская", @"Настройки"', '@"Моды", @"Каталог", @"Настройки"').replace('@"Nexus", @"GameBanana", @"Steam", @"Прямые", @"Сайты"', '@"Nexus", @"GB", @"Steam", @"Файлы", @"Сайты"')
   s=s.replace('@"Рейтинг", @"Загрузки", @"Новые"', '@"Топ", @"Хиты", @"Новые"').replace('@"🟢 Скрыть несовместимые"','@"Совместимые"').replace('@"Показать все ▾"','@"Все ▾"').replace('«Скрыть несовместимые»','«Совместимые»').replace('«Мастерскую»','«Каталог»').replace('«Прямые»','«Файлы»')
   s=s.replace('self.compatFilterButton.layer.cornerRadius', 'self.compatFilterButton.titleLabel.adjustsFontSizeToFitWidth = YES; self.compatFilterButton.titleLabel.minimumScaleFactor = 0.8;\n    self.compatFilterButton.layer.cornerRadius')
   s=s.replace('UIEdgeInsetsMake(5, 10, 5, 10)','UIEdgeInsetsMake(5, 4, 5, 4)')
  if p.name=='LCATSettingsViewController.m':
   s=s.replace('cell.textLabel.text = title;', 'cell.textLabel.text = title; cell.textLabel.numberOfLines = 0; cell.detailTextLabel.numberOfLines = 0;')
   s=s.replace('CGRectMake(16, 6, 200, 20)','CGRectMake(16, 6, MAX(1, cell.contentView.bounds.size.width - 120), 20)').replace('lbl.text = title;', 'lbl.text = title; lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth; lbl.adjustsFontSizeToFitWidth = YES; lbl.minimumScaleFactor = 0.75;')
  if p.name=='LCQuickSwitcher.m':
   s=s.replace('isZhHans ? zhHans : (isZhHant ? zhHant : en)', '[lang hasPrefix:@"ru"] ? zhHans : (isZhHans ? zhHans : (isZhHant ? zhHant : en))')
   for key in ['tl','sl']:s=s.replace(key+'.text = opt[',key+'.numberOfLines = 0; '+key+'.text = opt[')
   s=s.replace('lbl.numberOfLines = 1;', 'lbl.numberOfLines = 0;').replace('[row.heightAnchor constraintEqualToConstant:44],','[row.heightAnchor constraintGreaterThanOrEqualToConstant:44],\n        [lbl.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:6],')
   s=s.replace('[sizeLbl.centerYAnchor','[sizeLbl.trailingAnchor constraintLessThanOrEqualToAnchor:seg.leadingAnchor constant:-4],\n        [sizeLbl.centerYAnchor')
  p.write_text(s)
 if component=='theme':
  p=base/'assets/KanameRana_Default/manifest.json'
  def walk(v):
   if isinstance(v,dict):return {k:walk(t) for k,t in v.items()}
   if isinstance(v,list):return list(map(walk,v))
   if isinstance(v,str) and v in mapping:used.add(v);return mapping[v]
   return v
  p.write_text(json.dumps(walk(json.loads(p.read_text())),ensure_ascii=False,indent=2))
 print(component,len(used),'replaced, excluded:',set(mapping)-used)
 assert len(used)>={'theme':660,'mod':960,'quick':57}[component]
if __name__=='__main__':
 for name in ('theme','mod','quick'):translate(name)
