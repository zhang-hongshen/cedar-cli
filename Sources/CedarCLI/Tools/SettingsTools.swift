import Foundation
import MLXLMCommon
import ModelCraftKit

@MainActor
enum SettingsTools {
    static func allTools(session: SessionRunner) -> [HostTool] {
        [
            readSettings(session: session),
            updateSettings(session: session),
        ]
    }

    private static func readSettings(session: SessionRunner) -> HostTool {
        HostTool(
            Tool<ReadSettingsInput, SettingsOutput>(
                name: "read_settings",
                description: "Read current Cedar CLI settings and session state: active and default local models, status line items (and available item names), Fn voice input mode (`hold` or `toggle`), on-demand tool loading, current permission level, working directory, and additional working directories. Read-only.",
                parameters: []
            ) { [weak session] _ in
                await MainActor.run {
                    Self.settingsOutput(for: session)
                }
            },
            isReadOnly: true,
            activity: .checkModelCraft,
            icon: "gearshape",
            running: "Reading settings",
            completed: "Read settings",
            failed: "Reading settings failed"
        )
    }

    private static func updateSettings(session: SessionRunner) -> HostTool {
        HostTool(
            Tool<UpdateSettingsInput, SettingsOutput>(
                name: "update_settings",
                description: "Change Cedar CLI settings: footer status line items (or reset to defaults), Fn voice input mode (`hold` or `toggle`), on-demand tool loading, and saved default local model. Changes apply immediately to the live CLI session and persist. Permission level and working directories remain under user control. Returns all settings as they now are.",
                parameters: [
                    .optional(
                        "status_line_items",
                        type: .array(elementType: .string),
                        description: "Ordered footer status line items (pass `[]` to hide the status line). Accepted values: \(StatusLineItem.allCases.map(\.rawValue).joined(separator: ", "))."
                    ),
                    .optional(
                        "reset_status_line",
                        type: .bool,
                        description: "`true` restores the default status line items."
                    ),
                    .optional(
                        "voice_input_mode",
                        type: .string,
                        description: "How the `Fn` key triggers voice dictation: `hold` (hold to record, release to transcribe) or `toggle` (press to start, press again to stop).",
                        extraProperties: ["enum": VoiceInputMode.allCases.map(\.rawValue)]
                    ),
                    .optional(
                        "load_tools_when_needed",
                        type: .bool,
                        description: "`true` starts each thread with core tools and loads deferred tools via search_tools; `false` offers every tool on every request. Applies from the next request."
                    ),
                    .optional(
                        "default_model_id",
                        type: .string,
                        description: "Installed local model identifier to save as the CLI default, or empty string `\"\"` to clear the saved default."
                    ),
                ]
            ) { [weak session] input in
                if let requestedModel = input.defaultModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !requestedModel.isEmpty,
                   let store = await MainActor.run(body: { session?.toolModelStore }) {
                    await store.reload()
                }
                return try await MainActor.run {
                    if input.resetStatusLine == true {
                        CLIRuntime.resetStatusLineItems()
                        session?.applyStatusLineItems(StatusLineItem.defaultItems)
                    } else if let rawItems = input.statusLineItems {
                        var parsed: [StatusLineItem] = []
                        var seen: Set<StatusLineItem> = []
                        for raw in rawItems {
                            guard let item = StatusLineItem(rawValue: raw) else {
                                throw SettingsToolError.invalidStatusLineItem(raw)
                            }
                            if seen.insert(item).inserted {
                                parsed.append(item)
                            }
                        }
                        CLIRuntime.statusLineItems = parsed
                        session?.applyStatusLineItems(parsed)
                    }

                    if let rawVoice = input.voiceInputMode {
                        guard let mode = VoiceInputMode(rawValue: rawVoice) else {
                            throw SettingsToolError.invalidVoiceMode(rawVoice)
                        }
                        CLIRuntime.voiceInputMode = mode
                        session?.applyVoiceInputMode(mode)
                    }

                    if let loadTools = input.loadToolsWhenNeeded {
                        UserSettings.shared.loadToolsWhenNeeded = loadTools
                    }

                    if let rawModel = input.defaultModelID {
                        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty {
                            CLIRuntime.defaultModelID = nil
                        } else if let store = session?.toolModelStore {
                            let matched = try CLIRuntime.resolveModel(query: trimmed, in: store)
                            CLIRuntime.defaultModelID = matched.id
                        } else {
                            CLIRuntime.defaultModelID = trimmed
                        }
                    }

                    return Self.settingsOutput(for: session)
                }
            },
            isReadOnly: false,
            activity: .changeModelCraft,
            icon: "gearshape",
            running: "Changing settings",
            completed: "Changed settings",
            failed: "Settings change failed"
        )
    }

    private static func settingsOutput(for session: SessionRunner?) -> SettingsOutput {
        let items = session?.toolStatusLineItems ?? CLIRuntime.statusLineItems
        let voice = session?.toolVoiceInputMode ?? CLIRuntime.voiceInputMode
        return SettingsOutput(
            activeModelID: session?.toolActiveModel?.id,
            defaultModelID: CLIRuntime.defaultModelID,
            statusLineItems: items.map(\.rawValue),
            availableStatusLineItems: StatusLineItem.allCases.map(\.rawValue),
            voiceInputMode: voice.rawValue,
            loadToolsWhenNeeded: UserSettings.shared.loadToolsWhenNeeded,
            permissionLevel: session?.toolPermissionLevel.rawValue ?? PermissionLevel.auto.rawValue,
            workingDirectory: session?.toolWorkingDirectory.path,
            additionalWorkingDirectories: session?.toolAdditionalWorkingDirectories.map(\.path) ?? []
        )
    }
}

private enum SettingsToolError: LocalizedError {
    case invalidStatusLineItem(String)
    case invalidVoiceMode(String)

    var errorDescription: String? {
        switch self {
        case .invalidStatusLineItem(let value):
            "Unknown status line item `\(value)`. Valid items: \(StatusLineItem.allCases.map(\.rawValue).joined(separator: ", "))."
        case .invalidVoiceMode(let value):
            "Unknown voice input mode `\(value)`. Use `hold` or `toggle`."
        }
    }
}

private struct ReadSettingsInput: Codable {}

private struct UpdateSettingsInput: Codable {
    let statusLineItems: [String]?
    let resetStatusLine: Bool?
    let voiceInputMode: String?
    let loadToolsWhenNeeded: Bool?
    let defaultModelID: String?

    enum CodingKeys: String, CodingKey {
        case statusLineItems = "status_line_items"
        case resetStatusLine = "reset_status_line"
        case voiceInputMode = "voice_input_mode"
        case loadToolsWhenNeeded = "load_tools_when_needed"
        case defaultModelID = "default_model_id"
    }
}

private struct SettingsOutput: Codable {
    let activeModelID: String?
    let defaultModelID: String?
    let statusLineItems: [String]
    let availableStatusLineItems: [String]
    let voiceInputMode: String
    let loadToolsWhenNeeded: Bool
    let permissionLevel: String
    let workingDirectory: String?
    let additionalWorkingDirectories: [String]

    enum CodingKeys: String, CodingKey {
        case activeModelID = "active_model_id"
        case defaultModelID = "default_model_id"
        case statusLineItems = "status_line_items"
        case availableStatusLineItems = "available_status_line_items"
        case voiceInputMode = "voice_input_mode"
        case loadToolsWhenNeeded = "load_tools_when_needed"
        case permissionLevel = "permission_level"
        case workingDirectory = "working_directory"
        case additionalWorkingDirectories = "additional_working_directories"
    }
}
