# LiteMonitor

Indikator sistem **ringan** untuk menu bar macOS: CPU, RAM, SSD, jaringan, dan baterai.
Dibuat dengan Swift + AppKit (popover & Pengaturan memakai SwiftUI), tanpa dependensi.
Sejak v1.4.0 tampilan indikator, popover, dan halaman Pengaturannya mengikuti indikator MoleApp
(khusus fitur monitor; fitur pembersih/penghapus Mole tidak ikut).

![Menu LiteMonitor](docs/screenshots/menu.png)

![Mode tampilan di menu bar](docs/screenshots/menubar-modes.png)

> Gambar di atas adalah mockup. Tampilan asli bisa sedikit berbeda.

## Fitur

- CPU, memori (cara hitung sama seperti Activity Monitor), sisa SSD, kecepatan jaringan, baterai
- **4 gaya indikator**:
  - **Teks 2 baris** (bawaan) atau **teks ringkas** (1 baris, ikon + angka)
  - **Glyph baris (A)**: bentuk per metrik ala ikon Apple (CPU = cincin/kotak CPU/batang/garis,
    RAM = garis sejajar/batang sinyal, Internet = kipas busur/batang sinyal, Baterai = horizontal/vertikal/
    lingkaran/batang lurus, SSD = silinder berisi), satu baris atau **grid dua baris** (lebar ±separuh)
  - **Glyph tunggal (B)**: cincin + pusat + titik, ±22 pt, aman untuk MacBook bernotch;
    isi cincin, pusat (busur internet, baterai mini, atau angka CPU/RAM/SSD), dan titik bisa dipilih
- Pilih metrik yang tampil di menu bar **beserta urutannya**
- Gaya glyph: klik per bagian membuka popover dengan bagian itu disorot, tooltip angka tepat,
  warna peringatan (baterai merah, disk oranye, CPU tinggi) dengan ambang yang bisa diatur,
  opsi lanjutan (persen atau angka core/GB, arah & ambang internet, petir, angka di samping glyph, ukuran, jarak)
- **Popover klik kiri**: meter CPU/memori/disk, jaringan & baterai, serta **proses terberat menurut CPU
  dan RAM** (jumlah baris 1–10, nilai persen atau angka). Isinya bisa diatur. Klik kanan tetap membuka menu.
- **Jendela Pengaturan** (klik kanan → Pengaturan… atau ⌘,) dengan pratinjau indikator live dan tab
  Indikator, Popover, Aplikasi
- Interval update 1 / 2 / 5 detik
- Buka saat login
- Ikon otomatis mengikuti tema terang/gelap
- Hemat sumber daya: sekitar 15–25 MB RAM, CPU hampir 0%
- Update ke versi terbaru langsung dari menu
- Uninstall langsung dari menu

## Instalasi

**Opsi A: unduh `.app` jadi (tanpa Xcode)**

1. Unduh `LiteMonitor.zip` dari halaman [Releases](../../releases).
2. Ekstrak, lalu pindahkan `LiteMonitor.app` ke folder **Applications**.
3. Karena aplikasi belum ditandatangani Apple, hapus tanda karantina sekali saja:
   ```bash
   xattr -cr /Applications/LiteMonitor.app
   open /Applications/LiteMonitor.app
   ```

**Opsi B: installer (compile di Mac sendiri)**

Butuh Xcode Command Line Tools. Installer akan menawarkan pemasangan kalau belum ada.

```bash
bash ~/Downloads/install-LiteMonitor.command
```

**Opsi C: build dari source**

```bash
git clone https://github.com/kikiraihan/mac-os-lite-monitor.git
cd mac-os-lite-monitor
./scripts/build.sh
cp -R build/LiteMonitor.app /Applications/
```

## Tips: ikon tidak hilang saat menu bar penuh

macOS menyembunyikan ikon yang tidak muat, terutama di MacBook dengan notch.

- Tahan **⌘** lalu seret ikon LiteMonitor ke paling kanan, dekat jam.
- Pilih gaya **Teks ringkas**, **Glyph baris (grid dua baris)**, atau **Glyph tunggal (B)**.
- Matikan metrik yang tidak perlu.

## Update

Klik ikon LiteMonitor → **Cek pembaruan…**. LiteMonitor mengecek rilis terbaru di halaman Releases GitHub
(otomatis juga saat dibuka dan sehari sekali; kalau ada versi baru, judul menu berubah jadi
**Update tersedia: vX…**). Pilih **Update sekarang**: file `LiteMonitor.zip` diunduh, `LiteMonitor.app`
lama diganti, lalu aplikasi dibuka lagi. Pengaturan tetap tersimpan.

Kalau aplikasi dijalankan dari folder yang tidak bisa ditulis (atau langsung dari Downloads),
halaman rilis dibuka supaya Anda bisa mengunduh manual.

## Uninstall

Klik ikon LiteMonitor → **Uninstall LiteMonitor…**. LiteMonitor akan dihapus dari "Buka saat login",
pengaturannya dihapus, lalu `LiteMonitor.app` dipindahkan ke Tong Sampah.

Atau manual lewat Terminal:

```bash
pkill -x LiteMonitor
rm -rf /Applications/LiteMonitor.app
defaults delete id.local.litemonitor
```

## Struktur repo

```
LiteMonitor/
├── Sources/LiteMonitor/
│   ├── main.swift                   # sampler metrik, render teks, pengaturan indikator, updater, AppDelegate
│   ├── MenuBarGlyph.swift           # gaya glyph baris (A) & glyph tunggal (B)
│   ├── Popover.swift                # popover klik kiri + Pengaturan > Popover
│   └── Settings.swift               # jendela Pengaturan (Indikator, Popover, Aplikasi)
├── Resources/Info.plist             # metadata bundle (.app)
├── scripts/
│   ├── build.sh                     # build → build/LiteMonitor.app
│   └── make-installer.sh            # buat dist/install-LiteMonitor.command
├── docs/screenshots/                # gambar untuk README
└── .github/workflows/build.yml      # build otomatis di macOS + rilis
```

## Rilis

**Otomatis:** naikkan versi di `Resources/Info.plist` (`CFBundleShortVersionString`, mis. `1.1` → `1.2`),
lalu merge ke `main`. GitHub Actions akan build, membuat tag `v1.2`, dan rilis berisi `LiteMonitor.zip` dan
`install-LiteMonitor.zip`. Kalau versinya tidak diubah, merge hanya di-build tanpa rilis baru.

Aturan penomoran versi (`va.b.c`: major / fitur & style mayor / bugfix & style minor) ada di [AGENTS.md](AGENTS.md).

**Manual:** push tag versi, maka GitHub Actions akan build lalu melampirkan `LiteMonitor.zip` dan `install-LiteMonitor.zip` ke halaman Releases:

```bash
git tag v1.0.0 && git push origin v1.0.0
```

## Syarat

macOS 13 (Ventura) atau lebih baru. Mendukung Apple Silicon dan Intel.
