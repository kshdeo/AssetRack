import SwiftUI
import SwiftData
import BackgroundTasks

@main
struct AssetRackApp: App {
    /// Nil only if the store couldn't be opened; `storeError` then explains why.
    let container: ModelContainer?
    let storeError: String?
    let lockService = BiometricLockService()
    let demoMode = DemoMode()

    init() {
        FirebaseBootstrap.configure()
        let schema = ModelContainer.schema
        // `.automatic` syncs through the first iCloud container in the app's
        // entitlements, and stays local-only if there is none or the user is
        // signed out of iCloud.
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false, cloudKitDatabase: .automatic)
        do {
            container = try ModelContainer(for: schema, configurations: [config])
            storeError = nil
        } catch {
            // Never delete the store here: a failed open after an update must
            // not cost the user their data. Show an error and leave the file
            // alone so a fixed build can open it.
            Log.app.fault("Could not open the data store: \(String(describing: error), privacy: .private)")
            container = nil
            storeError = error.localizedDescription
        }
        if let container {
            BackgroundRefreshService.registerHandler(container: container)
        }
    }

    var body: some Scene {
        WindowGroup {
            if let container {
                AppRootView(container: container)
                    .environment(lockService)
                    .environment(demoMode)
                    .onAppear {
                        BackgroundRefreshService.scheduleNext()
                    }
                    .task {
                        await ConfigService.shared.fetchAndActivate()
                    }
            } else {
                StoreErrorView(details: storeError)
            }
        }
    }
}

/// Shown instead of the app when the data store can't be opened. The store
/// file is left untouched.
private struct StoreErrorView: View {
    let details: String?

    var body: some View {
        ContentUnavailableView {
            Label("Can't Open Your Data", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Assets Rack couldn't open its data. Nothing has been deleted. Check the App Store for an update, or contact blackforestapps@gmail.com.")
        } actions: {
            if let details {
                Text(details)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
}

/// Points the whole view tree at the real store or the demo session's in-memory
/// one. The `.id` rebuilds the tree on a swap so view-owned services
/// (`CurrencyService`, `TickerService`) are recreated for the right mode.
private struct AppRootView: View {
    let container: ModelContainer
    @Environment(DemoMode.self) private var demoMode

    var body: some View {
        ContentView()
            .id(demoMode.isActive)
            .modelContainer(demoMode.container ?? container)
    }
}
