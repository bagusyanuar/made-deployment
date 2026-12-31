# Runbook: tenant dengan domain sementara, lalu switch ke domain sendiri

Kasus: klien ingin domain sendiri, tapi domainnya belum ada. Sementara tenant dijalankan di
`<nama>.madeprinting.com`. Setelah domain siap, tenant dipindah ke domain itu **tanpa menyentuh backend dan DB**.

Placeholder di dokumen ini:
- `<nama>`: nama tenant (= `TENANT_NAME`), contoh `abc`
- `<domain-baru>`: domain induk milik klien, contoh `klien.com`
- `<fqdn-baru>`: alamat app di domain baru, contoh `pos.klien.com` atau `klien.com`

## 0. Prinsip

**Nama tenant permanen, domain cuma penunjuk.**

Nama tenant dipakai di: folder `tenants/<nama>`, DB `db_<nama>`, volume `<nama>_postgres_data`,
alias container `<nama>-app`, folder backup di Google Drive, dan (nanti) `shared-nginx/branding/<nama>/`.
Mengganti nama tenant = memindah volume DB, jadi **jangan pernah**. Waktu switch domain, yang berubah cuma conf nginx + CORS.

Karena itu, pilih nama yang netral sejak awal (nama brand klien), bukan nama yang terikat ke domain.
Contoh: jangan pakai `cashpro-abc` kalau belum pasti domainnya `cashpro.com`.

## A. Buat tenant di domain sementara

1. Pilih `<nama>`: huruf kecil, angka, strip, maks 30 karakter, bukan nama yang dicadangkan
   (`pos api api-made www mail ftp admin app static cdn _template`, lihat `RESERVED` di `create-tenant.sh`).
2. DNS: cek di Cloudflare zona `madeprinting.com` sudah ada record `*` (proxied) ke IP VPS.
   Kalau belum ada, buat record `<nama>` (proxied).
3. Di VPS:
   ```bash
   ssh vps-hostinger
   cd /root/made-deployment && git pull --ff-only
   ./create-tenant.sh madeprinting <nama>
   ```
   Hasilnya: `tenants/<nama>/`, conf `shared-nginx/conf.d/<nama>.conf`, URL `https://<nama>.madeprinting.com`.
4. Login, lalu **ganti password admin default** dari seeder.
5. Backup: `backup-gdrive.sh` otomatis ikut mem-backup tenant baru. Kalau tenant ini milik pihak lain
   (bukan klien pemilik VPS), pastikan dulu pemiliknya setuju backup disimpan di Drive kita.
   Lihat `docs/planning/backup-per-tenant.md`.

## B. Switch ke domain baru

### Persiapan (boleh jauh hari, tidak mengganggu tenant)

1. **Cloudflare**: tambahkan zona `<domain-baru>`, ganti nameserver di registrar domain klien ke nameserver Cloudflare,
   tunggu status zona *Active*.
2. **SSL/TLS** zona baru: mode **Full (strict)**.
3. **Cert Origin CA**: buat wildcard (`<domain-baru>` + `*.<domain-baru>`), simpan di laptop:
   `shared-nginx/cert/<domain-baru>/fullchain.pem` dan `privkey.pem` (folder `cert/` tidak masuk git).
   Upload ke VPS:
   ```bash
   scp -r shared-nginx/cert/<domain-baru> vps-hostinger:/root/made-deployment/shared-nginx/cert/
   ```
4. **Snippet SSL** (di laptop, commit + push): `shared-nginx/snippets/ssl-<domain-baru>.conf`, salin dari
   `ssl-madeprinting.conf` dan ganti path cert.
5. **DNS**: record untuk `<fqdn-baru>` (proxied) ke IP VPS.
   Sebelum conf nginx di-switch, domain ini akan jatuh ke server default nginx. Itu normal.

### Switch (cuma reload nginx, downtime nyaris nol)

Kerjakan saat toko sepi.

1. Di VPS, tarik snippet SSL:
   ```bash
   cd /root/made-deployment && git pull --ff-only
   ```
2. Edit `shared-nginx/conf.d/<nama>.conf`. Blok utama pindah ke domain baru, dan domain lama jadi redirect:
   ```nginx
   # Tenant <nama>. Domain utama.
   server {
       listen 443 ssl;
       http2 on;
       server_name <fqdn-baru>;

       include /etc/nginx/snippets/ssl-<domain-baru>.conf;

       set $tenant_app <nama>-app;          # TIDAK berubah
       include /etc/nginx/snippets/tenant-locations.conf;
   }

   # Domain sementara: redirect ke domain baru selama masa transisi.
   server {
       listen 443 ssl;
       http2 on;
       server_name <nama>.madeprinting.com;

       include /etc/nginx/snippets/ssl-madeprinting.conf;

       return 301 https://<fqdn-baru>$request_uri;
   }
   ```
   Cadangkan dulu file lamanya: `cp <nama>.conf <nama>.conf.bak-$(date +%F)` (di luar `conf.d/` atau dengan akhiran
   selain `.conf`, supaya tidak ikut dimuat nginx).
3. Validasi lalu reload:
   ```bash
   docker exec shared-nginx nginx -t && docker exec shared-nginx nginx -s reload
   ```
4. CORS backend: edit `tenants/<nama>/env/backend/.env`, ganti `APP_CORS_ALLOWED_ORIGINS=https://<fqdn-baru>`.
   (FE dan API satu origin, jadi CORS jarang dipakai, tapi tetap disamakan.)
   Terapkan dengan **recreate**, bukan `restart`, karena `restart` tidak membaca ulang `env_file`:
   ```bash
   cd /root/made-deployment/tenants/<nama> && docker compose up -d app
   ```

### Verifikasi

- `https://<fqdn-baru>` tampil, login berhasil, data muncul, print nota jalan.
- `https://<nama>.madeprinting.com/xyz` redirect 301 ke `https://<fqdn-baru>/xyz`.
- Cek cepat dari VPS tanpa menunggu DNS:
  ```bash
  curl -sk -o /dev/null -w '%{http_code}\n' --resolve <fqdn-baru>:443:127.0.0.1 https://<fqdn-baru>/
  ```

### Efek ke pengguna (beri tahu klien sebelumnya)

- Semua user **harus login ulang**: session cookie terikat ke domain lama.
- Bookmark, shortcut di HP/PC kasir, dan PWA (kalau ada) diganti ke domain baru.
- Tab yang masih terbuka di domain lama akan error waktu memanggil API. Cukup refresh, nanti ikut redirect.

### Rollback

Kembalikan conf dari cadangan, lalu `nginx -t` + reload. Kembalikan nilai CORS lalu `docker compose up -d app`.
DB tidak tersentuh, jadi tidak ada data yang perlu dipulihkan.

### Bersih-bersih (setelah 1-3 bulan, saat tidak ada lagi akses ke domain lama)

1. Cek access log nginx, pastikan tidak ada lagi request ke `<nama>.madeprinting.com`.
2. Hapus blok redirect dari conf, `nginx -t` + reload.
3. Hapus record DNS `<nama>` di zona `madeprinting.com` (kalau dulu dibuat khusus, bukan wildcard).

## C. Kasus khusus: domain baru = `cashpro.com`

`conf.d/cashpro.conf` adalah wildcard yang memetakan `<sub>.cashpro.com` ke `cashpro-<sub>-app`.
Tenant yang dibuat lewat `madeprinting` bernama `<nama>` (tanpa prefix), jadi **tidak cocok** dengan pola itu.

Solusi: tetap pakai blok `server` khusus di `<nama>.conf` dengan `server_name` persis (misal `abc.cashpro.com`)
dan `set $tenant_app <nama>-app;`. Di nginx, `server_name` persis selalu menang atas regex, jadi wildcard tidak ikut campur.
Jangan rename tenant jadi `cashpro-<nama>` (lihat bagian 0).

Catatan: di server, `cashpro.conf` saat ini dinonaktifkan (`cashpro.conf.disabled`) karena cert cashpro belum ada.
Pasang cert dulu sebelum mengaktifkannya.

## D. Kalau domain baru dipakai banyak tenant

Kalau `<domain-baru>` nanti juga dipakai tenant lain, tambahkan entri domain di `create-tenant.sh`
(bagian "Peta domain") supaya tenant berikutnya bisa dibuat langsung di domain itu. Tenant yang sudah ada
tetap memakai conf khusus seperti di bagian B.
