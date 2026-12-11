import { listen } from "@tauri-apps/api/event";
import { api } from "./shared/api";
import {
  ALL_LANGUAGES,
  ENGINE_OPTIONS,
  TARGET_LANGUAGES,
  isAuthLikeError,
  languageDisplayName,
  type AppConfig,
  type AutoSendKey,
  type ConfirmKey,
  type DeliveryMode,
  type LanguageCode,
  type TranslationEngine,
} from "./shared/types";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

const sourceSelect = $<HTMLSelectElement>("main-source");
const targetSelect = $<HTMLSelectElement>("main-target");
const swapBtn = $<HTMLButtonElement>("main-swap");
const engineSelect = $<HTMLSelectElement>("main-engine");
const toggleStagingBtn = $<HTMLButtonElement>("toggle-staging");
const toggleSelectionBtn = $<HTMLButtonElement>("toggle-selection");
const openStagingNowBtn = $<HTMLButtonElement>("open-staging-now");
const openSettingsBtn = $<HTMLButtonElement>("open-settings");

const sourceInput = $<HTMLTextAreaElement>("main-source-input");
const charCountEl = $<HTMLSpanElement>("main-char-count");
const clearBtn = $<HTMLButtonElement>("main-clear");
const translateBtn = $<HTMLButtonElement>("main-translate");
const detectedEl = $<HTMLSpanElement>("main-detected");
const metaEl = $<HTMLSpanElement>("main-meta");
const copyBtn = $<HTMLButtonElement>("main-copy");
const resultTextEl = $<HTMLDivElement>("main-result-text");
const resultDictEl = $<HTMLDivElement>("main-result-dict");
const fixKeyWrap = $<HTMLDivElement>("main-fix-key-wrap");
const fixKeyBtn = $<HTMLButtonElement>("main-fix-key");

// Settings modal elements
const settingsBackdrop = $<HTMLDivElement>("settings-backdrop");
const settingsClose = $<HTMLButtonElement>("settings-close");
const settingsCancel = $<HTMLButtonElement>("settings-cancel");
const settingsSave = $<HTMLButtonElement>("settings-save");
const cfgEngine = $<HTMLSelectElement>("cfg-engine");
const cfgDeeplGroup = $<HTMLDivElement>("cfg-deepl-group");
const cfgYoudaoGroup = $<HTMLDivElement>("cfg-youdao-group");
const cfgDeeplKey = $<HTMLInputElement>("cfg-deepl-key");
const cfgForcePro = $<HTMLInputElement>("cfg-force-pro");
const cfgYoudaoKey = $<HTMLInputElement>("cfg-youdao-key");
const cfgYoudaoSecret = $<HTMLInputElement>("cfg-youdao-secret");
const cfgTestBtn = $<HTMLButtonElement>("cfg-test-btn");
const cfgTestStatus = $<HTMLSpanElement>("cfg-test-status");
const cfgTranslationMode = $<HTMLInputElement>("cfg-translation-mode");
const cfgTriggerHotkey = $<HTMLInputElement>("cfg-trigger-hotkey");
const cfgConfirmKey = $<HTMLSelectElement>("cfg-confirm-key");
const cfgStagingSource = $<HTMLSelectElement>("cfg-staging-source");
const cfgStagingTarget = $<HTMLSelectElement>("cfg-staging-target");
const cfgDeliveryMode = $<HTMLSelectElement>("cfg-delivery-mode");
const cfgAutoSendKey = $<HTMLSelectElement>("cfg-autosend-key");
const cfgSelectionMode = $<HTMLInputElement>("cfg-selection-mode");
const cfgSelectionHotkey = $<HTMLInputElement>("cfg-selection-hotkey");
const cfgMainHotkey = $<HTMLInputElement>("cfg-main-hotkey");
const cfgCacheEnabled = $<HTMLInputElement>("cfg-cache-enabled");
const cfgClearCache = $<HTMLButtonElement>("cfg-clear-cache");
const cfgPlatformNote = $<HTMLParagraphElement>("cfg-platform-note");
const cfgSaveError = $<HTMLParagraphElement>("cfg-save-error");

let config: AppConfig;
let selectedSource: LanguageCode = "auto";
let selectedTarget: LanguageCode = "en";
let lastDetected: LanguageCode | null = null;
let currentTranslatedText = "";
let requestGen = 0;
let isComposing = false;
let lastCompositionEndAt = 0;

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

function populateControls() {
  populateSelect(sourceSelect, ALL_LANGUAGES);
  populateSelect(targetSelect, TARGET_LANGUAGES);
  populateSelect(cfgStagingSource, ALL_LANGUAGES);
  populateSelect(cfgStagingTarget, TARGET_LANGUAGES);
  populateSelect(
    engineSelect,
    ENGINE_OPTIONS.map((e) => ({ code: e.code, name: e.shortName })),
  );
  sourceSelect.value = selectedSource;
  targetSelect.value = selectedTarget;
}

function renderConfigUI(cfg: AppConfig) {
  config = cfg;
  engineSelect.value = cfg.activeEngine;

  toggleStagingBtn.textContent = cfg.isTranslationModeEnabled ? "● 打字暂存: 开" : "○ 打字暂存: 关";
  toggleStagingBtn.className = `pill-toggle ${cfg.isTranslationModeEnabled ? "on-green" : ""}`;

  toggleSelectionBtn.textContent = cfg.isSelectionTranslateEnabled ? "● 划词: 开" : "○ 划词: 关";
  toggleSelectionBtn.className = `pill-toggle ${cfg.isSelectionTranslateEnabled ? "on-blue" : ""}`;

  const configured =
    cfg.activeEngine === "deepl"
      ? cfg.deeplApiKey.trim().length > 0
      : cfg.youdaoAppKey.trim().length > 0 && cfg.youdaoAppSecret.trim().length > 0;

  if (!configured && !currentTranslatedText) {
    const name = cfg.activeEngine === "deepl" ? "DeepL API" : "有道智云翻译";
    resultTextEl.className = "result-text";
    resultTextEl.textContent = `尚未配置 ${name} 密钥，请点击下方按钮前往设置。`;
    resultDictEl.classList.add("hidden");
    fixKeyWrap.classList.remove("hidden");
  } else if (configured && !fixKeyWrap.classList.contains("hidden") && !currentTranslatedText) {
    resultTextEl.textContent = "";
    fixKeyWrap.classList.add("hidden");
  }
}

async function performTranslation(bypassCache = false) {
  const text = sourceInput.value.trim();
  if (!text) {
    requestGen += 1;
    currentTranslatedText = "";
    lastDetected = null;
    detectedEl.textContent = "";
    metaEl.textContent = "";
    resultTextEl.textContent = "";
    resultTextEl.className = "result-text";
    resultDictEl.classList.add("hidden");
    fixKeyWrap.classList.add("hidden");
    return;
  }

  requestGen += 1;
  const gen = requestGen;
  currentTranslatedText = "";
  lastDetected = null;
  copyBtn.textContent = "复制译文";
  copyBtn.classList.remove("copied");
  detectedEl.textContent = "翻译中...";
  metaEl.textContent = "";
  resultTextEl.className = "result-text";
  resultTextEl.textContent = "正在翻译...";
  resultDictEl.classList.add("hidden");
  fixKeyWrap.classList.add("hidden");

  try {
    const out = await api.translateText({
      text,
      source: selectedSource,
      target: selectedTarget,
      engine: config.activeEngine,
      bypassCache,
    });
    if (gen !== requestGen) return;

    currentTranslatedText = out.translatedText;
    lastDetected = out.detectedLanguage;
    detectedEl.textContent =
      selectedSource === "auto" && out.detectedLanguage
        ? `识别为${languageDisplayName(out.detectedLanguage)}`
        : "";
    metaEl.textContent = out.fromCache ? "⚡ 缓存" : `${out.latencyMs}ms`;
    resultTextEl.className = "result-text";
    resultTextEl.textContent = out.translatedText;

    if (out.dictionaryDetails) {
      resultDictEl.textContent = out.dictionaryDetails;
      resultDictEl.classList.remove("hidden");
    } else {
      resultDictEl.classList.add("hidden");
    }
    fixKeyWrap.classList.add("hidden");
  } catch (err) {
    if (gen !== requestGen) return;
    const msg = String(err);
    currentTranslatedText = "";
    detectedEl.textContent = "";
    metaEl.textContent = "";
    resultTextEl.className = "result-text error";
    resultTextEl.textContent = msg;
    resultDictEl.classList.add("hidden");
    fixKeyWrap.classList.toggle("hidden", !isAuthLikeError(msg));
  }
}

async function copyTranslation() {
  if (!currentTranslatedText) return;
  await api.copyToClipboard(currentTranslatedText);
  copyBtn.textContent = "已复制 ✓";
  copyBtn.classList.add("copied");
  window.setTimeout(() => {
    copyBtn.textContent = "复制译文";
    copyBtn.classList.remove("copied");
  }, 1200);
}

function clearAll() {
  requestGen += 1;
  sourceInput.value = "";
  charCountEl.textContent = "0 字";
  currentTranslatedText = "";
  lastDetected = null;
  detectedEl.textContent = "";
  metaEl.textContent = "";
  resultTextEl.textContent = "";
  resultTextEl.className = "result-text";
  resultDictEl.classList.add("hidden");
  fixKeyWrap.classList.add("hidden");
  sourceInput.focus();
}

function syncEngineFields() {
  const isDeepl = cfgEngine.value === "deepl";
  cfgDeeplGroup.classList.toggle("hidden", !isDeepl);
  cfgYoudaoGroup.classList.toggle("hidden", isDeepl);
  cfgTestStatus.textContent = "";
  cfgTestStatus.className = "status-msg";
}

function openSettingsModal() {
  cfgEngine.value = config.activeEngine;
  cfgDeeplKey.value = config.deeplApiKey;
  cfgForcePro.checked = config.forceProEndpoint;
  cfgYoudaoKey.value = config.youdaoAppKey;
  cfgYoudaoSecret.value = config.youdaoAppSecret;
  cfgTranslationMode.checked = config.isTranslationModeEnabled;
  cfgTriggerHotkey.value = config.triggerHotkey;
  cfgConfirmKey.value = config.confirmKey;
  cfgStagingSource.value = config.stagingSourceLanguage;
  cfgStagingTarget.value = config.stagingTargetLanguage;
  cfgDeliveryMode.value = config.deliveryMode;
  cfgAutoSendKey.value = config.autoSendKey;
  cfgSelectionMode.checked = config.isSelectionTranslateEnabled;
  cfgSelectionHotkey.value = config.selectionHotkey;
  cfgMainHotkey.value = config.mainWindowHotkey;
  cfgCacheEnabled.checked = config.enablePhraseCache;
  cfgSaveError.classList.add("hidden");
  syncEngineFields();
  settingsBackdrop.classList.remove("hidden");
}

function closeSettingsModal() {
  settingsBackdrop.classList.add("hidden");
  sourceInput.focus();
}

async function saveSettingsModal() {
  cfgSaveError.classList.add("hidden");
  const next: AppConfig = {
    activeEngine: cfgEngine.value as TranslationEngine,
    deeplApiKey: cfgDeeplKey.value,
    forceProEndpoint: cfgForcePro.checked,
    youdaoAppKey: cfgYoudaoKey.value,
    youdaoAppSecret: cfgYoudaoSecret.value,
    isTranslationModeEnabled: cfgTranslationMode.checked,
    triggerHotkey: cfgTriggerHotkey.value.trim() || "Alt+Space",
    confirmKey: cfgConfirmKey.value as ConfirmKey,
    stagingSourceLanguage: cfgStagingSource.value as LanguageCode,
    stagingTargetLanguage: cfgStagingTarget.value as LanguageCode,
    deliveryMode: cfgDeliveryMode.value as DeliveryMode,
    autoSendKey: cfgAutoSendKey.value as AutoSendKey,
    isSelectionTranslateEnabled: cfgSelectionMode.checked,
    selectionHotkey: cfgSelectionHotkey.value.trim() || "Alt+D",
    mainWindowHotkey: cfgMainHotkey.value.trim() || "Alt+T",
    enablePhraseCache: cfgCacheEnabled.checked,
  };
  try {
    const saved = await api.updateConfig(next);
    renderConfigUI(saved);
    closeSettingsModal();
  } catch (err) {
    cfgSaveError.textContent = String(err);
    cfgSaveError.classList.remove("hidden");
  }
}

async function init() {
  populateControls();
  const [cfg, caps] = await Promise.all([api.getConfig(), api.getCapabilities()]);
  renderConfigUI(cfg);
  cfgPlatformNote.textContent = `[${caps.os.toUpperCase()} / ${caps.session}] ${caps.note}`;

  sourceInput.addEventListener("compositionstart", () => {
    isComposing = true;
  });
  sourceInput.addEventListener("compositionend", () => {
    isComposing = false;
    lastCompositionEndAt = performance.now();
  });
  sourceInput.addEventListener("input", () => {
    charCountEl.textContent = `${sourceInput.value.length} 字`;
  });
  sourceInput.addEventListener("keydown", (e) => {
    if (isImeActive(e)) return;
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void performTranslation(false);
    }
  });

  sourceSelect.addEventListener("change", () => {
    selectedSource = sourceSelect.value as LanguageCode;
    if (sourceInput.value.trim()) void performTranslation(false);
  });
  targetSelect.addEventListener("change", () => {
    selectedTarget = targetSelect.value as LanguageCode;
    if (sourceInput.value.trim()) void performTranslation(false);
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
      sourceInput.value = currentTranslatedText;
      charCountEl.textContent = `${sourceInput.value.length} 字`;
      void performTranslation(false);
    } else if (sourceInput.value.trim()) {
      void performTranslation(false);
    }
  });

  engineSelect.addEventListener("change", async () => {
    const nextEngine = engineSelect.value as TranslationEngine;
    const updated = await api.updateConfig({ ...config, activeEngine: nextEngine });
    renderConfigUI(updated);
    if (sourceInput.value.trim()) void performTranslation(false);
  });

  toggleStagingBtn.addEventListener("click", async () => {
    const updated = await api.updateConfig({
      ...config,
      isTranslationModeEnabled: !config.isTranslationModeEnabled,
    });
    renderConfigUI(updated);
  });

  toggleSelectionBtn.addEventListener("click", async () => {
    const updated = await api.updateConfig({
      ...config,
      isSelectionTranslateEnabled: !config.isSelectionTranslateEnabled,
    });
    renderConfigUI(updated);
  });

  openStagingNowBtn.addEventListener("click", () => void api.showStagingManual());
  openSettingsBtn.addEventListener("click", openSettingsModal);
  fixKeyBtn.addEventListener("click", openSettingsModal);
  translateBtn.addEventListener("click", () => void performTranslation(false));
  clearBtn.addEventListener("click", clearAll);
  copyBtn.addEventListener("click", () => void copyTranslation());

  settingsClose.addEventListener("click", closeSettingsModal);
  settingsCancel.addEventListener("click", closeSettingsModal);
  settingsSave.addEventListener("click", () => void saveSettingsModal());
  cfgEngine.addEventListener("change", syncEngineFields);

  cfgTestBtn.addEventListener("click", async () => {
    cfgTestStatus.textContent = "连接测试中...";
    cfgTestStatus.className = "status-msg";
    try {
      const out = await api.testConnection({
        engine: cfgEngine.value as TranslationEngine,
        deeplApiKey: cfgDeeplKey.value,
        forceProEndpoint: cfgForcePro.checked,
        youdaoAppKey: cfgYoudaoKey.value,
        youdaoAppSecret: cfgYoudaoSecret.value,
      });
      cfgTestStatus.textContent = `连接成功：“${out.translatedText}”（${out.latencyMs}ms）`;
      cfgTestStatus.className = "status-msg ok";
    } catch (err) {
      cfgTestStatus.textContent = String(err);
      cfgTestStatus.className = "status-msg err";
    }
  });

  cfgClearCache.addEventListener("click", async () => {
    await api.clearCache();
    cfgClearCache.textContent = "已清空 ✓";
    window.setTimeout(() => {
      cfgClearCache.textContent = "清空缓存";
    }, 1400);
  });

  window.addEventListener("keydown", async (e) => {
    if (isImeActive(e)) return;
    if (!settingsBackdrop.classList.contains("hidden")) {
      if (e.key === "Escape") {
        e.preventDefault();
        closeSettingsModal();
      }
      return;
    }
    if (e.key === "Escape") {
      e.preventDefault();
      void api.dismissMainWindow(true);
      return;
    }
    const mod = e.ctrlKey || e.metaKey;
    if (!mod) return;
    const k = e.key.toLowerCase();
    if (k === ",") {
      e.preventDefault();
      openSettingsModal();
    } else if (k === "k") {
      e.preventDefault();
      clearAll();
    } else if (k === "r") {
      e.preventDefault();
      void performTranslation(true);
    } else if (k === "e") {
      e.preventDefault();
      const nextEngine: TranslationEngine = config.activeEngine === "deepl" ? "youdao" : "deepl";
      const updated = await api.updateConfig({ ...config, activeEngine: nextEngine });
      renderConfigUI(updated);
      if (sourceInput.value.trim()) void performTranslation(false);
    } else if (k === "c") {
      const sel = window.getSelection()?.toString() ?? "";
      const activeIsInput =
        document.activeElement === sourceInput &&
        sourceInput.selectionStart !== sourceInput.selectionEnd;
      if (!sel && !activeIsInput && currentTranslatedText) {
        e.preventDefault();
        void copyTranslation();
      }
    }
  });

  await listen<AppConfig>("config-updated", (event) => {
    renderConfigUI(event.payload);
  });

  await listen("open-settings", () => {
    openSettingsModal();
  });

  sourceInput.focus();
}

void init();
