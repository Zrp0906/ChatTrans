import { listen } from "@tauri-apps/api/event";
import { api } from "./shared/api";
import {
  ALL_LANGUAGES,
  ENGINE_OPTIONS,
  QUICK_TARGET_LANGUAGES,
  TARGET_LANGUAGES,
  confirmKeyLabel,
  isAuthLikeError,
  languageDisplayName,
  type AppConfig,
  type LanguageCode,
  type StagingOpenPayload,
  type TranslationEngine,
  type TranslationOutput,
} from "./shared/types";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

const cardEl = $<HTMLDivElement>("staging-card");
const sourceSelect = $<HTMLSelectElement>("stg-source");
const targetSelect = $<HTMLSelectElement>("stg-target");
const engineSelect = $<HTMLSelectElement>("stg-engine");
const spinnerEl = $<HTMLSpanElement>("stg-spinner");
const modeBtn = $<HTMLButtonElement>("stg-mode");
const settingsBtn = $<HTMLButtonElement>("stg-settings");
const closeBtn = $<HTMLButtonElement>("stg-close");
const inputEl = $<HTMLTextAreaElement>("stg-input");
const previewSection = $<HTMLDivElement>("stg-preview-section");
const accentLine = $<HTMLDivElement>("stg-accent-line");
const previewTextEl = $<HTMLDivElement>("stg-preview-text");
const metaEl = $<HTMLSpanElement>("stg-meta");
const fixKeyBtn = $<HTMLButtonElement>("stg-fix-key");
const hintEl = $<HTMLSpanElement>("stg-hint");

type Phase =
  | { kind: "editing" }
  | { kind: "translating"; sourceText: string }
  | { kind: "preview"; output: TranslationOutput }
  | { kind: "error"; sourceText: string; message: string };

let config: AppConfig;
let phase: Phase = { kind: "editing" };
let requestGen = 0;
let isComposing = false;
let lastCompositionEndAt = 0;
let hasTypedInSession = false;
let emptyDismissTimer: number | null = null;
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
  const nextInputH = Math.min(Math.max(inputEl.scrollHeight, 40), 98);
  inputEl.style.height = `${nextInputH}px`;
  requestAnimationFrame(() => {
    const totalH = Math.ceil(cardEl.getBoundingClientRect().height) + 14;
    void api.resizeFloatingWindow("staging", 520, Math.min(Math.max(totalH, 118), 320));
  });
}

function renderPhase() {
  const confirmLbl = confirmKeyLabel(config.confirmKey);
  inputEl.placeholder = `输入内容，按 ${confirmLbl} 翻译为${languageDisplayName(config.stagingTargetLanguage)}...`;
  modeBtn.textContent = config.deliveryMode === "insert_and_send" ? "自动发" : "手动发";
  sourceSelect.value = config.stagingSourceLanguage;
  targetSelect.value = config.stagingTargetLanguage;
  engineSelect.value = config.activeEngine;

  switch (phase.kind) {
    case "editing":
      spinnerEl.classList.add("hidden");
      previewSection.classList.add("hidden");
      fixKeyBtn.classList.add("hidden");
      hintEl.textContent = `${confirmLbl} 翻译 · Ctrl+1~6 切语种 · Ctrl+E 切引擎 · Esc 隐藏`;
      break;

    case "translating":
      spinnerEl.classList.remove("hidden");
      previewSection.classList.add("hidden");
      fixKeyBtn.classList.add("hidden");
      hintEl.textContent = `${config.activeEngine === "deepl" ? "DeepL" : "有道"} 翻译中... · 退格修改 · Esc 取消`;
      break;

    case "preview":
      spinnerEl.classList.add("hidden");
      previewSection.classList.remove("hidden");
      fixKeyBtn.classList.add("hidden");
      accentLine.className = `accent-line ${phase.output.engine === "youdao" ? "youdao" : ""}`;
      previewTextEl.className = "preview-text";
      previewTextEl.textContent = phase.output.translatedText;
      metaEl.textContent = phase.output.fromCache ? "⚡ 缓存" : `${phase.output.latencyMs}ms`;
      hintEl.textContent =
        config.deliveryMode === "insert_and_send"
          ? `${confirmLbl} 填入并发送 · 退格修改 · Esc 隐藏`
          : config.confirmKey === "ctrl_enter"
            ? `${confirmLbl} 填入聊天栏 · Ctrl+Shift+Enter 直接发 · 退格修改 · Esc 隐藏`
            : `${confirmLbl} 填入聊天栏 · Ctrl+Enter 直接发 · 退格修改 · Esc 隐藏`;
      break;

    case "error":
      spinnerEl.classList.add("hidden");
      previewSection.classList.remove("hidden");
      accentLine.className = "accent-line error";
      previewTextEl.className = "preview-text error";
      previewTextEl.textContent = phase.message;
      metaEl.textContent = "";
      fixKeyBtn.classList.toggle("hidden", !isAuthLikeError(phase.message));
      hintEl.textContent = `${confirmLbl} 重试 · 退格修改 · Esc 隐藏`;
      break;
  }

  fitWindowHeight();
}

function resetSession() {
  if (emptyDismissTimer !== null) {
    window.clearTimeout(emptyDismissTimer);
    emptyDismissTimer = null;
  }
  requestGen += 1;
  inputEl.value = "";
  hasTypedInSession = false;
  phase = { kind: "editing" };
  renderPhase();
}

async function triggerTranslation(sourceText: string) {
  requestGen += 1;
  const gen = requestGen;
  phase = { kind: "translating", sourceText };
  renderPhase();

  try {
    const out = await api.translateText({
      text: sourceText,
      source: config.stagingSourceLanguage,
      target: config.stagingTargetLanguage,
      engine: config.activeEngine,
    });
    if (gen !== requestGen) return;
    if (phase.kind === "translating" && phase.sourceText === sourceText) {
      phase = { kind: "preview", output: out };
      renderPhase();
    }
  } catch (err) {
    if (gen !== requestGen) return;
    if (phase.kind === "translating" && phase.sourceText === sourceText) {
      phase = { kind: "error", sourceText, message: String(err) };
      renderPhase();
    }
  }
}

async function handleConfirm(forceAutoSend: boolean) {
  const trimmed = inputEl.value.trim();
  if (phase.kind === "editing" || phase.kind === "error") {
    if (!trimmed) return;
    await triggerTranslation(trimmed);
    return;
  }
  if (phase.kind === "translating") {
    return;
  }
  if (phase.kind === "preview") {
    const text = phase.output.translatedText;
    if (!text) return;
    try {
      const result = await api.commitStagingText(text, forceAutoSend);
      if (!result.pasted && !result.copiedOnly && result.message) {
        phase = { kind: "error", sourceText: inputEl.value.trim(), message: result.message };
        renderPhase();
        return;
      }
      resetSession();
    } catch (err) {
      phase = { kind: "error", sourceText: inputEl.value.trim(), message: String(err) };
      renderPhase();
    }
  }
}

function retranslateIfActive() {
  const trimmed = inputEl.value.trim();
  if (trimmed && phase.kind !== "editing") {
    void triggerTranslation(trimmed);
  } else {
    renderPhase();
  }
  inputEl.focus();
}

function handleStagingOpen(payload: StagingOpenPayload) {
  resetSession();
  inputEl.focus();
  if (payload.fromTypingHook) {
    window.setTimeout(() => {
      inputEl.focus();
      void api.stagingReadyForReplay();
    }, 24);
  }
}

async function init() {
  populateSelect(sourceSelect, ALL_LANGUAGES);
  populateSelect(targetSelect, TARGET_LANGUAGES);
  populateSelect(
    engineSelect,
    ENGINE_OPTIONS.map((e) => ({ code: e.code, name: e.shortName })),
  );

  // Register listeners BEFORE awaiting getConfig() so cold-start open events are never dropped
  await listen<AppConfig>("config-updated", (event) => {
    config = event.payload;
    renderPhase();
  });

  await listen<StagingOpenPayload>("staging-open", (event) => {
    if (config) {
      handleStagingOpen(event.payload);
    }
  });

  await listen("staging-reset", () => {
    if (config) {
      resetSession();
    }
  });

  await listen("staging-blur", () => {
    if (isSelectInteracting) return;
    if (config) {
      resetSession();
    }
    void api.dismissStaging(false);
  });

  config = await api.getConfig();
  renderPhase();

  const pending = await api.takePendingStagingOpen();
  if (pending) {
    handleStagingOpen(pending);
  }

  inputEl.addEventListener("compositionstart", () => {
    isComposing = true;
    hasTypedInSession = true;
  });
  inputEl.addEventListener("compositionend", () => {
    isComposing = false;
    lastCompositionEndAt = performance.now();
  });

  inputEl.addEventListener("input", () => {
    if (emptyDismissTimer !== null) {
      window.clearTimeout(emptyDismissTimer);
      emptyDismissTimer = null;
    }
    if (inputEl.value.length > 0 || isComposing) {
      hasTypedInSession = true;
    }

    // Always cancel in-flight translation and reset phase BEFORE scheduling auto-dismiss
    requestGen += 1;
    phase = { kind: "editing" };

    if (inputEl.value.length === 0 && !isComposing && hasTypedInSession) {
      emptyDismissTimer = window.setTimeout(() => {
        if (inputEl.value.length === 0 && !isComposing) {
          resetSession();
          void api.dismissStaging(true);
        }
      }, 160);
      return;
    }
    renderPhase();
  });

  inputEl.addEventListener("keydown", (e) => {
    if (isImeActive(e)) return;

    if (e.key === "Escape") {
      e.preventDefault();
      resetSession();
      void api.dismissStaging(true);
      return;
    }

    const mod = e.ctrlKey || e.metaKey;
    if (e.key === "Enter") {
      if (config.confirmKey === "enter") {
        if (!mod && !e.shiftKey && !e.altKey) {
          e.preventDefault();
          void handleConfirm(false);
        } else if (mod && !e.shiftKey) {
          e.preventDefault();
          void handleConfirm(true);
        }
      } else if (config.confirmKey === "ctrl_enter") {
        if (mod && e.shiftKey) {
          e.preventDefault();
          void handleConfirm(true);
        } else if (mod && !e.shiftKey) {
          e.preventDefault();
          void handleConfirm(false);
        }
      } else if (mod && !e.shiftKey) {
        e.preventDefault();
        void handleConfirm(true);
      }
      return;
    }

    if (e.key === "Tab" && config.confirmKey === "tab" && !mod && !e.shiftKey) {
      e.preventDefault();
      void handleConfirm(false);
      return;
    }

    if (e.key === " " && config.confirmKey === "space" && !mod && !e.shiftKey) {
      e.preventDefault();
      void handleConfirm(false);
    }
  });

  window.addEventListener("keydown", async (e) => {
    if (isImeActive(e)) return;
    if (e.key === "Escape") {
      e.preventDefault();
      resetSession();
      void api.dismissStaging(true);
      return;
    }
    const mod = e.ctrlKey || e.metaKey;
    if (!mod || e.shiftKey || e.altKey) return;
    const k = e.key.toLowerCase();
    if (k >= "1" && k <= "6") {
      e.preventDefault();
      const target = QUICK_TARGET_LANGUAGES[Number(k) - 1];
      config = await api.updateConfig({ ...config, stagingTargetLanguage: target });
      retranslateIfActive();
    } else if (k === "e") {
      e.preventDefault();
      const nextEngine: TranslationEngine = config.activeEngine === "deepl" ? "youdao" : "deepl";
      config = await api.updateConfig({ ...config, activeEngine: nextEngine });
      retranslateIfActive();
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

  sourceSelect.addEventListener("change", async () => {
    config = await api.updateConfig({
      ...config,
      stagingSourceLanguage: sourceSelect.value as LanguageCode,
    });
    retranslateIfActive();
  });

  targetSelect.addEventListener("change", async () => {
    config = await api.updateConfig({
      ...config,
      stagingTargetLanguage: targetSelect.value as LanguageCode,
    });
    retranslateIfActive();
  });

  engineSelect.addEventListener("change", async () => {
    config = await api.updateConfig({
      ...config,
      activeEngine: engineSelect.value as TranslationEngine,
    });
    retranslateIfActive();
  });

  modeBtn.addEventListener("click", async () => {
    config = await api.updateConfig({
      ...config,
      deliveryMode: config.deliveryMode === "insert_only" ? "insert_and_send" : "insert_only",
    });
    renderPhase();
    inputEl.focus();
  });

  const openPrefs = () => {
    resetSession();
    void api.dismissStaging(false);
    void api.openSettingsWindow();
  };
  settingsBtn.addEventListener("click", openPrefs);
  fixKeyBtn.addEventListener("click", openPrefs);

  closeBtn.addEventListener("click", () => {
    resetSession();
    void api.dismissStaging(true);
  });
}

void init();
