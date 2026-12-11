import SwiftUI
import UniformTypeIdentifiers
import SeshatCore

// MARK: - SETT-05 · Sources

/// Every device and app that has written data, grouped into sources. A source is a tile with a
/// table of its devices; devices can be dragged within a source or onto another one.
struct SourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var sources: [PriorityRow] = []
    @State private var devices: [Int64: [DeviceRow]] = [:]
    @State private var error: String?
    @State private var renaming: PriorityRow?
    @State private var newName = ""
    @State private var combining = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Sources").font(Theme.screenTitle)
                    Spacer()
                    Button("Combine Devices…") { combining = true }
                        .disabled(sources.count < 2)
                        .help("Pick two or more sources and make them one")
                }
                Text("Every device and app that has written data. Devices of the same type are combined into one source, so a watch and the one it replaced count as a single Apple Watch. The order sources are used in is set on the Priorities tab.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                ForEach(sources) { source in
                    SourceTile(source: source, devices: devices[source.sourceID] ?? [], others: sources.filter { $0.sourceID != source.sourceID },
                               rename: { newName = source.name; renaming = source },
                               perform: perform,
                               setUsed: { device, used in setUsed(device, used, in: source.sourceID) })
                }

                Text("Drag a device onto another source to move it there, or within a source to change its order. Inside a source, the higher device is used where two overlap, so the current device goes first. Untick \u{201C}Used\u{201D} to leave a device out of every metric. \u{201C}Split Up\u{201D} turns a combined source back into one source per device, each with its own place in the priority order.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)

                RemergeFooter(idle: "A change here re-merges the metrics its devices record, in the background. Each chart updates as soon as its metric is done.", error: error)
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: model.mergeVersion) { await load() }
        .onDisappear {
            // New devices have been shown: they stop being marked new.
            if let db = model.database { Task.detached { try? SourceEditing.markSeen(in: db) } }
        }
        .alert("Rename Source", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let s = renaming {
                    let name = newName
                    perform { try SourceEditing.rename(source: s.sourceID, to: name, in: $0); return [] }
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("The source's name only. Its devices keep the names they have in the export.")
        }
        .sheet(isPresented: $combining) {
            CombineSheet(sources: sources) { ids, name in
                combining = false
                perform { try SourceEditing.combine(sources: ids, name: name, in: $0) }
            } cancel: { combining = false }
        }
    }

    private func load() async {
        guard let db = model.database else { return }
        let result = await Task.detached { () -> ([PriorityRow], [Int64: [DeviceRow]]) in
            let sources = (try? SourceOrder.order(in: db)) ?? []
            let devices = Dictionary(grouping: (try? Devices.all(in: db)) ?? [], by: { $0.sourceID ?? 0 })
                .mapValues { $0.sorted { ($0.position, $0.id) < ($1.position, $1.id) } }
            return (sources, devices)
        }.value
        sources = result.0
        devices = result.1
    }

    private func setUsed(_ device: Int64, _ used: Bool, in source: Int64) {
        if let i = devices[source]?.firstIndex(where: { $0.id == device }) { devices[source]?[i].used = used }
        perform { try SourceEditing.setUsed(device: device, used, in: $0) }
    }

    /// Saves a change off the main thread, then re-merges the metrics it touched in the background.
    private func perform(_ change: @escaping @Sendable (AppDatabase) throws -> Set<Int64>) {
        guard let db = model.database else { return }
        error = nil
        Task {
            let result = await Task.detached { () -> Result<Set<Int64>, Error> in
                Result { try change(db) }
            }.value
            switch result {
            case .success(let measures): model.remerge(measures: measures)
            case .failure(let e): error = e.localizedDescription
            }
            await load()
        }
    }
}

/// One source: its name, kind, records and dates, and a table of its devices.
private struct SourceTile: View {
    var source: PriorityRow
    var devices: [DeviceRow]
    var others: [PriorityRow]
    var rename: () -> Void
    var perform: (@escaping @Sendable (AppDatabase) throws -> Set<Int64>) -> Void
    var setUsed: (Int64, Bool) -> Void

    static let dragPrefix = "seshat-device:"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(source.name.isEmpty ? "Unnamed source" : source.name).font(Theme.sectionTitle)
                CountBadge(text: devices.count == 1 && source.isApp ? "App" : "\(devices.count) device\(devices.count == 1 ? "" : "s")")
                Text([SourceText.kind(source.kind), "\(source.recordCount.formatted()) records", Format.years(source.first, source.last, exportDate: nil)].joined(separator: " · "))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Rename…", action: rename)
                if devices.count > 1 {
                    Button("Split Up") {
                        let id = source.sourceID
                        perform { try SourceEditing.splitUp(source: id, in: $0) }
                    }
                    .help("One source per device, each taking this source's place in the priority order")
                }
            }
            .controlSize(.small)
            VStack(spacing: 0) {
                header
                Divider()
                List {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { index, d in
                        row(index, d)
                            .itemProvider { NSItemProvider(object: (Self.dragPrefix + String(d.id)) as NSString) }
                            .contextMenu {
                                Menu("Move to") {
                                    ForEach(others) { o in
                                        Button(o.name) { move(d.id, to: o.sourceID, at: 0) }
                                    }
                                }
                            }
                    }
                    .onMove { from, to in
                        guard let i = from.first else { return }
                        move(devices[i].id, to: source.sourceID, at: to)
                    }
                    .onInsert(of: [.plainText]) { index, providers in
                        for p in providers {
                            _ = p.loadObject(ofClass: NSString.self) { object, _ in
                                guard let text = object as? String, text.hasPrefix(Self.dragPrefix),
                                      let id = Int64(text.dropFirst(Self.dragPrefix.count)) else { return }
                                DispatchQueue.main.async { move(id, to: source.sourceID, at: index) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDisabled(true)
                .frame(height: CGFloat(max(devices.count, 1)) * 30 + 6)
            }
        }
        .tile()
    }

    private func move(_ device: Int64, to target: Int64, at index: Int) {
        perform { try SourceEditing.move(device: device, to: target, at: index, in: $0) }
    }

    private func row(_ index: Int, _ d: DeviceRow) -> some View {
        HStack(spacing: 0) {
            Image(systemName: "line.3.horizontal").foregroundStyle(Theme.textSecondary).frame(width: 24)
            Text("\(index + 1)").monospacedDigit().frame(width: 44, alignment: .leading)
            HStack(spacing: 6) {
                Text(d.name.trimmingCharacters(in: .whitespaces)).lineLimit(1)
                if d.isNew {
                    Text("New").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent)
                        .help("First seen in the latest import or feed, and added to this source")
                }
                if d.kind == .unsorted {
                    Text("Not sorted").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(d.recordCount.formatted()).monospacedDigit().frame(width: 100, alignment: .trailing)
            Text(Format.years(d.first, d.last, exportDate: nil)).frame(width: 130, alignment: .leading).padding(.leading, 20)
            Toggle("Used", isOn: Binding(get: { d.used }, set: { setUsed(d.id, $0) }))
                .labelsHidden()
                .frame(width: 50)
        }
        .font(Theme.body)
        .opacity(d.used ? 1 : 0.55)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Spacer().frame(width: 24)
            Text("Order").frame(width: 44, alignment: .leading)
            Text("Device").frame(maxWidth: .infinity, alignment: .leading)
            Text("Records").frame(width: 100, alignment: .trailing)
            Text("Dates").frame(width: 130, alignment: .leading).padding(.leading, 20)
            Text("Used").frame(width: 50)
        }
        .font(Theme.caption.weight(.semibold))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

/// Pick two or more sources to make into one.
private struct CombineSheet: View {
    var sources: [PriorityRow]
    var combine: ([Int64], String) -> Void
    var cancel: () -> Void
    @State private var picked: Set<Int64> = []
    @State private var name = ""

    private var chosen: [PriorityRow] { sources.filter { picked.contains($0.sourceID) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Combine Devices").font(Theme.sectionTitle)
            Text("Pick two or more sources to make into one. It takes the place of the highest of them in the priority order, and their devices keep that order inside it.")
                .font(Theme.body).fixedSize(horizontal: false, vertical: true)
            List(sources) { s in
                Toggle(isOn: Binding(get: { picked.contains(s.sourceID) }, set: { on in
                    if on { picked.insert(s.sourceID) } else { picked.remove(s.sourceID) }
                    name = chosen.first?.name ?? ""
                })) {
                    HStack {
                        Text("\(s.position + 1). \(s.name)")
                        Spacer()
                        Text(s.deviceCount == 1 && s.isApp ? "App" : "\(s.deviceCount) devices").foregroundStyle(Theme.textSecondary)
                    }
                }
                .toggleStyle(.checkbox)
            }
            .frame(height: 260)
            TextField("Name", text: $name)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Combine") { combine(chosen.map(\.sourceID), name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.count < 2)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
