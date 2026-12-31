const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const test=require('node:test');
const assert=require('node:assert/strict');
const html=fs.readFileSync(path.join(__dirname,'../codenotch/ui/notch.html'),'utf8');

test('the working arc keeps turning through a reading, and can be switched off',()=>{
  const cells={}, el=()=>({textContent:'',classList:{toggle(){}},sets:0,set innerHTML(v){this.sets++;this.html=v;},get innerHTML(){return this.html||'';},setAttribute(k,v){this[k]=v;}});
  const parts=Object.fromEntries(['svg.ring','svg.reading','svg.activity','.pct','.glyph','.ringwrap'].map(k=>[k,el()]));
  const cell={setAttribute(){},querySelector:k=>parts[k]}; let state='running';
  const c=vm.createContext({pill:{dataset:{cells:'codex:-'},querySelector:()=>cell},glyphs:{},refreshing:{},weeklyRing:'inside',weeklyRingDashed:false,showActivity:true,showRemaining:false,
    HOLE:'',TRACK:'',INK:'ink',WATCH:'watch',providers:()=>[{id:'codex',base:'codex',glyph:'C',snap:{status:'ok',windows:[1]}}],ringWindow:()=>null,ringPair:()=>[null,null],
    fitNotch(){},workState:()=>state,svgArc:()=>'<arc/>',meteredFraction:u=>u,tone:()=>'',pctText:()=>'',staleOf:()=>false,reportHot(){}});
  const from=html.indexOf('function renderRing(){'), to=html.indexOf('\n}',html.indexOf('reportHot(); // a provider appearing',from))+2;
  vm.runInContext(html.slice(from,to),c);
  const arc=parts['svg.activity'];
  c.renderRing(); assert.equal(arc.class,'activity arc-spin'); const drawn=arc.sets;
  c.renderRing(); c.renderRing(); assert.equal(arc.sets,drawn,'the same arc is not drawn again');
  state='attention'; c.renderRing(); assert.equal(arc.class,'activity arc-pulse');
  c.showActivity=false; c.renderRing(); assert.equal(arc.class,'activity'); assert.equal(arc.html,'');
});
