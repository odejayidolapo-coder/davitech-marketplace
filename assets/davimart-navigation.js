/* DAVIMART shared navigation: same-site history with a safe Home fallback. */
(function () {
  "use strict";
  var HOME = new URL("index.html", window.location.href).href;
  var KEY = "davimart_navigation_trail_v1";
  var here = window.location.href;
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
        var recordVisit = function(attempt) {
          if (window.supabase && typeof window.supabase.createClient === "function") {
            var client = window.supabase.createClient("https://vaghptbqfjvfhjdhpxrz.supabase.co", "sb_publishable_jhln20nV5QABwMl39RKv3w_wGy5x72p");
            client.rpc("record_referral_visit", {p_code:referralCode,p_visitor_id:visitorId,p_landing_path:landingPath})
              .then(function(result){if(!result.error)sessionStorage.setItem("davimart_visit_" + referralCode,"1");})
              .catch(function(){});
          } else if (attempt < 20) {
            window.setTimeout(function(){recordVisit(attempt+1);},250);
          }
        };
        recordVisit(0);
      }
    }
  } catch (_) {}
  function readTrail() {
    try {
      var value = JSON.parse(sessionStorage.getItem(KEY) || "[]");
      return Array.isArray(value) ? value.filter(function (url) {
        try { return new URL(url).origin === location.origin; } catch (_) { return false; }
      }) : [];
    } catch (_) { return []; }
  }
  function writeTrail(trail) {
    try { sessionStorage.setItem(KEY, JSON.stringify(trail.slice(-40))); } catch (_) {}
  }
  var trail = readTrail();
  if (trail[trail.length - 1] !== here) {
    trail.push(here);
    writeTrail(trail);
  }
  document.addEventListener("click", function (event) {
    var link = event.target && event.target.closest ? event.target.closest("a[href]") : null;
    if (!link || event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || link.target === "_blank" || link.hasAttribute("download")) return;
    var destination;
    try { destination = new URL(link.href, location.href); } catch (_) { return; }
    if (destination.origin !== location.origin || destination.href === here) return;
    var currentTrail = readTrail();
    if (currentTrail[currentTrail.length - 1] !== here) currentTrail.push(here);
    writeTrail(currentTrail);
  }, true);
  window.addEventListener("popstate", function () {
    var currentTrail = readTrail();
    while (currentTrail.length && currentTrail[currentTrail.length - 1] === here) currentTrail.pop();
    var previous = currentTrail.length ? currentTrail[currentTrail.length - 1] : HOME;
    writeTrail(currentTrail);
    if (previous === here) previous = HOME;
    window.location.replace(previous);
  });
  try { history.pushState({ davimartNavigationGuard: true }, "", location.href); } catch (_) {}
  window.addEventListener("pageshow", function (event) {
    if (event.persisted) {
      try { history.pushState({ davimartNavigationGuard: true }, "", location.href); } catch (_) {}
    }
  });
})();