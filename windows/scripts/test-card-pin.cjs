const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const test=require('node:test');
const assert=require('node:assert/strict');
const html=fs.readFileSync(path.join(__dirname,'../codenotch/ui/notch.html'),'utf8');

function page(over={}){
  const calls=[], shown={on:true}, note=name=>()=>{ calls.push(name); };
  const c=vm.createContext({CARD_ONLY:false,hoverId:'codex',folded:false,dragging:false,esc:s=>s,textCopy:s=>s,
    providers:()=>[{id:'claude'},{id:'codex'}],card:{classList:{contains:()=>shown.on}},
    hideCard:note('hide'),glideCard:note('glide'),renderCard:note('render'),armWatchdog(){},showCard:note('show'),resetCard:null,cardLeaving:false,scheduleFold:note('fold'),...over});
  const from=html.indexOf('let pinned=null;');
  vm.runInContext(html.slice(from,html.indexOf('\n}',html.indexOf('function restCard(){',from))+2)+';this.pin=()=>pinned;',c);
  return {c,calls,shown};
}
test('without a pin the card goes away as it always did',()=>{
  const {c,calls}=page(); c.restCard(); assert.deepEqual(calls,['hide']);
});
test('a pinned card stays, and is what another ring gives way to',()=>{
  const {c,calls}=page(); c.togglePin(); calls.length=0;
  c.restCard(); assert.deepEqual(calls,[],'already there');
  c.hoverId='claude'; c.restCard();
  assert.equal(c.hoverId,'codex'); assert.deepEqual(calls,['glide','render']);
});
test('it comes back after a full-screen app or a carry, not during one',()=>{
  const {c,calls,shown}=page(); c.togglePin(); calls.length=0; shown.on=false;
  c.folded=true; c.restCard(); assert.deepEqual(calls,['hide']);
  c.folded=false; calls.length=0; c.restCard(); assert.deepEqual(calls,['show']);
});
test('a pinned card waits for a reset card, and is caught while it is leaving',()=>{
  const {c,calls}=page(); c.togglePin(); calls.length=0;
  c.resetCard={provider:'codex'}; c.restCard(); assert.deepEqual(calls,['hide']);
  c.resetCard=null; c.cardLeaving=true; calls.length=0; c.restCard(); assert.deepEqual(calls,['show']);
});
test('unpinning lets the notch fold again, and a provider that is gone unpins itself',()=>{
  const {c,calls}=page(); c.togglePin(); c.togglePin(); assert.equal(c.pin(),null); assert.ok(calls.includes('fold'));
  c.togglePin(); c.providers=()=>[{id:'claude'}]; c.restCard(); assert.equal(c.pin(),null);
});
test('Show on hover leaves a pinned notch open, a full-screen app does not',()=>{
  const line=html.split('\n').find(l=>l.startsWith('function foldAllowed()'));
  const allowed=v=>vm.runInNewContext(line+';foldAllowed()',{onHover:true,fullScreen:false,pinned:null,pointerIn:false,dragging:false,menuOpen:false,...v});
  assert.equal(allowed({}),true); assert.equal(allowed({pinned:'codex'}),false); assert.equal(allowed({pinned:'codex',fullScreen:true}),true);
});
