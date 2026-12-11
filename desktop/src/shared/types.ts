export type TranslationEngine = "deepl" | "youdao";
export type ConfirmKey = "enter" | "tab" | "space" | "ctrl_enter";
export type DeliveryMode = "insert_only" | "insert_and_send";
export type AutoSendKey = "enter" | "ctrl_enter";

export type LanguageCode =
  | "auto"
  | "zh-Hans"
  | "zh-Hant"
  | "en"
  | "ja"
  | "ko"
  | "fr"
  | "de"
  | "es"
  | "ru"
  | "pt"
  | "it";

export interface LanguageOption {
  code: LanguageCode;
  name: string;
  shortName: string;
}

export const ALL_LANGUAGES: LanguageOption[] = [
  { code: "auto", name: "自动检测", shortName: "自动" },
  { code: "zh-Hans", name: "简体中文", shortName: "中" },
  { code: "zh-Hant", name: "繁體中文", shortName: "繁" },
  { code: "en", name: "英语", shortName: "EN" },
  { code: "ja", name: "日语", shortName: "JA" },
  { code: "ko", name: "韩语", shortName: "KO" },
  { code: "fr", name: "法语", shortName: "FR" },
  { code: "de", name: "德语", shortName: "DE" },
  { code: "es", name: "西班牙语", shortName: "ES" },
  { code: "ru", name: "俄语", shortName: "RU" },
  { code: "pt", name: "葡萄牙语", shortName: "PT" },
  { code: "it", name: "意大利语", shortName: "IT" },
];

export const TARGET_LANGUAGES: LanguageOption[] = ALL_LANGUAGES.filter((l) => l.code !== "auto");

export const QUICK_TARGET_LANGUAGES: LanguageCode[] = ["en", "ja", "ko", "fr", "de", "zh-Hans"];

export const ENGINE_OPTIONS: { code: TranslationEngine; name: string; shortName: string }[] = [
  { code: "deepl", name: "DeepL API", shortName: "DeepL" },
  { code: "youdao", name: "有道智云翻译", shortName: "有道" },
];

export function languageDisplayName(code: LanguageCode | null | undefined): string {
  return ALL_LANGUAGES.find((l) => l.code === code)?.name ?? "自动检测";
}

export function confirmKeyLabel(key: ConfirmKey): string {
  switch (key) {
    case "enter":
      return "Enter";
    case "tab":
      return "Tab";
    case "space":
      return "Space";
    case "ctrl_enter":
      return "Ctrl+Enter";
  }
}

export interface AppConfig {
  activeEngine: TranslationEngine;
  deeplApiKey: string;
  forceProEndpoint: boolean;
  youdaoAppKey: string;
  youdaoAppSecret: string;
  triggerHotkey: string;
  confirmKey: ConfirmKey;
  deliveryMode: DeliveryMode;
  autoSendKey: AutoSendKey;
  enablePhraseCache: boolean;
  isTranslationModeEnabled: boolean;
  isSelectionTranslateEnabled: boolean;
  selectionHotkey: string;
  mainWindowHotkey: string;
  stagingSourceLanguage: LanguageCode;
  stagingTargetLanguage: LanguageCode;
}

export interface TranslationOutput {
  sourceText: string;
  translatedText: string;
  detectedSourceLanguage: string | null;
  detectedLanguage: LanguageCode | null;
  sourceLanguage: LanguageCode;
  targetLanguage: LanguageCode;
  engine: TranslationEngine;
  dictionaryDetails: string | null;
  fromCache: boolean;
  latencyMs: number;
}

export interface PlatformCapabilities {
  os: string;
  session: string;
  supportsTypingAutopopup: boolean;
  supportsAutoPaste: boolean;
  note: string;
}

export interface InjectResult {
  pasted: boolean;
  copiedOnly: boolean;
  message: string | null;
}

export interface SelectionOpenPayload {
  text: string;
  sourceLanguage: LanguageCode;
  targetLanguage: LanguageCode;
}

export interface StagingOpenPayload {
  fromTypingHook: boolean;
}

export function isAuthLikeError(message: string): boolean {
  return (
    message.includes("403") ||
    message.includes("[108]") ||
    message.includes("[110]") ||
    message.includes("[202]") ||
    message.includes("密钥") ||
    message.includes("API Key")
  );
}
