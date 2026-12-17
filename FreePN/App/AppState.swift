import Foundation
import Combine
import SwiftUI

/// Kemajuan Ping All. Satu tahap, satu bar.
public struct PingProgress: Equatable {
    public var isRunning: Bool = false
    /// Total node yang akan diuji pada putaran ini.
    public var total: Int = 0
    /// Node yang sudah selesai diuji akses internet.
    public var done: Int = 0
    /// Jumlah node yang terbukti benar-benar bisa akses internet.
    public var online: Int = 0
}

/// Satu perubahan alamat MAC yang tercatat.
///
/// Disimpan supaya layar MAC Address bisa menampilkan riwayat yang jujur.
/// Tanpa ini, kolom "Waktu" hanya bisa diisi timestamp sekarang — yang akan
/// terlihat benar padahal setiap baris selalu bilang "baru saja".
public struct MACHistoryEntry: Codable, Identifiable, Hashable {
    public enum Kind: String, Codable {
        case custom   // MAC kustom yang diketik user
        case random   // diacak
        case restore  // dikembalikan ke alamat keras
        case auto     // diubah otomatis (acak saat connect / restore saat disconnect)

        /// Urutan pilihan filter di layar MAC. `auto` tidak ditampilkan
        /// sebagai chip — perubahan otomatis tetap tercatat dan terlihat di
        /// daftar, jadi tidak hilang.
        public static var allCasesForFilter: [Kind] { [.custom, .random, .restore] }
    }
    public var id: UUID
    public var mac: String
    public var kind: Kind
    /// Nama interface, mis. "en0".
    public var interface: String
    public var at: Date

    public init(id: UUID = UUID(), mac: String, kind: Kind, interface: String, at: Date = Date()) {
        self.id = id; self.mac = mac; self.kind = kind; self.interface = interface; self.at = at
    }
}

@MainActor
public final class AppState: ObservableObject {
    // Performance: `filteredNodes` ialah hasil sort 16.000 node (O(n log n))
    // yang DULUNYA dihitung ulang di SETIAK render (computed property), dan
    // `filteredNodes` diakses beberapa kali per body view (kolom, footer,
    // Quick Connect) sehingga satu render = beberapa sort penuh. Sekarang
    // hasilnya di-cache dan cache hanya dibuang saat INPUT-nyanya berubah
    // (dep di bawah), bukan saat render.
    @Published public var nodes: [ProxyNode] = [] { didSet { invalidateNodeIndex() } }
    /// D92: KOSONG, bukan 10 feed bawaan. Instalasi baru harus benar-benar
    /// bersih — app yang sudah punya daftar server sebelum user memilih apa
    /// pun bukan "fresh install", dan feed mana pun yang otomatis aktif
    /// adalah keputusan yang diambil di belakang user. Daftar lengkap tersedia
    /// sebagai tawaran satu-klik di layar Sumber yang masih kosong.
    @Published public var sources: [VPNSubscriptionSource] = VPNSubscriptionSource.defaultSources {
        didSet { invalidateDerived() }
    }
    @Published public var ping: [String: PingResult] = [:] { didSet { invalidateDerived() } }
    @Published public var favorites: Set<String> = []
    @Published public var selectedNodeID: String? { didSet { invalidateDerived() } }
    /// Baris Server yang dipilih untuk aksi massal (⌘-klik / ⇧-klik).
    /// Terpisah dari `selectedNodeID`: yang itu "node yang ditampilkan di kartu
    /// Sambung", yang ini "baris yang sedang dicentang user di tabel".
    @Published public var serverSelection: Set<String> = []
    @Published public var split: SplitTunnelConfig = SplitTunnelConfig()
    /// Profil Split Tunneling yang disimpan user (preset).
    @Published public var splitProfiles: [SplitProfile] = []
    @Published public var settings: AppSettings = AppSettings() { didSet { invalidateDerived() } }
    // MARK: - Log ping (D93)

    /// Riwayat pengujian terakhir, dipotong oldest-first.
    ///
    /// Dipotong, bukan disimpan semua: satu putaran atas 20.000 node menulis
    /// 20.000 baris, dan log yang hanya muat satu putaran terakhir sudah cukup
    /// untuk menjawab "kenapa yang ini mati".
    @Published public private(set) var pingLog: [PingLogEntry] = []

    /// Ringkasan putaran ping yang sedang berjalan / terakhir selesai.
    @Published public internal(set) var pingSummary: PingRunSummary? = nil

    /// Batas baris log. 1.000 cukup untuk satu putaran penuh tanpa membuat
    /// array tumbuh tanpa henti.
    nonisolated public static let pingLogLimit = 1_000

    /// Catat satu baris log, memotong yang paling lama kalau penuh.
    public func logPing(_ entry: PingLogEntry) {
        pingLog.append(entry)
        if pingLog.count > Self.pingLogLimit {
            pingLog.removeFirst(pingLog.count - Self.pingLogLimit)
        }
    }

    /// Catat peristiwa tingkat sesi — hal yang TIDAK terlihat di verdict per
    /// node. "Core gagal start" dan "semua node ditolak config" keduanya
    /// berakhir sebagai "tidak ada yang hidup", dan tanpa baris seperti ini
    /// keduanya terlihat sama saja.
    public func logPingSession(_ message: String) {
        logPing(PingLogEntry(kind: .session, nodeName: message))
    }

    public func clearPingLog() {
        pingLog.removeAll()
    }

    @Published public var isRefreshing: Bool = false
    @Published public var searchText: String = "" { didSet { invalidateDerived() } }
    @Published public var protoFilter: NodeProtocol? = nil { didSet { invalidateDerived() } }
    /// Urutan tabel Server. Default "sumber" — persis yang hilang setelah redesign.
    /// Layar aktif di sidebar.
    ///
    /// Dipindah ke sini (bukan `@State` di `ContentView`) karena menu
    /// Navigate ⌘1…⌘6 harus bisa mengubahnya, dan `.commands` hanya bisa
    /// dipasang pada `Scene` — bukan pada `View`.
    @Published public var navigation: String = "connect"

    @Published public var sort = ServerSort() { didSet { invalidateDerived() } }
    @Published public var sourceFilter: String? = nil { didSet { invalidateDerived() } }
    @Published public var hasOnboarded: Bool = false
    /// Riwayat perubahan alamat MAC (terbaru dulu, dibatasi `macHistoryLimit`).
    @Published public var macHistory: [MACHistoryEntry] = []
    /// Kemajuan Ping All per batch (lihat `pingAll`).
    @Published public var pingProgress = PingProgress()
    /// True kalau Ping All sedang menguji subset (filter aktif), bukan semua.
    @Published public var pingScopeFiltered = false
    /// Pesan singkat saat Ping All tidak bisa jalan (mis. filter tak kecocokan).
    @Published public var pingNotice: String? = nil
    /// Ditetakkan `cancelPingAll()`. Tidak `@Published` karena tidak pernah
    /// dibaca view — hanya oleh loop refill `pingAllFast`, yang berjalan di
    /// actor ini juga, jadi perubahan field biasa langsung terlihat.
    var pingFastCancelled = false
    /// True selama pengayaan negara (resolusi DNS untuk host domain) berjalan.
    @Published public var isEnrichingCountries = false

    public let connection = ConnectionManager()
    public let health = HealthChecker()

    /// Riwayat perubahan aturan split, newest-last.
    ///
    /// Disimpan (bukan hanya di memori) karena gunanya justru untuk dicari
    /// belakangan: "kenapa app saya tidak lewat VPN tadi?" baru bisa dijawab
    /// kalau jejaknya masih ada setelah app ditutup.
    @Published public var splitChanges: [SplitChangeLog.Entry] = []

    /// Catat satu perubahan aturan split.
    ///
    /// `isDomain` menentukan ENTRI mana yang dipakai, bukan memodifikasi
    /// entri: satu perubahan domain dan satu perubahan app punya teks
    /// penjelasan berbeda, jadi keduanya harus dibedakan sejak awal.
    public func recordSplitChange(appName: String, bundlePath: String,
                                  mode: SplitMode = .exclusive,
                                  action: SplitChangeLog.Action,
                                  isDomain: Bool = false) {
        let entry = SplitChangeLog.Entry(appName: appName, bundlePath: bundlePath,
                                         mode: mode, action: action, isDomain: isDomain)
        splitChanges.append(entry)
        if splitChanges.count > SplitChangeLog.limit {
            splitChanges.removeFirst(splitChanges.count - SplitChangeLog.limit)
        }
        SplitChangeLog.save(splitChanges)
    }

    // MARK: - Profil Split Tunneling

    /// Simpan keadaan split saat ini sebagai profil bernama.
    ///
    /// Nama yang sama (tanpa peduli huruf besar/kecil) MENGGANTI profil lama:
    /// dua profil bernama sama tidak bisa dibedakan di daftar dan salah satunya
    /// selalu tak terjangkau.
    @discardableResult
    public func saveSplitProfile(name: String) -> SplitProfile? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let profile = SplitProfile(name: trimmed, config: split)
        splitProfiles.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        splitProfiles.append(profile)
        persist(onlySplitProfiles: true)
        return profile
    }

    public func deleteSplitProfile(id: UUID) {
        splitProfiles.removeAll { $0.id == id }
        persist(onlySplitProfiles: true)
    }

    /// Wrapper tipis untuk `SplitMode.usesVPN` — definisi tunggal-nya
    /// hidup di Shared supaya bisa diuji tanpa actor.
    public nonisolated static func usesVPN(appIsListed: Bool, mode: SplitMode) -> Bool {
        mode.usesVPN(appIsListed: appIsListed)
    }
    /// Satu instance layanan unduhan; dipakai juga dari AppState+Refresh.swift.
    let service = SubscriptionService()
    /// Satu-satunya cara menguji node: benar-benar menembak `generate_204`
    /// lewat node tersebut. Tidak ada lagi tahap ping TCP sebelumnya (D50).
    public let probe = InternetProbe()
    /// Pengatur beban CPU: menentukan berapa banyak kerja paralel yang aman.
    public let cpu = CPUGovernorMonitor()

    private let nodesStore = JSONStore<[ProxyNode]>(filename: "nodes.json")
    private let sourcesStore = JSONStore<[VPNSubscriptionSource]>(filename: "sources.json")
    private let favStore = JSONStore<[String]>(filename: "favorites.json")
    private let settingsStore = JSONStore<AppSettings>(filename: "settings.json")
    private let splitStore = JSONStore<SplitTunnelConfig>(filename: "split.json")
    private let macHistoryStore = JSONStore<[MACHistoryEntry]>(filename: "mac_history.json")
    /// Hasil ping terakhir. Dulu tidak disimpan sama sekali: setiap restart app
    /// kembali ke "belum teruji" dan satu putaran Ping All yang bisa memakan
    /// menit harus diulang dari nol. `PingResult` sudah punya decoder toleran
    /// untuk file ini sejak lama — store-nya saja yang hilang.
    private let pingStore = JSONStore<[String: PingResult]>(filename: "ping.json")
    private let splitProfilesStore = JSONStore<[SplitProfile]>(filename: "split_profiles.json")

    /// Umur maksimum satu verdict ping yang masih ditampilkan setelah restart.
    ///
    /// Node gratis berubah cepat; verdict seminggu lalu lebih sering
    /// menyesatkan daripada menolong. Yang lebih tua dibuang saat dimuat.
    public nonisolated static let pingTTL: TimeInterval = 7 * 24 * 3600

    /// Buang verdict yang sudah kedaluwarsa. Murni supaya bisa diuji.
    public nonisolated static func prunedPing(_ map: [String: PingResult],
                                              now: Date = Date()) -> [String: PingResult] {
        map.filter { now.timeIntervalSince($0.value.at) < pingTTL }
    }

    /// PERFORMA (D61): keenam store dibaca ASYNC lewat `JSONStore.loadAsync`.
    ///
    /// Sebelumnya enam `queue.sync` + decode JSON berjalan di `@MainActor init`:
    /// `nodes.json` untuk 16.000 node bisa beberapa MB, jadi app terlihat
    /// membeku saat dibuka sebelum jendela pertama sempat tampil. Sekarang
    /// `init` hanya menyiapkan state default dan selesai seketika; data masuk
    /// lewat `loadPersistedState()` dan setiap `@Published` yang berubah
    /// meng-invalidate dirinya sendiri seperti biasa.
    public init() {
        self.hasOnboarded = UserDefaults.standard.bool(forKey: "freepn.onboarded")
        applyUIScale()
        applyCPUPolicy()
        applyLanguage()
        relayChildChanges()
        // Failover: ConnectionManager tidak boleh tahu daftar node atau hasil
        // ping (itu milik AppState), jadi ia meminta kandidat lewat closure ini.
        // [weak self] karena ConnectionManager adalah properti AppState.
        connection.nextFailoverNode = { [weak self] failed in
            guard let self else { return nil }
            return Self.failoverChoice(among: self.nodes, ping: self.ping,
                                       excluding: failed.id)
        }
        // Riwayat split dibaca sinkron dan kecil (maks 100 entri, ~30 KB).
        // Tidak lewat `hydrationTask` seperti store lain karena panel log di
        // Split Tunneling bisa terbuka sebelum hidrasi selesai, dan log yang
        // setengah muncul lebih membingungkan daripada yang telat 1 frame.
        self.splitChanges = SplitChangeLog.load()
        purgeLegacyCache()
        loadPersistedState()
    }


    /// Baca semua store dari disk di luar main actor, lalu pasang ke state.
    private func loadPersistedState() {
        hydrationTask = Task { [weak self] in
            guard let self else { return }
            async let savedNodes = nodesStore.loadAsync(defaultValue: [ProxyNode]())
            async let savedSources = sourcesStore.loadAsync(defaultValue: [VPNSubscriptionSource]())
            async let savedFavorites = favStore.loadAsync(defaultValue: [String]())
            async let savedSettings = settingsStore.loadAsync(defaultValue: AppSettings())
            async let savedSplit = splitStore.loadAsync(defaultValue: SplitTunnelConfig())
            async let savedMAC = macHistoryStore.loadAsync(defaultValue: [MACHistoryEntry]())
            async let savedPing = pingStore.loadAsync(defaultValue: [String: PingResult]())
            async let savedProfiles = splitProfilesStore.loadAsync(defaultValue: [SplitProfile]())

            let (n, src, fav, cfg, sp, mac, sping, profiles) = await (savedNodes, savedSources, savedFavorites,
                                                      savedSettings, savedSplit, savedMAC, savedPing, savedProfiles)
            guard self.isHydrating == false else { return }
            self.isHydrating = true
            defer { self.isHydrating = false }

            self.nodes = n
            // Selalu pasang hasil disk, termasuk daftar KOSONG: user yang
            // menghapus semua sumbernya harus tetap melihat nol sumber setelah
            // restart. (Nilai awal `sources` adalah `defaultSources` = [].)
            self.sources = src
            self.favorites = Set(fav)
            self.settings = cfg
            self.ping = Self.prunedPing(sping)
            // Migrasi: inklusif-kosong = tidak ada trafik lewat VPN (bug
            // laporan "tersambung tapi IP tak berubah"). Kembalikan ke
            // eksklusif (VPN penuh).
            var split = sp
            // `hasAnyActiveSelection`, bukan `activeApps.isEmpty`: sejak domain
            // jadi bagian split, daftar app kosong tidak lagi berarti bypass
            // semua. Tanpa baris ini, user yang sengaja memilih mode inklusif
            // HANYA untuk domain akan diminta startup lalu dikembalikan ke
            // eksklusif tanpa sebab — persis gejala "aturannya tidak nyala".
            if split.mode == .inclusive && !split.hasAnyActiveSelection {
                split = SplitTunnelConfig(mode: .exclusive)
                splitStore.save(split)
            }
            self.split = split
            self.macHistory = mac
            self.splitProfiles = profiles
            self.rebuildSourceNames()
            self.rebuildNodeIndex()
            self.connection.autoReconnect = cfg.autoReconnect
            self.connection.autoFailover = cfg.autoFailover
            self.connection.notificationsEnabled = cfg.notificationsEnabled
            self.applyUIScale()
            self.applyCPUPolicy()
            self.applyLanguage()
        }
    }


    /// Task pembacaan store yang sedang berjalan.
    ///
    /// INI YANG PERBAIKAN D66. Sebelumnya `isHydrating` hanya dibaca DI DALAM
    /// `loadPersistedState` sendiri, jadi tidak ada satu pun penulis lain yang
    /// pernah menunggu — komentar di dekatnya mengklaim `refreshAll` menunggu,
    /// dan itu tidak pernah terjadi.
    ///
    /// Akibatnya `refreshAll()` yang dipicu `.onAppear` bisa berjalan sebelum
    /// `sources`/`nodes` dari disk terpasang, lalu ia mengambil snapshot
    /// `builtIn()` — yang ID-nya di-mint acak TIAP PELUNCURAN. Node hasil
    /// refresh itu ditulis dengan ID yang tidak pernah ada di `sources.json`
    /// milik user. Gejalanya persis yang dilaporkan: kolom Source menampilkan
    /// `EA5A840F` (potongan UUID) dan filter sumber tidak menghasilkan apa pun,
    /// karena tidak ada satu pun node yang `sourceID`-nya cocok dengan ID
    /// sumber yang terdaftar.
    private var hydrationTask: Task<Void, Never>?

    /// Tunggu sampai state dari disk terpasang.
    ///
    /// WAJIB dipanggil sebelum operasi yang membaca atau menulis `sources`/
    /// `nodes`. Tanpa itu, operasi tersebut berjalan terhadap daftar bawaan
    /// dan menimpa data user dengan UUID baru.
    public func waitForHydration() async {
        await hydrationTask?.value
    }

    /// True selama `loadPersistedState` masih menempelkan hasil baca.
    /// Penulis lain (mis. `refreshAll`) menunggu agar tidak menimpa data yang
    /// baru saja dimuat.
    private var isHydrating = false

    private var cancellables = Set<AnyCancellable>()

    /// Teruskan perubahan ObservableObject anak ke diri sendiri.
    ///
    /// MASALAH "TIDAK REALTIME": semua view observing `AppState` lewat
    /// `@EnvironmentObject`, tapi `connection` (status, errorMessage, timer
    /// byte), `health`, dan `probe` adalah ObservableObject TERPISAH. SwiftUI
    /// hanya invalidated oleh objek yang diamati — jadi klik Sambung/Putus
    /// tidak mengubah apa-apa di layar sampai user pindah tab (barulah view
    /// dibangun ulang). Forward `objectWillChange` menutup celah itu.
    ///
    /// PERFORMA (D61): forwarding PENUH `objectWillChange` dari `connection`
    /// berarti SETIAP perubahan trafik (tiap 2 detik, selama terhubung)
    /// membatalkan seluruh pohon view — termasuk tabel 16.000 baris dan peta
    /// dunia yang sama sekali tidak bergantung pada angka byte. Jadi yang
    /// diteruskan hanya field yang benar-benar dibaca seluruh UI
    /// (`status`, `errorMessage`, `connectedSince`, `lastExitIP`); angka trafik
    /// BRITIS observe `ConnectionManager` langsung lewat `@ObservedObject`
    /// (lihat `TrafficCard`), jadi hanya kartu itu yang menggambar ulang.
    private func relayChildChanges() {
        relayConnection()
        relay(health)
        relay(probe)
    }
    private func relay<C: ObservableObject>(_ child: C) {
        child.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// Relay khusus `connection`: hanya perubahan status/error/ekspektasi yang
    /// dibaca seluruh UI, bukan angka trafik yang berubah tiap 2 detik.
    ///
    /// Pakai `@Published` projected value (`$status`), bukan
    /// `objectWillChange`: publisher latter terbit SEBELUM nilai baru terpasang
    /// sehingga tidak bisa dipakai memetakan "apa yang berubah".
    /// `removeDuplicates()` terjawab di sini, jadi trafik yang nilainya sama
    /// tidak pernah sampai ke SwiftUI sama sekali.
    private func relayConnection() {
        connection.$status
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        connection.$errorMessage
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        connection.$connectedSince
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        connection.$lastExitIP
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    public var selectedNode: ProxyNode? {
        nodeIndex[selectedNodeID ?? ""]
    }

    /// Indeks `id -> node` untuk pencarian O(1).
    ///
    /// `selectedNode` dipanggil dari dalam `body` (node yang direkomendasikan
    /// di kartu utama), jadi linear scan atas 16.000 node berjalan tiap frame —
    /// dan sekali lagi di `recommendedNode` (D61).
    var nodeIndex: [String: ProxyNode] = [:]
    private func rebuildNodeIndex() {
        nodeIndex = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Nama sumber milik `sourceID` ("" / UUID asing = "Impor" / id mentah).
    /// Dipakai kolom Sumber di Server — jangan mencari linear per baris (7000+ baris).
    public func sourceName(for id: String) -> String {
        if id.isEmpty { return NSLocalizedString("source_imported", comment: "") }
        return sourceNames[id] ?? String(id.prefix(8))
    }
    private var sourceNames: [String: String] = [:]
    private var sourceURLs: [String: String] = [:]
    func rebuildSourceNames() {
        sourceNames = Dictionary(sources.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        sourceURLs = Dictionary(sources.map { ($0.id, $0.url) }, uniquingKeysWith: { a, _ in a })
    }

    /// URL feed milik `sourceID`, untuk tooltip "node ini datang dari mana".
    ///
    /// Id asing (node yang diimpor sebelum sumbernya ada) jatuh ke id-nya
    /// sendiri — persis seperti `sourceName(for:)`.
    public func sourceURL(for id: String) -> String {
        sourceURLs[id] ?? id
    }

    /// Berapa banyak entri riwayat MAC yang disimpan. Cukup untuk melihat
    /// pola pemakaian tanpa membiarkan berkas tumbuh tanpa batas.
    public static let macHistoryLimit = 100

    /// Sisipkan satu entri di depan daftar lalu potong yang paling lama.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa actor dan tanpa menyentuh
    /// berkas. Mengembalikan daftar BARU — `AppState` yang memindahkan isinya.
    public nonisolated static func insertingMACChange(
        _ entry: MACHistoryEntry,
        into history: [MACHistoryEntry],
        limit: Int = macHistoryLimit) -> [MACHistoryEntry] {
        var out = history
        out.insert(entry, at: 0)
        if out.count > limit { out.removeLast(out.count - limit) }
        return out
    }

    /// Catat satu perubahan MAC yang benar-benar berhasil.
    public func recordMACChange(mac: String, kind: MACHistoryEntry.Kind, interface: String) {
        // Alamat kosong tidak dicatat: entri tanpa nilai tidak berguna dan
        // hanya menambah derau di daftar.
        guard !mac.isEmpty else { return }
        macHistory = Self.insertingMACChange(
            MACHistoryEntry(mac: mac, kind: kind, interface: interface), into: macHistory)
        macHistoryStore.save(macHistory)
    }

    /// Simpan SEMUA state ke disk.
    ///
    /// HANYA untuk peristiwa yang benar-benar bisa mengubah apa pun (mis. selesai
    /// refresh, selesai sort setelah ping). Untuk perubahan satu field —
    /// toggle pengaturan, ganti nama sumber, centang favorit — panggil
    /// `persist(settings:)` / `persist(split:)` / dst. supaya tidak
    /// menulis ulang `nodes.json` yang bisa ber-MB (D61).
    public func persist() {
        persistSettingsSideEffects()
        UserDefaults.standard.set(hasOnboarded, forKey: "freepn.onboarded")
        nodesStore.save(nodes); sourcesStore.save(sources)
        favStore.save(Array(favorites)); settingsStore.save(settings)
        splitStore.save(split); macHistoryStore.save(macHistory)
        pingStore.save(ping)
        splitProfilesStore.save(splitProfiles)
        rebuildSourceNames()
    }

    /// Simpan hanya `settings.json` + efek samping yang bergantung padanya
    /// (skala UI, jatah CPU, jadwal refresh, onboarding).
    ///
    /// Dipakai setiap toggle pengaturan. Sebelumnya semuanya lewat `persist()`
    /// penuh: satu centang "Tampilkan port" menulis ulang seluruh `nodes.json`
    /// (16.000 node) — dan slider CPU-share memanggilnya PULUHAN KALI per
    /// detik saat di-drag.
    public func persist(onlySettings: Bool) {
        guard onlySettings else { return }
        settingsStore.save(settings)
        persistSettingsSideEffects()
    }

    public func persist(onlySplit: Bool) {
        guard onlySplit else { return }
        splitStore.save(split)
    }

    public func persist(onlyNodes: Bool) {
        guard onlyNodes else { return }
        nodesStore.save(nodes)
    }

    public func persist(onlySources: Bool) {
        guard onlySources else { return }
        sourcesStore.save(sources)
        rebuildSourceNames()
    }

    public func persist(onlyFavorites: Bool) {
        guard onlyFavorites else { return }
        favStore.save(Array(favorites))
    }

    public func persist(onlyMACHistory: Bool) {
        guard onlyMACHistory else { return }
        macHistoryStore.save(macHistory)
    }

    public func persist(onlyPing: Bool) {
        guard onlyPing else { return }
        pingStore.save(ping)
    }

    public func persist(onlySplitProfiles: Bool) {
        guard onlySplitProfiles else { return }
        splitProfilesStore.save(splitProfiles)
    }

    // MARK: - Arsip konfigurasi (ekspor / impor)

    /// Rakit arsip dari state saat ini.
    public func makeArchive() -> ConfigArchive {
        ConfigArchive(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            sources: sources,
            settings: settings,
            // Diurutkan supaya berkas arsipnya stabil (dua ekspor dari data
            // yang sama menghasilkan berkas yang sama persis).
            favorites: Array(favorites).sorted(),
            split: split,
            macHistory: macHistory,
            nodes: nodes,
            ping: ping)
    }

    /// Terapkan arsip hasil impor. `false` = format tidak dikenal / lebih baru.
    ///
    /// Ini MENGGANTI semua data user: sumber, pengaturan, favorit, aturan
    /// split, riwayat MAC, dan node+ping bila arsip memuatnya. Node lama
    /// dibuang kalau arsip tidak membawa node: `sourceID`-nya bisa menunjuk
    /// sumber yang sudah tidak ada, dan daftar campuran lama-baru lebih
    /// membingungkan daripada daftar kosong yang jujur.
    @discardableResult
    public func importArchive(_ archive: ConfigArchive) -> Bool {
        guard archive.isReadable else { return false }
        sources = archive.sources
        settings = archive.settings
        favorites = Set(archive.favorites)
        split = archive.split
        macHistory = archive.macHistory
        nodes = archive.nodes ?? []
        ping = archive.ping ?? [:]
        // Pilihan dan filter lama menunjuk data yang sudah tidak ada.
        selectedNodeID = nil
        sourceFilter = nil
        protoFilter = nil
        searchText = ""
        clearPingLog()
        connection.autoReconnect = settings.autoReconnect
        connection.autoFailover = settings.autoFailover
        connection.notificationsEnabled = settings.notificationsEnabled
        applyUIScale()
        applyCPUPolicy()
        applyLanguage()
        // `sourceNames` TIDAK ikut ter-update oleh didSet `sources`, jadi ini
        // wajib. `nodeIndex` tidak perlu dipanggil ulang: didSet `nodes` sudah
        // membangunnya.
        rebuildSourceNames()
        persist()
        return true
    }

    /// Efek samping yang bergantung pada `settings` saja. Dipisah supaya
    /// `applyUIScale()`/`applyCPUPolicy()` tidak lagi jalan di setiap
    /// `persist()` — keduanya menulis state global dan memulai/menghentikan
    /// timer CPU, bukan hal yang perlu terjadi saat user centang favorit.
    private func persistSettingsSideEffects() {
        applyUIScale()
        applyCPUPolicy()
        if settings.autoRefreshHours != lastRefreshHours {
            lastRefreshHours = settings.autoRefreshHours
            scheduleAutoRefresh()
        }
        UserDefaults.standard.set(hasOnboarded, forKey: "freepn.onboarded")
    }

    /// Terapkan jatah CPU ke governor. Batas atas dihitung dari core performa
    /// mesin ini, jadi Mac weaker tetap aman, Mac kuat otomatis lebih banyak.
    public func applyCPUPolicy() {
        cpu.share = Double(settings.cpuSharePercent) / 100.0
        cpu.isAdaptive = settings.adaptiveConcurrency
        cpu.recalculateCeilings()
        if pingProgress.isRunning { cpu.start() } else { cpu.stop() }
    }

    /// Salin skala UI ke DesignSystem. Semua text app melewati `Theme.font(...)`,
    /// jadi satu angka ini yang mengatur besar teks di seluruh tampilan.
    public func applyUIScale() {
        Theme.uiScale = CGFloat(AppUIScale.factor(settings.uiScalePercent))
    }

    var refreshTimer: Timer?
    var lastRefreshHours: Int = -1


    public func applyLanguage() {
        if let langs = L10n.appleLanguages(for: settings.language) {
            UserDefaults.standard.set(langs, forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
    }

    // MARK: - Refresh (inkremental: tiap sumber selesai langsung tampil)

    /// Refresh yang sedang berjalan, supaya bisa dibatalkan.
    ///
    /// D91: sebelumnya tidak ada handle sama sekali — `Task.isCancelled` di
    /// `SubscriptionService.fetchOne` adalah kode mati karena tidak ada yang
    /// pernah membatalkan task-nya. Satu-satunya jalan keluar user adalah
    /// menutup app.
    var refreshTask: Task<Void, Never>?

    /// Nomor urut refresh. `cancelRefresh()` mematikan `isRefreshing` seketika,
    /// dan task lama masih bisa selesai SESUDAHNYA. Tanpa nomor urut,
    /// penyelesaian task lama menimpa keadaan task baru (mis. user membatalkan
    /// lalu langsung menekan Segarkan).
    var refreshGeneration = 0

    /// Progres unduhan yang tampil di layar: "3/15" per sumber.
    ///
    /// D91: tanpa ini, menekan segarkan per baris memberi tahu user persis
    /// nol selama bisa 3 menit 45 detik. Indikator yang tidak bergerak bukan
    /// indikator — dia cuma memberi tahu bahwa ada sesuatu yang salah.
    @Published public var refreshProgress: String? = nil


    // MARK: - Grup proxy manual (D93)


    /// Hasil menambah satu node manual, lengkap dengan alasan kegagalan.
    public enum ManualAddResult: Equatable {
        case added(Int)                 // jumlah node yang ditambahkan
        case failed([String])
    }


    /// Cek izin & kesehatan (dipanggil saat app dibuka + tombol Periksa).
    public func checkHealth() {
        Task {
            await health.check(split: split, coreBinary: CorePaths.singBox)
        }
    }

    public func quickConnectNode() -> ProxyNode? {
        Self.quickConnectChoice(among: nodes, ping: ping)
    }

    /// Pilih node untuk Quick Connect dari hasil ping yang sudah ada.
    ///
    /// Urutan: (1) terbukti bisa akses internet, ambil yang tercepat; (2) belum
    /// pernah diuji; (3) apa pun yang tersisa. Node yang terbukti TIDAK bisa
    /// internet tidak pernah dipilih selama masih ada alternatif — connect ke
    /// sana hanya membuang waktu user.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa actor.
    public nonisolated static func quickConnectChoice(among nodes: [ProxyNode],
                                                      ping: [String: PingResult]) -> ProxyNode? {
        let byLatency: (ProxyNode, ProxyNode) -> Bool = {
            (ping[$0.id]?.bestMs ?? Int.max) < (ping[$1.id]?.bestMs ?? Int.max)
        }
        let verified = nodes.filter { ping[$0.id]?.internetOK == true }
        if !verified.isEmpty { return verified.min(by: byLatency) }
        let untested = nodes.filter { ping[$0.id]?.internetOK == nil }
        return (untested.isEmpty ? nodes : untested).min(by: byLatency)
    }

    /// Kandidat pengganti saat failover: node terbaik selain yang baru gagal.
    ///
    /// Murni & nonisolated supaya aturannya bisa diuji tanpa core. Memakai
    /// preferensi yang sama dengan Quick Connect (terbukti hidup dulu, lalu
    /// belum diuji, terakhir yang terbukti mati) dan TIDAK PERNAH
    /// mengembalikan node yang barusan gagal.
    public nonisolated static func failoverChoice(among nodes: [ProxyNode],
                                                  ping: [String: PingResult],
                                                  excluding failedID: String) -> ProxyNode? {
        quickConnectChoice(among: nodes.filter { $0.id != failedID }, ping: ping)
    }

    /// Node yang sudah diuji dan TIDAK bisa akses internet.
    ///
    /// D91: sejak `connect()` tidak lagi memakai ini sebagai GERBANG, fungsi ini
    /// tinggal alat bantu yang dipakai lapisan UI untuk menandai node — bukan
    /// lagi alasan penolakan. Quick Connect sendiri sudah punya seleksinya sendiri
    /// (lihat `quickConnectChoice`) yang tidak pernah memilih node mati selama
    /// ada alternatif.
    public func isKnownDead(_ node: ProxyNode) -> Bool {
        ping[node.id]?.isDeadEnd == true
    }

    /// Alasan kegagalan terakhir yang diketahui, kalau ada.
    ///
    /// Inilah yang membuat pesan error bisa jujur: "kredensial ditolak" dan
    /// "tidak bisa menghubungi server" punya perbaikannya yang berbeda.
    public func failureReason(for node: ProxyNode) -> ProbeFailure? {
        let r = ping[node.id]
        guard r?.isDeadEnd == true else { return nil }
        return r?.failure
    }

    /// `sourceID` yang punya setidaknya satu node yang benar-benar termuat.
    ///
    /// D66: sumber untuk dropdown filter harus ditentukan dari node nyata,
    /// bukan dari angka metadata di `sources.json` (`keptCount`/`nodeCount`).
    /// Angka itu bisa basi — dan dropdown yang menunjuk sumber tanpa node
    /// memberi tabel kosong, yang terlihat seperti filter yang rusak.
    ///
    /// Di-cache bersama filter lain karena dihitung dari `nodes` yang bisa
    /// 16.000 entri; menyisirnya tiap render akan berat.
    public var sourceIDsPresentInNodes: Set<String> {
        ensureDerived()
        return presentSourceIDsCache
    }


    /// Titik masuk tunggal untuk connect dari UI (Sambung / Quick Connect /
    /// klik baris / menu bar).
    ///
    /// D91 — VERSI INI TIDAK LAGI MENOLAK node yang vonis ping-nya "mati".
    /// Sebelumnya `isKnownDead` jadi GERBANG: satu klik langsung ditolak tanpa
    /// percobaan. Itu konyol karena dua alasan:
    ///
    /// 1. Vonis ping bisa salah (lihat alasan false-negative di
    ///    `RealDelayTester`), dan kalau salah, node yang sebenarnya hidup jadi
    ///    tidak bisa dipakai sama sekali — bukan cuma lambat dideteksi.
    /// 2. User yang menekan tombol SAMBUNG sudah memberikan persetujuan.
    ///    Menolak keputusan eksplisit user demi hemat beberapa detik adalah
    ///    kesombongan, bukan layanan.
    ///
    /// Vonis ping tetap berguna: Quick Connect tidak akan memilihnya duluan
    /// kalau ada alternatif, dan label di UI tetap menandainya. Hanya
    /// penolakan paksa yang dihapus.
    public func connect(node: ProxyNode) {
        let target = settings.macAutoInterface
        // Opsi MAC otomatis hanya punya arti kalau ada interface target yang
        // dipilih user di layar MAC Address. Tanpa target: langsung connect,
        // bukan menebak interface mana yang dimaksud.
        if settings.randomMACOnConnect, Validators.isValidInterface(target) {
            let mac = Validators.randomMAC()
            MacSpoofClient.setMAC(iface: target, mac: mac) { [weak self] ok, _ in
                guard let self else { return }
                if ok { self.recordMACChange(mac: mac, kind: .auto, interface: target) }
                self.connection.connect(node: node, split: self.split,
                                        coreBinary: CorePaths.singBox)
            }
            return
        }
        connection.connect(node: node, split: split, coreBinary: CorePaths.singBox)
    }

    public func disconnect() {
        connection.disconnect()
        let target = settings.macAutoInterface
        // Pemulihan MAC berjalan best-effort SETELAH permintaan putus dikirim:
        // tunnel yang sedang dibongkar tidak boleh menahan pemulihan alamat.
        if settings.restoreMACOnDisconnect, Validators.isValidInterface(target) {
            MacSpoofClient.restoreMAC(iface: target) { [weak self] ok, msg in
                // Pesan sukses helper = alamat yang dipulihkan (lihat HelperService).
                if ok { self?.recordMACChange(mac: msg, kind: .auto, interface: target) }
            }
        }
    }

    /// "Sedang tersambung" menurut mesin TUN.
    public var isConnected: Bool { connection.status == .connected }

    // MARK: - Filtered

    /// Terapkan filter yang SEDANG AKTIF di toolbar Server (cari, tipe, sumber).
    /// Murni & nonisolated supaya bisa diuji tanpa menyentuh file settings.
    nonisolated public static func applyFilters(nodes: [ProxyNode],
                                               search: String,
                                               proto: NodeProtocol?,
                                               source: String?) -> [ProxyNode] {
        var list = nodes
        if !search.isEmpty {
            let q = search.lowercased()
            list = list.filter { $0.name.lowercased().contains(q) || $0.host.lowercased().contains(q) }
        }
        if let proto { list = list.filter { $0.proto == proto } }
        if let source { list = list.filter { $0.sourceID == source } }
        return list
    }

    /// Sasaran Ping All.
    ///
    /// Menghormati filter yang sedang aktif (cari / tipe / sumber) — kalau
    /// tidak, satu klik bisa memicu pengujian ribuan server. Tapi TIDAK
    /// menghormati "Sembunyikan yang mati", dan itu bukan detail kecil:
    ///
    /// D91 — dengan filter itu nyala, node yang sudah dinyatakan mati
    /// dikeluarkan dari `filteredNodes`, yang persis merupakan daftar sasaran
    /// Ping All. Artinya node mati tidak akan pernah diuji ulang selama app
    /// berjalan: vonis yang salah mengukuhkan dirinya sendiri. Lingkaran itu
    /// harus diputus di sini.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa actor.
    nonisolated public static func pingTargets(nodes: [ProxyNode],
                                              search: String,
                                              proto: NodeProtocol?,
                                              source: String?) -> [ProxyNode] {
        applyFilters(nodes: nodes, search: search, proto: proto, source: source)
    }

    /// "Mati" untuk filter "Sembunyikan yang mati" = SUDAH diuji dan terbukti
    /// tidak bisa akses internet. Hasil `nil` (belum pernah diuji) tetap
    /// ditampilkan — tidak ada verdict, jadi tidak boleh ikut disembunyikan.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa actor.
    public nonisolated static func isUsable(_ result: PingResult?) -> Bool {
        result?.isDeadEnd != true
    }

    /// Yang TAMPIL di tabel Server — persis ini yang jadi sasaran Ping All.
    ///
    /// Hasil di-cache: sort 16.000 node per render == jaud ("app lemot, CPU
    /// 8%": jenuh di main thread, bukan di CPU). Cache dibuang oleh didSet
    /// tiap input yang relevan, sehingga recompute maksimal sekali per
    /// perubahan data, bukan sekali per akses view.
    private var filteredNodesCache: [ProxyNode]? = nil
    /// Bukan computed property biasa: hitung sekali di tempat yang sama untuk
    /// semua turunan. Versi pertama menghitung `bestLatency`/`preview` di dalam
    /// getter `filteredNodes` — jadi kalau ada yang membaca `bestLatency`
    /// duluan (seperti `ServersView`), cache-nya masih `nil` dan kolom Load
    /// menampilkan "—" untuk semua baris (D61).
    private var derivedReady = false
    /// `sourceID` yang punya node nyata (lihat `sourceIDsPresentInNodes`).
    private var presentSourceIDsCache: Set<String> = []
    private func ensureDerived() {
        if derivedReady { return }
        computeFilteredNodes()
        let sorted = filteredNodesCache ?? []
        bestLatencyCache = sorted.compactMap { ping[$0.id]?.bestMs }.min()
        previewCache = Self.topByLatency(sorted, ping: ping, count: Self.previewCount)
        derivedReady = true
    }

    /// Hitung ulang `filteredNodesCache` saja (dipanggil oleh `ensureDerived`).
    private func computeFilteredNodes() {
        var list = Self.applyFilters(nodes: nodes, search: searchText,
                                     proto: protoFilter, source: activeSourceFilter)
        if settings.hideDeadNodes {
            list = list.filter { Self.isUsable(ping[$0.id]) }
        }
        // Dihitung dari `nodes` PENUH, bukan `list` — kalau dihitung dari list
        // yang sudah difilter sumber, sumber lain ikut hilang dari dropdown
        // begitu user memfilter, jadi memilih filter kedua jadi bom waktu.
        presentSourceIDsCache = Set(nodes.map(\.sourceID).filter { !$0.isEmpty })
        filteredNodesCache = ServerSorter.sort(
            list, by: sort, ping: ping, sourceNames: sourceNames,
            starredSources: Set(sources.filter { $0.isStarred }.map { $0.id }))
    }

    public var filteredNodes: [ProxyNode] {
        ensureDerived()
        return filteredNodesCache ?? []
    }

    // MARK: - Turunan yang di-cache
    //
    // Semuanya dihitung dari `filteredNodes`. Sebelumnya masing-masing
    // dihitung ULANG di dalam `body` view: `bestLatency` O(16.000) dipanggil
    // dari `ServersView`, dan `previewNodes` bahkan melakukan `sorted()` penuh
    // 16.000 node (ConnectView) — dua kali tiap 2 detik selama terhubung, di
    // main thread. Sekarang keduanya turun dari satu hasil sort yang sudah
    // ada. Di-reset bareng `filteredNodesCache`.

    /// Berapa node yang tampil di pratinjau "Available Servers".
    public static let previewCount = 5

    private var bestLatencyCache: Int? = nil
    private var previewCache: [ProxyNode] = []
    /// `nil` berarti "memang tidak ada node" dan itu perlu dibedakan dari
    /// "belum dihitung", jadi `nil` disimpan sebagai `.some(nil)`.
    private var recommendedCache: ProxyNode?? = nil

    /// Node yang ditawarkan di layar Sambung: terpilih kalau ada, kalau tidak
    /// yang tercepat dari hasil ping, kalau tidak node pertama yang tampil.
    ///
    /// Sebelumnya dihitung dari `body`: `selectedNode` = linear scan 16.000
    /// node, lalu `quickConnectNode()` = dua filter penuh + `min` lagi. Dua
    /// lintasan O(n) plus tiga alokasi array PER FRAME (D61).
    public var recommendedNode: ProxyNode? {
        ensureDerived()
        if let cached = recommendedCache { return cached }
        let value = selectedNode ?? quickConnectNode() ?? filteredNodes.first
        recommendedCache = .some(value)
        return value
    }

    /// Latensi terbaik di antara node yang sedang tampil — pembagi kolom Load.
    ///
    /// Mengembalikan `nil` kalau belum ada satu pun node yang terukur.
    public var bestLatency: Int? {
        ensureDerived()
        return bestLatencyCache
    }

    /// Lima server tercepat dari daftar yang sedang difilter.
    public var previewNodes: [ProxyNode] {
        ensureDerived()
        return previewCache
    }

    /// N node tercepat menurut tiga tingkat: terukur dulu (tercepat ke lambat),
    /// lalu belum pernah diuji, lalu terbukti mati.
    ///
    /// BUKAN `sorted().prefix(n)`: sort penuh 16.000 node hanya untuk mengambil
    /// 5 elemen adalah O(n log n) + alokasi array penuh. Yang dibutuhkan cuma
    /// 5 terbaik, jadi gunakan `min()` berulang — O(n·k) tanpa array besar.
    /// Murni & nonisolated supaya bisa diuji tanpa actor.
    public nonisolated static func topByLatency(_ nodes: [ProxyNode],
                                                ping: [String: PingResult],
                                                count: Int) -> [ProxyNode] {
        guard count > 0 else { return [] }
        func tier(_ n: ProxyNode) -> Int {
            guard let r = ping[n.id] else { return 1 }          // belum diuji
            if r.internetOK == false { return 2 }              // terbukti mati
            // D96: angka `approximate` (handshake TCP di mode ping cepat)
            // TIDAK boleh menempati tier yang sama dengan RTT terukur. Port
            // terbuka tidak memberi tahu apa-apa soal apakah proxy-nya
            // berfungsi, jadi node itu tidak boleh mendahului node yang
            // latensinya benar-benar diukur — itulah yang membuat daftar ini
            // menampilkan node terburuk sebagai "terbaik".
            if r.bestMs != nil && !r.approximate { return 0 }  // terukur sungguhan
            return 1                                           // ada angka, tapi belum terverifikasi
        }
        func isBetter(_ a: ProxyNode, _ b: ProxyNode) -> Bool {
            let (t1, t2) = (tier(a), tier(b))
            if t1 != t2 { return t1 < t2 }
            let x = ping[a.id]?.bestMs
            let y = ping[b.id]?.bestMs
            switch (x, y) {
            case let (p?, q?): return p == q ? a.name < b.name : p < q
            case (nil, _?): return false
            case (_?, nil): return true
            default: return a.name < b.name
            }
        }
        // Diminta semua (atau lebih dari yang ada) -> tidak perlu algoritme
        // top-k, urutkan saja. Jalur ini yang dipakai test yang memanggil
        // `ConnectView.byLatency`.
        if count >= nodes.count {
            return nodes.sorted(by: isBetter)
        }
        var top: [ProxyNode] = []
        top.reserveCapacity(count)
        for n in nodes {
            if top.count < count {
                top.append(n)
            } else if isBetter(n, top[top.count - 1]) {
                // `top` selalu terurut karena `isBetter` total-order: ganti
                // posisi terakhir lalu bubble ke depan. k = 5, jadi ini murah.
                top[top.count - 1] = n
                var i = top.count - 1
                while i > 0 && isBetter(top[i], top[i - 1]) {
                    top.swapAt(i, i - 1)
                    i -= 1
                }
            }
        }
        top.sort(by: isBetter)
        return top
    }

    /// Cache turunan yang dihitung dari `filteredNodes`. Satu titik invalidasi
    /// untuk semua input (nodes, filter, sort, ping) supaya tidak ada satu
    /// pun yang bisa "lupa" di-reset dan diam-diam menampilkan data basi.
    private func invalidateDerived() {
        filteredNodesCache = nil
        bestLatencyCache = nil
        previewCache = []
        recommendedCache = nil
        derivedReady = false
    }

    /// Hanya untuk perubahan `nodes` — bukan turunan lain.
    ///
    /// Dipisah dari `invalidateDerived` karena `ping` juga memanggil
    /// `invalidateDerived`, dan `apply(_:for:)` menulis satu key per node:
    /// membangun ulang indeks 16.000 entri untuk tiap verdict berarti
    /// 16.000 × O(n) dalam satu putaran Ping All. Indeks hanya bergantung
    /// pada `nodes`, jadi cukup di-reset saat `nodes` berubah (D61).
    private func invalidateNodeIndex() {
        rebuildNodeIndex()
        invalidateDerived()
    }

    /// Klik judul kolom: kolom sama membalik arah, kolom baru mengganti.
    public func toggleSort(_ key: ServerSortKey) {
        sort.toggle(key)
    }

    /// Filter sumber yang **benar-benar masih ada**.
    ///
    /// `sourceFilter` bisa menunjuk sumber yang sudah dihapus — dari sesi
    /// sebelumnya, atau dari `sources.json` yang diganti di luar app. Kalau
    /// tidak disaring begini, tabel terkunci kosong tanpa alasan yang
    /// terlihat: label dropdown jatuh kembali ke "Semua sumber" (karena
    /// sumbernya tidak ketemu) sementara filternya masih aktif.
    public var activeSourceFilter: String? {
        guard let id = sourceFilter, sources.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// True kalau ada filter yang sedang aktif (bukan "semua").
    public var hasActiveFilter: Bool {
        !searchText.isEmpty || protoFilter != nil || activeSourceFilter != nil
    }

    // MARK: - Ping (satu tahap: uji akses internet end-to-end lewat node)


    /// Penghitung untuk `PingRunSummary` yang sedang berjalan.
    var currentRunAlive = 0
    var currentRunFailures: [ProbeFailure: Int] = [:]
    var currentRunSkipped = 0


    /// Pilihan rentang (⇧-klik) antara anchor dan target pada daftar yang
    /// SEDANG tampil. `nil` = salah satu tidak ada lagi di daftar (filter
    /// berubah), sehingga pemanggil cukup memperlakukan klik sebagai pilihan
    /// tunggal.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa actor.
    public nonisolated static func rangeSelection(anchor: String, target: String,
                                                  in list: [ProxyNode]) -> Set<String>? {
        guard let ai = list.firstIndex(where: { $0.id == anchor }),
              let ti = list.firstIndex(where: { $0.id == target }) else { return nil }
        let lo = min(ai, ti), hi = max(ai, ti)
        return Set(list[lo...hi].map(\.id))
    }

}
