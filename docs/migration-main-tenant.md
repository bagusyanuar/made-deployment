# Migrasi Tenant Utama: Stack Lama -> Multi-Tenant (shared-nginx)

Stack lama: 1 `docker-compose.yaml` berisi `db`, `app`, `frontend`, `nginx` di `/home/made-vps/made-deployment`.
Hasil akhir: `pos.madeprinting.com` (dan `api.madeprinting.com` untuk transisi) dilayani `shared-nginx`;
tenant utama jadi `tenants/made` (alias backend `made-app`), memakai **volume database yang sama** (data tidak dipindah).

Semua langkah di server dibungkus [migrate-main-tenant.sh](../migrate-main-tenant.sh): `prepare` (aman), `cutover` (downtime), `rollback`.

## Langkah

### 1. Dari laptop: kirim file (tanpa menyalakan apa pun)
```bash
./deploy.sh --dry-run        # cek dulu apa yang dikirim
./deploy.sh --no-restart
```
Cert `shared-nginx/cert/madeprinting/` ikut terkirim. Conf domain yang certnya belum ada (mis. `cashpro.conf`) otomatis **tidak dikirim**,
karena nginx menolak start kalau ada conf yang menunjuk cert yang hilang.

### 2. Di VPS: persiapan (stack lama tetap jalan)
```bash
cd /root/made-deployment
./migrate-main-tenant.sh prepare
```
Script membaca konfigurasi dari container lama yang **sedang berjalan** (bukan dari file), lalu membuat `tenants/made`:
- `COMPOSE_PROJECT_NAME` dan nama volume diambil dari label container, supaya volume lama (`<project>_postgres_data`) terpakai ulang.
- `DB_USER`/`DB_PASSWORD`/`DB_NAME` efektif dari container `made-app`. Ini penting: compose lama memakai `${DB_PASSWORD:-password123}`
  dari shell/`.env` root, **bukan** dari `env/backend/.env`, jadi password di file itu bisa berbeda dari yang benar-benar dipakai DB.
- `env/backend/.env` disalin dari stack lama (JWT secret dipertahankan), lalu `DB_HOST=db` dan
  `APP_CORS_ALLOWED_ORIGINS=https://pos.madeprinting.com`.
- `docker compose config -q` divalidasi.

Kalau password terbaca `password123`, ganti setelah migrasi stabil (`ALTER USER ...`), lalu samakan di kedua file `.env` tenant.

### 3. Di VPS: cutover (downtime beberapa menit; di luar jam operasional)
```bash
./migrate-main-tenant.sh cutover
```
Urutan: pre-flight (`compose config`, `nginx -t` di container sementara) -> pull image baru (sebelum downtime) -> konfirmasi (ketik `cutover`)
-> backup `pg_dump` ke `backups/made/pre-cutover-*.sql.gz` -> `docker compose down` stack lama (tanpa `-v`) -> up `shared-nginx`
-> up `tenants/made` -> migrate -> smoke test (`/`, `/env-config.js`, `/api/v1/` di pos dan api).
Kalau salah satu langkah gagal, script berhenti dan menampilkan perintah rollback. Salin file backup ke luar VPS.

### 4. Cek manual
Buka `https://pos.madeprinting.com`, login, buka beberapa halaman. Log: `cd tenants/made && docker compose logs --tail=50 app`.

### Rollback
```bash
./migrate-main-tenant.sh rollback
```
Mematikan stack baru dan menyalakan lagi stack lama. Volume data sama dan tidak berubah. Jangan hapus folder lama sebelum tenant baru stabil.

## Dampak

- Semua user perlu **login ulang sekali**: refresh-token cookie lama terikat ke `api.madeprinting.com`; sekarang request lewat `pos.madeprinting.com/api`.
- Port Postgres tidak lagi dipublikasikan (sebelumnya `5432` terbuka). Akses DBeaver lewat SSH tunnel (lihat README).
- Blok `api.madeprinting.com` di `madeprinting-main.conf` hanya untuk transisi. Hapus setelah access log tidak menunjukkan pemakaian.
- `deploy.sh` yang baru tidak menyentuh folder stack lama. Setelah stabil (beberapa hari): hapus `/home/made-vps/made-deployment` dan record DNS `api` kalau tidak dipakai.
- Jangan jalankan `./deploy.sh` tanpa `--no-restart` sebelum cutover: script akan menolak menyalakan `shared-nginx` selagi port 80/443 dipakai stack lama.
