import Foundation

// Ping: satu pengukuran per node (akses internet sungguhan lewat core),
// log hasil, dan orkestrasi Ping All.
//
// Dipisah dari AppState.swift yang makin panjang: properti tersimpan tetap
// di deklarasi utama (Swift tidak mengizinkan stored property di extension),
// sedangkan method-nya di sini.

extension AppState {
    /// Ping satu node. Menghormati Setting "Ping cepat": kalau aktif, hanya
    /// memastikan server merespons; kalau tidak, cek internet sungguhan.
    ///
    /// Satu-satunya alasan kedua jalur ini hidup berdampingan: keduanya menulis
    /// ke map `ping` yang sama dan dipakai UI yang sama, jadi tidak ada state
    /// ketiga yang harus disinkronkan.
    public func pingOne(_ node: ProxyNode) async {
        if settings.fastPing {
            apply(await fastPingOne(node), for: node.id)
        } else {
            apply(await probe.verifyOne(node, testURL: currentPingTargetURL),
                  for: node.id)
        }
        // Verdict satu node juga disimpan: kalau tidak, tombol Ping per baris
        // hilang setelah restart sementara Ping All tetap tersimpan.
        persist(onlyPing: true)
    }

    /// URL uji yang sedang dipakai — D93. Satu tempat, supaya ping per baris
    /// dan Ping All tidak pernah menguji host yang berbeda dalam satu sesi.
    public var currentPingTargetURL: String {
        settings.pingTarget.resolvedURL(custom: settings.pingTargetCustomURL)
    }

    /// Host yang sedang diuji, untuk ditampilkan di log.
    public var currentPingTargetHost: String {
        settings.pingTarget.displayHost(custom: settings.pingTargetCustomURL)
    }

    /// Ping satu node lewat jalur cepat. Terpisah agar `pingOne` di atas tetap
    /// terbaca sebagai daftar pilihan, bukan dua implementasi yang saling
    /// menimpa.
    func fastPingOne(_ node: ProxyNode) async -> ServerPingOutcome {
        let outcome = await ServerPinger.ping(node)
        // `pingNotice` dipakai untuk memberi tahu hal yang JADI terjadi pada
        // ping berjalan (mis. dibatalkan halfway), bukan untuk status biasa —
        // jadi verdict per node tidak pernah menyentuhnya.
        return outcome
    }

    /// Terapkan verdict probe ke satu node.
    ///
    /// Entry dibuat kalau belum ada: inilah satu-satunya jalur penulisan
    /// verdict sejak tahap TCP dihapus (D50), jadi node yang belum pernah diuji
    /// pun harus bisa menerima hasilnya.
    ///
    /// Sengaja method terpisah: closure yang dipanggil dari konteks async tak
    /// boleh memegang akses `inout` ke properti @MainActor secara langsung.
    func apply(_ verdict: ProbeVerdict, for id: String) {
        let base = ping[id] ?? PingResult(nodeID: id)
        ping[id] = base.applying(verdict)
        logPingVerdict(verdict, for: id, kind: .internet)
    }

    /// Terapkan hasil ping cepat (lihat `ServerPinger`).
    func apply(_ outcome: ServerPingOutcome, for id: String) {
        let base = ping[id] ?? PingResult(nodeID: id)
        ping[id] = base.applying(outcome)
        // Ping cepat punya bentuk verdict-nya sendiri; diterjemahkan ke yang
        // sama supaya log punya satu format, bukan dua.
        let v: ProbeVerdict
        var approximate = false
        switch outcome {
        case .replied(let ms):       v = .ok(ms)
        case .aliveUpperBound(let ms):
            // Angka ini BATAS ATAS deadline UDP, bukan RTT. Menulisnya
            // sebagai angka polos (dulu `.ok(0)`) membuat log berkata
            // "0 ms" untuk node yang justru belum terbukti apa-apa.
            v = .ok(ms); approximate = true
        case .dead:                  v = .failed(.unreachable)
        }
        logPingVerdict(v, for: id, kind: .fast, approximate: approximate)
    }

    /// Tulis satu baris log untuk sebuah node, dan perbarui penghitung putaran.
    ///
    /// `.skipped` TIDAK ditulis sebagai baris: itu bukan hasil, itu "tidak
    /// sempat diuji" — bisa berarti core tumbang, bisa berarti node sedang di
    /// luar jendela sesi, dan bisa ribuan baris sekali puts. Yang dicatat
    /// hanyalah jumlahnya di ringkasan, karena itu yang menjawab "kenapa
    /// tidak semua ikut diuji".
    func logPingVerdict(_ verdict: ProbeVerdict, for id: String,
                                kind: PingLogEntry.Kind, approximate: Bool = false) {
        if case .skipped = verdict {
            currentRunSkipped += 1
            return
        }
        // Pakai `nodeIndex`, bukan `nodes.first`: Apply dipanggil sekali per
        // node, dan pemindaian linear atas 20.000 node di setiap panggilan
        // berarti 400 juta perbandingan untuk satu putaran.
        let n = nodeIndex[id]
        var ms: Int? = nil
        if case .ok(let x) = verdict { ms = x }
        let entry = PingLogEntry(
            kind: kind, nodeID: id,
            nodeName: n?.name ?? id,
            proto: n?.proto.rawValue ?? "", host: n?.host ?? "",
            targetHost: currentPingTargetHost,
            ms: ms, verdict: verdict, approximate: approximate)
        logPing(entry)
        if entry.ok {
            currentRunAlive += 1
        } else if let why = entry.failure {
            currentRunFailures[why, default: 0] += 1
        }
    }

    /// Ping semua server SEKALI: tiap node diuji akses internet sungguhan
    /// (request `generate_204` menembak core sing-box, lewat node tersebut)
    /// dan angkanya langsung tampil.
    ///
    /// D50 — sebelumnya ada dua tahap: sweep TCP untuk melihat port hidup,
    /// baru tahap internet hanya untuk node yang lolos. Tahap pertama tidak
    /// pernah dipakai untuk memutuskan apa pun, hanya mempersempit siapa yang
    /// perlu diuji tahap kedua — jadi tiap node diproses dua kali dan satu
    /// putaran penuh kerja dibuang. Sekarang hanya ada pengukuran yang memang
    /// dipakai: satu core, satu request, satu verdict.
    ///
    /// Konkurensi mengikuti jatah Performance (`cpu.computeLimit`) yang AIMD
    /// sesuaikan dengan beban CPU nyata selama pengujian berjalan.
    public func pingAll() async {
        // Klik lagi saat sedang jalan = batalkan (tombol Cancel juga pakai ini).
        guard !pingProgress.isRunning else {
            cancelPingAll()
            return
        }
        // PENTING: sasaran Ping All = PERSIS yang tampil di tabel, KECUALI filter
        // "Sembunyikan yang mati". Kalau filter tipe/sumber/cari aktif, hanya
        // itu yang diuji — bukan seluruh daftar. Fallback ke `nodes` dulu ada
        // di sini dan itu salah: filter yang tidak kecocokannya akan memicu
        // ping ke ribuan server.
        let targets = ServerCatalog.pingTargets(nodes: nodes, search: searchText,
                                       proto: protoFilter, source: activeSourceFilter)
        guard !targets.isEmpty else {
            pingNotice = L10n.string("ping_no_target")
            return
        }
        pingNotice = nil

        // D93: satu putaran = satu log baru dan satu ringkasan. Log lama
        // dibuang di sini, bukan diam-diam menumpuk — membandingkan dua
        // putaran dengan konfigurasi berbeda (mis. target ping yang baru
        // diganti) hanya menghasilkan kesimpulan yang salah.
        clearPingLog()
        currentRunAlive = 0
        currentRunFailures = [:]
        currentRunSkipped = 0
        pingSummary = PingRunSummary(startedAt: Date(),
                                    targetHost: currentPingTargetHost,
                                    mode: settings.pingTarget)
        logPingSession(L10n.formatted("ping_log_run_start", currentPingTargetHost))

        // Tanpa `hideDeadNodes`, semua yang tampil memang sudah ikut teruji,
        // jadi flag "cakupan tersaring" hanya boleh menyala kalau ada filter
        // lain yang benar-benar mempersempit sasaran.
        pingProgress = PingProgress(isRunning: true, total: targets.count)
        pingScopeFiltered = targets.count < (settings.hideDeadNodes ? nodes.count : targets.count)
        // Governor tetap dijalankan di kedua mode: AIMD-nya bereaksi pada beban
        // CPU nyata, dan handshake thousands-of-sockets memang bisa membuat
        // mesin panas walau tidak ada kriptografi. Menjalankannya hanya di satu
        // mode akan membuat Setting Performance berperilaku berbeda tergantung
        // mode ping — persis kejutan yang tidak diinginkan user.
        let fast = settings.fastPing
        pingFastCancelled = false
        defer {
            cpu.stop()
            probe.endSession()
            pingProgress = PingProgress()
            pingScopeFiltered = false
        }

        cpu.start()
        // PERFORMANCE: tiap hasil ping DULUNYA langsung menulis ke @Published
        // (ping + pingProgress) -> satu invalidasi penuh UI + satu re-sort
        // 16.000 node PER NODE. Dengan 16.000 node ini = 16.000 render, itulah
        // "app lemot + sering loading" saat Ping All. Sekarang hasil ditampung
        // dan di-flush berkala (0.5 dtk) — UI tetap terasa live, render 99%
        // lebih sedikit.
        var batched: [String: ProbeVerdict] = [:]
        var batchedFast: [String: ServerPingOutcome] = [:]
        var done = 0
        var online = 0
        var lastFlush = Date()
        // Dua jalur, satu loop flush: menulis ulang flush di dua tempat berarti
        // perubahan throttle nanti hanya berlaku ke salah satunya.
        func flush(force: Bool) {
            guard !batched.isEmpty || !batchedFast.isEmpty else { return }
            let elapsed = Date().timeIntervalSince(lastFlush)
            guard force || elapsed >= 0.5 else { return }
            for (id, verdict) in batched { apply(verdict, for: id) }
            for (id, outcome) in batchedFast { apply(outcome, for: id) }
            batched.removeAll()
            batchedFast.removeAll()
            pingProgress.done = done
            pingProgress.online = online
            lastFlush = Date()
        }

        if fast {
            await pingAllFast(targets, concurrency: max(1, cpu.computeLimit)) { [weak self] id, outcome in
                guard self != nil else { return }
                batchedFast[id] = outcome
                done += 1
                if case .dead = outcome { /* tidak dihitung online */ }
                else { online += 1 }
                flush(force: false)
            }
            finalizePingSummary(tested: done, rejectedByCore: 0)
        } else {
            // D91 — plafon waktu. Cek internet sungguhan TIDAK bisa
            // menyelesaikan 20.000+ node: 37 sesi core, tiap sesi menjalankan
            // timeout penuh pada ratusan node yang sebagian besar mati. Versi
            // lama membiarkan itu berjalan tanpa henti, dan karena pengurutan
            // baru terjadi di akhir, tabel Server menampilkan "—" untuk
            // semua orang sepanjang acetone jam — persis gejala "ping tidak
            // muncul dan lama".
            //
            // Sekarang: berhenti bersih setelah `pingInternetBudget`, sisa
            // node tetap "belum teruji" (bukan mati), dan hasilnya diurutkan
            // serta disimpan BERKALA supaya angka yang sudah didapat langsung
            // terlihat di tabel.
            let deadline = Date().addingTimeInterval(AppConstants.pingInternetBudget)
            var lastSort = Date()
            func resortIfDue() {
                guard settings.autoSortAfterPing else { return }
                guard Date().timeIntervalSince(lastSort) >= 2 else { return }
                lastSort = Date()
                sortByMeasuredLatency()
            }
            await probe.verify(nodes: targets, testURL: currentPingTargetURL,
                               concurrency: max(1, cpu.computeLimit),
                               deadline: deadline,
                               limitProvider: { [weak self] in
                self?.cpu.refreshIfNeeded()
                return max(1, self?.cpu.computeLimit ?? 2)
            }) { [weak self] id, verdict in
                guard self != nil else { return }
                batched[id] = verdict
                done += 1
                if case .ok = verdict { online += 1 }
                flush(force: false)
                resortIfDue()
            }
            flush(force: true)
            if Date() >= deadline && done < targets.count {
                pingNotice = L10n.formatted("ping_budget_hit", done, targets.count)
                logPingSession(L10n.formatted("ping_log_budget_hit", done, targets.count))
            }
            finalizePingSummary(tested: done, rejectedByCore: probe.lastRejectedCount)
        }
        flush(force: true)

        if settings.autoSortAfterPing {
            sortByMeasuredLatency()
            persist()
        } else {
            persist(onlyPing: true)
        }
    }

    /// Letakkan node yang sudah terukur di depan, yang belum teruji di
    /// belakang.
    ///
    /// D91: dipakai BERKALA selama Ping All berjalan, bukan cuma di akhir.
    /// Kalau pengurutan hanya terjadi setelah semua selesai, user melihat
    /// tabel penuh "—" selama berjam-jam dan tidak punya cara memastikan
    /// pengujiannya sedang bekerja.
    /// Tutup ringkasan putaran yang sedang berjalan (D93).
    func finalizePingSummary(tested: Int, rejectedByCore: Int) {
        let notTested = max(0, pingProgress.total - tested)
        pingSummary = PingRunSummary(
            startedAt: pingSummary?.startedAt ?? Date(),
            targetHost: currentPingTargetHost,
            mode: settings.pingTarget,
            tested: tested,
            alive: currentRunAlive,
            rejectedByCore: rejectedByCore,
            notTested: notTested,
            stoppedByBudget: notTested > 0,
            byFailure: currentRunFailures)
        if tested > 0 {
            logPingSession(L10n.formatted("ping_log_run_done", currentRunAlive, tested,
                                          currentPingTargetHost))
        }
    }

    func sortByMeasuredLatency() {
        let ping = self.ping
        // `enumerated()` sebagai pengikat: tanpa itu pengurutan tidak stabil
        // dan daftar akan berlonjak tiap 2 detik.
        let ordered = nodes.enumerated().sorted { a, b in
            let la = ping[a.element.id]?.bestMs ?? Int.max
            let lb = ping[b.element.id]?.bestMs ?? Int.max
            return la == lb ? a.offset < b.offset : la < lb
        }.map(\.element)
        // Hanya tulis kalau urutannya benar-benar berubah: `nodes` punya
        // `didSet` yang membangun ulang index dan membuang semua cache turunan,
        // jadi menulis tanpa perubahan berarti menggambar ulang seluruh UI.
        if ordered.map(\.id) != nodes.map(\.id) { nodes = ordered }
    }

    /// Jalur cepat untuk Ping All: TCP/UDP langsung per node, tanpa core.
    ///
    /// Konkurensi mengikuti governor yang SAMA dengan mode internet, jadi
    /// Setting Performance berlaku di kedua mode dan user tidak perlu belajar
    /// jatah baru. Bedanya hanya di mechanical: probe ini tidak menghasilkan
    /// session core, jadi tidak ada `beginSession`/`endSession` per potongan.
    func pingAllFast(_ targets: [ProxyNode], concurrency: Int,
                             onResult: @escaping @MainActor (String, ServerPingOutcome) -> Void) async {
        guard !targets.isEmpty else { return }
        var next = 0
        var window = max(1, concurrency)
        var inflight = 0
        await withTaskGroup(of: Void.self) { group in
            func submit(_ node: ProxyNode) {
                group.addTask {
                    let outcome = await ServerPinger.ping(node)
                    await MainActor.run { onResult(node.id, outcome) }
                }
                inflight += 1
            }
            while next < min(window, targets.count) { submit(targets[next]); next += 1 }
            while inflight > 0 {
                await group.next()
                inflight -= 1
                if pingFastCancelled { break }
                cpu.refreshIfNeeded()
                window = max(1, cpu.computeLimit)
                while !pingFastCancelled, inflight < window, next < targets.count {
                    submit(targets[next]); next += 1
                }
            }
            group.cancelAll()
        }
    }

    /// Uji sekumpulan node (aksi massal dari tabel Server).
    ///
    /// Jalur yang sama dengan `pingOne`/`pingAll`: mode ping cepat memakai
    /// handshake langsung, mode bawaan memakai probe internet sesi.
    public func pingNodes(ids: Set<String>) async {
        let targets = nodes.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        if settings.fastPing {
            for t in targets { apply(await ServerPinger.ping(t), for: t.id) }
        } else {
            await probe.verify(nodes: targets, testURL: currentPingTargetURL,
                               concurrency: max(1, cpu.computeLimit)) { [weak self] id, verdict in
                self?.apply(verdict, for: id)
            }
        }
        persist(onlyPing: true)
    }

    public func cancelPingAll() {
        // Menyentuh dua jalur: `InternetProbe` punya sesinya sendiri (dan
        // `cancel()` saat tidak ada sesi aktif adalah no-op), sedangkan jalur
        // cepat tidak pernah menyentuh probe sama sekali.
        pingFastCancelled = true
        probe.cancel()
    }
}
