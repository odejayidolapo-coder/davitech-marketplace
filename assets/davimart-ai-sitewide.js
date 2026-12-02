(function(){
"use strict";
if(window.__davimartAiSitewideLoaded)return;
window.__davimartAiSitewideLoaded=true;
function mount(){
 if(document.getElementById("dmAiSitewideFrame"))return;
 var frame=document.createElement("iframe");
 frame.id="dmAiSitewideFrame";
 frame.title="DAVIMART AI assistant";
 frame.src=new URL("index.html?davimartAiWidget=1",location.href).href;
 frame.setAttribute("allow","microphone; autoplay");
 frame.setAttribute("aria-label","DAVIMART AI assistant");
 frame.style.cssText="position:fixed;right:8px;bottom:88px;width:min(420px,calc(100vw - 16px));height:min(760px,calc(100dvh - 100px));border:0;background:transparent;z-index:2147483000;overflow:hidden;pointer-events:auto;display:none";
 var launcher=document.createElement("button");
 launcher.id="dmAiSitewideLauncher";
 launcher.type="button";
 launcher.setAttribute("aria-label","Open DAVIMART AI shopping assistant");
 launcher.title="Open DAVIMART AI";
 launcher.textContent="✨";
 launcher.style.cssText="position:fixed;right:16px;bottom:88px;width:52px;height:52px;padding:0;display:flex;align-items:center;justify-content:center;border:0;border-radius:50%;background:#102b55;color:#e4b449;font-size:22px;font-weight:800;box-shadow:0 8px 24px #071f5040;cursor:grab;touch-action:none;z-index:2147483001";
 var isOpen=false;
 frame.addEventListener("load",function(){if(isOpen){try{frame.contentWindow.postMessage({type:"davimart-ai-parent-open"},location.origin)}catch(_){}}});
 document.body.appendChild(frame);
 document.body.appendChild(launcher);
 function clamp(left,top){return {left:Math.min(Math.max(0,window.innerWidth-launcher.offsetWidth),Math.max(0,left)),top:Math.min(Math.max(0,window.innerHeight-launcher.offsetHeight),Math.max(0,top))};}
 var posKey="davimart_ai_launcher_position_v1";
 try{var saved=JSON.parse(localStorage.getItem(posKey)||"null");if(saved&&Number.isFinite(saved.left)&&Number.isFinite(saved.top)){var p=clamp(saved.left,saved.top);launcher.style.left=p.left+"px";launcher.style.top=p.top+"px";launcher.style.right="auto";launcher.style.bottom="auto";}}catch(_){}
 var drag=null,moved=false,suppress=false;
 launcher.addEventListener("pointerdown",function(e){if(e.button!==undefined&&e.button!==0)return;var r=launcher.getBoundingClientRect();drag={id:e.pointerId,x:e.clientX,y:e.clientY,left:r.left,top:r.top};moved=false;launcher.style.cursor="grabbing";try{launcher.setPointerCapture(e.pointerId)}catch(_){}});
 launcher.addEventListener("pointermove",function(e){if(!drag||e.pointerId!==drag.id)return;var dx=e.clientX-drag.x,dy=e.clientY-drag.y;if(Math.abs(dx)>5||Math.abs(dy)>5)moved=true;if(!moved)return;var p=clamp(drag.left+dx,drag.top+dy);launcher.style.left=p.left+"px";launcher.style.top=p.top+"px";launcher.style.right="auto";launcher.style.bottom="auto";});
 function finish(e){if(!drag||(e&&e.pointerId!==drag.id))return;if(moved){var r=launcher.getBoundingClientRect();try{localStorage.setItem(posKey,JSON.stringify({left:r.left,top:r.top}))}catch(_){}suppress=true;setTimeout(function(){suppress=false},350);}drag=null;launcher.style.cursor="grab";}
 launcher.addEventListener("pointerup",finish);launcher.addEventListener("pointercancel",finish);
 launcher.addEventListener("click",function(e){if(suppress){e.preventDefault();e.stopImmediatePropagation();suppress=false;return;}isOpen=true;frame.style.display="block";launcher.style.display="none";try{frame.contentWindow.postMessage({type:"davimart-ai-parent-open"},location.origin)}catch(_){}});
 function close(){isOpen=false;frame.style.display="none";launcher.style.display="flex";}
 window.addEventListener("message",function(event){if(event.origin!==location.origin||event.source!==frame.contentWindow||!event.data)return;if(event.data.type==="davimart-ai-close")close();if(event.data.type==="davimart-ai-open"){isOpen=true;frame.style.display="block";launcher.style.display="none";}});
 window.addEventListener("resize",function(){if(launcher.style.left||launcher.style.top){var r=launcher.getBoundingClientRect(),p=clamp(r.left,r.top);launcher.style.left=p.left+"px";launcher.style.top=p.top+"px";try{localStorage.setItem(posKey,JSON.stringify(p))}catch(_){}}});
}
if(document.readyState==="loading")document.addEventListener("DOMContentLoaded",mount,{once:true});else mount();
})();