import SwiftUI
import SeshatCore

/// The sources check, shown after the first import and whenever a new source appears: for each
/// metric with more than one source, what the data says about each source and what to do with it.
/// Nothing changes until Apply; Later asks again next time.
struct SourceReviewView: View {
    @Environment(AppModel.self) private var model
    var rows: [SourceReview.Row]
    @State private var uses: [String: KeptApart.Use] = [:]
    @State private var names: [String: String] = [:]
    /// The source kept, for each metric and the source above that others compete with ("metric-rival").
    @State private var keep: [String: Int64] = [:]
    @State private var error: String?

    private var metrics: [(id: Int64, name: String, group: String, rows: [SourceReview.Row])] {
        var out: [(id: Int64, name: String, group: String, rows: [SourceReview.Row])] = []
        for r in rows {
            if let i = out.firstIndex(where: { $0.id == r.metricID }) { out[i].rows.append(r) } else { out.append((r.metricID, r.metric, r.group, [r])) }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Check Your Sources").font(Theme.screenTitle)
                Text("Seshat never combines data that would be counted twice, or that doesn\u{2019}t measure the same thing. Here is what it found in each metric with more than one source, and what it suggests. Change anything you like, then apply.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !toChoose.isEmpty {
                        Text("Your Choice").font(Theme.sectionTitle)
                        ForEach(toChoose, id: \.id) { m in metricTile(m) }
                    }
                    if !toChange.isEmpty {
                        Text("Suggested Changes").font(Theme.sectionTitle).padding(.top, 6)
                        ForEach(toChange, id: \.id) { m in metricTile(m) }
                    }
                    if !unchanged.isEmpty {
                        DisclosureGroup("\(unchanged.count) metric\(unchanged.count == 1 ? "" : "s") already set up this way") {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(unchanged, id: \.id) { m in metricTile(m) }
                            }
                            .padding(.top, 8)
                        }
                        .font(Theme.body)
                        .padding(.top, 6)
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                if let error { Text(error).foregroundStyle(Theme.warning).font(Theme.caption) }
                Spacer()
                Button("Later") { model.sourceReview = nil }
                    .help("Close without changing anything. Seshat asks again next time it opens.")
                Button("Apply") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.remerging)
            }
            .padding(16)
        }
        .frame(minWidth: 820, idealWidth: 900, minHeight: 520, idealHeight: 720)
        .onAppear(perform: setDefaults)
    }

    private typealias Metric = (id: Int64, name: String, group: String, rows: [SourceReview.Row])
    private var toChoose: [Metric] { metrics.filter { $0.rows.contains(where: \.needsChoice) } }
    private var toChange: [Metric] {
        metrics.filter { m in !m.rows.contains(where: \.needsChoice) && m.rows.contains { $0.suggested != $0.current || ($0.suggestedName != nil && $0.suggested == .separate) } }
    }
    private var unchanged: [Metric] {
        let shown = Set((toChoose + toChange).map(\.id))
        return metrics.filter { !shown.contains($0.id) }
    }

    private func setDefaults() {
        for r in rows where r.rivalID == nil {
            uses[r.id] = r.suggested
            names[r.id] = r.suggestedName ?? KeptApart.defaultName(r.metric, source: r.source)
        }
        for r in rows { if let rival = r.rivalID { keep["\(r.metricID)-\(rival)"] = rival } }
    }

    @ViewBuilder
    private func metricTile(_ m: (id: Int64, name: String, group: String, rows: [SourceReview.Row])) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(m.name).font(Theme.body.weight(.semibold))
                Text(m.group).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            ForEach(rivalGroups(m), id: \.rivalID) { group in
                let rivals = group.rows, first = group.rows[0], rivalID = group.rivalID
                let key = "\(m.id)-\(rivalID)"
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Keep one source:").font(Theme.body)
                    Picker("", selection: Binding(get: { keep[key] ?? rivalID }, set: { keep[key] = $0 })) {
                        Text(first.rival ?? "Main source").tag(rivalID)
                        ForEach(rivals) { r in Text(r.source).tag(r.sourceID) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    Text("Choose").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.warning)
                }
                ForEach(rivals) { r in
                    Text("\(r.source): \(r.reason)").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("The source not kept is used only on days the kept one has nothing, so no day mixes the two. You can change this later in Settings \u{203A} Separate Sources.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            ForEach(m.rows.filter { $0.rivalID == nil }) { r in row(r) }
        }
        .tile()
    }

    private func rivalGroups(_ m: Metric) -> [(rivalID: Int64, rows: [SourceReview.Row])] {
        var out: [(rivalID: Int64, rows: [SourceReview.Row])] = []
        for r in m.rows {
            guard let rival = r.rivalID else { continue }
            if let i = out.firstIndex(where: { $0.rivalID == rival }) { out[i].rows.append(r) } else { out.append((rival, [r])) }
        }
        return out
    }

    private func row(_ r: SourceReview.Row) -> some View {
        let use = uses[r.id] ?? r.suggested
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(r.source).fontWeight(.semibold).frame(width: 130, alignment: .leading).lineLimit(1)
                Picker("", selection: Binding(get: { use }, set: { uses[r.id] = $0 })) {
                    Text("Merge").tag(KeptApart.Use.merged)
                    Text("Own Metric").tag(KeptApart.Use.separate)
                    Text("Fill Gaps").tag(KeptApart.Use.fillsGaps)
                    Text("Leave Out").tag(KeptApart.Use.leftOut)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                if use == .separate {
                    TextField("Name", text: Binding(get: { names[r.id] ?? "" }, set: { names[r.id] = $0 }))
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                }
                if r.needsChoice {
                    Text("Choose").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.warning)
                } else if use != r.suggested {
                    Text("Suggested: \(title(r.suggested))").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            Text(r.reason).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 140)
        }
        .font(Theme.body)
    }

    private func title(_ use: KeptApart.Use) -> String {
        switch use {
        case .merged: "Merge"
        case .separate: "Own Metric"
        case .leftOut: "Leave Out"
        case .fillsGaps: "Fill Gaps"
        }
    }

    private func apply() {
        guard let db = model.database else { return }
        var choices: [(row: SourceReview.Row, use: KeptApart.Use, name: String?)] = []
        for r in rows where r.rivalID == nil {
            let use = uses[r.id] ?? r.suggested
            let name = names[r.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
            choices.append((r, use, use == .separate ? (name?.isEmpty == false ? name : nil) : nil))
        }
        for m in metrics {
          for group in rivalGroups(m) {
            let rivals = group.rows, first = group.rows[0], rivalID = group.rivalID
            let kept = keep["\(m.id)-\(rivalID)"] ?? rivalID
            for r in rivals { choices.append((r, r.sourceID == kept ? .merged : .fillsGaps, nil)) }
            if kept != rivalID {
                // The main source gives way.
                var main = first
                main.sourceID = rivalID
                main.source = first.rival ?? ""
                main.current = .merged
                choices.append((main, .fillsGaps, nil))
            }
          }
        }
        do {
            let touched = try SourceReview.apply(choices, in: db)
            model.sourceReview = nil
            model.loadMeasures()
            model.remerge(measures: touched)
            model.mergeVersion += 1
        } catch { self.error = error.localizedDescription }
    }
}
