import {test} from 'node:test';
import assert from 'node:assert/strict';
import {attachMovers,inFrame,plantQuaternion} from './mover.mjs';

const zero=[0,0,0,1];
test('compose the captured host transform in Plant space once',()=>{
  assert.deepEqual(inFrame([.5,0,1],zero,[1,2,3],[90,0,0,1],[2,1,1]),[1,3,4,0,0,.7071068,.7071068]);
  assert.throws(()=>plantQuaternion([5,0,0,0]));
});
const row=';1|private-identity|Worker|[1,2,3]|[0,0,0,1]|[10,10,10]|[0,0,0,1]|[1,1,1]';
function load(motion,budget) {
  const track={id:1,points:[[0,3,'f2','n1'],[4,7,'f2','n1']]};
  const samples={sites:[{frameId:'f2',objectId:'n1'}],motion};
  attachMovers(new Map([['private-identity',track]]),samples,7,1,budget);
  return track;
}
test('only validated poses attach to the corresponding anonymous track',()=>{
  const budget={remaining:2};
  const track=load(['0'+row,'4'+row],budget);
  assert.equal(track.mover.kind,'worker');
  assert.equal(track.mover.poses.length,2);
  assert.equal(budget.remaining,0);
  assert.ok(!JSON.stringify(track).includes('private-identity'));
  assert.equal(load(['0'+row.replace('Worker','Transporter')]).mover.kind,'transporter');
  for(const rows of [['3'+row],['7'+row],['1'+row,'1'+row],['1'+row.replace('1,2,3','1,2,3,4')],['0'+row.replace('private-identity','unknown')]]){
    assert.equal(load(rows).mover,undefined);
  }
  assert.equal(load(['1'+row],budget).mover,undefined);
});
