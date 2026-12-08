/* DAVIMART property browser: only approved property listings are shown. */
(function(){
"use strict";
var cfg=window.DAVIMART_PROPERTY_PAGE||{};
var params=new URLSearchParams(location.search);
var category=(cfg.category||"all").toLowerCase();
var query=(params.get("q")||"").trim().toLowerCase();
var purpose=(params.get("purpose")||"").toLowerCase();
var db=window.supabase.createClient("https://vaghptbqfjvfhjdhpxrz.supabase.co","sb_publishable_jhln20nV5QABwMl39RKv3w_wGy5x72p");
var grid=document.getElementById("propertyGrid"),status=document.getElementById("propertyStatus"),input=document.getElementById("propertyQuery"),loader=document.getElementById("loader");
function hideLoader(){if(loader)loader.style.display="none";}
var rows=[];
if(input)input.value=params.get("q")||"";
function detailsText(x){try{return JSON.stringify(x.listing_details||{}).toLowerCase()}catch(e){return""}}
function textOf(x){return [x.title,x.description,x.category,x.location,x.listing_details&&x.listing_details.property_type,x.listing_details&&x.listing_details.purpose,detailsText(x)].join(" ").toLowerCase()}
function matchesCategory(x){
 if(category==="all")return true;
 var d=detailsText(x),t=textOf(x),pt=String(x.listing_details&&x.listing_details.property_type||"").toLowerCase();
 if(category==="land")return /land|plot/.test(pt+" "+t);
 if(category==="houses")return /house|detached|duplex|bungalow|terrace/.test(pt+" "+t);
 if(category==="apartments")return /apartment|flat|mini.?flat|studio/.test(pt+" "+t);
 if(category==="shops")return /shop|store|retail/.test(pt+" "+t);
 if(category==="offices")return /office|workspace|commercial space/.test(pt+" "+t);
 if(category==="short-lets")return /short.?let|short stay|holiday|nightly|serviced apartment/.test(pt+" "+d);
 return true;
}
function money(v){var n=Number(v);return v==null||v===""||!Number.isFinite(n)||n<=0?"Contact for price":"₦"+n.toLocaleString("en-NG")}
function esc(s){return String(s==null?"":s).replace(/[&<>"']/g,function(c){return {"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]})}
function render(){
 var found=rows.filter(function(x){var t=textOf(x);return matchesCategory(x)&&(!query||t.includes(query))&&(!purpose||String(x.listing_details&&x.listing_details.purpose||"").toLowerCase()===purpose)});
 grid.innerHTML="";
 if(!found.length){grid.innerHTML='<div class="property-empty"><div>🏡</div><h2>'+(query?'No matching approved properties':'No approved properties yet')+'</h2><p>'+(query?'Try another keyword or browse a different property category.':'Approved property listings in this category will appear here after review.')+'</p></div>';return}
 found.forEach(function(x){
  var a=document.createElement("a");a.className="property-card";a.href="property.html?id="+encodeURIComponent(x.id);
  var img=document.createElement("img");img.src=x.image_url||"";img.alt=x.title||"Property";img.loading="lazy";img.onerror=function(){this.style.display="none"};a.appendChild(img);
  var body=document.createElement("div");body.className="property-card-body";
  var title=document.createElement("h3");title.textContent=x.title||"Property";
  var price=document.createElement("strong");price.textContent=money(x.price);
  var meta=document.createElement("p");meta.textContent=[x.listing_details&&x.listing_details.purpose,x.listing_details&&x.listing_details.property_type||x.category,x.location].filter(Boolean).join(" · ");
  body.append(title,price,meta);a.appendChild(body);grid.appendChild(a);
 });
}
async function load(){
 hideLoader();
 if(status)status.textContent="Loading approved property listings…";
 var result=await db.from("listings").select("id,title,description,price,category,location,image_url,listing_details,created_at").eq("status","approved").eq("listing_type","property").order("created_at",{ascending:false}).limit(500);
 if(result.error){hideLoader();if(status)status.textContent="Properties could not be loaded. Please refresh and try again.";grid.innerHTML='<div class="property-empty"><h2>Connection problem</h2><p>Check your internet connection and refresh this page.</p></div>';return}
 rows=result.data||[];hideLoader();if(status)status.textContent="Approved property listings · refreshed automatically";render();
}
var form=document.getElementById("propertySearch");
if(form)form.addEventListener("submit",function(e){e.preventDefault();var q=input?input.value.trim():"";var lower=q.toLowerCase();var target=cfg.page||"real-estate.html";var typeSelect=document.getElementById("propertyType");var selectedType=typeSelect?typeSelect.value:"";if(category==="all"&&selectedType){var selectedRoutes={Land:"land.html",House:"houses.html",Apartment:"apartments.html",Commercial:"shops.html",Rent:"real-estate.html"};target=selectedRoutes[selectedType]||target;}if(category==="all"&&!selectedType){var routes=[["land.html",/\b(land|plot|plots)\b/],["houses.html",/\b(house|houses|bungalow|duplex|terrace)\b/],["apartments.html",/\b(apartment|apartments|flat|flats|mini.?flat|studio)\b/],["shops.html",/\b(shop|shops|store|retail)\b/],["offices.html",/\b(office|offices|workspace)\b/],["short-lets.html",/\b(short.?let|short stay|serviced apartment)\b/]];var found=routes.find(function(x){return x[1].test(lower)});if(found)target=found[0];}var p=new URLSearchParams();if(q)p.set("q",q);if(purpose)p.set("purpose",purpose);if(selectedType==="Rent")p.set("purpose","rent");location.href=target+(p.toString()?"?"+p.toString():"")});
var select=document.getElementById("propertyPurpose");if(select){select.value=purpose;select.addEventListener("change",function(){var p=new URLSearchParams(location.search);if(this.value)p.set("purpose",this.value);else p.delete("purpose");location.search=p.toString()})}
load();window.setInterval(load,30000);document.addEventListener("visibilitychange",function(){if(!document.hidden)load()});window.addEventListener("pageshow",load);
})();