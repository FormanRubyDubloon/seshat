import SwiftUI
import SeshatCore

// MARK: - Settings · Separate Sources

/// Every metric that more than one source records, with a Separate tick for each source and a
/// name for each separated metric. The same ticks sit on each metric's sources tile in the Explorer.
struct SeparateSourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var metrics: [KeptApart.MetricRow] = []
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Separate Sources").font(Theme.screenTitle)
                Text("A metric merges every source it has into one line. Tick Separate to leave a source out of that merge and give it a metric of its own, such as \u{201C}Sleep (WHOOP)\u{201D}, which you can rename here. Untick it to merge the source back.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                if metrics.isEmpty {
                    Text("No metric has more than one source yet.").font(Theme.body).foregroundStyle(Theme.textSecondary)
                }
                ForEach(groups, id: \.self) { group in
                    Text(group.isEmpty ? "Other" : group).font(Theme.body.weight(.semibold)).padding(.top, 4)
                    ForEach(metrics.filter { $0.group == group }) { metric in
                        MetricSourcesTile(metric: metric, setApart: setApart, rename: rename)
                    }
                }

                RemergeFooter(idle: "Separating or merging back re-merges that metric in the background. Renaming changes only the name.", error: error)
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: model.mergeVersion) { load() }
    }

    private var groups: [String] {
        var seen = Set<String>()
        return metrics.map(\.group).filter { seen.insert($0).inserted }
    }

    private func load() {
        guard let db = model.database else { return }
        do { metrics = try KeptApart.overview(in: db) } catch { self.error = error.localizedDescription }
    }

    private func setApart(_ metric: Int64, _ source: Int64, _ on: Bool) {
        guard let db = model.database else { return }
        do {
            let touched = try KeptApart.set(measureID: metric, sourceID: source, apart: on, in: db)
            model.loadMeasures()
            load()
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

private struct MetricSourcesTile: View {
    @Environment(AppModel.self) private var model
    var metric: KeptApart.MetricRow
    var setApart: (Int64, Int64, Bool) -> Void
    var rename: (Int64, Int64, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(metric.name).font(Theme.body.weight(.semibold))
                Spacer()
                if let m = model.measures.first(where: { $0.id == metric.metricID }) {
                    Button("Open") { model.open(m) }.buttonStyle(.link)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                GridRow {
                    Text("Source"); Text("Records"); Text("Separate"); Text("Its own metric")
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(metric.sources) { s in
                    GridRow {
                        Text(s.sourceName.isEmpty ? "Unnamed source" : s.sourceName).lineLimit(1)
                        Text(Format.count(s.recordCount)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                        Toggle("", isOn: Binding(get: { s.isApart }, set: { setApart(metric.metricID, s.sourceID, $0) }))
                            .toggleStyle(.checkbox).labelsHidden()
                            .disabled(model.remerging)
                            .help("Leave \(s.sourceName) out of \(metric.name)'s merge and show it as a metric of its own")
                        if s.isApart {
                            NameField(current: s.ownName ?? s.defaultName, placeholder: s.defaultName) {
                                rename(metric.metricID, s.sourceID, $0)
                            }
                        } else {
                            Text("–").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .font(Theme.body)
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
