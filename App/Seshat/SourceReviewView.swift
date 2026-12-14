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
    /// The source kept, for each metric where two sources measure the same thing.
    @State private var keep: [Int64: Int64] = [:]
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
                    ForEach(metrics, id: \.id) { m in metricTile(m) }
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

    private func setDefaults() {
        for r in rows where r.rivalID == nil {
            uses[r.id] = r.suggested
            names[r.id] = r.suggestedName ?? KeptApart.defaultName(r.metric, source: r.source)
        }
        for m in metrics {
            if let rival = m.rows.first(where: { $0.rivalID != nil })?.rivalID { keep[m.id] = rival }
        }
    }

    @ViewBuilder
    private func metricTile(_ m: (id: Int64, name: String, group: String, rows: [SourceReview.Row])) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(m.name).font(Theme.body.weight(.semibold))
                Text(m.group).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            let rivals = m.rows.filter { $0.rivalID != nil }
            if let first = rivals.first, let rivalID = first.rivalID {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Keep one source:").font(Theme.body)
                    Picker("", selection: Binding(get: { keep[m.id] ?? rivalID }, set: { keep[m.id] = $0 })) {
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
                Text("The source not kept is left out of \(m.name). You can change this later in Settings \u{203A} Separate Sources.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            ForEach(m.rows.filter { $0.rivalID == nil }) { r in row(r) }
        }
        .tile()
    }

    private func row(_ r: SourceReview.Row) -> some View {
        let use = uses[r.id] ?? r.suggested
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(r.source).fontWeight(.semibold).frame(width: 130, alignment: .leading).lineLimit(1)
                Picker("", selection: Binding(get: { use }, set: { uses[r.id] = $0 })) {
                    Text("Merge").tag(KeptApart.Use.merged)
                    Text("Own Metric").tag(KeptApart.Use.separate)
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
            let rivals = m.rows.filter { $0.rivalID != nil }
            guard let first = rivals.first, let rivalID = first.rivalID else { continue }
            let kept = keep[m.id] ?? rivalID
            for r in rivals { choices.append((r, r.sourceID == kept ? .merged : .leftOut, nil)) }
            if kept != rivalID {
                // The main source gives way.
                var main = first
                main.sourceID = rivalID
                main.source = first.rival ?? ""
                main.current = .merged
                choices.append((main, .leftOut, nil))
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
