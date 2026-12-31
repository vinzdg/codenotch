const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const test=require('node:test');
const assert=require('node:assert/strict');
const html=fs.readFileSync(path.join(__dirname,'../codenotch/ui/notch.html'),'utf8');

test('rings shrink only when the screen is too short for them',()=>{
  const c=vm.createContext({}), pill=n=>n*71+(n-1)*14+36+5; // a 44 px ring, 6 and its 21 px figure
  vm.runInContext(html.split('// FIT_START')[1].split('// FIT_END')[0],c);
  assert.equal(c.fitFor(pill(5),650),1,'five always fitted');
  assert.equal(c.fitFor(pill(8),pill(8)+2*94),1,'eight fit a window grown for them');
  const fit=c.fitFor(pill(8),650);
  assert.ok(fit>.6&&fit<1);
  assert.ok((pill(8)-5)*fit+5+2*94<=650.001);
  assert.ok(Math.abs(c.fullLength((pill(8)-5)*fit+5,fit)-pill(8))<1e-6,'and is measured back to full size from there');
  assert.equal(c.fitFor(pill(40),650),.5);
});

test('the handles leave the far end only near its corner, and the arc turns to face the notch',()=>{
  const line=start=>html.split('\n').find(l=>l.startsWith(start));
  const pocket=html.slice(html.indexOf('function pocket(){'),html.indexOf('\n}',html.indexOf('function pocket(){'))+2);
  const c=vm.createContext({notchEdge:'left',handleFlipped:false,edgeIsVertical:()=>c.notchEdge==='left'||c.notchEdge==='right'});
  vm.runInContext([line('const GRIP_DOT='),line('const GRIP_WIDTH='),line('function handlesFlip('),line('const PILL_ENDS='),pocket,'this.ends=PILL_ENDS;'].join('\n'),c);
  for(const z of [.8,1,1.5]){
    const room=(c.ends-38.7)*z; // the least the window leaves past either flare
    assert.equal(c.handlesFlip(room,room+.01,z),false,'mid-screen, a rounding error apart');
    assert.equal(c.handlesFlip(20*z,200*z,z),true,'in the far corner');
    assert.equal(c.handlesFlip(200*z,20*z,z),false,'in the near one');
  }
  // The resting arc is drawn from 0 to 90 degrees and turned by --arc: its middle must point into the notch
  const turn=(edge,flipped)=>{
    const rule=html.split('\n').find(l=>l.includes('{--arc:')&&l.split('{')[0].split(',').some(s=>s.trim()===`${edge==='right'?'':`body[data-edge="${edge}"] `}#orb${flipped?'.flipped':''}`)); // right is the default: the page may never set it
    return Number((rule||line('  .handle{position')).match(/--arc:(\d+)deg/)[1]);
  };
  for(const edge of ['left','right','top','bottom']) for(const flipped of [false,true]){
    c.notchEdge=edge; c.handleFlipped=flipped;
    const [x,y]=c.pocket(), a=(turn(edge,flipped)+45)*Math.PI/180;
    assert.ok(Math.hypot(Math.cos(a)-x,Math.sin(a)-y)<1e-6,`${edge}${flipped?' flipped':''}`);
  }
});
