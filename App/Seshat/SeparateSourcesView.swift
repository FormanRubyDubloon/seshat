import SwiftUI
import SeshatCore

// MARK: - Settings · Separate Sources

/// Every metric that more than one source records, with how each source takes part (merged, kept
/// separate as a metric of its own, or left out), what each gives, and what is worth a look: a
/// running total written as day-long records, or a metric written by more than one kind of source.
/// The same choice sits on each metric's sources tile in the Explorer.
struct SeparateSourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var metrics: [KeptApart.MetricRow] = []
    @State private var profiles: [Int64: [Int64: SourceProfiles.Profile]] = [:]
    @State private var profilesLoaded = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Separate Sources").font(Theme.screenTitle)
                Text("A metric merges every source it has into one line. Choose Separate to take a source out of that merge and give it a metric of its own, such as \u{201C}Sleep (WHOOP)\u{201D}, which you can rename here. Choose Left Out when a source doesn\u{2019}t belong in the metric at all, such as a journal app logging writing time as mindful minutes.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                if metrics.isEmpty {
                    Text("No metric has more than one source yet.").font(Theme.body).foregroundStyle(Theme.textSecondary)
                }
                if !toLookAt.isEmpty { lookAt }
                ForEach(groups, id: \.self) { group in
                    Text(group.isEmpty ? "Other" : group).font(Theme.body.weight(.semibold)).padding(.top, 4)
                    ForEach(metrics.filter { $0.group == group }) { metric in
                        MetricSourcesTile(metric: metric, profiles: profiles[metric.metricID], profilesLoaded: profilesLoaded,
                                          setUse: setUse, rename: rename)
                    }
                }

                RemergeFooter(idle: "Changing how a source takes part re-merges that metric in the background. Renaming changes only the name.", error: error)
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: model.mergeVersion) { await load() }
    }

    private var groups: [String] {
        var seen = Set<String>()
        return metrics.map(\.group).filter { seen.insert($0).inserted }
    }

    /// Metrics worth a look, each with why.
    private var toLookAt: [(metric: KeptApart.MetricRow, why: String)] {
        metrics.compactMap { m in
            var reasons: [String] = []
            let long = m.sources.filter { s in s.use == .merged && profiles[m.metricID]?[s.sourceID].map { m.mergeKind == .total && $0.writesLongRecords } == true }
            if !long.isEmpty { reasons.append("\(long.map(\.sourceName).joined(separator: ", ")) writes day-long records") }
            if m.kinds.count > 1, m.kinds.contains(.app) { reasons.append(SourceKindText.summary(m)) }
            return reasons.isEmpty ? nil : (m, reasons.joined(separator: "; "))
        }
    }

    private var lookAt: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Worth a Look").font(Theme.body.weight(.semibold))
            Text("Each of these has a source that may not belong in its merge.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
            ForEach(toLookAt, id: \.metric.id) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.metric.name).fontWeight(.semibold)
                    Text(item.why).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                .font(Theme.body)
            }
        }
        .tile()
    }

    private func load() async {
        guard let db = model.database else { return }
        do { metrics = try KeptApart.overview(in: db) } catch { self.error = error.localizedDescription }
        // What each source gives takes a few seconds over every record: off the main thread.
        let ids = Set(metrics.map(\.metricID))
        let result = await Task.detached(priority: .userInitiated) {
            try? db.pool.read { try SourceProfiles.profiles(measureIDs: ids, $0) }
        }.value
        guard !Task.isCancelled else { return }
        profiles = result ?? [:]
        profilesLoaded = true
    }

    private func setUse(_ metric: Int64, _ source: Int64, _ use: KeptApart.Use) {
        guard let db = model.database else { return }
        do {
            let touched = try KeptApart.setUse(use, measureID: metric, sourceID: source, in: db)
            model.loadMeasures()
            metrics = try KeptApart.overview(in: db)
            model.remerge(measures: touched)
        } catch { self.error = error.localizedDescription }
    }

    private func rename(_ metric: Int64, _ source: Int64, _ name: String) {
        guard let db = model.database else { return }
        do {
            try KeptApart.rename(measureID: metric, sourceID: source, to: name, in: db)
            model.mergeVersion += 1   // reloads the metrics, so tiles and lists pick up the new name
        } catch { self.error = error.localizedDescription }
    }
}

/// Words for the kinds of source behind a metric.
enum SourceKindText {
    static func title(_ kind: String) -> String { SourceText.kind(kind) }

    /// "Written by a watch, a phone and 2 apps".
    static func summary(_ m: KeptApart.MetricRow) -> String {
        var parts: [String] = []
        for kind in m.kinds {
            let n = m.sources.filter { $0.kind == kind.rawValue }.count
            let noun: String
            switch kind {
            case .watch: noun = "watch"
            case .phone: noun = "phone"
            case .band: noun = "fitness band"
            case .app: noun = "app"
            case .unsorted: noun = "unsorted source"
            }
            parts.append(n == 1 ? "\(kind == .app || kind == .unsorted ? "an" : "a") \(noun)" : "\(n) \(noun == "watch" ? "watches" : noun + "s")")
        }
        let list = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        return "written by \(list)"
    }
}

/// How a source takes part in a metric: a small menu.
struct SourceUsePicker: View {
    @Environment(AppModel.self) private var model
    var use: KeptApart.Use
    var source: String
    var metric: String
    var set: (KeptApart.Use) -> Void

    var body: some View {
        Picker("", selection: Binding(get: { use }, set: { if $0 != use { set($0) } })) {
            ForEach(KeptApart.Use.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .disabled(model.remerging)
        .help("Merged: in \(metric)'s merge. Separate: a metric of its own. Left out: not in \(metric) at all.")
    }
}

/// The lines under a source: its extras, and a warning when its running-total records are day-long.
struct SourceNotes: View {
    var profile: SourceProfiles.Profile?
    var source: String
    var metric: String
    var mergeKind: MergeKind

    var body: some View {
        if let p = profile {
            VStack(alignment: .leading, spacing: 2) {
                if mergeKind == .total, let warning = SourceProfiles.longRecordWarning(p, source: source, metric: metric) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let extras = SourceProfiles.extrasText(p) {
                    Text("Extras: \(extras)").foregroundStyle(Theme.textSecondary)
                        .help(p.extras.map { "\($0.name): on \(Format.count($0.count)) records" }.joined(separator: "\n"))
                }
            }
            .font(Theme.caption)
        }
    }
}

/// What a source gives for a metric, in a few words.
func providesText(_ p: SourceProfiles.Profile?, metric: MeasureListItem?, mergeKind: MergeKind, loaded: Bool) -> String {
    guard let p else { return loaded ? "–" : "…" }
    let isSleep = metric?.isSleep ?? false
    let isCategory = metric?.kind == .category
    return SourceProfiles.provides(p, mergeKind: mergeKind, isSleep: isSleep, isCategory: isCategory)
}

private struct MetricSourcesTile: View {
    @Environment(AppModel.self) private var model
    var metric: KeptApart.MetricRow
    var profiles: [Int64: SourceProfiles.Profile]?
    var profilesLoaded: Bool
    var setUse: (Int64, Int64, KeptApart.Use) -> Void
    var rename: (Int64, Int64, String) -> Void

    private var item: MeasureListItem? { model.measures.first { $0.id == metric.metricID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(metric.name).font(Theme.body.weight(.semibold))
                if metric.kinds.count > 1 {
                    Text(SourceKindText.summary(metric).prefix(1).uppercased() + SourceKindText.summary(metric).dropFirst())
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                if let m = item {
                    Button("Open") { model.open(m) }.buttonStyle(.link)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                GridRow {
                    Text("Source"); Text("Kind"); Text("Records"); Text("Provides"); Text("In This Metric"); Text("Its own metric")
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(metric.sources) { s in
                    let name = s.sourceName.isEmpty ? "Unnamed source" : s.sourceName
                    GridRow {
                        Text(name).lineLimit(1)
                        Text(SourceKindText.title(s.kind)).foregroundStyle(Theme.textSecondary)
                        Text(Format.count(s.recordCount)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                        Text(providesText(profiles?[s.sourceID], metric: item, mergeKind: metric.mergeKind, loaded: profilesLoaded))
                            .foregroundStyle(Theme.textSecondary).lineLimit(2)
                        SourceUsePicker(use: s.use, source: name, metric: metric.name) { setUse(metric.metricID, s.sourceID, $0) }
                        if s.isApart {
                            NameField(current: s.ownName ?? s.defaultName, placeholder: s.defaultName) {
                                rename(metric.metricID, s.sourceID, $0)
                            }
                        } else {
                            Text("–").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .font(Theme.body)
                    if let p = profiles?[s.sourceID],
                       SourceProfiles.extrasText(p) != nil || (metric.mergeKind == .total && p.writesLongRecords) {
                        GridRow {
                            Color.clear.frame(width: 0, height: 0)
                            SourceNotes(profile: p, source: name, metric: metric.name, mergeKind: metric.mergeKind)
                                .gridCellColumns(5)
                        }
                    }
                }
            }
        }
        .tile()
    }
}

/// A name that is saved on Return or when the field loses focus. Empty goes back to the default.
private struct NameField: View {
    var current: String
    var placeholder: String
    var save: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 280)
            .focused($focused)
            .onAppear { text = current }
            .onChange(of: current) { _, new in if !focused { text = new } }
            .onSubmit(commit)
            .onChange(of: focused) { _, now in if !now { commit() } }
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        save(trimmed)
    }
}
