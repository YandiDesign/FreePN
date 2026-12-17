import XCTest
import Darwin
@testable import FreePNApp

/// Settings.json yang sudah ada milik user TIDAK boleh reset atau gagal decode
/// kalau ada key baru yang belum ada di file lamanya.
final class AppSettingsTests: XCTestCase {
    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    /// Regresi upgrade: settings lama (tanpa `uiScalePercent`) tetap utuh
    /// nilainya, skala kembali ke 100% — bukan gagal load / reset semua.
    func testLegacyJSONWithoutUIScaleDecodes() throws {
        let s = try decode("""
        {"language":"id","launchAtLogin":true,"autoRefreshHours":3,"pingConcurrency":64,
         "autoReconnect":false,"showPublicIP":true,"autoSortAfterPing":false,"hideDeadNodes":true}
        """)
        XCTAssertEqual(s.uiScalePercent, 100, "settings lama harus dapat skala default")
        XCTAssertEqual(s.language, .id)
        XCTAssertEqual(s.autoRefreshHours, 3)
        // `pingConcurrency` dihapus di D45 — key lama di settings.json HARUS
        // diabaikan diam-diam, bukan bikin seluruh pengaturan gagal load.
        XCTAssertEqual(s.autoRefreshHours, 3)
        XCTAssertFalse(s.autoReconnect)
        XCTAssertTrue(s.launchAtLogin)
        XCTAssertTrue(s.hideDeadNodes)
    }

    /// Regresi upgrade untuk D52: settings lama tidak punya `showNodePort`.
    /// Kalau pakai `decode` biasa, seluruh settings user akan gagal load dan
    /// kembali ke default — termasuk toggle privasi yang sudah dikonfigurasi.
    func testLegacyJSONWithoutShowNodePortDecodes() throws {
        let s = try decode("""
        {"language":"id","autoReconnect":false,"showPublicIP":true,"hideDeadNodes":true}
        """)
        XCTAssertTrue(s.showNodePort, "file lama harus dapat default (port tampil)")
        XCTAssertTrue(s.showPublicIP, "setting lain tidak boleh ikut ter-reset")
        XCTAssertFalse(s.autoReconnect)
    }

    /// Toggle harus benar-benar bertahan: encode → decode tidak boleh
    /// membalikkan nilainya.
    func testShowNodePortRoundTrips() throws {
        var s = AppSettings()
        s.showNodePort = false
        let data = try JSONEncoder().encode(s)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: data).showNodePort)
        s.showNodePort = true
        let data2 = try JSONEncoder().encode(s)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: data2).showNodePort)
    }

    /// Regresi upgrade saat mode ping cepat masuk: `settings.json` milik user
    /// yang sudah ada tidak punya key `fastPing`. Kalau `decode` biasa, seluruh
    /// pengaturan kembali ke default.
    func testLegacyJSONWithoutFastPingDecodes() throws {
        let s = try decode("""
        {"language":"id","autoReconnect":false,"showPublicIP":true,"hideDeadNodes":true,
         "showNodePort":false}
        """)
        XCTAssertFalse(s.fastPing, "file lama harus dapat default (cek internet, bukan ping cepat)")
        XCTAssertFalse(s.showNodePort, "setting lain tidak boleh ikut ter-reset")
        XCTAssertTrue(s.hideDeadNodes)
    }

    func testFastPingRoundTrips() throws {
        for v in [true, false] {
            var s = AppSettings()
            s.fastPing = v
            let data = try JSONEncoder().encode(s)
            XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: data).fastPing, v)
        }
    }

    /// Default app WAJIB cek internet, bukan ping cepat.
    ///
    /// Ini yang menjaga D27 tetap berlaku secara default: node dengan
    /// kredensial salah tetap saja lolos ping cepat, dan hanya cek internet
    /// yang bisa menangkapnya. Mengubah default diam-diam akan mengembalikan
    /// bug "connect sukses tapi tidak bisa memakai apa pun" tanpa user pernah
    /// menyalakan fitur apa pun.
    func testFastPingDefaultsToInternetCheck() {
        XCTAssertFalse(AppSettings().fastPing)
    }

    func testUIScaleRoundTrips() throws {        for pct in [100, 110, 120, 130, 140, 150] {
            var s = AppSettings()
            s.uiScalePercent = pct
            let data = try JSONEncoder().encode(s)
            XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: data).uiScalePercent, pct)
        }
    }

    /// Nilai aneh (file rusak / versi app lain) tidak boleh membuat seluruh
    /// settings gagal terbaca, dan skala tetap dibatasi 100…150 langkah 10.
    func testInvalidUIScaleFallsBackAndClamps() throws {
        XCTAssertEqual(try decode("{\"uiScalePercent\":\"gigantic\"}").uiScalePercent, 100)
        XCTAssertEqual(try decode("{\"uiScalePercent\":9999}").uiScalePercent, 150)
        XCTAssertEqual(try decode("{\"uiScalePercent\":10}").uiScalePercent, 100)
        XCTAssertEqual(try decode("{\"uiScalePercent\":117}").uiScalePercent, 120,
                       "harus dibulatkan ke langkah 10")
    }

    /// Skala harus benar-benar mengalikan ukuran teks: 150% = 1.5×, 100% = 1×.
    func testScaleFactorMath() {
        XCTAssertEqual(AppUIScale.factor(100), 1.0, accuracy: 0.001)
        XCTAssertEqual(AppUIScale.factor(110), 1.1, accuracy: 0.001)
        XCTAssertEqual(AppUIScale.factor(150), 1.5, accuracy: 0.001)
        XCTAssertEqual(AppUIScale.clamp(999), 150)
        XCTAssertEqual(AppUIScale.clamp(0), 100)
    }

    /// `Theme.font` mengikuti skala global — inilah yang membuat SELURUH UI
    /// membesar, karena semua text style melewati fungsi ini.
    ///
    /// Diuji sebagai RASIO (150% harus jadi 1.5 kali), bukan angka absolut:
    /// ukuran dasar berasal dari setelan teks Apple, bisa berbeda antar mesin.
    func testThemeFontScalesWithUIScale() {
        defer { Theme.uiScale = 1.0 }
        Theme.uiScale = 1.0
        _ = Theme.pointSize(.body)   // pemanasan NSFont.preferredFont
        let bodyNormal = Theme.pointSize(.body)
        let captionNormal = Theme.pointSize(.caption)
        XCTAssertGreaterThan(bodyNormal, 0)

        Theme.uiScale = 1.5
        XCTAssertEqual(Theme.pointSize(.body) / bodyNormal, 1.5, accuracy: 0.01,
                       "skala 150% harus jadi 1.5× ukuran teks")
        XCTAssertEqual(Theme.pointSize(.caption) / captionNormal, 1.5, accuracy: 0.01)

        Theme.uiScale = 1.1
        XCTAssertEqual(Theme.pointSize(.body) / bodyNormal, 1.1, accuracy: 0.01,
                       "skala 110% harus jadi 1.1×")
    }

    /// D123: sakelar ikut skala teks TAPI dibatasi 1.1×. D122 sempat memakai
    /// uiScale penuh sehingga pada 140% sakelar jadi 58,8×33,6 dan mendominasi
    /// baris tabel Sumber.
    func testMintToggleScaleIsCapped() {
        XCTAssertEqual(MintToggle.scale(1.0), 1.0, accuracy: 0.001)
        XCTAssertEqual(MintToggle.scale(1.1), 1.1, accuracy: 0.001)
        XCTAssertEqual(MintToggle.scale(1.4), 1.1, accuracy: 0.001,
                       "140% tidak boleh membuat sakelar 1.4×")
        XCTAssertEqual(MintToggle.scale(1.5), 1.1, accuracy: 0.001)
        // 42×24 × 1.1 = 46,2×26,4 (bukan 58,8×33,6 pada 140%).
        XCTAssertEqual(42 * MintToggle.scale(1.4), 46.2, accuracy: 0.01)
    }
}

/// Legacy `settings.json` yang masih menyimpan key knob ping yang sudah dihapus
/// harus tetap bisa dibaca tanpa error dan tanpa efek samping.
final class LegacySettingsPingTests: XCTestCase {
    /// D45 menghapus `pingConcurrency`, D48 menghapus "Node per batch",
    /// D50 menghapus seluruh jalur TCP. Key yang tidak dikenal diabaikan
    /// JSONDecoder — settings lama user tidak boleh gagal load karena itu.
    func testLegacyPingKeysAreIgnoredNotFatal() throws {
        let json = """
        {"pingBatchSize":500,"pingConcurrency":64,"cpuSharePercent":100,
         "adaptiveConcurrency":true,"hideDeadNodes":true}
        """
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.cpuSharePercent, 100, "key lain tak boleh ikut hilang")
        XCTAssertTrue(s.adaptiveConcurrency)
        XCTAssertTrue(s.hideDeadNodes)
    }
}

/// D50 — konkurensi Ping All kini 100% milik governor, dan hanya ada SATU
/// jatah: slot uji internet. Inilah yang membuat Settings "Performance" benar-
/// benar authoritative, karena tidak ada lagi pemotong di tempat lain.
final class PingConcurrencyOwnershipTests: XCTestCase {

    /// 6 core @100% = 6 × 4 × 2 = 48 slot uji.
    func testComputeBudgetComesOnlyFromGovernor() {
        for share in [25, 50, 75, 100] {
            XCTAssertGreaterThan(CPUGovernor.computeLimit(cores: 6, share: Double(share) / 100.0),
                                 CPUGovernor.minCompute)
        }
        XCTAssertEqual(CPUGovernor.computeLimit(cores: 6, share: 1.0), 48)
    }

    /// Jaring pengaman FD: kalau `raiseFileDescriptorLimit()` gagal (environment
    /// yang mengunci hard limit), governor harus tetap memotong jumlah slot.
    /// Tanpa itu, FD habis di tengah uji dan node hidup ikut ditandai mati.
    func testComputeLimitNeverExceedsFileDescriptorBudget() {
        var lim = rlimit()
        getrlimit(RLIMIT_NOFILE, &lim)
        let soft = Int(lim.rlim_cur)
        let budget = max(CPUGovernor.minCompute,
                         (soft - 32) / max(1, AppConstants.fileDescriptorsPerTest))
        let mau = CPUGovernor.computeLimit(cores: 64, share: 1.0)
        XCTAssertLessThanOrEqual(mau, max(budget, CPUGovernor.minCompute),
                                 "slot uji tidak boleh melebihi budget FD")
    }

    /// Menaikkan batas FD sendiri harus selalu berhasil di macOS (hard limit
    /// `unlimited`), dan idempoten — aman dipanggil berkali-kali.
    func testRaiseFileDescriptorLimitIsSafeAndIdempotent() {
        let first = AppConstants.raiseFileDescriptorLimit()
        let second = AppConstants.raiseFileDescriptorLimit()
        XCTAssertTrue(second, "panggilan kedua harus aman (idempoten)")

        var lim = rlimit()
        getrlimit(RLIMIT_NOFILE, &lim)
        XCTAssertGreaterThan(Int(lim.rlim_cur), 0)
        XCTAssertLessThanOrEqual(lim.rlim_cur, lim.rlim_max,
                                 "tidak boleh melewati hard limit")
        if first { XCTAssertEqual(lim.rlim_cur, lim.rlim_max) }
    }

    /// Governor yang turun (AIMD) tetap boleh mengurangi slot uji — sehingga
    /// Settings "Performance" bisa menjerat mesin yang sedang sibuk.
    func testGovernorCanStillThrottleDown() {
        let start = CPUGovernor.computeLimit(cores: 6, share: 1.0)
        let steps = stride(from: start, through: CPUGovernor.minCompute, by: -1)
            .map { CPUGovernor.nextLimit(current: $0, load: 0.9, share: 1.0, max: start) }
        XCTAssertEqual(steps.last, CPUGovernor.minCompute, "AIMD harus bisa turun sampai minimum")
    }
}

/// Rumus biaya restart sesi probe.
///
/// Setiap sesi = tulis config 300 outbound + jalankan subprocess
/// `sing-box check` + spawn sing-box + tunggu API siap. Jadi ini murni
/// BIAYA TETAP per sesi, dan hanya cara 하나 menguranginya: memperbesar
/// jendela sesi (dibatasi beratnya config sing-box).
final class ProbeSessionRestartTests: XCTestCase {

    /// D50: tidak ada lagi pemotong batch — jadi restart = ceil(total /
    /// sessionSize) dan tidak ada lagi parameter yang bisa mengubahnya diam-diam.
    ///
    /// D91: `sessionSize` 300 -> 600 (diukur: config 267 KB masih `sing-box
    /// check` dalam 0,66 dtk). Angka mutlak di bawah mengikuti nilai itu.
    func testRestartCountIsCeilingOfTotalOverSessionSize() {
        for total in [1, 599, 600, 601, 1200, 6000, 21965] {
            XCTAssertEqual(InternetProbe.sessionRestarts(total: total),
                           (total + InternetProbe.sessionSize - 1) / InternetProbe.sessionSize,
                           "total \(total)")
        }
        XCTAssertEqual(InternetProbe.sessionRestarts(total: 6000), 10)
        // Daftar 20.000+ node harus tetap bisa ditangani dalam jumlah sesi
        // yang masuk akal — inilah yang membuat Ping All terasa mustahil
        // sebelum D91.
        XCTAssertLessThanOrEqual(InternetProbe.sessionRestarts(total: 21965), 40)
    }

    /// cases kecil harus aman: nol node = nol sesi, dan tidak pernah negatif.
    func testEdgeCountsAreSafe() {
        XCTAssertGreaterThan(InternetProbe.sessionSize, 0)
        XCTAssertEqual(InternetProbe.sessionRestarts(total: 0), 0)
        XCTAssertEqual(InternetProbe.sessionRestarts(total: -5), 0)
        XCTAssertEqual(InternetProbe.sessionRestarts(total: 1), 1)
    }
}

/// Aturan konkurensi adaptif: harus menghormati jatah CPU dan tidak pernah
/// keluar dari batas keras (governor yang macet = app yang macet).
final class CPUGovernorTests: XCTestCase {
    func testComputeLimitGrowsWithCores() {
        let weak = CPUGovernor.computeLimit(cores: 4, share: 0.5)
        let strong = CPUGovernor.computeLimit(cores: 16, share: 0.5)
        XCTAssertGreaterThan(strong, weak, "mesin lebih kuat = boleh lebih banyak")
        XCTAssertGreaterThanOrEqual(weak, CPUGovernor.minCompute, "mesin kecil tetap dapat minimum")
    }

    /// D45: TIDAK ada plafon keras selain batas FD nyata. Mesin besar boleh
    /// membuka jauh lebih banyak slot; yang menghentikan adalah AIMD membaca
    /// beban CPU nyata.
    func testNoHardCeilingOnBigMachine() {
        XCTAssertGreaterThan(CPUGovernor.computeLimit(cores: 64, share: 1.0), 200)
    }

    /// AIMD tidak boleh keluar dari plafon yang dihitung dari core × porsi CPU.
    func testAdaptiveLimitStaysInsideCoreDerivedCeiling() {
        let ceiling = CPUGovernor.computeLimit(cores: 8, share: 0.5)
        for load in stride(from: 0.0, through: 1.0, by: 0.05) {
            let v = CPUGovernor.nextLimit(current: ceiling, load: load, share: 0.5, max: ceiling)
            XCTAssertLessThanOrEqual(v, ceiling, "load \(load)")
            XCTAssertGreaterThanOrEqual(v, 1, "load \(load)")
        }
    }

    func testShareScalesBudget() {
        XCTAssertLessThan(CPUGovernor.computeLimit(cores: 8, share: 0.25),
                          CPUGovernor.computeLimit(cores: 8, share: 1.0))
    }

    func testRaisesLimitOnIdleMachine() {
        let next = CPUGovernor.nextLimit(current: 40, load: 0.05, share: 0.5, max: 512)
        XCTAssertGreaterThan(next, 40, "mesin adem harus menambah tekanan")
    }

    func testHoldsLimitInsideBudget() {
        XCTAssertEqual(CPUGovernor.nextLimit(current: 40, load: 0.40, share: 0.5, max: 256), 40)
    }

    func testBacksOffWhenOverBudget() {
        // Di atas jatah -> turun; jauh di atas jatah -> turun drastis.
        XCTAssertLessThan(CPUGovernor.nextLimit(current: 64, load: 0.62, share: 0.5, max: 256), 64)
        let hot = CPUGovernor.nextLimit(current: 64, load: 0.95, share: 0.5, max: 256)
        XCTAssertLessThanOrEqual(hot, 32, "jenuh harus turun cepat")
    }

    func testNeverExceedsCeilingOrDropsBelowOne() {
        for load in stride(from: 0.0, through: 1.0, by: 0.05) {
            let v = CPUGovernor.nextLimit(current: 10, load: load, share: 0.5, max: 32)
            XCTAssertGreaterThanOrEqual(v, 1, "load \(load)")
            XCTAssertLessThanOrEqual(v, 32, "load \(load)")
        }
        // Nilai tak masuk akal (limit 0, ceiling < min) tidak boleh bikin crash.
        XCTAssertGreaterThanOrEqual(CPUGovernor.nextLimit(current: 0, load: 0.9, share: 0.5, max: 4), 1)
    }

    func testMeterProducesPlausibleLoad() {
        // Dua sampel berurutan: yang kedua harus mengembalikan nilai 0…1.
        _ = CPUMeter.load()
        if let l = CPUMeter.load() {
            XCTAssertGreaterThanOrEqual(l, 0)
            XCTAssertLessThanOrEqual(l, 1)
        }
        XCTAssertGreaterThanOrEqual(CPUMeter.performanceCores, 1)
    }
}

/// Keputusan hasil ping harus bisa diuji tanpa menjalankan core, jadi aturan
/// "mana yang layak dipakai" diekstrak jadi fungsi murni di `AppState`.
///
/// Ini penjaga utama D50: begitu tahap TCP dihapus, `latencyMs` tidak ada
/// lagi, jadi semua tempat yang dulu membedakan "port hidup" dari "bisa
/// internet" menjadi satu keadaan — dan itu tidak boleh berarti node yang
/// belum pernah diuji ikut tersingkir.
final class PingVerdictRoutingTests: XCTestCase {
    private let nodes: [ProxyNode] = ["ok1", "ok2", "dead", "fresh"].map {
        ProxyNode(id: $0, name: $0, proto: .trojan, host: "1.2.3.4", port: 443,
                  credential: "c", sourceID: "s")
    }

    /// "fresh" sengaja tidak punya entry — itu keadaan paling sering di app
    /// yang baru di-refresh.
    private var ping: [String: PingResult] {
        [
            "ok1": PingResult(nodeID: "ok1").applying(.ok(320)),
            "ok2": PingResult(nodeID: "ok2").applying(.ok(90)),
            "dead": PingResult(nodeID: "dead").applying(.noInternet),
        ]
    }

    /// "Sembunyikan yang mati" hanya boleh menyembunyikan yang TERBUKTI mati.
    func testHideDeadKeepsUntestedNodes() {
        XCTAssertTrue(ServerCatalog.isUsable(nil), "belum diuji bukan berarti mati")
        XCTAssertTrue(ServerCatalog.isUsable(PingResult(nodeID: "x")), "entry tanpa verdict = belum diuji")
        XCTAssertTrue(ServerCatalog.isUsable(PingResult(nodeID: "x").applying(.ok(120))))
        XCTAssertFalse(ServerCatalog.isUsable(PingResult(nodeID: "x").applying(.noInternet)))
    }

    /// Quick Connect selalu ambil yang paling cepat di antara node yang terbukti
    /// bisa internet — bukan yang paling cepat secara nama.
    func testQuickConnectPrefersFastestVerified() {
        XCTAssertEqual(ServerCatalog.quickConnectChoice(among: nodes, ping: ping)?.id, "ok2")
    }

    /// Node terbukti mati tidak boleh dipilih selama masih ada yang belum
    /// diuji — connect ke sana hanya membuang waktu.
    func testQuickConnectSkipsProvenDeadNodes() {
        let list = nodes.filter { ["dead", "fresh"].contains($0.id) }
        XCTAssertEqual(ServerCatalog.quickConnectChoice(among: list, ping: ping)?.id, "fresh")
    }

    /// Kalau tidak ada yang belum diuji dan semuanya terbukti mati, tetap
    /// mengembalikan sesuatu — UI tidak boleh diam tanpa alasan.
    func testQuickConnectFallsBackWhenEverythingIsKnown() {
        let allDead = nodes.filter { $0.id == "dead" }
        XCTAssertEqual(ServerCatalog.quickConnectChoice(among: allDead, ping: ping)?.id, "dead")
        XCTAssertNil(ServerCatalog.quickConnectChoice(among: [], ping: ping))
    }
}

/// Kolom IP di menu Server (D52) — `ip` atau `ip:port` sesuai toggle.
final class NodeEndpointTests: XCTestCase {
    private func node(_ host: String, _ port: Int) -> ProxyNode {
        ProxyNode(name: "n", proto: .trojan, host: host, port: port, credential: "c")
    }

    func testWithoutPortShowsBareHost() {
        XCTAssertEqual(node("1.2.3.4", 443).endpoint(includePort: false), "1.2.3.4")
    }

    func testWithPortShowsHostPort() {
        XCTAssertEqual(node("1.2.3.4", 8443).endpoint(includePort: true), "1.2.3.4:8443")
    }

    /// Host tidak selalu IP literal — feed gratis banyak yang pakai domain.
    /// Kolom ini tidak boleh menyembunyikan/mengganti bentuknya.
    func testDomainHostIsShownVerbatim() {
        XCTAssertEqual(node("node.example.com", 443).endpoint(includePort: false),
                       "node.example.com")
        XCTAssertEqual(node("node.example.com", 443).endpoint(includePort: true),
                       "node.example.com:443")
    }

    /// IPv6 mengandung tanda titik dua, jadi pemisah `host:port` bisa ambigu
    /// dibaca. Yang ditampilkan harus tetap apa adanya — tidak ada parsing
    /// ulang di sini, kolom ini cuma teks.
    func testIPv6HostIsNotRewritten() {
        XCTAssertEqual(node("2001:db8::1", 443).endpoint(includePort: false), "2001:db8::1")
        XCTAssertEqual(node("2001:db8::1", 443).endpoint(includePort: true), "2001:db8::1:443")
    }
}

/// Menghapus sumber harus ikut membuang server dari feed itu — kalau tidak,
/// server yatim tetap tampil dengan kolom Sumber berisi id yang tak dikenal.
final class RemoveSourceTests: XCTestCase {
    private func node(_ id: String, _ source: String) -> ProxyNode {
        ProxyNode(id: id, name: id, proto: .trojan, host: "1.2.3.4", port: 443,
                  credential: "c", sourceID: source)
    }

    func testRemovesOnlyNodesOfThatSource() {
        let nodes = [node("a", "s1"), node("b", "s2"), node("c", "s1"), node("d", "s3")]
        let after = AppState.nodesAfterRemovingSource(id: "s1", from: nodes)
        XCTAssertEqual(after.map(\.id), ["b", "d"])
    }

    func testKeepsEverythingWhenSourceHasNoNodes() {
        let nodes = [node("a", "s1"), node("b", "s2")]
        XCTAssertEqual(AppState.nodesAfterRemovingSource(id: "s3", from: nodes).count, 2)
        XCTAssertEqual(AppState.nodesAfterRemovingSource(id: "", from: nodes).count, 2)
    }

    func testEmptyInputIsSafe() {
        XCTAssertTrue(AppState.nodesAfterRemovingSource(id: "s1", from: []).isEmpty)
    }
}

/// Ping All harus memakai PERSIS yang tampil setelah filter (tipe/sumber/cari)
/// aktif — bukan seluruh daftar.
final class PingScopeFilterTests: XCTestCase {
    private let nodes: [ProxyNode] = [
        ProxyNode(id: "t1", name: "T1", proto: .trojan, host: "a.com", port: 443, credential: "c", sourceID: "s1"),
        ProxyNode(id: "t2", name: "T2", proto: .trojan, host: "b.com", port: 443, credential: "c", sourceID: "s2"),
        ProxyNode(id: "v1", name: "V1", proto: .vmess, host: "c.com", port: 443, credential: "c", sourceID: "s1"),
        ProxyNode(id: "s1x", name: "SS", proto: .shadowsocks, host: "d.com", port: 443, credential: "c", sourceID: "s1")
    ]

    func testNoFilterKeepsEverything() {
        XCTAssertEqual(ServerCatalog.applyFilters(nodes: nodes, search: "", proto: nil, source: nil).count, 4)
    }

    func testProtoFilterOnly() {
        let r = ServerCatalog.applyFilters(nodes: nodes, search: "", proto: .trojan, source: nil)
        XCTAssertEqual(r.map(\.id), ["t1", "t2"])
    }

    func testSourceFilterOnly() {
        let r = ServerCatalog.applyFilters(nodes: nodes, search: "", proto: nil, source: "s2")
        XCTAssertEqual(r.map(\.id), ["t2"])
    }

    func testBothFiltersCombined() {
        let r = ServerCatalog.applyFilters(nodes: nodes, search: "", proto: .trojan, source: "s1")
        XCTAssertEqual(r.map(\.id), ["t1"], "tipe + sumber harus digabung (AND)")
    }

    func testSearchCombinesWithFilters() {
        let r = ServerCatalog.applyFilters(nodes: nodes, search: "b.com", proto: .trojan, source: "s2")
        XCTAssertEqual(r.map(\.id), ["t2"])
        let none = ServerCatalog.applyFilters(nodes: nodes, search: "zzz", proto: nil, source: nil)
        XCTAssertTrue(none.isEmpty, "filter tanpa hasil harus kosong, bukan berarti 'semua'")
    }

    /// sources.json versi lama tidak punya keptCount/unsupportedCount —
    /// dua field baru itu wajib opsional supaya daftar sumber user tidak hilang.
    func testLegacySourcesJSONWithoutNewCountersDecodes() throws {
        let json = """
        [{"id":"x","name":"Lama","url":"https://a.example/y.yaml","isStarred":true,
          "isEnabled":true,"isCustom":true,"nodeCount":12,"status":"ok"}]
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let srcs = try JSONDecoder().decode([VPNSubscriptionSource].self, from: data)
        XCTAssertEqual(srcs.count, 1)
        XCTAssertEqual(srcs[0].nodeCount, 12)
        XCTAssertEqual(srcs[0].keptCount, 0)
        XCTAssertEqual(srcs[0].unsupportedCount, 0)
    }

    /// Dua sumber dengan node identik: hanya yang pertama yang dipakai —
    /// sumber kedua harus melaporkan keptCount 0, bukan 0 total.
    func testKeptCountReflectsDedup() {
        let a = ProxyNode(id: "dup", name: "A", proto: .trojan, host: "1.1.1.1", port: 443,
                          credential: "p", sourceID: "s1")
        let b = ProxyNode(id: "dup", name: "B", proto: .trojan, host: "1.1.1.1", port: 443,
                          credential: "p", sourceID: "s2")
        let c = ProxyNode(id: "unik", name: "C", proto: .trojan, host: "2.2.2.2", port: 443,
                          credential: "p", sourceID: "s2")
        let kept = NodeDeduper.dedup([a, b, c])
        var perSource: [String: Int] = [:]
        for n in kept { perSource[n.sourceID, default: 0] += 1 }
        XCTAssertEqual(perSource["s1"], 1)
        XCTAssertEqual(perSource["s2"], 1, "node duplikat tidak boleh dihitung dua kali")
        XCTAssertEqual(kept.count, 2)
    }
}

/// Interface target untuk opsi MAC otomatis (D-MAC) harus toleran versi lama.
final class MACAutoTargetSettingsTests: XCTestCase {
    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    /// `settings.json` lama tidak punya `macAutoInterface`.
    func testLegacyJSONWithoutMACAutoInterfaceDecodes() throws {
        let s = try decode("""
        {"language":"id","showNodePort":false,"hideDeadNodes":true}
        """)
        XCTAssertEqual(s.macAutoInterface, "", "file lama = tanpa target, bukan gagal load")
        XCTAssertFalse(s.showNodePort, "setting lain tidak boleh ikut ter-reset")
        XCTAssertTrue(s.hideDeadNodes)
    }

    func testMACAutoInterfaceRoundTrips() throws {
        var s = AppSettings()
        s.macAutoInterface = "en1"
        let data = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: data).macAutoInterface, "en1")
    }
}

/// Daftar app/domain milik MODE tidak boleh ikut kosong saat sakelar split mati.
///
/// Ini regresi data-loss yang nyata: UI dulu memuat buffer dari `activeApps`
/// (kosong saat sakelar mati), lalu menyimpannya kembali lewat
/// `replaceActive` — menyalakan lagi sakelarnya cukup untuk menghapus daftar.
final class SplitModeListTests: XCTestCase {
    func testModeListsKeepStoredValuesWhenDisabled() {
        var c = SplitTunnelConfig(mode: .exclusive,
                                  inclusiveApps: ["/I.app"],
                                  exclusiveApps: ["/E.app"],
                                  isEnabled: false,
                                  inclusiveDomains: ["i.example.com"],
                                  exclusiveDomains: ["e.example.com"])
        XCTAssertEqual(c.modeApps, ["/E.app"])
        XCTAssertEqual(c.modeDomains, ["e.example.com"])
        XCTAssertTrue(c.activeApps.isEmpty, "sakelar mati = tidak ada aturan aktif")
        XCTAssertTrue(c.activeDomains.isEmpty)

        c.isEnabled = true
        XCTAssertEqual(c.activeApps, ["/E.app"])
        XCTAssertEqual(c.activeDomains, ["e.example.com"])
    }

    func testModeListsFollowMode() {
        let c = SplitTunnelConfig(mode: .inclusive,
                                  inclusiveApps: ["/I.app"], exclusiveApps: ["/E.app"],
                                  inclusiveDomains: ["i.example.com"],
                                  exclusiveDomains: ["e.example.com"])
        XCTAssertEqual(c.modeApps, ["/I.app"])
        XCTAssertEqual(c.modeDomains, ["i.example.com"])
    }
}

/// Hasil ping disimpan dan dimuat lagi; verdict kedaluwarsa dibuang.
final class PingPersistenceTests: XCTestCase {
    /// Murni: umur verdict dibatasi `AppState.pingTTL`.
    func testExpiredVerdictsArePruned() {
        let fresh = PingResult(nodeID: "a", webLatencyMs: 10, internetOK: true, at: Date())
        let old = PingResult(nodeID: "b", webLatencyMs: 10, internetOK: true,
                             at: Date().addingTimeInterval(-AppState.pingTTL - 1))
        let pruned = AppState.prunedPing(["a": fresh, "b": old])
        XCTAssertEqual(Set(pruned.keys), ["a"])
    }

    /// Round-trip nyata lewat disk: tulis ping.json dari satu AppState, buka
    /// AppState kedua, dan verdict itu harus ada. Sebelumnya ping sama sekali
    /// tidak dipersist, jadi setiap restart kehilangan semua hasil uji.
    @MainActor
    func testPingSurvivesRestart() async {
        isolateStorage()
        let first = AppState()
        await first.waitForHydration()
        first.ping["n1"] = PingResult(nodeID: "n1").applying(.ok(120))
        first.persist(onlyPing: true)
        let url = AppStorage.directory.appendingPathComponent("ping.json")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: url.path), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let second = AppState()
        await second.waitForHydration()
        XCTAssertEqual(second.ping["n1"]?.webLatencyMs, 120)
        XCTAssertEqual(second.ping["n1"]?.internetOK, true)
    }
}

/// `ResumeGuard` harus benar-benar one-shot di bawah balapan thread.
///
/// Kalau guard-nya rusak, `CheckedContinuation` di-resume dua kali =
/// FATAL ERROR dan seluruh proses test mati. Jadi test ini tidak bisa "gagal
/// diam-diam": ia membuktikan kebalikannya.
final class ResumeGuardTests: XCTestCase {
    func testOnlyFirstResumeWinsUnderContention() async {
        let value = await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
            let guardOnce = ResumeGuard<Int>(cont)
            let group = DispatchGroup()
            for i in 0..<16 {
                group.enter()
                DispatchQueue.global().async {
                    guardOnce.resume(i)
                    group.leave()
                }
            }
            group.wait()
        }
        XCTAssertTrue((0..<16).contains(value))
    }
}

/// Failover: hanya dipilih saat user menyalakannya, tidak pernah node yang gagal.
final class FailoverChoiceTests: XCTestCase {
    private let nodes = ["a", "b", "c"].map {
        ProxyNode(id: $0, name: $0, proto: .trojan, host: "1.1.1.1", port: 443, credential: "c")
    }

    func testNeverReturnsTheFailedNode() {
        let ping: [String: PingResult] = [
            "a": PingResult(nodeID: "a").applying(.ok(10)),
            "b": PingResult(nodeID: "b").applying(.ok(20)),
        ]
        XCTAssertEqual(ServerCatalog.failoverChoice(among: nodes, ping: ping, excluding: "a")?.id, "b")
        for failed in ["a", "b", "c"] {
            XCTAssertNotEqual(ServerCatalog.failoverChoice(among: nodes, ping: ping, excluding: failed)?.id,
                              failed, "node yang gagal tidak boleh dipilih lagi")
        }
    }

    func testPrefersVerifiedOverUntested() {
        // Hanya "a" terverifikasi hidup, tapi "a" yang gagal -> sisanya belum
        // diuji. Yang penting: bukan "a".
        let ping: [String: PingResult] = ["a": PingResult(nodeID: "a").applying(.ok(10))]
        let pick = ServerCatalog.failoverChoice(among: nodes, ping: ping, excluding: "a")
        XCTAssertNotNil(pick)
        XCTAssertNotEqual(pick?.id, "a")
    }

    func testNilWhenNoAlternative() {
        XCTAssertNil(ServerCatalog.failoverChoice(among: [nodes[0]], ping: [:], excluding: "a"))
        XCTAssertNil(ServerCatalog.failoverChoice(among: [], ping: [:], excluding: "a"))
    }
}

/// ⇧-klik memilih rentang pada daftar yang SEDANG tampil.
final class RangeSelectionTests: XCTestCase {
    private let list = ["a", "b", "c", "d"].map {
        ProxyNode(id: $0, name: $0, proto: .trojan, host: "1.1.1.1", port: 443, credential: "c")
    }

    func testRangeForwardAndBackward() {
        XCTAssertEqual(ServerCatalog.rangeSelection(anchor: "a", target: "c", in: list), ["a", "b", "c"])
        XCTAssertEqual(ServerCatalog.rangeSelection(anchor: "d", target: "b", in: list), ["b", "c", "d"])
    }

    func testUnknownAnchorGivesNil() {
        XCTAssertNil(ServerCatalog.rangeSelection(anchor: "zz", target: "b", in: list),
                     "anchor yang sudah terfilter keluar = bukan rentang")
    }
}

/// Arsip konfigurasi: round-trip penuh, default untuk arsip parsial, dan
/// penolakan format dari versi app yang lebih baru.
final class ConfigArchiveTests: XCTestCase {
    func testRoundTripKeepsEverything() throws {
        var settings = AppSettings()
        settings.language = .id
        settings.cpuSharePercent = 75
        var split = SplitTunnelConfig(mode: .inclusive, inclusiveApps: ["/A.app"])
        split.isEnabled = false
        let archive = ConfigArchive(
            appVersion: "9.9",
            sources: [VPNSubscriptionSource(id: "s1", name: "S", url: "https://x/y")],
            settings: settings,
            favorites: ["n1"],
            split: split,
            macHistory: [MACHistoryEntry(mac: "aa:bb:cc:dd:ee:ff", kind: .custom, interface: "en0")],
            nodes: [ProxyNode(id: "n1", name: "N", proto: .trojan, host: "1.1.1.1",
                              port: 443, credential: "c")],
            ping: ["n1": PingResult(nodeID: "n1").applying(.ok(12))])
        let decoded = try XCTUnwrap(ConfigArchive.decode(try archive.encoded()))
        XCTAssertEqual(decoded.sources.map(\.id), ["s1"])
        XCTAssertEqual(decoded.settings.cpuSharePercent, 75)
        XCTAssertEqual(decoded.settings.language, .id)
        XCTAssertEqual(decoded.favorites, ["n1"])
        XCTAssertEqual(decoded.split.inclusiveApps, ["/A.app"])
        XCTAssertFalse(decoded.split.isEnabled)
        XCTAssertEqual(decoded.macHistory.count, 1)
        XCTAssertEqual(decoded.nodes?.count, 1)
        XCTAssertEqual(decoded.ping?["n1"]?.webLatencyMs, 12)
    }

    func testPartialArchiveDecodesWithDefaults() throws {
        let a = try XCTUnwrap(ConfigArchive.decode(Data(#"{"format":1,"sources":[]}"#.utf8)))
        XCTAssertTrue(a.favorites.isEmpty)
        XCTAssertEqual(a.settings.uiScalePercent, 100)
        XCTAssertNil(a.nodes)
        XCTAssertNil(a.ping)
    }

    func testFutureFormatIsRejected() {
        XCTAssertNil(ConfigArchive.decode(Data(#"{"format":999}"#.utf8)),
                     "format lebih baru tidak boleh ditafsirkan")
    }

    /// Arsip tanpa kunci `format` (tulisan tangan) dianggap format 0 dan diterima.
    func testHandWrittenArchiveWithoutFormatIsAccepted() {
        XCTAssertNotNil(ConfigArchive.decode(Data("{}".utf8)))
    }

    /// Impor mengganti state dan membuang pilihan/filter yang menunjuk data lama.
    @MainActor
    func testImportReplacesState() async throws {
        isolateStorage()
        let state = AppState()
        await state.waitForHydration()
        state.selectedNodeID = "lama"
        state.searchText = "lama"
        let archive = ConfigArchive(
            sources: [VPNSubscriptionSource(id: "s1", name: "S", url: "https://x/y")],
            settings: AppSettings(), favorites: ["n1"],
            split: SplitTunnelConfig(mode: .inclusive, inclusiveApps: ["/A.app"]),
            macHistory: [],
            nodes: [ProxyNode(id: "n1", name: "N", proto: .trojan, host: "1.1.1.1",
                              port: 443, credential: "c")],
            ping: [:])
        XCTAssertTrue(state.importArchive(archive))
        XCTAssertEqual(state.sources.map(\.id), ["s1"])
        XCTAssertEqual(state.nodes.map(\.id), ["n1"])
        XCTAssertNil(state.selectedNodeID)
        XCTAssertTrue(state.searchText.isEmpty)
        XCTAssertEqual(state.split.inclusiveApps, ["/A.app"])
    }
}

/// Profil split menyimpan daftar milik mode-nya, terpisah dari daftar lawan.
final class SplitProfileTests: XCTestCase {
    func testProfileExposesModeLists() {
        let c = SplitTunnelConfig(mode: .exclusive, inclusiveApps: ["/I.app"],
                                  exclusiveApps: ["/E.app"], exclusiveDomains: ["e.com"])
        let p = SplitProfile(name: "P", config: c)
        XCTAssertEqual(p.modeApps, ["/E.app"])
        XCTAssertEqual(p.modeDomains, ["e.com"])

        var ci = c
        ci.mode = .inclusive
        let q = SplitProfile(name: "Q", config: ci)
        XCTAssertEqual(q.modeApps, ["/I.app"])
    }

    func testProfileRoundTrips() throws {
        let p = SplitProfile(name: "Dev", config: SplitTunnelConfig(mode: .inclusive, inclusiveApps: ["/X.app"]))
        let back = try JSONDecoder().decode(SplitProfile.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.name, "Dev")
        XCTAssertEqual(back.config.inclusiveApps, ["/X.app"])
    }
}

/// `addSource` satu jalur untuk sheet Tambah dan chip tawaran: menyimpan
/// bintang, menolak duplikat (termasuk beda garis miring akhir).
final class SourceAddTests: XCTestCase {
    @MainActor
    func testAddSourceStoresStarAndRejectsDuplicate() async {
        isolateStorage()
        let state = AppState()
        await state.waitForHydration()
        let made = state.addSource(name: "  A  ", url: "https://a.example/x", isStarred: true)
        XCTAssertEqual(made?.name, "A", "nama dipangkas; URL dipakai kalau nama kosong")
        XCTAssertEqual(state.sources.count, 1)
        XCTAssertTrue(state.sources.first?.isStarred == true)

        XCTAssertNil(state.addSource(name: "B", url: "https://a.example/x/"),
                     "URL sama (beda garis miring akhir) harus ditolak")
        XCTAssertEqual(state.sources.count, 1)
        XCTAssertNil(state.addSource(name: "Kosong", url: "   "))
    }
}

/// Baris log ping tidak boleh menampilkan batas atas seolah RTT terukur.
final class PingLogSummaryTests: XCTestCase {
    func testUpperBoundIsLabelledDifferentlyFromMeasured() {
        let measured = PingLogEntry(kind: .fast, ms: 1500, verdict: .ok(1500))
        let upper = PingLogEntry(kind: .fast, ms: 1500, verdict: .ok(1500), approximate: true)
        XCTAssertNotEqual(measured.summary, upper.summary,
                          "batas atas harus terbaca beda dari RTT terukur")
        XCTAssertTrue(upper.summary.contains("1500"))
        XCTAssertTrue(measured.summary.contains("1500"))
    }

    func testDeadEntryUsesFailureText() {
        let dead = PingLogEntry(kind: .internet, verdict: .failed(.timeout))
        XCTAssertFalse(dead.summary.isEmpty)
        XCTAssertFalse(dead.ok)
    }
}

/// `ServerCatalog` kini bisa diuji SENDIRI: tanpa AppState, tanpa disk, tanpa
/// XPC. Itu inti dari pemecahan store (D109) — data core punya pemiliknya.
final class ServerCatalogTests: XCTestCase {
    @MainActor
    func testFiltersAndInvalidationAreOwnedByTheCatalog() {
        let c = ServerCatalog()
        c.nodes = [
            ProxyNode(id: "a", name: "Alpha", proto: .trojan, host: "1.1.1.1", port: 443, credential: "c", sourceID: "s1"),
            ProxyNode(id: "b", name: "Beta", proto: .vmess, host: "2.2.2.2", port: 443, credential: "c", sourceID: "s2"),
        ]
        c.sources = [VPNSubscriptionSource(id: "s1", name: "One", url: "https://1"),
                     VPNSubscriptionSource(id: "s2", name: "Two", url: "https://2")]
        XCTAssertEqual(c.filteredNodes.count, 2)
        c.searchText = "alpha"
        XCTAssertEqual(c.filteredNodes.map(\.id), ["a"])
        c.searchText = ""
        c.protoFilter = .vmess
        XCTAssertEqual(c.filteredNodes.map(\.id), ["b"])
        c.protoFilter = nil
        // Perubahan ping harus membuang cache turunan, dan "sembunyikan mati"
        // harus berlaku tanpa AppState terlibat.
        c.ping["a"] = PingResult(nodeID: "a").applying(.noInternet)
        c.hideDeadNodes = true
        XCTAssertEqual(c.filteredNodes.map(\.id), ["b"])
        XCTAssertNil(c.bestLatency)
        XCTAssertEqual(c.sourceIDsPresentInNodes, ["s1", "s2"])
    }

    @MainActor
    func testSelectionAndSortHelpersLiveWithTheCatalog() {
        let c = ServerCatalog()
        c.nodes = ["a", "b", "c"].map {
            ProxyNode(id: $0, name: $0, proto: .trojan, host: "1.1.1.1", port: 443, credential: "c")
        }
        c.selectedNodeID = "b"
        XCTAssertEqual(c.selectedNode?.id, "b")
        c.toggleSort(.country)
        XCTAssertEqual(c.sort.key, .country)
        XCTAssertTrue(c.sort.ascending)
        c.toggleSort(.country)
        XCTAssertFalse(c.sort.ascending, "klik kolom yang sama membalik arah")
    }
}

/// `SplitStore` kini pemilik tunggal split, profil, dan riwayat (D110), jadi
/// bisa diuji tanpa AppState.
final class SplitStoreTests: XCTestCase {
    @MainActor
    func testProfilesReplaceByNameAndDelete() {
        isolateStorage()
        let s = SplitStore()
        s.split = SplitTunnelConfig(mode: .inclusive, inclusiveApps: ["/A.app"])
        s.saveProfile(name: " Dev ")
        XCTAssertEqual(s.profiles.map(\.name), ["Dev"])
        XCTAssertEqual(s.profiles.first?.config.inclusiveApps, ["/A.app"])
        // Nama sama (beda kapital/spasi) menggantikan, bukan menduplikasi.
        s.split = SplitTunnelConfig(mode: .exclusive, exclusiveApps: ["/B.app"])
        s.saveProfile(name: "dev")
        XCTAssertEqual(s.profiles.count, 1)
        XCTAssertEqual(s.profiles.first?.name, "dev")
        XCTAssertEqual(s.profiles.first?.config.exclusiveApps, ["/B.app"])
        s.deleteProfile(id: s.profiles[0].id)
        XCTAssertTrue(s.profiles.isEmpty)
    }

    @MainActor
    func testChangeLogIsTrimmedAndPersisted() {
        isolateStorage()
        let s = SplitStore()
        for i in 0..<(SplitChangeLog.limit + 5) {
            s.recordChange(appName: "A\(i)", bundlePath: "/A\(i).app", action: .enable)
        }
        XCTAssertEqual(s.changes.count, SplitChangeLog.limit)
        XCTAssertEqual(s.changes.last?.appName, "A\(SplitChangeLog.limit + 4)")
        XCTAssertEqual(SplitChangeLog.load().count, SplitChangeLog.limit,
                       "riwayat harus tertulis ke disk, bukan hanya di memori")
    }

    @MainActor
    func testSplitAndProfilesSurviveReload() async {
        isolateStorage()
        let a = SplitStore()
        a.split = SplitTunnelConfig(mode: .inclusive, inclusiveApps: ["/X.app"])
        a.saveSplit()
        a.saveProfile(name: "P")
        let dir = AppStorage.directory
        let deadline = Date().addingTimeInterval(5)
        while (!FileManager.default.fileExists(atPath: dir.appendingPathComponent("split.json").path)
               || !FileManager.default.fileExists(atPath: dir.appendingPathComponent("split_profiles.json").path)),
              Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        let b = SplitStore()
        await b.load()
        XCTAssertEqual(b.split.inclusiveApps, ["/X.app"])
        XCTAssertEqual(b.profiles.map(\.name), ["P"])
    }
}

/// `PingBook` kini pemilik log/ringkasan/progres putaran ping (D111), jadi bisa
/// diuji tanpa AppState, core, atau disk.
final class PingBookTests: XCTestCase {
    @MainActor
    func testLogIsTrimmedToLimit() {
        let b = PingBook()
        for i in 0..<(PingBook.logLimit + 5) {
            b.log(PingLogEntry(kind: .session, nodeName: "n\(i)"))
        }
        XCTAssertEqual(b.log.count, PingBook.logLimit)
        XCTAssertEqual(b.log.last?.nodeName, "n\(PingBook.logLimit + 4)")
    }

    @MainActor
    func testRunLifecycleBuildsSummary() {
        let b = PingBook()
        b.beginRun(targetHost: "example.com", mode: .gstatic, total: 10, scopeFiltered: true)
        XCTAssertTrue(b.progress.isRunning)
        XCTAssertEqual(b.progress.total, 10)
        XCTAssertTrue(b.scopeFiltered)
        XCTAssertEqual(b.log.first?.kind, .session)

        b.runAlive = 3
        b.runFailures[.timeout] = 2
        b.progress.done = 7
        b.finishRun(tested: 7, rejectedByCore: 1, targetHost: "example.com", mode: .gstatic)

        XCTAssertEqual(b.summary?.tested, 7)
        XCTAssertEqual(b.summary?.alive, 3)
        XCTAssertEqual(b.summary?.notTested, 3)
        XCTAssertEqual(b.summary?.rejectedByCore, 1)
        XCTAssertTrue(b.summary?.stoppedByBudget == true)
        XCTAssertEqual(b.summary?.byFailure[.timeout], 2)
    }
}

/// Filter negara: case-insensitive, bisa digabung dengan filter lain, dan ikut
/// menentukan sasaran Ping All.
final class CountryFilterTests: XCTestCase {
    private let nodes = [
        ProxyNode(id: "jp1", name: "JP", proto: .trojan, host: "a.com", port: 443, credential: "c", countryCode: "JP"),
        ProxyNode(id: "jp2", name: "JP2", proto: .vmess, host: "b.com", port: 443, credential: "c", countryCode: "jp"),
        ProxyNode(id: "us", name: "US", proto: .trojan, host: "c.com", port: 443, credential: "c", countryCode: "US"),
        ProxyNode(id: "none", name: "N", proto: .trojan, host: "d.com", port: 443, credential: "c"),
    ]

    func testCountryFilterIsCaseInsensitiveAndCombines() {
        XCTAssertEqual(ServerCatalog.applyFilters(nodes: nodes, search: "", proto: nil, source: nil, country: "JP").map(\.id), ["jp1", "jp2"])
        XCTAssertEqual(ServerCatalog.applyFilters(nodes: nodes, search: "", proto: .vmess, source: nil, country: "JP").map(\.id), ["jp2"])
        XCTAssertEqual(ServerCatalog.applyFilters(nodes: nodes, search: "", proto: nil, source: nil, country: nil).count, 4)
        XCTAssertTrue(ServerCatalog.applyFilters(nodes: nodes, search: "", proto: nil, source: nil, country: "ZZ").isEmpty)
    }

    func testPingTargetsFollowCountry() {
        XCTAssertEqual(ServerCatalog.pingTargets(nodes: nodes, search: "", proto: nil, source: nil, country: "US").map(\.id), ["us"])
    }

    /// Dropdown negara dihitung dari SELURUH node (tidak menyusut saat filter
    /// lain aktif), dan memilih satu negara benar-benar menyaring tabel.
    @MainActor
    func testCatalogCountsAndFiltersByCountry() {
        let c = ServerCatalog()
        c.nodes = nodes
        XCTAssertEqual(c.countryCounts["JP"], 2)
        XCTAssertEqual(c.countryCounts["US"], 1)
        c.countryFilter = "US"
        XCTAssertEqual(c.filteredNodes.map(\.id), ["us"])
        c.protoFilter = .vmess
        XCTAssertEqual(c.countryCounts["JP"], 2, "daftar negara tidak boleh ikut tersaring")
        XCTAssertTrue(c.filteredNodes.isEmpty, "negara + protokol digabung (AND)")
    }
}

/// Catatan & tag per node: normalisasi murni dan persistensi nyata.
final class NodeNoteTests: XCTestCase {
    func testTagsAreNormalized() {
        XCTAssertEqual(NodeNote.parseTags(" Rumah, kantor; rumah ,, "), ["rumah", "kantor"])
    }

    func testTagLimits() {
        let many = (0..<20).map { "t\($0)" }
        XCTAssertEqual(NodeNote.normalizedTags(many).count, NodeNote.tagLimit)
        let long = String(repeating: "x", count: 100)
        XCTAssertEqual(NodeNote.normalizedTags([long]).first?.count, NodeNote.tagLengthLimit)
        XCTAssertEqual(NodeNote.normalizedTags(["A", "a"]), ["a"],
                       "duplikat case-insensitive dibuang")
    }

    func testEmptyNoteIsEmpty() {
        XCTAssertTrue(NodeNote(note: "   ", tags: []).isEmpty)
        XCTAssertFalse(NodeNote(note: "x").isEmpty)
        XCTAssertFalse(NodeNote(tags: ["t"]).isEmpty)
    }

    @MainActor
    func testNotesPersistAndAreRemovedWithTheNode() async {
        isolateStorage()
        let state = AppState()
        await state.waitForHydration()
        state.setNote(id: "n1", note: " favorit ", tags: ["Rumah", "rumah"])
        XCTAssertEqual(state.nodeNotes["n1"]?.note, "favorit")
        XCTAssertEqual(state.nodeNotes["n1"]?.tags, ["rumah"])

        let url = AppStorage.directory.appendingPathComponent("node_notes.json")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: url.path), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let second = AppState()
        await second.waitForHydration()
        XCTAssertEqual(second.nodeNotes["n1"]?.note, "favorit", "catatan harus bertahan setelah restart")

        // Catatan ikut terhapus saat node-nya hilang.
        let n1 = ProxyNode(id: "n1", name: "N", proto: .trojan, host: "1.1.1.1",
                           port: 443, credential: "c", sourceID: "s1")
        second.nodes = [n1]
        second.detachNodes([n1])
        XCTAssertNil(second.nodeNotes["n1"])

        // Catatan kosong = hapus entri, bukan menyimpan entri kosong.
        state.setNote(id: "n1", note: "", tags: [])
        XCTAssertNil(state.nodeNotes["n1"])
    }
}

/// "Favorit saja" adalah filter daftar: katalog mencerminkan set favorit milik
/// AppState, dan melepas bintang langsung membuang cache turunan.
final class FavoritesFilterTests: XCTestCase {
    private let nodes = [
        ProxyNode(id: "a", name: "A", proto: .trojan, host: "1.1.1.1", port: 443, credential: "c"),
        ProxyNode(id: "b", name: "B", proto: .vmess, host: "2.2.2.2", port: 443, credential: "c"),
        ProxyNode(id: "c", name: "C", proto: .trojan, host: "3.3.3.3", port: 443, credential: "c"),
    ]

    @MainActor
    func testFavoritesOnlyFiltersAndReactsToStarChanges() {
        let cat = ServerCatalog()
        cat.nodes = nodes
        cat.favoriteIDs = ["a", "c"]
        cat.favoritesOnly = true
        XCTAssertEqual(Set(cat.filteredNodes.map(\.id)), ["a", "c"])
        XCTAssertTrue(cat.hasActiveFilter)
        cat.favoriteIDs = ["c"]
        XCTAssertEqual(cat.filteredNodes.map(\.id), ["c"],
                       "melepas bintang harus langsung terlihat")
        cat.favoritesOnly = false
        XCTAssertEqual(cat.filteredNodes.count, 3)
    }

    @MainActor
    func testAppStateMirrorsFavoritesIntoCatalog() {
        isolateStorage()
        let state = AppState()
        state.favorites.insert("x")
        XCTAssertEqual(state.catalog.favoriteIDs, ["x"])
        state.favorites.remove("x")
        XCTAssertTrue(state.catalog.favoriteIDs.isEmpty)
    }
}

/// Jembatan App Intents harus LEMAH: ia tidak boleh memperpanjang umur AppState.
/// Ini satu-satunya sifat lifecycle-nya yang bisa diuji tanpa GUI Shortcuts.
final class AppStateBridgeTests: XCTestCase {
    @MainActor
    func testBridgeDoesNotRetainAppState() {
        isolateStorage()
        var state: AppState? = AppState()
        AppStateBridge.current = state
        XCTAssertNotNil(AppStateBridge.current)
        state = nil
        XCTAssertNil(AppStateBridge.current, "weak: jembatan tidak boleh menahan AppState")
    }
}

/// Pencarian juga menemukan server lewat catatan/tag yang ditulis user.
final class NoteSearchTests: XCTestCase {
    @MainActor
    func testSearchMatchesNoteAndTag() {
        let cat = ServerCatalog()
        cat.nodes = [
            ProxyNode(id: "a", name: "Alpha", proto: .trojan, host: "1.1.1.1", port: 443, credential: "c"),
            ProxyNode(id: "b", name: "Beta", proto: .vmess, host: "2.2.2.2", port: 443, credential: "c"),
        ]
        cat.noteSearch = ["b": "kantor #kerja"]
        cat.searchText = "kantor"
        XCTAssertEqual(cat.filteredNodes.map(\.id), ["b"])
        cat.searchText = "#kerja"
        XCTAssertEqual(cat.filteredNodes.map(\.id), ["b"])
        cat.searchText = "alpha"
        XCTAssertEqual(cat.filteredNodes.map(\.id), ["a"],
                       "pencarian nama tetap bekerja seperti sebelumnya")
    }

    @MainActor
    func testAppStateMirrorsNotesIntoSearch() {
        isolateStorage()
        let state = AppState()
        state.setNote(id: "n1", note: "Kantor", tags: ["Kerja"])
        XCTAssertEqual(state.catalog.noteSearch["n1"], "kantor #kerja")
        state.setNote(id: "n1", note: "", tags: [])
        XCTAssertNil(state.catalog.noteSearch["n1"])
    }
}
