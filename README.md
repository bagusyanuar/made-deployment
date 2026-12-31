# Made Printing: Production Deployment (Multi-Tenant, 1 Tenant = 1 Stack)

Deployment production untuk aplikasi ERP Digital Printing. Satu VPS menjalankan banyak tenant. Setiap tenant
punya backend dan database sendiri, sedangkan nginx dan frontend dipakai bersama.

```text
Internet ── Cloudflare ── shared-nginx (80/443, cert wildcard per domain)
                              ├── /          ──► shared-frontend (1 container, semua tenant)
                              ├── pos.madeprinting.com /api/    ──► made-app ──► made-db            (tenant utama)
                              ├── tenant-b.madeprinting.com /api/ ──► tenant-b-app ──► tenant-b-db
                              ├── <sub>.kasirprinting.com /api/ ──► <sub>-app ──► <sub>-db        (conf per tenant)
                              └── <sub>.cashpro.com /api/       ──► cashpro-<sub>-app ──► cashpro-<sub>-db
```

- **Shared (1x per VPS):** `shared-nginx` (`nginx:alpine`) dan `frontend` (`ghcr.io/bagusyanuar/erp-digital-printing`).
- **Per tenant (2 container):** `app` (`ghcr.io/bagusyanuar/erp-digital-printing-be`) dan `db` (`postgres:16-alpine`) dengan volume sendiri.
- Frontend memakai `VITE_API_URL=/api/v1` (relatif), jadi 1 image melayani semua tenant dan request selalu same-origin.

Repo ini hanya deployment. Kode aplikasi ada di dua repo lain (image-nya ditarik dari GHCR):

| Repo | Path di laptop | Image |
|---|---|---|
| Frontend `erp-digital-printing` (React, Vite) | `/Users/dystopia/react/erp-digital-printing` | `ghcr.io/bagusyanuar/erp-digital-printing` |
| Backend `erp-digital-printing-be` (Go, Fiber) | `/Users/dystopia/go/erp-digital-printing-be` | `ghcr.io/bagusyanuar/erp-digital-printing-be` |

Alur rilis, kontrak konfigurasi, dan catatan CI: [docs/apps.md](docs/apps.md).

Perencanaan, alasan desain, dan estimasi kapasitas: [docs/planning/isolated-tenant-stack.md](docs/planning/isolated-tenant-stack.md).
Migrasi tenant utama dari stack lama: [docs/migration-main-tenant.md](docs/migration-main-tenant.md).
Backup otomatis DB ke Google Drive: [docs/backup-gdrive.md](docs/backup-gdrive.md).

---

## Struktur

Repo ini (di laptop):

```text
.
├── deploy.sh               # laptop -> VPS: kirim layer shared, pull frontend, reload nginx
├── create-tenant.sh        # VPS: buat tenant baru
├── update-tenants.sh       # VPS: update backend semua/sebagian tenant
├── backup-gdrive.sh        # VPS (cron): pg_dump semua tenant -> upload Google Drive via rclone
├── migrate-main-tenant.sh  # VPS, sekali: pindahkan tenant utama dari stack lama (prepare/cutover/rollback)
├── shared-nginx/
│   ├── docker-compose.yaml # nginx + frontend shared
│   ├── conf.d/
│   │   ├── 00-common.conf          # resolver Docker, redirect 80->443, default 444
│   │   ├── madeprinting-main.conf  # tenant utama: pos. + api.
│   │   ├── cashpro.conf            # wildcard *.cashpro.com (semua tenant cashpro)
│   │   └── tenant-a.conf.example   # contoh conf per tenant
│   ├── snippets/                   # ssl-<domain>.conf, tenant-locations.conf (routing bersama)
│   └── cert/<domain>/{fullchain,privkey}.pem   # TIDAK masuk git
├── tenants/
│   └── _template/          # dasar tenant baru (compose, env template, migrate.sh, seed.sh)
└── docs/
```

Di VPS (`/root/made-deployment/`): sama seperti di atas, ditambah `tenants/<nama>/` (dibuat `create-tenant.sh`,
berisi `.env`, `env/backend/.env`, `.logs/`) dan `backups/<nama>/` (dump DB dari `update-tenants.sh`).

---

## Setup awal VPS (sekali)

1. Install Docker + Compose plugin. Login GHCR:
   ```bash
   echo $CR_PAT | docker login ghcr.io -u bagusyanuar --password-stdin
   ```
2. Cloudflare, per domain (`madeprinting.com`, `kasirprinting.com`, `cashpro.com`): SSL/TLS mode **Full (strict)**, buat Origin CA
   wildcard (`domain` + `*.domain`), simpan di `shared-nginx/cert/<domain>/` di laptop. DNS: record per tenant (proxied)
   ke IP VPS; record `*` hanya untuk domain yang memakai conf wildcard (`cashpro.com`).
   `kasirprinting.com`: apex + `www` dicadangkan untuk landing page, lihat `docs/planning/domain-kasirprinting.md`.
   Wildcard hanya mencakup 1 level subdomain (`maxis.cashpro.com`, bukan `a.b.cashpro.com`).
3. Lengkapi daftar `set_real_ip_from` Cloudflare di `shared-nginx/conf.d/00-common.conf`
   (range di https://www.cloudflare.com/ips-v4 dan ips-v6) supaya IP client asli terbaca.
4. Dari laptop: `./deploy.sh` (kirim semua + jalankan `shared-nginx`).
   **Server yang sudah menjalankan stack lama:** jangan langsung; ikuti [docs/migration-main-tenant.md](docs/migration-main-tenant.md) (`./deploy.sh --no-restart` dulu).
   Variabel: `SSH_ALIAS` (default `vps-hostinger`), `SERVER_PATH` (default `/root/made-deployment`).

---

## Operasional harian

### Deploy layer shared (laptop)
```bash
./deploy.sh --dry-run            # lihat apa yang akan dikirim
./deploy.sh                      # kirim + pull frontend + nginx -t + reload
FRONTEND_TAG=1.4.0 ./deploy.sh   # pin versi frontend (tag image tanpa awalan v) (disimpan di shared-nginx/.env di server)
```
`deploy.sh` **tidak pernah menyentuh `tenants/<nama>/`**. `conf.d/` di-sync tanpa `--delete` karena conf per tenant
hanya ada di server (backup folder itu).

### Tambah tenant (VPS)
```bash
./create-tenant.sh cashpro maxis           # maxis.cashpro.com  (tenant: cashpro-maxis, tanpa edit nginx)
./create-tenant.sh madeprinting tenant-b   # tenant-b.madeprinting.com (+ conf nginx + reload)
./create-tenant.sh kasirprinting tenant-c  # tenant-c.kasirprinting.com (tenant: tenant-c, + conf nginx + reload)
./create-tenant.sh cashpro maxis --files-only   # hanya generate file
./create-tenant.sh kasirprinting tenant-c --no-nginx   # siapkan BE dulu (stack + migrate + seed), domain/cert belum siap
```
`--no-nginx`: conf ditulis sebagai `conf.d/<tenant>.conf.disabled` dan cert tidak dicek. Conf yang menunjuk cert yang
belum ada **jangan** ditaruh aktif di `conf.d/`: nginx gagal start saat container restart dan semua tenant mati.
Setelah cert ada: `mv conf.d/<tenant>.conf.disabled conf.d/<tenant>.conf`, lalu `nginx -t` dan reload.
Script: validasi nama, generate password DB dan JWT unik, `up -d`, migrate, seed, reload nginx (domain non-wildcard),
smoke test. Setelahnya: pastikan DNS ada, lalu **ganti password admin default dari seeder**.
Konvensi: tenant domain cashpro WAJIB berprefix `cashpro-` (pola nginx wildcard memetakan `<sub>.cashpro.com` ke alias `cashpro-<sub>-app`).

### Update backend tenant (VPS)
```bash
./update-tenants.sh --list
./update-tenants.sh --dry-run --tag 1.4.0
./update-tenants.sh --canary cashpro-maxis --tag 1.4.0     # 1 tenant dulu, tanya sebelum lanjut (pakai ssh -t)
./update-tenants.sh --only made --tag 1.3.2                # rollback 1 tenant
```
Per tenant: backup `pg_dump` (5 terakhir di `backups/<tenant>/`), pull `app`, recreate `app` saja (`db` tidak disentuh),
migrate, cek sehat. Berhenti di tenant pertama yang gagal kecuali `--keep-going`.

### Migrasi / seed manual per tenant
```bash
cd tenants/<nama> && ./migrate.sh
cd tenants/<nama> && ./seed.sh
```

### Akses database (DBeaver)
Port Postgres tidak pernah dibuka ke internet. Per tenant, `enable-db-access.sh` membuat
`tenants/<nama>/docker-compose.override.yaml` yang mem-bind db ke **`127.0.0.1:<port>`** (port unik mulai 5433)
dan user read-only `monitor_ro` (password di `tenants/<nama>/.env`, `DB_MONITOR_PASSWORD`).
Tenant baru dari `create-tenant.sh` otomatis disiapkan. Tenant lama (sekali saja, saat toko tutup):
```bash
./enable-db-access.sh made          # recreate container db (jeda beberapa detik), lalu tampilkan info DBeaver
./enable-db-access.sh made --show   # tampilkan lagi info koneksi
```
DBeaver: tab **SSH** (host IP VPS, user root, public key), tab **Main** host `127.0.0.1`, port dari `--show`,
user `monitor_ro`. Satu koneksi per tenant.
- **WAJIB `127.0.0.1:`** di binding port. `"5433:5432"` tanpa alamat membuat Docker membuka port ke internet
  dan melewati firewall. Script menolak lanjut kalau port terbuka di alamat lain.
- `monitor_ro` hanya bisa membaca dan melihat statistik/sesi. Perbaikan data tetap lewat `psql` di server.
- Cek dari laptop: `nc -vz <IP VPS> <port>` harus **gagal**.

### Pantau kapasitas VPS (bulanan, dan tiap tambah tenant)
Spek: 4 vCPU, 16 GB RAM, 200 GB NVMe (Hostinger KVM 4). Estimasi di [planning](docs/planning/isolated-tenant-stack.md):
nyaman **8-10 tenant**, batas atas 12-15. Bottleneck pertama adalah **CPU**, bukan RAM atau disk. Ukur di **jam sibuk toko**
(09:00-17:00 WIB = 02:00-10:00 UTC), bukan malam hari:
```bash
uptime                                   # load average 1/5/15 menit (bandingkan dengan 4 core)
docker stats --no-stream                 # CPU% per container (100% = 1 core; limit app/db 0.5 core = 50%)
free -h && df -h /                       # RAM tersedia dan disk
ls -d tenants/*/ | grep -vc _template    # jumlah tenant
```

| Metrik | Aman | Waspada | Tindakan |
|---|---|---|---|
| Load average 5 menit (4 core) | < 2.0 | 2.0 - 3.0 | > 3.0 terus-menerus: pindahkan tenant terberat ke VPS baru atau upgrade paket |
| CPU container `app`/`db` per tenant | < 30% | 30 - 50% | Terus mendekati 50% = kena limit (melambat). Naikkan limit di compose tenant itu atau pindahkan |
| RAM tersedia (`available`) | > 6 GB | 4 - 6 GB | < 4 GB: cek tenant yang boros, pertimbangkan VPS baru |
| Disk terpakai | < 60% | 60 - 80% | > 80%: bersihkan image lama (`docker image prune`), cek `backups/` dan log |
| Jumlah tenant aktif | <= 8 | 9 - 10 | >= 10: siapkan VPS kedua sebelum tenant berikutnya masuk |

Satu pembacaan buruk bukan alasan pindah; yang dicari adalah **tren** beberapa hari di jam sibuk. Keluhan "lambat" dari satu tenant
sementara tenant lain normal biasanya masalah query/aplikasi atau limit container tenant itu, bukan VPS penuh.
Pindah tenant ke VPS baru: salin foldernya (`tenants/<nama>/`) + restore dump DB (lihat [docs/backup-gdrive.md](docs/backup-gdrive.md) bagian D) + tambah conf nginx.
Satu VPS = satu titik gagal untuk semua tenant; pastikan backup off-site jalan dan restore pernah diuji.
Ambang ukuran dan waktu backup: [docs/backup-gdrive.md](docs/backup-gdrive.md) bagian F.

---

## Aturan penting

- **Jangan** `docker compose down -v` di folder tenant: menghapus data DB tenant.
- Secret (`.env`, `env/backend/.env`, cert) tidak masuk git dan hanya ada di server / `shared-nginx/cert` lokal. Masukkan ke backup aman.
- Backup `pg_dump` dari `update-tenants.sh` ada di disk VPS yang sama. Salinan off-site: [backup-gdrive.sh](backup-gdrive.sh) (cron, Google Drive), lihat [docs/backup-gdrive.md](docs/backup-gdrive.md).
- Satu `JWT_SECRET` dan password DB per tenant. Jangan copy antar tenant.
- Domain baru = zona Cloudflare baru + cert wildcard baru + `snippets/ssl-<domain>.conf` + conf nginx, lalu tambah entri domain di `create-tenant.sh`.
- Subdomain `pos`, `api`, `api-made`, `www`, dll. dicadangkan (ditolak `create-tenant.sh`).

## Troubleshooting singkat

| Gejala | Cek |
|---|---|
| 502 di `/api/` | `docker ps` (app tenant jalan?), alias `${TENANT_NAME}-app` sama dengan `$tenant_app` di conf nginx |
| 444 / koneksi putus | host tidak terdaftar di conf nginx manapun |
| nginx gagal reload | `docker exec shared-nginx nginx -t`; nginx lama tetap melayani sampai config valid |
| app tidak start setelah `up` | `docker compose logs db app`; healthcheck db memakai `POSTGRES_USER`/`POSTGRES_DB` |
| User terlempar login | cookie refresh host-only per subdomain; cek `APP_CORS_ALLOWED_ORIGINS` dan domain yang dibuka |
