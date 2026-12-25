import { test } from 'node:test';
import assert from 'node:assert/strict';
import { writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { orderSources } from './orders.mjs';
import { runJob } from './worker.mjs';

const frames = [{id:'f1',path:'.Models.F',name:'F',objects:[{id:'n1',type:'Source'}]}];
const row = {reference:'block-1',quantity:1,line:'L1'};
const sample = {kind:'schedule',path:'.Models.F.Matrix',frameId:'f1',totalRows:1,truncated:false,rows:[row]};

test('negotiate the order sample independently and preserve legacy readers', async () => {
  for (const flag of [true,false,'true',undefined]) {
    for (const modern of [true,false]) {
      let body;
      const api = {
        async source(_,dir) {
          const f = join(dir,'source.spp');
          await writeFile(f,Buffer.alloc(12));
          return f;
        },
        async send(_,action,data) { if (action==='complete') body=data; }
      };
      await runJob({},api,{kind:'import',bytes:12,acceptsOrders:flag},
        async (_cfg,_dir,_src,_signal,_topology,_preview,_labels,orders) => {
          assert.equal(orders,flag===true);
          return modern ? {frames,orderSources:[sample]} : frames;
        }, async (_cfg,_dir,_src,_signal,info) => {
          assert.equal(info,frames);
          return [{id:'f1',hasModel:false}];
        });
      assert.equal(body.frames[0].name,'F');
      if (flag===true) assert.deepEqual(body.orderSources,modern ? [sample] : []);
      else assert.equal(Object.hasOwn(body,'orderSources'),false);
    }
  }
});

test('omit private fields, out-of-scope frames, malformed IDs and quantities', () => {
  assert.deepEqual(orderSources([
    null, {...sample,kind:'arbitrary'}, {...sample,frameId:'f2'}, {...sample,path:'x'.repeat(257)},
    {...sample,columns:['secret'],rows:[
      {...row,reference:' '},{...row,line:'a\u0085b'},{...row,reference:'X'.repeat(65)},
      ...[0,-1,1.2,1e9+1,'2',Infinity].map(quantity=>({...row,quantity})),
      {...row,customerName:'secret'}
    ]}
  ],frames),[sample]);
});

test('bound sample size even if the optional reader ignores limits', () => {
  const source={...sample,rows:Array(110).fill(row),totalRows:110};
  const result=orderSources([source,source,source],frames);
  assert.deepEqual(result.map(s=>[s.rows.length,s.truncated]),[[100,true],[100,true]]);
  assert.equal(orderSources(Array(20).fill(sample),frames).length,16);
  assert.deepEqual(orderSources(undefined,frames),[]);
});
