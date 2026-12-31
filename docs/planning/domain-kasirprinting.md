# Planning: domain `kasirprinting.com` untuk tenant rekan bisnis

> **Status:** PERSIAPAN (dicatat 2026-12-31). Domain sudah dibeli klien di Hostinger, belum terhubung ke Cloudflare.
> Belum ada perubahan di repo ini (script, nginx). Tenant yang akan memakai domain ini belum dibuat.

## 1. Latar belakang

- Rencana awal: tenant rekan bisnis memakai `cashpro.com` (lihat `conf.d/cashpro.conf`, entri `cashpro` di `create-tenant.sh`).
- Klien sempat minta sementara memakai `<sub>.madeprinting.com` sampai domain sendiri ada
  (prosedur di [runbook-switch-domain.md](../runbook-switch-domain.md)).
- **2026-12-31: klien menetapkan domain `kasirprinting.com`** (beli di Hostinger).

Karena domain sudah ada sebelum tenant dibuat, langkah sementara di `madeprinting.com` **tidak perlu**:
tenant langsung dibuat di `kasirprinting.com`. Tidak ada switch domain, user tidak perlu login ulang.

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

## 4. Perubahan di repo ini (belum dikerjakan)

1. `shared-nginx/snippets/ssl-kasirprinting.conf` (salin dari `ssl-madeprinting.conf`, ganti path cert).
2. Entri domain `kasirprinting` di `create-tenant.sh` (bagian "Peta domain").
3. Routing nginx, salah satu dari:
   - **Conf per tenant (WILDCARD=0), disarankan.** Sama seperti `madeprinting`: `create-tenant.sh` membuat
     `conf.d/<tenant>.conf` dengan `server_name` persis. Nama tenant boleh tanpa prefix.
   - Wildcard (WILDCARD=1) seperti `cashpro.conf`: tidak perlu edit nginx tiap tenant, tapi **wajib prefix**
     (mis. `kasir-<sub>`). Tanpa prefix, `made.kasirprinting.com` akan diteruskan ke backend tenant `made`
     (alias `made-app`), sehingga tenant domain lain bisa diakses lewat domain ini.
4. DNS per tenant di Cloudflare: `A <sub> -> IP VPS`, Proxied (atau satu record wildcard `*` kalau memakai opsi wildcard).
5. Dokumentasi: README (diagram, daftar domain, contoh `create-tenant.sh`).

## 5. Keputusan yang masih terbuka

- [ ] Format alamat: `<sub>.kasirprinting.com` per tenant, atau domain utama `kasirprinting.com` untuk satu tenant?
- [ ] Apakah klien memakai email di `kasirprinting.com`? (menentukan record MX/TXT yang dipertahankan)
- [ ] Routing: conf per tenant (disarankan) atau wildcard + prefix?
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
6. Branding tenant (`shared-nginx/branding/<tenant>/`, lihat [tenant-branding.md](tenant-branding.md)) kalau fitur itu sudah rilis.
