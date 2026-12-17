// LiteMonitor — indikator sistem ringan untuk menu bar macOS
// Build: ./scripts/build.sh  (butuh Xcode Command Line Tools)
// Sejak 1.4.0 tampilan & pengaturannya mengikuti indikator MoleApp (khusus fitur monitor):
// 4 gaya indikator (teks 2 baris, teks ringkas, glyph baris, glyph tunggal) di MenuBarGlyph.swift,
// popover klik kiri di Popover.swift, dan jendela Pengaturan (halaman admin) di Settings.swift.
// File ini tetap memegang sampler, render teks, updater, dan AppDelegate.

import Cocoa
import IOKit.ps
import ServiceManagement
import SwiftUI

// MARK: - Pengambil data (sampler)

let hostPort = mach_host_self()

final class CPUSampler {
    private var prev: (UInt32, UInt32, UInt32, UInt32)?

    /// Persentase CPU sejak pemanggilan sebelumnya
    func sample() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let t = info.cpu_ticks // (user, system, idle, nice)
        defer { prev = t }
        guard let p = prev else { return 0 }
        let user = Double(t.0 &- p.0), sys = Double(t.1 &- p.1)
        let idle = Double(t.2 &- p.2), nice = Double(t.3 &- p.3)
        let total = user + sys + idle + nice
        return total > 0 ? (user + sys + nice) / total * 100 : 0
    }
}

/// Memori terpakai ala Activity Monitor: App Memory + Wired + Compressed
func memoryInfo() -> (used: UInt64, total: UInt64) {
    let total = ProcessInfo.processInfo.physicalMemory
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return (0, total) }
    let page = UInt64(vm_kernel_page_size)
    let internalPages = UInt64(stats.internal_page_count)
    let purgeable = UInt64(stats.purgeable_count)
    let app = internalPages > purgeable ? internalPages - purgeable : 0
    let used = (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
    return (min(used, total), total)
}

final class NetSampler {
    private var lastIn: UInt64 = 0, lastOut: UInt64 = 0
    private var lastTime: TimeInterval = 0

    /// Kecepatan (byte/detik) untuk interface en* (Wi-Fi & Ethernet)
    func sample() -> (up: Double, down: Double) {
        var inB: UInt64 = 0, outB: UInt64 = 0
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0 {
            var ptr = ifaddr
            while let p = ptr {
                let ifa = p.pointee
                if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                   String(cString: ifa.ifa_name).hasPrefix("en"),
                   let raw = ifa.ifa_data {
                    let d = raw.assumingMemoryBound(to: if_data.self).pointee
                    inB += UInt64(d.ifi_ibytes)
                    outB += UInt64(d.ifi_obytes)
                }
                ptr = ifa.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastIn = inB; lastOut = outB; lastTime = now }
        guard lastTime > 0, now > lastTime else { return (0, 0) }
        let dt = now - lastTime
        // counter 32-bit bisa wrap; kalau turun anggap 0 untuk tick ini
        let dIn = inB >= lastIn ? Double(inB - lastIn) : 0
        let dOut = outB >= lastOut ? Double(outB - lastOut) : 0
        return (dOut / dt, dIn / dt)
    }
}

struct DiskInfo: Equatable {
    let name: String; let used: Int64; let total: Int64
    var free: Int64 { max(0, total - used) }
    var percent: Double { total > 0 ? Double(used) / Double(total) * 100 : 0 }
    /// Pengganti saat disk tidak terbaca (total 0 → kolom SSD disembunyikan di mode teks)
    static let unknown = DiskInfo(name: "Disk", used: 0, total: 0)
}

func diskInfo() -> DiskInfo? {
    let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey,
                                     .volumeAvailableCapacityForImportantUsageKey]
    guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
          let total = v.volumeTotalCapacity,
          let avail = v.volumeAvailableCapacityForImportantUsage else { return nil }
    return DiskInfo(name: v.volumeName ?? "Disk", used: Int64(total) - avail, total: Int64(total))
}

struct Battery: Equatable { let percent: Int; let charging: Bool; let charged: Bool; let onAC: Bool }

func batteryInfo() -> Battery? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
              (d["Type"] as? String) == "InternalBattery",
              let cur = d["Current Capacity"] as? Int,
              let max = d["Max Capacity"] as? Int, max > 0 else { continue }
        return Battery(percent: cur * 100 / max,
                       charging: d["Is Charging"] as? Bool ?? false,
                       charged: d["Is Charged"] as? Bool ?? false,
                       onAC: (d["Power Source State"] as? String) == "AC Power")
    }
    return nil // Mac tanpa baterai (Mac mini / iMac)
}

// MARK: - Format angka

func fmtRate(_ b: Double, short: Bool) -> String {
    let k = b / 1024
    if k < 1000 { return String(format: short ? "%.1fK" : "%.1f KB/s", k) }
    return String(format: short ? "%.1fM" : "%.1f MB/s", k / 1024)
}
func gib(_ b: UInt64) -> Double { Double(b) / 1_073_741_824 }   // memori (biner)
func gbDec(_ b: Int64) -> Double { Double(b) / 1_000_000_000 }   // disk (desimal, sama seperti Finder)

/// Ukuran byte untuk tooltip, popover, dan daftar proses (contoh "6.7 GB", "512.0 MB")
func formatBytes(_ bytes: Int64) -> String {
    let b = Double(max(0, bytes))
    if b >= 1_000_000_000 { return String(format: "%.1f GB", b / 1_073_741_824) }
    if b >= 1_000_000 { return String(format: "%.1f MB", b / 1_048_576) }
    if b >= 1_000 { return String(format: "%.0f KB", b / 1024) }
    return "\(Int64(b)) B"
}

/// Kecepatan jaringan versi panjang untuk tooltip & popover
func formatNetRate(_ b: Double) -> String { fmtRate(b, short: false) }

// MARK: - Render gambar menu bar

struct Col { let top: String; let bottom: String; let topIsLabel: Bool; let template: String }
struct CompactItem { let symbol: String; let text: String; let template: String }

func textWidth(_ s: String, _ f: NSFont) -> CGFloat {
    (s as NSString).size(withAttributes: [.font: f]).width
}

/// Mode normal: 2 baris (label di atas, nilai di bawah), mirip contoh
func renderFull(_ cols: [Col]) -> NSImage {
    let labelFont = NSFont.systemFont(ofSize: 8, weight: .semibold)
    let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    let gap: CGFloat = 5 // padding tipis antar kolom supaya angka tidak menempel, tetap compact
    // lebar kolom dikunci pakai template supaya ikon tidak "goyang"
    let widths = cols.map { c -> CGFloat in
        let tf = c.topIsLabel ? labelFont : valueFont
        return ceil(max(textWidth(c.top, tf), textWidth(c.bottom, valueFont), textWidth(c.template, valueFont)))
    }
    let total = widths.reduce(0, +) + gap * CGFloat(max(cols.count - 1, 0))
    let img = NSImage(size: NSSize(width: max(total, 1), height: 22), flipped: true) { _ in
        let ps = NSMutableParagraphStyle(); ps.alignment = .center
        var x: CGFloat = 0
        for (i, c) in cols.enumerated() {
            let topAttr: [NSAttributedString.Key: Any] = [
                .font: c.topIsLabel ? labelFont : valueFont, .foregroundColor: NSColor.black, .paragraphStyle: ps]
            let botAttr: [NSAttributedString.Key: Any] = [
                .font: valueFont, .foregroundColor: NSColor.black, .paragraphStyle: ps]
            (c.top as NSString).draw(in: NSRect(x: x, y: 0, width: widths[i], height: 11), withAttributes: topAttr)
            (c.bottom as NSString).draw(in: NSRect(x: x, y: 10, width: widths[i], height: 12), withAttributes: botAttr)
            x += widths[i] + gap
        }
        return true
    }
    img.isTemplate = true // otomatis ikut warna menu bar (terang/gelap)
    return img
}

/// Mode ringkas: 1 baris, ikon SF Symbol + angka (paling hemat tempat)
func renderCompact(_ items: [CompactItem]) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
    // jarak dibuat rapat; lebar angka dikunci ke template 2 digit ("99%") supaya tidak ada ruang kosong
    let icon: CGFloat = 13, iconGap: CGFloat = 2, gap: CGFloat = 6
    let widths = items.map { ceil(max(textWidth($0.text, font), textWidth($0.template, font))) }
    var total: CGFloat = 0
    for w in widths { total += icon + iconGap + w }
    total += gap * CGFloat(max(items.count - 1, 0))
    let img = NSImage(size: NSSize(width: max(total, 1), height: 22), flipped: true) { _ in
        let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let textH = font.ascender - font.descender
        var x: CGFloat = 0
        for (i, it) in items.enumerated() {
            if let sym = NSImage(systemSymbolName: it.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg) {
                let s = sym.size
                let scale = min(icon / max(s.width, 1), icon / max(s.height, 1), 1)
                let w = s.width * scale, h = s.height * scale
                sym.draw(in: NSRect(x: x + (icon - w) / 2, y: (22 - h) / 2, width: w, height: h))
            }
            x += icon + iconGap
            (it.text as NSString).draw(at: NSPoint(x: x, y: (22 - textH) / 2), withAttributes: attr)
            x += widths[i] + gap
        }
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - Pengaturan indikator (dibaca/ditulis di satu tempat)

/// Pilihan interval update yang ditawarkan menu klik kanan dan Pengaturan > Indikator
let indicatorIntervals: [Double] = [1.0, 2.0, 5.0]

/// Dikirim halaman Pengaturan / menu klik kanan setelah mengubah UserDefaults supaya menu bar langsung ikut berubah
extension Notification.Name {
    static let indicatorSettingsChanged = Notification.Name("id.local.litemonitor.indicatorSettingsChanged")
}

/// Metrik di menu bar (kunci UserDefaults sama dengan versi sebelumnya: showCPU, showRAM, …)
/// plus gaya indikator, urutan, interval, dan pengaturan glyph.
struct IndicatorPrefs: Equatable {
    var cpu = true, mem = true, disk = false, net = true, bat = false
    var style: IndicatorStyle = .text2
    var order: [MetricKind] = MetricKind.allCases
    var interval: Double = 2.0
    var glyph = GlyphPrefs()
    /// Klik kiri membuka menu (perilaku lama) alih-alih popover
    var leftClickMenu = false

    var compact: Bool { style == .compact }

    /// Kunci UserDefaults lama per metrik (dipertahankan supaya pengaturan pengguna tidak hilang)
    static func key(_ k: MetricKind) -> String {
        switch k {
        case .cpu: return "showCPU"
        case .mem: return "showRAM"
        case .disk: return "showDisk"
        case .net: return "showNet"
        case .bat: return "showBat"
        }
    }

    func isOn(_ k: MetricKind) -> Bool {
        switch k {
        case .cpu: return cpu
        case .mem: return mem
        case .disk: return disk
        case .net: return net
        case .bat: return bat
        }
    }

    mutating func set(_ k: MetricKind, _ on: Bool) {
        switch k {
        case .cpu: cpu = on
        case .mem: mem = on
        case .disk: disk = on
        case .net: net = on
        case .bat: bat = on
        }
    }

    var enabledInOrder: [MetricKind] { order.filter { isOn($0) } }

    /// Nilai bawaan (didaftarkan AppDelegate; tombol "Kembalikan bawaan" menghapus kunci-kunci ini)
    static let registeredDefaults: [String: Any] = [
        "showCPU": true,
        "showRAM": true,
        "showDisk": false,
        "showNet": true,
        "showBat": false,
        "interval": 2.0,
        "indicatorStyle": IndicatorStyle.text2.rawValue,
        "indicatorOrder": MetricKind.allCases.map(\.rawValue).joined(separator: ","),
        "leftClickMenu": false,
        "glyphRing": MetricKind.cpu.rawValue,
        "glyphCenter": MetricKind.net.rawValue,
        "glyphDots": MetricKind.mem.rawValue,
        "glyphMemIcon": GlyphIcon.lanes.rawValue,
        "glyphNetIcon": GlyphIcon.fan.rawValue,
        "glyphRowLayout": GlyphLayout.single.rawValue,
        "glyphCPUIcon": GlyphIcon.ring.rawValue,
        "glyphBatIcon": GlyphIcon.batH.rawValue,
        "glyphCPUMode": "percent",
        "glyphMemMode": "percent",
        "glyphDiskMode": "used",
        "glyphNetDirection": NetDirection.down.rawValue,
        "glyphNetPreset": "home",
        "glyphBolt": true,
        "glyphNumbers": "",
        "warnColors": true,
        "warnBattery": 20,
        "warnDisk": 10,
        "warnCPUOn": false,
        "warnCPU": 90,
        "glyphSize": "standard",
        "glyphSpacing": "normal",
        "clickRegions": true,
        "regionTooltips": true
    ]

    /// Versi lama (≤ 1.3.1) menyimpan mode tampilan sebagai `compact` (Bool). Dipanggil sebelum
    /// register(defaults:) supaya hanya nilai yang benar-benar tersimpan yang dibaca.
    static func migrateLegacy(_ d: UserDefaults = .standard) {
        guard d.object(forKey: "indicatorStyle") == nil, d.object(forKey: "compact") != nil else { return }
        d.set((d.bool(forKey: "compact") ? IndicatorStyle.compact : .text2).rawValue, forKey: "indicatorStyle")
        d.removeObject(forKey: "compact")
    }

    private static func kind(_ s: String?) -> MetricKind? { s.flatMap(MetricKind.init(rawValue:)) }

    static func load(_ d: UserDefaults = .standard) -> IndicatorPrefs {
        var p = IndicatorPrefs()
        for k in MetricKind.allCases { p.set(k, d.bool(forKey: key(k))) }
        p.style = IndicatorStyle(rawValue: d.string(forKey: "indicatorStyle") ?? "") ?? .text2
        // Urutan: buang nilai tak dikenal/ganda, metrik yang hilang ditambahkan di akhir
        var order: [MetricKind] = []
        for k in (d.string(forKey: "indicatorOrder") ?? "").split(separator: ",").compactMap({ MetricKind(rawValue: String($0)) })
        where !order.contains(k) {
            order.append(k)
        }
        p.order = order + MetricKind.allCases.filter { !order.contains($0) }
        p.interval = max(1.0, d.double(forKey: "interval"))
        p.leftClickMenu = d.bool(forKey: "leftClickMenu")

        var g = GlyphPrefs()
        if let r = kind(d.string(forKey: "glyphRing")), GlyphPrefs.ringOptions.contains(r) { g.ring = r }
        g.center = kind(d.string(forKey: "glyphCenter")).flatMap { GlyphPrefs.centerOptions.contains($0) ? $0 : nil }
        g.dots = kind(d.string(forKey: "glyphDots")).flatMap { GlyphPrefs.dotsOptions.contains($0) ? $0 : nil }
        if let i = GlyphIcon(rawValue: d.string(forKey: "glyphMemIcon") ?? ""), GlyphPrefs.memIconOptions.contains(i) { g.memIcon = i }
        if let i = GlyphIcon(rawValue: d.string(forKey: "glyphNetIcon") ?? ""), GlyphPrefs.netIconOptions.contains(i) { g.netIcon = i }
        g.rowLayout = GlyphLayout(rawValue: d.string(forKey: "glyphRowLayout") ?? "") ?? .single
        if let i = GlyphIcon(rawValue: d.string(forKey: "glyphCPUIcon") ?? ""), GlyphPrefs.cpuIconOptions.contains(i) { g.cpuIcon = i }
        if let i = GlyphIcon(rawValue: d.string(forKey: "glyphBatIcon") ?? ""), GlyphPrefs.batIconOptions.contains(i) { g.batIcon = i }
        g.cpuShowsNumber = d.string(forKey: "glyphCPUMode") == "number"
        g.memShowsNumber = d.string(forKey: "glyphMemMode") == "number"
        g.diskShowsFree = d.string(forKey: "glyphDiskMode") == "free"
        g.netDirection = NetDirection(rawValue: d.string(forKey: "glyphNetDirection") ?? "") ?? .down
        g.netFast = d.string(forKey: "glyphNetPreset") == "fast"
        g.bolt = d.bool(forKey: "glyphBolt")
        g.numbers = Set((d.string(forKey: "glyphNumbers") ?? "").split(separator: ",").compactMap { MetricKind(rawValue: String($0)) })
        g.warnColors = d.bool(forKey: "warnColors")
        g.warnBattery = min(50, max(5, d.integer(forKey: "warnBattery")))
        g.warnDisk = min(30, max(1, d.integer(forKey: "warnDisk")))
        g.warnCPUOn = d.bool(forKey: "warnCPUOn")
        g.warnCPU = min(100, max(50, d.integer(forKey: "warnCPU")))
        g.small = d.string(forKey: "glyphSize") == "small"
        g.tight = d.string(forKey: "glyphSpacing") == "tight"
        g.clickRegions = d.bool(forKey: "clickRegions")
        g.tooltips = d.bool(forKey: "regionTooltips")
        p.glyph = g
        return p
    }

    func save(_ d: UserDefaults = .standard) {
        for k in MetricKind.allCases { d.set(isOn(k), forKey: IndicatorPrefs.key(k)) }
        d.set(interval, forKey: "interval")
        d.set(style.rawValue, forKey: "indicatorStyle")
        d.set(order.map(\.rawValue).joined(separator: ","), forKey: "indicatorOrder")
        d.set(leftClickMenu, forKey: "leftClickMenu")
        d.set(glyph.ring.rawValue, forKey: "glyphRing")
        d.set(glyph.center?.rawValue ?? "none", forKey: "glyphCenter")
        d.set(glyph.dots?.rawValue ?? "none", forKey: "glyphDots")
        d.set(glyph.memIcon.rawValue, forKey: "glyphMemIcon")
        d.set(glyph.netIcon.rawValue, forKey: "glyphNetIcon")
        d.set(glyph.rowLayout.rawValue, forKey: "glyphRowLayout")
        d.set(glyph.cpuIcon.rawValue, forKey: "glyphCPUIcon")
        d.set(glyph.batIcon.rawValue, forKey: "glyphBatIcon")
        d.set(glyph.cpuShowsNumber ? "number" : "percent", forKey: "glyphCPUMode")
        d.set(glyph.memShowsNumber ? "number" : "percent", forKey: "glyphMemMode")
        d.set(glyph.diskShowsFree ? "free" : "used", forKey: "glyphDiskMode")
        d.set(glyph.netDirection.rawValue, forKey: "glyphNetDirection")
        d.set(glyph.netFast ? "fast" : "home", forKey: "glyphNetPreset")
        d.set(glyph.bolt, forKey: "glyphBolt")
        d.set(MetricKind.allCases.filter { glyph.numbers.contains($0) }.map(\.rawValue).joined(separator: ","), forKey: "glyphNumbers")
        d.set(glyph.warnColors, forKey: "warnColors")
        d.set(glyph.warnBattery, forKey: "warnBattery")
        d.set(glyph.warnDisk, forKey: "warnDisk")
        d.set(glyph.warnCPUOn, forKey: "warnCPUOn")
        d.set(glyph.warnCPU, forKey: "warnCPU")
        d.set(glyph.small ? "small" : "standard", forKey: "glyphSize")
        d.set(glyph.tight ? "tight" : "normal", forKey: "glyphSpacing")
        d.set(glyph.clickRegions, forKey: "clickRegions")
        d.set(glyph.tooltips, forKey: "regionTooltips")
    }
}

/// Isi indikator: kolom (mode 2 baris), item (mode ringkas), dan `key` teks yang tampil.
/// `key` dipakai untuk melewati render ulang gambar saat angka di menu bar tidak berubah.
/// Gaya glyph digambar GlyphRenderer; `key`-nya berisi level terkuantisasi, bukan angka mentah.
/// Dipakai menu bar dan pratinjau di halaman Pengaturan.
struct IndicatorLayout {
    let cols: [Col]
    let items: [CompactItem]
    let key: String
    let prefs: IndicatorPrefs
    let values: MetricValues
    let dark: Bool

    var isEmpty: Bool { prefs.style == .glyphSingle ? false : cols.isEmpty }

    init(_ p: IndicatorPrefs, _ v: MetricValues, dark: Bool = false) {
        var cols: [Col] = []
        var items: [CompactItem] = []

        // Kolom dibangun mengikuti urutan dari Pengaturan
        for k in p.enabledInOrder {
            switch k {
            case .cpu:
                let val = String(format: "%.0f%%", v.cpu)
                cols.append(Col(top: "CPU", bottom: val, topIsLabel: true, template: "99%"))
                items.append(CompactItem(symbol: "cpu", text: val, template: "99%"))
            case .mem:
                let val = String(format: "%.0f%%", v.memPercent)
                cols.append(Col(top: "RAM", bottom: val, topIsLabel: true, template: "99%"))
                items.append(CompactItem(symbol: "memorychip", text: val, template: "99%"))
            case .disk:
                guard v.disk.total > 0 else { continue }
                let val = String(format: "%.0fGB", gbDec(v.disk.free)) // sisa ruang
                cols.append(Col(top: "SSD", bottom: val, topIsLabel: true, template: "")) // jarang berubah → tanpa kunci lebar
                items.append(CompactItem(symbol: "internaldrive", text: val, template: "")) // jarang berubah → tanpa kunci lebar
            case .net:
                let up = fmtRate(v.up, short: true), dn = fmtRate(v.down, short: true)
                cols.append(Col(top: "↑" + up, bottom: "↓" + dn, topIsLabel: false, template: "↓999.9K"))
                items.append(CompactItem(symbol: "arrow.up.arrow.down", text: "↓" + dn, template: "↓99.9K")) // template lebih pendek supaya tidak ada ruang kosong besar sebelum baterai
            case .bat:
                guard let b = v.bat else { continue }
                let val = (b.onAC ? "⚡" : "") + "\(b.percent)%"
                cols.append(Col(top: "BAT", bottom: val, topIsLabel: true, template: "⚡99%"))
                items.append(CompactItem(symbol: b.onAC ? "battery.100.bolt" : "battery.100",
                                         text: "\(b.percent)%", template: "99%"))
            }
        }

        self.cols = cols
        self.items = items
        self.prefs = p
        self.values = v
        self.dark = dark
        switch p.style {
        case .compact:
            key = "c|" + items.map { $0.symbol + ":" + $0.text }.joined(separator: "|")
        case .text2:
            key = "f|" + cols.map { $0.top + "/" + $0.bottom }.joined(separator: "|")
        case .glyphRow, .glyphSingle:
            key = GlyphRenderer.key(p, v, dark: dark)
        }
    }

    /// nil kalau semua metrik dimatikan (pemanggil menampilkan ikon kecil)
    func render() -> IndicatorRender? {
        switch prefs.style {
        case .glyphRow, .glyphSingle:
            return GlyphRenderer.render(prefs, values, dark: dark)
        case .text2, .compact:
            guard !cols.isEmpty else { return nil }
            return IndicatorRender(image: prefs.compact ? renderCompact(items) : renderFull(cols), regions: [])
        }
    }
}

// MARK: - Update (cek rilis terbaru di GitHub Releases)

final class Updater: NSObject {
    let repo = "kikiraihan/mac-os-lite-monitor"
    let appName = "LiteMonitor"
    let menuItem = NSMenuItem(title: "Cek pembaruan…", action: #selector(Updater.checkNow), keyEquivalent: "")
    var latest: (version: String, zip: URL?, page: URL)?
    var timer: Timer?

    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    /// "v1.2.0" lebih baru dari "1.1"?
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".")
                .map { part in Int(part.prefix(while: { $0.isNumber })) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    var hasUpdate: Bool { latest.map { Updater.isNewer($0.version, than: Updater.current) } ?? false }

    override init() {
        super.init()
        menuItem.target = self
    }

    /// Cek diam-diam saat aplikasi dibuka lalu sehari sekali; kalau ada versi baru, judul menu berubah
    func start() {
        check { [weak self] _ in self?.refreshMenu() }
        let t = Timer(timeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            self?.check { _ in self?.refreshMenu() }
        }
        t.tolerance = 3600 // tidak perlu tepat waktu → hemat energi
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refreshMenu() {
        menuItem.isEnabled = true
        if let l = latest, hasUpdate { menuItem.title = "Update tersedia: \(l.version)…" }
        else { menuItem.title = "Cek pembaruan…" }
        // ditampilkan juga di popover dan Pengaturan > Aplikasi
        LiveMetrics.shared.updateVersion = hasUpdate ? latest?.version : nil
    }

    /// Ambil info rilis terbaru; done(true) kalau berhasil (dipanggil di main thread)
    func check(_ done: @escaping (Bool) -> Void) {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return done(false) }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var info: (String, URL?, URL)?
            if let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = j["tag_name"] as? String,
               let page = (j["html_url"] as? String).flatMap({ URL(string: $0) }) {
                let assets = j["assets"] as? [[String: Any]] ?? []
                let zip = assets.first { ($0["name"] as? String) == "\(self.appName).zip" }?["browser_download_url"] as? String
                info = (tag, zip.flatMap { URL(string: $0) }, page)
            }
            DispatchQueue.main.async {
                if let info { self.latest = (info.0, info.1, info.2) }
                done(info != nil)
            }
        }.resume()
    }

    @objc func checkNow() {
        menuItem.title = "Mengecek pembaruan…"
        menuItem.isEnabled = false
        check { [weak self] ok in
            guard let self else { return }
            self.refreshMenu()
            let a = NSAlert()
            NSApp.activate(ignoringOtherApps: true)
            guard ok, let l = self.latest else {
                a.messageText = "Gagal mengecek pembaruan"
                a.informativeText = "Periksa koneksi internet, lalu coba lagi."
                a.runModal()
                return
            }
            guard self.hasUpdate else {
                a.messageText = "\(self.appName) sudah versi terbaru"
                a.informativeText = "Versi terpasang: \(Updater.current)"
                a.runModal()
                return
            }
            a.messageText = "\(self.appName) \(l.version) tersedia"
            a.informativeText = "Versi terpasang: \(Updater.current).\n\n\(self.appName) akan ditutup, diganti versi baru, lalu dibuka lagi. Pengaturan tetap tersimpan."
            a.addButton(withTitle: "Update sekarang")
            a.addButton(withTitle: "Lihat rilis")
            a.addButton(withTitle: "Nanti")
            switch a.runModal() {
            case .alertFirstButtonReturn: self.install(l)
            case .alertSecondButtonReturn: NSWorkspace.shared.open(l.page)
            default: break
            }
        }
    }

    /// Unduh .zip rilis, ekstrak, lalu ganti .app lama setelah aplikasi ini keluar
    func install(_ l: (version: String, zip: URL?, page: URL)) {
        let dest = Bundle.main.bundleURL
        // tanpa file .zip, bukan .app, atau folder tidak bisa ditulis → unduh manual dari halaman rilis
        guard let zip = l.zip, dest.pathExtension == "app",
              FileManager.default.isWritableFile(atPath: dest.deletingLastPathComponent().path) else {
            NSWorkspace.shared.open(l.page)
            return
        }
        menuItem.title = "Mengunduh \(l.version)…"
        menuItem.isEnabled = false
        URLSession.shared.downloadTask(with: zip) { tmp, _, err in
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("\(self.appName)-update-\(UUID().uuidString)")
            let zipFile = work.appendingPathComponent("update.zip")
            let newApp = work.appendingPathComponent("\(self.appName).app")
            var problem: String?
            if let tmp {
                do {
                    // file sementara dihapus setelah handler ini selesai → pindahkan sekarang
                    try fm.createDirectory(at: work, withIntermediateDirectories: true)
                    try fm.moveItem(at: tmp, to: zipFile)
                    let unzip = Process()
                    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    unzip.arguments = ["-x", "-k", zipFile.path, work.path]
                    try unzip.run()
                    unzip.waitUntilExit()
                    if unzip.terminationStatus != 0 || !fm.fileExists(atPath: newApp.path) {
                        problem = "File rilis tidak berisi \(self.appName).app."
                    }
                } catch { problem = error.localizedDescription }
            } else {
                problem = err?.localizedDescription ?? "Unduhan gagal."
            }
            DispatchQueue.main.async {
                if let problem { return self.fail(problem, l.page) }
                // skrip kecil: tunggu aplikasi ini keluar, tukar .app (lama dicadangkan dulu), lalu buka lagi
                let script = """
                while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
                if mv "$3" "$4"; then
                  if mv "$2" "$3"; then rm -rf "$4"; else mv "$4" "$3"; fi
                fi
                xattr -cr "$3" 2>/dev/null
                open "$3"
                """
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", script, "sh", String(getpid()), newApp.path, dest.path,
                               work.appendingPathComponent("old.app").path]
                do { try p.run() } catch { return self.fail(error.localizedDescription, l.page) }
                NSApp.terminate(nil)
            }
        }.resume()
    }

    func fail(_ msg: String, _ page: URL) {
        refreshMenu()
        let a = NSAlert()
        a.messageText = "Update gagal"
        a.informativeText = "\(msg)\n\nHalaman rilis akan dibuka supaya Anda bisa mengunduh manual."
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
        NSWorkspace.shared.open(page)
    }
}

// MARK: - Aplikasi

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSViewToolTipOwner, NSPopoverDelegate, NSWindowDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let d = UserDefaults.standard

    let cpu = CPUSampler()
    let updater = Updater()
    let net = NetSampler()
    var timer: Timer?
    var tick = 0
    var menuOpen = false
    /// Token beginActivity supaya App Nap tidak menunda timer indikator (lihat applicationDidFinishLaunching)
    var napActivity: NSObjectProtocol?

    /// Pengaturan indikator di-cache; dibaca ulang hanya saat Pengaturan berubah (bukan tiap tick)
    var prefs = IndicatorPrefs()
    /// Teks/level indikator terakhir yang digambar; sama → gambar NSImage lama dipakai lagi
    var lastBarKey: String?
    /// Bagian glyph yang bisa diklik/di-hover (koordinat gambar) dan ukuran gambar terakhir
    var regions: [GlyphRegion] = []
    var barImageSize: NSSize = .zero

    // nilai terakhir
    var cpuPct = 0.0
    var mem: (used: UInt64, total: UInt64) = (0, 1)
    var rate: (up: Double, down: Double) = (0, 0)
    var disk: DiskInfo?
    var bat: Battery?

    // Popover ringkas untuk klik kiri (klik kanan tetap membuka menu lengkap)
    lazy var popover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        p.animates = true
        p.delegate = self
        let actions = PopoverActions(
            openSettings: { [weak self] in self?.openSettings() },
            openActivityMonitor: { [weak self] in
                self?.popover.performClose(nil)
                self?.openActivityMonitor()
            },
            checkUpdate: { [weak self] in
                self?.popover.performClose(nil)
                self?.updater.checkNow()
            },
            quit: { NSApp.terminate(nil) }
        )
        p.contentViewController = NSHostingController(rootView: PopoverView(actions: actions))
        self.popoverLoaded = true
        return p
    }()
    var popoverLoaded = false
    // klik di luar popover (indikator lain / aplikasi lain / desktop) → tutup
    var outsideClickMonitor: Any?
    var popoverLastClose = Date.distantPast

    /// Jendela Pengaturan (halaman admin indikator & popover), dibuat saat pertama dibuka
    var settingsWindow: NSWindow?
    var settingsVisible: Bool {
        guard let w = settingsWindow else { return false }
        return w.isVisible && w.occlusionState.contains(.visible)
    }

    // baris info di menu
    let cpuRow = NSMenuItem(), memRow = NSMenuItem(), diskRow = NSMenuItem()
    let netRow = NSMenuItem(), batRow = NSMenuItem()

    // item pengaturan (pengaturan lengkap ada di jendela Pengaturan; menu ini jalan pintas yang sinkron)
    var metricItems: [NSMenuItem] = []
    var styleItems: [NSMenuItem] = []
    var intervalItems: [NSMenuItem] = []
    let loginItem = NSMenuItem(title: "Buka saat login", action: #selector(AppDelegate.toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ n: Notification) {
        // `compact` lama → `indicatorStyle`; harus sebelum register supaya hanya nilai tersimpan yang dibaca
        IndicatorPrefs.migrateLegacy(d)
        d.register(defaults: IndicatorPrefs.registeredDefaults)
        // register() menggabungkan, jadi bawaan indikator di atas tetap ada
        d.register(defaults: PopoverPrefs.registeredDefaults)
        prefs = IndicatorPrefs.load(d)

        statusItem.autosaveName = "LiteMonitor" // posisi ikon diingat
        if let btn = statusItem.button {
            btn.imagePosition = .imageOnly
            // Klik kiri: popover ringkas; klik kanan (atau Control-klik): menu lengkap
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        buildMenu()
        // Menu bar aplikasi (di samping logo Apple) yang tampil saat jendela Pengaturan terbuka
        buildMainMenu()

        // Perubahan dari jendela Pengaturan / menu klik kanan
        NotificationCenter.default.addObserver(self, selector: #selector(indicatorSettingsChanged),
                                               name: .indicatorSettingsChanged, object: nil)

        _ = cpu.sample(); _ = net.sample() // sampel awal (baseline)
        refresh(full: true)
        // Aplikasi menu bar (LSUIElement) tanpa jendela terlihat dianggap "idle" oleh macOS sehingga kena
        // App Nap: timer ditunda sampai belasan detik, jadi angka di menu bar tertinggal lalu "lompat"
        // saat ikon diklik. Opsi ini mencegah App Nap tanpa menahan Mac untuk tidur.
        napActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Indikator menu bar memperbarui metrik secara real-time"
        )
        startTimer()
        updater.start()

        // --settings: buka jendela Pengaturan saat start; --popover: buka popover (untuk tangkapan layar)
        if CommandLine.arguments.contains("--settings") { openSettings() }
        if CommandLine.arguments.contains("--popover") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.togglePopover() }
        }
    }

    func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: prefs.interval, repeats: true) { [weak self] _ in
            self?.refresh(full: false)
        }
        t.tolerance = 0.5 // biarkan macOS menggabungkan wakeup → hemat energi
        RunLoop.main.add(t, forMode: .common) // tetap jalan saat menu terbuka
        timer = t
    }

    func refresh(full: Bool) {
        cpuPct = cpu.sample()
        mem = memoryInfo()
        rate = net.sample()
        tick += 1
        // disk & baterai jarang berubah → diambil lebih jarang
        if full || tick % 15 == 0 { disk = diskInfo() }
        if full || tick % 5 == 0 { bat = batteryInfo() }
        updateBar()
        if menuOpen { updateRows() }
        // Metrik live untuk SwiftUI hanya dikirim saat popover atau jendela Pengaturan terlihat
        let popoverVisible = popoverLoaded && popover.isShown
        if popoverVisible || settingsVisible { pushLive() }
        // Daftar proses terberat di popover ikut diperbarui tiap tick, hanya selama popover terbuka
        if popoverVisible { LiveMetrics.shared.refreshProcesses() }
    }

    var memPct: Double { Double(mem.used) / Double(max(mem.total, 1)) * 100 }

    func metricValues() -> MetricValues {
        MetricValues(cpu: cpuPct, memPercent: memPct, memUsed: mem.used, memTotal: mem.total,
                     disk: disk ?? .unknown, up: rate.up, down: rate.down, bat: bat)
    }

    /// Kirim metrik terakhir ke LiveMetrics (popover & pratinjau di Pengaturan)
    func pushLive() {
        LiveMetrics.shared.update(cpu: cpuPct, memUsed: mem.used, memTotal: mem.total,
                                  disk: disk ?? .unknown, netUp: rate.up, netDown: rate.down, bat: bat)
    }

    // MARK: menu bar

    func updateBar() {
        guard let button = statusItem.button else { return }
        // Gaya glyph dengan warna peringatan bukan template, jadi tinta mengikuti tampilan menu bar
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let layout = IndicatorLayout(prefs, metricValues(), dark: dark)
        // Angka sama dengan tick sebelumnya → tidak perlu menggambar ulang NSImage
        guard layout.key != lastBarKey else { return }
        lastBarKey = layout.key

        let oldRegions = regions, oldSize = barImageSize
        if let r = layout.render() {
            button.image = r.image
            regions = r.regions
            barImageSize = r.image.size
        } else {
            // semua metrik dimatikan → tampilkan ikon kecil saja supaya menu tetap bisa dibuka
            button.image = NSImage(systemSymbolName: "gauge", accessibilityDescription: "LiteMonitor")
            regions = []
            barImageSize = .zero
        }
        if prefs.style.isGlyph {
            let v = metricValues()
            button.setAccessibilityLabel(GlyphRenderer.accessibilitySummary(GlyphRenderer.visibleKinds(prefs, v), v))
        } else {
            button.setAccessibilityLabel("LiteMonitor")
        }
        // Persegi tooltip dipasang ulang setelah tombol menyesuaikan lebar gambar baru
        if regions != oldRegions || barImageSize != oldSize {
            DispatchQueue.main.async { [weak self] in self?.refreshToolTips() }
        }
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true || prefs.leftClickMenu {
            showMenu()
        } else {
            // Klik per bagian (gaya glyph): posisi klik menentukan bagian popover yang disorot
            var focus: MetricKind?
            if prefs.style.isGlyph, prefs.glyph.clickRegions, let e = event {
                focus = region(at: sender.convert(e.locationInWindow, from: nil), in: sender)
            }
            togglePopover(focus: focus)
        }
    }

    /// Titik di tombol status → koordinat gambar (y ke bawah, gambar berada di tengah tombol) → bagian glyph
    func region(at p: NSPoint, in view: NSView) -> MetricKind? {
        let b = view.bounds
        let ox = (b.width - barImageSize.width) / 2
        let oy = (b.height - barImageSize.height) / 2
        let pt = CGPoint(x: p.x - ox, y: (view.isFlipped ? p.y : b.height - p.y) - oy)
        return regions.first { $0.contains(pt) }?.kind
    }

    /// Tooltip per bagian: satu persegi tooltip per bagian glyph, teksnya diminta saat akan tampil
    /// supaya angkanya selalu terbaru.
    func refreshToolTips() {
        guard let btn = statusItem.button else { return }
        btn.removeAllToolTips()
        guard prefs.style.isGlyph, prefs.glyph.tooltips, !regions.isEmpty else { return }
        let b = btn.bounds
        let ox = (b.width - barImageSize.width) / 2
        let oy = (b.height - barImageSize.height) / 2
        for r in regions {
            for rect in r.rects {
                let y = btn.isFlipped ? oy + rect.minY : b.height - (oy + rect.maxY)
                btn.addToolTip(NSRect(x: ox + rect.minX, y: y, width: rect.width, height: rect.height), owner: self, userData: nil)
            }
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let k = region(at: point, in: view) else { return "" }
        return GlyphRenderer.tooltip(k, metricValues())
    }

    // MARK: popover

    func togglePopover(focus: MetricKind? = nil) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        // klik ikon saat popover terbuka: popover sudah ditutup oleh klik itu sendiri → jangan buka lagi
        if Date().timeIntervalSince(popoverLastClose) < 0.3 { return }
        LiveMetrics.shared.focus = focus
        disk = diskInfo(); bat = batteryInfo()
        pushLive()
        LiveMetrics.shared.refreshProcesses()
        popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        // .transient tidak selalu menutup popover saat klik indikator menu bar lain atau aplikasi lain,
        // karena aplikasi menu bar sering tidak benar-benar aktif. Pantau klik global juga.
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                self?.popover.performClose(nil)
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        popoverLastClose = Date()
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
    }

    // MARK: menu dropdown

    func showMenu() {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        let rows: [(NSMenuItem, String)] = [(cpuRow, "cpu"), (memRow, "memorychip"),
                                            (diskRow, "internaldrive"), (netRow, "network"),
                                            (batRow, "battery.100")]
        for (row, sym) in rows {
            row.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            row.isEnabled = true // tanpa action → hanya tampilan, warna tetap normal
            menu.addItem(row)
        }
        menu.addItem(.separator())

        // submenu: metrik yang tampil di menu bar
        let showMenu = NSMenu()
        for k in MetricKind.allCases {
            let it = NSMenuItem(title: k.title, action: #selector(toggleMetric(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = k.rawValue
            showMenu.addItem(it)
            metricItems.append(it)
        }
        let showItem = NSMenuItem(title: "Tampilkan di menu bar", action: nil, keyEquivalent: "")
        showItem.submenu = showMenu
        menu.addItem(showItem)

        // submenu: gaya tampilan (menggantikan centang "Mode ringkas" lama)
        let styleMenu = NSMenu()
        for st in IndicatorStyle.allCases {
            let it = NSMenuItem(title: st.title, action: #selector(setStyle(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = st.rawValue
            styleMenu.addItem(it)
            styleItems.append(it)
        }
        let styleItem = NSMenuItem(title: "Gaya tampilan", action: nil, keyEquivalent: "")
        styleItem.submenu = styleMenu
        menu.addItem(styleItem)

        // submenu: interval update
        let intMenu = NSMenu()
        for s in indicatorIntervals {
            let it = NSMenuItem(title: "\(Int(s)) detik", action: #selector(setInterval(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = s
            intMenu.addItem(it)
            intervalItems.append(it)
        }
        let intItem = NSMenuItem(title: "Interval update", action: nil, keyEquivalent: "")
        intItem.submenu = intMenu
        menu.addItem(intItem)

        loginItem.target = self
        menu.addItem(loginItem)
        // Semua pengaturan (gaya, glyph, urutan, isi popover, dll.) ada di satu jendela Pengaturan
        let settings = NSMenuItem(title: "Pengaturan…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        let am = NSMenuItem(title: "Buka Activity Monitor", action: #selector(openActivityMonitor), keyEquivalent: "")
        am.target = self
        menu.addItem(am)
        menu.addItem(updater.menuItem)
        let un = NSMenuItem(title: "Uninstall LiteMonitor…", action: #selector(uninstall), keyEquivalent: "")
        un.target = self
        menu.addItem(un)
        menu.addItem(NSMenuItem(title: "Keluar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func updateRows() {
        cpuRow.title = String(format: "CPU: %.0f%%", cpuPct)
        memRow.title = String(format: "Memori: %.1f dari %.0f GB (%.0f%%)", gib(mem.used), gib(mem.total), memPct)
        if let dk = disk {
            diskRow.title = String(format: "%@: %.0f dari %.0f GB terpakai — sisa %.0f GB",
                                   dk.name, gbDec(dk.used), gbDec(dk.total), gbDec(dk.total - dk.used))
        } else {
            diskRow.title = "Disk: tidak terbaca"
        }
        netRow.title = "Jaringan: ↑ \(fmtRate(rate.up, short: false))   ↓ \(fmtRate(rate.down, short: false))"
        if let b = bat {
            let state = b.charged ? "Terisi penuh" : b.charging ? "Mengisi daya" : b.onAC ? "Terhubung charger" : "Pakai baterai"
            batRow.title = "Baterai: \(b.percent)% — \(state)"
            batRow.isHidden = false
        } else {
            batRow.isHidden = true
        }
    }

    func updateChecks() {
        for it in metricItems {
            let k = MetricKind(rawValue: it.representedObject as? String ?? "")
            it.state = k.map { prefs.isOn($0) } == true ? .on : .off
        }
        for it in styleItems { it.state = (it.representedObject as? String) == prefs.style.rawValue ? .on : .off }
        for it in intervalItems { it.state = (it.representedObject as? Double) == prefs.interval ? .on : .off }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        disk = diskInfo(); bat = batteryInfo()
        updateRows()
        updateChecks()
    }
    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        // Lepas menu lagi agar klik kiri berikutnya kembali membuka popover
        if menu === self.menu { statusItem.menu = nil }
    }

    /// Menu bar aplikasi saat jendela Pengaturan terbuka (activation policy .regular). ⌘Q hanya menutup
    /// jendela Pengaturan supaya indikator tetap jalan; keluar sepenuhnya memakai ⌥⌘Q.
    func buildMainMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Tentang LiteMonitor", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        let settings = NSMenuItem(title: "Pengaturan…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Sembunyikan LiteMonitor", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(.separator())
        let close = NSMenuItem(title: "Tutup Pengaturan", action: #selector(closeSettings), keyEquivalent: "q")
        close.target = self
        appMenu.addItem(close)
        let quitAll = NSMenuItem(title: "Keluar dari LiteMonitor (indikator juga)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitAll.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(quitAll)
        let appItem = NSMenuItem(title: "LiteMonitor", action: nil, keyEquivalent: "")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let win = NSMenu(title: "Jendela")
        win.addItem(NSMenuItem(title: "Minimalkan", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        win.addItem(NSMenuItem(title: "Tutup Jendela", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        let winItem = NSMenuItem(title: "Jendela", action: nil, keyEquivalent: "")
        winItem.submenu = win
        main.addItem(winItem)
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
    }

    // MARK: jendela Pengaturan

    @objc func openSettings() {
        if popoverLoaded && popover.isShown { popover.performClose(nil) }
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 640),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Pengaturan LiteMonitor"
            w.contentViewController = NSHostingController(rootView: SettingsView())
            w.setContentSize(NSSize(width: 660, height: 640))
            w.minSize = NSSize(width: 560, height: 460)
            w.center()
            w.setFrameAutosaveName("LiteMonitorSettings") // ukuran & posisi jendela diingat
            w.isReleasedWhenClosed = false
            w.delegate = self
            settingsWindow = w
        }
        pushLive()
        let wasAccessory = NSApp.activationPolicy() != .regular
        NSApp.setActivationPolicy(.regular) // supaya jendela bisa di depan dan punya menu bar aplikasi
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Pindah dari .accessory ke .regular: menu bar aplikasi kadang baru bisa diklik setelah aktivasi berikutnya
        if wasAccessory { DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) } }
    }

    @objc func closeSettings() { settingsWindow?.performClose(nil) }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === settingsWindow else { return }
        NSApp.setActivationPolicy(.accessory) // kembali tanpa ikon di Dock
    }

    // Jendela muncul lagi (dari minimize / tertimpa jendela lain) → segarkan pratinjau tanpa menunggu tick
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if settingsVisible { pushLive() }
    }

    /// Pengaturan berubah → baca ulang, gambar ulang, dan sesuaikan interval timer
    @objc func indicatorSettingsChanged() {
        prefs = IndicatorPrefs.load(d)
        lastBarKey = nil
        updateBar()
        refreshToolTips()
        updateChecks()
        if timer?.timeInterval != prefs.interval { startTimer() }
    }

    // MARK: aksi

    /// Perubahan dari menu klik kanan lewat store yang sama dengan jendela Pengaturan, supaya keduanya sinkron
    @objc func toggleMetric(_ s: NSMenuItem) {
        guard let k = MetricKind(rawValue: s.representedObject as? String ?? "") else { return }
        IndicatorSettingsStore.shared.prefs.set(k, !prefs.isOn(k))
    }
    @objc func setStyle(_ s: NSMenuItem) {
        guard let st = IndicatorStyle(rawValue: s.representedObject as? String ?? "") else { return }
        IndicatorSettingsStore.shared.prefs.style = st
    }
    @objc func setInterval(_ s: NSMenuItem) {
        guard let v = s.representedObject as? Double else { return }
        IndicatorSettingsStore.shared.prefs.interval = v
    }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Gagal mengatur 'Buka saat login'"
            a.informativeText = "Pastikan LiteMonitor.app ada di folder Applications.\n\n\(error.localizedDescription)"
            a.runModal()
        }
        updateChecks()
    }
    @objc func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    /// Hapus LiteMonitor dari Mac: login item, pengaturan, lalu .app dipindahkan ke Tong Sampah
    @objc func uninstall() {
        let a = NSAlert()
        a.messageText = "Uninstall LiteMonitor?"
        a.informativeText = "LiteMonitor akan dihapus dari 'Buka saat login', pengaturannya dihapus, lalu LiteMonitor.app dipindahkan ke Tong Sampah dan aplikasi ditutup."
        a.alertStyle = .warning
        a.addButton(withTitle: "Uninstall")
        a.addButton(withTitle: "Batal")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }

        timer?.invalidate()
        try? SMAppService.mainApp.unregister()
        if let id = Bundle.main.bundleIdentifier {
            d.removePersistentDomain(forName: id)
            d.synchronize()
        }
        let appURL = Bundle.main.bundleURL
        if appURL.pathExtension != "app" || (try? FileManager.default.trashItem(at: appURL, resultingItemURL: nil)) == nil {
            // tidak punya izin tulis (mis. dipasang oleh admin lain) → minta pengguna menghapus manual
            let f = NSAlert()
            f.messageText = "LiteMonitor.app tidak bisa dipindahkan otomatis"
            f.informativeText = "Pengaturan sudah dihapus. Seret LiteMonitor.app ke Tong Sampah secara manual."
            f.runModal()
            NSWorkspace.shared.activateFileViewerSelecting([appURL])
        }
        NSApp.terminate(nil)
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // tanpa ikon di Dock
app.run()
