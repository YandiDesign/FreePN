import Foundation
import Combine

/// Data core daftar server: node, sumber, hasil ping, filter/urutan/pilihan,
/// dan seluruh cache turunannya.
///
/// Kenapa dipisah dari `AppState` (D109): kelas ini adalah "kepemilikan state"
/// yang sebelumnya menumpuk di satu god object 2.000 baris. Semua invalidation
/// untuk turunan (daftar terfilter, latensi terbaik, pratinjau, peta sumber)
/// sekarang terjadi DI DALAM sini, karena semua input yang memengaruhinya juga
/// milik sini.
///
/// `AppState` tetap menyimpan `ServerCatalog` dan meneruskan perubahannya
/// (`relay`), jadi seluruh view tidak perlu berubah dan perilaku invalidasi
/// tetap sama persis seperti sebelumnya.
@MainActor
public final class ServerCatalog: ObservableObject {
    // MARK: - State milik katalog

    @Published public var nodes: [ProxyNode] = [] { didSet { invalidateNodeIndex() } }
    @Published public var sources: [VPNSubscriptionSource] = [] {
        didSet { rebuildSourceNames(); invalidateDerived() }
    }
    @Published public var ping: [String: PingResult] = [:] { didSet { invalidateDerived() } }

    @Published public var searchText: String = "" { didSet { invalidateDerived() } }
    @Published public var protoFilter: NodeProtocol? = nil { didSet { invalidateDerived() } }
    @Published public var sourceFilter: String? = nil { didSet { invalidateDerived() } }
    /// Filter negara (kode ISO). `nil` = semua negara.
    @Published public var countryFilter: String? = nil { didSet { invalidateDerived() } }
    @Published public var sort = ServerSort() { didSet { invalidateDerived() } }
    @Published public var selectedNodeID: String? { didSet { invalidateDerived() } }
    /// Baris Server yang dipilih untuk aksi massal (⌘-klik / ⇧-klik).
    /// Terpisah dari `selectedNodeID`: yang itu "node yang ditampilkan di kartu
    /// Sambung", yang ini "baris yang sedang dicentang user di tabel".
    @Published public var serverSelection: Set<String> = []

    /// Cermin `AppSettings.hideDeadNodes`. Di-set oleh `AppState` saat
    /// pengaturan berubah; ikut meng-invalidate karena memengaruhi daftar.
    public var hideDeadNodes: Bool = false { didSet { invalidateDerived() } }

    /// Cermin `AppState.favorites` (set favorit disimpan AppState).
    /// Dibutuhkan di sini karena filter "favorit saja" adalah bagian dari
    /// daftar yang ditampilkan, bukan sesuatu yang dihitung view.
    public var favoriteIDs: Set<String> = [] { didSet { invalidateDerived() } }

    /// Cermin teks pencarian dari catatan & tag tiap node (id -> haystack
    /// lowercase). Disimpan AppState; katalog hanya memakainya untuk mencari.
    public var noteSearch: [String: String] = [:] { didSet { invalidateDerived() } }

    /// Hanya tampilkan server favorit.
    @Published public var favoritesOnly: Bool = false { didSet { invalidateDerived() } }

    /// True selama pengayaan negara (resolusi DNS untuk host domain) berjalan.
    @Published public var isEnrichingCountries = false

    // MARK: - Index & cache turunan
    //
    // Semua cache di bawah BUKAN @Published: ia diisi malas saat body view
    // membaca turunannya. Kalau cache ini ikut dipublikasi, mengisinya di
    // tengah evaluasi body akan memicu "Publishing changes from within view
    // updates" (dan berpotensi loop).

    /// Indeks `id -> node` untuk pencarian O(1).
    var nodeIndex: [String: ProxyNode] = [:]
    private var sourceNames: [String: String] = [:]
    private var sourceURLs: [String: String] = [:]
    private var filteredNodesCache: [ProxyNode]? = nil
    private var derivedReady = false
    private var presentSourceIDsCache: Set<String> = []
    /// Jumlah node per kode negara (untuk isi dropdown filter).
    private var presentCountryCountsCache: [String: Int] = [:]
    private var bestLatencyCache: Int? = nil
    private var previewCache: [ProxyNode] = []
    /// `nil` berarti "memang tidak ada node" dan itu perlu dibedakan dari
    /// "belum dihitung", jadi `nil` disimpan sebagai `.some(nil)`.
    private var recommendedCache: ProxyNode?? = nil

    /// Berapa node yang tampil di pratinjau "Available Servers".
    public static let previewCount = 5
}

extension ServerCatalog {
    /// Isi negara untuk node yang belum punya. `true` = ada perubahan, dan
    /// pemanggil (`AppState`) yang menyimpan ke disk.
    ///
    /// D117: dipindah dari alur refresh ke sini karena yang diubah adalah DATA
    /// SERVER, bukan jadwal refresh. Satu-satunya alasan ia dulu menempel di
    /// refresh adalah karena refresh yang memicunya.
    @discardableResult
    public func enrichCountries(limit: Int = 1_500, budget: TimeInterval = 45) async -> Bool {
        guard !isEnrichingCountries else { return false }
        isEnrichingCountries = true
        defer { isEnrichingCountries = false }
        let deadline = Date().addingTimeInterval(budget)
        var changedAny = false

        // Putaran 1 — host IP literal: binary search murni, tanpa jaringan.
        //
        // Sekali jalan atas semua node, tanpa `limit` dan tanpa perulangan.
        // Batas tidak berguna di sini: kerja ini gratis (~22 langkah per
        // lookup di atas mmap), dan yang penting justru MENUTUP semua target:
        // host yang memang tidak punya lokasi tidak boleh memenuhi kuota tiap
        // putaran dan menahan host lain yang sebenarnya punya negara.
        //
        // Ditulis ke SALINAN lalu dipasang SEKALI: `nodes[i].countryCode = cc`
        // pada array @Published memicu didSet per elemen, dan didSet membangun
        // ulang indeks 16.000 node. Untuk ribuan host itu O(n²) di main thread.
        var copy = nodes
        if Self.applyLiteralCountries(to: &copy) {
            nodes = copy
            changedAny = true
        }

        // Putaran 2+ — host domain, per batch, sampai habis atau kehabisan waktu.
        while Date() < deadline {
            let domains = Self.pendingHostsNeedingCountry(in: nodes, limit: limit, domainsOnly: true)
            guard !domains.isEmpty else { break }

            var resolved: [String: String] = [:]
            let hosts = Array(domains.values)
            var cursor = 0
            // 24 sekaligus. Host-nya milik user sendiri, jadi bebannya kecil,
            // tapi tetap perlu dibatasi supaya resolver sistem tidak kewalahan.
            let batch = 24
            while cursor < hosts.count, Date() < deadline {
                let end = min(cursor + batch, hosts.count)
                let chunk = hosts[cursor..<end]
                cursor = end
                await withTaskGroup(of: (String, String?).self) { group in
                    for h in chunk {
                        group.addTask { (h, await GeoIPResolver.resolveCountry(host: h)) }
                    }
                    for await (host, cc) in group {
                        if let cc, !cc.isEmpty { resolved[host] = cc }
                    }
                }
                // Terapkan tiap batch, bukan menunggu sampai akhir: user
                // melihat kolom Country terisi perlahan, bukan meledak sekaligus.
                if applyResolved(resolved) { changedAny = true }
                resolved.removeAll()
            }
            // Habis waktu dengan sisa host: berhenti. Hasil yang sudah
            // tersimpan, sisanya dilanjutkan refresh berikutnya.
            if cursor < hosts.count { break }
        }
        return changedAny
    }

    /// Isi negara untuk semua node berhost IP literal, sekali jalan.
    ///
    /// Tanpa `limit` dan tanpa perulangan, disengaja. Versi pertama memakai
    /// kuota per putaran, dan itu **salah**: host yang memang tidak punya
    /// lokasi (IP privat, ruang tanpa data) tidak pernah keluar dari daftar
    /// target, jadi mereka memenuhi kuota setiap putaran sementara host yang
    /// benar-benar punya negara di urutan berikutnya tidak pernah ikut
    /// diperiksa. Di data asli itu berarti 6.438 dari 8.213 node terisi —
    /// dan tidak ada yang memberi tahu user.
    ///
    /// Murni & nonisolated supaya bisa diuji.
    @discardableResult
    nonisolated static func applyLiteralCountries(to nodes: inout [ProxyNode]) -> Bool {
        var changed = false
        for i in nodes.indices where (nodes[i].countryCode ?? "").isEmpty {
            let host = nodes[i].host
            guard GeoIP.isIPLiteral(host), let cc = GeoIP.countryCode(for: host) else { continue }
            nodes[i].countryCode = cc
            changed = true
        }
        return changed
    }

    /// Terapkan peta host → negara ke daftar node. True kalau ada yang berubah.
    ///
    /// Menulis ke salinan lalu memasangnya sekali: satu didSet, bukan satu per
    /// node yang cocok.
    func applyResolved(_ resolved: [String: String]) -> Bool {
        guard !resolved.isEmpty else { return false }
        var copy = nodes
        var changed = false
        for i in copy.indices {
            if let cc = resolved[copy[i].host.lowercased()], copy[i].countryCode != cc {
                copy[i].countryCode = cc
                changed = true
            }
        }
        if changed { nodes = copy }
        return changed
    }

    /// Host unik yang belum punya negara — target pengayaan.
    ///
    /// `domainsOnly` memisahkan dua kelompok: literal Host diselesaikan tanpa
    /// jaringan, domain butuh DNS. Murni & nonisolated supaya bisa diuji.
    nonisolated static func pendingHostsNeedingCountry(in nodes: [ProxyNode],
                                                     limit: Int,
                                                     domainsOnly: Bool) -> [String: String] {
        var seen = Set<String>()
        var out: [String: String] = [:]
        for n in nodes {
            guard (n.countryCode ?? "").isEmpty else { continue }
            let h = n.host.lowercased()
            guard !h.isEmpty, !seen.contains(h) else { continue }
            let isDomain = !GeoIP.isIPLiteral(h)
            guard isDomain == domainsOnly else { continue }
            seen.insert(h)
            out[h] = n.host
            if out.count >= limit { break }
        }
        return out
    }
}


extension ServerCatalog {
    public var selectedNode: ProxyNode? {
        nodeIndex[selectedNodeID ?? ""]
    }

    func rebuildNodeIndex() {
        nodeIndex = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Nama sumber milik `sourceID` ("" / UUID asing = "Impor" / id mentah).
    /// Dipakai kolom Sumber di Server — jangan mencari linear per baris (7000+ baris).
    public func sourceName(for id: String) -> String {
        if id.isEmpty { return NSLocalizedString("source_imported", comment: "") }
        return sourceNames[id] ?? String(id.prefix(8))
    }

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

    /// Jumlah node per kode negara, untuk isi dropdown filter negara.
    public var countryCounts: [String: Int] {
        ensureDerived()
        return presentCountryCountsCache
    }

    /// Terapkan filter yang SEDANG AKTIF di toolbar Server (cari, tipe, sumber).
    /// Murni & nonisolated supaya bisa diuji tanpa menyentuh file settings.
    nonisolated public static func applyFilters(nodes: [ProxyNode],
                                               search: String,
                                               proto: NodeProtocol?,
                                               source: String?,
                                               country: String? = nil,
                                               notes: [String: String] = [:]) -> [ProxyNode] {
        var list = nodes
        if !search.isEmpty {
            let q = search.lowercased()
            // Pencarian juga menyentuh catatan & tag (haystack sudah
            // lowercase): user yang menandai "rumah" berharap menemukannya
            // dengan mengetik "rumah".
            list = list.filter {
                $0.name.lowercased().contains(q) || $0.host.lowercased().contains(q)
                    || (notes[$0.id]?.contains(q) ?? false)
            }
        }
        if let proto { list = list.filter { $0.proto == proto } }
        if let source { list = list.filter { $0.sourceID == source } }
        // Kode negara dibandingkan case-insensitive: yang diketik user di
        // pencarian bebas, tapi filter ini selalu dari daftar yang kita
        // bangun sendiri dari `countryCode` node.
        if let country {
            list = list.filter { ($0.countryCode ?? "").caseInsensitiveCompare(country) == .orderedSame }
        }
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
                                              source: String?,
                                              country: String? = nil) -> [ProxyNode] {
        applyFilters(nodes: nodes, search: search, proto: proto, source: source, country: country)
    }

    /// "Mati" untuk filter "Sembunyikan yang mati" = SUDAH diuji dan terbukti
    /// tidak bisa akses internet. Hasil `nil` (belum pernah diuji) tetap
    /// ditampilkan — tidak ada verdict, jadi tidak boleh ikut disembunyikan.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa actor.
    public nonisolated static func isUsable(_ result: PingResult?) -> Bool {
        result?.isDeadEnd != true
    }

    func ensureDerived() {
        if derivedReady { return }
        computeFilteredNodes()
        let sorted = filteredNodesCache ?? []
        bestLatencyCache = sorted.compactMap { ping[$0.id]?.bestMs }.min()
        previewCache = Self.topByLatency(sorted, ping: ping, count: Self.previewCount)
        derivedReady = true
    }

    /// Hitung ulang `filteredNodesCache` saja (dipanggil oleh `ensureDerived`).
    func computeFilteredNodes() {
        var list = Self.applyFilters(nodes: nodes, search: searchText,
                                     proto: protoFilter, source: activeSourceFilter,
                                     country: countryFilter, notes: noteSearch)
        if favoritesOnly {
            list = list.filter { favoriteIDs.contains($0.id) }
        }
        if hideDeadNodes {
            list = list.filter { Self.isUsable(ping[$0.id]) }
        }
        // Dihitung dari `nodes` PENUH, bukan `list` — kalau dihitung dari list
        // yang sudah difilter sumber, sumber lain ikut hilang dari dropdown
        // begitu user memfilter, jadi memilih filter kedua jadi bom waktu.
        presentSourceIDsCache = Set(nodes.map(\.sourceID).filter { !$0.isEmpty })
        // Sama untuk negara: daftar isi dropdown tidak boleh menyusut hanya
        // karena filter negara lain sedang aktif.
        var ccs: [String: Int] = [:]
        for n in nodes {
            guard let cc = n.countryCode, !cc.isEmpty else { continue }
            ccs[cc.uppercased(), default: 0] += 1
        }
        presentCountryCountsCache = ccs
        filteredNodesCache = ServerSorter.sort(
            list, by: sort, ping: ping, sourceNames: sourceNames,
            starredSources: Set(sources.filter { $0.isStarred }.map { $0.id }))
    }

    public var filteredNodes: [ProxyNode] {
        ensureDerived()
        return filteredNodesCache ?? []
    }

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
    func invalidateDerived() {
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
    func invalidateNodeIndex() {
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
            || countryFilter != nil || favoritesOnly
    }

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
