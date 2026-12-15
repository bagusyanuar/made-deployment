# Backup Otomatis DB ke Google Drive

Cron di VPS menjalankan [backup-gdrive.sh](../backup-gdrive.sh): `pg_dump` tiap tenant -> `.sql.gz` -> upload ke Google Drive
lewat `rclone`. Opsional: secret (`.env`, cert) ikut di-backup, terenkripsi GPG.

Hasil di Drive:
```text
made-backups/
├── made/            made-20261215-020000.sql.gz ...
├── cashpro-maxis/   ...
└── secrets/         secrets-20261215-020000.tar.gz.gpg   (opsional)
```
Retensi: lokal VPS 3 file terbaru per tenant (`backups/gdrive/`), Drive 30 hari. Keduanya bisa diubah di `backup.env`.

---

## A. Di laptop (sekali)

### A1. Buat OAuth client sendiri di Google Cloud (disarankan)
Client bawaan rclone dipakai bersama semua orang: lambat dan sering kena rate limit.

1. https://console.cloud.google.com -> buat project baru (mis. `made-backup`).
2. **APIs & Services -> Library** -> cari **Google Drive API** -> Enable.
3. **APIs & Services -> OAuth consent screen** (Google Auth Platform):
   - User type **External**, isi nama app + email.
   - Scope: tambah `.../auth/drive` (atau `drive.file` kalau mau akses terbatas, lihat catatan di bawah).
   - **Publish app -> In production.** WAJIB. Kalau dibiarkan status *Testing*, refresh token **kedaluwarsa 7 hari** dan backup
     mendadak berhenti. Untuk pemakaian pribadi tidak perlu verifikasi Google; cukup klik "Advanced -> Go to app" saat login.
4. **Credentials -> Create Credentials -> OAuth client ID** -> type **Desktop app**. Simpan **Client ID** dan **Client secret**.

> Catatan scope: `drive.file` hanya melihat file yang dibuat rclone sendiri. Cukup untuk backup dan paling aman kalau token bocor.
> Dengan `drive.file`, rclone tidak bisa melihat folder `made-backups` yang kamu buat manual di web, jadi biarkan rclone yang membuatnya.

### A2. Pasang rclone dan ambil token
```bash
brew install rclone
rclone authorize "drive" "<CLIENT_ID>" "<CLIENT_SECRET>" --drive-scope drive.file
```
Browser terbuka, login dengan akun Google yang akan menampung backup, izinkan. Terminal menampilkan blok:
```text
Paste the following into your remote machine --->
{"access_token":"...","token_type":"Bearer","refresh_token":"...","expiry":"..."}
<---End paste
```
Salin seluruh JSON itu (satu baris). **Anggap ini password**: siapa pun yang memegangnya bisa akses Drive (sebatas scope).

---

## B. Di VPS (sekali)

### B1. Pasang rclone
```bash
ssh vps-hostinger
sudo -v && curl https://rclone.org/install.sh | sudo bash
rclone version
```
Kalau tidak mau `curl | bash`: `sudo apt install rclone` (versi lebih tua, tapi cukup).

### B2. Buat remote `gdrive`
```bash
rclone config
```
Jawab:
```text
n) New remote
name> gdrive
Storage> drive
client_id> <CLIENT_ID>
client_secret> <CLIENT_SECRET>
scope> 3          # drive.file  (atau 1 = full access, sesuaikan dengan A1)
service_account_file> (kosong, Enter)
Edit advanced config> n
Use auto config> n          # server tanpa browser
config_token> <paste JSON dari A2>
Configure this as a Shared Drive> n
y) Yes this is OK
```
Tes:
```bash
rclone lsd gdrive:                         # tidak error
echo test > /tmp/t.txt && rclone copy /tmp/t.txt gdrive:made-backups/_test/ && rclone ls gdrive:made-backups
rclone purge gdrive:made-backups/_test && rm /tmp/t.txt
```
Config tersimpan di `~/.config/rclone/rclone.conf` milik user yang menjalankan perintah. Pastikan user ini **sama** dengan yang
menjalankan cron (B5) dan yang boleh pakai docker. `chmod 600 ~/.config/rclone/rclone.conf`.

### B3. (Disarankan) Enkripsi dump di Drive
Dump berisi data pelanggan. Akun Google yang diretas = data bocor. Bungkus remote dengan `crypt` supaya Drive hanya melihat file acak:
```bash
rclone config
n) New remote
name> gdrive-crypt
Storage> crypt
remote> gdrive:made-backups-enc
filename_encryption> 2 (standard)   directory_name_encryption> 1 (true)
Password> g (generate, 128 bit)     Salt> g (generate)
```
**Simpan kedua password itu di password manager (di luar VPS).** Hilang = backup tidak bisa dibuka. Cadangkan juga file config-nya:
`rclone config file` lalu salin ke laptop. Kalau memakai ini, di langkah B4 isi `RCLONE_REMOTE=gdrive-crypt` dan `REMOTE_DIR=backups`
(nama bebas, di dalam crypt). Dump tidak bisa dibaca lewat web Drive; restore lewat rclone dengan remote `gdrive-crypt:backups/...` (bagian D,
ganti `gdrive:made-backups` jadi `gdrive-crypt:backups`).

### B4. Kirim script dan buat konfigurasi
Dari **laptop**:
```bash
./deploy.sh --dry-run   # pastikan backup-gdrive.sh ada di daftar
./deploy.sh --no-restart
```
Di **VPS**:
```bash
cd /root/made-deployment
cat > backup.env <<'EOF'
RCLONE_REMOTE=gdrive
REMOTE_DIR=made-backups
REMOTE_KEEP_DAYS=30
LOCAL_KEEP=3
EOF
chmod 600 backup.env
```
(`backup.env` otomatis di-ignore git lewat pola `*.env`, dan tidak dikirim `deploy.sh`.)

Opsional, backup secret terenkripsi (JWT, password DB, cert Cloudflare):
```bash
( umask 077; openssl rand -base64 32 > ~/.backup-passphrase )
echo 'GPG_PASSFILE=/root/made-deployment/.backup-passphrase' >> backup.env
sudo apt install -y gnupg      # kalau belum ada
cat ~/.backup-passphrase       # SALIN ke password manager di laptop. Hilang = secret tidak bisa dibuka.
```

### B5. Tes manual, lalu pasang cron
```bash
./backup-gdrive.sh --dry-run
./backup-gdrive.sh --only made      # 1 tenant dulu
./backup-gdrive.sh                  # semua
rclone ls gdrive:made-backups       # file muncul
```
Cron (user yang sama dengan B2):
```bash
mkdir -p ~/logs
crontab -e
```
Tambah:
```cron
# backup DB ke Google Drive, tiap hari 02:15 (waktu server)
15 2 * * * /root/made-deployment/backup-gdrive.sh >> /root/made-deployment/logs/backup-gdrive.log 2>&1
```
Cek timezone server: `timedatectl`. Rotasi log: `logrotate` atau cukup `: > ~/logs/backup-gdrive.log` tiap beberapa bulan.

### B6. (Disarankan) Alarm kalau backup berhenti
Cron gagal diam-diam. Buat check gratis di https://healthchecks.io (period 1 hari, grace 2 jam), lalu:
```bash
echo 'HEALTHCHECK_URL=https://hc-ping.com/<uuid>' >> backup.env
```
Script ping `/start`, sukses, atau `/fail`. Tidak ada ping dalam 1 hari = kamu dapat email.

---

## C. Verifikasi berkala

- Tiap minggu: buka Drive, pastikan file hari ini ada dan ukurannya wajar (bukan 0 / drastis kecil).
- **Tiap bulan, uji restore** (bagian D) ke DB sementara. Backup yang belum pernah di-restore belum bisa dipercaya.

## D. Restore

Ambil dump dari Drive ke VPS:
```bash
rclone ls gdrive:made-backups/made
rclone copy gdrive:made-backups/made/made-20261215-021500.sql.gz /tmp/restore/
```
Uji ke DB sementara (aman, tidak menyentuh tenant):
```bash
docker run -d --name pgtest -e POSTGRES_PASSWORD=x postgres:16-alpine
sleep 5
zcat /tmp/restore/made-20261215-021500.sql.gz | docker exec -i pgtest psql -U postgres -v ON_ERROR_STOP=1 -q
docker exec pgtest psql -U postgres -c '\dt'    # tabel muncul? (dump tanpa CREATE DATABASE, masuk ke DB postgres)
docker rm -f pgtest
```
Restore **sungguhan** ke tenant (menimpa data! hentikan `app` dulu, dan backup kondisi sekarang lebih dulu):
```bash
cd /root/made-deployment/tenants/made
docker compose stop app
set -a; . ./.env; set +a
docker compose exec -T db psql -U "$DB_USER" -d postgres -c "DROP DATABASE \"$DB_NAME\" WITH (FORCE);" -c "CREATE DATABASE \"$DB_NAME\";"
zcat /tmp/restore/made-XXXX.sql.gz | docker compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -q
docker compose start app
```
Secret terenkripsi:
```bash
rclone copy gdrive:made-backups/secrets/secrets-XXXX.tar.gz.gpg /tmp/restore/
gpg --batch --pinentry-mode loopback --passphrase-file ~/.backup-passphrase -d /tmp/restore/secrets-XXXX.tar.gz.gpg | tar -tzf -   # lihat isi
```

## Troubleshooting

| Gejala | Penyebab / solusi |
|---|---|
| `invalid_grant` / `Token has been expired or revoked` | Consent screen masih *Testing* (token 7 hari). Publish ke production (A1.3), ulangi A2 + `rclone config reconnect gdrive:` |
| `remote rclone 'gdrive' tidak ada` di cron | Cron jalan sebagai user lain / `HOME` beda. Pakai `crontab -e` dari user yang sama dengan B2 |
| `rateLimitExceeded` / `403` | Pakai client ID sendiri (A1), jangan bawaan rclone |
| Dump 0 byte / `dump GAGAL` | `docker compose ps` di folder tenant (db jalan?), cek `DB_USER`/`DB_NAME` di `.env` |
| `permission denied` docker | User cron tidak di grup docker: `sudo usermod -aG docker <user>`, login ulang |
| Folder `made-backups` tidak kelihatan di web Drive | Cek akun Google yang dibuka di browser sama dengan akun saat `rclone authorize`; cari `made-backups` di kolom search Drive; verifikasi dengan `rclone ls gdrive:made-backups`. Dengan remote crypt, nama file di web memang acak |
| Quota Drive penuh | Turunkan `REMOTE_KEEP_DAYS`; 15 GB gratis dibagi dengan Gmail dan Photos |
