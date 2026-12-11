import { invoke } from "@tauri-apps/api/core";
import type {
  AppConfig,
  InjectResult,
  LanguageCode,
  PlatformCapabilities,
  TranslationEngine,
  TranslationOutput,
} from "./types";

export const api = {
  getConfig: () => invoke<AppConfig>("get_config"),
  updateConfig: (config: AppConfig) => invoke<AppConfig>("update_config", { config }),
  getCapabilities: () => invoke<PlatformCapabilities>("get_capabilities"),

  translateText: (params: {
    text: string;
    source: LanguageCode;
    target: LanguageCode;
    engine?: TranslationEngine;
    bypassCache?: boolean;
  }) =>
    invoke<TranslationOutput>("translate_text", {
      text: params.text,
      source: params.source,
      target: params.target,
      engine: params.engine ?? null,
      bypassCache: params.bypassCache ?? false,
    }),

  testConnection: (params: {
    engine: TranslationEngine;
    deeplApiKey: string;
    forceProEndpoint: boolean;
    youdaoAppKey: string;
    youdaoAppSecret: string;
  }) => invoke<TranslationOutput>("test_connection", params),

  clearCache: () => invoke<void>("clear_cache"),
  stagingReadyForReplay: () => invoke<void>("staging_ready_for_replay"),
  takePendingStagingOpen: () =>
    invoke<import("./types").StagingOpenPayload | null>("take_pending_staging_open"),
  takePendingSelectionOpen: () =>
    invoke<import("./types").SelectionOpenPayload | null>("take_pending_selection_open"),
  commitStagingText: (text: string, forceAutoSend: boolean) =>
    invoke<InjectResult>("commit_staging_text", { text, forceAutoSend }),
  dismissStaging: (restoreFocus: boolean) => invoke<void>("dismiss_staging", { restoreFocus }),
  dismissSelection: (restoreFocus: boolean) => invoke<void>("dismiss_selection", { restoreFocus }),
  dismissMainWindow: (restoreFocus: boolean) =>
    invoke<void>("dismiss_main_window", { restoreFocus }),
  resizeFloatingWindow: (label: "staging" | "selection", width: number, height: number) =>
    invoke<void>("resize_floating_window", { label, width, height }),
  openSettingsWindow: () => invoke<void>("open_settings_window"),
  showStagingManual: () => invoke<void>("show_staging_manual"),
  copyToClipboard: (text: string) => invoke<void>("copy_to_clipboard", { text }),
};
