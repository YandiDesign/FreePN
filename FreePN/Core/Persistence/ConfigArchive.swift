import Foundation

/// Arsip konfigurasi penuh: SATU berkas JSON berisi semua yang user atur.
///
/// Kenapa ada: pengaturan, sumber langganan, favorit, aturan split, dan riwayat
/// MAC semuanya tersebar di berkas terpisah di Application Support. Tanpa
/// arsip, memindahkan app ke Mac lain (atau memulihkan setelah "Reset Data")
/// berarti menyusun ulang semuanya manual.
///
/// `nodes` dan `ping` ikut (opsional) karena tanpa keduanya, memulihkan arsip
/// di mesin tanpa jaringan menghasilkan daftar server kosong sampai refresh
/// pertama berhasil.
///
/// Decoder sengaja TOLERAN: setiap field punya default, jadi arsip lama tetap
/// bisa dibaca setelah app menambah field baru. Arsip yang dibuat versi LEBIH
/// BARU ditolak lewat `format`, bukan ditebak-tebak.
public struct ConfigArchive: Codable {
    /// Versi format arsip. Naikkan kalau arti sebuah field berubah.
    public static let formatVersion = 1

    public var format: Int
    public var exportedAt: Date
    public var appVersion: String
    public var sources: [VPNSubscriptionSource]
    public var settings: AppSettings
    public var favorites: [String]
    public var split: SplitTunnelConfig
    public var macHistory: [MACHistoryEntry]
    /// Opsional: daftar server yang tersimpan saat ekspor.
    public var nodes: [ProxyNode]?
    /// Opsional: verdict ping saat ekspor.
    public var ping: [String: PingResult]?

    public init(format: Int = ConfigArchive.formatVersion,
                exportedAt: Date = Date(),
                appVersion: String = "",
                sources: [VPNSubscriptionSource],
                settings: AppSettings,
                favorites: [String],
                split: SplitTunnelConfig,
                macHistory: [MACHistoryEntry],
                nodes: [ProxyNode]? = nil,
                ping: [String: PingResult]? = nil) {
        self.format = format
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.sources = sources
        self.settings = settings
        self.favorites = favorites
        self.split = split
        self.macHistory = macHistory
        self.nodes = nodes
        self.ping = ping
    }

    // MARK: - Decode toleran

    private enum CodingKeys: String, CodingKey {
        case format, exportedAt, appVersion, sources, settings, favorites
        case split, macHistory, nodes, ping
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        /// Baca satu bagian dengan dua lapis toleransi: key boleh tidak ada
        /// (arsip lama) DAN isinya boleh rusak (ditangkap `try?`).
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 0
        exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
        // Tiap bagian memakai default bila rusak/hilang: satu bagian aneh
        // tidak boleh membuang seluruh arsip (pola yang sama dengan
        // `VPNSubscriptionSource`/`AppSettings`).
        sources = value(.sources, [])
        settings = value(.settings, AppSettings())
        favorites = value(.favorites, [])
        split = value(.split, SplitTunnelConfig())
        macHistory = value(.macHistory, [])
        nodes = (try? c.decodeIfPresent([ProxyNode].self, forKey: .nodes)) ?? nil
        ping = (try? c.decodeIfPresent([String: PingResult].self, forKey: .ping)) ?? nil
    }

    /// Arsip ini dibuat app versi yang bisa dibaca build ini?
    ///
    /// Format 0 = arsip tangan/versi awal: diterima apa adanya.
    public var isReadable: Bool { format <= Self.formatVersion }

    // MARK: - Envelope

    /// JSON siap tulis ke disk (stabil untuk diff: key diurutkan).
    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(self)
    }

    /// Baca arsip; `nil` bila JSON rusak atau formatnya lebih baru.
    public static func decode(_ data: Data) -> ConfigArchive? {
        guard let a = try? JSONDecoder().decode(ConfigArchive.self, from: data) else { return nil }
        return a.isReadable ? a : nil
    }
}
