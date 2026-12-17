// LiteMonitor — Popover menu bar (klik kiri ikon indikator), diadaptasi dari popover MoleApp
// tanpa fitur pembersih: hanya ringkasan monitor (CPU, memori, disk, jaringan, baterai) dan
// daftar proses terberat. Klik kanan ikon tetap membuka menu lengkap.
// Isi popover bisa diatur di Pengaturan > Popover (kunci @AppStorage sama, jadi langsung sinkron).

import AppKit
import SwiftUI

// MARK: - Palet & tipografi

enum Palette {
    /// Aksen mengikuti warna aksen sistem (System Settings > Appearance)
    static let accent = Color.accentColor
    static let ok = Color(nsColor: .systemGreen)
    static let warn = Color(nsColor: .systemOrange)
    static let crit = Color(nsColor: .systemRed)

    static func level(_ pct: Double, warn w: Double = 65, crit c: Double = 85) -> Color {
        pct >= c ? crit : (pct >= w ? warn : ok)
    }

    /// Disk wajar terisi 70%; peringatan baru muncul saat ruang mulai sempit.
    static func diskLevel(_ pct: Double) -> Color {
        level(pct, warn: 80, crit: 90)
    }
}

extension Font {
    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

// MARK: - Proses terberat
// Satu panggilan ps memberi daftar CPU dan RAM sekaligus; dipanggil hanya selama popover terbuka.

struct TopProcess: Identifiable, Equatable {
    let id: Int
    let name: String
    /// Persen CPU dari ps (bisa di atas 100% untuk proses multi-core)
    let cpu: Double
    let rssBytes: Int64
    let memPercent: Double
}

enum TopProcessSampler {
    static func sample(limit: Int, completion: @escaping (_ byCPU: [TopProcess], _ byMem: [TopProcess]) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/ps")
            proc.arguments = ["-Aco", "pid=,pcpu=,rss=,pmem=,comm="]
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            var all: [TopProcess] = []
            if (try? proc.run()) != nil {
                let data = out.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let ownPID = Int(proc.processIdentifier)
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
                    guard f.count == 5, let pid = Int(f[0]), pid != ownPID, let rss = Int64(f[2]) else { continue }
                    // ps bisa memakai koma desimal pada locale tertentu
                    let cpu = Double(f[1].replacingOccurrences(of: ",", with: ".")) ?? 0
                    let pmem = Double(f[3].replacingOccurrences(of: ",", with: ".")) ?? 0
                    all.append(TopProcess(id: pid, name: String(f[4]), cpu: cpu, rssBytes: rss * 1024, memPercent: pmem))
                }
            }
            let byCPU = Array(all.sorted { $0.cpu > $1.cpu }.prefix(limit))
            let byMem = Array(all.sorted { $0.rssBytes > $1.rssBytes }.prefix(limit))
            DispatchQueue.main.async { completion(byCPU, byMem) }
        }
    }
}

// MARK: - Live Metrics (dibagi antara indikator menu bar, popover, dan pratinjau di Pengaturan)

final class LiveMetrics: ObservableObject {
    static let shared = LiveMetrics()

    @Published var cpu: Double = 0
    @Published var memUsed: UInt64 = 0
    @Published var memTotal: UInt64 = 1
    @Published var disk = DiskInfo.unknown
    @Published var netUp: Double = 0
    @Published var netDown: Double = 0
    @Published var battery: Battery?
    /// Diisi Updater saat ada rilis LiteMonitor yang lebih baru (ditampilkan di popover)
    @Published var updateVersion: String?
    /// Bagian yang diklik di glyph menu bar (disorot di popover); nil = klik biasa
    @Published var focus: MetricKind?
    /// Proses terberat untuk popover, diisi refreshProcesses()
    @Published var topCPU: [TopProcess] = []
    @Published var topMem: [TopProcess] = []

    private var procLoading = false

    var memPercent: Double {
        memTotal > 0 ? Double(memUsed) / Double(memTotal) * 100.0 : 0
    }

    func update(cpu: Double, memUsed: UInt64, memTotal: UInt64, disk: DiskInfo, netUp: Double, netDown: Double, bat: Battery?) {
        // Hanya tulis nilai yang berubah: setiap set @Published memicu SwiftUI menghitung ulang view
        if self.cpu != cpu { self.cpu = cpu }
        if self.memUsed != memUsed { self.memUsed = memUsed }
        if self.memTotal != memTotal { self.memTotal = memTotal }
        if self.disk != disk { self.disk = disk }
        if self.netUp != netUp { self.netUp = netUp }
        if self.netDown != netDown { self.netDown = netDown }
        if self.battery != bat { self.battery = bat }
    }

    /// Membaca proses terberat (CPU dan RAM) dari ps; dilewati bila kedua daftar dimatikan di Pengaturan > Popover.
    func refreshProcesses() {
        let d = UserDefaults.standard
        let wantCPU = d.bool(forKey: PopoverPrefs.showTopCPU)
        let wantMem = d.bool(forKey: PopoverPrefs.showTopMem)
        guard wantCPU || wantMem, !procLoading else { return }
        procLoading = true
        TopProcessSampler.sample(limit: PopoverPrefs.countRange.upperBound) { [weak self] byCPU, byMem in
            guard let self else { return }
            self.procLoading = false
            if wantCPU, self.topCPU != byCPU { self.topCPU = byCPU }
            if wantMem, self.topMem != byMem { self.topMem = byMem }
        }
    }
}

// MARK: - Pengaturan isi popover

struct PopoverActions {
    /// Ikon cog: membuka jendela Pengaturan (satu-satunya tempat pengaturan lengkap)
    let openSettings: () -> Void
    let openActivityMonitor: () -> Void
    let checkUpdate: () -> Void
    let quit: () -> Void
}

/// Kunci UserDefaults dibaca @AppStorage di popover dan di Pengaturan > Popover,
/// jadi keduanya selalu sinkron tanpa notifikasi tambahan.
enum PopoverPrefs {
    static let showHeader = "popShowHeader"
    static let showCPU = "popShowCPU"
    static let showMem = "popShowMem"
    static let showDisk = "popShowDisk"
    static let showNetBat = "popShowNetBat"
    static let showTopCPU = "popShowTopCPU"
    static let topCPUCount = "popTopCPUCount"
    static let showTopMem = "popShowTopMem"
    static let topMemCount = "popTopMemCount"
    /// Nilai di daftar proses: CPU persen (bawaan) atau angka (core terpakai),
    /// RAM angka (bawaan, MB/GB) atau persen dari total RAM
    static let topCPUAsNumber = "popTopCPUAsNumber"
    static let topMemAsNumber = "popTopMemAsNumber"

    /// Batas jumlah baris daftar proses
    static let countRange = 1...10

    static let registeredDefaults: [String: Any] = [
        showHeader: true,
        showCPU: true,
        showMem: true,
        showDisk: true,
        showNetBat: true,
        showTopCPU: true,
        topCPUCount: 3,
        showTopMem: true,
        topMemCount: 3,
        topCPUAsNumber: false,
        topMemAsNumber: true
    ]

    /// Persen CPU ps → core terpakai (100% = 1 core). 2 desimal di bawah 10 core, contoh "0.48 core"
    static func formatCores(_ pcpu: Double) -> String {
        let c = max(0, pcpu) / 100
        return c < 9.995 ? String(format: "%.2f core", c) : String(format: "%.1f core", c)
    }

    static func clampCount(_ n: Int) -> Int {
        min(max(n, countRange.lowerBound), countRange.upperBound)
    }

    static func resetDefaults(_ d: UserDefaults = .standard) {
        for k in registeredDefaults.keys { d.removeObject(forKey: k) }
    }
}

// MARK: - Komponen UI

struct Meter: View {
    let label: String
    let value: String
    let fraction: Double
    var tint: Color = Palette.ok

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(value)
                    .font(.system(.caption, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(3, g.size.width * CGFloat(min(1, max(0, fraction)))))
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Daftar proses terberat yang ringkas untuk popover. Jumlah baris selalu `count` (baris kosong
/// diisi tanda pisah) supaya tinggi popover tidak melompat saat data pertama datang.
struct ProcessMiniList: View {
    let title: String
    let symbol: String
    let rows: [TopProcess]
    let count: Int
    let value: (TopProcess) -> String
    let amount: (TopProcess) -> Double
    let tint: (TopProcess) -> Color

    var body: some View {
        let shown = Array(rows.prefix(count))
        let top = max(0.0001, shown.map(amount).max() ?? 1)
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(0..<count, id: \.self) { i in
                if i < shown.count {
                    let p = shown[i]
                    row(name: p.name, value: value(p), fraction: amount(p) / top, tint: tint(p))
                        .help("\(p.name) (PID \(p.id))")
                } else {
                    row(name: "—", value: "", fraction: 0, tint: .clear)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func row(name: String, value: String, fraction: Double, tint: Color) -> some View {
        HStack(spacing: 8) {
            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(tint.opacity(0.85))
                    .frame(width: max(fraction > 0 ? 2 : 0, 56 * CGFloat(min(1, fraction))))
            }
            .frame(width: 56, height: 5)
            Text(value)
                .monospacedDigit()
                .frame(width: 64, alignment: .trailing)
        }
        .font(.system(.caption, design: .rounded))
    }
}

// MARK: - Popover

struct PopoverView: View {
    @ObservedObject var live = LiveMetrics.shared
    let actions: PopoverActions

    /// Init eksplisit: properti @AppStorage private membuat memberwise init tidak terlihat dari main.swift
    init(actions: PopoverActions) {
        self.actions = actions
    }

    @AppStorage(PopoverPrefs.showHeader) private var showHeader = true
    @AppStorage(PopoverPrefs.showCPU) private var showCPU = true
    @AppStorage(PopoverPrefs.showMem) private var showMem = true
    @AppStorage(PopoverPrefs.showDisk) private var showDisk = true
    @AppStorage(PopoverPrefs.showNetBat) private var showNetBat = true
    @AppStorage(PopoverPrefs.showTopCPU) private var showTopCPU = true
    @AppStorage(PopoverPrefs.topCPUCount) private var topCPUCount = 3
    @AppStorage(PopoverPrefs.showTopMem) private var showTopMem = true
    @AppStorage(PopoverPrefs.topMemCount) private var topMemCount = 3
    @AppStorage(PopoverPrefs.topCPUAsNumber) private var topCPUAsNumber = false
    @AppStorage(PopoverPrefs.topMemAsNumber) private var topMemAsNumber = true

    private var hasMeters: Bool { showCPU || showMem || showDisk || showNetBat }
    private var hasProcs: Bool { showTopCPU || showTopMem }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showHeader {
                header
            }

            if hasMeters {
                meters
            }

            if hasProcs {
                if showHeader || hasMeters { Divider() }
                processes
            }

            if showHeader || hasMeters || hasProcs {
                Divider()
            }

            if let v = live.updateVersion {
                Button(action: actions.checkUpdate) {
                    Label("Update tersedia: \(v)", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Palette.accent)
                .help("Unduh dan pasang versi baru LiteMonitor")
            }

            HStack(spacing: 12) {
                Button("Activity Monitor", action: actions.openActivityMonitor)
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button(action: actions.openSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Buka Pengaturan")
                Button(action: actions.quit) { Image(systemName: "power") }
                    .buttonStyle(.borderless)
                    .help("Keluar dari LiteMonitor")
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "gauge")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.accent))
            VStack(alignment: .leading, spacing: 2) {
                Text("LiteMonitor").font(.rounded(15, .bold))
                Text(machineLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    /// Contoh: "8 core · 16 GB RAM · aktif 2h 5j"
    private var machineLine: String {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let ram = String(format: "%.0f GB", gib(live.memTotal))
        return "\(cores) core · \(ram) RAM · aktif \(uptimeText)"
    }

    private var uptimeText: String {
        let t = Int(ProcessInfo.processInfo.systemUptime)
        let dd = t / 86_400, hh = (t % 86_400) / 3600, mm = (t % 3600) / 60
        if dd > 0 { return "\(dd)h \(hh)j" }
        if hh > 0 { return "\(hh)j \(mm)m" }
        return "\(mm)m"
    }

    private var meters: some View {
        VStack(spacing: 5) {
            if showCPU {
                Meter(label: "CPU", value: String(format: "%.0f%%", live.cpu), fraction: live.cpu / 100, tint: Palette.level(live.cpu))
                    .metricFocus(live.focus == .cpu)
            }
            if showMem {
                Meter(
                    label: "Memori",
                    value: "\(formatBytes(Int64(live.memUsed))) / \(formatBytes(Int64(live.memTotal)))",
                    fraction: live.memPercent / 100,
                    tint: Palette.level(live.memPercent)
                )
                .metricFocus(live.focus == .mem)
            }
            if showDisk {
                Meter(
                    label: live.disk.name,
                    value: live.disk.total > 0 ? "\(formatBytes(live.disk.free)) sisa" : "tidak terbaca",
                    fraction: live.disk.percent / 100,
                    tint: Palette.diskLevel(live.disk.percent)
                )
                .metricFocus(live.focus == .disk)
            }
            if showNetBat {
                HStack {
                    HStack {
                        Label(formatNetRate(live.netDown), systemImage: "arrow.down")
                        Spacer()
                        Label(formatNetRate(live.netUp), systemImage: "arrow.up")
                    }
                    .metricFocus(live.focus == .net)
                    if let b = live.battery {
                        Spacer()
                        Label("\(b.percent)%", systemImage: b.charging || b.onAC ? "battery.100.bolt" : "battery.75")
                            .metricFocus(live.focus == .bat)
                            .help(b.charged ? "Terisi penuh" : b.charging ? "Mengisi daya" : b.onAC ? "Terhubung charger" : "Pakai baterai")
                    }
                }
                .font(.system(.caption, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
    }

    /// Proses terberat dibaca dari ps oleh LiveMetrics.refreshProcesses() selama popover terbuka
    private var processes: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showTopCPU {
                ProcessMiniList(
                    title: "Proses terberat · CPU",
                    symbol: "cpu",
                    rows: live.topCPU,
                    count: PopoverPrefs.clampCount(topCPUCount),
                    value: { topCPUAsNumber ? PopoverPrefs.formatCores($0.cpu) : String(format: "%.1f%%", $0.cpu) },
                    amount: { $0.cpu },
                    tint: { Palette.level($0.cpu) }
                )
            }
            if showTopMem {
                ProcessMiniList(
                    title: "Proses terberat · RAM",
                    symbol: "memorychip",
                    rows: live.topMem,
                    count: PopoverPrefs.clampCount(topMemCount),
                    value: { topMemAsNumber ? formatBytes($0.rssBytes) : String(format: "%.1f%%", $0.memPercent) },
                    amount: { Double($0.rssBytes) },
                    tint: { Palette.level($0.memPercent, warn: 10, crit: 20) }
                )
            }
        }
    }
}

// MARK: - Pengaturan > Popover
// Dipasang di dalam Form tab Popover di jendela Pengaturan. Memakai kunci @AppStorage yang sama dengan
// PopoverView, jadi popover yang sedang terbuka langsung ikut berubah.

struct PopoverSettingsSections: View {
    @AppStorage(PopoverPrefs.showHeader) private var showHeader = true
    @AppStorage(PopoverPrefs.showCPU) private var showCPU = true
    @AppStorage(PopoverPrefs.showMem) private var showMem = true
    @AppStorage(PopoverPrefs.showDisk) private var showDisk = true
    @AppStorage(PopoverPrefs.showNetBat) private var showNetBat = true
    @AppStorage(PopoverPrefs.showTopCPU) private var showTopCPU = true
    @AppStorage(PopoverPrefs.topCPUCount) private var topCPUCount = 3
    @AppStorage(PopoverPrefs.showTopMem) private var showTopMem = true
    @AppStorage(PopoverPrefs.topMemCount) private var topMemCount = 3
    @AppStorage(PopoverPrefs.topCPUAsNumber) private var topCPUAsNumber = false
    @AppStorage(PopoverPrefs.topMemAsNumber) private var topMemAsNumber = true

    init() {}

    var body: some View {
        Section {
            Toggle("Judul (core, RAM, lama menyala)", isOn: $showHeader)
            Toggle("CPU", isOn: $showCPU)
            Toggle("Memori", isOn: $showMem)
            Toggle("Disk", isOn: $showDisk)
            Toggle("Jaringan & baterai", isOn: $showNetBat)
        } header: {
            Text("Ringkasan")
        } footer: {
            note("Klik per bagian pada gaya glyph menyorot bagian yang sama di popover.")
        }

        Section {
            Toggle("Proses terberat menurut CPU", isOn: $showTopCPU)
            Stepper(value: countBinding($topCPUCount), in: PopoverPrefs.countRange) {
                Text("Jumlah baris CPU: \(PopoverPrefs.clampCount(topCPUCount))")
            }
            .disabled(!showTopCPU)
            Picker("Nilai CPU", selection: $topCPUAsNumber) {
                Text("Persen (%)").tag(false)
                Text("Angka (core terpakai)").tag(true)
            }
            .disabled(!showTopCPU)
            Toggle("Proses terberat menurut RAM", isOn: $showTopMem)
            Stepper(value: countBinding($topMemCount), in: PopoverPrefs.countRange) {
                Text("Jumlah baris RAM: \(PopoverPrefs.clampCount(topMemCount))")
            }
            .disabled(!showTopMem)
            Picker("Nilai RAM", selection: $topMemAsNumber) {
                Text("Persen (% dari total RAM)").tag(false)
                Text("Angka (MB/GB terpakai)").tag(true)
            }
            .disabled(!showTopMem)
        } header: {
            Text("Proses terberat")
        } footer: {
            note("Dibaca dari ps setiap interval update, hanya selama popover terbuka. Persen CPU per proses bisa di atas 100% untuk proses yang memakai banyak core; core terpakai = persen CPU ÷ 100.")
        }
    }

    private func note(_ t: String) -> some View {
        Text(t)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Nilai lama di luar rentang (mis. diubah lewat defaults write) dijepit ke 1...10
    private func countBinding(_ b: Binding<Int>) -> Binding<Int> {
        Binding(get: { PopoverPrefs.clampCount(b.wrappedValue) }, set: { b.wrappedValue = PopoverPrefs.clampCount($0) })
    }
}

extension View {
    /// Sorotan bagian popover yang dibuka lewat klik per bagian di glyph menu bar.
    /// Padding selalu dipasang supaya tata letak tidak bergeser saat sorotan berpindah.
    func metricFocus(_ on: Bool) -> some View {
        padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Palette.accent.opacity(on ? 0.14 : 0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Palette.accent.opacity(on ? 0.55 : 0), lineWidth: 1)
            )
    }
}
