#!/usr/bin/env node
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, "..");
const extDir = path.join(root, "BrowserExtension");

// 1. Validate manifest.json structure
const manifest = JSON.parse(fs.readFileSync(path.join(extDir, "manifest.json"), "utf8"));
assert.equal(manifest.manifest_version, 3, "Extension must use Manifest V3");
assert.ok(manifest.version && /^\d+\.\d+\.\d+$/.test(manifest.version), "Valid semver version required");
assert.ok(manifest.commands?.["toggle-tab-privacy"], "toggle-tab-privacy command registered");

// 2. DOM state-machine tests for content.js (native tab title & favicon masking + SPA updates + restore)
function makeMockEnv({ initialTitle = "Inbox (3) - Secret Client", initialLinks = [] } = {}) {
  let msgHandler = null;
  let storedState = null;
  const observers = [];

  class MockNode {
    constructor(tagName) {
      this.tagName = tagName ? tagName.toUpperCase() : undefined;
      this.nodeType = tagName ? 1 : 3;
      this.attrs = new Map();
      this.children = [];
      this.parentNode = null;
      this.parentElement = null;
      this._textContent = "";
      this.style = { setProperty() {}, cssText: "" };
      this.classList = { contains: () => false };
    }
    get textContent() { return this._textContent; }
    set textContent(v) {
      this._textContent = String(v);
      notifyObservers(this, { type: "characterData", target: this, addedNodes: [], removedNodes: [] });
    }
    getAttribute(k) { return this.attrs.has(k) ? this.attrs.get(k) : null; }
    hasAttribute(k) { return this.attrs.has(k); }
    setAttribute(k, v) {
      this.attrs.set(k, String(v));
      notifyObservers(this, { type: "attributes", target: this, attributeName: k, addedNodes: [], removedNodes: [] });
    }
    removeAttribute(k) {
      this.attrs.delete(k);
      notifyObservers(this, { type: "attributes", target: this, attributeName: k, addedNodes: [], removedNodes: [] });
    }
    appendChild(child) {
      child.parentNode = this;
      child.parentElement = this;
      this.children.push(child);
      notifyObservers(this, { type: "childList", target: this, addedNodes: [child], removedNodes: [] });
      return child;
    }
    remove() {
      if (!this.parentNode) return;
      const p = this.parentNode;
      p.children = p.children.filter((c) => c !== this);
      this.parentNode = null;
      this.parentElement = null;
      notifyObservers(p, { type: "childList", target: p, addedNodes: [], removedNodes: [this] });
    }
    get isConnected() {
      let c = this;
      while (c) { if (c === docEl) return true; c = c.parentNode; }
      return false;
    }
    querySelectorAll(sel) {
      const out = [];
      const walk = (n) => {
        for (const c of n.children) {
          if (matches(c, sel)) out.push(c);
          walk(c);
        }
      };
      walk(this);
      return out;
    }
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  }

  function matches(el, sel) {
    if (sel === "title") return el.tagName === "TITLE";
    if (sel === "link[rel]") return el.tagName === "LINK" && el.hasAttribute("rel");
    if (sel === 'link[data-sp-favicon-masked="1"]') return el.tagName === "LINK" && el.getAttribute("data-sp-favicon-masked") === "1";
    if (sel === 'link[data-sp-favicon="1"]') return el.tagName === "LINK" && el.getAttribute("data-sp-favicon") === "1";
    if (sel === 'link[data-sp-favicon="restore"]') return el.tagName === "LINK" && el.getAttribute("data-sp-favicon") === "restore";
    return false;
  }

  function notifyObservers(target, record) {
    for (const obs of observers) {
      if (!obs.active) continue;
      if (record.type === "attributes") {
        if (!obs.opts?.attributes) continue;
        if (obs.opts.attributeFilter && !obs.opts.attributeFilter.includes(record.attributeName)) continue;
      }
      if (record.type === "characterData" && !obs.opts?.characterData) continue;
      if (record.type === "childList" && !obs.opts?.childList) continue;
      let cur = target;
      while (cur) {
        if (cur === obs.target) {
          obs.cb([record]);
          break;
        }
        if (!obs.opts?.subtree) break;
        cur = cur.parentNode;
      }
    }
  }

  const docEl = new MockNode("HTML");
  const head = new MockNode("HEAD");
  const body = new MockNode("BODY");
  docEl.appendChild(head);
  docEl.appendChild(body);

  if (initialTitle !== null) {
    const t = new MockNode("TITLE");
    t._textContent = initialTitle;
    head.appendChild(t);
  }
  for (const cfg of initialLinks) {
    const l = new MockNode("LINK");
    for (const [k, v] of Object.entries(cfg)) l.attrs.set(k, v);
    head.appendChild(l);
  }

  const document = {
    documentElement: docEl,
    head,
    body,
    readyState: "complete",
    get title() {
      const t = head.querySelector("title");
      return t ? t.textContent : "";
    },
    set title(v) {
      let t = head.querySelector("title");
      if (!t) {
        t = new MockNode("TITLE");
        head.appendChild(t);
      }
      t.textContent = String(v);
    },
    getElementById(id) {
      const all = [];
      const walk = (n) => { for (const c of n.children) { if (c.attrs.get("id") === id) all.push(c); walk(c); } };
      walk(docEl);
      return all[0] || null;
    },
    createElement(tag) {
      const n = new MockNode(tag);
      Object.defineProperty(n, "id", {
        get() { return n.attrs.get("id") || ""; },
        set(v) { n.attrs.set("id", v); }
      });
      return n;
    },
    createElementNS(_ns, tag) { return this.createElement(tag); },
    createTreeWalker() { return { nextNode: () => null }; },
    querySelectorAll(sel) { return docEl.querySelectorAll(sel); },
    querySelector(sel) { return docEl.querySelector(sel); },
    addEventListener() {},
    dispatchEvent() {}
  };

  class MockMutationObserver {
    constructor(cb) { this.cb = cb; this.active = false; this.target = null; this.opts = null; observers.push(this); }
    observe(target, opts) { this.target = target; this.opts = opts; this.active = true; }
    disconnect() { this.active = false; }
  }

  const chrome = {
    runtime: {
      id: "test-ext-id",
      lastError: null,
      sendMessage(_msg, cb) { if (cb) cb(storedState); },
      onMessage: { addListener(fn) { msgHandler = fn; } }
    },
    storage: {
      local: {
        get(_k, cb) { if (cb) cb({ spState: storedState }); return Promise.resolve({ spState: storedState }); },
        set() { return Promise.resolve(); },
        remove() { return Promise.resolve(); }
      }
    }
  };

  const sandbox = {
    window: null,
    document,
    chrome,
    location: { protocol: "https:", origin: "https://mail.example.com", hostname: "mail.example.com", pathname: "/" },
    MutationObserver: MockMutationObserver,
    AbortController,
    CustomEvent: class CustomEvent { constructor(name, opts) { this.type = name; this.detail = opts?.detail; } },
    Node: { TEXT_NODE: 3, ELEMENT_NODE: 1, DOCUMENT_FRAGMENT_NODE: 11 },
    NodeFilter: { SHOW_ELEMENT: 1, SHOW_TEXT: 4 },
    requestAnimationFrame: (fn) => fn(),
    setTimeout,
    clearTimeout,
    encodeURIComponent
  };
  sandbox.window = sandbox;
  sandbox.window.top = sandbox.window;

  vm.runInNewContext(fs.readFileSync(path.join(extDir, "content.js"), "utf8"), sandbox);

  function pushState(st) {
    storedState = st;
    msgHandler({ type: "SP_STATE_UPDATED", state: st }, {}, () => {});
  }

  return { document, head, pushState, MockNode };
}

// Test A: Full tab name + favicon masking, dynamic SPA updates, partial redaction fallback, and full restore
{
  const env = makeMockEnv({
    initialTitle: "Inbox (3) - Secret Client",
    initialLinks: [{ rel: "icon", type: "image/png", sizes: "32x32", href: "https://mail.example.com/icon.png" }]
  });

  env.pushState({
    isActive: true,
    current: { userTerms: ["Secret"], enabledCategories: ["userTerm"], hideBrowserTabNames: true, hideBrowserTabIcons: true }
  });
  assert.equal(env.document.title, "••••");
  const iconLink = env.head.querySelector("link[rel]");
  assert.ok(iconLink.getAttribute("href").startsWith("data:image/svg+xml,"));
  assert.equal(iconLink.getAttribute("type"), "image/svg+xml");
  assert.equal(iconLink.getAttribute("sizes"), null);

  env.document.title = "Inbox (4) - Secret Client";
  assert.equal(env.document.title, "••••");
  iconLink.setAttribute("href", "https://mail.example.com/icon-unread.png");
  assert.ok(iconLink.getAttribute("href").startsWith("data:image/svg+xml,"));

  env.pushState({
    isActive: true,
    current: { userTerms: ["Secret"], enabledCategories: ["userTerm"], hideBrowserTabNames: false, hideBrowserTabIcons: true }
  });
  assert.equal(env.document.title, "Inbox (4) - •••• Client");
  assert.ok(iconLink.getAttribute("href").startsWith("data:image/svg+xml,"));

  env.pushState({
    isActive: false,
    current: { userTerms: ["Secret"], enabledCategories: ["userTerm"], hideBrowserTabNames: true, hideBrowserTabIcons: true }
  });
  assert.equal(env.document.title, "Inbox (4) - Secret Client");
  assert.equal(iconLink.getAttribute("href"), "https://mail.example.com/icon-unread.png");
  assert.equal(iconLink.getAttribute("type"), "image/png");
  assert.equal(iconLink.getAttribute("sizes"), "32x32");
}

// Test B: Default /favicon.ico sites inject neutral icon & restore cleanly
{
  const env = makeMockEnv({ initialTitle: "Admin Portal", initialLinks: [] });
  env.pushState({
    isActive: true,
    current: { userTerms: [], enabledCategories: [], hideBrowserTabNames: false, hideBrowserTabIcons: true }
  });
  assert.equal(env.document.title, "Admin Portal");
  assert.ok(env.head.querySelector('link[data-sp-favicon="1"]'));

  env.pushState({
    isActive: true,
    current: { userTerms: [], enabledCategories: [], hideBrowserTabNames: false, hideBrowserTabIcons: false }
  });
  const restore = env.head.querySelector('link[data-sp-favicon="restore"]');
  assert.ok(restore && restore.getAttribute("href") === "https://mail.example.com/favicon.ico");
}

// Test C: Multi-<title> deduplication at document_start preserves real parsed title
{
  const env = makeMockEnv({ initialTitle: null, initialLinks: [] });
  env.document.readyState = "loading";
  env.pushState({
    isActive: true,
    current: { userTerms: [], enabledCategories: [], hideBrowserTabNames: true, hideBrowserTabIcons: false }
  });
  assert.equal(env.document.title, "••••");

  const parsedTitle = new env.MockNode("TITLE");
  parsedTitle._textContent = "Linear - Roadmap";
  env.head.appendChild(parsedTitle);
  env.document.readyState = "complete";
  assert.equal(env.document.title, "••••");
  assert.equal(env.head.querySelectorAll("title").length, 1);

  env.pushState({
    isActive: false,
    current: { userTerms: [], enabledCategories: [], hideBrowserTabNames: true, hideBrowserTabIcons: false }
  });
  assert.equal(env.document.title, "Linear - Roadmap");
}

console.log("[PASS] BrowserExtension manifest & tab/favicon state-machine tests passed.");

// 3. Static security guard: pairing token stays strictly in service-worker.js and ReDoS guard exists in content.js
const swSource = fs.readFileSync(path.join(extDir, "service-worker.js"), "utf8");
const contentSource = fs.readFileSync(path.join(extDir, "content.js"), "utf8");
assert.ok(swSource.includes("X-ScreenPrivacy-Token"), "service-worker.js must authenticate bridge calls with X-ScreenPrivacy-Token");
assert.ok(!contentSource.includes("spBridgeToken") && !contentSource.includes("X-ScreenPrivacy-Token"), "content.js must never access or handle the bridge pairing token");
assert.ok(contentSource.includes("isSafeRegexPattern"), "content.js must validate synced custom regexes against nested-quantifier ReDoS");
assert.ok(!contentSource.includes("\\d[ -]*?"), "creditCard regex must not contain nested backtracking quantifiers");
console.log("[PASS] BrowserExtension security & ReDoS checks passed.");
