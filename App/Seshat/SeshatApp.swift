import SwiftUI

@main
struct SeshatApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        // One main window. Closing it leaves the app, and any import, running; the Dock icon reopens it.
        Window("Seshat", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1280, height: 860)
        .windowToolbarStyle(.unified)
        .commands {
            CommandMenu("Chart") {
                Picker("Chart Style", selection: Binding(get: { model.chartStyle }, set: { model.chartStyle = $0 })) {
                    ForEach(ChartStyle.allCases) { Text($0.title).tag($0) }
                }
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar(selection: $model.sidebar)
                .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
        }
        .alert("An import didn't finish", isPresented: Binding(
            get: { model.interrupted != nil }, set: { if !$0 { model.interrupted = nil } })
        ) {
            Button("Carry On") { model.resumeInterrupted() }
            Button("Start Again", role: .destructive) { model.discardInterrupted() }
        } message: {
            Text("Seshat quit while importing your Apple Health export. Carry on from where it stopped, or remove what it added and start again later.")
        }
        .sheet(isPresented: Binding(get: { model.sourceReview != nil }, set: { if !$0 { model.sourceReview = nil } })) {
            SourceReviewView(rows: model.sourceReview ?? []).environment(model)
        }
        .alert("Seshat couldn't open its database", isPresented: .constant(model.startupError != nil)) {
            Button("Quit") { NSApp.terminate(nil) }
        } message: {
            Text(model.startupError ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.sidebar ?? .dashboard {
        case .connections: ConnectionsView()
        case .settings: SettingsView()
        case .dashboard:
            if model.hasData { DashboardView() } else {
                PlaceholderScreen(title: "Dashboard", symbol: "square.grid.2x2", text: "Nothing here until an import has run.")
            }
        case .explorer:
            if model.hasData { ExplorerView() } else {
                PlaceholderScreen(title: "Explorer", symbol: "magnifyingglass", text: "Nothing here until an import has run.")
            }
        default: PlaceholderScreen(title: model.sidebar?.title ?? "", symbol: "clock", text: "Later.")
        }
    }
}

struct Sidebar: View {
    @Binding var selection: SidebarItem?

    var body: some View {
        List(selection: $selection) {
            ForEach([SidebarItem.home, .dashboard, .explorer, .experiments, .logEntry]) { row($0) }
        }
        .safeAreaInset(edge: .bottom) {
            // Connections and Settings sit at the foot of the sidebar, under any re-merge going on.
            VStack(spacing: 0) {
                RemergeStatus().padding(.horizontal, 16).padding(.bottom, 6)
                List(selection: $selection) {
                    ForEach([SidebarItem.connections, .settings]) { row($0) }
                }
                .scrollDisabled(true)
                .frame(height: 76)
            }
        }
        .navigationTitle("Seshat")
    }

    private func row(_ item: SidebarItem) -> some View {
        Label {
            HStack {
                Text(item.title)
                if !item.isEnabled {
                    Spacer()
                    Text("Later").font(Theme.axisLabel).foregroundStyle(Theme.textSecondary)
                }
            }
        } icon: {
            Image(systemName: item.symbol)
        }
        .tag(item)
        .disabled(!item.isEnabled)
        .selectionDisabled(!item.isEnabled)
        .foregroundStyle(item.isEnabled ? Theme.text : Theme.textSecondary)
    }
}

struct PlaceholderScreen: View {
    var title: String
    var symbol: String
    var text: String

    var body: some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text))
            .navigationTitle(title)
    }
}
