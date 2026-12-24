const BRIDGE_BASE = "http://127.0.0.1:49381";
const TOKEN_STORAGE_KEY = "spBridgeToken";

const DEFAULT_STATE = {
  connected: false,
  paired: false,
  authError: false,
  revision: 0,
  isActive: true,
  globalActive: true,
  browserAllowed: true,
  activeProfileId: "default",
  activeProfileName: "Default",
  profiles: [{ id: "default", name: "Default", termCount: 0 }],
  current: {
    userTerms: [],
    customRegexes: [],
    enabledCategories: ["userTerm", "email", "phone", "creditCard", "iban", "secret"],
    blurStyle: "blur",
    blurIntensity: 22,
    hoverRevealEnabled: true,
    hoverRevealDelay: 0.45,
    matchInsideWords: true,
    hideBrowserTabNames: false,
    hideBrowserTabIcons: false,
    hideBrowserAddressBar: false,
    appFilterMode: "allExceptExcluded",
    appFilterSummary: "All apps"
  }
};

let pollTimer = null;
let lastBroadcastJSON = "";
let wasTabPrivacyEnabled = false;

async function getStoredState() {
  const res = await chrome.storage.local.get("spState");
  return res.spState || DEFAULT_STATE;
}

async function getPairingToken() {
  const res = await chrome.storage.local.get(TOKEN_STORAGE_KEY);
  return typeof res[TOKEN_STORAGE_KEY] === "string" ? res[TOKEN_STORAGE_KEY].trim() : "";
}

// Injects content.js into every already-open tab immediately (no manual page refresh needed!).
async function injectIntoAllOpenTabs() {
  try {
    const tabs = await chrome.tabs.query({});
    await Promise.all(
      tabs.map(async (tab) => {
        if (!tab.id || tab.discarded) return;
        const url = tab.url || "";
        if (!url.startsWith("http://") && !url.startsWith("https://") && !url.startsWith("file://")) {
          return;
        }
        // Skip if content.js is already alive on this tab
        try {
          const pong = await chrome.tabs.sendMessage(tab.id, { type: "SP_PING" }, { frameId: 0 });
          if (pong?.alive) return;
        } catch (_) {}

        try {
          await chrome.scripting.executeScript({
            target: { tabId: tab.id, allFrames: true },
            files: ["content.js"]
          });
        } catch (_) {}
      })
    );
  } catch (_) {}
}

// Verifies whether the currently focused browser tab actually has active DOM redaction running.
async function checkActiveTabProtected() {
  try {
    const [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    if (!tab?.id) return false;
    const url = tab.url || "";
    if (!url.startsWith("http://") && !url.startsWith("https://") && !url.startsWith("file://")) {
      return false;
    }
    const pong = await chrome.tabs.sendMessage(tab.id, { type: "SP_PING" }, { frameId: 0 });
    return Boolean(pong?.alive);
  } catch (_) {
    return false;
  }
}

async function saveAndBroadcast(nextState) {
  const serialized = JSON.stringify(nextState);
  if (serialized === lastBroadcastJSON) return nextState;
  lastBroadcastJSON = serialized;

  await chrome.storage.local.set({ spState: nextState });
  chrome.action.setBadgeText({ text: nextState.isActive ? "" : "OFF" });
  chrome.action.setBadgeBackgroundColor({ color: "#666666" });

  const tabPrivacyNow = Boolean(
    nextState.isActive &&
      (nextState.current?.hideBrowserTabNames || nextState.current?.hideBrowserTabIcons)
  );
  if (tabPrivacyNow && !wasTabPrivacyEnabled) {
    await injectIntoAllOpenTabs();
  }
  wasTabPrivacyEnabled = tabPrivacyNow;

  const tabs = await chrome.tabs.query({});
  for (const tab of tabs) {
    if (tab.id && !tab.discarded) {
      chrome.tabs.sendMessage(tab.id, { type: "SP_STATE_UPDATED", state: nextState }).catch(() => {});
    }
  }
  return nextState;
}

async function syncWithMacApp(endpoint = "/api/heartbeat", payload = {}) {
  const token = await getPairingToken();
  if (!token) {
    const prev = await getStoredState();
    if (prev.connected || prev.paired || prev.authError) {
      return await saveAndBroadcast({
        ...prev,
        connected: false,
        paired: false,
        authError: false,
        browserAllowed: true
      });
    }
    return prev;
  }

  const activeTabProtected = await checkActiveTabProtected();
  try {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 900);
    const resp = await fetch(`${BRIDGE_BASE}${endpoint}`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-ScreenPrivacy-Token": token
      },
      body: JSON.stringify({
        browser: navigator.userAgent,
        activeTabProtected,
        ...payload
      }),
      signal: controller.signal
    });
    clearTimeout(timeout);

    if (resp.status === 401 || resp.status === 403) {
      const prev = await getStoredState();
      return await saveAndBroadcast({
        ...prev,
        connected: false,
        paired: true,
        authError: true,
        browserAllowed: true
      });
    }
    if (!resp.ok) throw new Error("Bridge HTTP error");
    const data = await resp.json();
    const merged = {
      connected: true,
      paired: true,
      authError: false,
      revision: data.revision ?? 1,
      isActive: Boolean(data.isActive),
      globalActive: data.globalActive !== undefined ? Boolean(data.globalActive) : Boolean(data.isActive),
      browserAllowed: data.browserAllowed !== undefined ? Boolean(data.browserAllowed) : true,
      activeProfileId: data.activeProfileId || "default",
      activeProfileName: data.activeProfileName || "Default",
      profiles: Array.isArray(data.profiles) ? data.profiles : DEFAULT_STATE.profiles,
      current: { ...DEFAULT_STATE.current, ...(data.current || {}) }
    };
    return await saveAndBroadcast(merged);
  } catch (_) {
    const prev = await getStoredState();
    if (prev.connected || !prev.paired || prev.authError) {
      return await saveAndBroadcast({
        ...prev,
        connected: false,
        paired: true,
        authError: false,
        browserAllowed: true
      });
    }
    return prev;
  }
}

function ensurePolling() {
  if (pollTimer) return;
  syncWithMacApp();
  pollTimer = setInterval(() => {
    syncWithMacApp();
  }, 1100);
}

chrome.runtime.onInstalled.addListener(async () => {
  chrome.alarms.create("sp-keepalive", { periodInMinutes: 0.5 });
  await injectIntoAllOpenTabs();
  ensurePolling();
  await syncWithMacApp();
});

chrome.runtime.onStartup.addListener(async () => {
  await injectIntoAllOpenTabs();
  ensurePolling();
});

chrome.tabs.onActivated.addListener(() => {
  syncWithMacApp();
});

chrome.tabs.onUpdated.addListener((_tabId, changeInfo) => {
  if (changeInfo.status === "complete") {
    syncWithMacApp();
  }
});

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === "sp-keepalive") {
    ensurePolling();
    syncWithMacApp();
  }
});

chrome.commands.onCommand.addListener(async (command) => {
  if (command === "toggle-protection") {
    const state = await getStoredState();
    if (state.connected) {
      await syncWithMacApp("/api/toggle");
    } else {
      await saveAndBroadcast({ ...state, isActive: !state.isActive });
    }
  } else if (command === "pick-element") {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (tab?.id) chrome.tabs.sendMessage(tab.id, { type: "SP_START_PICKER" }).catch(() => {});
  } else if (command === "draw-area") {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (tab?.id) chrome.tabs.sendMessage(tab.id, { type: "SP_START_DRAW" }).catch(() => {});
  } else if (command === "toggle-tab-privacy") {
    const state = await getStoredState();
    const nextVal = !Boolean(state.current?.hideBrowserTabNames);
    if (state.connected) {
      await syncWithMacApp("/api/browser-privacy", { hideBrowserTabNames: nextVal });
    } else {
      await saveAndBroadcast({
        ...state,
        current: { ...state.current, hideBrowserTabNames: nextVal }
      });
    }
  }
});

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  ensurePolling();

  (async () => {
    if (msg.type === "SP_GET_STATE") {
      sendResponse(await syncWithMacApp());
      return;
    }

    const current = await getStoredState();

    if (msg.type === "SP_TOGGLE") {
      if (current.connected) {
        sendResponse(await syncWithMacApp("/api/toggle"));
      } else {
        const nextActive = !current.isActive;
        sendResponse(await saveAndBroadcast({ ...current, isActive: nextActive, globalActive: nextActive }));
      }
      return;
    }

    if (msg.type === "SP_SELECT_PROFILE") {
      if (current.connected) {
        sendResponse(await syncWithMacApp("/api/select-profile", { profileId: msg.profileId }));
      } else {
        sendResponse(current);
      }
      return;
    }

    if (msg.type === "SP_ADD_TERM") {
      const term = (msg.term || "").trim();
      if (!term) return sendResponse(current);
      if (current.connected) {
        sendResponse(await syncWithMacApp("/api/terms/add", { term }));
      } else {
        const terms = [...current.current.userTerms];
        if (!terms.some((t) => t.toLowerCase() === term.toLowerCase())) terms.push(term);
        sendResponse(
          await saveAndBroadcast({
            ...current,
            current: { ...current.current, userTerms: terms }
          })
        );
      }
      return;
    }

    if (msg.type === "SP_REMOVE_TERM") {
      const term = (msg.term || "").trim();
      if (current.connected) {
        sendResponse(await syncWithMacApp("/api/terms/remove", { term }));
      } else {
        const terms = current.current.userTerms.filter((t) => t.toLowerCase() !== term.toLowerCase());
        sendResponse(
          await saveAndBroadcast({
            ...current,
            current: { ...current.current, userTerms: terms }
          })
        );
      }
      return;
    }

    if (msg.type === "SP_SET_STYLE") {
      if (current.connected) {
        sendResponse(
          await syncWithMacApp("/api/style", {
            blurStyle: msg.blurStyle,
            blurIntensity: msg.blurIntensity
          })
        );
      } else {
        sendResponse(
          await saveAndBroadcast({
            ...current,
            current: {
              ...current.current,
              blurStyle: msg.blurStyle ?? current.current.blurStyle,
              blurIntensity: msg.blurIntensity ?? current.current.blurIntensity
            }
          })
        );
      }
      return;
    }

    if (msg.type === "SP_SET_BROWSER_PRIVACY") {
      const patch = {};
      if (typeof msg.hideBrowserTabNames === "boolean") {
        patch.hideBrowserTabNames = msg.hideBrowserTabNames;
      }
      if (typeof msg.hideBrowserTabIcons === "boolean") {
        patch.hideBrowserTabIcons = msg.hideBrowserTabIcons;
      }
      if (typeof msg.hideBrowserAddressBar === "boolean") {
        patch.hideBrowserAddressBar = msg.hideBrowserAddressBar;
      }

      if (current.connected) {
        sendResponse(await syncWithMacApp("/api/browser-privacy", patch));
      } else {
        sendResponse(
          await saveAndBroadcast({
            ...current,
            current: {
              ...current.current,
              ...patch
            }
          })
        );
      }
      return;
    }

    if (msg.type === "SP_SET_PAIRING_TOKEN") {
      const token = (msg.token || "").trim();
      if (!token) {
        sendResponse(current);
        return;
      }
      await chrome.storage.local.set({ [TOKEN_STORAGE_KEY]: token });
      sendResponse(await syncWithMacApp("/api/heartbeat"));
      return;
    }

    if (msg.type === "SP_CLEAR_PAIRING_TOKEN") {
      await chrome.storage.local.remove(TOKEN_STORAGE_KEY);
      sendResponse(
        await saveAndBroadcast({
          ...current,
          connected: false,
          paired: false,
          authError: false,
          browserAllowed: true
        })
      );
      return;
    }

    if (msg.type === "SP_SET_APP_FILTER") {
      if (current.connected && msg.appFilterMode) {
        sendResponse(await syncWithMacApp("/api/app-filter", { appFilterMode: msg.appFilterMode }));
      } else {
        sendResponse(current);
      }
      return;
    }

    sendResponse(current);
  })();

  return true;
});

// Immediately inject into open tabs whenever the service worker starts/reloads
injectIntoAllOpenTabs().then(() => ensurePolling());
