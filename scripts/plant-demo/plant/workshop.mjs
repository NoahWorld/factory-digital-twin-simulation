// Native Plant Simulation scene. Reuse the source geometry of the web machines,
// with separate Plant graphic groups for each live station and its workpieces.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { resolve, join } from "node:path";
import { scene,T,tracks } from "../../../../factory-digital-twin-platform/scripts/plant-demo/geometry.mjs";
import { machines } from "../../../../factory-digital-twin-platform/scripts/plant-demo/machines.mjs";
import { deck } from "../../../../factory-digital-twin-platform/scripts/plant-demo/deck.mjs";
import { centers, stations } from "../../../../factory-digital-twin-platform/apps/web/src/plant/line.ts";

const out=resolve(process.argv[2]);
mkdirSync(out,{recursive:true});
const palette={
  ivory:"ccd7df",dark:"253c50",blue:"0867b2",steel:"a5b2be",alloy:"859da9",rubber:"172835",yellow:"ffbe24",
  red:"e54230",black:"0a1a29",jade:"097b68",brass:"dfb55b",glass:"438da7",mint:"50eccc",ice:"75e7ff",
  lamp:"fff3c1",laser:"ed4031",heat:"ef702c",white:"ffffff",floor:"77969b",joint:"607d85",base:"364c60",
  navy:"0d2036",blueprint:"15436c",cobalt:"07548c",shadow:"49646f",rub:"2d4653",mintfloor:"3b887e",
  strip:"ffd460",lane:"477789",frost:"9bd2dd",sky:"5897ae",skyDeep:"36758d",ink:"143449",
  smoke:"486473",trim:"b9d4dd",light:"e8fcff",duct:"8fa3b1",wall:"d2e4ef",reveal:"698592",chalk:"f3f6f1",
};
// Convert only the fixed physical signs to geometry. Live values stay native.
const letters=JSON.parse(readFileSync(join(out,"letters.json"),"utf8"));
function sign(name,mat,x,y,z,w,h,angle=0) {
  const paths=new T.ShapePath();
  let area=0;
  for(const ring of letters[name]) {
    const [first,...rest]=ring;
    paths.moveTo(...first);
    for (const p of rest) paths.lineTo(...p);
    paths.currentPath.closePath();
    const a=T.ShapeUtils.area(paths.currentPath.getPoints());
    if(Math.abs(a)>Math.abs(area)) area=a;
  }
  const g=new T.ShapeGeometry(paths.toShapes(area>0));
  g.center();
  const size=g.boundingBox.getSize(new T.Vector3());
  const scale=Math.min(w/size.x,h/size.y);
  part(g,mat,x,y,z,scale,scale,scale,angle);
  g.dispose();
}
const groups=new Map();
const unit=new T.BoxGeometry();
const round=n=>Number(n.toFixed(5));
function mesh(geometry,material,matrix) {
  let bucket=groups.get(material);
  if (!bucket) groups.set(material,bucket={indices:new Map(),faces:[]});
  const vertex=new T.Vector3();
  const {position}=geometry.attributes;
  const ids=[];
  for(let i=0;i<position.count;i++) {
    const v=vertex.fromBufferAttribute(position,i).applyMatrix4(matrix);
    // Plant uses right-handed Z-up; these WRL imports keep their file axes.
    const key=[round(v.x),round(-v.z),round(v.y)].join(" ");
    if (!bucket.indices.has(key)) bucket.indices.set(key,bucket.indices.size);
    ids.push(bucket.indices.get(key));
  }
  const index=geometry.index?.array;
  for(let i=0;i<(index?.length??ids.length);i+=3) {
    const a=ids[index?index[i]:i], b=ids[index?index[i+1]:i+1], c=ids[index?index[i+2]:i+2];
    if (a!==b && b!==c && a!==c) bucket.faces.push(a+" "+b+" "+c+" -1");
  }
}
function part(g,mat,x,y,z,w,h,d,rx=0,ry=0,rz=0) {
  const m=new T.Matrix4().makeRotationFromEuler(new T.Euler(rx,ry,rz));
  mesh(g,mat,m.scale(new T.Vector3(w,h,d)).setPosition(x,y,z));
}
const box=(...p)=>part(unit,...p);
const drum=new T.CylinderGeometry(.5,.5,1,14);
function rail(mat,x,y,z,width,height,depth,rx,ry,rz) {
  part(drum,mat,x,y,z,width,height,depth,rx,ry,rz);
}
function emit(name) {
  let body="#VRML V2.0 utf8\n# "+name+" / SMT 01 / Plant Simulation\n";
  for (const [id,{indices,faces}] of groups) {
    if (!palette[id]) throw Error("Missing material "+id);
    const rgb=palette[id].match(/../g).map(n=>parseInt(n,16)/255);
    const glow=({light:.68,ice:.43,mint:.28,lamp:.28})[id]??0;
    const spec=["steel","alloy","glass","duct"].includes(id)?.38:.09;
    body+="Shape { appearance Appearance { material Material { diffuseColor "+rgb.map(round).join(" ")+
      " ambientIntensity 0.42 specularColor "+[spec,spec,spec].join(" ")+" shininess 0.31 emissiveColor "+
      rgb.map(c=>round(c*glow)).join(" ")+" transparency "+(id==="glass"?.62:id==="bottle"?.48:0)+" } }\n";
    body+="geometry IndexedFaceSet { solid TRUE creaseAngle 0.44 coord Coordinate { point [\n"+
      [...indices.keys()].join(",\n")+"\n] } coordIndex [\n"+faces.join(",\n")+"\n] } }\n";
  }
  writeFileSync(join(out,name+".wrl"),body,{flag:"wx"});
  groups.clear();
}
function assembly(node,x,y,z) {
  node.position.set(x,y,z);
  node.updateMatrixWorld(true);
  node.traverse(n=>{
    if (!n.isMesh) return;
    // Texture atlases are a web asset. Replace them with small enamel panels.
    let key=n.material.name;
    if (key==="atlas") key=n.parent.name.endsWith("_hmi")?"blueprint":"alloy";
    if (n.parent.userData.tower) key="smoke";
    mesh(n.geometry,key,n.matrixWorld);
  });
}
if (letters.juice) {
  Object.assign(palette,{orange:"fa8517", citrus:"ffb021",leaf:"3cb56e",teal:"007d79",inkBlue:"103744",
    pearl:"e5eeeb",tint:"9fe3df",bottle:"8ac4d3",epoxy:"91aeae",line:"ebf4e9"});
  const {bottlingGraphics}=await import("./bottling-graphics.mjs");
  const layout=bottlingGraphics({T,part,box,rail,sign,emit});
  writeFileSync(join(out,"bottling.json"),JSON.stringify(layout),{flag:"wx"});
  process.exit(0);
}
machines();
deck();
const layout=[];
for (const station of stations) {
  const p=scene.getObjectByName(station.id);
  const beacon=p.getObjectByName(station.id+"_lights");
  assembly(p,0,0,0);
  if (["printer","placer","aoi","spi"].includes(station.id)) {
    const top=station.id==="placer"?2.055:1.942;
    for(let i=-4;i<=4;i++) box("smoke",0,top,i*.061,station.width*.376,.008,.028);
  }
  const hmi=p.getObjectByName(p.name+"_hmi");
  if (hmi) {
    const {x,y,z}=hmi.position, s=hmi.scale.x;
    for(let i=0;i<5;i++) {
      const height=[.04,.08,.059,.127,.103][i]*s;
      box(i<3?"ice":"mint",x+(i-2)*.054*s,y-.012*s+height/2,z+.052*s,.031*s,height,.003);
    }
    box("white",x,y+.151*s,z+.052*s,.27*s,.015*s,.003);
  }
  const tip=new T.Box3().setFromObject(beacon).getCenter(new T.Vector3());
  layout.push({id:station.id,x:round(centers[station.id]),width:station.width,
    beacon:[tip.x,-tip.z,tip.y-.09].map(round)});
  emit(station.id);
}
// Actual Plant material units, not a second animation of the shift.
box("jade",0,0,0,.448,.019,.348);
for(const [x,z] of [[-.12,-.06],[.066,.03],[.15,-.08],[-.13,.09]]) {
  box("black",x,.019,z,.072,.021,.065);
  box("alloy",x,.03,z,.035,.004,.009);
}
for(let i=0;i<14;i++) box("brass",-.195+i*.029,.011,.15,.017,.005,.027);
emit("PCB");
if (letters.loop) {
  const {flexGraphics}=await import("./flex-graphics.mjs");
  const plan=flexGraphics({box,rail,sign,emit,layout});
  writeFileSync(join(out,"flex.json"),JSON.stringify(plan),{flag:"wx"});
  process.exit(0);
}
// Keep the vehicle and its contact shadow out of the static floor. Export the
// same time/position knots as the Web GLB, including the two docking pauses.
const carrier=scene.getObjectByName("AGV");
const path=tracks.find(t=>t.name==="AGV.position");
if (!carrier || !path || path.times.at(-1)!==30) throw Error("Missing 30 s AGV trip");
const route=Array.from(path.times,(t,i)=>({seconds:round(t),x:round(path.values[i*3])}));
writeFileSync(join(out,"agv.json"),JSON.stringify(route),{flag:"wx"});
assembly(carrier,0,0,0);
box("rub",0,-.002,0,1.26,.006,.7);
emit("AGV");
const pair=[-1,1], half=Math.PI/2;
function shadow(x,z,w,d) {
  box("joint",x,.006,z,w+.19,.008,d+.17);
  box("shadow",x,.012,z,w+.085,.006,d+.07);
  box("rub",x,.018,z,w,.005,d);
}
// Raised slab with a recessed edge, light epoxy, ceramic expansion joints and ESD markings.
box("navy",0,-.245,.52,21.22,.42,10.22);
box("alloy",0,-.1,.52,21.37,.14,10.34);
box("floor",0,-.025,.52,21.4,.05,10.36);
for(let i=-10;i<=10;i++) box("joint",i,.001,.52,.012,.002,10.36);
for(let i=-4;i<=5;i++) box("joint",0,.001,i,21.4,.002,.012);
box("joint",0,.003,-4.01,21.11,.004,.67);
box("shadow",0,.007,-4.19,21.11,.005,.394);
box("joint",0,.004,-.047,15.862,.005,1.81);
for(const s of pair) {
  box("blueprint",s*10.625,.005,.52,.055,.006,10.29);
  box("strip",0,.005,s*1.365,16.3,.006,.045);
  box("white",0,.005,s*1.423,16.3,.006,.016);
  box("strip",s*8.132,.005,0,.046,.006,2.72);
  for (let i=0;i<6;i++) box("yellow",s*(7.93-i*.12),.006,-1.194,.05,.008,.23,0,s*.44,0);
}
for(const s of layout) {
  shadow(s.x,.01,s.width-.21,1.1);
  box("blueprint",s.x,.026,1.735,s.width-.053,.03,.515);
  box("ice",s.x,.044,1.957,s.width-.068,.004,.021);
  sign(s.id,"white",s.x,.05,1.717,s.width-.165,.299,-half);
}
// Material transfer aisle with loading bays, direction chevrons and low bump stops.
box("lane",0,.006,2.82,21.02,.008,1.305);
for(const z of [2.22,3.42]) box("strip",0,.014,z,21.03,.005,.032);
for(let i=-10;i<=10;i++) box("trim",i,.019,2.82,.49,.006,.022);
for(const x of [-7.4,-4.2,1.3,4.6,7.55]) {
  for(const o of [0,.225]) for(const s of pair) box("white",x+o,.025,2.82+s*.111,.059,.006,.295,0,s*.59);
}
for(const s of pair) {
  for(const z of [1.5,3.77]) for (const x of [8.46,10.08]) {
    box("navy",x*s,.043,z,.235,.084,.235);
    rail("yellow",x*s,.335,z,.136,.56,.136);
    for(const y of [.22,.41]) rail("rubber",x*s,y,z,.141,.081,.141);
    rail("dark",x*s,.625,z,.153,.038,.153);
  }
  box("mintfloor",9.22*s,.005,-.07,1.78,.006,2.685);
  for(const u of [-1,1]) box("white",s*9.22+u*.82,.012,-.07,.026,.004,2.46);
}
assembly(scene.getObjectByName("FeederCart"),-3.0,.022,-1.85);
shadow(-3,-1.85,.92,.47);
// Clean-room return wall. The operator side is open for inspection.
box("wall",0,1.875,-4.485,21.4,3.75,.205);
for(let i=-10;i<=10;i++) box("reveal",i,1.83,-4.375,.015,3.64,.017);
box("base",0,.105,-4.325,21.36,.21,.13);
box("cobalt",0,.898,-4.351,21.34,.067,.053);
box("alloy",0,3.664,-4.445,21.5,.215,.35);
box("navy",0,3.51,-4.374,21.39,.14,.135);
for(const s of pair) {
  for(const x0 of [2.92,5.9]) {
    const x=s*x0;
    box("smoke",x,1.957,-4.329,2.84,1.824,.152);
    box("trim",x,1.96,-4.244,2.748,1.737,.043);
    // Glazed observation bays and the inner service corridor beyond.
    for(const u of pair) {
      const c=x+u*.673;
      box("skyDeep",c,1.955,-4.218,1.298,1.654,.024);
      box("sky",c,2.17,-4.19,1.281,1.19,.03);
      box("frost",c,2.57,-4.163,1.263,.3,.033);
      for(const k of [-1,0,1]) box("light",c+k*.367,2.61,-4.131,.224,.046,.014);
      box("trim",c,1.55,-4.168,1.286,.057,.043);
      box("ink",c,1.34,-4.169,1.29,.249,.045);
      box("glass",c,1.95,-4.094,1.295,1.633,.018);
    }
    box("white",x,1.045,-4.181,2.942,.122,.316);
  }
  // Interlocked material access doors, inspection glass, rails and indicator.
  const a=8.74*s;
  box("dark",a,1.435,-4.31,2.34,2.87,.188);
  for(const hand of pair) {
    const c=a+hand*.547;
    box("ivory",c,1.36,-4.157,1.069,2.681,.149);
    box("cobalt",c,1.747,-4.073,.717,1.019,.053);
    box("skyDeep",c,1.737,-4.038,.624,.908,.023);
    box("frost",c,2.024,-4.021,.6,.192,.016);
    box("alloy",c,.328,-4.067,1.04,.49,.043);
    box("dark",c-hand*.364,1.025,-4.01,.045,.393,.091);
  }
  box("cobalt",a,2.831,-4.12,2.57,.17,.305);
  box("mint",a,3.031,-4.296,.381,.132,.072);
  sign(s<0?"entry":"exit","white",a,2.835,-3.958,.321,.131);
  box("dark",a+s*1.351,1.354,-4.293,.213,.36,.084);
  box("ice",a+s*1.351,1.394,-4.238,.166,.192,.025);
  // The glazed side returns stop before the end stations.
  box("wall",10.581*s,1.668,-2.936,.144,3.337,3.195);
  box("alloy",10.578*s,3.359,-2.936,.203,.097,3.23);
  box("smoke",10.481*s,1.951,-2.885,.067,1.771,2.465);
  box("sky",10.432*s,1.95,-2.885,.044,1.633,2.302);
  box("alloy",10.376*s,1.95,-2.885,.064,1.692,.054);
  box("blue",10.484*s,.877,-2.936,.066,.089,3.11);
  box("alloy",10.511*s,.169,-2.936,.11,.325,3.13);
  // Return air grilles, wall columns.
  for(const x of [.985,7.374,10.397]) {
    box("white",x*s,1.678,-4.147,.221,3.351,.291);
    box("alloy",x*s,.231,-4.146,.25,.456,.342);
  }
  box("reveal",s*.516,.593,-4.326,.646,.882,.081);
  for(let l=0;l<9;l++) box("trim",s*.516,.236+l*.089,-4.251,.598,.048,.092);
}
// Exhaust header, twin oven risers and cable trays. Keep the ceiling open.
box("duct",0,3.607,-3.607,20.863,.433,.525);
box("trim",0,3.8,-3.58,20.858,.063,.578);
for(let x=-10;x<=10;x+=2) {
  box("alloy",x,3.607,-3.6,.074,.494,.572);
  box("navy",x,3.36,-3.343,.14,.058,.038);
}
for(const z of [-3.056,-2.181]) for(const x of [-8.22,-4.122,0,4.122,8.22]) {
  for(const dir of pair) box("alloy",x+dir*1.57,3.624,z-.293,.04,.047,.882);
  box("white",x,3.521,z,3.71,.117,.213);
  box("light",x,3.476,z+.084,3.58,.063,.082);
}
for(const x of [1.624,3.842]) {
  rail("steel",x,2.668,-.376,.257,1.923,.257);
  rail("alloy",x,3.55,-1.998,.26,3.295,.26,half);
  for(const h of [2.016,3.427,3.617]) rail("dark",x,h,-.376,.281,.071,.281);
  for(const z of [-.581,-2.99]) rail("dark",x,3.55,z,.281,.06,.281,half);
}
for(const x of [-7.54,-5.42,-3.26,-1.14,.98,3.1,5.22,7.42]) {
  box("alloy",x,.398,-1.19,.076,.796,.094);
  box("dark",x,.812,-1.05,.133,.075,.381);
}
box("alloy",0,.829,-1.21,15.241,.174,.178);
for(const [j,m] of ["blue","alloy","yellow"].entries()) rail(m,0,.33+j*.135,-1.181,.052,15.277,.052,0,0,half);
// Paired line-side magazine carts with slotted ESD totes.
for(const s of pair) {
  const x=s*9.16;
  shadow(x,.05,1.096,1.178);
  for(const dx of pair) for (const dz of pair) {
    const c=x+dx*.496,z=.05+dz*.515;
    rail("rubber",c,.134,z,.172,.085,.172,half);
    box("steel",c,.906,z,.054,1.585,.056);
  }
  for(let j=0;j<3;j++) {
    const y=.242+j*.491;
    box("navy",x,y,.05,1.094,.065,1.124);
    box("blue",x,y+.17,.05,.843,.26,.855);
    box("dark",x,y+.311,.05,.9,.036,.895);
    box("white",x,y+.174,.487,.317,.118,.016);
    for(let k=-4;k<=4;k++) box(j===0?"alloy":"jade",x+k*.083,y+.359,.05,.018,.097,.791);
  }
  box("yellow",x,1.688,.565,1.06,.057,.066);
  box("blueprint",x,1.547,.623,1.075,.239,.028);
  sign(s<0?"left":"right","white",x,1.545,.642,.93,.155);
  sign("esd","white",s*9.679,.012,4.89,1.108,.353,-half);
}
// A double-sided suspended identification board in front of the light rails.
box("navy",-1.678,3.335,-1.953,5.906,.943,.166);
box("ice",-1.678,2.896,-1.855,5.901,.045,.027);
box("cobalt",-3.396,3.348,-1.85,2.381,.815,.05);
sign("brand","light",-3.387,3.346,-1.81,2.034,.329);
sign("hall","light",-.483,3.351,-1.846,2.856,.414);
for(const x of [-4.147,.828]) box("steel",x,3.813,-2.762,.04,.036,1.756);
// Sloped operator console. Native SimTalk labels sit just above the surface.
const tilt=45*Math.PI/180;
const panel=(mat,x,t,offset,w,h,d)=>box(mat,x,.605+t*Math.sin(tilt)+offset*Math.cos(tilt),
  5.057-t*Math.cos(tilt)+offset*Math.sin(tilt),w,d,h,tilt);
box("base",0,.157,5.036,17.2,.309,.975);
panel("dark",0,0,0,17.39,1.355,.127);
panel("navy",0,0,.068,17.222,1.252,.018);
panel("ice",0,.606,.088,17.188,.023,.015);
for(const x of [-1.109,1.969,4.148,6.328]) panel("smoke",x,0,.086,.024,1.077,.012);
const onPanel=(id,x,t,w,h)=>sign(id,"light",x,.605+(t+.093)*Math.SQRT1_2,5.057-(t-.093)*Math.SQRT1_2,w,h,-tilt);
for(const [i,id] of ["clock","inlet","work","output"].entries()) onPanel(id,[.412,3.057,5.237,7.405][i],.316,1.49,.253);
for(const s of pair) {
  panel("cobalt",s*8.659,0,.096,.146,1.364,.125);
  for(let i=0;i<3;i++) panel("mint",s*8.437,-.205+i*.196,.092,.04,.08,.014);
}
emit("Workshop");
for (const id of ["recipe","events"]) {
  box("cobalt",0,0,0,1.82,.405,.043);
  sign(id,"white",0,0,.027,1.4,.247);
  emit(id);
}
writeFileSync(join(out,"layout.json"),JSON.stringify(layout),{flag:"wx"});
console.log("Native meshes",layout.length,"stations plus workshop, AGV and PCB");
