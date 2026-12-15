# Planning: Uji Restore Backup (Restore Drill)

> **Status:** BELUM DIJALANKAN. Direncanakan di hari libur (server produksi sedang dipakai). Jangan dijalankan di jam operasional.
> Hasilnya menjadi dasar `docs/runbook-restore.md` (belum ada) dan angka waktu pemulihan (RTO) yang boleh dijanjikan ke klien.
> Konteks: backup harian jalan ([backup-gdrive.md](../backup-gdrive.md)). Tanggung jawab backup ada pada developer.

## 1. Tujuan

Membuktikan bahwa file backup di Google Drive **benar-benar bisa dipulihkan** ke database yang berfungsi, dan mengukur **berapa lama** prosesnya.
Backup yang belum pernah dipulihkan belum bisa dianggap ada.

Dua tingkat:
| Tingkat | Apa | Perkiraan waktu | Menyentuh produksi? |
|---|---|---|---|
| 1 | Restore dump dari Drive ke Postgres sementara, lalu periksa data | 15-30 menit | Tidak (container terpisah, dibatasi sumber daya) |
| 2 | Bangun ulang dari nol (lingkungan kosong, `git clone`, tenant, restore, aplikasi jalan, login) | 1-2 jam | Tidak |

Kerjakan tingkat 1 dulu. Tingkat 2 setelah tingkat 1 mulus.

## 2. Prasyarat

- [ ] Hari libur / jam sepi. Siapkan 2 jam bebas gangguan.
- [ ] `git pull --ff-only` di server sudah versi terbaru; `docker compose ps` semua tenant sehat sebelum mulai.
- [ ] Catat angka sebelum mulai (untuk pembanding): lihat bagian 3 langkah 1.
- [ ] Aturan keselamatan: **jangan** menimpa database produksi. Hanya container `pgtest`; jangan menyentuh `tenants/<nama>/`.
- [ ] Dump berisi data pelanggan: kalau diunduh ke laptop atau server lain, hapus setelah selesai.

## 3. Tingkat 1: restore ke Postgres sementara (di server, container terpisah)

Semua perintah di VPS (`ssh vps-hostinger`), folder `/root/made-deployment`. Catat jam mulai dan selesai tiap langkah.

### Langkah 1: ambil dump terbaru yang segar dan catat angka produksi
Buat backup baru sekarang supaya data pembanding sama dengan isi dump (ini sekaligus menguji rantai dump -> Drive):
```bash
cd /root/made-deployment
date -u
./backup-gdrive.sh --only made          # tunggu "Selesai: 1 tenant"
```
Catat jumlah baris produksi per tabel (disimpan ke file untuk dibandingkan nanti):
```bash
cd /root/made-deployment/tenants/made && set -a && . ./.env && set +a
docker compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -At -F ' ' -c "
select table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text::int
from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1;" > /tmp/counts-prod.txt
docker compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -c "select * from schema_migrations;" > /tmp/migrations-prod.txt
cat /tmp/counts-prod.txt | head -30; cat /tmp/migrations-prod.txt
cd /root/made-deployment
```
Hari libur dengan sedikit transaksi membuat angka hampir identik. Selisih beberapa baris dari transaksi yang masuk di antara dump dan hitungan itu wajar.

### Langkah 2: unduh dump dari Drive (menguji unduhan)
```bash
mkdir -p /tmp/restore && cd /tmp/restore
rclone ls gdrive:made-backups/made | sort -k2 | tail -3
rclone copy gdrive:made-backups/made/<NAMA_FILE_TERBARU>.sql.gz /tmp/restore/
ls -lh /tmp/restore/ && gzip -t /tmp/restore/<NAMA_FILE_TERBARU>.sql.gz && echo "gzip OK"
```

### Langkah 3: Postgres sementara (versi sama dengan produksi, sumber daya dibatasi)
```bash
docker run -d --name pgtest --memory 512m --cpus 0.5 --network none -e POSTGRES_PASSWORD=x postgres:16-alpine
until docker exec pgtest pg_isready -U postgres >/dev/null 2>&1; do sleep 1; done; echo "pgtest siap"
docker exec pgtest psql -U postgres -c "create database restoretest;"
```
`--network none`: container terisolasi, tidak bisa terhubung ke jaringan tenant atau internet.

### Langkah 4: restore (ukur waktunya)
```bash
time ( zcat /tmp/restore/<NAMA_FILE_TERBARU>.sql.gz | docker exec -i pgtest psql -U postgres -d restoretest -v ON_ERROR_STOP=1 -q )
```
Berhenti dengan error = catat pesan errornya (jangan diperbaiki sambil jalan; itu temuan penting). Kemungkinan: role pemilik tidak ada (`role "..." does not exist`),
ekstensi hilang, atau versi Postgres berbeda.

### Langkah 5: periksa isi
```bash
docker exec pgtest psql -U postgres -d restoretest -At -F ' ' -c "
select table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text::int
from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1;" > /tmp/counts-restore.txt
diff /tmp/counts-prod.txt /tmp/counts-restore.txt && echo "JUMLAH BARIS SAMA"
docker exec pgtest psql -U postgres -d restoretest -c "select * from schema_migrations;"      # versi sama, dirty = f
docker exec pgtest psql -U postgres -d restoretest -c "select max(created_at) from orders;"   # tabel orders, kolom created_at (migrasi 000008); harus sesuai pesanan terakhir saat dump dibuat
```
Periksa juga secara manual 1-2 data yang kamu kenal (pesanan atau pelanggan tertentu) ada dan isinya benar.

### Langkah 6: bersihkan
```bash
docker rm -f pgtest
rm -rf /tmp/restore /tmp/counts-prod.txt /tmp/counts-restore.txt /tmp/migrations-prod.txt
docker ps          # pgtest tidak ada; container produksi tidak berubah
```

### Lulus bila
- [ ] Dump terunduh dan `gzip -t` OK.
- [ ] Restore selesai tanpa error (`ON_ERROR_STOP`).
- [ ] Jumlah baris semua tabel sama dengan produksi (selisih hanya transaksi yang masuk di antaranya).
- [ ] `schema_migrations` sama dan `dirty = f`.
- [ ] Data yang dikenali terlihat benar.
- [ ] Total waktu langkah 1-5 dicatat. Target < 30 menit untuk DB sekecil sekarang.

## 4. Tingkat 2: bangun ulang dari nol (garis besar, dirinci saat dikerjakan)

Meniru kejadian "server hilang". Tujuannya membuktikan seluruh rantai dan mengukur RTO.

**Lingkungan:** pilih salah satu.
- VPS sementara (ditagih per jam, **penyedia berbeda** dari Hostinger) berbasis Ubuntu 24.04. Paling mendekati kejadian nyata, dan hapus setelah selesai.
- Laptop dengan Docker (tanpa nginx dan cert; cukup stack `db` + `app` tenant).

**Garis besar langkah:**
1. Pasang Docker + Compose, `git clone` repo ini.
2. Dump: unduh file dari Drive di laptop (web atau rclone) lalu salin ke lingkungan uji. Hindari memasang token rclone di server uji; kalau tetap memakai rclone, buat token terpisah lalu cabut setelah selesai.
3. Buat tenant uji (`create-tenant.sh <domain> <nama> --files-only` lalu `docker compose up -d`; atau jalankan penuh), lalu restore dump ke database tenant itu (docs bagian D, "restore sungguhan", tetapi di lingkungan uji).
4. Secret: karena arsip secret belum ada, `.env` dibuat ulang oleh `create-tenant.sh` (password DB dan JWT baru; semua user perlu login ulang). Catat berapa lama dan apa yang terasa kurang. Ini bahan menilai perlunya backup secret.
5. Cert Cloudflare: tidak tersedia di lingkungan uji. Uji backend langsung (tambahkan override `127.0.0.1:8000` untuk `app`, lalu `curl http://127.0.0.1:8000/api/v1/`), atau buat cert sementara. Pada kejadian nyata, cert baru dibuat di Cloudflare lalu dipasang.
6. Login dengan akun yang ada di data restore, buka beberapa halaman utama.
7. Catat total waktu dari "server kosong" sampai "bisa login". Itu RTO terukur.
8. Hapus lingkungan uji, dan hapus dump dari tempat yang tidak seharusnya menyimpannya.

**Lulus bila:** login berhasil dengan akun dari data restore, data utama terlihat benar, dan seluruh langkah bisa diulang orang lain hanya dari dokumen.

## 5. Catatan hasil (isi saat uji dijalankan)

| Tanggal | Tingkat | File backup | Hasil | Waktu total | Temuan / perbaikan |
|---|---|---|---|---|---|
| | | | | | |

## 6. Setelah selesai

- [ ] Perbaiki langkah di [backup-gdrive.md](../backup-gdrive.md) bagian D yang ternyata kurang atau salah.
- [ ] Tulis `docs/runbook-restore.md`: langkah yang bisa dipakai orang lain (kamu satu-satunya yang punya akses; ini mengurangi risiko itu).
- [ ] Putuskan apakah backup secret terenkripsi diprioritaskan (lihat temuan langkah 4 tingkat 2): [backup-secrets.md](backup-secrets.md).
- [ ] Laporkan hasil ke klien secara singkat (tanggal, hasil, waktu pemulihan terukur).
- [ ] Jadwalkan ulang uji berkala (disarankan tiap bulan untuk tingkat 1, tiap 6 bulan untuk tingkat 2).
- [ ] Perbarui memory proyek (status "uji restore belum" menjadi "sudah", dengan tanggal).
