import SwiftUI

struct PDFExportSettings: Codable, Equatable {
    var naming: ScanFilename.Options
    var compression: PDFExport.Compression
    var searchable: Bool
    var flattenMarkup = true
}

struct PDFExportPreset: Codable, Identifiable {
    let id: UUID
    let name: String
    var settings: PDFExportSettings
}

@MainActor
final class PDFExportPresets: ObservableObject {
    private static let key = "pdfExportPresets"
    private let defaults: UserDefaults
    @Published private(set) var items: [PDFExportPreset]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: Self.key).flatMap {
            try? PropertyListDecoder().decode([PDFExportPreset].self, from: $0)
        } ?? []
    }

    func add(named value: String, settings: PDFExportSettings) -> UUID? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.caseInsensitiveCompare("Current Settings") != .orderedSame,
              !items.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        let preset = PDFExportPreset(id: UUID(), name: name, settings: settings)
        items.append(preset)
        save()
        return preset.id
    }

    func update(_ id: UUID, settings: PDFExportSettings) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].settings = settings
        save()
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? PropertyListEncoder().encode(items) { defaults.set(data, forKey: Self.key) }
    }
}

struct PDFExportDraft: Identifiable {
    let id = UUID()
    let pages: [DocumentPage.Version]
    let selection: Set<UUID>?
    let date: Date
    let name: String
    let lastFilename: String?
    let redacted: Bool
    let hasFlattenableMarkup: Bool
    let settings: PDFExportSettings

    var title: String {
        if redacted { return "Save Redacted Copy" }
        return selection == nil ? "Save PDF" : "Save Selected Pages"
    }

    func filename(for options: ScanFilename.Options, usesCurrentName: Bool) -> String? {
        if usesCurrentName, options == settings.naming, let lastFilename { return lastFilename }
        return ScanFilename(title: name, options: options)
            .filename(date: date, pageCount: pages.count, forSelection: selection != nil, redacted: redacted)
    }
}

struct PDFExportSheet: View {
    let draft: PDFExportDraft
    @ObservedObject var presets: PDFExportPresets
    let hasOCREngine: Bool
    let continueToSave: (PDFExportSettings, String) -> Void
    let cancel: () -> Void
    @State var settings: PDFExportSettings
    @State private var selectedPresetID: UUID?
    @State private var namingPreset = false
    @State private var deletingPreset = false
    @State private var presetName = ""
    @State private var presetError: String?

    private var selectedPreset: PDFExportPreset? { presets.items.first { $0.id == selectedPresetID } }
    private var filename: String? { draft.filename(for: settings.naming, usesCurrentName: selectedPresetID == nil) }
    private var needsOCREngine: Bool { settings.searchable && !hasOCREngine }

    var body: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.standard) {
            HStack(alignment: .firstTextBaseline) {
                Text(draft.title).font(ScanDeskStyle.heading).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(draft.pages.count == 1 ? "1 page" : "\(draft.pages.count) pages")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                Picker("Preset", selection: Binding(get: { selectedPresetID }, set: { id in
                    selectedPresetID = id
                    settings = presets.items.first { $0.id == id }?.settings ?? draft.settings
                    presetError = nil
                })) {
                    Text("Current Settings").tag(nil as UUID?)
                    ForEach(presets.items) { preset in Text(preset.name).tag(Optional(preset.id)) }
                }
                .frame(maxWidth: .infinity)
                presetMenu
            }
            if let presetError {
                Text(presetError).font(.caption).foregroundStyle(.red)
            }
            Divider()
            Label(filename ?? "Check the filename pattern in File → Rename PDF.", systemImage: "doc.text")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(filename == nil ? Color.red : Color.primary)
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityLabel("Filename preview")
                .accessibilityValue(filename ?? "Invalid filename pattern")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(ScanDeskStyle.compact)
                .background(ScanDeskStyle.panel, in: RoundedRectangle(cornerRadius: 5))
            Divider()
            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                Picker("Compression", selection: $settings.compression) {
                    ForEach(PDFExport.Compression.allCases, id: \.self) { profile in Text(profile.title).tag(profile) }
                }
                .help("Lower image resolution makes scanned PDFs smaller. Searchable text is preserved.")
                Toggle("Searchable PDF", isOn: $settings.searchable).toggleStyle(.checkbox)
                if needsOCREngine {
                    Text("Configure Indra in Settings or turn off Searchable PDF to continue.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if draft.hasFlattenableMarkup {
                    Toggle("Flatten text and signatures", isOn: $settings.flattenMarkup).toggleStyle(.checkbox)
                }
                if draft.redacted {
                    Text("The redacted copy flattens pages and removes comments and source metadata.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Choose Location…") { if let filename { continueToSave(settings, filename) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(filename == nil || needsOCREngine)
            }
        }
        .frame(width: 440)
        .padding(ScanDeskStyle.roomy)
        .alert("Save Export Preset", isPresented: $namingPreset) {
            TextField("Preset name", text: $presetName)
            Button("Save") {
                if let id = presets.add(named: presetName, settings: settings) {
                    selectedPresetID = id
                    presetError = nil
                } else {
                    presetError = "Enter a unique preset name."
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete Export Preset?", isPresented: $deletingPreset, presenting: selectedPreset) { preset in
            Button("Delete", role: .destructive) {
                presets.remove(preset.id)
                selectedPresetID = nil
                presetError = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: { preset in
            Text("Delete the “\(preset.name)” preset?")
        }
    }

    @ViewBuilder
    private var presetMenu: some View {
        if let selectedPreset {
            Menu {
                Button("Save as New Preset…", action: nameNewPreset).disabled(filename == nil)
                Button("Update Preset") { presets.update(selectedPreset.id, settings: settings) }
                    .disabled(selectedPreset.settings == settings || filename == nil)
                Button("Delete Preset…", role: .destructive) { deletingPreset = true }
            } label: {
                Label("Manage Export Preset", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Save, update, or delete an export preset")
        } else {
            Button("Save Preset…", action: nameNewPreset).disabled(filename == nil)
        }
    }

    private func nameNewPreset() {
        presetName = ""
        namingPreset = true
    }
}
