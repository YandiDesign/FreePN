import Foundation
import Darwin

/// Pembaca database GeoIP **GeoLite2 City** (MaxMind, EULA; GeoNames CC BY 4.0).
///
/// Format biner `geoip-country.bin`, dibuat oleh `scripts/build-geolite2.py`:
///
///     magic  8 byte  "FPNGEO02" atau "FPNGEO03"
///     count  4 byte  UInt32 BE
///     ncodes 2 byte  UInt16 BE
///     codes  ncodes x 2 byte   — kode negara ASCII, terurut
///     record 11 byte, fixed    — startIP UInt32 BE | span UInt16 BE
///                                  | lat UInt16 BE | lng UInt16 BE | idx UInt8
///
/// Format 3 menambahkan, setelah record IPv4:
///
///     count6  4 byte  UInt32 BE
///     record6 18 byte, fixed   — startIP 16 byte BE | plen UInt8 | idx UInt8
///
/// Record **fixed-width** supaya pencarian dilakukan langsung di berkas yang
/// di-memory-map (stride 11 / 18). Tidak ada jutaan record yang dimuat ke RAM —
/// yang dipegang Swift hanya byte-nya sendiri, dan OS bisa evict halaman yang
/// sudah lama tidak disentuh.
///
/// Pencarian: "record terakhir dengan `start <= ip`", lalu **verifikasi `ip`
/// masih di dalam span**. Verifikasi wajib: tanpa itu, IP yang jatuh di celah
/// (blok privat 10/8, 192.168/16 — tidak ada di GeoLite2) akan mewarisi data
/// record sebelumnya. Test menangkap 192.168.1.1 -> "ML" (Mali) sebelum
/// span disimpan.
///
/// Koordinat skala 1/128 derajat (~870 m) — jauh di bawah satu piksel peta
/// dunia selebar ~300 pt, jadi penghematan 2 byte per record tidak terlihat.
///
/// Sepenuhnya **offline**: tidak ada panggilan jaringan. Pembaca GeoIP bawaan
/// DotMap memanggil ipwho.is / ipinfo.io; di sini lokasi server dibaca dari
/// database sendiri, jadi tidak ada IP user yang keluar dari mesin.
///
/// ⚠️ Batas lisensi (GeoLite2 EULA §5): data ini tidak boleh dipakai untuk
/// menemukan rumah, orang, atau alamat jalan tertentu. Yang ditampilkan hanya
/// negara dan koordinat kota server — jauh di atas level itu.
public enum GeoIP {
    /// Format 2: IPv4 saja. Format 3: IPv4 + tabel IPv6.
    private static let magic2 = Array("FPNGEO02".utf8)
    private static let magic3 = Array("FPNGEO03".utf8)
    private static let recordSize = 11
    /// Record IPv6: 16 byte start | 1 byte prefix length | 1 byte idx.
    ///
    /// Prefix length menggantikan `span` milik IPv4: jarak satu blok IPv6 bisa
    /// 2^96 alamat, tidak muat di 16 bit. Dari prefix length, batas atas blok
    /// dihitung, bukan disimpan.
    ///
    /// Tidak ada koordinat: tabel IPv6 sengaja hanya tingkat negara per /32
    /// (lihat scripts/build-geolite2.py). Pin peta memakai centroid negara.
    private static let record6Size = 18

    public static let resourceName = "geoip-country"

    /// Hasil lookup satu alamat.
    public struct Record: Equatable {
        public let ip: String
        /// Kode ISO alpha-2; `nil` bila IP di luar database (mis. blok privat).
        public let country: String?
        /// Koordinat kota; `nil` bila record tidak punya lokasi.
        public let latitude: Double?
        public let longitude: Double?
    }

    // MARK: - Keadaan
    private static var blob: Data?
    private static var codes: [String] = []
    private static var count = 0
    private static var recordsOffset = 0
    /// Tabel IPv6 (format 3). Nol untuk format 2.
    private static var count6 = 0
    private static var records6Offset = 0
    private static var attempted = false
    private static var available = false
    private static let lock = NSLock()

    /// Pasang blob database dalam format yang sama persis dengan berkas asli.
    /// Dipakai oleh `load()` sekaligus test — jadi test benar-benar melewati
    /// decoder yang sama, bukan jalur khusus.
    @discardableResult
    static func install(blob newBlob: Data) -> Bool {
        let ok = parse(newBlob)
        lock.lock()
        blob = ok ? newBlob : nil
        attempted = true
        available = ok
        lock.unlock()
        return ok
    }

    /// Buang cache (test).
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        blob = nil; codes = []; count = 0; recordsOffset = 0
        count6 = 0; records6Offset = 0
        attempted = false; available = false
    }

    /// Validasi header + kode negara. Tubuh record dibaca malas saat lookup.
    private static func parse(_ data: Data) -> Bool {
        guard data.count > 14 else { return false }
        let head = [UInt8](data.prefix(8))
        let isV3 = head == magic3
        guard head == magic2 || isV3 else { return false }
        let n = Int(data[8]) << 24 | Int(data[9]) << 16 | Int(data[10]) << 8 | Int(data[11])
        let nc = Int(data[12]) << 8 | Int(data[13])
        guard n > 0, nc > 0 else { return false }
        let off = 14 + nc * 2
        guard off + n * recordSize <= data.count else { return false }
        var newCount6 = 0
        var newOff6 = 0
        if isV3 {
            let afterV4 = off + n * recordSize
            guard afterV4 + 4 <= data.count else { return false }
            newCount6 = Int(data[afterV4]) << 24 | Int(data[afterV4 + 1]) << 16
                       | Int(data[afterV4 + 2]) << 8 | Int(data[afterV4 + 3])
            newOff6 = afterV4 + 4
            if newCount6 > 0 {
                guard newOff6 + newCount6 * record6Size <= data.count else { return false }
            }
        }

        var newCodes: [String] = []
        newCodes.reserveCapacity(nc)
        let bytes = [UInt8](data.prefix(off))
        for i in 0..<nc {
            newCodes.append(String(UnicodeScalar(bytes[14 + i * 2]))
                            + String(UnicodeScalar(bytes[15 + i * 2])))
        }
        lock.lock()
        codes = newCodes
        count = n
        recordsOffset = off
        count6 = newCount6
        records6Offset = newOff6
        lock.unlock()
        return true
    }

    /// Muat database dari bundle. Aman dipanggil berulang.
    @discardableResult
    public static func load() -> Bool {
        lock.lock()
        if attempted { let ok = available; lock.unlock(); return ok }
        lock.unlock()

        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "bin"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            install(blob: Data())
            return false
        }
        return install(blob: data)
    }

    // MARK: - Pencarian

    /// Lookup satu alamat IPv4 ATAU IPv6. Mengembalikan record dengan negara &
    /// koordinat `nil` bila IP tidak ada di database.
    ///
    /// Murni, nonisolated, thread-safe.
    public static func lookup(_ ip: String) -> Record? {
        if let value = ipv4Value(ip) { return lookup4(ip, value) }
        if let bytes = ipv6Bytes(ip) { return lookup6(ip, bytes) }
        return nil
    }

    private static func lookup4(_ ip: String, _ value: UInt32) -> Record? {
        if !load() { return nil }

        lock.lock()
        let data = blob, n = count, off = recordsOffset, cs = codes
        lock.unlock()
        guard let data = data, n > 0 else { return nil }

        // Binary search: indeks terakhir dengan start <= value.
        var lo = 0, hi = n - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if start(of: mid, in: data, off: off) <= value { found = mid; lo = mid + 1 }
            else { hi = mid - 1 }
        }
        guard found >= 0 else {
            return Record(ip: ip, country: nil, latitude: nil, longitude: nil)
        }
        // Verifikasi rentang: ip harus masih di dalam span record ini.
        let s = start(of: found, in: data, off: off)
        let span = span(of: found, in: data, off: off)
        guard value <= s + span else {
            return Record(ip: ip, country: nil, latitude: nil, longitude: nil)
        }
        let base = off + found * recordSize
        let lat = coord(data[base + 6], data[base + 7], bias: 90.0)
        let lng = coord(data[base + 8], data[base + 9], bias: 180.0)
        let idx = Int(data[base + 10])
        return Record(ip: ip,
                      country: idx < cs.count ? cs[idx] : nil,
                      latitude: lat, longitude: lng)
    }

    /// Lookup IPv6 (tabel kedua di format 3).
    ///
    /// Record IPv6 menyimpan prefix length, bukan span: satu blok IPv6 bisa
    /// berisi 2^96 alamat. Verifikasi "IP masih di blok ini" dilakukan dengan
    /// mencocokkan `plen` bit pertama, bukan menghitung batas atas.
    private static func lookup6(_ ip: String, _ value: [UInt8]) -> Record? {
        if !load() { return nil }
        lock.lock()
        let data = blob, n = count6, off = records6Offset, cs = codes
        lock.unlock()
        guard let data = data, n > 0 else {
            return Record(ip: ip, country: nil, latitude: nil, longitude: nil)
        }

        // last record dengan start <= value (perbandingan leksikografis).
        // Dibandingkan langsung dari `Data` dengan offset — tidak ada salinan
        // 16 byte per langkah pencarian seperti kalau slice dibuat dulu.
        func compareStart(_ i: Int, _ v: [UInt8]) -> Int {
            let base = off + i * record6Size
            for k in 0..<16 {
                let b = data[base + k]
                if b != v[k] { return b < v[k] ? -1 : 1 }
            }
            return 0
        }
        var lo = 0, hi = n - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if compareStart(mid, value) <= 0 { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0 else {
            return Record(ip: ip, country: nil, latitude: nil, longitude: nil)
        }
        let base = off + found * record6Size
        let plen = Int(data[base + 16])
        guard prefixMatches(data, base: base, plen: plen, value: value) else {
            return Record(ip: ip, country: nil, latitude: nil, longitude: nil)
        }
        let idx = Int(data[base + 17])
        return Record(ip: ip,
                      country: idx < cs.count ? cs[idx] : nil,
                      // Tabel IPv6 tidak menyimpan koordinat: satu /32 bisa
                      // mencakup banyak kota, jadi angka kota tunggal justru
                      // menyesatkan. Pemanggil memakai centroid negara.
                      latitude: nil, longitude: nil)
    }

    /// `plen` bit pertama record sama dengan `plen` bit pertama alamat?
    private static func prefixMatches(_ data: Data, base: Int, plen: Int, value: [UInt8]) -> Bool {
        guard plen >= 0, plen <= 128 else { return false }
        let full = plen / 8
        for i in 0..<full where data[base + i] != value[i] { return false }
        let rem = plen % 8
        if rem != 0 {
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rem))
            if (data[base + full] & mask) != (value[full] & mask) { return false }
        }
        return true
    }

    private static func start(of i: Int, in data: Data, off: Int) -> UInt32 {
        let b = off + i * recordSize
        return UInt32(data[b]) << 24 | UInt32(data[b + 1]) << 16
             | UInt32(data[b + 2]) << 8 | UInt32(data[b + 3])
    }

    private static func span(of i: Int, in data: Data, off: Int) -> UInt32 {
        let b = off + i * recordSize + 4
        return UInt32(data[b]) << 8 | UInt32(data[b + 1])
    }

    /// UInt16 -> derajat: nilai disimpan sebagai (derajat + bias) * 128.
    private static func coord(_ hi: UInt8, _ lo: UInt8, bias: Double) -> Double {
        let units = Double(UInt16(hi) << 8 | UInt16(lo))
        return units / 128.0 - bias
    }

    /// Kode negara saja (bentuk yang dipakai parser).
    public static func countryCode(forIPv4 ip: String) -> String? {
        lookup(ip)?.country
    }

    /// Kode negara untuk IP literal (IPv4 atau IPv6). Hostname → `nil`:
    /// resolusi DNS adalah I/O, pemanggil yang butuh itu memakai
    /// `GeoIPResolver`.
    public static func countryCode(for hostOrIP: String) -> String? {
        guard isIPLiteral(hostOrIP) else { return nil }
        return lookup(hostOrIP)?.country
    }

    // MARK: - Parsing alamat (murni, bisa diuji)

    /// Ubah "1.2.3.4" jadi UInt32, atau `nil` kalau bukan IPv4 v4.
    ///
    /// Ditulis manual, bukan lewat `inet_pton`, supaya bisa diuji tanpa
    /// pointer dan tanpa Foundation network.
    public static func ipv4Value(_ s: String) -> UInt32? {
        var parts = [UInt32]()
        parts.reserveCapacity(4)
        var acc: UInt32?
        for scalar in s.unicodeScalars {
            if scalar == "." {
                guard let v = acc else { return nil }
                parts.append(v)
                if parts.count > 3 { return nil }
                acc = nil
                continue
            }
            guard scalar.value >= 48, scalar.value <= 57 else { return nil }
            let digit = UInt32(scalar.value - 48)
            if let a = acc {
                let next = a * 10 + digit
                guard next <= 255 else { return nil }   // tolak overflow / > 3 digit
                acc = next
            } else {
                acc = digit
            }
        }
        guard parts.count == 3, let last = acc else { return nil }
        parts.append(last)
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }

    public static func isIPv4Literal(_ s: String) -> Bool {
        ipv4Value(s) != nil
    }

    /// 16 byte alamat IPv6, atau `nil` kalau `s` bukan literal IPv6.
    public static func ipv6Bytes(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        guard s.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    public static func isIPv6Literal(_ s: String) -> Bool {
        ipv6Bytes(s) != nil
    }

    /// IPv4 ATAU IPv6 literal? Database format 3 memuat keduanya; format 2
    /// hanya IPv4 (lookup IPv6 di sana mengembalikan record kosong, bukan salah).
    public static func isIPLiteral(_ s: String) -> Bool {
        isIPv4Literal(s) || isIPv6Literal(s)
    }

    /// Kebalikan dari `ipv4Value`: `in_addr` -> "1.2.3.4", dipakai setelah
    /// resolusi DNS yang mengembalikan `in_addr`, bukan string.
    public static func formatIPv4(_ addr: in_addr) -> String {
        let v = UInt32(bigEndian: addr.s_addr)
        return "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
    }
}