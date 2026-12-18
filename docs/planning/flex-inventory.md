# Planning: Aplikasi Inventory "Flex" (flex.madeprinting.com)

> **Status:** BELUM DIKERJAKAN (dicatat 2026-12-18). Baru rencana dan keputusan desain, belum ada kode, compose, atau konfigurasi nginx yang dibuat.
> Tidak ada perubahan pada tenant `made` maupun `shared-nginx` yang sudah berjalan.

## 1. Latar belakang

Klien Made Printing meminta **satu aplikasi lain**, terpisah dari ERP digital printing: inventory barang kebutuhan digital printing.
Ini **bukan tenant** dari aplikasi Made Printing. Ini aplikasi tunggal (satu instance, satu klien), dengan kodenya sendiri.

- Domain: **`flex.madeprinting.com`**
- Tech stack: **Svelte (SPA)** untuk FE, **Go** untuk BE, **PostgreSQL**.
- VPS: sama dengan produksi sekarang (Hostinger KVM 4, 4 vCPU / 16 GB / 200 GB). Kapasitas lihat [isolated-tenant-stack.md](isolated-tenant-stack.md) dan README bagian "Pantau kapasitas VPS". App ini dihitung sekitar **1 slot tenant**; saat dicatat baru 1 tenant (`made`) yang berjalan, jadi masih longgar.

## 2. Keputusan

### 2.1 DB TIDAK digabung ke container app
Pertanyaan: bisa tidak Go + Postgres dalam 1 container? Secara teknis bisa (supervisord/s6), **tetapi diputuskan tidak**:

- Limit CPU/RAM menyatu (sekarang `app` 0.5 CPU/512 MB dan `db` 0.5 CPU/512 MB terpisah). Export besar di Go bisa memicu OOM dan mematikan Postgres.
- Rilis image app me-restart Postgres juga (risiko recovery WAL bila shutdown tidak bersih).
- Upgrade major Postgres terkunci ke rilis app.
- Healthcheck/restart tidak bisa dipisah; `backup-gdrive.sh` dan monitoring `docker stats` mengandalkan container `db` terpisah.
- Hematnya kecil: ~30-60 MB RAM (angka dari planning isolated-tenant-stack).

Alternatif "1 Postgres bersama beberapa app (DB dan user terpisah)" juga **tidak dipilih** (isolasi hilang, backup per app lebih rumit). Bisa dipertimbangkan ulang bila RAM benar-benar sempit.

**Keputusan final (disepakati 2026-12-18): `flex-db` = instance Postgres baru, TIDAK menumpang di container `db` tenant Made.** Dasar keputusan:

- Made adalah produksi yang sedang dipakai klien. `db` Made dibatasi 0.5 CPU, 512 MB, `max_connections=50`; kalau Flex menumpang, query berat atau koneksi bocor Flex bisa menghambat POS.
- Tuning, upgrade versi, atau restart Postgres Made akan ikut menyentuh Flex (dan sebaliknya). Instance terpisah bisa dibongkar-pasang tanpa menyentuh Made.
- Tooling (`backup-gdrive.sh`, `update-tenants.sh`, restore drill) mengasumsikan 1 `db` per stack. Digabung berarti backup/restore harus memilih database dalam instance yang sama, dengan risiko salah restore ke Made.
- Kredensial lebih aman: `flex-db` hanya di network internal `apps/flex`, tanpa jalur dari app Made.
- Biaya instance baru kecil: sekitar 70-120 MB RAM idle (server baru memakai ~632 MB dari 16 GB; DB Made ~2 MB).
- Layak ditinjau ulang hanya bila RAM VPS benar-benar sempit.

### 2.2 FE dan BE dirilis terpisah (bukan `go:embed`)
`go:embed` (SPA dibungkus ke binary Go, 1 image) sempat dibahas, tetapi **dipilih FE dan BE image terpisah** supaya bisa dirilis sendiri-sendiri, sama seperti Made Printing (lihat [../apps.md](../apps.md)).

- Image FE: `nginx:alpine` + hasil build Svelte (`dist/`), dengan SPA fallback ke `index.html`.
- Image BE: binary Go (+ migrate), port `8000`, pola mengikuti BE Made Printing.
- Svelte: Vite + Svelte SPA, atau SvelteKit dengan `adapter-static` dan `fallback: index.html`.
- FE memanggil API lewat **`/api/v1` relatif** (same-origin, tanpa CORS, tanpa build ulang per lingkungan). Bila perlu konfigurasi runtime, ikuti pola `env-config.js` di FE Made Printing.
- Repo FE dan BE baru, tag rilis `vX.Y.Z` memicu GitHub Actions ke GHCR. Nama image rencana: `flex-fe` dan `flex-be` (belum final).

### 2.3 Susunan di server

```text
shared-nginx ──/──────► flex-fe   (nginx + file statis Svelte)
             └─/api/──► flex-app:8000 ──► flex-db
```

- Folder deployment: **`apps/flex/`** dengan `docker-compose.yaml` berisi 3 container: `fe`, `app`, `db`.
- `fe` dan `app` join `proxy-network` dengan alias **`flex-fe`** dan **`flex-app`**. `db` hanya di network internal.
- Limit resource awal (usulan): `fe` 0.25 CPU / 128 MB; `app` dan `db` ikut template tenant (0.5 CPU / 512 MB masing-masing).
- `fe` **tidak** memakai container `frontend` shared di `shared-nginx/docker-compose.yaml` (itu khusus React Made Printing).
- Turunkan compose dari `tenants/_template/docker-compose.yaml`; Postgres `max_connections=50` mengikuti template.
- `create-tenant.sh` dan `update-tenants.sh` **tidak mencakup** app ini (terikat image Made Printing). Rilis manual per container, atau script kecil sendiri.

### 2.4 Domain, DNS, TLS
- `flex.madeprinting.com` **tidak butuh sertifikat atau DNS baru** bila record `*` (proxied) di Cloudflare zona `madeprinting.com` sudah ada. Cert Origin CA di `shared-nginx/cert/madeprinting/` sudah wildcard `*.madeprinting.com`, dan `flex` hanya 1 level subdomain.
- **Verifikasi dulu** record DNS `*` benar-benar ada sebelum go-live.
- Gunakan `snippets/ssl-madeprinting.conf` yang sudah ada.

### 2.5 Draft `shared-nginx/conf.d/flex.conf` (belum dibuat)
Blok server sendiri, **bukan** `snippets/tenant-locations.conf` (snippet itu mengarah ke container `frontend` shared Made Printing). Pakai `set $var` + `proxy_pass` seperti `00-common.conf`, supaya nginx tetap bisa start walau container flex mati.

```nginx
# Aplikasi inventory: flex.madeprinting.com
# Alias container: flex-fe (Svelte), flex-app (Go)
server {
    listen 443 ssl;
    http2 on;
    server_name flex.madeprinting.com;

    include /etc/nginx/snippets/ssl-madeprinting.conf;

    client_max_body_size 50M;
    set $flex_fe  flex-fe;
    set $flex_app flex-app;

    location /api/ {
        proxy_pass http://$flex_app:8000;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 120s;
    }

    location / {
        proxy_pass http://$flex_fe:80;
        proxy_set_header Host $host;
    }
}
```

Sebelum dipakai, baca `shared-nginx/snippets/tenant-locations.conf` dan samakan header/timeout yang relevan.

### 2.6 Dampak ke kapasitas VPS (dicatat 2026-12-18)
Stack Flex punya 3 container (`fe`, `app`, `db`), sedangkan tenant Made hanya 2 (`app`, `db`; frontend shared). Tambahan `fe` sekitar 30-60 MB RAM dan 0.02-0.05 vCPU (angka sama dengan penghematan di [isolated-tenant-stack.md](isolated-tenant-stack.md) saat frontend dijadikan shared). Jadi Flex dihitung sekitar **1,1-1,2 slot tenant**, praktisnya **1 slot**.

| | Total stack | Tenant Made | Flex |
|---|---|---|---|
| Nyaman | 8-10 | 7-9 | 1 |
| Batas atas (trafik ringan) | 12-15 | 11-14 | 1 |

- Bottleneck tetap **CPU**, bukan RAM atau disk. Ambang pantau di README bagian "Pantau kapasitas VPS" tidak berubah.
- Simulasi 11 stack (10 tenant Made + Flex): RAM normal ~4 GB, burst ~8 GB dari 16 GB; CPU jam kerja ~1,5-3,5 vCPU dari 4. Masih mungkin, tapi sudah di batas atas zona nyaman. Persiapkan VPS kedua mulai tenant ke-8 sampai ke-10. Flex bisa dipindah ke sana bila perlu karena stack-nya sudah terpisah.
- **Asumsi belum terukur:** beban Flex sendiri. Inventory biasanya lebih ringan dari POS, tetapi bila Flex punya laporan/export besar bisa mendekati 1,5 slot. Ukur dengan `docker stats` setelah Flex berjalan sekitar sebulan, lalu koreksi tabel di atas.
- Semua angka di atas estimasi dari dokumen planning. Saat dicatat baru 1 tenant (`made`) yang live, beban terukur: RAM 632 MB, load 0.03.

### 2.7 Gambaran container: 9 tenant (termasuk `made`) + Flex (dicatat 2026-12-18)
Pengingat arsitektur final: **frontend Made Printing shared, 1 container untuk semua tenant** (bukan 1 per client). Rencana awal 3 container per tenant, final-nya Optimasi Level 2: per tenant hanya `app` + `db`. Frontend memanggil `/api/v1` relatif, lalu `shared-nginx` meneruskan `/api/` ke `app` tenant yang sesuai. Flex bukan tenant, jadi `fe`-nya sendiri.

```text
VPS Hostinger (4 vCPU / 16 GB)
│
├── shared-nginx/                     ← dijalankan 1x per VPS
│   ├── nginx          (1)  80/443, routing semua domain
│   └── frontend       (1)  React Made Printing, dipakai SEMUA tenant
│
├── tenants/                          ← 9 tenant x 2 container = 18
│   ├── made/          app + db       pos.madeprinting.com
│   ├── tenant-b/      app + db
│   ├── tenant-c/      app + db
│   ├── tenant-d/      app + db
│   ├── tenant-e/      app + db
│   ├── tenant-f/      app + db
│   ├── tenant-g/      app + db
│   ├── tenant-h/      app + db
│   └── tenant-i/      app + db
│
└── apps/
    └── flex/                         ← app terpisah, 3 container
        ├── fe         (Svelte)       flex.madeprinting.com
        ├── app        (Go)
        └── db         (Postgres baru, bukan numpang di db Made)
```

Alur request:

```text
https://pos.madeprinting.com
        │
   shared-nginx
        ├── /       ──► frontend (shared)
        └── /api/   ──► made-app ──► made-db

https://flex.madeprinting.com
        │
   shared-nginx
        ├── /       ──► flex-fe
        └── /api/   ──► flex-app ──► flex-db
```

| Kelompok | Jumlah container |
|---|---|
| `shared-nginx` + `frontend` | 2 |
| 9 tenant x (`app` + `db`) | 18 |
| Flex (`fe` + `app` + `db`) | 3 |
| **Total** | **23** |

- Semua `db` hanya di network internal stack masing-masing. Yang masuk `proxy-network`: `nginx`, `frontend`, tiap `app`, dan `flex-fe`.
- Ini 10 stack (9 tenant + Flex): tepat di batas atas zona nyaman 8-10 (lihat 2.6).
- Nama `tenant-b` sampai `tenant-i` hanya contoh. Tenant di domain `cashpro.com` wajib berprefix `cashpro-` (alias `cashpro-<sub>-app`).

### 2.8 Kalkulasi resource saat peak: 9 tenant + Flex (dicatat 2026-12-18)
Estimasi dari angka di [isolated-tenant-stack.md](isolated-tenant-stack.md), **belum terukur** (saat dicatat baru 1 tenant live). Skenario: 9 tenant Made (`app` + `db`) + Flex (`fe` + `app` + `db`) = 10 stack, 23 container (lihat 2.7).

**RAM (16 GB):**

| Skenario | RAM terpakai | % dari 16 GB |
|---|---|---|
| Normal jam kerja | ~4-5 GB | ~30% |
| **Peak realistis** (semua stack burst bersamaan) | **~6,5-9 GB** | 40-56% |
| **Batas mati** (semua container mentok limit) | **~11,2 GB** | 70% |

- Peak realistis: 9 tenant x 0,6-0,8 GB (burst `app` 250-350 MB + `db` 350-450 MB) = 5,4-7,2 GB; Flex 0,7-0,9 GB; OS + Docker + nginx + frontend 0,5-0,8 GB.
- Batas mati (jumlah semua limit): 9 x 1 GB + Flex 1,15 GB + nginx 0,25 GB + frontend 0,13 GB + OS ~0,7 GB. Mustahil tercapai sekaligus, tetapi tetap di bawah 16 GB, jadi **OOM level host tidak mungkin** selama limit container terpasang. Sisa minimal ~4,8 GB untuk page cache Postgres.

**CPU (4 vCPU): ini yang penuh duluan.**

| Skenario | CPU | Catatan |
|---|---|---|
| Normal jam kerja | ~1,1-3,8 vCPU | rata-rata, bergantung berapa tenant yang ramai |
| **Peak** (≥6 stack export/query berat bersamaan) | **4,0 vCPU (100%)** | jenuh, semua melambat |
| Jumlah semua limit | ~11 vCPU | oversubscribed ~2,75x |

Bila semua container menuntut limit-nya, tiap container hanya kebagian ~36% dari limit. Dampaknya latensi naik, bukan crash.

**Lainnya:**
- **Disk:** maksimum ~12 GB per tahun untuk 10 stack (≤1,2 GB per stack), ditambah OS dan image 8-13 GB. Dari 200 GB sangat longgar.
- **Koneksi DB:** teoretis 10 x 50 = 500, tetapi tiap DB terisolasi dan dibatasi 512 MB, jadi tidak saling memengaruhi.
- **Backup:** cron 19:15 UTC (02:15 WIB), di luar jam sibuk. Dump jalan di dalam limit `db`, jadi hanya melambat.

**Kesimpulan:** RAM aman bahkan di skenario terburuk; peak sebenarnya dibatasi CPU di 4,0 vCPU. Pantau **CPU container dan load average** saat jam sibuk (ambang di README bagian "Pantau kapasitas VPS"), bukan RAM. Koreksi tabel ini setelah ada pengukuran `docker stats` nyata.

### 2.9 CPU jenuh dan opsi mitigasi (dicatat 2026-12-18)
Pertanyaan: apakah limit CPU sebaiknya diturunkan supaya ada sisa aman dan container tidak mati semua?

**Fakta:**
- CPU jenuh **tidak mematikan container**. Limit CPU Docker adalah throttling (waktu CPU ditahan), bukan kill. Yang mematikan container adalah memori (OOM), dan RAM sudah aman (lihat 2.8).
- Docker standalone (non-Swarm) hanya menandai container `unhealthy` bila healthcheck gagal; tidak me-restart otomatis.
- Risiko nyata saat CPU 100% berkepanjangan: **SSH dan `dockerd` ikut lambat**, sehingga sulit masuk dan menangani masalahnya. Dampak ke klien: latensi naik (halaman, export, kasir lag).

**Menurunkan limit CPU semua container: tidak disarankan.**
- Limit adalah batas keras, bukan jatah. `db` dibatasi 0.25 CPU tetap hanya dapat 0.25 walau VPS kosong, jadi export/laporan lambat setiap saat, bukan hanya saat peak.
- Agar benar-benar aman, jumlah semua limit harus ≤ ~3-3,5 vCPU (sisakan 0,5-1 untuk host). Untuk 10 stack artinya ~0,3 CPU per stack, di bawah kebutuhan aktif normal (0,11-0,40) dan jauh di bawah kebutuhan laporan berat.

**Opsi mitigasi (urut dari yang paling ringan):**
1. **`cpu_shares` (bobot relatif):** nginx dan frontend diberi bobot lebih tinggi, tenant standar. Saat rebutan, nginx tetap lancar; saat VPS kosong, tenant bebas memakai CPU penuh. Tidak memotong performa normal. **Bisa dipasang sejak awal.**
2. **`cpuset` (sisakan 1 core untuk host):** kunci semua `app` dan `db` ke core 0-2 (`cpuset: "0-2"` di compose); core 3 hanya untuk OS, SSH, Docker, nginx. SSH tetap responsif meski tenant berebut. Harganya kapasitas tenant turun dari 4 ke 3 vCPU. Terapkan bila terbukti CPU sering jenuh dan SSH ikut lambat.
3. **Turunkan limit hanya untuk container rawan:** misalnya `app` tenant yang sering export, atau Flex bila bebannya ternyata berat. Jangan semua.
4. **Alert dini:** load average atau CPU host di atas ~70-80% di jam sibuk berarti mulai siapkan VPS kedua (lihat 2.6).

**Keputusan sementara:** limit CPU saat ini **tidak diubah**. Pasang opsi 1 untuk stack Flex dan (bila perlu) tenant lain; opsi 2 hanya bila ada bukti nyata dari pengukuran. Pekerjaan berat (rilis, migrasi, `update-tenants.sh`) dijalankan di luar jam sibuk toko (09:00-17:00 WIB).

### 2.10 Rencana pesan online (public) oleh tenant Made (dicatat 2026-12-18)
Klien (tenant utama `made`) mungkin kelak mengembangkan bisnis ke **pesan online untuk customer publik**. **Hanya Made.** Tenant lain tidak disediakan fitur ini; mereka tetap aplikasi internal (POS) seperti sekarang. Belum ada keputusan implementasi, ini baru perkiraan dampak kapasitas.

**Kenapa beban naik (khusus Made):**
- Trafik publik tidak bisa diprediksi: customer datang kapan saja (malam, akhir pekan, promo), ditambah bot dan crawler. Staf toko hanya jam kerja dan jumlahnya tetap.
- Katalog, cek harga, status order, dan notifikasi membebani `app` dan `db` Made. Asumsi **1,5-2x** beban POS biasa (belum terukur), jadi Made dihitung sekitar **2 slot**: 1 untuk POS, 1 untuk beban online (0,5-1 slot tambahan).
- Digital printing berarti **upload file desain** (PDF, PSD, gambar) puluhan MB: memakan CPU, RAM, bandwidth, dan disk.
- Kemungkinan webhook payment gateway di luar jam kerja toko.

**Dampak ke kapasitas** (kapasitas nyaman 8-10 slot, dikurangi Flex 1 dan Made 2, sisa 5-7 tenant lain):

| | Tenant lain | Total tenant (+ Made) |
|---|---|---|
| Sebelum online ordering | 6-8 | 7-9 |
| Setelah Made buka online | 5-7 | 6-8 |
| Batas atas (trafik ringan) | 9-12 | 10-13 |

Hanya 1-2 slot yang hilang, dan semua beban tambahan datang dari satu tenant sehingga lebih mudah dikelola dibanding semua tenant ikut online.

**Risiko baru (khusus Made):**
- **CPU:** lonjakan trafik publik di luar jam kerja. Bila berbagi VPS, tenant lain ikut lemot saat Made ramai.
- **Disk:** misal 20 order per hari x 20 MB file = sekitar 150 GB per tahun. Disk 200 GB cepat habis. File upload **harus ke object storage** (R2 atau S3), bukan disk VPS.
- **Keamanan:** layanan publik di VPS yang sama dengan tenant lain; perlu rate limit, Cloudflare WAF, dan validasi upload.

**Opsi desain (urut prioritas):**
1. **Pisahkan storefront publik dari POS** sebagai container sendiri dengan limit CPU/RAM sendiri (pola seperti Flex), supaya lonjakan publik tidak langsung mencekik POS Made dan tenant lain.
2. **Cache katalog di Cloudflare** supaya katalog publik tidak menyentuh Go atau Postgres setiap request.
3. **Upload file ke object storage**, bukan disk VPS.
4. **Pindahkan Made (POS + storefront) ke VPS sendiri** saat online ordering mulai dibangun. Tenant lain dan Flex tetap di VPS sekarang dengan kapasitas penuh (7-9 tenant), tidak terganggu lonjakan publik; beban yang tidak terprediksi terisolasi di satu VPS. Pemindahan mudah karena stack tenant sudah terpisah. Karena VPS sekarang milik klien (pemilik Made), siapa yang menyewa VPS baru perlu dibicarakan dulu.

**Keputusan sementara:** tidak ada perubahan sekarang. Bila online ordering jadi dikerjakan: (1) ukur trafik nyata tenant pertama, (2) pakai opsi 1-3 sebagai minimum, (3) pertimbangkan opsi 4 sebelum VPS terasa penuh, bukan sesudahnya. Kapasitas di 2.6 dan 2.8 belum memasukkan beban ini.

## 3. Rilis (rencana)

| Yang berubah | Perintah (di `apps/flex/` di server) |
|---|---|
| FE | `docker compose pull fe && docker compose up -d fe` |
| BE | `docker compose pull app && docker compose up -d app`, lalu migrasi |
| Konfigurasi nginx / compose | `git push` dari laptop, lalu `git pull --ff-only` di server (jangan `deploy.sh`) |

Urutan bila rilis menyentuh API dan UI: **BE dulu** (kompatibel ke belakang), lalu FE. Backup DB sebelum rilis BE yang berisi migrasi.

## 4. Langkah kerja (urutan go-live)

1. Buat repo FE (Svelte) dan BE (Go) beserta workflow GitHub Actions ke GHCR (tag `vX.Y.Z` = prod, `dev-vX.Y.Z` = dev). Image prod harus sudah ada.
2. Di repo ini: buat `apps/flex/` (`docker-compose.yaml`, template `.env`, `.gitignore` untuk secret) turunan `tenants/_template`.
3. Di repo ini: buat `shared-nginx/conf.d/flex.conf` (draft di 2.5).
4. `git push`, lalu di server `git pull --ff-only`. Isi `.env` (password DB, JWT secret unik) langsung di server, jangan masuk git.
5. `docker compose up -d` di `apps/flex/`, jalankan migrasi (dan seed bila ada).
6. Validasi nginx dan reload: `docker exec shared-nginx nginx -t && docker exec shared-nginx nginx -s reload`.
7. Pastikan DNS `*` ada, lalu uji `https://flex.madeprinting.com`.
8. Tambahkan `flex-db` ke `backup-gdrive.sh` (script sekarang membaca `tenants/*/`, folder `apps/` belum ikut). Lanjut uji restore sesuai [restore-drill.md](restore-drill.md).
9. Perbarui README (struktur folder, bagian kapasitas) dan memori proyek.

### Rencana sesi berikutnya
Permintaan user (2026-12-18): sesi berikutnya **buatkan draft `apps/flex/docker-compose.yaml`** (dan template `.env`, serta `shared-nginx/conf.d/flex.conf` dari draft 2.5). Titik awal:
- Baca `tenants/_template/docker-compose.yaml` dan `shared-nginx/snippets/tenant-locations.conf` sebagai acuan (Postgres 16-alpine, `max_connections=50`, limit resource, healthcheck, logging, timezone Asia/Jakarta).
- 3 container: `fe`, `app`, `db`. Alias `flex-fe` dan `flex-app` di `proxy-network`; `db` hanya network internal. Volume `postgres_data` sendiri.
- Tambahkan `cpu_shares` (lihat 2.9) bila cocok. Limit awal: `fe` 0.25 CPU / 128 MB; `app` dan `db` 0.5 CPU / 512 MB.
- Nama image `flex-fe` / `flex-be` masih usulan; pakai variabel tag (`FE_TAG`, `BE_TAG`) supaya mudah diganti.
- Hanya draft file di repo: **jangan** `up` di server, jangan ubah tenant `made` atau `shared-nginx` yang berjalan.

## 5. Hal yang belum diputuskan
- Nama final repo dan image (`flex-fe`/`flex-be` hanya usulan).
- Skala data dan trafik yang diharapkan (jumlah item, user), untuk menentukan limit resource dan perlu tidaknya index/tuning khusus.
- Apakah perlu auth/user management sendiri atau terhubung ke ERP Made Printing (saat dicatat diasumsikan berdiri sendiri).
- Cara backup: ikut Drive pemilik platform seperti sekarang, atau terpisah ([backup-per-tenant.md](backup-per-tenant.md)).
- Status git kotor di server (lihat memori `project-vps-hostinger-setup`) tetap berlaku; jangan `git restore .` atau `git reset --hard` di server.
