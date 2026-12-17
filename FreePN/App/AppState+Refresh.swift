import Foundation

// Refresh sumber langganan, penjadwalan otomatis, dan pengayaan negara.
//
// Dipisah dari AppState.swift: properti tersimpan tetap di deklarasi utama,
// method-nya di sini.

extension AppState {
    /// Buang cache feed lama (`subcache/`) sekali saja, di luar main actor.
    ///
    /// D90: app tidak pernah menulis folder itu lagi — feed selalu dari
    /// jaringan — tapi versi lama meninggalkan 400+ berkas dari sumber yang
    /// sudah dihapus (±190 MB) dan tidak pernah membersihkannya. Menghapus
    /// 400 berkas di `@MainActor init` akan menahan frame pertama, jadi
    /// jalannya dititipkan ke `Task.detached` dengan prioritas `.utility`.
    ///
    /// URL-nya disalin di sini (actor utama) supaya worker tidak membaca
    /// `AppStorage.overrideDirectory` — `static var` yang bisa diganti test
    /// kapan saja. Kegagalan sengaja diabaikan: tanpa cache, app tetap jalan;
    /// yang hilang cuma ±190 MB yang tidak pernah terpakai lagi.
    func purgeLegacyCache() {
        let dir = AppStorage.legacyCacheDirectory
        Task.detached(priority: .utility) {
            AppStorage.purgeLegacySubscriptionCache(at: dir)
        }
    }

    /// Dipanggil sekali saat UI utama muncul: fetch otomatis bila kosong + timer berkala.
    public func startAutoRefreshIfNeeded() {
        lastRefreshHours = settings.autoRefreshHours
        scheduleAutoRefresh()
        // `nodes` masih kosong SELALU di titik ini — `loadPersistedState` baru
        // mulai dan baru selesai nanti. Tanpa await di sini, cabang "fetch
        // otomatis" selalu diambil dan berjalan melawan `builtIn()`.
        // Setelah hydration, keputusannya diulang dengan data yang benar.
        Task { [weak self] in
            guard let self else { return }
            await self.waitForHydration()
            if self.nodes.isEmpty {
                await self.refreshAll()
            } else if self.nodes.contains(where: { ($0.countryCode ?? "").isEmpty }) {
                // Naik versi: `nodes.json` yang sudah ada belum punya negara, dan
                // kolom Country akan kosong sampai user menekan Refresh sendiri.
                // Pengayaan jauh lebih murah daripada refresh — tanpa satu pun
                // unduhan feed — jadi jalankan saja diam-diam saat app dibuka.
                await self.enrichCountries()
            }
        }
    }

    public func scheduleAutoRefresh() {
        refreshTimer?.invalidate(); refreshTimer = nil
        let h = settings.autoRefreshHours
        guard h > 0 else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(h) * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refreshAll() }
        }
    }

    /// Batalkan refresh yang sedang berjalan.
    public func cancelRefresh() {
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshProgress = nil
        isRefreshing = false
    }

    public func refreshAll() async {
        // WAJIB: tanpa ini, snapshot `sources` bisa diambil dari daftar
        // placeholder yang belum selesai dimuat dari disk (D66).
        await waitForHydration()
        // D92: tanpa sumber aktif, tidak ada yang bisa diunduh. Refresh kosong
        // hanya menjalankan satu putaran penuh `resort` + `enrichCountries`
        // atas nol node — dan di layar itu terbaca sebagai "sedang bekerja"
        // padahal tidak ada yang terjadi.
        guard sources.contains(where: { $0.isEnabled }) else { return }
        // Jangan tumpuk dua refresh bersamaan (mis. auto + manual).
        if isRefreshing { return }
        isRefreshing = true
        refreshGeneration += 1
        let generation = refreshGeneration
        let work = Task { [weak self] in guard let self else { return }; await self.performRefreshAll() }
        refreshTask = work
        await work.value
        // Hanya pemilik generasi terakhir yang boleh membersihkan keadaan.
        guard generation == refreshGeneration else { return }
        refreshTask = nil
        refreshProgress = nil
        isRefreshing = false
        persist()
    }

    func performRefreshAll() async {
        // Mulai dari kosong agar hasil lama yang basi tidak menumpuk;
        // tiap sumber yang selesai langsung digabung + tampil.
        var all: [ProxyNode] = []
        let svc = self.service
        let snap = sources
        // Node MANUAL wajib selamat dari refresh. Grup manual dilewati
        // fetch (D93, url-nya kosong) TAPI `resort(all:)` di bawah mengganti
        // SELURUH `nodes` dengan `all` — jadi tanpa snapshot ini, setiap
        // refresh MENGHAPUS akun manual user dari daftar DAN dari disk
        // (persist menyimpan `nodes`). Kasus nyata: 13 akun grup "Spesial"
        // hilang total (nodes.json + .bak kosong) setelah tambah sumber
        // online yang fetch-nya gagal.
        let manualSnapshot = nodes.filter { n in
            snap.contains { $0.id == n.sourceID && $0.isManualGroup }
        }
        await withTaskGroup(of: (String, SubscriptionService.FetchOutcome?, String?).self) { group in
            // Yang dikembalikan ke loop adalah ID sumber, BUKAN indeks.
            // Sebelumnya `idx` dipakai untuk menulis `srcs[idx]` ke daftar yang
            // dibaca ULANG (`self.sources`) di dalam loop: kalau daftar itu
            // berubah selama await (sumber ditambah/diubah), angka/status
            // ditulis ke sumber yang SALAH, dan node tetap memakai ID basi.
            // Dicari by ID: kalau sumbernya hilang saat itu, hasil dibuang —
            // lebih baik daripada mengaitkan node ke sumber lain.
            // D93: grup manual dilewati. `url`-nya kosong, jadi `fetchOne`
            // akan mencoba lalu gagal dan menandainya `unavailable` — kontennya
            // baik-baik saja, cuma memang tidak ada yang perlu diunduh.
            for s in snap where s.isEnabled && !s.isManualGroup {
                group.addTask {
                    if Task.isCancelled { return (s.id, nil, "Cancelled") }
                    let r = await svc.fetchOne(s)
                    return (s.id, r.0, r.1)
                }
            }
            for await (sid, out, err) in group {
                if Task.isCancelled { group.cancelAll(); break }
                var srcs = self.sources
                guard let i = srcs.firstIndex(where: { $0.id == sid }) else { continue }
                if let out = out {
                    srcs[i].nodeCount = out.nodes.count
                    srcs[i].lastUpdated = out.fetchedAt
                    srcs[i].status = .ok
                    // "N tidak didukung" BUKAN kegagalan — jangan lagi dipakarkan
                    // ke lastError (UI menampilkannya merah seperti error).
                    srcs[i].unsupportedCount = out.unsupported
                    srcs[i].unusableCount = out.unusable
                    // Sukses = hasil dari jaringan, apa pun hasilnya. Tidak ada
                    // lagi jalur "dilayani dari salinan lokal", jadi tidak ada
                    // alasan menuliskan apa pun ke `lastError` (D90).
                    srcs[i].lastError = nil
                    all += out.nodes
                } else if err != "Cancelled" {
                    srcs[i].status = .unavailable
                    srcs[i].lastError = err
                }
                self.sources = srcs
                // Manual ikut di tiap putaran (bukan cuma di akhir) supaya
                // daftar tidak berkedip kehilangan akun manual selama fetch
                // berjalan. Hanya grup yang MASIH ADA yang dipertahankan —
                // user bisa menghapus grup manual di tengah refresh, dan
                // yang dihapus tidak boleh hidup lagi dari snapshot.
                let liveManualIDs = Set(self.sources.filter { $0.isManualGroup }.map(\.id))
                resort(all: Self.refreshMerge(fetched: all,
                                              manualSnapshot: manualSnapshot,
                                              liveManualIDs: liveManualIDs))
            }
        }
        // D91: `isRefreshing` sudah diturunkan oleh `refreshAll` SEBELUM
        // `enrichCountries` dipanggil. Sebelumnya `defer` di dalam fungsi ini
        // baru berjalan setelah enrichment selesai, jadi spinner tetap
        // berputar selama pekerjaan yang sama sekali bukan refresh.
        await enrichCountries()
    }

    /// Pengayaan negara untuk node yang countryCode-nya masih kosong.
    ///
    /// Parser sudah melakukan lookup sinkron (nama node lalu GeoIP atas IP
    /// literal), tapi ada dua kelompok yang tetap tertinggal:
    ///
    /// 1. **Host IP literal milik pengguna yang sudah ada.** `nodes.json`
    ///    versi lama terisi penuh node tanpa negara; menunggu refresh
    ///    pertama_artinya upgradeVisible kosong_country selama berhari-hari.
    ///    Jalur ini gratis — binary search, tanpa jaringan.
    /// 2. **Host domain** (~30% node). Satu-satunya jalan mendapatkan lokasi
    ///    yang jujur adalah resolve DNS lalu GeoIP atas IP hasilnya. Tetap
    ///    lokal: query ke resolver sistem, tidak ada API pihak ketiga, dan
    ///    tidak pernah mengirim IP tunnel user ke mana pun.
    ///
    /// Hasil disimpan ke `countryCode` (dan ke cache koordinat supaya pin
    /// peta ikut tepat) lalu dipersistensi — jadi hanya dibayar sekali.
    ///
    /// `budget` membatasi durasi: satu refresh tidak boleh menggantung. Sisa
    /// host yang belum sempat diselesaikan tidak hilang — refresh berikutnya
    /// melanjutkan dari situ karena hasil sebelumnya sudah tersimpan.
    public func enrichCountries(limit: Int = 1_500, budget: TimeInterval = 45) async {
        guard !isEnrichingCountries else { return }
        isEnrichingCountries = true
        defer { isEnrichingCountries = false }
        let deadline = Date().addingTimeInterval(budget)
        var changedAny = false

        // Putaran 1 — host IP literal: binary search murni, tanpa jaringan.
        //
        // Sekali jalan atas semua node, tanpa `limit` dan tanpa perulangan.
        // Batas tidak berguna di sini: kerja ini gratis (~22 langkah per
        // lookup di atas mmap), dan MORE yang penting — memakai `limit`
        // dengan target yang "belum bisa di-resolve" akan membuat host
        // tersebut memenuhi kuota selamanya, sedangkan host yang sebenarnya
        // punya negara di urutan berikutnya tidak pernah ikut diperiksa.
        if Self.applyLiteralCountries(to: &nodes) { changedAny = true }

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
            // terimpan, sisanya dilanjutkan refresh berikutnya.
            if cursor < hosts.count { break }
        }
        if changedAny { persist() }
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
    func applyResolved(_ resolved: [String: String]) -> Bool {
        guard !resolved.isEmpty else { return false }
        var changed = false
        for i in nodes.indices {
            if let cc = resolved[nodes[i].host.lowercased()], nodes[i].countryCode != cc {
                nodes[i].countryCode = cc
                changed = true
            }
        }
        // Tidak perlu `nodes = nodes` di sini: menulis elemen lewat subscript
        // SUDAH memicu didSet pada array property, jadi baris itu hanya
        // menggandakan invalidasi seluruh cache turunan.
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

    /// Refresh satu sumber saja (tombol retry per baris di SourcesView).
    public func refreshSource(id: String) async {
        // Sama seperti `refreshAll`: `sources` harus sudah dari disk, bukan
        // `builtIn()` (D66).
        await waitForHydration()
        guard let idx = sources.firstIndex(where: { $0.id == id }) else { return }
        if isRefreshing { return }
        isRefreshing = true
        refreshGeneration += 1
        let generation = refreshGeneration
        let work = Task { [weak self] in guard let self else { return }; await self.performRefreshSource(id: id, idx: idx) }
        refreshTask = work
        await work.value
        guard generation == refreshGeneration else { return }
        refreshTask = nil
        refreshProgress = nil
        isRefreshing = false
        persist()
    }

    func performRefreshSource(id: String, idx: Int) async {
        let src = sources[idx]
        if src.isManualGroup {
            // D93: tidak ada yang bisa diunduh. Yang perlu dihitung ulang cuma
            // angkanya — kalau node-nya dihapus dari tempat lain (mis. kolom
            // Sumber di tabel Server), angka di baris ini harus ikut benar.
            recountManualGroup(id)
            refreshProgress = nil
            isRefreshing = false
            refreshTask = nil
            persist()
            return
        }
        let (out, err) = await service.fetchOne(src) { [weak self] p in
            guard let self else { return }
            self.refreshProgress = L10n.formatted("refresh_progress", p.attempt, p.total)
        }
        guard !Task.isCancelled else { return }
        // `idx` bisa basi selama await (sumber dihapus/diubah). Cari ulang by ID
        // supaya angka tidak ditulis ke sumber yang salah.
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        if let out = out {
            sources[i].nodeCount = out.nodes.count
            sources[i].lastUpdated = out.fetchedAt
            sources[i].status = .ok
            sources[i].unsupportedCount = out.unsupported
            sources[i].unusableCount = out.unusable
            sources[i].lastError = nil
            var rest = nodes.filter { $0.sourceID != id }
            rest += out.nodes
            resort(all: rest)
        } else if err != "Cancelled" {
            sources[i].status = .unavailable
            sources[i].lastError = err
        }
        await enrichCountries()
    }
}
