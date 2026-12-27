const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const test=require('node:test');
const assert=require('node:assert/strict');
const html=fs.readFileSync(path.join(__dirname,'../codenotch/ui/notch.html'),'utf8');
function section(name){
  const parts=html.split(`// ${name}_START`);
  assert.equal(parts.length,2,name);
  return parts[1].split(`// ${name}_END`)[0];
}
function page(name,extra='',globals={}){
  const c=vm.createContext({...globals});
  vm.runInContext(section(name)+extra,c);
  return c;
}
const FRAME=1/60;
const card={reach:246,a:100,b:270}, still=()=>({reach:0,a:0,b:0});
function move(c,s,to,closing,frames,seen){
  const v=still();
  for(let i=1;i<=frames;i++){
    c.flowStep(s,v,to,FRAME,closing);
    if(seen) seen(s);
    if(c.flowSettled(s,v,to)) return i;
  }
  return Infinity;
}

test('the card swells out of the pill at its ring and comes to rest where the card is',()=>{
  const c=page('FLOW'), s=c.flowHome(160);
  assert.equal(s.reach,0,'nothing out yet');
  assert.ok(s.a<160&&s.b>160);
  const frames=move(c,s,card,false,90,s=>assert.ok(s.reach<card.reach+8,'the window has little room past the card for a spring to overshoot into'));
  assert.ok(frames<=48,`took ${frames} frames`);
  for(const k in card) assert.ok(Math.abs(s[k]-card[k])<.5,k);
});

test('it goes back quicker than it came and never past the pill',()=>{
  const c=page('FLOW'), out=move(c,c.flowHome(160),card,false,90), s={...card};
  const back=move(c,s,c.flowHome(160),true,90,s=>assert.ok(s.reach>-.5));
  assert.ok(back<out,`${back} against ${out}`);
});

test('turning round halfway carries on from there',()=>{
  const c=page('FLOW'), s=c.flowHome(160), v=still();
  let last=s.reach;
  for(let i=0;i<40;i++){
    const open=i<8||i>=14;
    c.flowStep(s,v,open?card:c.flowHome(160),FRAME,!open);
    assert.ok(Math.abs(s.reach-last)<60,`no jump at frame ${i}`);
    last=s.reach;
  }
});

test('along the pill the end that leads goes first, whichever way it is going',()=>{
  const c=page('FLOW');
  for(const by of [90,-90]){
    const s={...card}, v=still(), to={...card,a:card.a+by,b:card.b+by};
    for(let i=0;i<5;i++) c.flowStep(s,v,to,FRAME,false);
    const moved={a:Math.abs(s.a-card.a),b:Math.abs(s.b-card.b)};
    assert.ok(by>0?moved.b>moved.a:moved.a>moved.b,`${by}: ${JSON.stringify(moved)}`);
  }
});

test('a dropped frame cannot blow the springs up',()=>{
  const c=page('FLOW'), s=c.flowHome(160), v=still();
  for(let i=0;i<60;i++) c.flowStep(s,v,card,.034,false);
  for(const k in card) assert.ok(Math.abs(s[k]-card[k])<.5,k);
});

// The points an outline passes through or is pulled towards, and where each command ends
function trace(d){
  const pts=[], ends=[]; let x=0,y=0;
  for(const [,cmd,args] of d.matchAll(/([MHVQCA])([^MHVQCA]*)/g)){
    const n=args.trim().split(/[ ,]+/).map(Number);
    assert.ok(n.every(Number.isFinite),d);
    if(cmd==='H') x=n[0]; else if(cmd==='V') y=n[0]; else { x=n.at(-2); y=n.at(-1); }
    if(cmd==='Q'||cmd==='C') for(let i=0;i<n.length;i+=2) pts.push([n[i],n[i+1]]);
    pts.push([x,y]); ends.push([x,y]);
  }
  return {pts,ends};
}
const W=70, H=271, F=38.7, OPEN={w:W,h:H,r:20,f:F};

test('without a card the outline is the pill, as it was drawn before there was one to join',()=>{
  const c=page('MORPH','',{notchEdge:'right'});
  assert.equal(c.notchOutline(W,0,OPEN,null).replace(/\s+/g,' '),
    `M70 0 A38.7 38.7 0 0 1 ${W-F} 38.7 H20 Q0 38.7 0 58.7 V${F+H-20} Q0 ${F+H} 20 ${F+H} H${W-F} A38.7 38.7 0 0 1 70 ${H+2*F}`);
  assert.equal(c.notchOutline(W,0,OPEN,{reach:0,a:80,b:108}),c.notchOutline(W,0,OPEN,null),'nor with one that is not out yet');
});

test('the card is one shape with the pill, wherever along it the card is',()=>{
  const c=page('MORPH','',{notchEdge:'right'});
  for(const [a,b] of [[F,F+170],[F+50,F+220],[F+H-170,F+H],[F+8,F+200],[F-30,F+H+30],[F-5,F+H+60]]){
    const {pts,ends}=trace(c.notchOutline(W,0,OPEN,{reach:246,a,b}));
    const xs=pts.map(p=>p[0]), ys=pts.map(p=>p[1]);
    assert.equal(Math.min(...xs),-246); assert.ok(Math.max(...xs)<=W);
    assert.ok(Math.min(...ys)>=Math.min(0,a)-1e-9&&Math.max(...ys)<=Math.max(H+2*F,b)+1e-9);
    // Down the outline from the screen edge and back to it: the far side is walked once, top to bottom
    const far=ends.filter(p=>p[0]===-246).map(p=>p[1]);
    assert.ok(far.length===2&&far[0]<far[1],`${a}..${b}: ${far}`);
  }
});

test('a card level with the end of the pill carries its edge straight on',()=>{
  const c=page('MORPH','',{notchEdge:'right'});
  const {pts}=trace(c.notchOutline(W,0,OPEN,{reach:246,a:F,b:F+170}));
  const upto=pts.slice(2,pts.findIndex(p=>p[0]===-246));
  assert.ok(upto.length>2&&upto.every(p=>p[1]===F),'no corner and no step between the two');
});

test('the smallest swelling has corners that fit it',()=>{
  const c=page('MORPH','',{notchEdge:'right'});
  for(let reach=.5;reach<60;reach+=1.7){
    const {pts}=trace(c.notchOutline(W,0,OPEN,{reach,a:F+30,b:F+58}));
    const xs=pts.map(p=>p[0]), ys=pts.slice(3,-3).map(p=>p[1]);
    assert.ok(Math.min(...xs)>=-reach-1e-9);
    assert.ok(ys.every(y=>y>=F-1e-9&&y<=F+H+1e-9));
  }
});

test('the card keeps to the pill, levels with an end it is near, and covers a pill shorter than it',()=>{
  const c=vm.createContext({});
  vm.runInContext(html.slice(html.indexOf('const LEVEL='),html.indexOf('function placeCard(){')),c);
  assert.equal(c.alongPill(200,100,100,400),150,'centred on its ring');
  assert.equal(c.alongPill(120,100,100,400),100); assert.equal(c.alongPill(390,100,100,400),300);
  assert.equal(c.alongPill(160,100,100,400),100,'ten short of level is level');
  const at=c.alongPill(150,200,100,209);
  assert.ok(at<=100&&at+200>=209);
});

test('the outline is the resting pill folded and the whole notch open',()=>{
  const c=page('MORPH',';function at(d,l){morph=d===null?null:{deep:d,long:l};}function rest(o){outline=o;}',{notchEdge:'right'});
  const [W,H,R,F]=[70,271,20,38.7];
  const shape=()=>({...c.pillShape(W,H,R,F,1)});
  c.at(null); assert.deepEqual(shape(),{w:W,h:H,r:R,f:F});
  c.rest(0); assert.deepEqual(shape(),{w:10,h:79,r:6,f:0},'and stays that while it fades under #rest');
  c.at(0,0); assert.deepEqual(shape(),{w:10,h:79,r:6,f:0});
  for(let t=0;t<=1.05;t+=.05){ c.at(t,t*.8); const s=shape(); assert.ok(s.r+s.f<=s.w+1e-9&&s.f>=0,`the flare and the corner fit in the depth at ${t}`); }
});

test('the outline opens and folds within half a second and never passes the resting pill',()=>{
  const c=page('MORPH','',{notchEdge:'right'});
  for(const to of [1,0]){
    const m={deep:1-to,long:1-to,vdeep:0,vlong:0};
    let frames=0;
    while(!c.morphStep(m,to,FRAME)&&frames<99){ frames++; if(!to) assert.ok(m.deep>-.001&&m.long>-.001); else assert.ok(m.deep<1.03); }
    assert.ok(frames<=36,`${to?'open':'fold'} took ${frames} frames`);
  }
});

test('the clip follows the outline on every edge',()=>{
  const want={right:'inset(5.00px 0 5.00px 3.00px round 6.00px 0 0 6.00px)',left:'inset(5.00px 3.00px 5.00px 0 round 0 6.00px 6.00px 0)',
    top:'inset(0 5.00px 3.00px 5.00px round 0 0 6.00px 6.00px)',bottom:'inset(3.00px 5.00px 0 5.00px round 6.00px 6.00px 0 0)'};
  for(const [notchEdge,clip] of Object.entries(want)) assert.equal(page('MORPH','',{notchEdge}).pillClip(3,5,6),clip,notchEdge);
});

test('nothing moves under Reduce Motion, and the taskbar card has no part in it',()=>{
  assert.match(html,/function aimFlow\(\)\{\s*if\(CARD_ONLY\|\|/);
  assert.match(html,/if\(stillCard\.matches\)\{ joint=next\.to; paintPillContour\(\); return; \}/);
  assert.match(html,/function startMorph\(open\)\{\s*outline=open\?1:0;\s*if\(matchMedia\('\(prefers-reduced-motion: reduce\)'\)\.matches\) return;/);
});

test('the working arc keeps turning through a reading, and can be switched off',()=>{
  const cells={}, el=()=>({textContent:'',classList:{toggle(){}},sets:0,set innerHTML(v){this.sets++;this.html=v;},get innerHTML(){return this.html||'';},setAttribute(k,v){this[k]=v;}});
  const parts=Object.fromEntries(['svg.ring','svg.reading','svg.activity','.pct','.glyph','.ringwrap'].map(k=>[k,el()]));
  const cell={querySelector:k=>parts[k]}; let state='running';
  const c=vm.createContext({pill:{dataset:{cells:'codex:-'},querySelector:()=>cell},glyphs:{},refreshing:{},weeklyRing:'inside',weeklyRingDashed:false,showActivity:true,showRemaining:false,
    HOLE:'',TRACK:'',INK:'ink',WATCH:'watch',providers:()=>[{id:'codex',base:'codex',glyph:'C',snap:{status:'ok',windows:[1]}}],ringWindow:()=>null,headlineOf:()=>null,weeklyOf:()=>null,
    workState:()=>state,svgArc:()=>'<arc/>',meteredFraction:u=>u,tone:()=>'',pctText:()=>'',staleOf:()=>false,reportHot(){}});
  const from=html.indexOf('function renderRing(){'), to=html.indexOf('\n}',html.indexOf('reportHot(); // a provider appearing',from))+2;
  vm.runInContext(html.slice(from,to),c);
  const arc=parts['svg.activity'];
  c.renderRing(); assert.equal(arc.class,'activity arc-spin'); const drawn=arc.sets;
  c.renderRing(); c.renderRing(); assert.equal(arc.sets,drawn,'the same arc is not drawn again');
  state='attention'; c.renderRing(); assert.equal(arc.class,'activity arc-pulse');
  c.showActivity=false; c.renderRing(); assert.equal(arc.class,'activity'); assert.equal(arc.html,'');
});

test('rings shrink only when the screen is too short for them',()=>{
  const c=page('FIT'), pill=n=>n*71+(n-1)*14+36+5; // a 44 px ring, 6 and its 21 px figure
  assert.equal(c.fitFor(pill(5),650),1,'five always fitted');
  assert.equal(c.fitFor(pill(8),pill(8)+2*94),1,'eight fit a window grown for them');
  const fit=c.fitFor(pill(8),650);
  assert.ok(fit>.6&&fit<1);
  assert.ok((pill(8)-5)*fit+5+2*94<=650.001);
  assert.ok(Math.abs(c.fullLength((pill(8)-5)*fit+5,fit)-pill(8))<1e-6,'and is measured back to full size from there');
  assert.equal(c.fitFor(pill(40),650),.5);
});
