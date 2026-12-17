import Foundation
import SwiftUI

/// Helper lokalisasi untuk string non-SwiftUI (notifikasi, menu bar, error helper).
/// UI SwiftUI memakai Text(LocalizedStringKey) + NSLocalizedString agar live tanpa restart.
public enum L10n {
    public static func string(_ key: String, comment: String = "") -> String {
        return NSLocalizedString(key, comment: comment)
    }

    public static func formatted(_ key: String, _ args: CVarArg...) -> String {
        let fmt = NSLocalizedString(key, comment: "")
        return String(format: fmt, arguments: args)
    }

    /// Identifier bahasa Apple untuk UserDefaults AppleLanguages (live tanpa restart).
    public static func appleLanguages(for language: AppLanguage) -> [String]? {
        switch language {
        case .system: return nil
        case .id: return ["id"]
        case .en: return ["en"]
        }
    }
}

/// Formatter "2 jam lalu" yang dipakai bersama.
///
/// `RelativeDateTimeFormatter` adalah salah satu inisialisasi Foundation
/// termahal yang ada (ia membangun objek ICU di balik layar). Sempat dibuat
/// baru di dalam `body` — dan untuk_sources_ satu formatter per BARIS tabel,
/// tiap beberapa detik saat app digambar ulang.
///
/// Sekarang hanya ada satu per (locale, gaya satuan), dibuat sekali lalu
/// dipakai ulang. `NSDateFormatter` tidak thread-safe untuk disetel ulang
/// sambil dipakai, jadi dictionary-nya dijaga lock dan formatter-nya TIDAK
/// pernah dimodifikasi setelah dibuat (D61).
public enum RelativeDate {
    private static var cache: [String: RelativeDateTimeFormatter] = [:]
    private static let lock = NSLock()

    /// Bahasa yang SEDANG dipakai UI.
    ///
    /// Diambil dari bundle, bukan dari setelan: setelan bahasa baru berlaku
    /// setelah app dijalankan ulang, jadi selama satu sesi bundle-lah yang
    /// menentukan teks yang tampil. Formatter yang mengikuti setelan
    /// sementara UI belum berganti menghasilkan layar campuran
    /// ("Disegarkan 1 month ago").
    private static var activeLocale: Locale {
        Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    }

    private static func formatter(full: Bool) -> RelativeDateTimeFormatter {
        let locale = activeLocale
        let key = "\(locale.identifier)#\(full ? "full" : "short")"
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        let f = RelativeDateTimeFormatter()
        f.locale = locale
        if full { f.unitsStyle = .full }
        cache[key] = f
        return f
    }

    /// "2 jam lalu" / "2 hours ago" — gaya ringkas.
    public static func string(for date: Date) -> String {
        formatter(full: false).localizedString(for: date, relativeTo: Date())
    }

    /// Versi `unitsStyle = .full`.
    public static func stringFull(for date: Date) -> String {
        formatter(full: true).localizedString(for: date, relativeTo: Date())
    }
}
