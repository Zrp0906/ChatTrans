import { listen } from "@tauri-apps/api/event";
import { api } from "./shared/api";
import {
  ALL_LANGUAGES,
  ENGINE_OPTIONS,
  TARGET_LANGUAGES,
  isAuthLikeError,
  languageDisplayName,
  type AppConfig,
  type LanguageCode,
  type SelectionOpenPayload,
  type TranslationEngine,
} from "./shared/types";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

const cardEl = $<HTMLDivElement>("selection-card");
const sourceSelect = $<HTMLSelectElement>("sel-source");
const swapBtn = $<HTMLButtonElement>("sel-swap");
const targetSelect = $<HTMLSelectElement>("sel-target");
const pinBtn = $<HTMLButtonElement>("sel-pin");
const closeBtn = $<HTMLButtonElement>("sel-close");
const inputEl = $<HTMLTextAreaElement>("sel-input");
const engineSelect = $<HTMLSelectElement>("sel-engine");
const statusEl = $<HTMLSpanElement>("sel-status");
const metaEl = $<HTMLSpanElement>("sel-meta");
const spinnerEl = $<HTMLSpanElement>("sel-spinner");
const translateBtn = $<HTMLButtonElement>("sel-translate");
const copyBtn = $<HTMLButtonElement>("sel-copy");
const accentLine = $<HTMLDivElement>("sel-accent-line");
const resultTextEl = $<HTMLDivElement>("sel-result-text");
const resultDictEl = $<HTMLDivElement>("sel-result-dict");
const fixKeyBtn = $<HTMLButtonElement>("sel-fix-key");

let config: AppConfig;
let selectedSource: LanguageCode = "auto";
let selectedTarget: LanguageCode = "zh-Hans";
let activeEngine: TranslationEngine = "deepl";
let lastDetected: LanguageCode | null = null;
let currentTranslatedText = "";
let isPinned = false;
let isComposing = false;
let lastCompositionEndAt = 0;
let requestGen = 0;
let isSelectInteracting = false;
let selectBlurClearTimer: number | null = null;

function isImeActive(e: KeyboardEvent): boolean {
  return (
    isComposing ||
    e.isComposing ||
    e.keyCode === 229 ||
    performance.now() - lastCompositionEndAt < 50
  );
}

function populateSelect(el: HTMLSelectElement, items: { code: string; name: string }[]) {
  el.innerHTML = "";
  for (const item of items) {
    const opt = document.createElement("option");
    opt.value = item.code;
    opt.textContent = item.name;
    el.appendChild(opt);
  }
}

function fitWindowHeight() {
  inputEl.style.height = "auto";
  inputEl.style.height = `${Math.min(Math.max(inputEl.scrollHeight, 44), 92)}px`;
  requestAnimationFrame(() => {
    const h = Math.ceil(cardEl.getBoundingClientRect().height) + 14;
    void api.resizeFloatingWindow("selection", 470, Math.min(Math.max(h, 210), 440));
  });
}

async function performTranslation(bypassCache = false) {
  const text = inputEl.value.trim();
  if (!text) {
    requestGen += 1;
    spinnerEl.classList.add("hidden");
    currentTranslatedText = "";
    statusEl.textContent = "";
    metaEl.textContent = "";
    resultTextEl.className = "sel-result-text";
    resultTextEl.textContent = "请输入要翻译的内容，按 Enter 翻译";
    resultDictEl.classList.add("hidden");
    fixKeyBtn.classList.add("hidden");
    fitWindowHeight();
    return;
  }

  requestGen += 1;
  const gen = requestGen;
  currentTranslatedText = "";
  copyBtn.textContent = "复制";
  copyBtn.classList.remove("copied");
  statusEl.textContent = "翻译中...";
  metaEl.textContent = "";
  spinnerEl.classList.remove("hidden");
  resultTextEl.className = "sel-result-text";
  resultTextEl.textContent = "正在翻译...";
  resultDictEl.classList.add("hidden");
  fixKeyBtn.classList.add("hidden");
  fitWindowHeight();

  try {
    const out = await api.translateText({
      text,
      source: selectedSource,
      target: selectedTarget,
      engine: activeEngine,
      bypassCache,
    });
    if (gen !== requestGen) return;

    spinnerEl.classList.add("hidden");
    currentTranslatedText = out.translatedText;
    lastDetected = out.detectedLanguage;
    statusEl.textContent =
      selectedSource === "auto" && out.detectedLanguage
        ? `识别为${languageDisplayName(out.detectedLanguage)}`
        : "";
    metaEl.textContent = out.fromCache ? "⚡ 缓存" : `${out.latencyMs}ms`;
    accentLine.className = `accent-line ${out.engine === "youdao" ? "youdao" : ""}`;
    resultTextEl.className = "sel-result-text";
    resultTextEl.textContent = out.translatedText;

    if (out.dictionaryDetails) {
      resultDictEl.textContent = out.dictionaryDetails;
      resultDictEl.classList.remove("hidden");
    } else {
      resultDictEl.classList.add("hidden");
    }
    fixKeyBtn.classList.add("hidden");
    fitWindowHeight();
  } catch (err) {
    if (gen !== requestGen) return;
    const msg = String(err);
    spinnerEl.classList.add("hidden");
    currentTranslatedText = "";
    statusEl.textContent = "";
    metaEl.textContent = "";
    accentLine.className = "accent-line error";
    resultTextEl.className = "sel-result-text error";
    resultTextEl.textContent = msg;
    resultDictEl.classList.add("hidden");
    fixKeyBtn.classList.toggle("hidden", !isAuthLikeError(msg));
    fitWindowHeight();
  }
}

async function copyTranslation() {
  if (!currentTranslatedText) return;
  await api.copyToClipboard(currentTranslatedText);
  copyBtn.textContent = "已复制 ✓";
  copyBtn.classList.add("copied");
  window.setTimeout(() => {
    copyBtn.textContent = "复制";
    copyBtn.classList.remove("copied");
  }, 1200);
}

function dismissPopup(restoreFocus: boolean) {
  requestGen += 1;
  isPinned = false;
  pinBtn.classList.remove("active");
  void api.dismissSelection(restoreFocus);
}

function handleSelectionOpen(p: SelectionOpenPayload) {
  selectedSource = p.sourceLanguage;
  selectedTarget = p.targetLanguage;
  activeEngine = config.activeEngine;
  lastDetected = null;
  sourceSelect.value = selectedSource;
  targetSelect.value = selectedTarget;
  engineSelect.value = activeEngine;
  inputEl.value = p.text;
  inputEl.focus();
  void performTranslation(false);
}

async function init() {
  populateSelect(sourceSelect, ALL_LANGUAGES);
  populateSelect(targetSelect, TARGET_LANGUAGES);
  populateSelect(
    engineSelect,
    ENGINE_OPTIONS.map((e) => ({ code: e.code, name: e.shortName })),
  );

  // Register listeners BEFORE awaiting getConfig() so cold-start payloads are never dropped
  await listen<AppConfig>("config-updated", (event) => {
    config = event.payload;
  });

  await listen<SelectionOpenPayload>("selection-open", (event) => {
    if (config) {
      handleSelectionOpen(event.payload);
    }
  });

  await listen("selection-blur", () => {
    if (isPinned || isSelectInteracting) return;
    dismissPopup(false);
  });

  config = await api.getConfig();
  activeEngine = config.activeEngine;
  engineSelect.value = activeEngine;

  const pending = await api.takePendingSelectionOpen();
  if (pending) {
    handleSelectionOpen(pending);
  }

  inputEl.addEventListener("compositionstart", () => {
    isComposing = true;
  });
  inputEl.addEventListener("compositionend", () => {
    isComposing = false;
    lastCompositionEndAt = performance.now();
  });
  inputEl.addEventListener("input", fitWindowHeight);
  inputEl.addEventListener("keydown", (e) => {
    if (isImeActive(e)) return;
    if (e.key === "Escape") {
      e.preventDefault();
      dismissPopup(true);
      return;
    }
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void performTranslation(false);
    }
  });

  const markSelectActive = () => {
    if (selectBlurClearTimer !== null) {
      window.clearTimeout(selectBlurClearTimer);
      selectBlurClearTimer = null;
    }
    isSelectInteracting = true;
  };
  const scheduleSelectInactive = () => {
    if (selectBlurClearTimer !== null) {
      window.clearTimeout(selectBlurClearTimer);
    }
    selectBlurClearTimer = window.setTimeout(() => {
      isSelectInteracting = false;
      selectBlurClearTimer = null;
    }, 150);
  };

  for (const sel of [sourceSelect, targetSelect, engineSelect]) {
    sel.addEventListener("mousedown", markSelectActive);
    sel.addEventListener("focus", markSelectActive);
    sel.addEventListener("blur", scheduleSelectInactive);
    sel.addEventListener("change", scheduleSelectInactive);
  }

  sourceSelect.addEventListener("change", () => {
    selectedSource = sourceSelect.value as LanguageCode;
    void performTranslation(false);
    inputEl.focus();
  });

  targetSelect.addEventListener("change", () => {
    selectedTarget = targetSelect.value as LanguageCode;
    void performTranslation(false);
    inputEl.focus();
  });

  swapBtn.addEventListener("click", () => {
    const effectiveSrc =
      selectedSource === "auto"
        ? lastDetected ?? (selectedTarget === "zh-Hans" ? "en" : "zh-Hans")
        : selectedSource;
    const nextSource = selectedTarget;
    let nextTarget: LanguageCode = effectiveSrc === "auto" ? "zh-Hans" : effectiveSrc;
    if (nextTarget === nextSource) {
      nextTarget = nextSource === "zh-Hans" ? "en" : "zh-Hans";
    }
    selectedSource = nextSource;
    selectedTarget = nextTarget;
    lastDetected = null;
    sourceSelect.value = selectedSource;
    targetSelect.value = selectedTarget;
    if (currentTranslatedText) {
      inputEl.value = currentTranslatedText;
    }
    void performTranslation(false);
    inputEl.focus();
  });

  engineSelect.addEventListener("change", async () => {
    activeEngine = engineSelect.value as TranslationEngine;
    config = await api.updateConfig({ ...config, activeEngine });
    void performTranslation(false);
    inputEl.focus();
  });

  pinBtn.addEventListener("click", () => {
    isPinned = !isPinned;
    pinBtn.classList.toggle("active", isPinned);
  });

  closeBtn.addEventListener("click", () => dismissPopup(true));
  translateBtn.addEventListener("click", () => void performTranslation(true));
  copyBtn.addEventListener("click", () => void copyTranslation());
  fixKeyBtn.addEventListener("click", () => {
    dismissPopup(false);
    void api.openSettingsWindow();
  });

  window.addEventListener("keydown", async (e) => {
    if (isImeActive(e)) return;
    if (e.key === "Escape") {
      e.preventDefault();
      dismissPopup(true);
      return;
    }
    const mod = e.ctrlKey || e.metaKey;
    if (!mod) return;
    const k = e.key.toLowerCase();
    if (k === "r") {
      e.preventDefault();
      void performTranslation(true);
    } else if (k === "e") {
      e.preventDefault();
      activeEngine = activeEngine === "deepl" ? "youdao" : "deepl";
      engineSelect.value = activeEngine;
      config = await api.updateConfig({ ...config, activeEngine });
      void performTranslation(false);
    } else if (k === "c") {
      const sel = window.getSelection()?.toString() ?? "";
      const activeIsInput =
        document.activeElement === inputEl && inputEl.selectionStart !== inputEl.selectionEnd;
      if (!sel && !activeIsInput && currentTranslatedText) {
        e.preventDefault();
        void copyTranslation();
      }
    }
  });
}

void init();
