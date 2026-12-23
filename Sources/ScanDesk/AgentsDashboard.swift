import AppKit
import ScanDeskBridge
import SwiftUI

struct AgentsStatusButton: View {
    static let windowID = "local-mcp"

    @ObservedObject var localMCP: LocalMCP
    var title: LocalizedStringKey = "Agents"
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            openWindow(id: Self.windowID)
        } label: {
            HStack(spacing: ScanDeskStyle.tight) {
                AgentStatusDot(state: localMCP.connectionState)
                Text(title)
            }
        }
        .accessibilityValue(localMCP.connectionState.label)
        .help(localMCP.connectionState.label)
    }
}

struct AgentsDashboard: View {
    private enum Section: String, CaseIterable {
        case activity = "Activity"
        case setup = "Setup"
    }

    @ObservedObject var localMCP: LocalMCP
    @Binding var enabled: Bool
    @Binding var exportFolder: String
    let retry: () -> Void

    @State private var section: Section = .activity
    @State private var guide: MCPSetupGuide = .codex
    @State private var clientLabel = ""
    @State private var scopes = Set<LocalMCP.Scope>()
    @State private var newToken: String?
    @State private var copied = false
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                HStack {
                    Text("Agents").font(.title2.weight(.semibold))
                    Spacer()
                    AgentStatusDot(state: localMCP.connectionState)
                    Text(localMCP.connectionState.label)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Picker("Agents section", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(ScanDeskStyle.standard)
            .background(ScanDeskStyle.panel)
            Divider()
            ScrollView {
                if section == .activity {
                    activity
                } else {
                    setup
                }
            }
            .defaultScrollAnchor(.top)
        }
        .background(ScanDeskStyle.window)
        .confirmationDialog("Clear agent history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { localMCP.clearActivity() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.standard) {
            if !localMCP.clients.isEmpty {
                VStack(alignment: .leading, spacing: ScanDeskStyle.tight) {
                    Text("Connected agents").font(ScanDeskStyle.heading)
                    ForEach(localMCP.clients) { client in
                        Text(client.name).lineLimit(1).help(client.name)
                    }
                }
                Divider()
            }

            if localMCP.activity.isEmpty {
                VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                    Text("No tool calls yet").font(ScanDeskStyle.heading)
                    if localMCP.clients.isEmpty {
                        Text("Connect an agent to see its tool calls here.").foregroundStyle(.secondary)
                        Button("Open Setup") { section = .setup }
                    } else {
                        Text("Run the status tool from a connected agent to check the connection.")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack {
                    Text("Recent tool calls").font(ScanDeskStyle.heading)
                    Spacer()
                    Button("Clear History…") { confirmClear = true }
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(localMCP.activity) { entry in
                        HStack(alignment: .top, spacing: ScanDeskStyle.compact) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.command.activityName).font(.body.weight(.medium))
                                Text(entry.clientName).lineLimit(1).help(entry.clientName)
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: ScanDeskStyle.tight)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(entry.outcome.label)
                                    .foregroundStyle(entry.outcome == .failed ? Color.orange : Color.secondary)
                                Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                            .font(ScanDeskStyle.metadata)
                        }
                        .padding(.vertical, ScanDeskStyle.compact)
                        Divider()
                    }
                }
                Text("The last \(LocalMCP.historyLimit) tool calls are kept on this Mac.")
                    .font(ScanDeskStyle.metadata).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ScanDeskStyle.standard)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.standard) {
            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                Toggle("Enable Agent Connections", isOn: $enabled)
                Text("Connect tools like Codex or Claude to request scans, read page text, suggest names or redactions, and export PDFs using the permissions you grant.")
                    .font(.callout).foregroundStyle(.secondary)
                if let error = localMCP.error {
                    Text(error).font(.callout).foregroundStyle(.secondary)
                    Button("Retry", action: retry)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                Text("Agent permissions").font(ScanDeskStyle.heading)
                ForEach(localMCP.grants) { grant in
                    HStack {
                        Text(grant.name)
                        Spacer()
                        Button("Revoke") { localMCP.revoke(grant.id); newToken = nil }
                    }
                    ForEach(LocalMCP.Scope.allCases, id: \.self) { scope in
                        Toggle(scope.rawValue, isOn: Binding(
                            get: { grant.scopes.contains(scope) },
                            set: { localMCP.setScope(scope, allowed: $0, for: grant.id) }
                        ))
                        .font(.callout)
                    }
                    Divider()
                }
                Text("Pair a new agent").font(.callout.weight(.semibold))
                TextField("Agent name", text: $clientLabel)
                ForEach(LocalMCP.Scope.allCases, id: \.self) { scope in
                    Toggle(scope.rawValue, isOn: Binding(get: { scopes.contains(scope) }, set: { allowed in
                        if allowed { scopes.insert(scope) } else { scopes.remove(scope) }
                    }))
                }
                Button("Create Pairing Token") {
                    newToken = localMCP.pair(name: clientLabel, scopes: scopes)
                    clientLabel = ""
                    scopes = []
                }
                .disabled(clientLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || localMCP.grants.count >= 16)
                if let newToken {
                    Text("Add SCAN_DESK_PAIRING_TOKEN to this server’s environment in your MCP client, paste the token as its value, then restart the connection.")
                    Text(newToken).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Button("Hide Token") { self.newToken = nil }
                }
                Text("Text access lets the agent read each open document. Revoking a token stops further calls. A job already dispatched may finish.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()

            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                Text("Connect an agent").font(ScanDeskStyle.heading)
                Picker("Agent app", selection: $guide) {
                    ForEach(MCPSetupGuide.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Text(guide.instructions).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if let snippet = guide.snippet {
                    ScrollView(.horizontal) {
                        Text(snippet)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(ScanDeskStyle.compact)
                    }
                    .background(ScanDeskStyle.panel, in: RoundedRectangle(cornerRadius: 6))
                    Button(copied ? "Copied" : guide.copyLabel) {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(snippet, forType: .string)
                    }
                } else {
                    Text("This copy of I Still Scan is missing the agent connection helper.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Divider()

            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                Text("Export folder").font(ScanDeskStyle.heading)
                Text(exportFolder.isEmpty ? "Choose where agents save exported PDFs." : exportFolder)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                HStack {
                    Button("Choose Folder…") { Task { await chooseExportFolder() } }
                    if !exportFolder.isEmpty {
                        Button("Clear Folder") { exportFolder = "" }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ScanDeskStyle.standard)
        .onChange(of: guide) { copied = false }
    }

    @MainActor
    private func chooseExportFolder() async {
        let parent = NSApp.keyWindow
        let picker = NSOpenPanel()
        picker.title = "Choose an export folder for agents"
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        if !exportFolder.isEmpty { picker.directoryURL = URL(fileURLWithPath: exportFolder, isDirectory: true) }
        let response: NSApplication.ModalResponse
        if let parent {
            response = await picker.beginSheetModal(for: parent)
        } else {
            response = picker.runModal()
        }
        if response == .OK, let url = picker.url { exportFolder = url.resolvingSymlinksInPath().path }
    }
}

private struct AgentStatusDot: View {
    let state: LocalMCP.ConnectionState

    var body: some View {
        Circle()
            .fill(state.color)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

private extension LocalMCP.ConnectionState {
    var label: String {
        switch self {
        case .off: "Agent connections are off"
        case .waiting: "Waiting for an agent"
        case .connected(let count): count == 1 ? "1 agent connected" : "\(count) agents connected"
        case .unavailable: "Agent connections unavailable"
        }
    }

    var color: Color {
        switch self {
        case .off, .waiting: .secondary
        case .connected: .green
        case .unavailable: .orange
        }
    }
}

private extension ScanCommand {
    var activityName: String {
        switch self {
        case .status: "Check status"
        case .startScan: "Start scan"
        case .cancelScan: "Cancel scan"
        case .pairDuplex: "Pair duplex passes"
        case .exportPDF: "Export PDF"
        case .getOCRText: "Get OCR text"
        case .suggestPDFName: "Suggest PDF name"
        case .suggestRedactions: "Suggest redactions"
        }
    }
}

private extension MCPActivity.Outcome {
    var label: String {
        switch self {
        case .completed: "Completed"
        case .accepted: "Accepted"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        }
    }
}

private enum MCPSetupGuide: String, CaseIterable {
    case codex = "Codex"
    case claudeDesktop = "Claude Desktop"
    case claudeCode = "Claude Code"
    case other = "Other STDIO client"

    var instructions: String {
        switch self {
        case .codex:
            "In Codex, open Settings → MCP servers. Use i-still-scan as the server name, choose STDIO, and paste the command path below. If you have a scan-desk entry, update it and keep its pairing token. Save and restart."
        case .claudeDesktop:
            "In Claude Desktop, open Settings → Developer → Edit Config. Merge i-still-scan into mcpServers, then restart Claude Desktop."
        case .claudeCode:
            "Run this command in Terminal, then open a Claude Code session and use /mcp to check the connection."
        case .other:
            "Add a local STDIO server named i-still-scan. Use the command path below and leave its arguments empty."
        }
    }

    var snippet: String? {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/scandesk-mcp").path
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        switch self {
        case .codex, .other:
            return path
        case .claudeDesktop:
            let config = ["mcpServers": ["i-still-scan": ["command": path]]]
            let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
            return data.map { String(decoding: $0, as: UTF8.self) }
        case .claudeCode:
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "claude mcp add --scope user --transport stdio i-still-scan -- \(quoted)"
        }
    }

    var copyLabel: String {
        switch self {
        case .codex, .other: "Copy Command Path"
        case .claudeDesktop: "Copy JSON"
        case .claudeCode: "Copy Terminal Command"
        }
    }
}
