# Planning: Arsitektur Multi-Tenant Isolated Stack (1 Client = 1 Stack)

> **Status:** dokumen perencanaan awal. Implementasi final memakai **Optimasi Level 2** (frontend shared, per tenant hanya `app` + `db`)
> dan dua domain (`madeprinting.com`, `cashpro.com`). Lihat [README.md](../../README.md) dan
> [migration-main-tenant.md](../migration-main-tenant.md). Draf compose di bagian 6 digantikan oleh `shared-nginx/` dan `tenants/_template/`.

Dokumen ini mencatat rencana arsitektur deployment untuk skenario **1 client (tenant) = 1 stack container terpisah** menggunakan **1 shared Nginx** pada VPS produksi.

---

## 1. Model Arsitektur

Setiap client/tenant mendapatkan stack container terisolasi sendiri, sedangkan Reverse Proxy & SSL dikelola terpusat oleh **1 shared Nginx**.

* **Shared di level VPS:**
  * `shared-nginx` (`nginx:alpine`, port `80` & `443`, SSL Cloudflare Origin CA)
  * Docker external network (`proxy-network`)
* **Per Tenant (1 Stack = 3 Container):**
  * `frontend`: React / Vite static SPA (`ghcr.io/bagusyanuar/erp-digital-printing`)
  * `app`: Backend Go (`ghcr.io/bagusyanuar/erp-digital-printing-be`)
  * `db`: PostgreSQL (`postgres:16-alpine`) + volume `postgres_data` tersendiri

```text
Internet (HTTPS)
   │
   ▼
[ shared-nginx ] ─── (external: proxy-network)
   ├── tenant-a.madeprinting.com ──► [ tenant-a frontend ] & [ tenant-a app ] ──► (internal) ──► [ tenant-a db ]
   ├── tenant-b.madeprinting.com ──► [ tenant-b frontend ] & [ tenant-b app ] ──► (internal) ──► [ tenant-b db ]
   └── tenant-c.madeprinting.com ──► [ tenant-c frontend ] & [ tenant-c app ] ──► (internal) ──► [ tenant-c db ]
```

---

## 2. Perbandingan Spesifikasi VPS & Kapasitas

Perbandingan dua opsi paket VPS untuk arsitektur **1 tenant = 1 stack (React + Go + PostgreSQL) + 1 shared Nginx**:

| Aspek | Paket A (Starter / Horizontal) | Paket B (2× Spec) |
| :--- | :--- | :--- |
| **vCPU** | 2 vCPU core | 4 vCPU core |
| **RAM** | 8 GB | 16 GB |
| **Disk** | 100 GB NVMe | 200 GB NVMe |
| **Bandwidth** | 8 TB / bulan | 16 TB / bulan |
| **Fitur Tambahan** | Gratis backup mingguan, AI web console | Gratis backup mingguan, AI web console |
| **Kapasitas nyaman (direkomendasikan)** | **3 – 5 tenant** | **8 – 10 tenant** |
| **Batas maksimal (trafik ringan)** | ~6 tenant | ~12 tenant |
| **Total container (+ `shared-nginx`)** | ~10 – 19 container | ~25 – 37 container |
| **Estimasi RAM riil terpakai** | ~1,5 – 3 GB (dari 8 GB) | ~3 – 6 GB (dari 16 GB) |
| **Bottleneck utama** | **2 vCPU** (terasa saat ≥3 tenant sibuk serentak) | **4 vCPU** (baru terasa di >10–12 tenant) |

### Catatan Kapasitas & Strategi Scaling
* **Bottleneck utama ada di CPU, bukan RAM atau Disk:** Setiap container PostgreSQL menjalankan proses background sendiri (WAL, checkpointer, autovacuum) dan polling healthcheck, serta berisiko terjadi *CPU contention* di jam sibuk operasional toko (09:00–17:00).
* **Kelebihan 1× Paket B (4 vCPU / 16 GB):** Overhead OS, Docker, dan `shared-nginx` (~500–800 MB RAM) cukup dibayar 1×, headroom *burst* CPU per tenant lebih besar, dan manajemen cukup di 1 server (cocok bila segera menampung 5–10 tenant). Kekurangannya: seluruh 8–10 tenant berada dalam 1 titik kegagalan (*single point of failure* level VPS).
* **Kelebihan mulai dari Paket A (2 vCPU / 8 GB) + Horizontal Scaling:** Biaya awal lebih hemat saat klien masih 1–4 tenant, dan risiko terisolasi (jika 1 VPS bermasalah, maksimal hanya 3–5 tenant terdampak). Tambah VPS baru ketika sudah melampaui **4–5 tenant aktif** per VPS.

### Estimasi Kapasitas Setelah Optimasi

| Skenario Optimasi | Paket A (2 vCPU / 8 GB) | Paket B (4 vCPU / 16 GB) |
| :--- | :--- | :--- |
| **Sebelum optimize** *(3 container/tenant)* | 3 – 5 tenant *(maks ~6)* | 8 – 10 tenant *(maks ~12)* |
| **Optimize Level 1** *(3 container/tenant: tuning `healthcheck`, resource limit, Nginx gzip/cache, PG tuning)* | **5 – 6 tenant nyaman** *(maks ~7–8 jika trafik ringan)* | **10 – 12 tenant nyaman** *(maks ~14–15 jika trafik ringan)* |
| **Optimize Level 2** *(2 container/tenant: `app` + `db` saja, static React di-serve `shared-nginx` / 1 shared frontend)* | **6 – 8 tenant nyaman** *(maks ~9–10 jika trafik ringan)* | **12 – 15 tenant nyaman** *(maks ~18 jika trafik ringan)* |

### Detail Perkiraan Konsumsi Resource (Setelah Optimize Level 1)

#### A. Overhead Dasar VPS (1× per Server)

| Komponen | RAM | CPU (Rata-rata) | Disk |
| :--- | :--- | :--- | :--- |
| **OS Linux + Docker Engine** | ~400 – 700 MB | ~0.03 – 0.08 vCPU | ~5 – 8 GB |
| **Shared Nginx (`nginx:alpine`)** | ~20 – 60 MB *(limit 256M)* | ~0.01 – 0.15 vCPU | ~50 MB + 30 MB log |
| **Docker Image Shared Layers** *(Go + React + Postgres 16)* | — | — | ~2 – 5 GB *(share antar tenant)* |
| **Total Overhead Tetap** | **~450 – 750 MB** | **~0.05 – 0.20 vCPU** | **~8 – 13 GB** |

#### B. Perkiraan Konsumsi per 1 Tenant (3 Container)

| Container | RAM Idle | RAM Aktif Normal | RAM Burst *(Limit)* | CPU Idle | CPU Aktif Normal *(Limit)* | Disk / Tahun |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`frontend`** *(React static)* | ~15–25 MB | ~30–60 MB | ~80 MB *(128M)* | ~0.00 vCPU | ~0.01–0.05 *(0.20)* | ~30 MB *(log)* |
| **`app`** *(Backend Go)* | ~30–60 MB | ~60–150 MB | ~250–350 MB *(512M)* | ~0.01 vCPU | ~0.05–0.15 *(0.50)* | ~90 MB *(log app+docker)* |
| **`db`** *(Postgres 16)* | ~70–120 MB | ~150–280 MB | ~350–450 MB *(512M)* | ~0.02 vCPU | ~0.05–0.20 *(0.50)* | ~100 MB – 1 GB *(data+WAL)* |
| **Total / Tenant** | **~115–205 MB** | **~240–490 MB** | **~680–880 MB** *(1,15 GB)* | **~0.03 vCPU** | **~0.11–0.40 vCPU** | **~220 MB – 1,2 GB** |

* **Bandwidth per tenant:** untuk operasional POS/ERP harian normal (JSON API + aset SPA yang ter-cache browser), rata-rata sekitar **5 – 50 GB/bulan**.
* **Docker image layer:** tidak dikali jumlah tenant selama semua tenant memakai tag image yang sama.

#### C. Simulasi Total Saat Penuh (Jam Kerja Operasional)

* **Paket A (`2 vCPU / 8 GB RAM / 100 GB NVMe / 8 TB`) → 6 Tenant:**
  * **RAM:** Normal ~2,7 GB terpakai (`~0,6 GB` overhead + `6 × ~0,35 GB`); saat burst bersamaan ~4,5 – 5,5 GB (sisa ~2,5 GB untuk OS page cache).
  * **CPU:** Idle ~0,25 vCPU; jam kerja normal ~0,8 – 1,5 vCPU; burst (≥3–4 tenant query/export berat bersamaan) menyentuh 2.00 vCPU.
  * **Disk (tahun ke-1):** ~13 – 17 GB dari 100 GB (asumsi data teks transaksi, tanpa upload file besar lokal).
  * **Bandwidth:** ~30 – 300 GB/bulan dari 8 TB (< 4%).
* **Paket B (`4 vCPU / 16 GB RAM / 200 GB NVMe / 16 TB`) → 12 Tenant:**
  * **RAM:** Normal ~4,8 GB terpakai (`~0,6 GB` overhead + `12 × ~0,35 GB`); saat burst bersamaan ~8 – 10 GB (sisa ~6+ GB untuk OS page cache PostgreSQL).
  * **CPU:** Idle ~0,45 vCPU; jam kerja normal ~1,5 – 3,0 vCPU; burst (≥6 tenant query/export berat bersamaan) menyentuh 4.00 vCPU.
  * **Disk (tahun ke-1):** ~16 – 24 GB dari 200 GB (asumsi data teks transaksi, tanpa upload file besar lokal).
  * **Bandwidth:** ~60 – 600 GB/bulan dari 16 TB (< 4%).

#### D. Penghematan Jika Naik ke Optimasi Level 2 (Tanpa Container `frontend` per Tenant)
Jika static React di-serve langsung oleh `shared-nginx` atau 1 shared frontend container:
* **Hemat per tenant:** ~30 – 60 MB RAM, ~0.02 – 0.05 vCPU, dan 1 container process.
* **Dampak untuk 12 tenant:** menghemat ~400 – 700 MB RAM dan ~0.3 – 0.5 vCPU, sehingga kapasitas bergeser ke **6–8 tenant** (Paket A) dan **12–15 tenant** (Paket B).

---

## 3. Alasan Memilih Model Isolated Stack

1. **Isolasi Keamanan & Blast Radius:** Error aplikasi, bug migrasi, restart container, atau gangguan pada satu tenant tidak memengaruhi tenant lainnya.
2. **Resource Control per Tenant:** Limit CPU dan RAM dapat diatur per tenant di `docker-compose.yaml` sehingga lonjakan beban di satu tenant tidak melumpuhkan tenant lain.
3. **Backup & Restore Independen:** Setiap tenant memiliki volume `postgres_data`, `.logs`, dan storage sendiri.
4. **Mudah Migrasi Scale-Out:** Jika satu tenant tumbuh besar dan butuh server khusus, cukup pindahkan direktori stack + backup database tenant tersebut ke VPS baru.

---

## 4. Rencana Struktur Direktori di VPS

Pisahkan direktori `shared-nginx` dan masing-masing tenant agar deployment dan maintenance tidak saling menimpa:

```text
/root/made-deployment/
├── shared-nginx/
│   ├── docker-compose.yaml
│   ├── cert/
│   │   ├── fullchain.pem
│   │   └── privkey.pem
│   └── conf.d/
│       ├── tenant-a.conf
│       ├── tenant-b.conf
│       └── tenant-c.conf
└── tenants/
    ├── tenant-a/
    │   ├── docker-compose.yaml
    │   ├── configs/rbac_model.conf
    │   ├── env/
    │   │   ├── backend/.env
    │   │   └── frontend/.env
    │   ├── .logs/
    │   ├── migrate.sh
    │   └── seed.sh
    └── tenant-b/
        └── ...
```

---

## 5. Checklist Penyesuaian dari Konfigurasi Saat Ini

Berdasarkan kondisi repo saat ini (`docker-compose.yaml`, `deploy.sh`, `.gitignore`, `nginx/default.conf`), hal-hal berikut perlu disesuaikan saat implementasi:

### A. Penamaan Container & Network
* [ ] **Hapus `container_name` hardcode** (`made-db`, `made-app`, `made-frontend`) di `docker-compose.yaml` agar tidak bentrok antar tenant. Gunakan nama berbasis `${TENANT_NAME}` atau biarkan Docker Compose memakai nama project (`COMPOSE_PROJECT_NAME=tenant-a`).
* [ ] **Pisahkan network internal dan proxy:**
  * Network `internal` (bridge lokal tenant): hanya menghubungkan `app` ↔ `db` milik tenant tersebut.
  * Network `proxy-network` (`external: true`): hanya menghubungkan `shared-nginx` ↔ `app` & `frontend`. Dengan demikian `app` tenant A tidak bisa menjangkau `db` tenant B.

### B. Keamanan & Port PostgreSQL
* [ ] **Jangan ekspos port `5432` ke publik** (`"${DB_PORT:-5432}:5432"`), karena selain bentrok antar tenant juga rawan port scanning.
* [ ] Hapus `ports:` pada service `db` (akses DBeaver via SSH tunnel), atau minimal bind ke `127.0.0.1:<PORT_UNIK>:5432` per tenant.

### C. Tuning Resource Limits & Healthcheck (untuk 2 vCPU / 8 GB RAM)
Sesuaikan `deploy.resources.limits` di `docker-compose.yaml` per tenant:
* [ ] `frontend`: turunkan ke `cpus: '0.25'`, `memory: 128M` (cukup untuk static React/Vite SPA).
* [ ] `app`: sesuaikan ke `cpus: '0.50'`, `memory: 512M` (cukup untuk backend Go).
* [ ] `db`: tambahkan limit yang sebelumnya belum ada, misal `cpus: '0.50'`, `memory: 512M`.
* [ ] Longgarkan `healthcheck` PostgreSQL dari `interval: 10s` menjadi `30s` agar 2 vCPU tidak terbebani polling `pg_isready` terus-menerus.
* [ ] Tambahkan parameter tuning ringan di PostgreSQL per container (misal `shared_buffers=128MB`, `max_connections=50`).

### D. Volume, Logs, & Script Deployment
* [ ] **Isolasi `.logs` dan storage per tenant:** Pastikan tiap tenant punya direktori `.logs/` (dan folder upload/storage jika ada) di dalam foldernya masing-masing.
* [ ] **Perhatikan `rsync --delete` di `deploy.sh`:** Saat ini `deploy.sh` memakai `--exclude-from='.gitignore'`. Pastikan setiap folder persisten di host (seperti `.logs/` atau nantinya `uploads/`/`storage/`) tercantum di `.gitignore` atau memakai Docker named volume agar tidak ikut terhapus saat deploy.
* [ ] **Jangan gunakan `docker compose down -v`:** Volume `postgres_data` per tenant bersifat stateful; gunakan `docker compose up -d` untuk update image.
* [ ] **Cleanup image berkala:** Jalankan `docker image prune -f` setelah pull image baru agar disk 100 GB NVMe tidak penuh oleh layer image GHCR lama.

### E. Operasional & Backup
* [ ] **Backup otomatis per tenant:** Jadwalkan cron `pg_dump` per container `db` tenant + simpan salinan ke storage eksternal/off-site.
* [ ] **Monitoring disk & RAM:** Pantau penggunaan disk 100 GB NVMe dan `docker stats` saat tenant bertambah menuju batas 4–5 tenant per VPS.

---

## 6. Draft Referensi Konfigurasi

### Contoh `shared-nginx/docker-compose.yaml`
```yaml
services:
  nginx:
    image: nginx:alpine
    container_name: shared-nginx
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./conf.d:/etc/nginx/conf.d:ro
      - ./cert:/etc/nginx/cert:ro
    networks:
      - proxy-network
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

networks:
  proxy-network:
    name: proxy-network
    driver: bridge
```

### Contoh `tenants/<tenant-name>/docker-compose.yaml`
```yaml
services:
  db:
    image: postgres:16-alpine
    restart: unless-stopped
    command:
      - "postgres"
      - "-c"
      - "shared_buffers=128MB"
      - "-c"
      - "max_connections=50"
    environment:
      POSTGRES_USER: ${DB_USER}
      POSTGRES_PASSWORD: ${DB_PASSWORD}
      POSTGRES_DB: ${DB_NAME}
    volumes:
      - postgres_data:/var/lib/postgresql/data
    networks:
      - internal
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $${DB_USER} -d $${DB_NAME}"]
      interval: 30s
      timeout: 5s
      retries: 5
    deploy:
      resources:
        limits:
          cpus: '0.50'
          memory: 512M
        reservations:
          cpus: '0.10'
          memory: 128M
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  app:
    image: ghcr.io/bagusyanuar/erp-digital-printing-be:${BACKEND_TAG:-latest}
    restart: unless-stopped
    pull_policy: always
    env_file: env/backend/.env
    environment:
      DB_HOST: db
      DB_PORT: 5432
      DB_PASSWORD: ${DB_PASSWORD}
    volumes:
      - ./.logs:/app/.logs
      - ./configs:/app/configs:ro
    depends_on:
      db:
        condition: service_healthy
    networks:
      internal:
      proxy-network:
        aliases:
          - ${TENANT_NAME}-app
    deploy:
      resources:
        limits:
          cpus: '0.50'
          memory: 512M
        reservations:
          cpus: '0.15'
          memory: 128M
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

  frontend:
    image: ghcr.io/bagusyanuar/erp-digital-printing:${FRONTEND_TAG:-latest}
    restart: unless-stopped
    pull_policy: always
    env_file: env/frontend/.env
    networks:
      proxy-network:
        aliases:
          - ${TENANT_NAME}-frontend
    deploy:
      resources:
        limits:
          cpus: '0.25'
          memory: 128M
        reservations:
          cpus: '0.05'
          memory: 32M
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

networks:
  internal:
    driver: bridge
  proxy-network:
    external: true

volumes:
  postgres_data:
```

> **Catatan:** Pada `shared-nginx/conf.d/<tenant-name>.conf`, upstream cukup diarahkan ke `http://<TENANT_NAME>-app:8000` dan `http://<TENANT_NAME>-frontend:80` menggunakan Docker DNS alias di atas.
