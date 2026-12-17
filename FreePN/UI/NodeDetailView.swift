import SwiftUI
import AppKit

/// Sheet detail satu server: identitas, endpoint, sumber, riwayat latensi,
/// sebab gagal terakhir, dan aksi cepat.
///
/// Kenapa sheet terpisah, bukan baris tabel yang lebih lebar: detail ini
/// (transport, TLS, riwayat) tidak muat di satu baris tanpa menghilangkan
/// kolom lain yang justru dipakai untuk memindai 16.000 server.
struct NodeDetailView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    let node: ProxyNode

    private var result: PingResult? { state.ping[node.id] }
    private var isFavorite: Bool { state.favorites.contains(node.id) }

    /// Buffer catatan: disimpan hanya saat user menekan Simpan, supaya
    /// mengetik tidak menulis berkas di setiap huruf.
    @State private var noteDraft = ""
    @State private var tagsDraft = ""

    private var parsedTags: [String] { NodeNote.parseTags(tagsDraft) }

    private var isNoteDirty: Bool {
        let saved = state.nodeNotes[node.id]
        return noteDraft.trimmingCharacters(in: .whitespacesAndNewlines) != (saved?.note ?? "")
            || parsedTags != (saved?.tags ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            infoRows
            historyCard
            notesCard
            if let why = result?.failure {
                failureRow(why)
            }
            Spacer(minLength: 0)
            actions
        }
        .padding(24)
        .frame(minWidth: 540, minHeight: 440)
        .freepnBackdrop()
        .onAppear {
            let saved = state.nodeNotes[node.id]
            noteDraft = saved?.note ?? ""
            tagsDraft = (saved?.tags ?? []).joined(separator: ", ")
        }
    }

    // MARK: - Bagian

    private var header: some View {
        HStack(spacing: 12) {
            Text(CountryInfer.flagEmoji(for: node.countryCode))
                .font(.system(size: 26))
            VStack(alignment: .leading, spacing: 3) {
                Text(node.name)
                    .font(Theme.screenTitle)
                    .foregroundColor(Palette.textPrimary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    ProtocolBadge(node.proto)
                    Text(L10n.string("node_detail_source"))
                        .font(Theme.font(.caption))
                        .foregroundColor(Palette.textTertiary)
                    Text(state.sourceName(for: node.sourceID))
                        .font(Theme.font(.caption))
                        .foregroundColor(Palette.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button {
                if isFavorite { state.favorites.remove(node.id) } else { state.favorites.insert(node.id) }
                state.persist(onlyFavorites: true)
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.system(size: 15 * Theme.uiScale, weight: .medium))
                    .foregroundColor(isFavorite ? Palette.warning : Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .help(Text(isFavorite ? "action_unfavorite" : "action_favorite"))
            Button("action_close") { dismiss() }
                .buttonStyle(SecondaryButtonStyle())
                .focusable(false)
        }
    }

    private var infoRows: some View {
        VStack(spacing: 0) {
            infoRow("node_detail_endpoint", value: node.endpoint(includePort: true), mono: true) {
                copyToPasteboard(node.endpoint(includePort: true))
            }
            Hairline()
            infoRow("node_detail_country",
                    value: CountryInfer.displayName(for: node.countryCode)
                        ?? node.countryCode ?? "—")
            Hairline()
            infoRow("node_detail_protocol",
                    value: [node.proto.badgeTitle, node.cipher, node.flow]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
            if node.transport != .tcp {
                Hairline()
                infoRow("node_detail_transport",
                        value: [node.transport.rawValue, node.transportPath ?? ""]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
            }
            if let tls = node.tls, tls.enabled {
                Hairline()
                infoRow("node_detail_tls", value: tlsSummary(tls))
            }
        }
    }

    /// Ringkasan TLS yang jujur: hanya hal yang benar-benar dikonfigurasi.
    private func tlsSummary(_ tls: TLSOptions) -> String {
        var parts: [String] = []
        parts.append(tls.isReality ? "REALITY" : "TLS")
        if let sni = tls.sni, !sni.isEmpty { parts.append("SNI \(sni)") }
        if let alpn = tls.alpn, !alpn.isEmpty { parts.append("ALPN \(alpn.joined(separator: ","))") }
        if tls.allowInsecure { parts.append("insecure") }
        return parts.joined(separator: " · ")
    }

    private func infoRow(_ titleKey: String, value: String, mono: Bool = false,
                         copy: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            Text(L10n.string(titleKey))
                .font(Theme.font(.caption))
                .foregroundColor(Palette.textTertiary)
                .frame(width: 130, alignment: .leading)
            Text(verbatim: value)
                .font(mono ? Theme.font(.callout, design: .monospaced) : Theme.font(.callout))
                .foregroundColor(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let copy {
                Button(action: copy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11 * Theme.uiScale))
                        .foregroundColor(Palette.textTertiary)
                }
                .buttonStyle(.plain)
                .help(Text("action_copy_link"))
            }
        }
        .padding(.vertical, 8)
    }

    // MARK: - Riwayat latensi

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 12 * Theme.uiScale, weight: .semibold))
                    .foregroundColor(Palette.mint)
                Text(L10n.string("node_detail_history"))
                    .font(Theme.cardTitle)
                    .foregroundColor(Palette.textPrimary)
                Spacer(minLength: 0)
                if let h = result?.history, !h.isEmpty {
                    Text(L10n.formatted("node_detail_stats", h.min() ?? 0,
                                        h.reduce(0, +) / h.count, h.max() ?? 0))
                        .font(Theme.font(.caption, design: .monospaced))
                        .foregroundColor(Palette.textTertiary)
                }
            }
            if let h = result?.history, !h.isEmpty {
                historyBars(h)
            } else {
                Text("node_detail_no_history")
                    .font(Theme.font(.callout))
                    .foregroundColor(Palette.textTertiary)
            }
        }
        .padding(14)
        .freepnCard()
    }

    private func historyBars(_ history: [Int]) -> some View {
        let fractions = Self.barFractions(history)
        return HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(fractions.enumerated()), id: \.offset) { i, f in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(LinearGradient(colors: [Palette.mint, Palette.mintDim],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(maxWidth: .infinity)
                    .frame(height: 8 + 52 * f)
                    .help(Text(verbatim: "\(history[i]) ms"))
            }
        }
        .frame(height: 64, alignment: .bottom)
        .animation(.easeOut(duration: 0.2), value: history)
    }

    /// Tinggi relatif tiap sampel (0,05…1) terhadap sampel terbesar.
    ///
    /// Murni supaya bisa diuji tanpa merender. Lantai 0,05 membuat sampel
    /// sangat kecil tetap terlihat sebagai bar tipis, bukan hilang.
    nonisolated static func barFractions(_ history: [Int]) -> [Double] {
        guard let peak = history.max(), peak > 0 else {
            return history.map { _ in 0.05 }
        }
        return history.map { max(0.05, min(1, Double(max(0, $0)) / Double(peak))) }
    }

    // MARK: - Catatan & tag

    /// Catatan bebas + tag untuk node ini, disimpan terpisah dari node.
    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .font(.system(size: 12 * Theme.uiScale, weight: .semibold))
                    .foregroundColor(Palette.mint)
                Text("node_note_title")
                    .font(Theme.cardTitle)
                    .foregroundColor(Palette.textPrimary)
                Spacer(minLength: 0)
                Button("action_save") { saveNote() }
                    .buttonStyle(SecondaryButtonStyle(active: isNoteDirty))
                    .disabled(!isNoteDirty)
            }
            TextField("", text: $noteDraft, prompt: Text("node_note_placeholder")
                .foregroundColor(Palette.textTertiary), axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.plain)
                .foregroundColor(Palette.textPrimary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.well))
            TextField("", text: $tagsDraft, prompt: Text("node_tags_placeholder")
                .foregroundColor(Palette.textTertiary))
                .textFieldStyle(.plain)
                .foregroundColor(Palette.textPrimary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.well))
            if !parsedTags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(parsedTags, id: \.self) { t in
                        Text(verbatim: "#\(t)")
                            .font(Theme.font(.caption2))
                            .foregroundColor(Palette.mint)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Palette.mint.opacity(0.12)))
                    }
                }
            }
        }
        .padding(14)
        .freepnCard()
    }

    private func saveNote() {
        state.setNote(id: node.id, note: noteDraft, tags: parsedTags)
    }

    // MARK: - Kegagalan & aksi

    private func failureRow(_ why: ProbeFailure) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(Palette.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string("node_detail_last_failure"))
                    .font(Theme.font(.caption))
                    .foregroundColor(Palette.textTertiary)
                Text(L10n.string("ping_log_failed_\(why.rawValue)"))
                    .font(Theme.font(.callout))
                    .foregroundColor(Palette.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Palette.warning.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Palette.warning.opacity(0.28), lineWidth: 1))
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                state.connect(node: node)
            } label: {
                Label("action_connect", systemImage: "power")
            }
            .buttonStyle(PrimaryButtonStyle())

            Button {
                Task { await state.pingOne(node) }
            } label: {
                Label("action_ping", systemImage: "speedometer")
            }
            .buttonStyle(SecondaryButtonStyle())

            Button {
                copyToPasteboard(ShareLinkEncoder.link(for: node))
            } label: {
                Label("action_copy_link", systemImage: "doc.on.doc")
            }
            .buttonStyle(SecondaryButtonStyle())

            Spacer(minLength: 0)
        }
    }

    private func copyToPasteboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
