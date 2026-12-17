import AppIntents
import Foundation

/// Titik temu App Intents (Shortcuts) dengan state aplikasi.
///
/// Intent berjalan DI DALAM proses app, tapi tidak punya akses ke
/// `@StateObject` milik `FreePNApp`. Jembatan ini diisi dari `ContentView`
/// saat tampil; intent menunggu sebentar karena app yang baru diluncurkan
/// oleh Shortcut belum tentu sudah menampilkan window-nya.
///
/// `weak`: jembatan tidak boleh memperpanjang umur state di luar app.
@MainActor
enum AppStateBridge {
    static weak var current: AppState?
}

/// Tunggu jembatan terisi (kasus app baru dibuka dari Shortcuts).
@MainActor
private func waitForAppState(timeout: TimeInterval = 5) async -> AppState? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let current = AppStateBridge.current { return current }
        try? await Task.sleep(nanoseconds: 250_000_000)
    }
    return AppStateBridge.current
}

struct AppNotReadyError: LocalizedError {
    var errorDescription: String? {
        "FreePN is not ready yet. Open the app once and try again."
    }
}

/// Sambung ke server terbaik yang diketahui (Quick Connect).
struct ConnectVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "Connect FreePN"
    static var description: IntentDescription? =
        IntentDescription("Connect to the best known server.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        guard let app = await waitForAppState() else { throw AppNotReadyError() }
        await MainActor.run {
            guard !app.isConnected else { return }
            if let node = app.quickConnectNode() { app.connect(node: node) }
        }
        return .result()
    }
}

struct DisconnectVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "Disconnect FreePN"
    static var description: IntentDescription? =
        IntentDescription("Disconnect the active VPN tunnel.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        guard let app = await waitForAppState() else { throw AppNotReadyError() }
        await MainActor.run { app.disconnect() }
        return .result()
    }
}

/// Mulai Ping All di latar.
///
/// Sengaja TIDAK menunggu selesai: satu putaran bisa bermenit-menit, dan
/// intent yang menggantung selama itu akan terlihat seperti Shortcut rusak.
struct PingAllServersIntent: AppIntent {
    static var title: LocalizedStringResource = "Ping All Servers"
    static var description: IntentDescription? =
        IntentDescription("Test every visible server and update the results.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        guard let app = await waitForAppState() else { throw AppNotReadyError() }
        await MainActor.run {
            guard !app.pingProgress.isRunning else { return }
            Task { await app.pingAll() }
        }
        return .result()
    }
}

/// Frasa yang ditawarkan ke Shortcuts.
///
/// Tiap frasa WAJIB memuat `\(.applicationName)` — itulah cara sistem tahu
/// intent ini milik app mana.
struct FreePNShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConnectVPNIntent(),
                    phrases: ["Connect \(.applicationName)",
                              "Sambung \(.applicationName)"],
                    shortTitle: "Connect VPN",
                    systemImageName: "power")
        AppShortcut(intent: DisconnectVPNIntent(),
                    phrases: ["Disconnect \(.applicationName)",
                              "Putuskan \(.applicationName)"],
                    shortTitle: "Disconnect VPN",
                    systemImageName: "poweroff")
        AppShortcut(intent: PingAllServersIntent(),
                    phrases: ["Ping servers in \(.applicationName)"],
                    shortTitle: "Ping All",
                    systemImageName: "speedometer")
    }
}
