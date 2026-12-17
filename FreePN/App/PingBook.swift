import Foundation
import Combine

/// Bookkeeping putaran ping: log, ringkasan, progres, pesan, dan penghitung.
///
/// D111: dipisah dari `AppState` dengan pola store yang sama seperti
/// `ServerCatalog` (D109) dan `SplitStore` (D110).
///
/// HASIL ping per node sengaja TETAP di `ServerCatalog`: cache turunan daftar
/// server (urutan, latensi terbaik, pratinjau) bergantung padanya, jadi
/// memindahkannya akan memaksa katalog menanyakan store lain setiap saat.
/// Yang pindah adalah keadaan SEKITAR pengujian, yang tidak memengaruhi daftar.
@MainActor
public final class PingBook: ObservableObject {
    /// Riwayat pengujian terakhir, dipotong oldest-first.
    ///
    /// Dipotong, bukan disimpan semua: satu putaran atas 20.000 node menulis
    /// 20.000 baris, dan log yang hanya muat satu putaran terakhir sudah cukup
    /// untuk menjawab "kenapa yang ini mati".
    @Published public private(set) var log: [PingLogEntry] = []

    /// Ringkasan putaran ping yang sedang berjalan / terakhir selesai.
    @Published public private(set) var summary: PingRunSummary? = nil

    /// Kemajuan Ping All (lihat `AppState.pingAll`).
    @Published public var progress = PingProgress()

    /// Pesan singkat saat Ping All tidak bisa jalan / berhenti karena budget.
    @Published public var notice: String? = nil

    /// True kalau Ping All sedang menguji subset (filter aktif), bukan semua.
    @Published public var scopeFiltered = false

    /// Ditetakkan `cancelPingAll()`. Tidak `@Published` karena tidak pernah
    /// dibaca view — hanya oleh loop refill `pingAllFast`, yang berjalan di
    /// actor ini juga.
    public var fastCancelled = false

    // Penghitung satu putaran.
    var runAlive = 0
    var runFailures: [ProbeFailure: Int] = [:]
    var runSkipped = 0

    /// Batas baris log. 1.000 cukup untuk satu putaran penuh tanpa membuat
    /// array tumbuh tanpa henti.
    public static let logLimit = 1_000

    /// Catat satu baris log, memotong yang paling lama kalau penuh.
    public func log(_ entry: PingLogEntry) {
        log.append(entry)
        if log.count > Self.logLimit {
            log.removeFirst(log.count - Self.logLimit)
        }
    }

    /// Catat peristiwa tingkat sesi — hal yang TIDAK terlihat di verdict per
    /// node ("core gagal start", "budget habis").
    public func logSession(_ message: String) {
        log(PingLogEntry(kind: .session, nodeName: message))
    }

    public func clear() {
        log.removeAll()
    }

    /// Mulai satu putaran: log lama dibuang, penghitung nol, ringkasan dibuka.
    ///
    /// Log lama memang dibuang (bukan ditumpuk): membandingkan dua putaran
    /// dengan konfigurasi berbeda (mis. target ping baru) hanya menghasilkan
    /// kesimpulan yang salah.
    public func beginRun(targetHost: String, mode: PingTarget, total: Int,
                         scopeFiltered: Bool) {
        clear()
        runAlive = 0
        runFailures = [:]
        runSkipped = 0
        notice = nil
        summary = PingRunSummary(startedAt: Date(), targetHost: targetHost, mode: mode)
        logSession(L10n.formatted("ping_log_run_start", targetHost))
        progress = PingProgress(isRunning: true, total: total)
        self.scopeFiltered = scopeFiltered
    }

    /// Tutup ringkasan putaran yang sedang berjalan.
    public func finishRun(tested: Int, rejectedByCore: Int, targetHost: String,
                          mode: PingTarget) {
        let notTested = max(0, progress.total - tested)
        summary = PingRunSummary(
            startedAt: summary?.startedAt ?? Date(),
            targetHost: targetHost,
            mode: mode,
            tested: tested,
            alive: runAlive,
            rejectedByCore: rejectedByCore,
            notTested: notTested,
            stoppedByBudget: notTested > 0,
            byFailure: runFailures)
        if tested > 0 {
            logSession(L10n.formatted("ping_log_run_done", runAlive, tested, targetHost))
        }
    }
}
