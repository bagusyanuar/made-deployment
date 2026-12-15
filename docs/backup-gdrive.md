# Backup Otomatis DB ke Google Drive

Cron di VPS menjalankan [backup-gdrive.sh](../backup-gdrive.sh) tiap hari: `pg_dump` setiap tenant, jadi `.sql.gz`, lalu
upload ke Google Drive lewat `rclone`. Opsional: secret (`.env`, cert) ikut di-backup terenkripsi GPG.

## Ringkasan

| Hal | Nilai |
|---|---|
| Server | `vps-hostinger` (alias SSH), folder `/root/made-deployment`, login `root` |
| Zona waktu server | **UTC** (WIB = UTC + 7) |
| Jadwal | `15 19 * * *` = 19:15 UTC = **02:15 WIB** (toko tutup jam 01:00 WIB) |
| Script | `/root/made-deployment/backup-gdrive.sh` |
| Konfigurasi | `/root/made-deployment/backup.env` (tidak masuk git, `chmod 600`) |
| Log | `/root/logs/backup-gdrive.log` |
| Remote rclone | `gdrive`, scope `drive.file`, OAuth client milik sendiri |
| Folder Drive | `My Drive/made-backups/<tenant>/<tenant>-YYYYMMDD-HHMMSS.sql.gz` |

### Cara kerja
1. Untuk tiap folder `tenants/<nama>/` (kecuali `_template`): `docker compose exec -T db pg_dump | gzip` ke
   `backups/gdrive/<nama>/<nama>-<waktu>.sql.gz`. Dump dicek tidak kosong dan lolos `gzip -t`.
2. Upload ke `gdrive:made-backups/<nama>/`.
3. Retensi lokal: simpan `LOCAL_KEEP` (3) dump terbaru per tenant.
4. Retensi Drive: hapus file lebih tua dari `REMOTE_KEEP_DAYS` (30 hari), **hanya kalau semua tenant sukses** hari itu.
5. Satu tenant gagal tidak menghentikan tenant lain. Script tetap keluar dengan status error di akhir.

Backup **disimpan di dua tempat**: salinan lokal di server (3 terbaru, untuk restore cepat) dan salinan off-site di Drive
(30 hari). Folder `backups/<tenant>/` (tanpa `gdrive`) adalah backup pra-update milik `update-tenants.sh`, terpisah dari ini.

---

## A. Setup Google Cloud (sekali, dari browser)

Pakai akun Google yang sama dengan Drive tujuan backup. Client bawaan rclone dipakai bersama banyak orang dan sering kena
rate limit, jadi buat OAuth client sendiri.

### A1. Project dan API
1. https://console.cloud.google.com -> project selector -> **New Project** -> nama `made-backup` -> **Create**. Pastikan project terpilih.
2. Menu ☰ -> **APIs & Services -> Library** -> cari **Google Drive API** -> **Enable**.

### A2. Branding (Google Auth Platform)
Menu ☰ -> **APIs & Services -> OAuth consent screen** (halamannya bernama *Google Auth Platform*). Kalau tidak ada tombol
**Get started**, konfigurasi dasar sudah otomatis dibuat; lanjut ke menu sidebar.

Sidebar **Branding**, isi:
- *App name*: `made-backup`
- *User support email*: emailmu
- *Application home page*: `https://pos.madeprinting.com`
- *Application privacy policy link*: `https://pos.madeprinting.com/privacy` (halaman tidak harus ada; tidak dicek untuk app tanpa verifikasi)
- *Authorized domains* -> **Add domain**: `madeprinting.com` (domain homepage harus terdaftar di sini)
- *Developer contact information*: emailmu

Klik **Save**. Tanpa homepage dan privacy policy, tombol **Publish app** tetap abu-abu dengan tooltip
"Valid app name, support email, homepage url, and privacy policy url are required...".

### A3. Scope
Sidebar **Data Access** -> **Add or remove scopes** -> cari `drive.file` (`.../auth/drive.file`, "only the specific Google Drive files
you use with this app") -> centang -> **Update** -> **Save**. Kalau sudah tercentang di tabel, tidak perlu "Add to table".

### A4. Publish ke production (jangan dilewati)
Sidebar **Audience** (User type harus **External**; "Make internal" abu-abu karena bukan Workspace, memang begitu) ->
**Publish app** -> **Confirm** -> status **In production**.

Kalau dibiarkan *Testing*, refresh token **kedaluwarsa 7 hari** dan backup berhenti diam-diam. Lakukan ini **sebelum**
membuat token (A6). Token yang terbit saat Testing tetap kedaluwarsa dan harus dibuat ulang.
Scope `drive.file` tidak butuh verifikasi Google.

### A5. OAuth client
Sidebar **Clients** -> **Create client** -> *Application type* **Desktop app**, nama `rclone-vps` (checkbox "AI-powered agent" biarkan
kosong) -> **Create**. Salin **Client ID** dan **Client secret** ke password manager (atau **Download JSON**).
Jangan taruh di chat, git, atau docs.

### A6. Ambil token (di laptop)
```bash
brew install rclone
 export GCID='<CLIENT_ID>'
 export GCSECRET='<CLIENT_SECRET>'
rclone authorize "drive" "$GCID" "$GCSECRET" --drive-scope drive.file
unset GCID GCSECRET
```
Browser terbuka, pilih akun Google tujuan, klik **Allow** (kalau muncul "Google hasn't verified this app": **Advanced ->
Go to made-backup (unsafe)**; aman, itu app milikmu). Halaman "Success!" muncul. Di terminal keluar satu baris JSON di antara
`Paste the following into your remote machine --->` dan `<---End paste`:
```text
{"access_token":"...","token_type":"Bearer","refresh_token":"...","expiry":"..."}
```
Salin **seluruh JSON** dari `{` sampai `}` (bukan hanya `access_token`). Anggap ini password. `refresh_token` yang membuat rclone
bisa memperbarui akses otomatis.

---

## B. Setup di VPS (sekali)

### B1. Pasang rclone
```bash
ssh vps-hostinger
curl https://rclone.org/install.sh | bash
rclone version
```
(Sudah root, tanpa `sudo`. Alternatif: `apt install rclone`, versi lebih tua.)

### B2. Buat remote `gdrive`
```bash
rclone config
```
| Prompt | Isi |
|---|---|
| `e/n/d/r/c/s/q>` | `n` |
| `name>` | `gdrive` |
| `Storage>` | `drive` |
| `client_id>` | Client ID (**jangan dikosongkan**) |
| `client_secret>` | Client secret |
| `scope>` | `3` (*files created by rclone only* = `drive.file`) |
| `service_account_file>` | Enter |
| `Edit advanced config?` | `n` |
| `Use web browser to automatically authenticate?` | `n` |
| `config_token>` | tempel satu baris JSON dari A6 |
| `Configure this as a Shared Drive?` | `n` |
| `Keep this "gdrive" remote?` | `y`, lalu `q` untuk keluar |

**Verifikasi bahwa client_id terisi** (kalau kosong, rclone diam-diam memakai client bawaan dan token milikmu tidak cocok):
```bash
rclone config show gdrive | grep -E '^(type|client_id|scope)'
# type = drive
# client_id = ....apps.googleusercontent.com
# scope = drive.file
```
Kalau `client_id` tidak muncul: `rclone config` -> `d` hapus `gdrive` -> buat ulang dari awal.

Tes upload:
```bash
rclone lsd gdrive:                    # boleh kosong, tidak boleh error (drive.file hanya melihat file buatan rclone)
echo test > /tmp/t.txt
rclone copy /tmp/t.txt gdrive:made-backups/_test/
rclone ls gdrive:made-backups         # harus tampil: 5 _test/t.txt
rclone purge gdrive:made-backups/_test
rm /tmp/t.txt
chmod 600 ~/.config/rclone/rclone.conf
```
Config rclone ada di `/root/.config/rclone/rclone.conf` (milik root; cron juga root, jadi cocok).

### B3. Kirim script ke server
Repo ini sudah di-clone di server (`/root/made-deployment`), jadi cukup:
```bash
# laptop
git push
# VPS
cd /root/made-deployment && git pull --ff-only
```
Jangan pakai `./deploy.sh` untuk update script, karena `rsync` menimpa file langsung di folder git server dan membuat status kotor.
Status kotor yang normal di server ini: `cashpro.conf` terhapus + `cashpro.conf.disabled` (cert cashpro belum ada),
`tenants/made/` untracked. Jangan `git restore .` / `reset --hard` di sana.

### B4. Konfigurasi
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
`backup.env` ter-ignore git (pola `*.env`). Opsi lain ada di komentar header `backup-gdrive.sh`.

### B5. Tes manual
```bash
./backup-gdrive.sh --dry-run          # harus: "Tenant: made" + "DRY-RUN: ..."
./backup-gdrive.sh --only made        # 1 tenant
./backup-gdrive.sh                    # semua tenant
rclone ls gdrive:made-backups         # file muncul, ukuran > 0
```
Output sukses:
```text
Backup made
    dump: /root/made-deployment/backups/gdrive/made/made-20261215-140019.sql.gz (2.1M)
    upload: gdrive:made-backups/made/
Hapus file di Drive yang lebih tua dari 30 hari
Selesai: 1 tenant
```
Tidak boleh ada baris `ERROR`. Cek juga di https://drive.google.com -> My Drive -> `made-backups`.

### B6. Pasang cron
Server pakai UTC. 02:15 WIB = 19:15 UTC.
```bash
mkdir -p /root/logs
crontab -e          # pilih nano
```
Tambah di paling bawah:
```cron
15 19 * * * /root/made-deployment/backup-gdrive.sh >> /root/logs/backup-gdrive.log 2>&1
```
Simpan (nano: Ctrl+O, Enter, Ctrl+X), lalu `crontab -l` untuk memastikan.

Tes dengan environment mirip cron (PATH minimal) tanpa menunggu malam:
```bash
env -i HOME=/root PATH=/usr/bin:/bin /root/made-deployment/backup-gdrive.sh --dry-run
```
Kalau `rclone` atau `docker` tidak ditemukan, tambah `PATH=/usr/local/bin:/usr/bin:/bin` di baris paling atas crontab.

Timezone: cek dengan `timedatectl`. Mengubah timezone server tidak disarankan; cukup hitung jam cron dalam UTC.
Nama file dan log memakai waktu server (UTC), jadi backup 02:15 WIB bertanggal hari sebelumnya.

---

## C. Operasional harian

```bash
# lihat hasil backup terakhir
tail -20 /root/logs/backup-gdrive.log
rclone ls gdrive:made-backups
ls -lh /root/made-deployment/backups/gdrive/*/

# jalankan manual
cd /root/made-deployment
./backup-gdrive.sh                 # semua tenant
./backup-gdrive.sh --only made     # satu tenant
./backup-gdrive.sh --dry-run
```
- Tenant baru dari `create-tenant.sh` otomatis ikut (script membaca semua `tenants/*/`).
- Tiap minggu: pastikan file hari ini ada di Drive dan ukurannya wajar (bukan 0 atau turun drastis).
- **Tiap bulan: uji restore** (bagian D) ke DB sementara. Backup yang belum pernah di-restore belum bisa dipercaya.
- Rotasi log kalau membesar: `: > /root/logs/backup-gdrive.log`.

---

## D. Restore

Ambil dump:
```bash
rclone ls gdrive:made-backups/made
mkdir -p /tmp/restore
rclone copy gdrive:made-backups/made/made-20261215-140019.sql.gz /tmp/restore/
```
(Salinan terbaru juga ada di `/root/made-deployment/backups/gdrive/made/`.)

**Uji ke DB sementara** (aman, tidak menyentuh tenant):
```bash
docker run -d --name pgtest -e POSTGRES_PASSWORD=x postgres:16-alpine
sleep 5
zcat /tmp/restore/made-20261215-140019.sql.gz | docker exec -i pgtest psql -U postgres -v ON_ERROR_STOP=1 -q
docker exec pgtest psql -U postgres -c '\dt'      # tabel muncul?
docker rm -f pgtest
```

**Restore sungguhan ke tenant** (MENIMPA data; hentikan `app` dulu dan backup kondisi sekarang lebih dulu):
```bash
cd /root/made-deployment/tenants/made
./../../backup-gdrive.sh --only made                # snapshot kondisi sekarang
docker compose stop app
set -a; . ./.env; set +a
docker compose exec -T db psql -U "$DB_USER" -d postgres -c "DROP DATABASE \"$DB_NAME\" WITH (FORCE);" -c "CREATE DATABASE \"$DB_NAME\";"
zcat /tmp/restore/made-XXXX.sql.gz | docker compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -q
docker compose start app
```

---

## E. Opsional (disarankan)

### E1. Alarm kalau backup berhenti
Cron gagal tanpa suara. Buat check gratis di https://healthchecks.io (period 1 hari, grace 2 jam), lalu:
```bash
echo 'HEALTHCHECK_URL=https://hc-ping.com/<uuid>' >> /root/made-deployment/backup.env
```
Script ping `/start`, sukses, atau `/fail`. Tidak ada ping dalam 1 hari = email masuk.

### E2. Backup secret terenkripsi
Status: **belum diaktifkan**. Rencana dan checklist lengkap: [planning/backup-secrets.md](planning/backup-secrets.md).

Dump DB tidak berisi `.env` (password DB, `JWT_SECRET`) dan cert Cloudflare. Kalau VPS hilang, itu yang sulit dibuat ulang.
```bash
( umask 077; openssl rand -base64 32 > /root/.backup-passphrase )
echo 'GPG_PASSFILE=/root/.backup-passphrase' >> /root/made-deployment/backup.env
apt install -y gnupg          # kalau belum ada
cat /root/.backup-passphrase  # SALIN ke password manager di laptop. Hilang = secret tidak bisa dibuka.
```
Hasil: `gdrive:made-backups/secrets/secrets-<waktu>.tar.gz.gpg`. Simpan passphrase **di luar VPS**.
Buka isinya:
```bash
rclone copy gdrive:made-backups/secrets/secrets-XXXX.tar.gz.gpg /tmp/restore/
gpg --batch --pinentry-mode loopback --passphrase-file /root/.backup-passphrase -d /tmp/restore/secrets-XXXX.tar.gz.gpg | tar -tzf -
```

### E3. Enkripsi dump di Drive (rclone crypt)
Dump berisi data pelanggan; akun Google yang diretas = data bocor. Bungkus dengan `crypt`:
```bash
rclone config
# n -> name: gdrive-crypt -> Storage: crypt -> remote: gdrive:made-backups-enc
# filename_encryption: 2 (standard), directory_name_encryption: 1 (true)
# Password: g (generate), Salt: g (generate)
```
Simpan kedua password dan salinan `rclone config file` di password manager. Hilang = backup tidak bisa dibuka.
Lalu di `backup.env`: `RCLONE_REMOTE=gdrive-crypt` dan `REMOTE_DIR=backups`. Nama file di web Drive jadi acak.
Restore memakai `gdrive-crypt:backups/...`. Pindahkan dulu backup lama kalau mau konsisten.

---

## F. Pemantauan pertumbuhan (skala)

Rencana jika klien ingin backup ke Drive mereka sendiri: [planning/backup-per-tenant.md](planning/backup-per-tenant.md).

Backup ini **dump penuh** tiap hari (`pg_dump` seluruh DB, bukan inkremental). Ukuran file, waktu dump, dan pemakaian Drive
naik kurang lebih sebanding dengan ukuran DB. Perkiraan kasar (tergantung isi data dan spek VPS):

| Ukuran DB | File dump (gzip) | Waktu dump | Drive terpakai (retensi 30 hari) |
|---|---|---|---|
| 2 MB (Des 2026) | ~2 MB | beberapa detik | ~60 MB |
| 500 MB | ~80 MB | ~1 menit | ~2.4 GB |
| 5 GB | ~800 MB | ~10 menit | ~24 GB |
| 20 GB | ~3 GB | 30-60 menit | ~90 GB |

Container `db` dibatasi 0.5 CPU, jadi dump ikut melambat. Ambang beban CPU/RAM server: [README, Pantau kapasitas VPS](../README.md). Restore dari SQL biasa jauh lebih lambat daripada dumpnya.

### Cek bulanan (5 menit)
```bash
ls -lh /root/made-deployment/backups/gdrive/*/ | tail -20      # ukuran dump terbaru per tenant
grep -E "Backup |Selesai" /root/logs/backup-gdrive.log | tail -10   # selisih jam = lama proses
rclone size gdrive:made-backups                                 # total terpakai di Drive
```
Catat angkanya (cukup di sini atau di catatan pribadi) supaya tren terlihat.

### Ambang dan tindakan

| Tanda | Ambang | Tindakan |
|---|---|---|
| Ukuran satu file dump | > 500 MB | Mulai opsi 1 dan 2 di bawah |
| Lama proses per tenant (selisih `Backup <tenant>` ke `Selesai`) | > 5 menit | Mulai opsi 2 dan 4 |
| `rclone size gdrive:made-backups` | > 10 GB (kuota gratis 15 GB dibagi dengan Gmail dan Photos) | Opsi 1 atau 3 |
| Estimasi waktu restore DB sementara (bagian D) | > 15 menit | Opsi 2 (restore paralel) |
| Kehilangan data 24 jam tidak bisa diterima, atau DB > 20 GB | | Opsi 5 |

### Opsi penanganan (dari yang paling murah)
1. **Retensi bertingkat**: 7 harian + 4 mingguan + 6 bulanan, bukan 30 harian. 17 file menggantikan 30 file, jadi pemakaian Drive turun sekitar 1.8x saja (bukan drastis). Penghematan besar baru dari dedup (restic, opsi di planning).
   Perlu ubah logika retensi di `backup-gdrive.sh`.
2. **`pg_dump -Fc`** (format custom): lebih kecil dan bisa `pg_restore -j N` (restore paralel). Restore jadi `pg_restore`, bukan `psql`.
3. **Storage lebih besar atau murah**: Google One 100 GB, atau Backblaze B2 / Cloudflare R2. rclone mendukungnya, cukup remote baru dan ubah `RCLONE_REMOTE`.
4. **Jadwal tenant bergantian** (jam berbeda) supaya beban tidak menumpuk saat tenant bertambah.
5. **WAL archiving / pgBackRest**: backup inkremental dan restore ke titik waktu tertentu (PITR). Untuk DB puluhan GB atau RPO < 24 jam.

Kalau RPO 24 jam terlalu lama untuk toko, naikkan frekuensi cron (mis. 2-4x sehari) selama dump masih beberapa detik; retensi per hari tidak berubah, hanya jumlah file.

---

## Troubleshooting

| Gejala | Penyebab / solusi |
|---|---|
| Tombol **Publish app** abu-abu | Branding belum lengkap: isi homepage, privacy policy, authorized domain `madeprinting.com`, Save, refresh halaman Audience (A2) |
| Halaman console "Failed to load" | Error sementara Google. Tunggu, refresh, atau buka di Incognito |
| `rclone config show gdrive` tidak menampilkan `client_id` | Remote dibuat tanpa client sendiri. Hapus dan buat ulang (B2) |
| `invalid_grant` / `Token has been expired or revoked` | App masih *Testing* saat token dibuat, atau token dicabut. Publish (A4), ulangi A6, lalu `rclone config` -> `e` -> `gdrive` -> jawab `y` pada "Already have a token - refresh?" dan tempel token baru |
| `invalid_client` / `unauthorized_client` | `client_id`/`secret` di rclone tidak cocok dengan token. Samakan lalu buat token baru |
| `rateLimitExceeded` / `403` | Pakai client ID sendiri (A5), jangan bawaan rclone |
| `rclone belum terpasang` / `docker tidak ditemukan` di cron | PATH cron minimal. Tambah `PATH=/usr/local/bin:/usr/bin:/bin` di baris atas crontab |
| `remote rclone 'gdrive' tidak ada` di cron | Cron berjalan sebagai user lain / `HOME` beda. Pakai crontab milik root (yang punya `rclone.conf`) |
| `dump GAGAL` / dump 0 byte | `docker compose ps` di folder tenant (db jalan?), cek `DB_USER`/`DB_NAME` di `tenants/<nama>/.env` |
| `Failed to rmdir: directory not empty` saat retensi | Bug lama di script (`--rmdirs`); sudah diperbaiki. Update script: `git pull` |
| `backup lain sedang jalan (pid N)` | Backup sebelumnya masih berjalan. Kalau proses sudah mati, lock basi dibersihkan otomatis |
| Folder `made-backups` tidak kelihatan di web Drive | Pastikan akun Google di browser sama dengan akun saat `rclone authorize`; cari `made-backups` di kolom search; verifikasi `rclone ls gdrive:made-backups`. Dengan remote crypt, nama di web memang acak |
| Jam di Drive beda 7 jam dengan log | Server UTC, browser WIB. Normal |
| Quota Drive penuh | Turunkan `REMOTE_KEEP_DAYS`; 15 GB gratis dibagi dengan Gmail dan Photos |
