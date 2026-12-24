(() => {
  // Hot-reload handshake: if a current live instance is already active in this frame, skip;
  // if an orphaned instance from an earlier extension reload exists, it cleans itself up!
  const PING_EVENT = "sp-companion:instance-check";
  const checkDetail = { alive: false };
  document.dispatchEvent(new CustomEvent(PING_EVENT, { detail: checkDetail }));
  if (checkDetail.alive) return;

  const abortController = new AbortController();
  const { signal } = abortController;

  function isRuntimeAlive() {
    try {
      return Boolean(chrome?.runtime?.id);
    } catch (_) {
      return false;
    }
  }

  document.addEventListener(
    PING_EVENT,
    (ev) => {
      if (isRuntimeAlive()) {
        if (ev.detail) ev.detail.alive = true;
      } else {
        teardownAll();
      }
    },
    { signal }
  );

  const SKIP_TAGS = new Set([
    "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "SVG", "PATH",
    "HEAD", "META", "LINK", "TEXTAREA", "INPUT", "SELECT", "OPTION", "IFRAME"
  ]);
  const INPUT_TYPES = new Set(["text", "email", "tel", "search", "url", "number", ""]);

  const IS_TOP_FRAME = (() => {
    try {
      return window === window.top;
    } catch (_) {
      return false;
    }
  })();
  const MASKED_TAB_TITLE = "••••";
  const MASKED_FAVICON_URL =
    "data:image/svg+xml," +
    encodeURIComponent(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16">' +
        '<circle cx="8" cy="8" r="5" fill="#8e8e93" fill-opacity="0.55"/>' +
      "</svg>"
    );

  let state = null;
  let detectors = [];
  let dismissedTexts = new Set();
  let scanScheduled = false;
  let pendingRoots = new Set();
  let originalTitle = "";
  let hasCapturedOriginalTitle = false;
  let lastAppliedTitle = null;
  const savedFaviconAttrs = new WeakMap();
  let headObserver = null;
  let observedHeadEl = null;
  let earlyHeadObserver = null;
  let pickerCleanup = null;
  let drawCleanup = null;

  // Shadow-DOM isolated floating "×" unblur button (impervious to website CSS!)
  let dismissHost = null;
  let dismissHideTimer = null;
  let currentHoverTarget = null;

  const PATTERNS = {
    email: /\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/gi,
    phone: /(?:\+\d{1,3}[\s.-]?)?(?:\(\d{2,5}\)[\s.-]?|\d{2,5}[\s.-])\d{3,5}[\s.-]?\d{2,6}\b/g,
    iban: /\b[A-Z]{2}\d{2}(?:[ ]?[A-Z0-9]{4}){2,7}(?:[ ]?[A-Z0-9]{1,4})?\b/g,
    currency: /(?:(?:[$€£¥]|\b(?:CHF|USD|EUR|GBP))\s?\d(?:[\d.,']*\d)?(?:\s?[kKmMbB]\b)?|\b\d(?:[\d.,']*\d)?(?:\s?[kKmMbB])?\s?(?:[$€£¥]|(?:CHF|USD|EUR|GBP)\b))/g,
    ssn: /\b\d{3}-\d{2}-\d{4}\b/g,
    ipAddress: /\b(?:(?:25[0-5]|2[0-4]\d|[01]?\d\d?)\.){3}(?:25[0-5]|2[0-4]\d|[01]?\d\d?)\b/g,
    url: /\bhttps?:\/\/[^\s<>()"]+/gi,
    secret: /\b(?:(?:AKIA|ASIA)[A-Z0-9]{16}|sk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z\-_]{35}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|Bearer\s+[A-Za-z0-9\-._~+/]+=*)\b|(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)\s*[:=]\s*\S+/gi,
    creditCard: /\b(?:\d[ -]?){13,19}\b/g
  };

  function isSafeRegexPattern(pattern) {
    if (!pattern || pattern.length > 256) return false;
    const groupHasQuantifier = [];
    let escaped = false;
    let inCharClass = false;
    for (let i = 0; i < pattern.length; i++) {
      const ch = pattern[i];
      if (escaped) {
        escaped = false;
        continue;
      }
      if (ch === "\\") {
        escaped = true;
        continue;
      }
      if (inCharClass) {
        if (ch === "]") inCharClass = false;
        continue;
      }
      if (ch === "[") {
        inCharClass = true;
        continue;
      }
      if (ch === "(") {
        groupHasQuantifier.push(false);
        continue;
      }
      if (ch === ")") {
        const innerHadQ = groupHasQuantifier.pop() || false;
        const next = pattern[i + 1];
        let followedByMulti = next === "+" || next === "*";
        if (!followedByMulti && next === "{") {
          const endBrace = pattern.indexOf("}", i + 2);
          if (endBrace !== -1 && endBrace - i <= 18) {
            const spec = pattern.slice(i + 2, endBrace);
            const parts = spec.split(",");
            if (parts.length === 2) {
              followedByMulti = parts[1] === "" || Number(parts[1]) > 1;
            } else if (parts.length === 1) {
              followedByMulti = Number(parts[0]) > 1;
            }
          }
        }
        if (innerHadQ && followedByMulti) return false;
        if ((innerHadQ || followedByMulti) && groupHasQuantifier.length > 0) {
          groupHasQuantifier[groupHasQuantifier.length - 1] = true;
        }
        continue;
      }
      if ((ch === "+" || ch === "*" || ch === "{") && groupHasQuantifier.length > 0) {
        groupHasQuantifier[groupHasQuantifier.length - 1] = true;
      }
    }
    return true;
  }

  // Self-contained stylesheet injected directly into <html> so it ALWAYS applies even on dynamic injection!
  function ensureStylesheet() {
    let styleEl = document.getElementById("sp-companion-styles");
    if (styleEl) return;
    styleEl = document.createElement("style");
    styleEl.id = "sp-companion-styles";
    styleEl.textContent = `
      :root {
        --sp-blur-px: 12px;
      }
      span.sp-redact-span {
        border-radius: 3px;
        transition: filter 120ms ease, background-color 120ms ease, color 120ms ease;
        -webkit-box-decoration-break: clone;
        box-decoration-break: clone;
      }
      /* Frosted Blur Style */
      html[data-sp-active="1"][data-sp-style="blur"] span.sp-redact-span:not([data-sp-peek="1"]):not([data-sp-dismissed="1"]),
      html[data-sp-active="1"][data-sp-style="blur"] [data-sp-manual="1"]:not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="blur"] input[data-sp-input="1"]:not(:focus):not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="blur"] textarea[data-sp-input="1"]:not(:focus):not([data-sp-peek="1"]) {
        filter: blur(var(--sp-blur-px)) !important;
      }
      /* Drawn page-scrolling blur boxes (backdrop-filter blurs anything behind it!) */
      html[data-sp-active="1"][data-sp-style="blur"] div.sp-drawn-box:not([data-sp-peek="1"]) {
        backdrop-filter: blur(calc(var(--sp-blur-px) * 1.25)) !important;
        -webkit-backdrop-filter: blur(calc(var(--sp-blur-px) * 1.25)) !important;
        background: rgba(128, 128, 135, 0.08) !important;
        border: 1px solid rgba(255, 255, 255, 0.16) !important;
      }
      /* Pixelate Style */
      html[data-sp-active="1"][data-sp-style="pixelate"] span.sp-redact-span:not([data-sp-peek="1"]):not([data-sp-dismissed="1"]),
      html[data-sp-active="1"][data-sp-style="pixelate"] [data-sp-manual="1"]:not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="pixelate"] input[data-sp-input="1"]:not(:focus):not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="pixelate"] textarea[data-sp-input="1"]:not(:focus):not([data-sp-peek="1"]) {
        filter: url(#sp-mosaic-svg-filter) !important;
      }
      html[data-sp-active="1"][data-sp-style="pixelate"] div.sp-drawn-box:not([data-sp-peek="1"]) {
        backdrop-filter: blur(calc(var(--sp-blur-px) * 1.4)) !important;
        -webkit-backdrop-filter: blur(calc(var(--sp-blur-px) * 1.4)) !important;
        background: rgba(40, 40, 46, 0.35) !important;
      }
      /* Black Bar Style */
      html[data-sp-active="1"][data-sp-style="bar"] span.sp-redact-span:not([data-sp-peek="1"]):not([data-sp-dismissed="1"]) {
        background-color: #161618 !important;
        color: transparent !important;
        text-shadow: none !important;
        padding: 1px 3px !important;
      }
      html[data-sp-active="1"][data-sp-style="bar"] [data-sp-manual="1"]:not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="bar"] input[data-sp-input="1"]:not(:focus):not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="bar"] textarea[data-sp-input="1"]:not(:focus):not([data-sp-peek="1"]),
      html[data-sp-active="1"][data-sp-style="bar"] div.sp-drawn-box:not([data-sp-peek="1"]) {
        background-color: #161618 !important;
        filter: brightness(0) !important;
      }
      /* Drawn box geometry */
      div.sp-drawn-box {
        position: absolute !important;
        z-index: 2147483640 !important;
        border-radius: 6px !important;
        pointer-events: auto !important;
        transition: backdrop-filter 120ms ease, background-color 120ms ease !important;
      }
      html:not([data-sp-active="1"]) div.sp-drawn-box {
        display: none !important;
      }
      /* Hover-to-Peek Reveal Box */
      html[data-sp-active="1"] [data-sp-peek="1"] {
        filter: none !important;
        backdrop-filter: none !important;
        -webkit-backdrop-filter: none !important;
        background: transparent !important;
        outline: 1.5px dashed rgba(90, 140, 255, 0.85) !important;
        outline-offset: 2px !important;
        border-radius: 4px !important;
      }
      /* Picker & Draw UI */
      [data-sp-pick-hover="1"] {
        outline: 2px solid #3b82f6 !important;
        outline-offset: 2px !important;
        cursor: pointer !important;
      }
      .sp-floating-banner {
        position: fixed !important;
        bottom: 22px !important;
        left: 50% !important;
        transform: translateX(-50%) !important;
        z-index: 2147483647 !important;
        background: rgba(20, 20, 24, 0.92) !important;
        color: #f4f4f6 !important;
        font: 500 12.5px/1.3 -apple-system, BlinkMacSystemFont, system-ui, sans-serif !important;
        padding: 9px 16px !important;
        border-radius: 999px !important;
        border: 1px solid rgba(255, 255, 255, 0.14) !important;
        box-shadow: 0 8px 28px rgba(0, 0, 0, 0.35) !important;
        pointer-events: none !important;
      }
      .sp-draw-canvas {
        position: fixed !important;
        inset: 0 !important;
        z-index: 2147483646 !important;
        cursor: crosshair !important;
        background: rgba(0, 0, 0, 0.08) !important;
      }
      .sp-draw-preview {
        position: fixed !important;
        border: 1.5px dashed #ffffff !important;
        background: rgba(255, 255, 255, 0.14) !important;
        border-radius: 6px !important;
        pointer-events: none !important;
      }
    `;
    (document.head || document.documentElement).appendChild(styleEl);
  }

  function luhnValid(str) {
    const digits = str.replace(/\D/g, "");
    if (digits.length < 13 || digits.length > 19) return false;
    let sum = 0;
    let alt = false;
    for (let i = digits.length - 1; i >= 0; i--) {
      let n = digits.charCodeAt(i) - 48;
      if (alt) {
        n *= 2;
        if (n > 9) n -= 9;
      }
      sum += n;
      alt = !alt;
    }
    return sum % 10 === 0;
  }

  function escapeRegex(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  }

  function rebuildDetectors() {
    detectors = [];
    if (!state?.current) return;
    const enabled = new Set(state.current.enabledCategories || []);
    const terms = (state.current.userTerms || [])
      .map((t) => t.trim())
      .filter(Boolean)
      .sort((a, b) => b.length - a.length);

    if (enabled.has("userTerm") && terms.length > 0) {
      const allowInside = state.current.matchInsideWords !== false;
      const parts = terms.map((term) =>
        allowInside && term.length >= 4 ? escapeRegex(term) : `\\b${escapeRegex(term)}\\b`
      );
      if (parts.length > 0) {
        detectors.push({ rx: new RegExp(parts.join("|"), "gi") });
      }
    }

    for (const [cat, rx] of Object.entries(PATTERNS)) {
      if (!enabled.has(cat)) continue;
      detectors.push({
        rx: new RegExp(rx.source, rx.flags),
        validate: cat === "creditCard" ? luhnValid : null
      });
    }

    // User-defined custom regular expressions synced from ScreenPrivacy.app
    const customList = Array.isArray(state.current.customRegexes) ? state.current.customRegexes : [];
    for (const rule of customList) {
      if (!rule || rule.isEnabled === false) continue;
      const pattern = (rule.pattern || "").trim();
      if (!isSafeRegexPattern(pattern)) continue;
      try {
        const flags = rule.isCaseInsensitive === false ? "g" : "gi";
        detectors.push({ rx: new RegExp(pattern, flags), validate: null });
      } catch (_) {}
    }
  }

  function ensureMosaicSVGFilter(blockSize) {
    const size = Math.max(5, Math.round(blockSize));
    let svg = document.getElementById("sp-mosaic-svg-root");
    if (!svg && document.documentElement) {
      svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
      svg.id = "sp-mosaic-svg-root";
      svg.setAttribute("width", "0");
      svg.setAttribute("height", "0");
      svg.style.cssText = "position:fixed;width:0;height:0;pointer-events:none;opacity:0;";
      document.documentElement.appendChild(svg);
    }
    if (!svg) return;
    const r = Math.max(2, Math.floor(size / 2));
    svg.innerHTML = `<defs><filter id="sp-mosaic-svg-filter" x="0" y="0" width="100%" height="100%"><feFlood x="${r}" y="${r}" height="1" width="1"/><feComposite width="${size}" height="${size}"/><feTile result="a"/><feComposite in="SourceGraphic" in2="a" operator="in"/><feMorphology operator="dilate" radius="${r}"/></filter></defs>`;
  }

  function applyRootAttributes() {
    ensureStylesheet();
    const root = document.documentElement;
    if (!root || !state) return;

    root.setAttribute("data-sp-active", state.isActive ? "1" : "0");
    const style = state.current?.blurStyle || "blur";
    root.setAttribute("data-sp-style", style);

    const intensity = Number(state.current?.blurIntensity || 22);
    // Crisp strong blur radius (minimum 7px so text is always unreadable even at low slider settings!)
    const blurPx = Math.max(7, Math.round(intensity * 0.55));
    root.style.setProperty("--sp-blur-px", `${blurPx}px`);

    if (style === "pixelate") {
      ensureMosaicSVGFilter(Math.max(6, Math.round(intensity * 0.42)));
    }
    ensureHeadObserver();
    syncDocumentTitle();
    syncDocumentFavicon();
  }

  function findMergedSpans(text) {
    if (!text || text.length < 2 || text.length > 50000 || detectors.length === 0) return [];
    const raw = [];
    for (const det of detectors) {
      det.rx.lastIndex = 0;
      let m;
      let matchCount = 0;
      while ((m = det.rx.exec(text)) !== null) {
        const val = m[0];
        if (!val) {
          det.rx.lastIndex++;
          continue;
        }
        if (dismissedTexts.has(val.toLowerCase())) continue;
        if (det.validate && !det.validate(val)) continue;
        raw.push([m.index, m.index + val.length]);
        if (++matchCount >= 150) break;
      }
    }
    if (raw.length === 0) return [];

    raw.sort((a, b) => a[0] - b[0] || b[1] - a[1]);
    const merged = [raw[0]];
    for (let i = 1; i < raw.length; i++) {
      const prev = merged[merged.length - 1];
      const cur = raw[i];
      if (cur[0] <= prev[1]) {
        prev[1] = Math.max(prev[1], cur[1]);
      } else {
        const between = text.slice(prev[1], cur[0]);
        if (between.length <= 3 && /^[\s·•\-–:/,;|]+$/.test(between)) {
          prev[1] = cur[1];
        } else {
          merged.push(cur);
        }
      }
    }
    return merged;
  }

  // Shadow-DOM isolated floating "×" dismiss button on hover
  function ensureDismissButton() {
    if (dismissHost && dismissHost.isConnected) return dismissHost;
    dismissHost = document.createElement("div");
    dismissHost.style.cssText = "position:fixed;z-index:2147483647;display:none;width:20px;height:20px;pointer-events:auto;";
    const shadow = dismissHost.attachShadow({ mode: "open" });
    shadow.innerHTML = `
      <style>
        button {
          all: unset;
          width: 20px;
          height: 20px;
          border-radius: 50%;
          background: rgba(22, 22, 26, 0.92);
          color: #e5e7eb;
          border: 1px solid rgba(255,255,255,0.22);
          box-shadow: 0 2px 8px rgba(0,0,0,0.4);
          display: flex;
          align-items: center;
          justify-content: center;
          font: 600 11px/1 system-ui, sans-serif;
          cursor: pointer;
        }
        button:hover {
          background: #ef4444;
          border-color: #ef4444;
          color: #ffffff;
        }
      </style>
      <button type="button" title="Unblur this">✕</button>
    `;
    const btn = shadow.querySelector("button");
    dismissHost.addEventListener("mouseenter", () => {
      clearTimeout(dismissHideTimer);
    });
    dismissHost.addEventListener("mouseleave", () => {
      scheduleHideDismissButton();
    });
    btn.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation();
      const target = currentHoverTarget;
      dismissHost.style.display = "none";
      if (!target) return;

      if (target.classList?.contains("sp-drawn-box")) {
        removeDrawnBox(target);
      } else if (target.getAttribute("data-sp-manual") === "1") {
        removeManualElement(target);
      } else if (target.classList?.contains("sp-redact-span")) {
        target.setAttribute("data-sp-dismissed", "1");
        target.removeAttribute("data-sp-peek");
      } else if (target.hasAttribute("data-sp-input")) {
        target.removeAttribute("data-sp-input");
        target.setAttribute("data-sp-input-dismissed", "1");
      }
    });
    document.documentElement.appendChild(dismissHost);
    return dismissHost;
  }

  function showDismissButtonFor(el) {
    if (!state?.isActive) return;
    clearTimeout(dismissHideTimer);
    currentHoverTarget = el;
    const host = ensureDismissButton();
    const r = el.getBoundingClientRect();
    host.style.top = `${Math.max(2, r.top - 8)}px`;
    host.style.left = `${Math.min(window.innerWidth - 24, Math.max(2, r.right - 6))}px`;
    host.style.display = "block";
  }

  function scheduleHideDismissButton() {
    clearTimeout(dismissHideTimer);
    dismissHideTimer = setTimeout(() => {
      if (dismissHost) dismissHost.style.display = "none";
      currentHoverTarget = null;
    }, 380);
  }

  function attachInteractiveBlurHandlers(el) {
    if (el.__spAttached) return;
    el.__spAttached = true;
    let peekTimer = null;

    el.addEventListener("pointerenter", () => {
      if (!state?.isActive) return;
      showDismissButtonFor(el);
      if (state?.current?.hoverRevealEnabled) {
        const delayMs = Math.max(120, Number(state.current.hoverRevealDelay || 0.45) * 1000);
        clearTimeout(peekTimer);
        peekTimer = setTimeout(() => {
          el.setAttribute("data-sp-peek", "1");
        }, delayMs);
      }
    });

    el.addEventListener("pointerleave", () => {
      clearTimeout(peekTimer);
      el.removeAttribute("data-sp-peek");
      scheduleHideDismissButton();
    });
  }

  function processTextNode(node) {
    const parent = node.parentElement;
    if (!parent || SKIP_TAGS.has(parent.tagName)) return;
    if (parent.closest("span.sp-redact-span") || parent.isContentEditable) return;

    const text = node.nodeValue;
    if (!text || !text.trim()) return;

    const spans = findMergedSpans(text);
    if (spans.length === 0) return;

    const frag = document.createDocumentFragment();
    let cursor = 0;
    for (const [start, end] of spans) {
      if (start > cursor) {
        frag.appendChild(document.createTextNode(text.slice(cursor, start)));
      }
      const span = document.createElement("span");
      span.className = "sp-redact-span";
      span.textContent = text.slice(start, end);
      attachInteractiveBlurHandlers(span);
      frag.appendChild(span);
      cursor = end;
    }
    if (cursor < text.length) {
      frag.appendChild(document.createTextNode(text.slice(cursor)));
    }
    if (node.parentNode) {
      node.parentNode.replaceChild(frag, node);
    }
  }

  function scanInputs(root) {
    if (!root.querySelectorAll) return;
    const fields = root.querySelectorAll("input:not([data-sp-input-dismissed='1']), textarea:not([data-sp-input-dismissed='1'])");
    for (const field of fields) {
      if (field.tagName === "INPUT" && !INPUT_TYPES.has((field.type || "").toLowerCase())) continue;
      const val = `${field.value || ""} ${field.placeholder || ""}`.trim();
      if (val && findMergedSpans(val).length > 0) {
        if (field.getAttribute("data-sp-input") !== "1") {
          field.setAttribute("data-sp-input", "1");
          attachInteractiveBlurHandlers(field);
        }
      } else if (field.hasAttribute("data-sp-input")) {
        field.removeAttribute("data-sp-input");
      }
    }
  }

  function scanSubtree(root) {
    if (!root || !state || detectors.length === 0) return;

    if (root.nodeType === Node.TEXT_NODE) {
      processTextNode(root);
      return;
    }
    if (root.nodeType !== Node.ELEMENT_NODE && root.nodeType !== Node.DOCUMENT_FRAGMENT_NODE) return;
    if (root.tagName && (SKIP_TAGS.has(root.tagName) || root.classList?.contains("sp-redact-span"))) return;

    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    const textNodes = [];
    const shadowRoots = [];
    let cur;
    while ((cur = walker.nextNode())) {
      if (cur.nodeType === Node.TEXT_NODE) {
        textNodes.push(cur);
      } else if (cur.shadowRoot) {
        shadowRoots.push(cur.shadowRoot);
      }
    }
    for (const tn of textNodes) {
      processTextNode(tn);
    }
    scanInputs(root);
    for (const sr of shadowRoots) {
      scanSubtree(sr);
    }
  }

  function unwrapExistingRedactions(root = document.body) {
    if (!root || !root.querySelectorAll) return;
    const spans = Array.from(root.querySelectorAll("span.sp-redact-span, sp-redact"));
    const parents = new Set();
    for (const sp of spans) {
      const p = sp.parentNode;
      if (!p) continue;
      p.replaceChild(document.createTextNode(sp.textContent || ""), sp);
      parents.add(p);
    }
    for (const p of parents) {
      p.normalize();
    }
    for (const inp of root.querySelectorAll("[data-sp-input='1']")) {
      inp.removeAttribute("data-sp-input");
    }
  }

  function syncDocumentTitle() {
    if (!IS_TOP_FRAME) return;

    // If we wrote document.title at document_start before the HTML parser added <title>,
    // capture the real page title from any newly parsed <title> element and deduplicate.
    if (document.head) {
      const titleEls = Array.from(document.head.querySelectorAll("title"));
      if (titleEls.length > 1) {
        for (const el of titleEls) {
          const txt = el.textContent || "";
          if (txt && txt !== lastAppliedTitle && txt !== MASKED_TAB_TITLE) {
            originalTitle = txt;
            hasCapturedOriginalTitle = true;
          }
        }
        for (let i = 1; i < titleEls.length; i++) {
          titleEls[i].remove();
        }
      }
    }

    const cur = document.title || "";
    if (cur !== lastAppliedTitle) {
      if (cur !== "" || document.readyState !== "loading") {
        originalTitle = cur;
        hasCapturedOriginalTitle = true;
      }
    }

    if (!state?.isActive) {
      if (lastAppliedTitle !== null && cur === lastAppliedTitle) {
        const restore = hasCapturedOriginalTitle ? originalTitle : "";
        if (cur !== restore) document.title = restore;
      }
      lastAppliedTitle = null;
      return;
    }

    if (state.current?.hideBrowserTabNames) {
      lastAppliedTitle = MASKED_TAB_TITLE;
      if (cur !== MASKED_TAB_TITLE) {
        document.title = MASKED_TAB_TITLE;
      }
      return;
    }

    if (detectors.length > 0 && originalTitle) {
      const spans = findMergedSpans(originalTitle);
      if (spans.length > 0) {
        let out = "";
        let cursor = 0;
        for (const [s, e] of spans) {
          out += originalTitle.slice(cursor, s) + "••••";
          cursor = e;
        }
        out += originalTitle.slice(cursor);
        lastAppliedTitle = out;
        if (cur !== out) {
          document.title = out;
        }
        return;
      }
    }

    if (lastAppliedTitle !== null && cur === lastAppliedTitle) {
      const restore = hasCapturedOriginalTitle ? originalTitle : "";
      if (cur !== restore) document.title = restore;
    }
    lastAppliedTitle = null;
  }

  function isFaviconLink(el) {
    if (!el || el.tagName !== "LINK") return false;
    if (el.hasAttribute("data-sp-favicon")) return false;
    const rel = (el.getAttribute("rel") || "").toLowerCase().trim();
    if (!rel) return false;
    return rel.split(/\s+/).includes("icon");
  }

  function restoreFavicons() {
    if (!IS_TOP_FRAME) return;
    const maskedLinks = Array.from(document.querySelectorAll('link[data-sp-favicon-masked="1"]'));
    for (const link of maskedLinks) {
      const saved = savedFaviconAttrs.get(link);
      link.removeAttribute("data-sp-favicon-masked");
      if (saved) {
        if (saved.type === null) link.removeAttribute("type");
        else link.setAttribute("type", saved.type);
        if (saved.sizes === null) link.removeAttribute("sizes");
        else link.setAttribute("sizes", saved.sizes);
        if (saved.href === null) link.removeAttribute("href");
        else link.setAttribute("href", saved.href);
        savedFaviconAttrs.delete(link);
      }
    }

    const injected = document.querySelector('link[data-sp-favicon="1"]');
    if (injected) {
      const pageLinks = Array.from(document.querySelectorAll("link[rel]")).filter(isFaviconLink);
      if (pageLinks.length === 0 && (location.protocol === "http:" || location.protocol === "https:")) {
        injected.setAttribute("data-sp-favicon", "restore");
        injected.removeAttribute("type");
        injected.setAttribute("href", `${location.origin}/favicon.ico`);
        setTimeout(() => {
          if (injected.isConnected && injected.getAttribute("data-sp-favicon") === "restore") {
            injected.remove();
          }
        }, 300);
      } else {
        injected.remove();
      }
    }
  }

  function syncDocumentFavicon() {
    if (!IS_TOP_FRAME) return;
    const head = document.head;
    if (!head) return;

    const shouldHide = Boolean(state?.isActive && state?.current?.hideBrowserTabIcons);
    if (!shouldHide) {
      restoreFavicons();
      return;
    }

    const restoreLink = head.querySelector('link[data-sp-favicon="restore"]');
    if (restoreLink) restoreLink.remove();

    const pageLinks = Array.from(document.querySelectorAll("link[rel]")).filter(isFaviconLink);
    for (const link of pageLinks) {
      const curHref = link.getAttribute("href");
      if (curHref !== MASKED_FAVICON_URL) {
        const prevSaved = savedFaviconAttrs.get(link);
        const alreadyMasked = link.getAttribute("data-sp-favicon-masked") === "1";
        const curType = link.getAttribute("type");
        const curSizes = link.getAttribute("sizes");
        savedFaviconAttrs.set(link, {
          href: curHref,
          type: alreadyMasked && prevSaved && curType === "image/svg+xml" ? prevSaved.type : curType,
          sizes: alreadyMasked && prevSaved && curSizes === null ? prevSaved.sizes : curSizes
        });
        link.setAttribute("href", MASKED_FAVICON_URL);
        link.setAttribute("type", "image/svg+xml");
        link.removeAttribute("sizes");
        link.setAttribute("data-sp-favicon-masked", "1");
      } else if (link.getAttribute("data-sp-favicon-masked") !== "1") {
        link.setAttribute("data-sp-favicon-masked", "1");
      }
    }

    let injected = head.querySelector('link[data-sp-favicon="1"]');
    if (pageLinks.length === 0) {
      if (!injected) {
        injected = document.createElement("link");
        injected.setAttribute("rel", "icon");
        injected.setAttribute("type", "image/svg+xml");
        injected.setAttribute("data-sp-favicon", "1");
        injected.setAttribute("href", MASKED_FAVICON_URL);
        head.appendChild(injected);
      } else if (injected.getAttribute("href") !== MASKED_FAVICON_URL) {
        injected.setAttribute("href", MASKED_FAVICON_URL);
      }
    } else if (injected) {
      injected.remove();
    }
  }

  function ensureHeadObserver() {
    if (!IS_TOP_FRAME) return;
    const head = document.head;
    if (!head) {
      if (!earlyHeadObserver && document.documentElement) {
        earlyHeadObserver = new MutationObserver(() => {
          if (document.head) {
            earlyHeadObserver.disconnect();
            earlyHeadObserver = null;
            ensureHeadObserver();
            syncDocumentTitle();
            syncDocumentFavicon();
          }
        });
        earlyHeadObserver.observe(document.documentElement, { childList: true });
      }
      return;
    }
    if (observedHeadEl === head) return;
    if (earlyHeadObserver) {
      earlyHeadObserver.disconnect();
      earlyHeadObserver = null;
    }
    if (headObserver) headObserver.disconnect();
    observedHeadEl = head;

    headObserver = new MutationObserver((mutations) => {
      if (!isRuntimeAlive()) {
        teardownAll();
        return;
      }
      let titleTouched = false;
      let faviconTouched = false;
      for (const m of mutations) {
        if (m.target?.tagName === "TITLE" || m.target?.parentElement?.tagName === "TITLE") {
          titleTouched = true;
        } else if (m.type === "attributes" && m.target?.tagName === "LINK") {
          if (isFaviconLink(m.target)) faviconTouched = true;
        } else if (m.type === "childList") {
          for (const added of m.addedNodes) {
            if (added.tagName === "TITLE") titleTouched = true;
            else if (isFaviconLink(added)) faviconTouched = true;
          }
          for (const removed of m.removedNodes) {
            if (removed.tagName === "TITLE") titleTouched = true;
            else if (isFaviconLink(removed)) faviconTouched = true;
          }
        }
      }
      if (titleTouched) syncDocumentTitle();
      if (faviconTouched) syncDocumentFavicon();
    });

    headObserver.observe(head, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ["href", "rel"]
    });
  }

  // ── Page-Relative Drawn Blur Boxes (scroll natively with the webpage!) ──
  function drawnStorageKey() {
    return `spDrawnBoxes:${location.hostname}${location.pathname}`;
  }

  function manualStorageKey() {
    return `spManual:${location.hostname}`;
  }

  function createDrawnBoxDOM(rectData, save = false) {
    if (!document.body) return;
    const box = document.createElement("div");
    box.className = "sp-drawn-box";
    box.style.left = `${rectData.x}px`;
    box.style.top = `${rectData.y}px`;
    box.style.width = `${rectData.w}px`;
    box.style.height = `${rectData.h}px`;
    box.__spRectData = rectData;
    attachInteractiveBlurHandlers(box);
    document.body.appendChild(box);

    if (save) {
      saveDrawnBoxesToStorage();
    }
  }

  async function saveDrawnBoxesToStorage() {
    const rects = Array.from(document.querySelectorAll("div.sp-drawn-box"))
      .map((b) => b.__spRectData)
      .filter(Boolean);
    const key = drawnStorageKey();
    if (rects.length === 0) {
      await chrome.storage.local.remove(key);
    } else {
      await chrome.storage.local.set({ [key]: rects });
    }
  }

  function removeDrawnBox(box) {
    box.remove();
    saveDrawnBoxesToStorage();
  }

  async function restoreDrawnBoxes() {
    if (!document.body) return;
    const key = drawnStorageKey();
    const res = await chrome.storage.local.get(key);
    const rects = res[key] || [];
    const existing = document.querySelectorAll("div.sp-drawn-box");
    if (existing.length > 0 || rects.length === 0) return;
    for (const r of rects) {
      createDrawnBoxDOM(r, false);
    }
  }

  function startDrawBoxMode() {
    if (drawCleanup) drawCleanup();
    if (pickerCleanup) pickerCleanup();

    const canvas = document.createElement("div");
    canvas.className = "sp-draw-canvas";
    const banner = document.createElement("div");
    banner.className = "sp-floating-banner";
    banner.textContent = "Drag over any image, chart, or section to blur  ·  Esc to cancel";
    document.documentElement.appendChild(canvas);
    document.documentElement.appendChild(banner);

    let startX = 0;
    let startY = 0;
    let preview = null;

    function cleanup() {
      canvas.remove();
      banner.remove();
      if (preview) preview.remove();
      window.removeEventListener("keydown", onKey, true);
      drawCleanup = null;
    }
    drawCleanup = cleanup;

    function onKey(e) {
      if (e.key === "Escape") {
        e.preventDefault();
        cleanup();
      }
    }
    window.addEventListener("keydown", onKey, true);

    canvas.addEventListener("mousedown", (e) => {
      e.preventDefault();
      startX = e.clientX;
      startY = e.clientY;
      preview = document.createElement("div");
      preview.className = "sp-draw-preview";
      document.documentElement.appendChild(preview);

      function onMove(ev) {
        if (!preview) return;
        const x = Math.min(startX, ev.clientX);
        const y = Math.min(startY, ev.clientY);
        const w = Math.abs(ev.clientX - startX);
        const h = Math.abs(ev.clientY - startY);
        preview.style.left = `${x}px`;
        preview.style.top = `${y}px`;
        preview.style.width = `${w}px`;
        preview.style.height = `${h}px`;
      }

      function onUp(ev) {
        window.removeEventListener("mousemove", onMove, true);
        window.removeEventListener("mouseup", onUp, true);
        const vx = Math.min(startX, ev.clientX);
        const vy = Math.min(startY, ev.clientY);
        const vw = Math.abs(ev.clientX - startX);
        const vh = Math.abs(ev.clientY - startY);
        cleanup();

        if (vw >= 12 && vh >= 12) {
          createDrawnBoxDOM(
            {
              x: Math.round(vx + window.scrollX),
              y: Math.round(vy + window.scrollY),
              w: Math.round(vw),
              h: Math.round(vh)
            },
            true
          );
        }
      }

      window.addEventListener("mousemove", onMove, true);
      window.addEventListener("mouseup", onUp, true);
    });
  }

  // ── Click-to-Blur Any Page Element ──
  function cssPathFor(el) {
    if (el.id) return `#${CSS.escape(el.id)}`;
    const parts = [];
    let cur = el;
    while (cur && cur.nodeType === 1 && cur !== document.body && parts.length < 5) {
      let part = cur.tagName.toLowerCase();
      const parent = cur.parentElement;
      if (parent) {
        const siblings = Array.from(parent.children).filter((c) => c.tagName === cur.tagName);
        if (siblings.length > 1) part += `:nth-of-type(${siblings.indexOf(cur) + 1})`;
      }
      parts.unshift(part);
      cur = parent;
    }
    return parts.join(" > ");
  }

  async function removeManualElement(el) {
    el.removeAttribute("data-sp-manual");
    const sel = cssPathFor(el);
    const key = manualStorageKey();
    const stored = await chrome.storage.local.get(key);
    const list = (stored[key] || []).filter((s) => s !== sel);
    if (list.length === 0) await chrome.storage.local.remove(key);
    else await chrome.storage.local.set({ [key]: list });
  }

  async function restoreManualElements() {
    const key = manualStorageKey();
    const stored = await chrome.storage.local.get(key);
    for (const sel of stored[key] || []) {
      try {
        for (const el of document.querySelectorAll(sel)) {
          if (el.getAttribute("data-sp-manual") !== "1") {
            el.setAttribute("data-sp-manual", "1");
            attachInteractiveBlurHandlers(el);
          }
        }
      } catch (_) {}
    }
  }

  function startElementPicker() {
    if (pickerCleanup) pickerCleanup();
    if (drawCleanup) drawCleanup();

    const banner = document.createElement("div");
    banner.className = "sp-floating-banner";
    banner.textContent = "Click any image, avatar, chart, or card to blur  ·  Esc to cancel";
    document.documentElement.appendChild(banner);
    let hoverEl = null;

    function cleanup() {
      if (hoverEl) hoverEl.removeAttribute("data-sp-pick-hover");
      banner.remove();
      window.removeEventListener("mouseover", onOver, true);
      window.removeEventListener("click", onClick, true);
      window.removeEventListener("keydown", onKey, true);
      pickerCleanup = null;
    }
    pickerCleanup = cleanup;

    function onOver(e) {
      const t = e.target;
      if (!t || t === banner || t === document.documentElement || t === document.body) return;
      if (hoverEl && hoverEl !== t) hoverEl.removeAttribute("data-sp-pick-hover");
      hoverEl = t;
      t.setAttribute("data-sp-pick-hover", "1");
    }

    async function onClick(e) {
      e.preventDefault();
      e.stopPropagation();
      const target = hoverEl || e.target;
      cleanup();
      if (!target || target === document.body || target === document.documentElement) return;

      if (target.getAttribute("data-sp-manual") === "1") {
        await removeManualElement(target);
      } else {
        target.setAttribute("data-sp-manual", "1");
        attachInteractiveBlurHandlers(target);
        const key = manualStorageKey();
        const stored = await chrome.storage.local.get(key);
        const set = new Set(stored[key] || []);
        const sel = cssPathFor(target);
        if (sel) set.add(sel);
        await chrome.storage.local.set({ [key]: Array.from(set) });
      }
    }

    function onKey(e) {
      if (e.key === "Escape") {
        e.preventDefault();
        cleanup();
      }
    }

    window.addEventListener("mouseover", onOver, true);
    window.addEventListener("click", onClick, true);
    window.addEventListener("keydown", onKey, true);
  }

  async function clearAllManualOnPage() {
    await chrome.storage.local.remove([manualStorageKey(), drawnStorageKey()]);
    for (const el of document.querySelectorAll("[data-sp-manual='1']")) {
      el.removeAttribute("data-sp-manual");
    }
    for (const box of document.querySelectorAll("div.sp-drawn-box")) {
      box.remove();
    }
  }

  function fullRescan() {
    applyRootAttributes();
    if (!document.body) return;
    unwrapExistingRedactions(document.body);
    rebuildDetectors();
    scanSubtree(document.body);
    restoreManualElements();
    restoreDrawnBoxes();
  }

  function scheduleIncrementalScan(node) {
    pendingRoots.add(node);
    if (scanScheduled) return;
    scanScheduled = true;
    requestAnimationFrame(() => {
      scanScheduled = false;
      const roots = Array.from(pendingRoots);
      pendingRoots.clear();
      for (const r of roots) {
        if (r.isConnected) scanSubtree(r);
      }
      restoreManualElements();
    });
  }

  const observer = new MutationObserver((mutations) => {
    if (!isRuntimeAlive()) {
      teardownAll();
      return;
    }
    for (const m of mutations) {
      if (m.target?.tagName === "TITLE" || m.target?.parentElement?.tagName === "TITLE") {
        syncDocumentTitle();
        continue;
      }
      if (m.type === "characterData" && m.target) {
        if (!m.target.parentElement?.closest("span.sp-redact-span")) {
          scheduleIncrementalScan(m.target);
        }
      } else if (m.type === "childList") {
        for (const added of m.addedNodes) {
          if (
            added.classList?.contains("sp-redact-span") ||
            added.classList?.contains("sp-drawn-box") ||
            added.id === "sp-companion-styles" ||
            added.id === "sp-mosaic-svg-root" ||
            added.hasAttribute?.("data-sp-favicon") ||
            added === dismissHost
          ) {
            continue;
          }
          if (added.tagName === "HEAD") {
            ensureHeadObserver();
            syncDocumentTitle();
            syncDocumentFavicon();
            continue;
          }
          if (IS_TOP_FRAME && isFaviconLink(added)) {
            syncDocumentFavicon();
            continue;
          }
          scheduleIncrementalScan(added);
        }
      }
    }
  });

  document.addEventListener(
    "input",
    (e) => {
      const t = e.target;
      if (t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA")) {
        scanInputs(t.parentElement || document);
      }
    },
    { capture: true, signal }
  );

  let prevConfigKey = "";
  function applyState(nextState) {
    if (!nextState) return;
    const configKey = JSON.stringify({
      terms: nextState.current?.userTerms,
      regexes: nextState.current?.customRegexes,
      cats: nextState.current?.enabledCategories,
      inside: nextState.current?.matchInsideWords
    });
    const rulesChanged = configKey !== prevConfigKey;
    prevConfigKey = configKey;
    state = nextState;

    if (rulesChanged) {
      if (document.body) {
        fullRescan();
      } else {
        rebuildDetectors();
        applyRootAttributes();
      }
    } else {
      applyRootAttributes();
    }
  }

  function teardownAll() {
    observer.disconnect();
    if (headObserver) {
      headObserver.disconnect();
      headObserver = null;
      observedHeadEl = null;
    }
    if (earlyHeadObserver) {
      earlyHeadObserver.disconnect();
      earlyHeadObserver = null;
    }
    if (IS_TOP_FRAME && lastAppliedTitle !== null && document.title === lastAppliedTitle) {
      document.title = hasCapturedOriginalTitle ? originalTitle : "";
      lastAppliedTitle = null;
    }
    restoreFavicons();
    abortController.abort();
    if (pickerCleanup) pickerCleanup();
    if (drawCleanup) drawCleanup();
    if (dismissHost) dismissHost.remove();
    if (document.body) unwrapExistingRedactions(document.body);
    document.querySelectorAll("div.sp-drawn-box").forEach((b) => b.remove());
  }

  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (msg.type === "SP_PING") {
      sendResponse({ alive: true });
      return;
    }
    if (msg.type === "SP_STATE_UPDATED") {
      applyState(msg.state);
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "SP_START_PICKER") {
      startElementPicker();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "SP_START_DRAW") {
      startDrawBoxMode();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "SP_CLEAR_MANUAL") {
      clearAllManualOnPage().then(() => sendResponse({ ok: true }));
      return true;
    }
    if (msg.type === "SP_COUNT_MANUAL") {
      const c =
        document.querySelectorAll("[data-sp-manual='1']").length +
        document.querySelectorAll("div.sp-drawn-box").length;
      sendResponse({ count: c });
      return;
    }
  });

  function boot() {
    ensureStylesheet();
    ensureHeadObserver();

    // Apply cached local state immediately (<1ms) so tab titles/icons & blurs never flash on load!
    chrome.storage.local.get("spState", (res) => {
      if (res?.spState && !state) applyState(res.spState);
    });
    chrome.runtime.sendMessage({ type: "SP_GET_STATE" }, (initial) => {
      if (!chrome.runtime.lastError && initial) {
        applyState(initial);
      }
    });

    if (document.body) {
      observer.observe(document.documentElement, {
        childList: true,
        subtree: true,
        characterData: true
      });
    } else {
      document.addEventListener(
        "DOMContentLoaded",
        () => {
          ensureHeadObserver();
          fullRescan();
          observer.observe(document.documentElement, {
            childList: true,
            subtree: true,
            characterData: true
          });
        },
        { once: true, signal }
      );
    }
  }

  boot();
})();
