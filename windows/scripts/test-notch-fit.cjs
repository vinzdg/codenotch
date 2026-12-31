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
