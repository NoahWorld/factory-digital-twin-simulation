// Plant axes: x along production, negative y towards the operator, z up.
// The WRL helpers take x, height, -y. All dimensions in metres.
export function flexGraphics({box,rail,sign,emit,layout}) {
  const half=Math.PI/2;
  const cells=[
    ["Boards","loader",1.25,5],["PrintPCB","printer",4,5],["SPI","spi",6.8,5],
    ["Placer","placer",10,5],["Oven","reflow",14.75,5],["AOI","aoi",19,5],
    ["Unloader","unloader",22,5],["Shipping","pass",24.7,5],
    ["RepairQueue","buffer",20.45,9],["Repair","repair",17.55,9],
    ["HoldPCB","hold",17.35,1.4],["Reject","reject",20.65,1.4],
  ].map(([id,asset,x,z])=>{
    const m=layout.find(n=>n.id===asset);
    return {id,asset,x,y:-z,width:m?.width??(asset==="repair"?1.8:1.2),beacon:m?.beacon};
  });
  const byId=Object.fromEntries(cells.map(c=>[c.id,c]));
  const links=[];
  function span(id,from,to,x,y,endX,endY,color="blue"){
    const length=Number(Math.hypot(endX-x,endY-y).toFixed(6));
    if(length<.5)throw Error("Short conveyor "+id);
    const angle=Math.atan2(endY-y,endX-x)*180/Math.PI;
    links.push({id,from,to,x,y,length,angle});
    // Twin narrow side belts leave the underside of the PCB clear.
    for(const side of [-1,1]){
      box("steel",length/2,.938,side*.203,length,.105,.064);
      box("rubber",length/2,.986,side*.158,length,.022,.046);
      box(color,length/2,.934,side*.237,length,.045,.009);
      box("alloy",length/2,1.015,side*.199,length,.05,.014);
      for(const x of [.14,length-.14]){
        box("steel",x,.46,side*.183,.064,.884,.067);
        box("dark",x,.045,side*.183,.119,.09,.122);
        if(side===1)box("alloy",x,.25,0,.049,.05,.37);
        rail("dark",x,.946,side*.246,.056,.02,.056,half,0,0);
      }
    }
    box("rub",length/2,.824,0,length,.055,.355);
    for(let x=.055;x<length-.025;x+=.112)rail("alloy",x,.919,0,.074,.342,.074,half,0,0);
    box("navy",length*.76,.868,.278,.182,.148,.084);
    box("mint",length*.76,.891,.323,.099,.018,.008);
    for(const k of [-1,1])box("yellow",length*.38,.964,k*.244,.136,.017,.012);
    emit(id);
  }
  for(let i=0;i<7;i++){
    const a=cells[i],b=cells[i+1];
    span(["FeedBelt","PrintBelt","SpiBelt","PlacementBelt","CoolingBelt","PassBelt","PackBelt"][i],
      a.id,b.id,a.x+a.width/2,-5,b.x-b.width/2,-5);
  }
  span("ReworkBelt","AOI","RepairQueue",19.39,-5.55,20.45,-8.48,"heat");
  span("BenchBelt","RepairQueue","Repair",20.45-byId.RepairQueue.width/2,-9,18.45,-9,"heat");
  span("ReturnBelt","Repair","AOI",17.55,-8.43,18.61,-5.55,"jade");
  span("HoldBelt","AOI","HoldPCB",18.61,-4.45,17.35,-1.86,"yellow");
  span("RejectBelt","AOI","Reject",19.39,-4.45,20.65,-1.86,"red");

  // Inspection workbench with an ESD mat, microscope, soldering console and task light.
  for(const x of [-.77,.77])for(const z of [-.44,.44]){
    box("steel",x,.45,z,.075,.9,.075);box("rubber",x,.035,z,.117,.07,.117);
  }
  box("ivory",0,.922,0,1.8,.09,1.16);
  box("mintfloor",0,.979,0,1.74,.025,1.09);
  box("blue",0,.89,.575,1.8,.056,.02);
  for(const x of [-.77,.77])box("alloy",x,1.43,-.46,.05,.97,.05);
  box("dark",0,1.894,-.33,1.66,.063,.36);
  box("lamp",0,1.856,-.22,1.54,.018,.079);
  rail("steel",-.37,1.29,-.32,.046,.62,.046);
  box("steel",-.2,1.544,-.18,.4,.065,.32);
  rail("navy",-.05,1.39,-.07,.145,.264,.145);
  rail("ice",-.05,1.265,-.07,.15,.024,.15);
  box("navy",.385,1.439,-.369,.57,.37,.06);
  box("blueprint",.385,1.439,-.335,.52,.31,.014);
  for(let i=0;i<5;i++)box("mint",.225+i*.076,1.4,-.324,.033,.07+.038*i,.006);
  box("dark",-.627,1.09,.124,.27,.195,.27);
  box("yellow",-.627,1.12,.264,.18,.059,.014);
  emit("repair");
  for(const [key,color] of [["hold","yellow"],["reject","red"],["pass","jade"]]){
    box("dark",0,.104,0,1.08,.204,.83);
    box("ivory",0,.524,0,1.17,.794,.93);
    box("rub",0,.938,0,1.2,.075,.956);
    box(color,0,.78,.473,1.15,.136,.021);
    for(const x of [-.53,.53])box("alloy",x,1.12,0,.045,.319,.906);
    for(let i=0;i<5;i++)box(key==="pass"?"jade":"steel",0,.996+.039*i,0,.76,.022,.448);
    emit(key);
  }
  // Matte epoxy floor and clear aisles. No decorative belts in this static group.
  box("navy",13,-.163,5.7,27,.265,11.6);
  box("floor",13,-.023,5.7,26.94,.046,11.54);
  for(let i=0;i<=26;i++)box("joint",i,.001,5.7,.009,.002,11.5);
  for(let i=0;i<=11;i++)box("joint",13,.001,i,26.92,.002,.009);
  for(const z of [3.19,6.78,7.85,10.36])box("strip",8,.004,z,16.44,.005,.044);
  for(let i=0;i<21;i++)box("chalk",.38+.76*i,.005,7.31,.42,.006,.047);
  for(const c of cells){
    const z=-c.y, offset=z===5?1.61:z===9?1.12:.91;
    box("shadow",c.x,.005,z,c.width+.05,.008,1.06);
    const tagX=c.x+(c.asset==="hold"?-0.98:c.asset==="reject"?0.98:0);
    box("navy",tagX,.014,z+offset,c.width+.13,.016,.42);
    sign(c.asset,"white",tagX,.025,z+offset,c.width-.045,.26,-half);
  }
  box("navy",7.76,.013,1.56,14.8,.022,1.64);
  box("mint",.58,.033,1.56,.088,.02,1.44);
  sign("brand","white",4.34,.028,1.56,6,.89,-half);
  sign("hall","ice",11.45,.028,1.56,6,.7,-half);
  sign("loop","navy",14.03,.019,9.37,3.82,.59,-half);
  // Two-level reel trolleys parked in marked bays, outside the line clearance.
  for(const [cx,cz,n] of [[2.35,9.15,2],[23.62,1.54,1]]){
    for(let i=0;i<n;i++){
      const x=cx+i*2.63;
      box("joint",x,.006,cz,2.36,.009,1.48);
      for(const side of [-1,1]){
        box("strip",x,.013,cz+side*.75,2.37,.009,.035);
        for(const end of [-1,1]){
          const px=x+side*.94,pz=cz+end*.392;
          rail("rubber",px,.119,pz,.205,.082,.205,half,0,0);
          box("steel",px,.896,pz,.058,1.42,.058);
        }
      }
      for(const y of [.29,.993]){
        box("navy",x,y,cz,1.99,.086,.89);
        box("cobalt",x,y+.015,cz+.45,1.99,.091,.026);
        for(let j=-5;j<=5;j++){
          const px=x+j*.166;
          const col=(i+j)%3===0?"ice":"ivory";
          rail("dark",px,y+.315,cz,.438,.107,.438,0,0,half);
          for(const e of [-1,1])rail(col,px+e*.059,y+.315,cz,.539,.02,.539,0,0,half);
        }
      }
    }
  }
  for(let i=0;i<15;i++)box("chalk",7.1+i*.29,.008,9.17,.135,.006,1.12);
  emit("FlexHall");
  return {cells,links};
}
