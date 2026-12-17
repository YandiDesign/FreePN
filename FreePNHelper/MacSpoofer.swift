import Foundation

/// Alamat MAC asli per interface, disimpan di berkas milik ROOT.
///
/// Kenapa di helper dan bukan di app: macOS (terutama Apple Silicon) sering
/// tidak mengungkap MAC keras ke proses user biasa, jadi app tidak punya angka
/// asli untuk "dikembalikan". Helper yang melakukan perubahan, jadi helper
/// juga yang mencatat nilai sebelumnya.
///
/// Berkasnya root-owned (0600) supaya user biasa tidak bisa memalsukan
/// "alamat asli" lalu meminta helper menulisnya sebagai root.
final class MACOriginals {
    static let path = "/Library/Application Support/FreePN/mac-originals.json"

    private var map: [String: String] = [:]
    private let lock = NSLock()

    init() {
        let data = try? Data(contentsOf: URL(fileURLWithPath: Self.path))
        map = data.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// Alamat yang tercatat SEBELUM interface ini pertama kali diubah.
    func original(for iface: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return map[iface]
    }

    /// Catat alamat saat ini sebagai "asli" bila belum ada catatan.
    ///
    /// Hanya yang PERTAMA kali disimpan: setelah MAC diubah, `current` sudah
    /// nilai palsu — menimpanya berarti kehilangan satu-satunya jejak asli.
    func remember(iface: String, mac: String) {
        guard Validators.isValidMACFormat(mac) else { return }
        lock.lock(); defer { lock.unlock() }
        guard map[iface] == nil else { return }
        map[iface] = mac.lowercased()
        saveLocked()
    }

    private func saveLocked() {
        let dir = (Self.path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(map) else { return }
        let url = URL(fileURLWithPath: Self.path)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: Self.path)
    }
}

/// MAC spoofing HANYA di helper, array argumen (tanpa shell string).
final class MacSpoofer {
    var lastError: String = ""

    func current(of iface: String) -> String? {
        guard Validators.isValidInterface(iface) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        p.arguments = [iface]
        let pipe = Pipe(); p.standardOutput = pipe
        do { try p.run(); p.waitUntilExit() } catch { return nil }
        let txt = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in txt.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("ether ") { return t.replacingOccurrences(of: "ether ", with: "").components(separatedBy: " ").first }
        }
        return nil
    }

    /// ifconfig <iface> ether <mac>; Wi-Fi: matikan radio sebentar via networksetup.
    func set(iface: String, mac: String) -> Bool {
        guard Validators.isValidInterface(iface), Validators.isValidMACFormat(mac) else {
            lastError = "invalid input"; return false
        }
        // Coba matikan Wi-Fi bila interface adalah Wi-Fi (abaikan gagal untuk Ethernet).
        _ = run("/usr/sbin/networksetup", ["-setairportpower", iface, "off"])
        let ok = run("/sbin/ifconfig", [iface, "ether", mac])
        _ = run("/usr/sbin/networksetup", ["-setairportpower", iface, "on"])
        // Baca ulang & bandingkan — jangan diam-diam dianggap berhasil.
        Thread.sleep(forTimeInterval: 1.0)
        if let cur = current(of: iface), cur.lowercased() == mac.lowercased() { return true }
        if !ok { return false }
        lastError = "verify failed: got \(current(of: iface) ?? "?")"
        return false
    }

    @discardableResult
    private func run(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run(); p.waitUntilExit() } catch { lastError = error.localizedDescription; return false }
        return p.terminationStatus == 0
    }
}
