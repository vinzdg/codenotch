const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const test=require('node:test');
const assert=require('node:assert/strict');
const at=p=>fs.readFileSync(path.join(__dirname,'../codenotch',p),'utf8');
const html=at('ui/notch.html'), main=at('src/main.rs');
const from=html.indexOf("const QUICK='@quick'"), source=html.slice(from,html.indexOf('function renderQuick(){',from));
function page(state={}){
  const calls=[];
  const c=vm.createContext({onHover:true,showActivity:true,showRemaining:false,weeklyRing:'off',esc:s=>s,textCopy:s=>s,
    invoke:(cmd,args)=>{calls.push([cmd,args]);return Promise.resolve({notch_visible:true,tray_visible:false,notch_on_hover:true});},...state});
  vm.runInContext(source+';this.S=QUICK_SWITCHES;this.C=QUICK_CHOICES;this.quick=quick;',c);
  return {c,calls};
}

test('the card shows what is set now',()=>{
  const {c}=page({onHover:false,weeklyRing:'inside'}), h=c.quickHtml();
  assert.match(h,/data-switch="hover" role="switch" aria-checked="false"/);
  assert.match(h,/data-switch="activity" role="switch" aria-checked="true"/);
  assert.match(h,/data-v="inside" aria-pressed="true"/);
  assert.match(h,/data-v="1" aria-pressed="true"/);
  assert.equal((h.match(/aria-pressed="true"/g)||[]).length,2);
});
test('Show on hover changes nothing else that is saved with it',async()=>{
  const {c,calls}=page();
  await c.S.hover[2](false);
  assert.deepEqual(JSON.parse(JSON.stringify(calls[1])),['set_ui_flags',{notchVisible:true,trayVisible:false,notchOnHover:false}]);
});
test('every command it calls is one the app answers',async()=>{
  const {c,calls}=page();
  for(const s of Object.values(c.S)) await s[2](true);
  for(const s of Object.values(c.C)) await s[3](s[1][0][0]);
  const handlers=main.slice(main.indexOf('generate_handler!['));
  for(const [cmd] of calls) assert.match(handlers,new RegExp('\\b'+cmd+','),cmd);
  assert.ok(calls.length>=7);
});
test('its words are there in every language the card speaks',()=>{
  const words=[...source.matchAll(/'([A-Z][A-Za-z ]+…?)'/g)].map(m=>m[1]);
  assert.ok(words.length>=14);
  const table=html.slice(html.indexOf('const TEXT={'),html.indexOf('const UI={'));
  const t=vm.runInNewContext(table.slice(0,table.indexOf('\n};')+3).replace('const TEXT=','(')
    .replace(/;\s*$/,')'));
  for(const lang of Object.keys(t).filter(l=>l!=='en')) for(const w of [...words,'Pin card','Unpin','Today','7 days','30 days','Estimated at API prices'])
    assert.ok(t[lang][w],`${lang}: ${w}`);
});
