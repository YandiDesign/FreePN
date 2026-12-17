import Foundation

/// Pemasang helper root SATU-KLIK (tanpa Terminal): user tinggal isi password
/// di dialog bawaan macOS (`osascript ... with administrator privileges`).
///
/// Cara kerja: app menulis skrip install lengkap ( paths sudah sh-quote ) ke
/// /tmp, lalu memintanya dijalankan sebagai root lewat SATU prompt password.
/// Sumber binary diambil dari DALAM bundle app (Resources/FreePNHelper +
/// Resources/sing-box) sehingga tidak tergantung folder build.
/// Gagal/cancel → error jelas (bukan macet); sukses → Health hijau.
public enum HelperInstaller {
    public static let label = "com.freepn.helper"
    public static let machService = "com.freepn.helper.xpc"
    public static let destDir = "/Library/PrivilegedHelperTools"
    public static let daemonPlist = "/Library/LaunchDaemons/com.freepn.helper.plist"
    /// Skrip staging ditulis di temp MILIK USER (`/var/folders/...`, mode 700
    /// per-user), BUKAN `/tmp`.
    ///
    /// Kenapa: skrip ini dijalankan sebagai ROOT lewat dialog password. Di
    /// `/tmp` (world-writable) proses lokal lain bisa menggantinya di antara
    /// "ditulis app" dan "dijalankan root" — TOCTOU yang berujung eksekusi
    /// kode sembarang sebagai root. Di temp milik user, hanya user sendiri
    /// yang bisa menyentuhnya.
    public static var stagingPath: String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("freepn-install-helper.sh").path
    }

    public enum InstallError: LocalizedError {
        case missingBundleFiles(String)
        case userCancelled
        case failed(String)
        public var errorDescription: String? {
            switch self {
            case .missingBundleFiles(let s): return "Missing bundle files: \(s)"
            case .userCancelled: return L10n.string("install_helper_cancelled")
            case .failed(let s): return s
            }
        }
    }

    /// Lokasi binary di dalam bundle (di-embed via "Embed Helper Binary").
    public static var bundledHelperURL: URL? {
        Bundle.main.url(forResource: "FreePNHelper", withExtension: nil)
    }
    public static var bundledCoreURL: URL? {
        Bundle.main.url(forResource: "sing-box", withExtension: nil)
    }

    /// Quote path ala shell: 'a'"'"'b'.
    public static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Skrip root lengkap sebagai string (pure — bisa di-unit-test).
    public static func installScript(helperSrc: String, coreSrc: String) -> String {
        let h = shQuote(helperSrc), c = shQuote(coreSrc)
        return """
        #!/bin/sh
        # FreePN helper installer (dijalankan sebagai root via dialog password macOS).
        set -e
        LABEL="\(label)"
        DEST="\(destDir)"
        PLIST="\(daemonPlist)"
        mkdir -p "$DEST"
        cp -f \(h) "$DEST/$LABEL"
        cp -f \(c) "$DEST/sing-box"
        chmod 755 "$DEST/$LABEL" "$DEST/sing-box"
        chown root:wheel "$DEST/$LABEL" "$DEST/sing-box"
        cat > "$PLIST" <<'PLIST_EOF'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>\(label)</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \t\t<string>\(destDir)/\(label)</string>
        \t</array>
        \t<key>MachServices</key>
        \t<dict>
        \t\t<key>\(machService)</key>
        \t\t<true/>
        \t</dict>
        \t<key>RunAtLoad</key>
        \t<true/>
        \t<key>KeepAlive</key>
        \t<false/>
        \t<key>StandardOutPath</key>
        \t<string>/var/log/freepn-helper.out.log</string>
        \t<key>StandardErrorPath</key>
        \t<string>/var/log/freepn-helper.err.log</string>
        </dict>
        </plist>
        PLIST_EOF
        chmod 644 "$PLIST"
        chown root:wheel "$PLIST"
        # Corey sendiri saja (dicocokkan lewat config-nya). 'pkill -x sing-box'
        # ikut membunuh sing-box milik tool VPN lain milik user (ClashX,
        # Surge, mihomo, …).
        pkill -f 'freepn/config.json' 2>/dev/null || true
        launchctl bootout system/"$LABEL" 2>/dev/null || true
        launchctl bootstrap system "$PLIST"
        sleep 1
        launchctl print system/"$LABEL" 2>&1 | grep -E "state|program" | head -n 4
        """
    }

    /// Tulis staging script, minta password via dialog macOS, jalankan sebagai root.
    public static func install() async throws -> String {
        guard let h = bundledHelperURL?.path, FileManager.default.isExecutableFile(atPath: h),
              let c = bundledCoreURL?.path, FileManager.default.isExecutableFile(atPath: c) else {
            throw InstallError.missingBundleFiles("FreePNHelper/sing-box")
        }
        try installScript(helperSrc: h, coreSrc: c)
            .write(toFile: stagingPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagingPath)
        // Jangan biarkan skrip root tertinggal di disk setelah dipakai.
        defer { try? FileManager.default.removeItem(atPath: stagingPath) }
        return try await runPrivileged(command: "sh \(shQuote(stagingPath))")
    }

    /// Satu-satunya titik yang menyentuh osascript (mudah di-mock/diuji logikanya).
    static func runPrivileged(command: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            // Path staging tanpa spasi; command sudah sh-quote di dalamnya.
            p.arguments = ["-e", "do shell script \"\(command)\" with administrator privileges"]
            let outPipe = Pipe(), errPipe = Pipe()
            p.standardOutput = outPipe; p.standardError = errPipe
            do { try p.run() } catch {
                cont.resume(throwing: InstallError.failed(error.localizedDescription)); return
            }
            let handle = ProcessHandle(p)
            // Semua penantian terjadi di queue latar: dialog password bisa
            // terbuka lama dan pemanggilnya (MainActor) tidak boleh beku.
            DispatchQueue.global().async {
                // BACA pipe SEMENTARA proses berjalan, lalu tunggu exit.
                // Versi lama `waitUntilExit()` dulu baru membaca: kalau
                // osascript menulis melebihi buffer pipe (~64 KB), anak
                // tertahan di write() dan waitUntilExit tidak pernah kembali
                // (pola deadlock yang sama dengan D61).
                let box = PipeOutput()
                let readers = DispatchGroup()
                for (pipe, isErr) in [(outPipe, false), (errPipe, true)] {
                    readers.enter()
                    DispatchQueue.global().async {
                        let data = pipe.fileHandleForReading.readDataToEndOfFile()
                        box.store(data, isErr: isErr)
                        readers.leave()
                    }
                }
                handle.process.waitUntilExit()
                readers.wait()
                let (outData, errData) = box.values
                let out = String(data: outData, encoding: .utf8) ?? ""
                let err = String(data: errData, encoding: .utf8) ?? ""
                let status = handle.process.terminationStatus
                Task { @MainActor in
                    if status == 0 {
                        cont.resume(returning: out.trimmingCharacters(in: .whitespacesAndNewlines))
                    } else if err.contains("-128") || err.localizedCaseInsensitiveContains("cancel") {
                        cont.resume(throwing: InstallError.userCancelled)
                    } else {
                        let msg = [err, out].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }.joined(separator: "\n")
                        cont.resume(throwing: InstallError.failed(msg.isEmpty ? "osascript exit \(status)" : msg))
                    }
                }
            }
        }
    }
}

/// Hasil dua pembaca pipe yang berjalan bersamaan (lihat `runPrivileged`).
private final class PipeOutput {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func store(_ data: Data, isErr: Bool) {
        lock.lock(); defer { lock.unlock() }
        if isErr { err = data } else { out = data }
    }

    var values: (Data, Data) {
        lock.lock(); defer { lock.unlock() }
        return (out, err)
    }
}

/// Pembungkus `Process` supaya bisa dipakai di closure `@Sendable`.
///
/// `Process` bukan Sendable. Di sini ia hanya dipakai SATU thread pada satu
/// waktu: `run()` di thread pemanggil, lalu `waitUntilExit()` dan
/// `terminationStatus` di queue latar yang sama. `@unchecked Sendable`
/// menyatakan jaminan itu secara eksplisit alih-alih membiarkan warning.
private final class ProcessHandle: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}
