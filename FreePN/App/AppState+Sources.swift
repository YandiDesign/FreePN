import Foundation

// Pengelolaan sumber, node manual, dan dedup/urutan daftar node.
//
// Dipisah dari AppState.swift: properti tersimpan tetap di deklarasi utama,
// method-nya di sini.

extension AppState {
    /// Hitung ulang `keptCount` tanpa mengubah `nodes`.
    ///
    /// `resort(all:)` juga menulis ulang `nodes` (dedup + urutan), dan itu
    /// berlebihan untuk perbaikan label: yang perlu diperbarui cuma angka per
    /// sumber supaya kolom "Keterangan" dan filter dropdown tidak lagi
    /// menampilkan "0 / semua duplikat".
    func resortCountsOnly() {
        var kept: [String: Int] = [:]
        for n in nodes { kept[n.sourceID, default: 0] += 1 }
        var srcs = sources
        for i in srcs.indices { srcs[i].keptCount = kept[srcs[i].id] ?? 0 }
        sources = srcs
    }

    /// Hapus satu sumber BESERTA server-server miliknya.
    ///
    /// Node harus ikut dibuang: kalau tidak, server dari feed yang dihapus masih
    /// nangkring di daftar (dan kolom Sumber akan menampilkan id asal yang sudah
    /// tak dikenal) sampai refresh berikutnya.
    ///
    /// Angka per sumber dihitung ULANG di akhir (D90). Tanpa itu, kolom
    /// "Keterangan" dan ringkasan "N server terpakai" masih memakai angka yang
    /// ditulis refresh terakhir — termasuk angka sumber yang TADI BARU dihapus,
    /// yang tidak pernah barusan ikut dihitung. Setelah operasi ini selesai,
    /// tidak ada angka di layar yang berasal dari keadaan sebelumnya.
    public func removeSource(id: String) {
        // YANG DIHAPUS harus dihitung dulu. Versi lama memakai
        // `nodesAfterRemovingSource` — yang mengembalikan node yang TETAP
        // (`!= id`) — lalu memakainya sebagai daftar yang terhapus. Akibatnya
        // dua bug sekaligus: hasil ping, favorit, dan node terpilih ikut
        // dihapus untuk semua node yang justru masih ada; dan kalau sumber
        // yang dihapus adalah satu-satunya sumber, node-nya tidak pernah
        // hilang sama sekali karena sisa nodenya kosong.
        let removed = nodes.filter { $0.sourceID == id }
        sources.removeAll { $0.id == id }
        // Filter yang menunjuk sumber ini harus ikut dilepas. Kalau tidak,
        // tabel Server terkunci kosong selamanya sementara pilihan di dropdown
        // sudah tidak ada — filter yang tidak bisa dibatalkan dari UI.
        if sourceFilter == id { sourceFilter = nil }

        detachNodes(removed)
        // Sumber yang tersisa: `keptCount` dihitung dari `nodes` yang baru,
        // bukan dari hasil refresh terakhir. Sumber yang dihapus tidak lagi
        // punya baris dan kontribusinya hilang dari total — jadi angkanya turun
        // tepat sebesar server yang benar-benar dibuang.
        resortCountsOnly()
        persist()
    }

    /// Buang node-node yang sudah tidak punya sumber, beserta semua jejak yang
    /// menunjuk mereka: hasil ping, favorit, dan pilihan aktif.
    ///
    /// Dipakai bersama oleh hapus sumber dan ganti URL — dua-duanya berarti
    /// "isi feed lama sudah tidak berlaku". Tanpa pembersihan ping/favorit,
    /// server yang sudah tidak ada masih punya "terbukti hidup" dan masih bisa
    /// terpilih.
    func detachNodes(_ removed: [ProxyNode]) {
        guard !removed.isEmpty else { return }
        let gone = Set(removed.map { $0.id })
        nodes.removeAll { gone.contains($0.id) }
        // Buang juga hasil ping-nya supaya tidak ada sisa "terbukti hidup"
        // untuk server yang sudah tidak ada.
        for key in ping.keys where gone.contains(key) { ping.removeValue(forKey: key) }
        favorites.subtract(gone)
        serverSelection.subtract(gone)
        // Catatan menempel pada id node yang sama; menyisakan entri untuk
        // server yang sudah tidak ada hanya membuat berkas tumbuh.
        for key in gone { nodeNotes.removeValue(forKey: key) }
        if let sel = selectedNodeID, gone.contains(sel) { selectedNodeID = nil }
    }

    /// Tambah satu sumber ke daftar; kembalikan sumber yang dibuat, atau `nil`
    /// kalau URL-nya kosong atau sudah ada.
    ///
    /// D92: dipakai oleh sheet Tambah DAN oleh tawaran satu-klik di layar
    /// Sumber yang kosong. Duplikat URL ditolak — dua entri untuk feed yang
    /// sama berarti dua unduhan untuk isi identik.
    ///
    /// ID dikembalikan supaya pemanggil bisa langsung me-refresh sumber itu:
    /// user menekan "mulai dari feed ini", dan jawaban yang ia terima bukan
    /// baris berstatus "Menunggu" yang harus ditekan lagi.
    @discardableResult
    public func addSource(name: String, url: String, isStarred: Bool = false) -> VPNSubscriptionSource? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !hasSource(url: trimmedURL) else { return nil }
        let made = VPNSubscriptionSource(
            id: UUID().uuidString,
            name: trimmedName.isEmpty ? trimmedURL : trimmedName,
            url: trimmedURL, isStarred: isStarred, isCustom: true)
        sources.append(made)
        persist(onlySources: true)
        return made
    }

    /// Buat grup proxy baru yang diisi tangan.
    ///
    /// `url` sengaja KOSONG dan `isManualGroup` menyala: tidak ada yang perlu
    /// diunduh, dan refresh harus melewatinya — kalau tidak, grup yang isinya
    /// baik-baik saja akan tampil sebagai `unavailable` karena "HTTP 0".
    @discardableResult
    public func addManualGroup(name: String) -> String {
        let id = UUID().uuidString
        sources.append(VPNSubscriptionSource(
            id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            url: "", isCustom: true, status: .ok, isManualGroup: true))
        persist(onlySources: true)
        return id
    }

    /// Tambahkan node manual ke sebuah grup, setelah DIVALIDASI core.
    ///
    /// Validasi lewat `sing-box check` itu wajib, bukan tambahan biar saja:
    /// config yang ditolak core tidak hanya membuat node itu gagal — satu
    /// outbound buruk membatasi SELURUH config probe, jadi satu node yang
    /// diketik dengan salah bisa mematikan pengujian internet untuk ratusan
    /// node lain di jendela sesi yang sama (D61).
    public func addManualNode(draft: ManualNodeDraft, toGroup sourceID: String) async -> ManualAddResult {
        switch draft.build(sourceID: sourceID) {
        case .failed(let p):
            return .failed(p)
        case .ok(let node):
            return await addManualNodes([node], toGroup: sourceID)
        }
    }

    /// Tambahkan beberapa node sekaligus (tempel banyak tautan).
    ///
    /// Nodes yang satu-satunya anggota grup ini tetap ikut di-`attach` ke
    /// daftar global lewat `resort` — kalau tidak, node itu ada di
    /// `sources.json` tapi tidak pernah muncul di tabel Server.
    public func addManualNodes(_ incoming: [ProxyNode], toGroup sourceID: String) async -> ManualAddResult {
        guard !incoming.isEmpty else { return .failed([L10n.string("manual_err_unparsable")]) }
        guard let idx = sources.firstIndex(where: { $0.id == sourceID }),
              sources[idx].isManualGroup else {
            return .failed([L10n.string("manual_err_no_group")])
        }

        // Validasi BERSAMA, bukan satu per satu: `sing-box check` bersifat
        // all-or-nothing, jadi yang perlu diuji adalah node-node-nya
        // sekalian, bukan satu-satu.
        let binary = CorePaths.singBox
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            // Tanpa core tidak ada yang bisa memvalidasi. Tolak dengan jujur
            // daripada menerima apa saja yang diketik.
            return .failed([L10n.string("manual_err_no_core")])
        }
        if case .noUsableNode = InternetProbe.prepareProbeConfig(
            nodes: incoming, clashPort: 28909, mixedPort: 28108, binary: binary) {
            return .failed([L10n.string("manual_err_core_rejects")])
        }

        // Buang yang sudah ada. `resort` menghitung node per identitas, jadi
        // masukkan dua kali bukan tambahan — user mengira dapat dua server dan
        // berakhir dengan satu.
        let before = Set(nodes.map(\.id))
        var finalAdd: [ProxyNode] = []
        var seen = Set<String>()
        for n in incoming where !seen.contains(n.id) && !before.contains(n.id) {
            seen.insert(n.id); finalAdd.append(n)
        }
        guard !finalAdd.isEmpty else {
            return .failed([L10n.string("manual_err_duplicate")])
        }

        resort(all: nodes + finalAdd)
        // Angka sumber manual berasal dari node yang ada, bukan dari unduhan.
        recountManualGroup(sourceID)
        persist()
        return .added(finalAdd.count)
    }

    /// Hitung ulang angka sebuah grup manual.
    ///
    /// `lastUpdated` ikut disentuh: grup manual berubah setiap kali user
    /// menambah/menghapus, jadi "terakhir diperbarui" yang benar adalah waktu
    /// perubahan itu — bukan waktu feed fiktif yang tidak pernah diunduh.
    public func recountManualGroup(_ id: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        let owned = nodes.filter { $0.sourceID == id }
        sources[i].nodeCount = owned.count
        sources[i].keptCount = owned.count
        sources[i].unsupportedCount = 0
        sources[i].unusableCount = 0
        sources[i].status = .ok
        sources[i].lastError = nil
        sources[i].lastUpdated = Date()
    }

    /// Buang satu node manual dari grupnya.
    public func removeManualNode(id: String) {
        guard let n = nodeIndex[id] else { return }
        detachNodes([n])
        recountManualGroup(n.sourceID)
        persist()
    }

    /// Ganti isi satu node manual dengan hasil form edit.
    ///
    /// ID SENGAJA TETAP. `ProxyNode.id` adalah kunci di `ping`, di `favorites`,
    /// di `selectedNodeID`, dan di mana saja hasil probe disimpan. Kalau form
    /// edit membuat node baru, pengukuran ping lama ikut nyangkut ke node yang
    /// tidak ada lagi, favorit user hilang, dan node yang sedang tersambung
    /// kehilangan rujukan. Jadi ini replacing di tempat, bukan tambah-hapus.
    ///
    /// Ping lama DIBUANG, bukan dipertahankan: kredensial atau SNI yang berubah
    /// berarti hasil ukur yang lama diukur untuk konfigurasi yang berbeda, dan
    /// memakainya berarti menampilkan "93 ms" untuk node yang belum pernah
    /// diuji.
    public func updateManualNode(id: String, draft: ManualNodeDraft) async -> ManualAddResult {
        guard let idx = nodes.firstIndex(where: { $0.id == id }) else {
            return .failed([L10n.string("manual_err_no_group")])
        }
        // Group node TIDAK boleh pindah lewat form edit: `sourceID` ikut
        // menentukan node muncul di tabel Server dan ikut di-refresh saat grup
        // disegarkan.
        let original = nodes[idx]
        var built: ProxyNode
        switch draft.build(sourceID: original.sourceID) {
        case .failed(let p):
            return .failed(p)
        case .ok(let n):
            built = n
        }

        // ID node ini DIHITUNG dari isi node (`ProxyNode.dedupID`), jadi
        // mengganti password atau SNI otomatis mengubahnya. Itu berarti
        //urutannya yang penting: tanpa baris di bawah, `ping`, `favorites`,
        // dan `selectedNodeID` semuanya menunjuk id yang sudah tidak ada —
        // hasil ping lama nyangkut, favorit hilang, dan node yang sedang
        // tersambung kehilangan rujukan hanya karena user memperbaiki SNI.
        //
        // Jadi id ASLI dipaksakan kembali. Yang tetap dijaga: id itu tidak
        // boleh bertabrakan dengan node lain, karena dua node dengan id sama
        // membuat `first(where:)` ambigu di mana-mana.
        if nodes.contains(where: { $0.id == built.id && $0.id != id }) {
            return .failed([L10n.string("manual_err_duplicate")])
        }
        built.id = id

        let binary = CorePaths.singBox
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            return .failed([L10n.string("manual_err_no_core")])
        }
        // Validasi dengan node SEBENARNYA di dalam config, bukan node hasil
        // edit saja. Kalau hanya node hasil edit yang diuji, node lain di grup
        // yang bermasalah tetap lolos — dan `sing-box check` yang all-or-nothing
        // akan menolak SELURUH config probe, mematikan pengujian internet untuk
        // semua node lain di sesi itu (D61).
        var probeSet = nodes.filter { $0.sourceID == original.sourceID && $0.id != id }
        probeSet.append(built)
        if case .noUsableNode = InternetProbe.prepareProbeConfig(
            nodes: probeSet, clashPort: 28909, mixedPort: 28108, binary: binary) {
            return .failed([L10n.string("manual_err_core_rejects")])
        }

        nodes[idx] = built
        ping.removeValue(forKey: built.id)
        // `nodes[idx] = built` sudah memicu didSet -> `rebuildNodeIndex()`;
        // memanggilnya lagi di sini hanya mengulang kerja O(n).
        recountManualGroup(original.sourceID)
        persist()
        return .added(1)
    }

    /// Ganti nama + URL + status bintang satu sumber.
    ///
    /// ID sengaja tidak berubah: node yang sudah ada menunjuk sumber lewat
    /// `sourceID`. Kalau ID ikut berubah, semua node sumber itu langsung jadi
    /// yatim — kolom Sumber kosong dan filter sumber tidak menghasilkan apa pun
    /// sampai refresh berikutnya.
    ///
    /// `isStarred` opsional karena form edit menampilkan sakelar bintang yang
    /// sama persis dengan form tambah. Tanpa parameter ini, sakelar itu dibaca
    /// ke state tapi `renameSource` membuangnya: user menggeser sakelar,
    /// menekan Simpan, dan tidak terjadi apa-apa. Itu bentuk "tidak bisa
    /// edit" yang paling menyebalkan — form-nya ada dan kelihatan benar.
    public func renameSource(id: String, name: String, url: String, isStarred: Bool? = nil) {
        guard let idx = sources.firstIndex(where: { $0.id == id }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { sources[idx].name = trimmedName }
        if let isStarred { sources[idx].isStarred = isStarred }
        if !trimmedURL.isEmpty, sources[idx].url != trimmedURL {
            sources[idx].url = trimmedURL
            // URL berubah = isi feed yang tampil sudah tidak berlaku. Angka
            // dikosongkan dan node lama ikut dibuang, supaya tidak ada server
            // dari URL lama yang masih memakai label sumber yang baru. Setelah
            // ini sumber itu benar-benar 0 sampai refresh mengunduh feed baru
            // (D90: tidak ada lagi salinan lokal yang masih bisa ditampilkan).
            sources[idx].nodeCount = 0
            sources[idx].keptCount = 0
            sources[idx].unsupportedCount = 0
            sources[idx].unusableCount = 0
            sources[idx].status = .unknown
            sources[idx].lastError = nil
            detachNodes(nodes.filter { $0.sourceID == id })
        }
        rebuildSourceNames()
    }

    /// Murni (tanpa I/O) supaya bisa diuji: buang node milik satu sumber.
    nonisolated public static func nodesAfterRemovingSource(id: String,
                                                            from nodes: [ProxyNode]) -> [ProxyNode] {
        nodes.filter { $0.sourceID != id }
    }

    /// Gabungkan hasil fetch feed dengan snapshot node manual.
    ///
    /// Inilah penjaga akun manual saat refresh: feed yang gagal/kosong
    /// (`fetched` kosong) TIDAK boleh menghapus manual. Grup manual yang
    /// sudah dihapus user (`liveManualIDs`) tidak ikut dibangkitkan.
    ///
    /// Murni & nonisolated supaya bisa diuji tanpa jaringan.
    nonisolated public static func refreshMerge(fetched: [ProxyNode],
                                                manualSnapshot: [ProxyNode],
                                                liveManualIDs: Set<String>) -> [ProxyNode] {
        fetched + manualSnapshot.filter { liveManualIDs.contains($0.sourceID) }
    }

    func resort(all: [ProxyNode]) {        // Dedup lintas sumber. Urutan tampilan (termasuk sumber berbintang
        // paling atas) diurus `filteredNodes`, bukan di sini.
        let ded = NodeDeduper.dedup(all)
        // Hitung berapa node tiap sumber yang benar-benar tersisa. Tanpa ini
        // sumber aggregator terlihat "0" padahal 380 node terbaca — semuanya
        // duplikat sumber yang lebih besar.
        var kept: [String: Int] = [:]
        for n in ded { kept[n.sourceID, default: 0] += 1 }
        var srcs = sources
        for i in srcs.indices { srcs[i].keptCount = kept[srcs[i].id] ?? 0 }
        sources = srcs
        rebuildSourceNames()
        // `nodes` sendiri TIDAK diurutkan di sini. Urutan tampilan milik
        // `filteredNodes` (lewat `ServerSorter`), jadi perubahan filter atau
        // kolom urut tidak perlu menyalin ulang seluruh array 16.000 node.
        // Di sini hanya isi dan dedup yang menjadi urusan kita.
        nodes = ded
    }

    /// Sudah ada feed dengan URL ini di daftar? (D66)
    ///
    /// `ignoring` dipakai saat MENYIMPAN sumber yang sedang diedit, supaya
    /// sumber itu tidak dianggap duplikat dirinya sendiri.
    public func hasSource(url: String, ignoring id: String? = nil) -> Bool {
        Self.hasSource(url: url, in: sources, ignoring: id)
    }

    /// Varian murni & nonisolated supaya bisa diuji tanpa actor.
    public nonisolated static func hasSource(url: String,
                                            in sources: [VPNSubscriptionSource],
                                            ignoring id: String? = nil) -> Bool {
        let want = normalized(url)
        guard !want.isEmpty else { return false }
        return sources.contains { $0.id != id && normalized($0.url) == want }
    }

    /// Bentuk URL yang comparable: spasi dan huruf besar tidak berpengaruh,
    /// garis miring di akhir diabaikan.
    nonisolated static func normalized(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return "" }
        return t.hasSuffix("/") ? String(t.dropLast()) : t
    }
}
