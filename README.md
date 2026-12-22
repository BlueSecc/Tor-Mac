<p align="center">
  <img src="docs/images/banner.png" alt="Banner BLUESECC Tor Map: tengkorak biru yang glitch dan tulisan BLUESECC TOR MAP, aplikasi macOS untuk melacak exit node Tor di peta dan menjalankan terminal yang semua command-nya lewat Tor" width="100%">
</p>

# Tor Mac — BLUESECC Tor Map

Aplikasi macOS (SwiftUI + MapKit) untuk **melacak exit node Tor secara real-time di peta** dan **menjalankan terminal yang semua command-nya otomatis lewat jaringan Tor**, dari `curl`, `git`, dan `ssh` sampai tool recon seperti `subfinder`, `httpx`, dan `nuclei`. Ketik `.code nama_file` di terminal itu untuk membuka **editor kode ala VS Code** dengan tema yang sama.

> [!WARNING]
> Gunakan hanya untuk privasi dan pengujian keamanan yang **sah dan berizin**. Tor menyembunyikan IP, bukan memberi izin: scan hanya target yang memang masuk scope kamu.

**Unduh:** [Releases → `TorBlue.dmg`](https://github.com/BlueSecc/Tor-Mac/releases/latest) · **Butuh:** macOS 14+ (Apple Silicon; Mac Intel: [build dari source](#build-dari-source)), Homebrew, Tor, proxychains-ng

## Daftar isi

- [Apa itu jaringan Tor?](#apa-itu-jaringan-tor)
- [Alur internet normal](#alur-internet-normal)
- [Alur internet lewat Tor](#alur-internet-lewat-tor)
- [Siapa melihat apa?](#siapa-melihat-apa)
- [Screenshot & fungsi aplikasi](#screenshot--fungsi-aplikasi)
- [Tor Shell: terminal yang otomatis lewat Tor](#tor-shell-terminal-yang-otomatis-lewat-tor)
- [BLUESECC Code: editor ala VS Code](#bluesecc-code-editor-ala-vs-code)
- [Instalasi](#instalasi)
- [Build dari source](#build-dari-source)
- [Struktur proyek](#struktur-proyek)
- [Batasan & keamanan](#batasan--keamanan)
- [Pihak ketiga](#pihak-ketiga)

## Apa itu jaringan Tor?

**Tor** (*The Onion Router*) adalah jaringan anonimitas gratis dan open-source yang dijalankan oleh ribuan relay (server) sukarelawan di seluruh dunia. Tujuannya memisahkan **siapa kamu** (IP asli) dari **ke mana kamu pergi** (situs atau server tujuan).

Cara kerjanya disebut **onion routing**:

1. **Tor client** di laptop (di aplikasi ini: service `tor` di `127.0.0.1:9050`) memilih **3 relay acak** dan membangun **sirkuit**: **Guard → Middle → Exit**.
2. Data dibungkus **3 lapis enkripsi** seperti lapisan bawang. Lapisan terluar hanya bisa dibuka Guard, lapisan kedua hanya oleh Middle, dan lapisan terdalam hanya oleh Exit.
3. Setiap relay **mengupas satu lapis** lalu meneruskan data ke relay berikutnya. Guard tahu IP asli kamu tapi tidak tahu tujuan; Exit tahu tujuan tapi tidak tahu IP asli kamu; Middle tidak tahu keduanya.
4. **Exit relay** menghubungi website. Website hanya melihat **IP exit**, bukan IP kamu.
5. Sirkuit untuk koneksi baru berganti otomatis kira-kira tiap 10 menit. Kamu juga bisa minta sirkuit baru (sinyal `NEWNYM`), paling cepat sekitar sekali per 10 detik. Itulah yang dilakukan tombol **Rotate Identity** di aplikasi ini.

Ada juga **onion service** (alamat `.onion`): situs yang hanya bisa diakses lewat Tor, dan lalu lintasnya tidak pernah keluar lewat exit relay.

**Yang dilindungi Tor:** IP asli dan lokasimu dari website; daftar situs yang kamu buka dari ISP dan pemilik Wi-Fi; query DNS (selama di-resolve lewat Tor, misalnya `socks5h://` atau DNSPort).

**Yang tidak dilindungi Tor:** isi data yang tidak terenkripsi saat keluar dari exit (selalu pakai HTTPS); identitasmu kalau kamu login ke akun pribadi; fingerprint browser; dan fakta bahwa kamu memakai Tor (ISP bisa melihat koneksi ke Guard; pakai *bridge* kalau itu perlu disembunyikan). Tor juga hanya mengangkut **TCP**, jadi lebih lambat dan tidak mendukung UDP atau ICMP.

## Alur internet normal

<p align="center">
  <img src="docs/images/flow-normal.png" alt="Diagram alur internet normal di latar putih: Laptop dengan IP asli 203.0.113.7, lalu Router Wi-Fi, ISP + DNS, router di internet, sampai Website example.com, semuanya dihubungkan panah merah. Router Wi-Fi melihat tujuan; ISP dan router internet melihat IP kamu dan tujuan; website melihat IP kamu." width="100%">
</p>

1. **Laptop** mengirim permintaan ke `example.com` dengan IP publik asli kamu (contoh: `203.0.113.7`).
2. **Router Wi-Fi** meneruskan paket; pemilik jaringan bisa melihat domain yang dibuka (lewat DNS dan SNI).
3. **ISP** memberi IP publik, menjawab DNS, dan bisa mencatat situs yang dibuka, waktu, dan jumlah data.
4. **Router-router di internet** meneruskan paket yang header-nya selalu berisi IP asal dan IP tujuan.
5. **Website** menerima koneksi langsung dari IP asli kamu, sehingga bisa memperkirakan kota dan ISP-mu.

## Alur internet lewat Tor

<p align="center">
  <img src="docs/images/flow-tor.png" alt="Diagram alur lewat Tor di latar putih: Laptop dengan Tor client membungkus data 3 lapis, lalu Router Wi-Fi, ISP, dan awan Jaringan Tor berisi relay Guard, Middle, dan Exit yang masing-masing mengupas 1 lapis (3, 2, lalu 1 lapis), kemudian panah hitam HTTPS ke Website. Router tidak melihat tujuan; ISP dan Guard melihat IP kamu tapi tidak tujuan; Middle tidak melihat keduanya; Exit melihat tujuan tapi tidak IP kamu; website hanya melihat IP exit." width="100%">
</p>

1. **Laptop + Tor client** memilih sirkuit Guard → Middle → Exit dan membungkus data dengan 3 lapis (**G**, **M**, **E**; di diagram: lingkaran biru, ungu, dan hijau).
2. **Router Wi-Fi** dan **ISP** hanya melihat koneksi terenkripsi ke satu IP (Guard). Situs tujuan dan DNS tidak terlihat karena ikut lewat Tor.
3. **Guard** membuka lapisan G: tahu IP asli kamu, tidak tahu tujuan.
4. **Middle** membuka lapisan M: hanya tahu Guard dan Exit.
5. **Exit** membuka lapisan E dan menghubungi website: tahu tujuan, tidak tahu IP asli. Kalau situsnya HTTPS, isinya tetap terenkripsi sampai ke website.
6. **Website** hanya melihat IP exit (misalnya `185.220.101.x`).

## Siapa melihat apa?

| Titik di jalur | Internet normal | Lewat Tor |
|---|---|---|
| Router Wi-Fi | perangkat kamu + domain tujuan | hanya koneksi terenkripsi ke Guard |
| ISP | IP asli + situs tujuan + DNS | IP asli + "memakai Tor"; **tidak** tahu tujuan |
| Guard relay | – | IP asli kamu; **tidak** tahu tujuan |
| Middle relay | – | hanya IP Guard dan Exit |
| Exit relay | – | situs tujuan (+ isi kalau tanpa HTTPS); **tidak** tahu IP asli |
| Website | IP asli → perkiraan lokasi | hanya IP exit |

## Screenshot & fungsi aplikasi

### Intro

<img src="docs/images/intro.jpg" alt="Layar intro: tengkorak ASCII biru dan logo BLUESECC sedang glitch dengan pecahan warna magenta dan cyan serta garis sobek, di bawahnya tagline TOR EXIT TRACKER" width="100%">

Saat dibuka, aplikasi langsung masuk **full-screen** dan menampilkan tengkorak ASCII + logo **BLUESECC** yang glitch (pecahan warna, irisan yang bergeser, garis sobek), lalu masuk ke peta. Klik di mana saja untuk melewati intro. Kalau *Reduce Motion* di macOS aktif, efek glitch dimatikan.

### Dashboard peta

<img src="docs/images/dashboard.jpg" alt="Dashboard: peta Eropa bernuansa navy dengan exit node Tor di Belanda, panel exit node di kiri bawah, Tor log di kanan atas, dan kontrol di kanan bawah, ditandai angka 1 sampai 8" width="100%">

| No | Bagian | Fungsi |
|---|---|---|
| 1 | **Brand & status** | Status Tor (**TOR ONLINE / OFFLINE**) dan mode rotasi (**AUTO 10s** atau MANUAL). |
| 2 | **LIVE + tombol mata** | Jam live; tombol mata (⌘B) menyembunyikan atau menampilkan semua HUD supaya peta bersih. |
| 3 | **Tor log** | Riwayat kejadian real-time: sinyal `NEWNYM`, exit yang berganti, dan lokasi exit baru. |
| 4 | **Peta & marker exit** | Lokasi exit node saat ini (titik berdenyut) dan jejak exit sebelumnya (garis putus-putus). Kamera mengikuti exit. |
| 5 | **Current exit node** | IP exit (bisa di-copy), negara dan kota, koordinat GPS, ASN, ISP, kapan terakhir dicek, dan hitung mundur rotasi berikutnya. |
| 6 | **Trail** | Daftar exit node sebelumnya beserta jam dan negaranya. |
| 7 | **Controls** | **Rotate Identity** (⌘R) minta sirkuit baru, **Start Tor Service** (muncul kalau Tor mati), **Tor Shell** (⌘T), slider **Interval** 10–120 detik, toggle **Auto-rotate**, **Follow exit**, **Satellite**, dan **Real IP** (menampilkan lokasi aslimu sebagai pembanding; cek ini sengaja **tidak** lewat Tor, dan IP asli disamarkan sampai kamu klik ikon mata). Default-nya mati. |
| 8 | **View** | Zoom atau ketinggian kamera (ALT), dari dekat sampai tampilan globe. |

### Tor Shell (⌘T)

<img src="docs/images/tor-shell.jpg" alt="Jendela Tor Shell melayang di atas peta dengan bingkai navy tipis, logo tengkorak BLUESECC dan status ALL TRAFFIC ke TOR, menjalankan torip, subfinder dan httpx lewat Tor, ditandai angka 1 sampai 4" width="100%">

| No | Bagian | Fungsi |
|---|---|---|
| 1 | **Bar judul** | Logo tengkorak BLUESECC yang glitch dan status **ALL TRAFFIC → TOR**. Geser bar ini untuk memindahkan jendela; klik dua kali untuk memperbesar. |
| 2 | **Exit & tombol** | Exit IP saat ini, ⟳ identitas baru, ⤢ perbesar / kembalikan ukuran, ✕ tutup (⌘T). |
| 3 | **Terminal** | zsh asli dengan konfigurasi kamu sendiri. Di contoh ini: `torip` → `IsTor: true`, lalu `subfinder` dan `httpx` berjalan lewat Tor. `[127.0.0.1]` pada `httpx -ip` menunjukkan koneksinya masuk ke proxy Tor lokal, bukan langsung ke server. |
| 4 | **Footer** | Ringkasan rute (SOCKS5 `127.0.0.1:9050`, DNS `127.0.0.1:9053`, sandbox) dan pegangan untuk mengubah ukuran jendela. |

IP dari `torip` berbeda dengan EXIT di bar judul karena auto-rotate sudah mengganti identitas beberapa kali sejak `torip` dijalankan.

Jendela ini muncul dengan animasi **CRT power-on** (garis menyala melebar, lalu jendela terbuka) dan menutup dengan animasi kebalikannya.

### BLUESECC Code (`.code`)

<img src="docs/images/code-editor.jpg" alt="Jendela BLUESECC Code yang sedikit transparan di atas peta: bar judul dengan logo BLUESECC dan path ~/projects/bluesecc-site/index.html, tab index.html, style.css, dan scan.py, editor HTML dengan tag section dan ul yang tertutup otomatis dan daftar saran tag label, legend, li, link, di belakang kode tengkorak dan tulisan BLUESECC samar, lalu status bar Ln 24, Col 11, HTML; ditandai angka 1 sampai 4" width="100%">

| No | Bagian | Fungsi |
|---|---|---|
| 1 | **Bar judul** | Logo BLUESECC dan path file yang aktif. Tombol simpan (⌘S), perbesar / kembalikan ukuran, dan ✕ untuk menyembunyikan editor (tab tetap terbuka). Geser bar ini untuk memindahkan jendela; klik dua kali untuk memperbesar. |
| 2 | **Tab** | Satu tab per file, seperti VS Code. Titik = ada perubahan yang belum disimpan; × muncul saat kursor di atas tab. |
| 3 | **Editor** | Monaco, mesin editor VS Code, dengan tema navy BLUESECC. Latarnya kaca yang sedikit transparan, jadi peta tetap terlihat, dengan tengkorak dan tulisan BLUESECC samar yang sesekali glitch di belakang kode. Di contoh ini `</section>` dan `</ul>` tertutup otomatis, dan saran tag HTML muncul saat mengetik `<l`. |
| 4 | **Status bar** | Baris dan kolom, indentasi, encoding, akhir baris, bahasa, pintasan, dan pegangan untuk mengubah ukuran jendela. |

### Mode satelit

<img src="docs/images/satellite.jpg" alt="Mode satelit: bola dunia di malam hari dengan lampu kota, dan jejak garis putus-putus antar exit node di Eropa dan Amerika Utara" width="100%">

Toggle **Satellite** menampilkan citra satelit 3D. Kalau diperkecil sampai tampilan globe, jejak exit node terlihat melompat antar negara setiap kali identitas berganti.

## Tor Shell: terminal yang otomatis lewat Tor

Semua yang kamu ketik di Tor Shell keluar lewat Tor, tanpa perlu menambahkan `proxychains` atau `--proxy` sendiri:

- **Sandbox macOS (fail-closed):** shell berjalan di dalam `sandbox-exec` yang hanya mengizinkan koneksi ke Tor di `127.0.0.1` (9050 SOCKS, 9051 control, 9053 DNS). Program yang tidak lewat Tor akan **gagal, bukan bocor**: IP asli dan DNS kamu tidak keluar.
- **proxychains-ng otomatis:** di-inject ke setiap program, ditambah folder *shim* di awal `PATH` supaya tetap berlaku lewat `xargs`, `env`, dan script (`#!/usr/bin/env python3`).
- **curl, git, ssh, scp, sftp:** otomatis diarahkan ke proxy SOCKS Tor `127.0.0.1:9050`, dan nama domainnya di-resolve oleh Tor.
- **DNS lewat Tor:** tool yang punya resolver sendiri (`httpx`, `nuclei`, `katana`, `naabu`, `dnsx`) otomatis diarahkan ke Tor DNSPort `127.0.0.1:9053`.

| Perintah | Fungsi |
|---|---|
| `torip` | cek exit IP dan memastikan `IsTor: true` |
| `newnym` | minta identitas (sirkuit) baru |
| `torhelp` | catatan cara kerja dan batasan |
| `pc <cmd>` | paksa satu command lewat proxychains |
| `nopc <cmd>` | jalankan tanpa proxychains (tetap tanpa jaringan langsung) |
| `.code FILE` | buka file di [BLUESECC Code](#bluesecc-code-editor-ala-vs-code) |

Pintasan terminal: ⌘C / ⌘V, ⌘K bersihkan layar, ⌘← / ⌘→ awal / akhir baris, ⌘⌫ hapus baris, ⌥ sebagai Meta, PageUp / PageDown untuk scrollback.

## BLUESECC Code: editor ala VS Code

Ketik `.code` diikuti nama file di Tor Shell, dan file itu terbuka di jendela editor yang temanya sama dengan terminal. Tanpa activity bar dan extension: hanya tab, editor, dan status bar.

```bash
.code index.html            # buka file (atau buat baru kalau belum ada)
.code app.py style.css      # beberapa file sekaligus, masing-masing jadi tab
.code                       # munculkan lagi editor yang disembunyikan
```

- **HTML seperti di VS Code:** saran tag saat mengetik, tag penutup otomatis (`<div>` jadi `<div>|</div>` dengan kursor di tengah), `</` melengkapi tag yang masih terbuka, dan singkatan Emmet seperti `ul>li*3` atau `!` (pilih dari daftar saran).
- **Python:** saran keyword, builtin, dan snippet (`def`, `class`, `for`, `try`, `ifmain`, dan lainnya).
- **Bahasa lain** (CSS, JavaScript, TypeScript, JSON, Markdown, shell, Go, PHP, dan lainnya) mendapat syntax highlighting dan saran bawaan Monaco.
- **Simpan:** ⌘S menyimpan tab aktif, ⌘W menutup tab. Menutup tab yang belum disimpan atau keluar dari aplikasi selalu ditanya dulu: Save, Don't Save, atau Cancel.
- **Tampilan kaca:** latar editor sedikit transparan, jadi peta di belakangnya tetap terlihat. Di belakang kode ada tengkorak dan tulisan BLUESECC samar (sekitar 11 %) yang glitch tiap 1,5–3,5 detik. Kalau *Reduce Motion* di macOS aktif, logonya diam.
- **Offline:** mesin editor ikut di dalam aplikasi, dan halaman editor diblokir dari jaringan (CSP dan pemblokir konten WebKit), jadi tidak ada yang keluar dari Mac kamu.
- **Batas file:** teks UTF-8 sampai 5 MB. File yang belum ada dibuka sebagai tab baru dan baru dibuat saat disimpan.

## Instalasi

1. Pasang Tor dan proxychains-ng:
   ```bash
   brew install tor proxychains-ng
   ```
2. Isi `/opt/homebrew/etc/tor/torrc`:
   ```
   SocksPort 127.0.0.1:9050
   ControlPort 127.0.0.1:9051
   CookieAuthentication 1
   CookieAuthFile /opt/homebrew/var/lib/tor/control_auth_cookie
   DataDirectory /opt/homebrew/var/lib/tor
   DNSPort 127.0.0.1:9053
   ```
3. Jalankan Tor:
   ```bash
   brew services start tor
   ```
4. Unduh `TorBlue.dmg` (Apple Silicon) dari [Releases](https://github.com/BlueSecc/Tor-Mac/releases/latest), buka, lalu seret **BLUESECC Tor Map** ke folder **Applications**.
5. Aplikasi ini ditandatangani ad-hoc dan belum di-notarize Apple, jadi macOS menolaknya saat pertama kali dibuka. Buka **System Settings → Privacy & Security**, lalu klik **Open Anyway** (di macOS 14 cukup klik kanan → **Open**). Atau jalankan:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/BLUESECC Tor Map.app"
   ```

Pintasan aplikasi: **⌘R** rotate identity · **⌘T** Tor Shell · **⌘B** sembunyikan HUD · **⌃⌘F** keluar / masuk full-screen · di editor: **⌘S** simpan, **⌘W** tutup tab.

## Build dari source

Cukup **Xcode Command Line Tools**, tanpa proyek Xcode:

```bash
xcode-select --install        # kalau belum terpasang
git clone https://github.com/BlueSecc/Tor-Mac.git
cd Tor-Mac
./build.sh                    # hasil: build/BLUESECC Tor Map.app
./scripts/make-dmg.sh         # opsional: build/TorBlue.dmg
```

Build pertama mengunduh Monaco Editor 0.58.0 dan emmet-monaco-es 5.7.0 dari registry npm ke folder `vendor/`, lalu mencocokkan hash sha512-nya. Jadi build pertama butuh internet; build berikutnya tidak.

## Struktur proyek

| File | Isi |
|---|---|
| `Sources/App.swift` | entry point, menu dan shortcut, auto full-screen |
| `Sources/Model.swift` | state aplikasi, rotasi identitas, log |
| `Sources/Services.swift` | Tor control port (NEWNYM, DNSPort), cek IP, geolokasi exit lewat Tor |
| `Sources/Views.swift` | peta MapKit, HUD, jendela Tor Shell |
| `Sources/Intro.swift`, `Sources/Glitch.swift` | intro tengkorak, efek glitch, animasi CRT |
| `Sources/TorShell.swift` | PTY, sandbox, proxychains, shim `PATH`, konfigurasi zsh, perintah `.code` |
| `Sources/CodeEditor.swift` | jendela BLUESECC Code: tab, simpan, jembatan Swift ↔ Monaco, blokir jaringan |
| `Resources/editor/` | halaman editor: tema navy, tag penutup otomatis, saran Python, Emmet |
| `Sources/TerminalEmulator.swift`, `Sources/TerminalView.swift` | emulator terminal xterm-256color buatan sendiri |
| `Sources/Theme.swift` | warna dan gaya navy-cyber |
| `build.sh`, `scripts/make_icon.swift` | build tanpa Xcode dan ikon aplikasi |
| `scripts/fetch-editor.sh` | unduh Monaco dan Emmet versi tetap, cek hash sha512 |
| `scripts/make-dmg.sh` | bungkus aplikasi jadi `TorBlue.dmg` |

## Batasan & keamanan

- **Hanya TCP.** `ping`, `traceroute`, `nmap -sS` / `-sU`, dan `masscan` tidak bisa lewat Tor. Pakai `nmap -sT -Pn -n <ip>`.
- **Tool sistem macOS** di `/usr/bin` selain curl, git, ssh, scp, dan sftp diblokir (bukan diarahkan), karena proteksi SIP mencegah injeksi proxychains. `sudo` juga keluar dari rute Tor.
- **Kecepatan:** semua lalu lintas lewat 3 relay, jadi lebih lambat. Batasi sumber atau target (misalnya `subfinder -s crtsh,hackertarget`).
- **Rotasi:** Tor membatasi `NEWNYM` sekitar sekali per 10 detik.
- **Anonimitas tergantung kebiasaanmu:** jangan login ke akun pribadi lewat Tor, selalu pakai HTTPS, dan pastikan `torip` menunjukkan `IsTor: true`.
- **Legal & etika:** gunakan untuk privasi dan pengujian keamanan yang **berizin**.

## Pihak ketiga

BLUESECC Code memakai [Monaco Editor](https://github.com/microsoft/monaco-editor) (MIT, © Microsoft) dan [emmet-monaco-es](https://github.com/troy351/emmet-monaco-es) (MIT). Keduanya ikut di dalam aplikasi; teks lisensinya ada di `BLUESECC Tor Map.app/Contents/Resources/editor/licenses/`.
