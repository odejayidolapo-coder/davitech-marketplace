/* DAVIMART single pricing rule for every customer-facing page. */
(function(global){
 "use strict";
 function get(item,now){
  now=Number.isFinite(now)?now:Date.now();
  var d=item&&item.listing_details||{},stored=Number(item&&item.price||0),original=Number(d.original_price||0);
  var hasWindow=!!(d.flash_sale_starts_at||d.flash_sale_ends_at);
  var start=Date.parse(d.flash_sale_starts_at||""),end=Date.parse(d.flash_sale_ends_at||"");
  var valid=Number.isFinite(start)&&Number.isFinite(end)&&start>0&&end>start;
  var active=valid&&now>=start&&now<end&&original>stored&&stored>0;
  var price=hasWindow&&!active&&original>stored?original:stored;
  var was=active&&original>price?original:null;
  return {price:price,original:was,discount:was&&price>0?Math.round((was-price)/was*100):0,flashActive:active,flashStart:valid?start:null,flashEnd:active?end:null};
 }
 function money(value){return "₦"+Number(value||0).toLocaleString("en-NG",{maximumFractionDigits:2});}
 global.DAVIMARTPricing={get:get,money:money};
})(window);
