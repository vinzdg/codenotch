const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const test=require('node:test');
const assert=require('node:assert/strict');
const html=fs.readFileSync(path.join(__dirname,'../codenotch/ui/notch.html'),'utf8');
function page(locale='en-US'){
  const from=html.indexOf('const COST_DAYS='), c=vm.createContext({CARD_ONLY:false,ui:()=>({locale}),esc:s=>s,textCopy:s=>s});
  vm.runInContext(html.slice(from,html.indexOf('\n}',html.indexOf('function costsHtml',from))+2),c);
  return c;
}
const days=(...usd)=>Array.from({length:30},(_,i)=>({usd:usd[i]||0,tokens:1}));
const sums=h=>[...h.matchAll(/<b>([^<]*)<\/b>/g)].map(m=>m[1]);

test('the card adds up today, a week and a month, and marks them as estimates',()=>{
  const c=page(), h=c.costsHtml({days:days(4.2,1,1,0,0,0,0,10),unpriced:false});
  assert.deepEqual(sums(h),['~$4.20','~$6.20','~$16.20']);
  assert.doesNotMatch(h,/no price/);
  assert.match(c.costsHtml({days:days(1),unpriced:true}),/no price/);
});
test('today is the last bar, and the dearest day fills the height',()=>{
  const bars=[...page().costsHtml({days:days(5,10),unpriced:false}).matchAll(/height:([\d.]+)%/g)].map(m=>+m[1]);
  assert.equal(bars.length,14);
  assert.deepEqual(bars.slice(-3),[0,100,50]);
});
test('sums from a hundred up lose their cents, in the language of the card',()=>{
  assert.equal(page().money(1234.5),'~$1,235');
  assert.match(page('es').money(4.2),/4,20/);
});
test('nothing is drawn without figures',()=>{
  const c=page();
  for(const v of [null,undefined,{},{days:[]}]) assert.equal(c.costsHtml(v),'');
});
