/* iOS helpers for the batch pipeline and patrol (Muse Switcher zh-TW iOS).
 * Only touches the Muse page it is injected into; never sends data anywhere. */
(function () {
  if (!/^(?:.+\.)?muse\.ai$/i.test(location.hostname)) return;
  if (window.__museIosBatchInstalled) return;
  window.__museIosBatchInstalled = true;

  function visible(el) {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) return false;
    try {
      const st = getComputedStyle(el);
      if (st.display === "none" || st.visibility === "hidden") return false;
    } catch (_) {}
    return true;
  }

  function disabled(b) {
    return !!(b.disabled || b.getAttribute("aria-disabled") === "true");
  }

  const SEND_SEL = [
    'button[aria-label*="发送"]', 'button[aria-label*="傳送"]', 'button[aria-label*="送出"]',
    'button[aria-label*="發送"]', 'button[aria-label*="Send" i]', 'button[data-testid*="send" i]',
    'button[type="submit"]'
  ].join(", ");

  const STOP_SEL = [
    'button[aria-label*="Stop" i]', 'button[aria-label*="停止"]', '[data-testid*="stop" i]'
  ].join(", ");

  const NEW_CHAT_SEL = [
    'button[aria-label*="New chat" i]', 'a[aria-label*="New chat" i]',
    'button[aria-label*="新对话"]', 'button[aria-label*="新對話"]', 'a[href="/"]'
  ].join(", ");

  const LIMIT_RE = /(?:quota\s+(?:exceeded|reached|depleted|limit)|reached\s+your\s+(?:weekly\s+|daily\s+)?limit|out\s+of\s+(?:credits|quota)|rate\s+limit|(?:weekly|daily)\s+(?:video\s+)?(?:generation\s+)?limit|额度(?:已用完|已满|耗尽|达到上限)|額度(?:已用完|已滿|耗盡|達到上限)|本周额度已用完|本週額度已用完)/i;

  window.__museIosComposerReady = function () {
    try {
      return Array.from(document.querySelectorAll('textarea, [contenteditable="true"]'))
        .some((el) => !el.disabled && visible(el));
    } catch (_) {
      return false;
    }
  };

  /** Clicks Muse's own send button. Returns "ok", "busy" or "no_button". */
  window.__museIosSubmit = function () {
    try {
      const btns = Array.from(document.querySelectorAll(SEND_SEL)).filter(visible);
      const btn = btns[btns.length - 1];
      if (!btn) return "no_button";
      if (disabled(btn)) return "busy";
      btn.click();
      return "ok";
    } catch (_) {
      return "no_button";
    }
  };

  window.__museIosIsGenerating = function () {
    try {
      return Array.from(document.querySelectorAll(STOP_SEL)).some(visible);
    } catch (_) {
      return false;
    }
  };

  window.__museIosNewChat = function () {
    try {
      const b = Array.from(document.querySelectorAll(NEW_CHAT_SEL)).find(visible);
      if (b) { b.click(); return true; }
    } catch (_) {}
    return false;
  };

  /** Number of message blocks on the page, used to tell a new reply from old ones. */
  window.__museIosMessageCount = function () {
    try {
      const sels = ['[data-message-author-role]', '[data-testid*="message" i]', 'article'];
      for (const s of sels) {
        const n = document.querySelectorAll(s).length;
        if (n > 0) return n;
      }
    } catch (_) {}
    return 0;
  };

  /** Message blocks that don't contain another block of the same kind, so a wrapper
   * around the whole conversation is never taken for one message. */
  function leafMessages() {
    const sels = ['[data-message-author-role]', '[data-testid*="message" i]', 'article'];
    for (const s of sels) {
      const els = Array.from(document.querySelectorAll(s))
        .filter((el) => !el.querySelector(s) && (el.innerText || el.textContent || "").trim());
      if (els.length) return els;
    }
    return [];
  }

  /** The messages after this prompt (the reply to it), capped; "" when the prompt is not found. */
  window.__museIosReplyAfter = function (prompt) {
    try {
      const needle = String(prompt || "").replace(/\s+/g, "").slice(0, 80);
      if (needle.length < 4) return "";
      const els = leafMessages();
      let at = -1;
      for (let i = els.length - 1; i >= 0; i--) {
        if (String(els[i].innerText || els[i].textContent || "").replace(/\s+/g, "").indexOf(needle) >= 0) { at = i; break; }
      }
      if (at < 0) return "";
      return els.slice(at + 1).map((el) => String(el.innerText || el.textContent || "").trim())
        .filter(Boolean).join("\n\n").slice(0, 12000);
    } catch (_) {
      return "";
    }
  };

  /** Text of the last message block (the reply), capped. */
  window.__museIosLastReply = function () {
    try {
      const mine = Array.from(document.querySelectorAll('[data-message-author-role="assistant"]'))
        .filter((el) => (el.innerText || el.textContent || "").trim());
      const els = mine.length ? mine : leafMessages();
      if (els.length) return String(els[els.length - 1].innerText || els[els.length - 1].textContent || "").trim().slice(0, 12000);
      if (typeof window.__museExtractTranscript === "function") {
        const t = String(window.__museExtractTranscript() || "");
        const parts = t.split("\n\n---\n\n");
        return parts[parts.length - 1].slice(0, 20000);
      }
    } catch (_) {}
    return "";
  };

  function squash(s) {
    return String(s || "").replace(/\s+/g, "").slice(0, 4000);
  }

  /** True when the page already shows this prompt (compared without whitespace), so a
   * paused job is not sent twice. Looks at the first 80 characters of the prompt. */
  window.__museIosPageHasPrompt = function (prompt) {
    try {
      const needle = squash(prompt).slice(0, 80);
      if (needle.length < 4) return false;
      const body = document.body ? (document.body.innerText || document.body.textContent || "") : "";
      return String(body).replace(/\s+/g, "").indexOf(needle) >= 0;
    } catch (_) {
      return false;
    }
  };

  /** True when the last message on the page is this prompt itself (no reply after it yet). */
  window.__museIosLastIsPrompt = function (prompt) {
    try {
      const needle = squash(prompt).slice(0, 80);
      const sels = ['[data-message-author-role]', '[data-testid*="message" i]', 'article'];
      for (const s of sels) {
        const els = Array.from(document.querySelectorAll(s)).filter((el) => (el.innerText || el.textContent || "").trim());
        if (els.length) return squash(els[els.length - 1].innerText || els[els.length - 1].textContent).indexOf(needle) >= 0;
      }
    } catch (_) {}
    return false;
  };

  /** True when the end of the page says the account hit a usage limit. */
  window.__museIosLimitHit = function () {
    try {
      const txt = (document.body ? (document.body.innerText || document.body.textContent || "") : "").slice(-3000);
      return LIMIT_RE.test(txt);
    } catch (_) {
      return false;
    }
  };
})();
