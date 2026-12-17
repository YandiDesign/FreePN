#!/usr/bin/env python3
"""
build-geolite2.py — GeoLite2-City.mmdb -> database biner ringkas untuk FreePN.

KENAPA BUKAN BUNDLE .mmdb LANGSUNG
  GeoLite2-City.mmdb ~48 MB dan aplikasi sudah 85 MB (mostly sing-box).
  Yang dipakai di aplikasi cuma tiga field: kode negara, koordinat kota,
  dan prefix jaringan. Sisanya (kota, zona waktu, nama dalam 5 bahasa, ISP)
  dibuang saat build.

HASIL (format 3, menambah tabel IPv6 di atas format 2)
  magic  8 byte  "FPNGEO03"
  count4 4 byte  UInt32 BE  — jumlah record IPv4
  ncodes 2 byte  UInt16 BE  — jumlah kode negara
  codes  ncodes x 2 byte    — kode negara ASCII, terurut (dipakai kedua tabel)
  record4 11 byte, FIXED width:
      startIP UInt32 BE | span UInt16 BE | lat UInt16 BE | lng UInt16 BE | idx UInt8
  count6 4 byte  UInt32 BE  — jumlah record IPv6
  record6 18 byte, FIXED width:
      startIP 16 byte BE | plen UInt8 | idx UInt8

  IPv6 sengaja KASAR (negara per /32, tanpa koordinat):
  trie MaxMind berbagi subtree antar-kedalaman (DAG), jadi enumerasi penuh
  menghasilkan 12,7 juta blok IPv6 (~292 MB) untuk data kota. Itu tidak
  mungkin dibundel. Yang disimpan: satu record per /32 berisi negara yang
  mendominasi (berbobot jumlah alamat), sehingga bendera negara tetap benar
  dan pin peta jatuh ke centroid negara (kota memang tidak bisa dijamin di
  level /32). Tabel IPv4 tetap presisi kota seperti sebelumnya.

LISENSI
  GeoLite2 EULA mewajibkan atribusi ke MaxMind (§3) dan pembaruan <= 30
  hari (§6.3); §5 melarang memakai data ini untuk menemukan rumah/orang/
  alamat jalan tertentu. Data GeoNames di dalamnya CC BY 4.0.
  Lihat DECISIONS.md D55.

  Pembaca MMDB memakai paket `maxminddb` (Apache-2.0) — HANYA saat build,
  tidak masuk ke aplikasi.

PAKAI
  python3 -m pip install maxminddb
  scripts/build-geolite2.py /path/GeoLite2-City.mmdb [--out PATH]
"""
import argparse
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "FreePN", "Resources", "geoip-country.bin")

MAGIC = b"FPNGEO03"
COORD_SCALE = 128.0
MAX_SPAN = 0xFFFF

# Sanity check sebelum hasil dipakai massal: tiga IP yang negara &
# koordinatnya tidak mungkin berubah diam-diam.
PROBES = {
    "8.8.8.8": "US",
    "39.103.165.178": "CN",
    "154.90.39.63": "MY",
}


def coord_bytes(value: float, bias: float) -> bytes:
    units = int(round((value + bias) * COORD_SCALE))
    units = max(0, min(0xFFFF, units))
    return bytes(((units >> 8) & 0xFF, units & 0xFF))


def walk_tree(reader, node_count, root, max_depth, width):
    """Telusuri trie MaxMind (pohon saja, tanpa decode record) dan kembalikan
    daftar (start_int, prefix_len, pointer_record).

    `width` = lebar alamat dalam bit (32 untuk IPv4, 128 untuk IPv6). `start`
    HARUS digeser sejajar kiri ke lebar penuh: prefix 8 bit `0x0A` pada IPv4
    berarti 10.0.0.0, bukan 10. Tanpa pergeseran itu pencarian biner dan
    penggabungan rentang membandingkan angka yang tidak sejajar.
    """
    nets = []

    def walk(n, bits, depth):
        if depth >= max_depth:
            return
        for index in (0, 1):
            rec = reader._read_node(n, index)
            if rec == node_count:
                continue                        # tidak ada data
            plen = depth + 1
            if rec > node_count:
                # Prefix sepanjang `plen` bit adalah (bits << 1) | index —
                # BIT `index` HARUS ikut, kalau tidak `start` meleset satu
                # bit dan semua jaringan tampak tumpang tindih.
                nets.append(((((bits << 1) | index) << (width - plen)), plen, rec))
                continue
            walk(rec, (bits << 1) | index, depth + 1)

    walk(root, 0, 0)
    nets.sort()
    return nets


def decode_values(reader, fast, nets, address_cls):
    """Satu decode per POINTER (banyak jaringan berbagi satu record)."""
    import ipaddress
    by_pointer = {}
    for start, plen, ptr in nets:
        by_pointer.setdefault(ptr, start)
    decoded = {}
    for ptr, start in by_pointer.items():
        value = fast.get(str(address_cls(start)))
        if isinstance(value, dict):
            code = (value.get("country") or {}).get("iso_code")
            loc = value.get("location") or {}
            lat, lon = loc.get("latitude"), loc.get("longitude")
            if code and lat is not None and lon is not None:
                decoded[ptr] = (code, float(lat), float(lon))
    return decoded


V6_AGG_PLEN = 32
# Satu /32 hanya disimpan kalau satu negara menguasai >= 90% ruang alamatnya.
# Blok anycast/multinasional (mis. Google Eropa 2a00:1450::/32) tersebar di
# banyak negara; menampilkan negara mayoritas di situ berarti menampilkan
# bendera yang salah dengan yakin. App ini memilih "kosong lebih jujur
# daripada salah" di mana-mana (pin peta, lokasi negara), jadi aturannya sama.
V6_MIN_DOMINANCE = 0.9


def aggregate_v6(reader, node_count, fast, address_cls):
    """Satu record per /32 berisi negara dominan (berbobot jumlah alamat).

    Trie MaxMind berbagi subtree antar-kedalaman (DAG), jadi enumerasi penuh
    menghasilkan ~13 juta blok IPv6 — 292 MB kalau disimpan utuh. Di level /32
    (satu alokasi RIR/ISP), negara mendominasi satu blok hampir selalu benar,
    sedangkan kota tidak bisa dijamin sama sekali. Karena itu yang disimpan
    hanya negara; koordinat pin diisi centroid negara oleh app.
    """
    import ipaddress
    buckets = {}
    decoded = {}

    def country_at(rec, start):
        if rec in decoded:
            return decoded[rec]
        v = fast.get(str(ipaddress.IPv6Address(start)))
        out = None
        if isinstance(v, dict):
            out = (v.get("country") or {}).get("iso_code")
        decoded[rec] = out
        return out

    def walk(n, bits, depth):
        if depth >= 128:
            return
        for index in (0, 1):
            rec = reader._read_node(n, index)
            if rec == node_count:
                continue
            plen = depth + 1
            start = ((bits << 1) | index) << (128 - plen)
            if rec > node_count:
                # Blok IPv4-mapped dilayani tabel IPv4.
                if plen >= 96 and (start >> 32) == 0xFFFF:
                    continue
                code = country_at(rec, start)
                if code:
                    b = start >> (128 - V6_AGG_PLEN)
                    bucket = buckets.setdefault(b, {})
                    bucket[code] = bucket.get(code, 0) + (1 << (128 - plen))
                continue
            walk(rec, (bits << 1) | index, depth + 1)

    walk(0, 0, 0)
    out = []
    dropped = 0
    for b in sorted(buckets):
        counts = buckets[b]
        total = sum(counts.values())
        code, weight = max(counts.items(), key=lambda kv: kv[1])
        if total <= 0 or weight / total < V6_MIN_DOMINANCE:
            dropped += 1
            continue
        out.append((b << (128 - V6_AGG_PLEN), code))
    print("  /32 IPv6 disimpan: %d (ambigu, dibuang: %d)" % (len(out), dropped))
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("mmdb")
    ap.add_argument("--out", default=OUT)
    args = ap.parse_args()

    try:
        from maxminddb.reader import Reader
    except ImportError:
        print("perlu: python3 -m pip install maxminddb", file=sys.stderr)
        return 1

    print("membaca %s (%.1f MB)" % (args.mmdb, os.path.getsize(args.mmdb) / 1048576))
    reader = Reader(args.mmdb)

    for ip, expect_cc in PROBES.items():
        got = ((reader.get(ip) or {}).get("country") or {}).get("iso_code")
        if got != expect_cc:
            print("SANITY GAGAL: %s -> %r (harus %r)" % (ip, got, expect_cc),
                  file=sys.stderr)
            return 1
    print("  sanity ok (%d probe)" % len(PROBES))

    # --- enumerasi jaringan ---------------------------------------------
    # `reader.__iter__` milik reader pure-Python ikut mendecode SELURUH
    # record. Jadi: telusuri POHON saja lewat `_read_node` (murah), lalu
    # decode sekali per POINTER lewat reader ekstensi C.
    import ipaddress
    import maxminddb.extension as _ext
    fast = _ext.Reader(args.mmdb)

    node_count = reader.metadata().node_count

    # IPv4: mulai dari subtree yang sudah ditemukan reader (::ffff:0:0/96).
    nets4 = walk_tree(reader, node_count, reader._ipv4_start, 32, 32)
    decoded4 = decode_values(reader, fast, nets4, ipaddress.IPv4Address)
    # IPv6: agregasi per /32 sambil menelusuri (tidak menyimpan ~13 juta blok
    # di memori). Lihat docstring untuk alasan level ini cukup.
    final6 = aggregate_v6(reader, node_count, fast, ipaddress.IPv6Address)
    reader.close()
    fast.close()

    entries4 = []
    for start, plen, ptr in nets4:
        if ptr not in decoded4:
            continue
        end = (start | ((1 << (32 - plen)) - 1)) if plen < 32 else start
        entries4.append((start, decoded4[ptr], end - start))

    # --- gabungkan rentang bersebelahan yang isinya identik ---------------
    # Tanpa mengorbankan akurasi: hanya menghemat tempat.
    merged4 = []
    for start, value, span in entries4:
        if merged4:
            ms, mv, mspan = merged4[-1]
            if mv == value and ms + mspan + 1 == start:
                merged4[-1] = (ms, mv, mspan + span + 1)
                continue
        merged4.append((start, value, span))

    # Buang tumpang tindih (defensif; trie MaxMind tidak menghasilkannya).
    clean4 = []
    for start, value, span in merged4:
        if clean4 and start <= clean4[-1][0] + clean4[-1][2]:
            continue
        clean4.append((start, value, span))

    # Pecah span IPv4 yang melebihi MAX_SPAN supaya muat di 16 bit.
    final4 = []
    for start, (code, lat, lon), span in clean4:
        while span > MAX_SPAN:
            final4.append((start, code, lat, lon, MAX_SPAN))
            start += MAX_SPAN + 1
            span -= MAX_SPAN + 1
        final4.append((start, code, lat, lon, span))

    # Satu tabel kode negara untuk kedua tabel record.
    codes = sorted({r[1] for r in final4} | {r[1] for r in final6})
    cidx = {c: i for i, c in enumerate(codes)}

    blob = bytearray()
    blob += MAGIC
    blob += struct.pack(">I", len(final4))
    blob += struct.pack(">H", len(codes))
    for c in codes:
        blob += c.encode("ascii")
    for start, code, lat, lon, span in final4:
        blob += struct.pack(">I", start)
        blob += struct.pack(">H", span)
        blob += coord_bytes(lat, 90.0)
        blob += coord_bytes(lon, 180.0)
        blob += bytes([cidx[code]])
    blob += struct.pack(">I", len(final6))
    for start, code in final6:
        blob += start.to_bytes(16, "big")
        blob += bytes([V6_AGG_PLEN])
        blob += bytes([cidx[code]])

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "wb") as fh:
        fh.write(blob)

    print("jaringan IPv4 : %d" % len(final4))
    print("jaringan IPv6 : %d" % len(final6))
    print("kode negara   : %d" % len(codes))
    print("tulis         : %s (%.2f MB)" % (args.out, len(blob) / 1048576))
    return 0


if __name__ == "__main__":
    sys.exit(main())
