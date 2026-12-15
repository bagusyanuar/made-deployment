# Planning: Backup per Tenant ke Google Drive Masing-masing

> **Status:** BELUM DIKERJAKAN (dicatat 2026-12-15). Belum ada klien yang memintanya. Kerjakan saat klien pertama meminta.
> Backup sekarang: semua tenant ke satu Drive (milik pemilik platform), lihat [backup-gdrive.md](../backup-gdrive.md).

## 1. Pertanyaan

Klien (tenant) kelak mungkin minta backup disimpan di Google Drive mereka sendiri. Apakah bisa, dan apakah tiap tenant harus setup Google Cloud Console?

## 2. Jawaban singkat

- **Bisa.** Tiap tenant punya remote rclone sendiri (`gdrive-<tenant>`).
- **Tenant TIDAK perlu Cloud Console.** Satu OAuth client yang sudah ada (project `made-backup`, client `rclone-vps`) dipakai semua tenant.
  Yang beda hanya **token** tiap akun Google.
- Ada alternatif yang jauh lebih mudah (opsi A di bawah) yang cukup untuk kebanyakan klien.

## 3. Dua opsi

### Opsi A (default): backup tetap di Drive pemilik platform, folder tenant di-share ke klien
Tidak ada setup tambahan. Dari web Drive: `My Drive -> made-backups -> klik kanan folder <tenant> -> Share -> email klien -> Viewer`.

Aturan keamanan:
- Share **hanya folder tenant itu**, jangan `made-backups` (isinya semua tenant) dan jangan `secrets/`.
- Pakai email spesifik, **bukan** "Anyone with the link" (isi dump = data pelanggan klien).
- Peran **Viewer**, supaya klien tidak bisa menghapus atau mengubah backup.
- File baru dari cron otomatis terlihat klien karena berada di folder yang di-share.
- File dimiliki pemilik platform: kuota ditanggung pemilik platform, dan pemilik platform memegang data pelanggan klien (ada tanggung jawab privasi).
- Klien bisa mengunduh, tapi restore tetap lewat pemilik platform.

Bukan fitur **Shared Drive** (itu hanya untuk Google Workspace berbayar). Di `rclone config` tetap jawab `n` untuk "Configure this as a Shared Drive".

### Opsi B: backup ke akun Google klien (token per tenant)
Untuk klien yang tegas meminta data ada di akun mereka sendiri.

| | Opsi A | Opsi B |
|---|---|---|
| Setup | nol | token per tenant + ubah script |
| Pemilik file | pemilik platform | klien |
| Kuota Drive | ditanggung pemilik platform | 15 GB gratis klien |
| Akses klien | Viewer, bisa unduh | penuh (akun mereka) |
| Risiko operasional | rendah | token dicabut / Drive klien penuh membuat backup tenant itu gagal diam-diam |

Langkah per tenant (opsi B):
1. **Dapatkan token** dari klien tanpa membagikan password mereka:
   - Sesi bersama (video call): klien login sendiri saat `rclone authorize` dijalankan, atau
   - klien menjalankan `rclone authorize "drive" "<CLIENT_ID>" "<CLIENT_SECRET>" --drive-scope drive.file` di laptopnya dan mengirim token JSON.
   Token dianggap rahasia (sama seperti password).
2. **Remote di VPS**: `rclone config` -> `n` -> `gdrive-<tenant>` -> `drive` -> client ID dan secret yang sama -> scope `3` -> token klien -> Shared Drive `n`.
   Cek `rclone config show gdrive-<tenant> | grep -E '^(type|client_id|scope)'` (client_id harus terisi).
3. **Konfigurasi per tenant** (setelah script diubah, bagian 4): `tenants/<nama>/backup.env` berisi `RCLONE_REMOTE=gdrive-<tenant>`.
4. Tes: `./backup-gdrive.sh --only <tenant>` dan cek folder `made-backups/<tenant>/` di Drive klien.
5. **Pantau per tenant**: satu check healthchecks.io per tenant (lihat 5).

## 4. Perubahan script (belum dikerjakan)

`backup-gdrive.sh` sekarang membaca satu `RCLONE_REMOTE` global dari `backup.env`. Rencana:
- Per tenant, baca `tenants/<nama>/backup.env` (opsional); variabel di sana menimpa yang global:
  `RCLONE_REMOTE`, `REMOTE_DIR`, `REMOTE_KEEP_DAYS`, `HEALTHCHECK_URL`.
- Tanpa file itu, tenant memakai konfigurasi global (Drive pemilik platform), jadi tenant lama tidak terpengaruh.
- Pengecekan `rclone listremotes` dipindah ke per tenant, supaya satu remote yang rusak tidak menghentikan tenant lain.
- Retensi Drive (`rclone delete --min-age`) dijalankan per remote yang dipakai, bukan hanya remote global.
- Ping healthchecks per tenant (URL berbeda) bila di-set.

## 5. Risiko dan hal yang harus disiapkan

- **Layar persetujuan akan dilihat klien** (opsi B). Nama app (`made-backup`) dan link privacy policy sekarang
  `https://pos.madeprinting.com/privacy` yang **halamannya belum ada**. Sebelum klien pertama: buat halaman privacy nyata (satu paragraf cukup)
  dan pastikan nama app pantas dilihat klien.
- **Pantauan wajib per tenant.** Token dicabut klien (myaccount.google.com/permissions), Drive klien penuh, atau akun dihapus = backup tenant itu gagal.
  Tanpa alarm per tenant, kegagalan tidak terlihat.
- **Kuota klien**: perkiraan dump 3-12 GB per tahun per tenant (30 hari retensi, 1000 pesanan/hari). Beri tahu klien sejak awal; retensi bisa dikurangi per tenant lewat `REMOTE_KEEP_DAYS`.
- **Akses yang dipegang platform terbatas**: scope `drive.file` hanya melihat file buatan rclone di Drive klien, tidak membaca file lain. Klien bisa mencabutnya kapan saja.
- **Batas user OAuth**: halaman Audience menampilkan batas 100 user sebelum verifikasi. Untuk scope non-sensitif biasanya tidak perlu verifikasi, tapi cek ulang kalau jumlah akun mendekati puluhan.
- **Token klien tersimpan di VPS** (`/root/.config/rclone/rclone.conf`, `chmod 600`). `rclone.conf` belum termasuk backup secret
  ([backup-secrets.md](backup-secrets.md)). Pertimbangkan menambahkannya ke arsip terenkripsi; kalau hilang, semua klien harus authorize ulang.
- **Data klien di akun pemilik platform** (opsi A): putuskan kebijakan privasi dan retensi, dan beri tahu klien bahwa backup mereka disimpan di sana.

## 6. Keputusan sementara

Default opsi A. Opsi B hanya bila klien menuntut. Tidak ada pekerjaan yang perlu dilakukan sampai ada permintaan pertama.

## 7. Checklist saat klien pertama meminta opsi B

- [ ] Buat halaman privacy policy nyata dan perbarui link di Google Auth Platform -> Branding.
- [ ] Implementasi override per tenant di `backup-gdrive.sh` (bagian 4) + uji dengan satu tenant uji.
- [ ] Dapatkan token klien (sesi bersama), buat remote `gdrive-<tenant>`.
- [ ] Buat check healthchecks.io khusus tenant itu, isi `HEALTHCHECK_URL` di `tenants/<nama>/backup.env`.
- [ ] Jalankan backup manual, verifikasi file muncul di Drive klien dan restore uji ke DB sementara.
- [ ] Beri tahu klien soal kuota, retensi, dan cara mencabut akses.
- [ ] Update [backup-gdrive.md](../backup-gdrive.md) dan memory proyek.
