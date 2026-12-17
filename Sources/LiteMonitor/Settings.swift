// LiteMonitor — Jendela Pengaturan (halaman admin), diadaptasi dari halaman Pengaturan MoleApp
// tanpa fitur pembersih. Satu halaman ringkas bergaya System Settings dengan pratinjau indikator
// live di baris judul dan 3 tab:
// - Indikator: gaya tampilan, interval, metrik beserta urutannya; bila gaya glyph dipilih, di bawahnya
//   muncul pengaturan glyph (slot glyph tunggal, tata letak & ikon glyph baris, interaksi, warna
//   peringatan, opsi lanjutan).
// - Popover: bagian ringkasan dan proses terberat (Popover.swift).
// - Aplikasi: buka saat login, aksi klik kiri, versi & pembaruan, Activity Monitor, uninstall, keluar.
// Setiap perubahan indikator disimpan ke UserDefaults lalu dikirim lewat .indicatorSettingsChanged
// supaya AppDelegate langsung menggambar ulang menu bar.

import AppKit
import ServiceManagement
import SwiftUI

/// Sumber tunggal pengaturan indikator untuk jendela Pengaturan dan menu klik kanan
final class IndicatorSettingsStore: ObservableObject {
    static let shared = IndicatorSettingsStore()

    @Published var prefs: IndicatorPrefs {
        didSet {
            guard prefs != oldValue else { return }
            prefs.save()
            NotificationCenter.default.post(name: .indicatorSettingsChanged, object: nil)
        }
    }

    private init() {
        prefs = IndicatorPrefs.load()
    }

    func resetDefaults() {
        let d = UserDefaults.standard
        for k in IndicatorPrefs.registeredDefaults.keys { d.removeObject(forKey: k) }
        // load() membaca nilai bawaan yang didaftarkan AppDelegate
        prefs = IndicatorPrefs.load(d)
        NotificationCenter.default.post(name: .indicatorSettingsChanged, object: nil)
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case indicator, popover, app
    var id: String { rawValue }
    var title: String {
        switch self {
        case .indicator: return "Indikator"
        case .popover: return "Popover"
        case .app: return "Aplikasi"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var live = LiveMetrics.shared
    @ObservedObject var store = IndicatorSettingsStore.shared
    @AppStorage("settingsTab") private var tab: SettingsTab = .indicator
    @AppStorage("settingsAdvanced") private var showAdvanced = false
    @State private var loginOn = false
    @Environment(\.colorScheme) private var scheme

    /// Aksi yang sama dengan menu klik kanan (cek pembaruan, Activity Monitor, uninstall) dijalankan AppDelegate
    private var appDelegate: AppDelegate? { NSApp.delegate as? AppDelegate }

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { loginOn },
            set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                } catch {
                    let a = NSAlert()
                    a.messageText = "Gagal mengatur 'Buka saat login'"
                    a.informativeText = "Pastikan LiteMonitor.app ada di folder Applications.\n\n\(error.localizedDescription)"
                    a.runModal()
                }
                loginOn = SMAppService.mainApp.status == .enabled
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form {
                switch tab {
                case .indicator:
                    indicatorTab
                    if store.prefs.style.isGlyph { glyphSections }
                case .popover: PopoverSettingsSections()
                case .app: appTab
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 560, minHeight: 460)
        .onAppear { loginOn = SMAppService.mainApp.status == .enabled }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Palette.accent))
            Text("Pengaturan").font(.rounded(17, .bold))
            Picker("", selection: $tab) {
                ForEach(SettingsTab.allCases) { t in
                    Text(t.title).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 8)
            preview
            Button {
                // Tab Popover punya bawaan sendiri; tab lain mengembalikan pengaturan indikator
                if tab == .popover {
                    PopoverPrefs.resetDefaults()
                } else {
                    store.resetDefaults()
                }
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(.borderless)
            .help(tab == .popover ? "Kembalikan isi popover ke bawaan" : "Kembalikan pengaturan indikator ke bawaan")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func footnote(_ t: String) -> some View {
        Text(t)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Tab Indikator

    @ViewBuilder
    private var indicatorTab: some View {
        Section {
            Picker("Gaya tampilan", selection: $store.prefs.style) {
                ForEach(IndicatorStyle.allCases) { st in
                    Text(st.title).tag(st)
                }
            }
            Picker("Interval update", selection: $store.prefs.interval) {
                ForEach(indicatorIntervals, id: \.self) { s in
                    Text("\(Int(s)) detik").tag(s)
                }
            }
            .pickerStyle(.segmented)
        } footer: {
            footnote("\(store.prefs.style.detail). Interval lebih panjang lebih hemat CPU dan baterai; disk dibaca tiap 15 update, baterai tiap 5 update.")
        }

        Section {
            ForEach(Array(store.prefs.order.enumerated()), id: \.element) { i, k in
                metricRow(k, index: i)
            }
        } header: {
            Text("Metrik di menu bar & urutan")
        } footer: {
            if store.prefs.style == .glyphSingle {
                footnote("Glyph tunggal (B) memakai isi slot di bagian Glyph tunggal (B) di bawah, bukan daftar ini.")
            } else if store.prefs.bat && live.battery == nil {
                footnote("Baterai internal tidak terdeteksi, jadi metrik ini tidak tampil di Mac ini.")
            }
        }
    }

    private func metricRow(_ k: MetricKind, index: Int) -> some View {
        HStack(spacing: 6) {
            Label(k.title, systemImage: k.symbol)
            Spacer()
            Button { move(k, -1) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("Pindah ke kiri")
            Button { move(k, 1) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.borderless)
                .disabled(index == store.prefs.order.count - 1)
                .help("Pindah ke kanan")
            Toggle("", isOn: Binding(get: { store.prefs.isOn(k) }, set: { store.prefs.set(k, $0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }

    private func move(_ k: MetricKind, _ d: Int) {
        var o = store.prefs.order
        guard let i = o.firstIndex(of: k), o.indices.contains(i + d) else { return }
        o.swapAt(i, i + d)
        store.prefs.order = o
    }

    // MARK: Bagian glyph (tampil di tab Indikator hanya saat gaya glyph dipilih)

    private func centerLabel(_ k: MetricKind) -> String {
        GlyphRenderer.centerIsNumber(k) ? "\(k.short) (angka)" : k.short
    }

    @ViewBuilder
    private var glyphSections: some View {
        if store.prefs.style == .glyphSingle {
            Section {
                Picker("Cincin", selection: $store.prefs.glyph.ring) {
                    ForEach(GlyphPrefs.ringOptions) { k in Text(k.short).tag(k) }
                }
                Picker("Pusat", selection: $store.prefs.glyph.center) {
                    ForEach(GlyphPrefs.centerOptions) { k in Text(centerLabel(k)).tag(Optional(k)) }
                    Text("Kosong").tag(MetricKind?.none)
                }
                Picker("Titik", selection: $store.prefs.glyph.dots) {
                    ForEach(GlyphPrefs.dotsOptions) { k in Text(k.short).tag(Optional(k)) }
                    Text("Kosong").tag(MetricKind?.none)
                }
            } header: {
                Text("Glyph tunggal (B)")
            } footer: {
                footnote("Cincin = panjang busur. Pusat = busur internet, baterai mini, atau angka (CPU/RAM % atau angka, storage % atau GB sisa). Titik = 5 titik terisi.")
            }
        }

        if store.prefs.style == .glyphRow {
            Section {
                Picker("Tata letak", selection: $store.prefs.glyph.rowLayout) {
                    ForEach(GlyphLayout.allCases) { m in Text(m.title).tag(m) }
                }
                .pickerStyle(.segmented)
                Picker("Ikon CPU", selection: $store.prefs.glyph.cpuIcon) {
                    ForEach(GlyphPrefs.cpuIconOptions) { i in Text(i == .ring ? "Lingkaran (chip di tengah)" : i.title).tag(i) }
                }
                Picker("Ikon RAM", selection: $store.prefs.glyph.memIcon) {
                    ForEach(GlyphPrefs.memIconOptions) { i in Text(i.title).tag(i) }
                }
                Picker("Ikon Internet", selection: $store.prefs.glyph.netIcon) {
                    ForEach(GlyphPrefs.netIconOptions) { i in Text(i.title).tag(i) }
                }
                Picker("Ikon Baterai", selection: $store.prefs.glyph.batIcon) {
                    ForEach(GlyphPrefs.batIconOptions) { i in Text(i.title).tag(i) }
                }
            } header: {
                Text("Glyph baris (A)")
            } footer: {
                footnote("Dua baris (grid) memakai ikon mini dan lebarnya kira-kira separuh. Urutan metrik mengisi kolom dari atas ke bawah, lalu ke kanan.")
            }
        }

        Section {
            Toggle("Klik per bagian membuka popover di bagian itu", isOn: $store.prefs.glyph.clickRegions)
            Toggle("Tooltip angka tepat saat kursor di atas bagian", isOn: $store.prefs.glyph.tooltips)
        } header: {
            Text("Interaksi")
        } footer: {
            footnote("Pada gaya teks, klik kiri selalu membuka popover biasa. Klik kanan (atau Control-klik) tetap membuka menu lengkap.")
        }

        Section {
            Toggle("Warnai bagian yang kritis", isOn: $store.prefs.glyph.warnColors)
            Group {
                Stepper(value: $store.prefs.glyph.warnBattery, in: 5...50, step: 5) {
                    Text("Baterai merah di bawah \(store.prefs.glyph.warnBattery)%")
                }
                Stepper(value: $store.prefs.glyph.warnDisk, in: 1...30, step: 1) {
                    Text("Disk oranye bila sisa di bawah \(store.prefs.glyph.warnDisk)%")
                }
                Toggle("Peringatan CPU tinggi", isOn: $store.prefs.glyph.warnCPUOn)
                Stepper(value: $store.prefs.glyph.warnCPU, in: 50...100, step: 5) {
                    Text("CPU merah di atas \(store.prefs.glyph.warnCPU)%")
                }
                .disabled(!store.prefs.glyph.warnCPUOn)
            }
            .disabled(!store.prefs.glyph.warnColors)
        } header: {
            Text("Warna peringatan")
        } footer: {
            footnote("Mati = ikon murni monokrom seperti ikon sistem. Hidup = hanya bagian kritis yang diwarnai (baterai merah, disk oranye).")
        }

        Section {
            Toggle("Tampilkan opsi lanjutan", isOn: $showAdvanced)
        }

        if showAdvanced {
            Section {
                Picker("Angka CPU", selection: $store.prefs.glyph.cpuShowsNumber) {
                    Text("Persen (%)").tag(false)
                    Text("Angka (core terpakai)").tag(true)
                }
                Picker("Angka RAM", selection: $store.prefs.glyph.memShowsNumber) {
                    Text("Persen (%)").tag(false)
                    Text("Angka (GB terpakai)").tag(true)
                }
                Picker("Isian storage", selection: $store.prefs.glyph.diskShowsFree) {
                    Text("% terpakai").tag(false)
                    Text("% sisa").tag(true)
                }
                Picker("Arah internet", selection: $store.prefs.glyph.netDirection) {
                    ForEach(NetDirection.allCases) { d in Text(d.title).tag(d) }
                }
                Picker("Ambang busur", selection: $store.prefs.glyph.netFast) {
                    Text("Rumahan (10 KB/s · 1 MB/s · 10 MB/s)").tag(false)
                    Text("Cepat (100 KB/s · 10 MB/s · 100 MB/s)").tag(true)
                }
                Toggle("Petir saat mengisi daya", isOn: $store.prefs.glyph.bolt)
            } header: {
                Text("Cara membaca metrik")
            } footer: {
                footnote("Angka CPU/RAM berlaku untuk angka di samping glyph dan angka di pusat glyph tunggal (B); isian ikon tetap sebanding persennya. Core terpakai = persen CPU × jumlah core.")
            }

            Section {
                LabeledContent("Angka di samping") {
                    HStack(spacing: 10) {
                        ForEach(MetricKind.allCases) { k in
                            Toggle(k.short, isOn: numberBinding(k))
                                .toggleStyle(.checkbox)
                        }
                    }
                }
                Picker("Ukuran glyph", selection: $store.prefs.glyph.small) {
                    Text("Standar").tag(false)
                    Text("Kecil").tag(true)
                }
                .pickerStyle(.segmented)
                Picker("Jarak antar glyph", selection: $store.prefs.glyph.tight) {
                    Text("Normal").tag(false)
                    Text("Rapat").tag(true)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Angka & ukuran")
            } footer: {
                footnote("Pada glyph tunggal (B), angka di samping hanya tampil untuk metrik di cincin.")
            }
        }
    }

    private func numberBinding(_ k: MetricKind) -> Binding<Bool> {
        Binding(
            get: { store.prefs.glyph.numbers.contains(k) },
            set: { on in
                if on { store.prefs.glyph.numbers.insert(k) } else { store.prefs.glyph.numbers.remove(k) }
            }
        )
    }

    // MARK: Tab Aplikasi: isi menu klik kanan selain pengaturan indikator

    @ViewBuilder
    private var appTab: some View {
        Section {
            Toggle("Buka saat login", isOn: loginBinding)
            Picker("Klik kiri ikon membuka", selection: $store.prefs.leftClickMenu) {
                Text("Popover (ringkasan)").tag(false)
                Text("Menu (seperti versi lama)").tag(true)
            }
        } header: {
            Text("Umum")
        } footer: {
            footnote("Klik kanan (atau Control-klik) selalu membuka menu lengkap.")
        }

        Section {
            LabeledContent("LiteMonitor", value: "v\(Updater.current)")
            HStack {
                if let v = live.updateVersion {
                    Label("Update tersedia: \(v)", systemImage: "arrow.down.circle.fill")
                        .foregroundStyle(Palette.accent)
                } else {
                    Text("Dicek otomatis saat dibuka lalu sehari sekali")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(live.updateVersion == nil ? "Cek pembaruan…" : "Update sekarang…") {
                    appDelegate?.updater.checkNow()
                }
            }
        } header: {
            Text("Versi & pembaruan")
        }

        Section {
            actionRow("Activity Monitor", "chart.bar.xaxis", "Buka") {
                appDelegate?.openActivityMonitor()
            }
            actionRow("Uninstall LiteMonitor", "trash", "Uninstall…", destructive: true) {
                appDelegate?.uninstall()
            }
            actionRow("Keluar dari LiteMonitor", "power", "Keluar") {
                NSApp.terminate(nil)
            }
        } header: {
            Text("LiteMonitor")
        } footer: {
            footnote("Uninstall meminta konfirmasi dulu, lalu menghapus LiteMonitor dari Buka saat login, menghapus pengaturannya, dan memindahkan LiteMonitor.app ke Tong Sampah.")
        }
    }

    private func actionRow(_ title: String, _ symbol: String, _ button: String, destructive: Bool = false, _ action: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Button(button, role: destructive ? .destructive : nil, action: action)
        }
    }

    // MARK: Pratinjau

    /// Gambar indikator memakai renderer yang sama dengan menu bar, dengan angka live saat ini
    private var preview: some View {
        let values = MetricValues(
            cpu: live.cpu, memPercent: live.memPercent, memUsed: live.memUsed, memTotal: live.memTotal,
            disk: live.disk, up: live.netUp, down: live.netDown, bat: live.battery
        )
        let layout = IndicatorLayout(store.prefs, values, dark: scheme == .dark)
        let rendered = layout.render()
        let img = rendered?.image
            ?? NSImage(systemSymbolName: "gauge", accessibilityDescription: "LiteMonitor")
            ?? NSImage(size: NSSize(width: 16, height: 16))
        return Image(nsImage: img)
            .renderingMode(img.isTemplate || rendered == nil ? .template : .original)
            .foregroundStyle(scheme == .dark ? Color.white : Color.black)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .help(layout.isEmpty ? "Semua metrik dimatikan: menu bar hanya menampilkan ikon kecil." : "Pratinjau menu bar dengan angka live")
    }
}
