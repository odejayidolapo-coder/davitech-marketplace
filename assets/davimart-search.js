/* DAVIMART smart search: tolerant matching, related suggestions and relevance scoring. */
(function(global){
 "use strict";
 function words(value){
  return String(value||"").toLowerCase().replace(/&/g," and ").replace(/[^a-z0-9]+/g," ").trim().split(/\s+/).filter(function(w){return w.length>1;});
 }
 function distance(a,b){
  if(Math.abs(a.length-b.length)>1)return 2;
  var prev=[],curr=[];
  for(var j=0;j<=b.length;j++)prev[j]=j;
  for(var i=1;i<=a.length;i++){
   curr=[i];var rowMin=i;
   for(var k=1;k<=b.length;k++){curr[k]=Math.min(curr[k-1]+1,prev[k]+1,prev[k-1]+(a.charAt(i-1)===b.charAt(k-1)?0:1));if(curr[k]<rowMin)rowMin=curr[k];}
   if(rowMin>1)return 2;prev=curr;
  }
  return prev[b.length];
 }
 var aliases={
  charger:["charge","charging","cable","usb"],charging:["charge","charger","cable"],charge:["charging","charger","cable"],cable:["cord","wire","charger","charging","usb"],cord:["cable","charger"],wire:["cable","charger"],
  usb:["typec","cable","charger"],typec:["usb","cable"],mobile:["phone","smartphone"],smartphone:["phone","mobile"],phone:["mobile","smartphone"],trouser:["pants","trousers"],pants:["trouser","trousers"],sneaker:["shoe","shoes"],shoe:["footwear","sneaker"]
 };
 function tokenMatches(token,allWords,flat){
  if(flat.indexOf(token)>=0)return true;
  if(allWords.some(function(w){return w.indexOf(token)>=0||token.indexOf(w)>=0||(token.length>=5&&w.length>=4&&distance(token,w)<=1)}))return true;
  return (aliases[token]||[]).some(function(alias){return flat.indexOf(alias)>=0||allWords.some(function(w){return w.indexOf(alias)>=0||alias.indexOf(w)>=0})});
 }
 function score(item,query){
  var q=words(query);if(!q.length)return 1;
  var title=words(item&&item.title),category=words(item&&item.category),description=words(item&&item.description),location=words(item&&item.location);
  var all=title.concat(category,description,location),flat=" "+all.join(" ")+" ";
  var matched=q.filter(function(token){return tokenMatches(token,all,flat)}).length;
  if(!matched)return 0;
  var s=matched*10;
  var titleText=title.join(" "),full=all.join(" ");
  q.forEach(function(token){if(titleText.indexOf(token)>=0)s+=8;else if(category.join(" ").indexOf(token)>=0)s+=4;});
  if(String(item&&item.title||"").toLowerCase().indexOf(String(query||"").toLowerCase())>=0)s+=20;
  return s;
 }
 function suggestions(query){
  var q=words(query),out=[];
  q.forEach(function(w){
   (aliases[w]||[]).forEach(function(a){if(a==="charge")out.push("charging cable");else if(a==="usb")out.push("USB-C cable");else if(a==="cable")out.push("phone accessories");else out.push(a);});
  });
  if(/charg|usb|cable|wire|cord/.test(String(query||"").toLowerCase()))out=out.concat(["USB-C cable","charging cable","phone accessories","chargers"]);
  if(/phone|mobile|tablet/.test(String(query||"").toLowerCase()))out=out.concat(["phones","tablets","phone accessories"]);
  if(/fashion|cloth|dress|shirt|trouser|shoe/.test(String(query||"").toLowerCase()))out=out.concat(["trousers","shirts","shoes","fashion accessories"]);
  if(!out.length)out=["Phones & Tablets","Fashion","Electronics","Home & Kitchen"];
  return out.filter(function(v,i,a){return a.indexOf(v)===i;}).slice(0,5);
 }
 function match(items,query){
  return (items||[]).map(function(item){return {item:item,score:score(item,query)}}).filter(function(x){return x.score>0;}).sort(function(a,b){return b.score-a.score;}).map(function(x){return x.item;});
 }
 global.DAVIMARTSearch={words:words,score:score,match:match,suggestions:suggestions};
})(window);
