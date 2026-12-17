/* DAVIMART category listings: approved products only, refreshed every 30 seconds. */
(function () {
"use strict";
var root=document.getElementById("categoryListings"); if(!root)return;
var category=(root.getAttribute("data-category")||"all").toLowerCase();
var input=document.getElementById("searchInput"),status=document.getElementById("listingStatus");
var initialQuery=new URLSearchParams(window.location.search).get("q");if(input&&initialQuery)input.value=initialQuery;
var base="https://vaghptbqfjvfhjdhpxrz.supabase.co",key="sb_publishable_jhln20nV5QABwMl39RKv3w_wGy5x72p",products=[];
var patterns={
fashion:/dress|fashion|cloth|apparel|shoe|footwear|trouser|jean|shirt|wear|bag|accessor/i,
phones:/phone|tablet|mobile|smartphone/i,
computers:/computer|laptop|desktop|printer|monitor|keyboard|mouse/i,
electronics:/electronic|power.?bank|audio|television|\\btv\\b|camera|gadget|speaker/i,
"home-kitchen":/home|kitchen|furniture|appliance|decor|bedding|cookware/i,
beauty:/beauty|cosmetic|skin.?care|make.?up|hair.?care|perfume|fragrance/i,
vehicles:/vehicle|automotive|car|cars|suv|motorcycle|motorbike|bike|truck|bus|van/i
};
function belongs(p){var c=String(p.category||"");if(category==="all")return true;if(category==="other-products")return !Object.keys(patterns).some(function(k){return patterns[k].test(c)});return !!patterns[category]&&patterns[category].test(c)}
function esc(v){return String(v==null?"":v).replace(/[&<>"']/g,function(c){return {"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]})}
function render(){
 var q=(input&&input.value||"").trim();
 var list=products.filter(function(p){return belongs(p)});
 if(q)list=window.DAVIMARTSearch?window.DAVIMARTSearch.match(list,q):list.filter(function(p){return [p.title,p.description,p.category,p.location].join(" ").toLowerCase().includes(q.toLowerCase())});
 if(!list.length){
  var picks=window.DAVIMARTSearch?window.DAVIMARTSearch.suggestions(q):["Phones & Tablets","Electronics","Fashion"];
  root.innerHTML='<div class="category-empty"><div class="empty-icon">🔎</div><h2>'+(q?"No close matches for “"+esc(q)+"”":"No approved products yet")+'</h2><p>'+(q?"Try one of these related searches:":"Approved seller products in this category will appear here automatically once published.")+'</p>'+(q?'<div class="dm-related-searches">'+picks.map(function(v){return '<button type="button" data-search-term="'+esc(v)+'" style="margin:5px;padding:9px 12px;border:1px solid #d6dfeb;border-radius:20px;background:#f5f8fd;color:#174b91;font-weight:700">'+esc(v)+'</button>'}).join("")+'</div>':"")+'</div>';
  return;
 }
 root.innerHTML=list.map(function(p){
  var img=p.image_url?'<img src="'+esc(p.image_url)+'" alt="'+esc(p.title)+'" loading="lazy">':'<div class="product-no-image">Image not available</div>';
  var pricing=(window.DAVIMARTPricing?window.DAVIMARTPricing.get(p):{price:Number(p.price),original:null,discount:0}),price=pricing.price,original=pricing.original,discount=pricing.discount;
  var amount=Number.isFinite(price)?"₦"+price.toLocaleString("en-NG",{maximumFractionDigits:2}):"Contact seller";
  return '<a class="live-product-card" href="product.html?id='+encodeURIComponent(p.id)+'">'+img+'<div class="live-product-info"><h3>'+esc(p.title)+'</h3><div class="live-product-price">'+amount+'</div>'+(discount?'<div class="live-product-meta"><s>₦'+original.toLocaleString("en-NG")+'</s> <strong style="color:#16834a;background:#e6f6ec;padding:3px 6px;border-radius:4px">-'+discount+'% OFF</strong> <span style="color:#16834a">Save ₦'+(original-price).toLocaleString("en-NG")+'</span></div>':"")+'<div class="live-product-meta">'+esc(p.category||"")+(p.location?" · "+esc(p.location):"")+'</div>'+(p.description?'<p>'+esc(p.description)+'</p>':"")+'<span class="live-product-link">View product →</span></div></a>';
 }).join("");
}async function load(){if(status)status.textContent="Refreshing approved listings…";try{var u=base+"/rest/v1/listings?select=id,title,description,price,category,location,image_url,listing_details,created_at&status=eq.approved&listing_type=eq.product&order=created_at.desc&limit=1000";var r=await fetch(u,{headers:{apikey:key,Authorization:"Bearer "+key}});if(!r.ok)throw Error("HTTP "+r.status);products=await r.json();if(status)status.textContent="Approved listings · Auto-refreshes every 30 seconds";render()}catch(e){if(status)status.textContent="Could not refresh listings. Check your connection.";if(!products.length)root.innerHTML='<div class="category-empty"><h2>Products could not load</h2><p>Please refresh the page or try again shortly.</p></div>'}}
if(input){input.addEventListener("input",render);input.addEventListener("keydown",function(event){if(event.key==="Enter"){event.preventDefault();render();input.blur();}});}root.addEventListener("click",function(event){var button=event.target.closest("[data-search-term]");if(button&&input){input.value=button.getAttribute("data-search-term")||"";render();input.focus();}});load();window.setInterval(load,30000);document.addEventListener("visibilitychange",function(){if(!document.hidden)load()});window.addEventListener("pageshow",load);
})();