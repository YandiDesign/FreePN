import Foundation
import Combine

/// State Split Tunneling: konfigurasi aktif, profil tersimpan, dan riwayat
/// perubahan aturan.
///
/// D110: dipisah dari `AppState` dengan pola yang sama seperti `ServerCatalog`
/// (D109). Ia memiliki penyimpanannya sendiri (`split.json`,
/// `split_profiles.json`) dan menulis riwayat lewat `SplitChangeLog`.
/// `AppState` meneruskan perubahannya lewat relay, jadi seluruh view tetap
/// memakai `state.split`, `state.splitProfiles`, `state.splitChanges` seperti
/// sebelumnya.
@MainActor
public final class SplitStore: ObservableObject {
    @Published public var split = SplitTunnelConfig()
    @Published public var profiles: [SplitProfile] = []
    @Published public var changes: [SplitChangeLog.Entry] = []

    private let splitStore = JSONStore<SplitTunnelConfig>(filename: "split.json")
    private let profilesStore = JSONStore<[SplitProfile]>(filename: "split_profiles.json")

    public init() {
        // Riwayat dibaca sinkron dan kecil (maks 100 entri, ~30 KB).
        // Tidak lewat jalur hidrasi async seperti store lain karena panel log
        // di Split Tunneling bisa terbuka sebelum hidrasi selesai, dan log
        // yang setengah muncul lebih membingungkan daripada yang telat 1 frame.
        changes = SplitChangeLog.load()
    }

    /// Muat split + profil dari disk (dipanggil dari hidrasi `AppState`).
    ///
    /// Keduanya dimuat paralel; pemanggil boleh menunggu dua-duanya sekaligus.
    public func load() async {
        async let cfg = splitStore.loadAsync(defaultValue: SplitTunnelConfig())
        async let profs = profilesStore.loadAsync(defaultValue: [SplitProfile]())
        split = await cfg
        profiles = await profs
    }

    public func saveSplit() { splitStore.save(split) }
    public func saveProfiles() { profilesStore.save(profiles) }

    /// Catat satu perubahan aturan split.
    ///
    /// `isDomain` menentukan ENTRI mana yang dipakai, bukan memodifikasi
    /// entri: satu perubahan domain dan satu perubahan app punya teks
    /// penjelasan berbeda, jadi keduanya harus dibedakan sejak awal.
    public func recordChange(appName: String, bundlePath: String,
                             mode: SplitMode = .exclusive,
                             action: SplitChangeLog.Action,
                             isDomain: Bool = false) {
        let entry = SplitChangeLog.Entry(appName: appName, bundlePath: bundlePath,
                                         mode: mode, action: action, isDomain: isDomain)
        changes.append(entry)
        if changes.count > SplitChangeLog.limit {
            changes.removeFirst(changes.count - SplitChangeLog.limit)
        }
        SplitChangeLog.save(changes)
    }

    /// Simpan keadaan split saat ini sebagai profil bernama.
    ///
    /// Nama yang sama (tanpa peduli huruf besar/kecil) MENGGANTI profil lama:
    /// dua profil bernama sama tidak bisa dibedakan di daftar dan salah satunya
    /// selalu tak terjangkau.
    @discardableResult
    public func saveProfile(name: String) -> SplitProfile? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let profile = SplitProfile(name: trimmed, config: split)
        profiles.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        profiles.append(profile)
        saveProfiles()
        return profile
    }

    public func deleteProfile(id: UUID) {
        profiles.removeAll { $0.id == id }
        saveProfiles()
    }
}
