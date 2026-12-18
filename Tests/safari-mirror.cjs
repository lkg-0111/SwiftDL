const vm = require("node:vm"), fs = require("node:fs"), assert = require("node:assert/strict");
const event = () => ({ addListener(fn) { this.fire = fn; } });
const nav = {onBeforeNavigate:event(), onCommitted:event(), onErrorOccurred:event()};
let jumps = 0, mirrors = 0;
const animation = [];
const browser = {
  runtime:{onMessage:event(),getURL:f=>"safari-web-extension://test/"+f},
  webNavigation:nav,storage:{local:{get:async defaults=>defaults}},
  tabs:{sendMessage:async (_,m)=>animation.push(m.active),get:async()=>({status:"loading"}),update:async()=>{jumps++},onRemoved:event()}
};
const ctx={browser,URL,AbortController,crypto:require("node:crypto"),clearTimeout,
  setTimeout:(fn,t)=>{if([160,200,790].includes(t)) return setTimeout(fn,1);},
  fetch:async url=>{
    if (url.startsWith("https://api.github.com/")) return Response.json({
      full_name:url.split("/repos/")[1],private:url.endsWith("/private"),default_branch:"main"
    });
    mirrors++;
    return new Response('<meta name="octolytics-dimension-repository_nwo" content="example/public">',{headers:{"Content-Type":"text/html"}});
  }};
vm.runInNewContext(fs.readFileSync("Sources/Safari/network.js","utf8"),ctx);
const start = path => nav.onBeforeNavigate.fire({tabId:1,frameId:0,url:"https://github.com/"+path});
const wait=()=>new Promise(r=>setTimeout(r,30));
(async()=>{
 for(const path of ["login","settings/profile","example/public?token=123","example/public#swiftdl-direct","example/public/settings","example/private","example/public/releases/download/v1/a.zip"]){
   start(path); await wait();
 }
 start("example/public"); nav.onCommitted.fire({tabId:1,frameId:0}); await wait();
 start("example/public"); start("login"); await wait();
 assert.equal(mirrors,0);
 for(const path of ["","/blob/main/a.md","/issues","/releases"]){
   start("example/public"+path); await wait();
 }
 assert.equal(jumps,4);
 assert.deepEqual(animation,[true,false,true,false,true,false,true,false]);
 let address;
 browser.tabs.update=async (_,options)=>{address=options.url};
 browser.tabs.get=async()=>({status:"loading",url:address});
 browser.storage.local.get=async()=>({mirror:false});
 start("example/public"); await wait();
 assert.equal(address,undefined);
 let mode="ask";
 browser.storage.local.get=async()=>({mirrorMode:mode});
 start("example/public"); await wait();
 assert.ok(address.includes("reader.html#ask="));
 assert.equal(mirrors,4);
 start("example/public#swiftdl-direct"); await wait();
 assert.equal(mirrors,4);
 const request={kind:"confirmedMirror",url:"https://github.com/example/public"};
 const sender={tab:{id:1},url:address};
 assert.equal(await browser.runtime.onMessage.fire(request,{...sender,url:"https://example.org"}),null);
 assert.equal(mirrors,4);
 const page=await browser.runtime.onMessage.fire(request,sender);
 assert.equal(page.repo,"example/public");
 assert.equal(mirrors,5);
 mode="off";
 assert.equal(await browser.runtime.onMessage.fire(request,sender),null);
 assert.equal(mirrors,5);
 mode="auto";
 address=undefined;
 const realFetch=ctx.fetch;
 let canceled=false;
 ctx.fetch=async (url,opts)=>{
   if(!url.startsWith("https://githubfast.com")) return realFetch(url,opts);
   return new Promise((resolve,reject)=>{
     opts.signal.addEventListener("abort",()=>{canceled=true;reject(Error("aborted"))});
   });
 };
 start("example/public/issues"); await wait();
 nav.onCommitted.fire({tabId:1,frameId:0}); await wait();
 assert.equal(canceled,true);
 assert.deepEqual(animation.slice(-2),[true,false]);
 assert.equal(address,undefined);
 console.log("Mirror navigation and cancellation checks passed");
})();
