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

  const NEXT_USER_RE = /(?:^|\n)\s*(?:用户消息|用戶訊息|用戶消息|你|User message|You)\s*[:：]/;
  const ASSISTANT_PREFIX_RE = /^\s*(?:助手消息|助手訊息|Assistant message|Muse)\s*[:：]\s*/;
  const UI_TAIL = new Set(["", "消息", "訊息", "Message", "Messages", "Muse", "发送消息", "傳送訊息", "Send a message"]);

  /** Text of the chat column: the nearest ancestor of the input box that contains the
   * prompt. Side panels (chat lists titled by their first message) stay out, so the
   * prompt found is the one in this conversation. Falls back to <main> or the body. */
  function chatText(prompt) {
    const needle = String(prompt || "").replace(/\s+/g, "").slice(0, 80);
    const fallback = document.querySelector("main") || document.body;
    try {
      const box = Array.from(document.querySelectorAll('textarea, [contenteditable="true"]')).pop();
      for (let el = box && box.parentElement; el && el !== document.documentElement; el = el.parentElement) {
        const t = String(el.innerText || el.textContent || "");
        if (needle && t.replace(/\s+/g, "").indexOf(needle) >= 0) return t;
      }
    } catch (_) {}
    return fallback ? String(fallback.innerText || fallback.textContent || "") : "";
  }

  /** Text that follows the last copy of the prompt in `text`, up to the next user turn,
   * without Muse's own labels and the composer text at the bottom of the page. */
  /** Page text after the last copy of the prompt, up to the next user turn (raw, with
   * Muse's status and button labels still in it); null when the prompt isn't there. */
  function rawAfterPrompt(text, prompt) {
    const full = String(prompt || "").replace(/\s+/g, "");
    if (full.length < 4) return null;
    const src = String(text || "");
    let sq = "";
    const map = [];
    for (let i = 0; i < src.length; i++) {
      if (!/\s/.test(src[i])) { sq += src[i]; map.push(i); }
    }
    let at = sq.lastIndexOf(full);
    let len = full.length;
    if (at < 0) {
      const head = full.slice(0, 80);
      at = sq.lastIndexOf(head);
      len = Math.min(full.length, sq.length - at);
      if (at < 0) return null;
    }
    const endSq = Math.min(at + len, map.length) - 1;
    let rest = src.slice(map[endSq] + 1);
    const next = rest.search(NEXT_USER_RE);
    if (next >= 0) rest = rest.slice(0, next);
    return rest;
  }

  // Muse's own status lines and buttons, never part of a reply.
  const UI_LINE_RE = /^(?:傳送訊息|发送消息|發送訊息|Send(?: a)? message|消息|訊息|Messages?|Muse|連結中[.…。]*|连接中[.…。]*|連線中[.…。]*|Muse\s*正在連結|Muse\s*正在连接|熱身中|热身中|Muse\s*正在熱身|Muse\s*正在热身|Connecting[.…]*|Warming up[.…]*|查看詳情|查看详情|View details|允許一次|允许一次|Allow once|這個網站一律允許|这个网站一律允许|Always allow(?: this site)?|拒絕|拒绝|Deny|再試一次|再试一次|Try again|未確認送達狀態|未确认送达状态|發生錯誤|发生错误|需要(?:批准|核准)\s*[·・].*|Needs? approval\s*[·・].*|聊天|打開聊天和旁聊|打开聊天和旁聊|未讀聊天室|未读聊天室|開啟聊天室和副聊天室|打开聊天室和副聊天室)$/i;

  function cleanReply(rest) {
    if (rest == null) return null;
    let t = String(rest).replace(ASSISTANT_PREFIX_RE, "");
    const lines = t.split("\n").filter((l) => !UI_LINE_RE.test(l.trim()));
    t = lines.join("\n").replace(/[ \t]+\n/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
    return t.slice(0, 12000);
  }

  function textAfterPrompt(text, prompt) {
    return cleanReply(rawAfterPrompt(text, prompt));
  }

  const WARMING_RE = /(?:熱身中|热身中|正在熱身|正在热身|連結中|连接中|連線中|正在連結|正在连接|Warming up|Connecting)/i;
  const SEND_FAILED_RE = /(?:未確認送達|未确认送达|傳送失敗|发送失败|訊息未送出|消息未发送|Failed to send|Not delivered)/i;
  const APPROVAL_RE = /(?:必須完成核可|必须完成核可|必须完成核准|需要批准|需要核准|允許一次|允许一次|Allow once|Needs approval)/i;

  /** One look at the conversation for the batch: whether the prompt is in it, whether Muse
   * is still warming up or connecting, whether sending failed, whether it waits for an
   * approval, and the reply so far (cleaned). */
  window.__museIosPageStatus = function (prompt) {
    const out = { sent: false, warming: false, sendFailed: false, approval: false, reply: "" };
    try {
      const text = chatText(prompt);
      const raw = rawAfterPrompt(text, prompt);
      out.sent = raw != null;
      const scope = raw != null ? raw : text.slice(-600);
      out.warming = WARMING_RE.test(scope);
      // Only the end counts: an approval card or error that was already dealt with can
      // stay higher up in the conversation.
      const tail = raw != null ? raw.slice(-500) : "";
      out.sendFailed = SEND_FAILED_RE.test(tail);
      out.approval = APPROVAL_RE.test(tail);
      out.reply = raw != null ? (cleanReply(raw) || "") : "";
    } catch (_) {}
    return out;
  };

  /** True while Muse shows "warming up" / "connecting" near the end of the page. */
  window.__museIosIsWarming = function () {
    try {
      const root = document.querySelector("main") || document.body;
      const t = String(root ? (root.innerText || root.textContent || "") : "");
      return WARMING_RE.test(t.slice(-600));
    } catch (_) {
      return false;
    }
  };

  /** The reply to this prompt only: the message blocks after it when the page has them,
   * otherwise the page text after the prompt. "" when the prompt is not on the page. */
  window.__museIosReplyAfter = function (prompt) {
    try {
      const needle = String(prompt || "").replace(/\s+/g, "").slice(0, 80);
      if (needle.length < 4) return "";
      const els = leafMessages();
      let at = -1;
      for (let i = els.length - 1; i >= 0; i--) {
        if (String(els[i].innerText || els[i].textContent || "").replace(/\s+/g, "").indexOf(needle) >= 0) { at = i; break; }
      }
      if (at >= 0) {
        const joined = els.slice(at + 1).map((el) => String(el.innerText || el.textContent || "").trim())
          .filter(Boolean).join("\n\n");
        if (joined) return joined.slice(0, 12000);
      }
      return textAfterPrompt(chatText(prompt), prompt) || "";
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
      // No message blocks: the prompt is last when nothing but page chrome follows it.
      return textAfterPrompt(chatText(prompt), prompt) === "";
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
