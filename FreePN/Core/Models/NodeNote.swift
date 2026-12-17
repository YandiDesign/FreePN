import Foundation

/// Catatan dan tag bebas milik satu server, disimpan TERPISAH dari `ProxyNode`.
///
/// Kenapa terpisah: `ProxyNode.id` adalah hash isi node (host/port/kredensial),
/// jadi memperbaiki satu field saja sudah menghasilkan id baru. Kalau catatan
/// disimpan DI DALAM node, catatan itu ikut hilang setiap kali node diperbaiki.
/// Dengan peta terpisah, yang tertinggal hanya catatan untuk id lama yang
/// memang sudah tidak ada.
///
/// Konsekuensinya sama seperti favorit: catatan menempel pada IDENTITAS node,
/// bukan pada baris yang kebetulan sedang tampil.
public struct NodeNote: Codable, Hashable {
    public var note: String
    public var tags: [String]

    public init(note: String = "", tags: [String] = []) {
        self.note = note
        self.tags = NodeNote.normalizedTags(tags)
    }

    public var isEmpty: Bool {
        note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && tags.isEmpty
    }

    /// Batas tag per node. Cukup untuk mengelompokkan, bukan mengganti sumber.
    public static let tagLimit = 8
    public static let tagLengthLimit = 24

    /// Tag yang sudah dinormalkan: dipangkas, huruf kecil, tanpa duplikat,
    /// maksimal `tagLimit`, tiap tag maksimal `tagLengthLimit` karakter.
    ///
    /// Murni & nonisolated supaya bisa diuji. Huruf kecil dipilih supaya
    /// "Rumah" dan "rumah" tidak jadi dua kelompok berbeda saat difilter.
    public static func normalizedTags(_ raw: [String]) -> [String] {
        var out: [String] = []
        for t in raw {
            let v = t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !v.isEmpty, !out.contains(v) else { continue }
            out.append(String(v.prefix(tagLengthLimit)))
            if out.count >= tagLimit { break }
        }
        return out
    }

    /// Pecah input bebas "a, b; a" menjadi tag ternormalisasi.
    public static func parseTags(_ raw: String) -> [String] {
        normalizedTags(raw.split(whereSeparator: { $0 == "," || $0 == ";" }).map(String.init))
    }
}
