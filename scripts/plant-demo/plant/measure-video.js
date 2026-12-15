// Loaded only by the local rehearsal browser. Correlate visible marker changes
// with native COM brackets and the scene's submitted simulation timestamps.
() => {
  const video = document.querySelector(".smt-feed video");
  // Reading back a decoded frame synchronously on the render thread can stall
  // the very WebGL animation under test. Keep the browser's original timestamp
  // and transfer the frame to a dedicated worker for optical detection.
  function detect() {
    const canvas=new OffscreenCanvas(320,180);
    const ctx=canvas.getContext("2d",{willReadFrequently:true});
    self.onmessage=({data})=>{
      if (!data) { self.postMessage(null); return; }
      const {frame, ...stamp}=data;
      try { ctx.drawImage(frame,0,0,320,180); } finally { frame.close(); }
      const pixels=ctx.getImageData(0,0,320,180).data;
      let purple=0,green=0;
      for (let i=0;i<pixels.length;i+=4) {
        const r=pixels[i],g=pixels[i+1],b=pixels[i+2];
        if (Math.min(r,b)>135 && Math.min(r,b)-g>75) purple++;
        if (g>130 && g-Math.max(r,b)>75) green++;
      }
      self.postMessage({...stamp,purple,green});
    };
  }
  const url=URL.createObjectURL(new Blob(["("+detect.toString()+")()"],{type:"text/javascript"}));
  const worker=new Worker(url);
  URL.revokeObjectURL(url);
  const frames=[], renders=[];
  let failure;
  const drained=new Promise(resolve=>{
    worker.onmessage=({data})=>{ if (data) frames.push(data); else resolve(); };
    worker.onerror=event=>{ failure=event.message||"Frame detector error";resolve(); };
  });
  const quality=()=> {
    const q=video.getVideoPlaybackQuality();
    return {total:q.totalVideoFrames,dropped:q.droppedVideoFrames};
  };
  const wall=()=>performance.timeOrigin+performance.now();
  let start, initial;
  const longFrames=[];
  const observer=PerformanceObserver.supportedEntryTypes.includes("long-animation-frame")
    ? new PerformanceObserver(list=>{
        for (const entry of list.getEntries()) longFrames.push({
          at:performance.timeOrigin+entry.startTime,duration:entry.duration,
          render:entry.renderStart-entry.startTime,layout:entry.styleAndLayoutStart-entry.startTime,
          scripts:entry.scripts.map(s=>({fn:s.sourceFunctionName,origin:s.invoker,
            duration:s.duration,source:s.sourceURL.split("?")[0]})),
        });
      }) : null;
  let callback;
  const observe=event=>renders.push(event.detail);
  // Start the detector on the idle video before the measured shift. Only
  // retain observations made after the explicitly chosen start time.
  window.startMeasurement=()=>{
    if (failure) throw Error(failure);
    start=wall(); initial=quality();
    frames.length=0;
    observer?.observe({type:"long-animation-frame"});
    window.addEventListener("smt-rendered",observe);
  };
  function inspect(now,meta) {
    if (failure) return;
    const frame=new VideoFrame(video);
    worker.postMessage({frame,at:performance.timeOrigin+meta.expectedDisplayTime,received:performance.timeOrigin+now,
      count:meta.presentedFrames},[frame]);
    callback=video.requestVideoFrameCallback(inspect);
  }
  callback=video.requestVideoFrameCallback(inspect);
  window.finishMeasurement=async()=>{
    video.cancelVideoFrameCallback(callback);
    window.removeEventListener("smt-rendered",observe);
    observer?.disconnect();
    const end=wall(),final=quality();
    let timer;
    try {
      worker.postMessage(null);
      await Promise.race([drained,new Promise((_,reject)=>{
        timer=setTimeout(()=>reject(Error("Video analysis timed out")),4000);
      })]);
      if (failure) throw Error(failure);
      return {start,end,initial,final,frames:frames.filter(f=>f.received>=start),renders,longFrames};
    } finally { clearTimeout(timer);worker.terminate(); }
  };
}
