# Planning: domain `kasirprinting.com` untuk tenant rekan bisnis

> **Status:** PERSIAPAN (dicatat 2026-12-31). Domain sudah dibeli klien di Hostinger, belum terhubung ke Cloudflare.
> Script + snippet SSL sudah disiapkan (bagian 4). Tenant yang akan memakai domain ini belum dibuat.

## 1. Latar belakang

- Rencana awal: tenant rekan bisnis memakai `cashpro.com` (lihat `conf.d/cashpro.conf`, entri `cashpro` di `create-tenant.sh`).
- Klien sempat minta sementara memakai `<sub>.madeprinting.com` sampai domain sendiri ada
  (prosedur di [runbook-switch-domain.md](../runbook-switch-domain.md)).
- **2026-12-31: klien menetapkan domain `kasirprinting.com`** (beli di Hostinger).

Karena domain sudah ada sebelum tenant dibuat, langkah sementara di `madeprinting.com` **tidak perlu**:
tenant langsung dibuat di `kasirprinting.com`. Tidak ada switch domain, user tidak perlu login ulang.

**Tenant utama `made` TIDAK pindah:** tetap di `pos.madeprinting.com` (conf `madeprinting-main.conf` tidak disentuh).
Hanya tenant lain (rekan bisnis) yang memakai `kasirprinting.com`. Satu server, satu FE, satu shared-nginx melayani
kedua domain dengan cert masing-masing (`cert/madeprinting/`, `cert/kasirprinting/`).

```
pos.madeprinting.com      -> made-app        (tetap)
<sub>.kasirprinting.com   -> <tenant>-app    (tenant lain)
```

**Format alamat (diputuskan 2026-12-31):**
- Tiap tenant: `<sub>.kasirprinting.com` (satu subdomain per tenant, sub = nama tenant).
- Domain utama `kasirprinting.com` (dan `www`) **dicadangkan untuk landing page company profile**, dikerjakan nanti.
  Bukan untuk tenant mana pun.

Nama tenant tidak dicatat di sini (repo public). Prinsip nama tenant tetap: netral dan permanen,
lihat bagian 0 di runbook switch domain.

## 2. Hubungkan domain ke Cloudflare

Domain tetap terdaftar di Hostinger; hanya **nameserver** yang dipindah ke Cloudflare.

### 2.1 Cloudflare
1. **Add a domain** -> `kasirprinting.com` -> *Quick scan for DNS records* -> plan **Free**.
2. Hapus record hasil scan yang menunjuk ke parkir Hostinger (A/CNAME ke IP Hostinger).
   **Pertahankan `MX` dan `TXT` (SPF/DKIM)** kalau klien memakai email di domain ini.
3. Catat 2 nameserver yang diberikan Cloudflare (`*.ns.cloudflare.com`).

### 2.2 Hostinger (hPanel)
1. **Domains** -> `kasirprinting.com` -> **Manage**.
2. Kalau **DNSSEC** aktif, matikan dulu (kalau tidak, domain bisa gagal resolve setelah pindah).
3. **DNS / Nameservers** -> **Change Nameservers** -> **Use custom nameservers** -> isi 2 nameserver Cloudflare, hapus sisanya.

### 2.3 Tunggu aktif
- Cloudflare -> **Check nameservers**. Biasanya 15 menit sampai beberapa jam (maks 24 jam); ada email saat zona *Active*.
- Cek: `dig NS kasirprinting.com +short` menampilkan nameserver Cloudflare.

## 3. SSL

Dua jalur, sama seperti `madeprinting.com`:

```
Browser ──HTTPS──> Cloudflare ──HTTPS──> VPS (shared-nginx)
        (1) Universal SSL          (2) Origin CA cert di nginx
```

1. **Browser -> Cloudflare (Universal SSL):** otomatis setelah zona aktif dan record Proxied. Tidak ada langkah.
2. **Cloudflare -> server (Origin CA):** dibuat manual di Cloudflare, dipasang di nginx.
   1. **SSL/TLS -> Origin Server -> Create Certificate** -> *Generate private key and CSR with Cloudflare*, RSA (2048).
   2. Hostnames: `kasirprinting.com`, `*.kasirprinting.com`. Validity 15 tahun.
   3. Simpan *Origin Certificate* sebagai `fullchain.pem` dan *Private Key* sebagai `privkey.pem`
      di laptop: `shared-nginx/cert/kasirprinting/` (`*.pem` sudah di-`.gitignore`).
      **Private key hanya tampil sekali.** Jangan kirim lewat chat, jangan commit.
   4. **SSL/TLS -> Overview** -> mode **Full (strict)**.
   5. Upload ke server:
      ```bash
      scp -r shared-nginx/cert/kasirprinting vps-hostinger:/root/made-deployment/shared-nginx/cert/
      ssh vps-hostinger 'chmod 600 /root/made-deployment/shared-nginx/cert/kasirprinting/privkey.pem'
      ```
   6. Tambahkan ke arsip secret (lihat `docs/planning/backup-secrets.md`).

Origin CA hanya dipercaya Cloudflare: record tenant **wajib Proxied** (awan oranye). DNS only = error sertifikat di browser.

## 4. Perubahan di repo ini

1. [x] `shared-nginx/snippets/ssl-kasirprinting.conf` (salinan `ssl-madeprinting.conf`, path cert `cert/kasirprinting/`).
2. [x] Entri domain `kasirprinting` di `create-tenant.sh` (WILDCARD=0, tanpa prefix), plus opsi **`--no-nginx`**:
   stack + migrate + seed jalan, conf ditulis `conf.d/<tenant>.conf.disabled`, cert tidak dicek, smoke test langsung
   ke `<tenant>-app:8000` lewat proxy-network. Untuk menyiapkan BE sebelum domain/cert siap.
3. Routing nginx: **conf per tenant (WILDCARD=0)** (diputuskan 2026-12-31). Sama seperti `madeprinting`:
   `create-tenant.sh` membuat `conf.d/<tenant>.conf` dengan `server_name` persis. Nama tenant tanpa prefix.
   - Hanya subdomain yang didaftarkan yang jalan; host lain jatuh ke server default di `00-common.conf` (`return 444`).
   - **Wildcard tidak dipakai:** tanpa prefix, `made.kasirprinting.com` akan diteruskan ke `made-app`, sehingga data
     tenant `made` bisa dibuka lewat domain klien lain. Tenant `made` hanya boleh bisa diakses lewat `madeprinting.com`.
4. DNS per tenant di Cloudflare: `A <sub> -> IP VPS`, Proxied. Tanpa record wildcard `*`.
5. [x] Dokumentasi: README (diagram, daftar domain, contoh `create-tenant.sh`, `--no-nginx`).
6. Domain utama untuk landing page (nanti, terpisah dari tenant):
   - Sampai landing page ada: **tidak ada record DNS** untuk `kasirprinting.com` dan `www`. Kalau ada record yang
     ter-proxy tanpa blok `server` di nginx, request jatuh ke server default (`return 444`) dan pengunjung melihat error.
   - Saat dikerjakan: blok `server` sendiri untuk `kasirprinting.com` + `www.kasirprinting.com` (redirect `www` ke apex),
     melayani file statis landing page (folder atau container sendiri), **tanpa** `tenant-locations.conf`
     (tidak ada `/api/` dan tidak menunjuk backend tenant mana pun). Cert Origin CA di bagian 3 sudah mencakup apex.
   - `www` sudah ada di daftar `RESERVED` `create-tenant.sh`, jadi tidak bisa terpakai jadi nama tenant.

## 5. Keputusan yang masih terbuka

- [x] Format alamat: `<sub>.kasirprinting.com` per tenant; apex `kasirprinting.com` untuk landing page company profile (nanti).
- [ ] Apakah klien memakai email di `kasirprinting.com`? (menentukan record MX/TXT yang dipertahankan)
- [x] Routing: conf per tenant, tanpa prefix (2026-12-31). Tenant `made` tetap di `madeprinting.com`.
- [ ] Nasib `cashpro.com`: masih dipakai atau entri `cashpro` (script, `cashpro.conf`, README) dibersihkan?
      Di server `cashpro.conf` saat ini dinonaktifkan (`cashpro.conf.disabled`).
- [ ] Persetujuan backup: `backup-gdrive.sh` otomatis mem-backup semua tenant ke Drive pemilik platform.
      Tenant rekan bisnis perlu persetujuan pemilik datanya (lihat `docs/planning/backup-per-tenant.md`).

## 6. Urutan kerja

1. Klien/kamu: langkah 2 (Cloudflare + nameserver Hostinger), tunggu zona *Active*.
2. Langkah 3 (Origin CA + Full strict), upload cert ke server.
3. Putuskan poin di bagian 5.
4. Perubahan repo (bagian 4), push, `git pull --ff-only` di server.
5. DNS tenant, lalu `./create-tenant.sh kasirprinting <sub>` per tenant.
   Kalau BE perlu disiapkan sebelum domain/cert siap: `./create-tenant.sh kasirprinting <sub> --no-nginx`,
   lalu setelah cert ada: `mv shared-nginx/conf.d/<sub>.conf.disabled shared-nginx/conf.d/<sub>.conf`,
   `docker exec shared-nginx nginx -t && docker exec shared-nginx nginx -s reload`.
6. Branding tenant (`shared-nginx/branding/<tenant>/`, lihat [tenant-branding.md](tenant-branding.md)) kalau fitur itu sudah rilis.
