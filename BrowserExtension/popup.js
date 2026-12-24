const syncDot = document.getElementById("syncDot");
const syncLabel = document.getElementById("syncLabel");
const unpairBtn = document.getElementById("unpairBtn");
const pairSection = document.getElementById("pairSection");
const pairForm = document.getElementById("pairForm");
const tokenInput = document.getElementById("tokenInput");
const pairHint = document.getElementById("pairHint");
const activeToggle = document.getElementById("activeToggle");
const profilesList = document.getElementById("profilesList");
const termForm = document.getElementById("termForm");
const termInput = document.getElementById("termInput");
const termsList = document.getElementById("termsList");
const drawBtn = document.getElementById("drawBtn");
const pickBtn = document.getElementById("pickBtn");
const clearManualBtn = document.getElementById("clearManualBtn");
const stylePicker = document.getElementById("stylePicker");
const hideTabNamesToggle = document.getElementById("hideTabNamesToggle");
const hideTabIconsToggle = document.getElementById("hideTabIconsToggle");
const hideAddressBarToggle = document.getElementById("hideAddressBarToggle");
const hideAddressBarRow = document.getElementById("hideAddressBarRow");
const addressBarHint = document.getElementById("addressBarHint");
const browsersOnlyToggle = document.getElementById("browsersOnlyToggle");
const browsersOnlyRow = document.getElementById("browsersOnlyRow");
const browsersOnlyHint = document.getElementById("browsersOnlyHint");

let currentState = null;

function render(state) {
  if (!state) return;
  currentState = state;

  const browserExcluded = Boolean(state.connected && state.browserAllowed === false);
  syncDot.classList.toggle("synced", Boolean(state.connected));
  if (browserExcluded) {
    syncLabel.textContent = "Browser excluded by profile";
  } else if (state.connected) {
    syncLabel.textContent = "Synced with Mac App";
  } else if (state.authError) {
    syncLabel.textContent = "Pairing required";
  } else {
    syncLabel.textContent = "Standalone Mode";
  }

  unpairBtn.hidden = !state.paired;
  pairSection.hidden = Boolean(state.connected);
  if (state.authError) {
    pairHint.textContent = "Token rejected — copy the latest token from ScreenPrivacy.app → Browser tab.";
    pairHint.classList.add("error");
  } else if (state.paired && !state.connected) {
    pairHint.textContent = "Waiting for ScreenPrivacy.app, or paste a new token to re-pair.";
    pairHint.classList.remove("error");
  } else {
    pairHint.textContent = "Optional: copy Pairing Token from ScreenPrivacy.app → Browser tab to sync.";
    pairHint.classList.remove("error");
  }
  activeToggle.checked = Boolean(state.globalActive !== undefined ? state.globalActive : state.isActive);

  hideTabNamesToggle.checked = Boolean(state.current?.hideBrowserTabNames);
  hideTabIconsToggle.checked = Boolean(state.current?.hideBrowserTabIcons);
  hideAddressBarToggle.checked = Boolean(state.current?.hideBrowserAddressBar);

  const canUseMacApp = Boolean(state.connected);
  hideAddressBarToggle.disabled = !canUseMacApp;
  hideAddressBarRow.classList.toggle("disabled", !canUseMacApp);
  addressBarHint.hidden = canUseMacApp;
  hideAddressBarRow.title = canUseMacApp
    ? "Mask the full browser URL bar using ScreenPrivacy for macOS"
    : "Chrome blocks extensions from hiding the URL bar. Open ScreenPrivacy.app to mask the address bar.";

  browsersOnlyToggle.checked = state.current?.appFilterMode === "browsersOnly";
  browsersOnlyToggle.disabled = !canUseMacApp;
  browsersOnlyRow.classList.toggle("disabled", !canUseMacApp);
  browsersOnlyHint.hidden = canUseMacApp;
  browsersOnlyRow.title = canUseMacApp
    ? "Only protect web browsers and skip all other macOS apps (saved to active profile)"
    : "Open ScreenPrivacy.app to control macOS app protection scope.";

  profilesList.innerHTML = "";
  for (const p of state.profiles || []) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "profile-btn" + (p.id === state.activeProfileId ? " active" : "");
    btn.textContent = p.name;
    btn.addEventListener("click", () => {
      chrome.runtime.sendMessage({ type: "SP_SELECT_PROFILE", profileId: p.id }, render);
    });
    profilesList.appendChild(btn);
  }

  termsList.innerHTML = "";
  const terms = state.current?.userTerms || [];
  for (const term of terms) {
    const chip = document.createElement("span");
    chip.className = "term-chip";
    chip.textContent = term;

    const rm = document.createElement("button");
    rm.type = "button";
    rm.className = "term-remove";
    rm.textContent = "×";
    rm.addEventListener("click", () => {
      chrome.runtime.sendMessage({ type: "SP_REMOVE_TERM", term }, render);
    });
    chip.appendChild(rm);
    termsList.appendChild(chip);
  }

  const activeStyle = state.current?.blurStyle || "blur";
  for (const btn of stylePicker.querySelectorAll("button")) {
    btn.classList.toggle("active", btn.dataset.style === activeStyle);
  }
}

activeToggle.addEventListener("change", () => {
  chrome.runtime.sendMessage({ type: "SP_TOGGLE" }, render);
});

pairForm.addEventListener("submit", (e) => {
  e.preventDefault();
  const token = tokenInput.value.trim();
  if (!token) return;
  tokenInput.value = "";
  chrome.runtime.sendMessage({ type: "SP_SET_PAIRING_TOKEN", token }, render);
});

unpairBtn.addEventListener("click", () => {
  chrome.runtime.sendMessage({ type: "SP_CLEAR_PAIRING_TOKEN" }, render);
});

hideTabNamesToggle.addEventListener("change", () => {
  chrome.runtime.sendMessage(
    { type: "SP_SET_BROWSER_PRIVACY", hideBrowserTabNames: hideTabNamesToggle.checked },
    render
  );
});

hideTabIconsToggle.addEventListener("change", () => {
  chrome.runtime.sendMessage(
    { type: "SP_SET_BROWSER_PRIVACY", hideBrowserTabIcons: hideTabIconsToggle.checked },
    render
  );
});

hideAddressBarToggle.addEventListener("change", () => {
  chrome.runtime.sendMessage(
    { type: "SP_SET_BROWSER_PRIVACY", hideBrowserAddressBar: hideAddressBarToggle.checked },
    render
  );
});

browsersOnlyToggle.addEventListener("change", () => {
  chrome.runtime.sendMessage(
    {
      type: "SP_SET_APP_FILTER",
      appFilterMode: browsersOnlyToggle.checked ? "browsersOnly" : "allExceptExcluded"
    },
    render
  );
});

termForm.addEventListener("submit", (e) => {
  e.preventDefault();
  const val = termInput.value.trim();
  if (!val) return;
  termInput.value = "";
  chrome.runtime.sendMessage({ type: "SP_ADD_TERM", term: val }, render);
});

for (const btn of stylePicker.querySelectorAll("button")) {
  btn.addEventListener("click", () => {
    chrome.runtime.sendMessage(
      {
        type: "SP_SET_STYLE",
        blurStyle: btn.dataset.style,
        blurIntensity: currentState?.current?.blurIntensity ?? 22
      },
      render
    );
  });
}

async function sendToActiveTab(message) {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (!tab?.id) return;
  try {
    await chrome.tabs.sendMessage(tab.id, message);
  } catch (_) {
    try {
      await chrome.scripting.executeScript({
        target: { tabId: tab.id, allFrames: true },
        files: ["content.js"]
      });
      await chrome.tabs.sendMessage(tab.id, message);
    } catch (_) {}
  }
}

drawBtn.addEventListener("click", async () => {
  await sendToActiveTab({ type: "SP_START_DRAW" });
  window.close();
});

pickBtn.addEventListener("click", async () => {
  await sendToActiveTab({ type: "SP_START_PICKER" });
  window.close();
});

clearManualBtn.addEventListener("click", async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (tab?.id) {
    chrome.tabs.sendMessage(tab.id, { type: "SP_CLEAR_MANUAL" }, () => {
      clearManualBtn.hidden = true;
    });
  }
});

async function refreshManualCount() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (tab?.id) {
    chrome.tabs.sendMessage(tab.id, { type: "SP_COUNT_MANUAL" }, (res) => {
      if (!chrome.runtime.lastError && res?.count > 0) {
        clearManualBtn.hidden = false;
        clearManualBtn.textContent = `Clear Page Blurs (${res.count})`;
      }
    });
  }
}

chrome.runtime.sendMessage({ type: "SP_GET_STATE" }, render);
refreshManualCount();
