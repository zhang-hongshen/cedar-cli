import Foundation
import ModelCraftKit

/// Loads user-configured MCP servers from `~/.modelcraft/mcp.json` and registers them
/// into `ModelCraftKit`'s `MCPTool` registry.
@MainActor
enum CLIMCPConfig {
    static var configFileURL: URL {
        CLIRuntime.dataDirectory.appending(path: "mcp.json")
    }

    private static var registeredIDs: Set<String> = []

    struct RefreshResult {
        let server: MCPServer
        let toolCount: Int?
        let error: String?
    }

    @discardableResult
    static func reload() -> [MCPServer] {
        let servers = loadConfiguredServers()
        let nextIDs = Set(servers.map(\.id))
        for staleID in registeredIDs.subtracting(nextIDs) {
            MCPTool.unregister(id: staleID)
        }
        if !servers.isEmpty {
            MCPTool.register(servers)
        }
        registeredIDs = nextIDs
        return servers
    }

    /// Populates the local tool cache for any newly configured server that has not been synced yet.
    static func syncUncached() async {
        let servers = MCPTool.registeredServers.filter { !MCPTool.isInstalled($0) }
        for server in servers {
            try? await MCPTool.install(server)
        }
    }

    /// Reloads `~/.modelcraft/mcp.json` and refreshes `tools/list` for all matching servers.
    static func refresh(serverID: String? = nil) async -> [RefreshResult] {
        let servers = reload()
        let targets: [MCPServer]
        if let serverID, !serverID.isEmpty {
            targets = servers.filter { $0.id.caseInsensitiveCompare(serverID) == .orderedSame }
        } else {
            targets = servers
        }

        var results: [RefreshResult] = []
        for server in targets {
            do {
                try await MCPTool.install(server)
                let count = MCPTool.installedToolSummaries(of: server).count
                results.append(RefreshResult(server: server, toolCount: count, error: nil))
            } catch {
                results.append(RefreshResult(
                    server: server,
                    toolCount: nil,
                    error: error.localizedDescription))
            }
        }
        return results
    }

    private static func loadConfiguredServers() -> [MCPServer] {
        guard let data = try? Data(contentsOf: configFileURL),
              let config = try? JSONDecoder().decode(ConfigFile.self, from: data) else {
            return []
        }

        return config.mcpServers
            .sorted { $0.key < $1.key }
            .compactMap { id, entry in
                let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty,
                      !trimmedID.contains("__"),
                      entry.disabled != true,
                      let transport = entry.transport else {
                    return nil
                }
                let displayName = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                return MCPServer(
                    id: trimmedID,
                    name: (displayName?.isEmpty == false ? displayName! : trimmedID),
                    modelDescription: entry.description,
                    transport: transport)
            }
    }

    private struct ConfigFile: Decodable {
        let mcpServers: [String: ServerEntry]
    }

    private struct ServerEntry: Decodable {
        let name: String?
        let description: String?
        let disabled: Bool?

        // HTTP transport fields
        let url: String?
        let headers: [String: String]?
        let bearerToken: String?
        let token: String?
        let streaming: Bool?

        // Stdio transport fields
        let command: String?
        let args: [String]?
        let env: [String: String]?

        var transport: MCPTransport? {
            if let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawURL.isEmpty,
               let parsedURL = URL(string: rawURL) {
                var resolvedHeaders = headers ?? [:]
                if resolvedHeaders["Authorization"] == nil,
                   let authToken = bearerToken ?? token,
                   !authToken.isEmpty {
                    resolvedHeaders["Authorization"] = "Bearer \(authToken)"
                }
                return .http(
                    url: parsedURL,
                    headers: resolvedHeaders,
                    streaming: streaming ?? false)
            }
            if let rawCommand = command?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawCommand.isEmpty {
                return .stdio(
                    command: rawCommand,
                    arguments: args ?? [],
                    environment: env ?? [:])
            }
            return nil
        }
    }
}
