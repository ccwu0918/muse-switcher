/*
 * iOS-only active quota probe (ported from the desktop RUNTIME_INIT_JS logic).
 * Calls Muse's own "fetchSubscriptionAction" Next.js server action from the page
 * (same origin, the account's own cookies) and reports the usage percentage back
 * to the app through the same "museBridge" message handler as muse_bridge.js.
 * Read-only: it never changes anything on the account.
 */
(function () {
  if (window.__museIosQuotaInit) return;
  window.__museIosQuotaInit = true;
  if (!/^(?:.+\.)?muse\.ai$/i.test(location.hostname)) return;

  var FALLBACK_ACTION_ID = "40e0249eeae158685b6a8d0c3b203f53dd4f2c7d63";

  function post(obj) {
    try {
      window.webkit.messageHandlers.museBridge.postMessage(
        JSON.stringify({ type: "quota", quotaJson: JSON.stringify(obj) })
      );
    } catch (_) {}
  }

  function looksLikeUsage(u) {
    return u && typeof u === "object" &&
      ("state" in u || "percentUsed" in u || "percent_used" in u || "quotaStatus" in u || "quota_status" in u);
  }

  function findSubscription(node, depth) {
    if (!node || typeof node !== "object" || depth > 10) return null;
    var s = node.subscription && typeof node.subscription === "object" && node.subscription.usage ? node.subscription : node;
    if (looksLikeUsage(s.usage)) return s;
    var keys = Object.keys(node);
    for (var i = 0; i < keys.length; i++) {
      var v = node[keys[i]];
      if (v && typeof v === "object") {
        var r = findSubscription(v, depth + 1);
        if (r) return r;
      }
    }
    return null;
  }

  function str(v) { return typeof v === "string" && v.trim() ? v.trim() : ""; }

  function mapSubscription(s) {
    var u = s.usage || {};
    var raw = typeof u.percentUsed === "number" ? u.percentUsed : u.percent_used;
    var status = u.quotaStatus || u.quota_status || "";
    var used = null;
    if (u.state === "UNLIMITED") used = 0;
    else if (typeof raw === "number" && isFinite(raw)) used = Math.max(0, Math.min(100, Math.round(raw)));
    else if (status === "DEPLETED") used = 100;
    var subType = s.subscriptionType || s.subscription_type || "";
    var tier = s.tier && str(s.tier.name);
    var plan = str(s.usageRowLabel) || str(s.usage_row_label) || tier ||
      "";
    var reset = str(s.statusSubtitle) || str(s.usageRowFooter) || "";
    var resetRaw = u.resetsAt != null ? u.resetsAt : u.resets_at;
    var resetsAtMs = typeof resetRaw === "number" && resetRaw > 1e9 ? (resetRaw > 1e11 ? resetRaw : resetRaw * 1000) : null;
    if (!reset) {
      var r = u.resetsAt != null ? u.resetsAt : u.resets_at;
      if (typeof r === "number" && r > 1e9) {
        var d = new Date(r > 1e11 ? r : r * 1000);
        if (!isNaN(d.getTime())) reset = (d.getMonth() + 1) + "月" + d.getDate() + "日重置";
      }
    }
    var out = { updatedAtMs: Date.now() };
    if (resetsAtMs) out.resetsAtMs = Math.round(resetsAtMs);
    var kind = u.state === "UNLIMITED" ? "UNLIMITED" : (subType === "PAID" || subType === "FREE" ? subType : "");
    if (kind) out.planKind = kind;
    if (used !== null) { out.usedPercent = used; out.remainingPercent = 100 - used; }
    if (plan) out.planName = plan;
    if (reset) out.resetText = reset;
    var topBal = typeof s.topupBalance === "number" ? s.topupBalance : s.topup_balance;
    var topTot = typeof s.topupTotal === "number" ? s.topupTotal : s.topup_total;
    if (typeof topTot === "number" && topTot > 0 && typeof topBal === "number") {
      out.extraRemainingPercent = Math.max(0, Math.min(100, Math.round((topBal / topTot) * 100)));
    }
    return used !== null || plan || kind ? out : null;
  }

  async function findActionId() {
    if (window.__museIosSubActionId) return window.__museIosSubActionId;
    var scripts = Array.prototype.slice.call(document.querySelectorAll('script[src*="/_next/static/"]'));
    for (var i = 0; i < scripts.length; i++) {
      try {
        var txt = await fetch(scripts[i].src, { cache: "force-cache" }).then(function (r) { return r.text(); });
        var m = txt.match(/createServerReference\)\("([0-9a-f]{32,64})"[^)]*"fetchSubscriptionAction"\)/);
        if (m) { window.__museIosSubActionId = m[1]; return m[1]; }
      } catch (_) {}
    }
    return FALLBACK_ACTION_ID;
  }

  function parseRsc(text) {
    var lines = String(text || "").split("\n");
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      var idx = line.indexOf(":");
      if (idx < 0) continue;
      var body = line.slice(idx + 1);
      if (!body || (body[0] !== "{" && body[0] !== "[")) continue;
      try {
        var s = findSubscription(JSON.parse(body), 0);
        if (s) return s;
      } catch (_) {}
    }
    return null;
  }

  window.__museIosProbeQuota = async function () {
    if (window.__museIosQuotaInflight) return false;
    window.__museIosQuotaInflight = true;
    try {
      var aid = await findActionId();
      var res = await fetch(location.pathname || "/", {
        method: "POST",
        credentials: "include",
        headers: {
          "Next-Action": aid,
          "Accept": "text/x-component",
          "Content-Type": "text/plain;charset=UTF-8"
        },
        body: JSON.stringify([{ includeAgreement: true }])
      });
      if (!res.ok) return false;
      var sub = parseRsc(await res.text());
      if (!sub) return false;
      var mapped = mapSubscription(sub);
      if (mapped) { post(mapped); return true; }
      return false;
    } catch (_) {
      return false;
    } finally {
      window.__museIosQuotaInflight = false;
    }
  };
})();
