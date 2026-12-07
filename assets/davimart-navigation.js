/* DAVIMART shared navigation.
   Use the browser's native history so Android/iOS Back behaves normally. */
(function () {
  "use strict";
  // Preserve referral attribution when a visitor first lands on any marketplace page.
  try {
    var referralCode = new URLSearchParams(location.search).get("ref");
    if (referralCode && /^[A-Z0-9]{6,20}$/i.test(referralCode)) {
      referralCode = referralCode.toUpperCase();
      if (!localStorage.getItem("davimart_referral_code")) localStorage.setItem("davimart_referral_code", referralCode);
      var visitorKey = "davimart_referral_visitor_v1";
      var visitorId = localStorage.getItem(visitorKey);
      if (!visitorId) {
        visitorId = (crypto.randomUUID ? crypto.randomUUID() : "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g,function(c){var r=Math.random()*16|0;return (c==="x"?r:(r&3|8)).toString(16);}));
        localStorage.setItem(visitorKey, visitorId);
      }
      var landingPath = location.pathname + location.search;
      if (!sessionStorage.getItem("davimart_visit_" + referralCode)) {
        fetch("https://vaghptbqfjvfhjdhpxrz.supabase.co/rest/v1/rpc/record_referral_visit", {
          method:"POST",
          headers:{
            "apikey":"sb_publishable_jhln20nV5QABwMl39RKv3w_wGy5x72p",
            "Authorization":"Bearer sb_publishable_jhln20nV5QABwMl39RKv3w_wGy5x72p",
            "Content-Type":"application/json"
          },
          body:JSON.stringify({p_code:referralCode,p_visitor_id:visitorId,p_landing_path:landingPath})
        }).then(function(response){
          if(response.ok)sessionStorage.setItem("davimart_visit_" + referralCode,"1");
        }).catch(function(){});
      }
    }
  } catch (_) {}
})();
