import Foundation
import MLXLMCommon
import ModelCraftKit

@MainActor
enum ModelTools {
    static func allTools(session: SessionRunner) -> [HostTool] {
        [
            listModels(session: session),
            selectModel(session: session),
        ]
    }

    private static func listModels(session: SessionRunner) -> HostTool {
        HostTool(
            Tool<ListModelsInput, [ModelOutput]>(
                name: "list_models",
                description: "List installed local language models available in Cedar CLI with their model_id, display name, size in bytes, context window size, and whether each is currently active or saved as default. Read-only.",
                parameters: []
            ) { [weak session] _ in
                if let store = await MainActor.run(body: { session?.toolModelStore }) {
                    await store.reload()
                }
                return await MainActor.run {
                    let models = session?.toolModelStore.models ?? []
                    let activeID = session?.toolActiveModel?.id
                    let defaultID = CLIRuntime.defaultModelID
                    return models.map { model in
                        ModelOutput(
                            modelID: model.id,
                            displayName: model.displayName,
                            sizeBytes: model.size,
                            contextWindow: model.contextWindow,
                            isActive: model.id == activeID,
                            isDefault: model.id == defaultID
                        )
                    }
                }
            },
            isReadOnly: true,
            activity: .checkModelCraft,
            icon: "cube.box",
            running: "Listing local models",
            completed: "Listed local models",
            failed: "Listing models failed"
        )
    }

    private static func selectModel(session: SessionRunner) -> HostTool {
        HostTool(
            Tool<SelectModelInput, ModelOutput>(
                name: "select_model",
                description: "Switch the active local language model for this CLI session to an installed model matching `model_id` (exact ID, repo suffix, or partial match). Takes effect from the next turn. Call list_models to inspect available models.",
                parameters: [
                    .required("model_id", type: .string, description: "Installed model identifier or name from list_models."),
                    .optional("save_as_default", type: .bool, description: "Whether to also save this model as the CLI default for future sessions. Defaults to `true`."),
                ]
            ) { [weak session] input in
                guard let store = await MainActor.run(body: { session?.toolModelStore }) else {
                    throw ModelToolError.sessionUnavailable
                }
                await store.reload()
                return try await MainActor.run {
                    guard let session else {
                        throw ModelToolError.sessionUnavailable
                    }
                    let matched = try CLIRuntime.resolveModel(query: input.modelID, in: store)
                    session.applyActiveModel(matched)
                    if input.saveAsDefault ?? true {
                        CLIRuntime.defaultModelID = matched.id
                    }
                    return ModelOutput(
                        modelID: matched.id,
                        displayName: matched.displayName,
                        sizeBytes: matched.size,
                        contextWindow: matched.contextWindow,
                        isActive: true,
                        isDefault: CLIRuntime.defaultModelID == matched.id
                    )
                }
            },
            isReadOnly: false,
            activity: .changeModelCraft,
            icon: "cube.box",
            running: "Switching model",
            completed: "Switched model",
            failed: "Switching model failed"
        )
    }
}

private enum ModelToolError: LocalizedError {
    case sessionUnavailable

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable:
            "CLI session is unavailable."
        }
    }
}

private struct ListModelsInput: Codable {}

private struct SelectModelInput: Codable {
    let modelID: String
    let saveAsDefault: Bool?

    enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case saveAsDefault = "save_as_default"
    }
}

private struct ModelOutput: Codable {
    let modelID: String
    let displayName: String
    let sizeBytes: Int64
    let contextWindow: Int
    let isActive: Bool
    let isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case displayName = "display_name"
        case sizeBytes = "size_bytes"
        case contextWindow = "context_window"
        case isActive = "is_active"
        case isDefault = "is_default"
    }
}
