# Repo Aplikasi dan Hubungannya dengan Repo Deployment

Repo ini (**made-deployment**) hanya berisi deployment: nginx, template tenant, dan script operasional. Kode aplikasinya ada di dua repo lain.

| Repo | Isi | Path di laptop | Remote | Image (GHCR) |
|---|---|---|---|---|
| **made-deployment** (ini) | compose, nginx, script tenant, backup | `/Users/dystopia/deployment/made-deployment` | `github.com/bagusyanuar/made-deployment` | tidak ada |
| **erp-digital-printing** (FE) | Frontend React (pnpm workspace + Turborepo), app `back-office-app` (Vite) | `/Users/dystopia/react/erp-digital-printing` | `git@github.com:bagusyanuar/erp-digital-printing.git` | `ghcr.io/bagusyanuar/erp-digital-printing` |
| **erp-digital-printing-be** (BE) | Backend Go (Fiber v3, GORM, PostgreSQL, JWT + Casbin RBAC) | `/Users/dystopia/go/erp-digital-printing-be` | `github.com/bagusyanuar/erp-digital-printing-be` | `ghcr.io/bagusyanuar/erp-digital-printing-be` |

Di server, hanya image yang dipakai (ditarik dari GHCR). Kode FE dan BE tidak ada di VPS.

```text
repo FE ──tag vX.Y.Z──► GitHub Actions ──build──► ghcr.io/.../erp-digital-printing:X.Y.Z   ─┐
                                                                                            ├─► VPS: deploy.sh (FE shared)
repo BE ──tag vX.Y.Z──► GitHub Actions ──build──► ghcr.io/.../erp-digital-printing-be:X.Y.Z ─┘      update-tenants.sh (BE per tenant)
```

---

## 1. Alur rilis

Kedua repo memakai alur yang sama.

| Target | Tag git | Workflow | Tag image di GHCR |
|---|---|---|---|
| Production | `vX.Y.Z` | `.github/workflows/docker-prod.yml` | `X.Y.Z`, `X.Y`, `latest`, `prod-<sha>` |
| Development | `dev-vX.Y.Z` | `.github/workflows/docker-dev.yml` | `dev-X.Y.Z`, `dev-latest`, `dev-<sha>` |

Membuat rilis:
```bash
# FE (/Users/dystopia/react/erp-digital-printing)
pnpm release            # wizard; atau: pnpm release prod patch | pnpm release dev patch
# BE (/Users/dystopia/go/erp-digital-printing-be)
make release            # wizard; atau: make release-prod type=patch | make release-dev type=patch
```
Script rilis menaikkan versi (`package.json` untuk FE, file `VERSION` untuk BE), membuat commit `chore(release): ...`, membuat tag, lalu menawarkan push.

Catatan penting:
- **Versi FE dan BE independen.** Per 2026-12-15: FE `v1.2.21`, BE `v1.2.15`. Satu tenant memakai satu `BACKEND_TAG`; frontend shared satu `FRONTEND_TAG` untuk semua tenant.
- **Tag image tidak memakai awalan `v`.** Git tag `v1.2.15` menghasilkan image `1.2.15` (aturan `docker/metadata-action` untuk semver).
  Jadi saat pin versi di server: `--tag 1.2.15`, bukan `--tag v1.2.15`. Cek daftar tag di halaman package GHCR masing-masing repo sebelum memakainya.
- Saat ini kedua image di server berjalan dengan tag `latest`.
- Image dev (`dev-*`) jangan dipakai di server produksi.

## 2. Kontrak konfigurasi

### Frontend
- Image: nginx menyajikan hasil build Vite (`Dockerfile.backoffice`, SPA fallback di `nginx.conf`).
- Konfigurasi **saat runtime**, bukan saat build: `entrypoint.sh` membaca semua env berawalan `VITE_` dan menulis `env-config.js` (`window.__ENV__`).
  Jadi satu image bisa dipakai semua tenant tanpa build ulang.
- Di deployment ini: `VITE_API_URL=/api/v1` (relatif), diset di `shared-nginx/docker-compose.yaml`. Browser memanggil `/api/v1` di domain tenant yang sedang dibuka,
  lalu shared-nginx meneruskan `/api/` ke backend tenant yang sesuai. Satu frontend melayani semua tenant.
- Nginx di dalam image FE hanya menyajikan file statis. Routing antar tenant dikerjakan `shared-nginx` (repo ini).

### Backend
- Image: binary Go statis + `./migrate` (golang-migrate) + `./seed`, folder `migrations/` dan `configs/`. Berjalan sebagai user non-root, port `8000`.
- Konfigurasi lewat env (contoh lengkap di `.env.example` repo BE): `APP_*`, `DB_*`, `JWT_*`, `LOG_*`, `CASBIN_MODEL_PATH`.
- Di deployment ini, per tenant: `tenants/<nama>/env/backend/.env` (dibuat `create-tenant.sh`, JWT secret unik). `DB_HOST=db` dan `DB_PASSWORD` di-override compose.
  `APP_CORS_ALLOWED_ORIGINS` diisi domain tenant (mis. `https://pos.madeprinting.com`).
- `configs/rbac_model.conf` dipasang dari `tenants/<nama>/configs/` (read-only) ke `/app/configs`.
- Migrasi: `docker compose exec -T app ./migrate ...` (dibungkus `tenants/<nama>/migrate.sh`); seeder: `./seed` (`seed.sh`). `update-tenants.sh` menjalankan migrasi otomatis setelah update.
- Cookie refresh token bergantung pada `APP_ENV` (`production` = Secure + SameSite=None) dan host-only per subdomain.
- Panduan API dan kode ada di repo BE (`docs/`, `README.md`). Jangan menduplikasinya di sini.

## 3. Cara menerapkan rilis baru ke server

| Yang berubah | Perintah (lihat [README](../README.md)) |
|---|---|
| Frontend (shared, semua tenant) | laptop: `FRONTEND_TAG=<versi> ./deploy.sh` (atau di server: `docker compose pull frontend && up -d` di `shared-nginx/`) |
| Backend (per tenant) | server: `./update-tenants.sh --canary <tenant> --tag <versi>` (backup DB, pull, recreate `app`, migrasi, cek sehat) |
| Konfigurasi nginx, template, script | `git push` lalu `git pull --ff-only` di server |

Urutan yang aman bila rilis menyentuh API dan UI sekaligus: **backend dulu** (kompatibel ke belakang), lalu frontend. Rollback backend: `--tag <versi lama> --only <tenant>`.

## 4. Peringatan: job `deploy-prod` di CI sudah tidak cocok

Kedua repo punya job `deploy-prod` di `docker-prod.yml` yang, setelah build, melakukan SSH ke server dan menjalankan
`cd $PROD_APP_PATH && docker compose pull app|frontend && docker compose up -d ...` (BE juga menjalankan migrasi untuk satu database).
`PROD_APP_PATH` default-nya `/home/made-vps/made-deployment` (server lama).

Di server baru tidak ada compose seperti itu: layoutnya `shared-nginx/` + `tenants/<nama>/`. Akibatnya, setiap push tag `vX.Y.Z`:
- jika secret `PROD_SERVER_*` masih menunjuk **server lama**, job menjalankan deploy ke sana (yang sudah tidak dipakai);
- jika menunjuk server baru, job gagal (folder atau compose tidak ada), atau salah mengubah sesuatu;
- selain itu, deploy otomatis tanpa canary dan tanpa backup DB per tenant, melewati `update-tenants.sh`.

Build dan push image tetap jalan normal (itu job terpisah). Yang perlu diputuskan:
1. **Hapus/nonaktifkan job `deploy-prod`** (dan secret `PROD_*` di GitHub), deploy lewat script di repo ini. Direkomendasikan: rilis ke banyak tenant butuh canary dan backup.
2. Atau tulis ulang job agar memanggil `./update-tenants.sh --yes --tag <versi>` (BE) di server baru. Tetap tanpa canary kecuali `--canary` dipakai.

Hal yang perlu dicek di GitHub (Settings -> Secrets and variables -> Actions) pada kedua repo: nilai `PROD_SERVER_HOST`, `PROD_SERVER_USER`, `PROD_APP_PATH`, dan apakah `PROD_SSH_PRIVATE_KEY` masih memberi akses ke server lama.
Status: **belum diubah**, belum diputuskan.

## 5. Catatan teknis di repo BE (belum diperbaiki)

Ditemukan 2026-12-15 saat membaca kode BE. Keduanya aman pada trafik rendah dan baru terasa saat beban atau data membesar.

### 5.1 Pool koneksi DB lebih besar dari batas Postgres
- `internal/shared/database/database.go` (baris 40-42): `SetMaxIdleConns(10)`, `SetMaxOpenConns(100)`, `SetConnMaxLifetime(1 jam)`.
- `tenants/_template/docker-compose.yaml` membatasi Postgres di `max_connections=50`.
- Risiko: saat banyak request bersamaan atau laporan berat, app bisa mencoba membuka lebih dari 50 koneksi dan Postgres menolak
  (`FATAL: sorry, too many clients already`), terlihat sebagai error 500 sesaat. Selain itu 10 koneksi idle per tenant selalu terbuka.
- Perbaikan (pilih satu atau gabungkan):
  1. Di repo BE: turunkan `SetMaxOpenConns` ke 20-25 dan ambil nilainya dari env (mis. `DB_MAX_OPEN_CONNS`), supaya bisa diatur per tenant tanpa build ulang.
  2. Di repo ini: naikkan `max_connections` di template tenant. Tiap koneksi aktif memakan beberapa MB dari batas memori `db` 512 MB, jadi naikkan bertahap dan pantau `docker stats`.
- Tenant yang sudah ada tidak berubah otomatis; compose tenant disalin dari template saat `create-tenant.sh`, jadi tenant lama perlu diedit manual.

### 5.2 Export/laporan Excel memakai banyak memori
- Modul `report` (dan `cashflow`, `expense`) memakai `github.com/xuri/excelize/v2`, yang menyusun seluruh workbook di memori.
- Container `app` dibatasi 512 MB. Export dengan puluhan sampai ratusan ribu baris bisa menembus batas itu dan container di-kill lalu restart otomatis oleh Docker.
  Karena limit per container, hanya tenant itu yang terdampak, tenant lain tidak.
- Query laporan juga memakai CPU `db` (limit 0.5 core) dan makin lambat seiring data tumbuh (perkiraan 1000 pesanan/hari = 365 ribu pesanan/tahun/tenant).
- Mitigasi: batasi rentang tanggal per export, gunakan streaming writer excelize (`StreamWriter`) untuk laporan besar, pastikan kolom filter laporan punya index, dan naikkan limit memori tenant yang membutuhkan.
- Cara ukur sebelum tenant ke-5: jalankan export/laporan terbesar di tenant dengan data terbanyak pada jam sepi sambil memantau `docker stats`
  (memori `app`, CPU `db`). Kalau memori `app` mendekati 400 MB, naikkan limit atau batasi rentang.

## 6. Checklist sebelum merilis versi baru

- [ ] Di repo FE/BE: perubahan sudah di-merge ke `main`, tag dibuat lewat script rilis.
- [ ] Workflow GitHub Actions sukses dan image `X.Y.Z` muncul di GHCR.
- [ ] Backend: cek isi migrasi baru. Migrasi yang menghapus atau mengubah kolom perlu canary dan backup (otomatis di `update-tenants.sh`).
- [ ] Jalankan `./update-tenants.sh --dry-run --tag <versi>`, lalu `--canary`.
- [ ] Cek `https://<domain>/api/v1/` dan login pada tenant canary sebelum lanjut ke tenant lain.
- [ ] Bila perlu mundur: `./update-tenants.sh --tag <versi lama> --only <tenant>`.
