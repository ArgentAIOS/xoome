import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Settings").font(.title2).bold()
                Spacer()
                Button("Done") { saveAndClose() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("Transcription (Deepgram)") {
                        SecureField("Deepgram API Key", text: $appState.config.deepgramApiKey)
                            .textFieldStyle(.roundedBorder)
                    }

                    section("AI (Anthropic Claude)") {
                        SecureField("Anthropic API Key", text: $appState.config.anthropicApiKey)
                            .textFieldStyle(.roundedBorder)
                        Picker("Model", selection: $appState.config.anthropicModel) {
                            Text("Claude Haiku 4.5 (fast)").tag("claude-haiku-4-5-20251001")
                            Text("Claude Sonnet 4.6 (balanced)").tag("claude-sonnet-4-6")
                            Text("Claude Opus 4.7 (best)").tag("claude-opus-4-7")
                        }
                        .pickerStyle(.menu)
                    }

                    section("Bring your own model (optional)") {
                        Toggle("Use a custom OpenAI-compatible endpoint",
                               isOn: $appState.config.customModelEnabled)
                        if appState.config.customModelEnabled {
                            TextField("Model ID (e.g. llama-3.3-70b)",
                                      text: $appState.config.customModelId)
                                .textFieldStyle(.roundedBorder)
                            TextField("Endpoint URL (e.g. http://localhost:8000/v1)",
                                      text: $appState.config.customEndpoint)
                                .textFieldStyle(.roundedBorder)
                            SecureField("API Key (optional for local)",
                                        text: $appState.config.customApiKey)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    section("Pendant (optional)") {
                        Toggle("Enable Limitless / Omi Pendant integration",
                               isOn: $appState.config.pendantEnabled)
                        Text("Off by default. When enabled, XooMe asks for Bluetooth permission and connects to the pendant in range. Pendant recordings appear in the Lifelog (separate from regular Transcripts).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if appState.config.pendantEnabled {
                            Toggle("Auto-stream real-time audio when pendant is connected",
                                   isOn: $appState.config.pendantAutoStreamRealtime)
                            Text("Off recommended. Real-time streaming over BLE is for debugging — when you're at your Mac, the system audio + mic capture above is the better experience. Leave off and use Sync now to drain stored recordings.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    section("Defaults") {
                        Picker("Default format", selection: $appState.config.defaultFormat) {
                            Text("Markdown").tag("md")
                            Text("Plain text").tag("txt")
                        }
                        Picker("Default speakers", selection: $appState.config.defaultNumSpeakers) {
                            Text("Auto-detect").tag("auto")
                            Text("1").tag("1")
                            Text("2").tag("2")
                            Text("3").tag("3")
                            Text("4").tag("4")
                        }
                        Toggle("Auto-save next to source file",
                               isOn: $appState.config.autoSave)
                    }
                }
                .padding()
            }
        }
        .frame(width: 560, height: 560)
    }

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.caption).foregroundStyle(.secondary)
            content()
            Divider()
        }
    }

    private func saveAndClose() {
        Storage.saveConfig(appState.config)
        appState.selectedView = .transcripts
    }
}
