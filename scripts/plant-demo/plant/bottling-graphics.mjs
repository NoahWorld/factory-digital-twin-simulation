// Local Y is height, +Z is operator side. The WRL writer converts to Plant axes.
// All eight devices keep their native controls. Connecting rails are scenery.
export function bottlingGraphics({T,part,box,rail,sign,emit}){
  const half=Math.PI/2, sides=[-1,1];
  const cells=["EmptyBottles","Rinse","QueueFIFO","Filler","Capper","Labeler","Coder","Dispatch"]
    .map((id,i)=>({id,x:2.1+4.4*(i<4?i:7-i),z:i<4?2.8:8.1}));
  const cyl=(m,x,y,z,d,h)=>rail(m,x,y,z,d,h,d);
  const cone=new T.CylinderGeometry(.18,.5,1,18);
  function bottle(x,y,z,full=false){
    cyl("bottle",x,y+.151,z,.184,.302);
    part(cone,"bottle",x,y+.342,z,.184,.08,.184);
    cyl("bottle",x,y+.412,z,.067,.069);
    cyl("tint",x,y+.445,z,.085,.015);
    if(full){
      cyl("citrus",x,y+.156,z,.17,.292);
      cyl("orange",x,y+.463,z,.081,.049);
      cyl("pearl",x,y+.152,z,.189,.14);
      cyl("leaf",x,y+.102,z,.191,.029);
    }
  }
  bottle(0,0,0);emit("Bottle");
  function feet(x,z){
    cyl("rubber",x,.044,z,.155,.088);
    cyl("alloy",x,.15,z,.068,.18);
  }
  function panel(x,y,z){
    box("dark",x,y,z,.49,.38,.10);
    box("blueprint",x,y+.03,z+.054,.425,.245,.014);
    for(let i=0;i<5;i++){
      const h=[.04,.09,.067,.147,.118][i];
      box(i<3?"ice":"mint",x-.14+i*.068,y-.046+h/2,z+.064,.042,h,.008);
    }
    for(let i=0;i<3;i++)rail(["red","mint","yellow"][i],x-.165+.088*i,y-.128,z+.06,.051,.034,.051,half,0,0);
  }
  function cabinet(w,d,guard=false){
    for(const a of sides)for(const b of sides)feet(a*(w/2-.13),b*(d/2-.13));
    box("dark",0,.23,0,w-.07,.13,d-.07);
    box("teal",0,.573,0,w,.64,d);
    for(const s of sides){
      box("pearl",s*w*.244,.575,d/2+.011,w*.473,.53,.034);
      box("alloy",s*.097,.67,d/2+.047,.031,.15,.043);
      for(let i=0;i<4;i++)box("rub",s*w*.34,.39+.035*i,d/2+.031,w*.166,.013,.009);
    }
    box("steel",0,.92,0,w+.08,.12,d+.045);
    box("orange",0,.843,d/2+.015,w-.03,.036,.03);
    if(!guard)return;
    for(const a of sides)for(const b of sides)box("steel",a*(w/2-.055),1.684,b*(d/2-.04),.073,1.41,.073);
    for(const a of sides){
      box("glass",a*w*.234,1.68,d/2-.035,w*.445,1.27,.012);
      box("steel",a*.028,1.68,d/2-.021,.022,1.29,.045);
      box("inkBlue",a*.088,1.63,d/2+.014,.026,.24,.045);
    }
    box("teal",0,2.332,0,w+.045,.126,d+.036);
    box("pearl",0,2.437,0,w+.075,.114,d+.067);
    box("lamp",0,2.255,d*.31,w*.79,.032,.077);
    const x=w*.37;
    cyl("dark",x,2.57,-.38,.057,.18);
    ["leaf","yellow","red"].forEach((m,i)=>cyl(m,x,2.685+.085*i,-.38,.107,.078));
    panel(x,1.55,d/2+.072);
  }
  function rails(x,z,length,vertical=false){
    const place=(m,a,y,b,w,h,d)=>vertical?box(m,x+b,y,z+a,d,h,w):box(m,x+a,y,z+b,w,h,d);
    place("dark",0,.923,0,length,.115,.53);
    for(const s of sides){
      place("alloy",0,.953,s*.285,length,.111,.055);
      place("teal",0,.931,s*.317,length,.034,.014);
      place("steel",0,1.14,s*.199,length,.043,.028);
      for(const a of [-length*.37,length*.37]){
        place("dark",a,.581,s*.215,.076,1.04,.064);
        place("rubber",a,.044,s*.215,.144,.088,.127);
        place("steel",a,.315,0,.068,.057,.46);
      }
    }
    const count=Math.ceil(length/.116);
    for(let i=0;i<count;i++){
      const a=((i+.5)/count-.5)*length;
      if(vertical)rail("steel",x,.955,z+a,.087,.5,.087,0,0,half);
      else rail("steel",x+a,.955,z,.087,.5,.087,half,0,0);
    }
  }
  // Rotary empty bottle infeed and guide fence.
  cabinet(2.18,1.73);
  cyl("alloy",-.18,1,0,1.68,.10);
  cyl("teal",-.18,1.06,0,.65,.05);
  for(let i=0;i<16;i++){
    const a=i*Math.PI/8;
    bottle(-.18+.625*Math.cos(a),1.055,.625*Math.sin(a));
    cyl("steel",-.18+.819*Math.cos(a),1.166,.819*Math.sin(a),.031,.28);
  }
  const ring=new T.TorusGeometry(.814,.022,6,40);
  part(ring,"steel",-.18,1.31,0,1,1,1,half);
  panel(.747,1.302,.85);
  emit("EmptyBottles");

  // Rinsing chamber, water reservoir and return pipes.
  cabinet(2.46,1.67,true);
  box("ice",0,1.018,0,2.18,.063,.925);
  for(let i=-2;i<=2;i++){
    const x=i*.382;
    cyl("alloy",x,2.034,0,.125,.37);
    cyl("blue",x,1.831,0,.163,.068);
    for(const s of sides)box("ice",x+s*.042,1.45,0,.015,.684,.015,0,0,s*.091);
  }
  for(const s of sides){
    cyl("steel",s*.69,2.635,0,.445,.295);
    cyl("blue",s*.69,2.791,0,.468,.049);
  }
  rail("blue",0,2.673,0,.085,1.44,.085,0,0,half);
  emit("Rinse");

  cabinet(2.68,1.57);
  box("rubber",0,.997,0,2.66,.045,.56);
  for(let i=-1.5;i<=1.5;i++){
    cyl("teal",i*.57,1.035,0,.423,.047);
    bottle(i*.57,1.059,0);
    box("orange",i*.57,1.042,.597,.39,.048,.092);
    box("inkBlue",i*.57,1.045,-.58,.458,.053,.188);
  }
  for(const s of sides){
    box("steel",0,1.194,s*.312,2.66,.065,.038);
    for(let i=-2;i<=2;i++)box("alloy",i*.57,1.09,s*.312,.036,.229,.042);
  }
  emit("QueueFIFO");

  cabinet(2.66,1.84,true);
  cyl("steel",0,2.805,0,1.335,.65);
  cyl("teal",0,2.847,0,1.355,.265);
  cyl("orange",0,3.126,0,1.368,.062);
  cyl("pearl",0,3.182,0,1.204,.076);
  cyl("dark",0,3.269,0,.345,.125);
  sign("mark","white",0,2.85,.686,.69,.122);
  rail("alloy",0,2.104,0,.156,2.17,.156,0,0,half);
  for(let i=0;i<6;i++){
    const x=(i-2.5)*.347;
    cyl("steel",x,1.895,0,.114,.436);
    cyl("orange",x,1.662,0,.145,.116);
    cyl("brass",x,1.536,0,.058,.155);
  }
  emit("Filler");

  cabinet(2.49,1.78,true);
  cyl("teal",0,1.078,0,1.39,.162);
  cyl("alloy",0,1.897,0,1.373,.22);
  for(let i=0;i<8;i++){
    const a=i*Math.PI/4,x=Math.cos(a)*.532,z=Math.sin(a)*.532;
    cyl("steel",x,1.708,z,.132,.23);
    cyl("orange",x,1.581,z,.163,.09);
  }
  cyl("steel",0,2.65,-.065,1.32,.32);
  cyl("inkBlue",0,2.815,-.065,1.198,.027);
  for(let i=0;i<21;i++)cyl("orange",Math.sin(i*2.4)*Math.sqrt(i)*.118,2.864,Math.cos(i*2.4)*Math.sqrt(i)*.118-.065,.142,.074);
  emit("Capper");

  cabinet(2.59,1.81);
  for(const s of sides){
    const x=s*.767;
    cyl("dark",x,1.075,-.36,.82,.073);
    cyl(s<0?"pearl":"citrus",x,1.369,-.36,.751,.536);
    cyl("steel",x,1.696,-.36,.159,.18);
    cyl("inkBlue",s*.514,1.317,.354,.204,.652);
    box("pearl",s*.264,1.32,.284,.562,.311,.026,0,s*.27,0);
  }
  box("alloy",0,1.673,-.66,.118,1.357,.114);
  panel(0,2.181,-.535);
  emit("Labeler");

  cabinet(2.1,1.32);
  for(const s of sides)box("alloy",s*.744,1.578,0,.075,1.2,.102);
  box("inkBlue",0,2.124,0,1.71,.259,.5);
  box("teal",0,1.887,0,.416,.272,.351);
  box("laser",0,1.74,0,.28,.022,.123);
  sign("code","mint",0,2.119,.257,1.062,.129);
  panel(.789,1.388,.647);
  emit("Coder");
  cabinet(2.51,1.755);
  for(const s of sides){
    const x=s*.569;
    box("teal",x,1.183,0,1.078,.39,1.383);
    box("inkBlue",x,1.375,0,1.112,.071,1.411);
    sign("mark","white",x,1.183,.694,.711,.158);
    for(let i=-1;i<=1;i++)for(let j=-2;j<=2;j++)bottle(x+i*.285,1.304,j*.245,true);
  }
  emit("Dispatch");

  box("inkBlue",8.7,-.161,4.43,18.4,.265,13.77);
  box("epoxy",8.7,-.025,4.43,18.35,.05,13.72);
  for(let i=0;i<18;i++)box("joint",i,.002,4.43,.009,.003,13.72);
  for(let i=-2;i<=11;i++)box("joint",8.7,.002,i,18.35,.003,.009);
  const widths=[2.18,2.46,2.68,2.66,2.49,2.59,2.1,2.51];
  for(const i of [0,1,2,4,5,6]){
    const a=cells[i], b=cells[i+1], dir=Math.sign(b.x-a.x);
    const start=a.x+dir*widths[i]/2, end=b.x-dir*widths[i+1]/2;
    rails((start+end)/2,a.z,Math.abs(start-end));
  }
  rails(15.3,5.45,3.61,true);
  for(const c of cells){
    box("shadow",c.x,.009,c.z,2.48,.012,1.715);
    const z=c.z+1.453;
    const tx=c.id==="Filler"?13.99:c.x;
    const w=c.id==="Filler"?1.72:2.61;
    box("inkBlue",tx,.018,z,w,.023,.515);
    box("orange",tx-w/2+.029,.034,z,.057,.009,.508);
    sign(c.id,"white",tx,.037,z,w-.38,.276,-half);
  }
  for(const z of [1.24,4.787,6.123,10.077])box("line",7.016,.008,z,14.355,.009,.047);
  for(let i=0;i<19;i++)box("line",.37+i*.732,.009,5.45,.363,.009,.044);
  for(const s of sides)for(let i=0;i<3;i++){
    const x=4.3+4.4*i,z=s===1?3.588:8.897;
    for(const side of sides)box("orange",x,.015,z+side*.096,.337,.013,.076,0,side*s*.61,0);
  }
  box("inkBlue",8.701,.024,-1.49,17.275,.037,1.213);
  box("orange",.161,.051,-1.49,.176,.021,1.212);
  sign("juice","white",3.33,.054,-1.49,5.0,.676,-half);
  sign("hall","mint",11.657,.054,-1.49,7.22,.702,-half);
  for(let i=0;i<25;i++)box("line",.565+i*.68,.007,.146,.365,.005,.045);
  for(let i=0;i<3;i++){
    const x=4.49+3.91*i;
    box("inkBlue",x,.026,10.642,3.193,.042,.735);
    sign(["feed","wip","done"][i],"ice",x-.686,.057,10.642,1.314,.319,-half);
  }
  emit("JuiceHall");
  return cells;
}
