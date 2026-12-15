# Planning: Backup Secret Terenkripsi ke Google Drive

> **Status:** BELUM DIKERJAKAN (ditunda 2026-12-15). Kode sudah ada di [backup-gdrive.sh](../../backup-gdrive.sh) (fungsi `backup_secrets`),
> tinggal diaktifkan. Backup DB sudah jalan: lihat [backup-gdrive.md](../backup-gdrive.md).
> Catatan: fungsi ini **belum pernah dijalankan**. Langkah 4 di bawah adalah uji pertamanya.

## 1. Masalah

Backup DB (`pg_dump`) hanya berisi data tabel. File rahasia yang hanya ada di server tidak ikut ter-backup:

| File | Isi | Kalau hilang |
|---|---|---|
| `tenants/<nama>/.env` | `DB_PASSWORD`, `DB_NAME`, `BACKEND_TAG` | Password DB harus dibuat ulang (bisa, tapi `.env` backend ikut diubah) |
| `tenants/<nama>/env/backend/.env` | `JWT_SECRET` + konfigurasi backend lain (kunci pihak ketiga, dll.) | Konfigurasi harus diingat ulang. `JWT_SECRET` baru = semua user login ulang |
| `shared-nginx/cert/<domain>/{fullchain,privkey}.pem` | Cloudflare Origin CA | Private key tidak bisa diunduh ulang; harus buat cert baru di Cloudflare lalu pasang |
| `shared-nginx/.env` | `FRONTEND_TAG` | Mudah dibuat ulang |

Dampak kalau VPS hilang: bukan bencana (DB tetap bisa dipulihkan), tapi pemulihan lambat dan rawan salah konfigurasi.

## 2. Solusi

Script membuat arsip `tar.gz` dari file di atas, mengenkripsinya dengan **GPG simetris (AES-256)** memakai passphrase,
lalu upload ke `gdrive:made-backups/secrets/secrets-<waktu>.tar.gz.gpg`. Jalan bersamaan dengan backup DB di cron yang sama.

Kenapa enkripsi: isinya password dan private key. Kalau diupload polos dan akun Google bocor, semua tenant terbuka.

Yang diarsipkan (dari kode): semua `tenants/*/.env`, `tenants/*/env/backend/.env` (kecuali `_template`), semua file di
`shared-nginx/cert/`, dan `shared-nginx/.env`. Sudah diuji logika pencariannya di struktur palsu: `_template`, `.logs/`, dan file lain tidak ikut.
Retensi sama dengan dump: lokal 3 terbaru (`backups/gdrive/secrets/`), Drive 30 hari.

## 3. Keputusan yang harus dipegang

- **Passphrase wajib disimpan di luar VPS** (password manager di laptop). Kalau hanya ada di VPS dan VPS hilang,
  arsip di Drive tidak bisa dibuka dan seluruh backup ini percuma.
- Passphrase di VPS: `/root/.backup-passphrase` (di luar folder repo, `chmod 600`), diacu lewat `GPG_PASSFILE` di `backup.env`.
- Kalau passphrase diganti, arsip lama tetap butuh passphrase lama. Catat kapan diganti.

## 4. Langkah aktivasi (di VPS, sekitar 5 menit)

```bash
ssh vps-hostinger
cd /root/made-deployment

# 1. passphrase
( umask 077; openssl rand -base64 32 > /root/.backup-passphrase )
cat /root/.backup-passphrase          # SALIN ke password manager di laptop SEKARANG, sebelum lanjut

# 2. gpg
gpg --version | head -1 || apt install -y gnupg

# 3. aktifkan
echo 'GPG_PASSFILE=/root/.backup-passphrase' >> backup.env

# 4. uji pertama kali
./backup-gdrive.sh --dry-run          # harus ada baris "secrets ikut di-backup (gpg)"
./backup-gdrive.sh --only made
```
Output sukses ada baris:
```text
Backup secrets
    secrets terenkripsi: gdrive:made-backups/secrets/ (N file)
```
Lalu verifikasi:
```bash
rclone ls gdrive:made-backups/secrets
```

## 5. Uji dekripsi (jangan dilewati)

Backup yang belum pernah dibuka belum bisa dipercaya. Uji di server **dengan passphrase dari password manager** (tempel ke file sementara), bukan dari file di VPS:
```bash
mkdir -p /tmp/restore && cd /tmp/restore
rclone copy gdrive:made-backups/secrets/secrets-XXXX.tar.gz.gpg .
gpg --batch --pinentry-mode loopback --passphrase-file /root/.backup-passphrase -d secrets-XXXX.tar.gz.gpg | tar -tzf -
```
Harus menampilkan daftar file (`tenants/made/.env`, `shared-nginx/cert/...`, dst). Jangan ekstrak ke folder kerja kecuali memang restore.
Bersihkan: `rm -rf /tmp/restore`.

## 6. Hal yang perlu dicek saat mengerjakan

- [ ] `gpg` terpasang di server (Ubuntu 24.04 biasanya sudah).
- [ ] Cron (PATH minimal) bisa menjalankan `gpg`: `env -i HOME=/root PATH=/usr/bin:/bin ./backup-gdrive.sh --dry-run`.
- [ ] Passphrase sudah ada di password manager **sebelum** backup pertama.
- [ ] Hasil dekripsi (langkah 5) berhasil di sesi yang sama.
- [ ] Setelah cert cashpro dipasang, pastikan ikut terarsip (`shared-nginx/cert/cashpro/`).
- [ ] Update [backup-gdrive.md](../backup-gdrive.md) bagian E2 dan memory proyek (status "belum" -> "sudah").

## 7. Setelah ini (opsional, berikutnya)

- **Enkripsi dump DB** di Drive dengan `rclone crypt` (docs bagian E3). Dump berisi data pelanggan dan saat ini tersimpan polos di Drive.
- **Alarm** healthchecks.io (docs bagian E1) agar tahu kalau cron berhenti.
- Uji restore DB bulanan (docs bagian D).

## 8. Pemulihan di server baru (gambaran)

1. Install Docker + rclone, lalu `git clone` repo ke `/root/made-deployment`.
2. `rclone config` dengan token baru (docs A6/B2).
3. Ambil arsip: `rclone copy gdrive:made-backups/secrets/<terbaru>.tar.gz.gpg /tmp/restore/`.
4. Dekripsi + ekstrak ke dalam repo (passphrase dari password manager):
   `gpg -d /tmp/restore/<file>.gpg | tar -xzf - -C /root/made-deployment`.
5. Jalankan `compose up` shared-nginx dan tiap tenant, restore DB dari dump (docs bagian D).
