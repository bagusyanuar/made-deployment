# Runbook: rilis & pakai fitur data-repair (sementara)

Fitur sementara untuk input ulang transaksi yang terjadi saat server mati
(14-17 Des 2026) lewat alur biasa: tiket -> kasir -> invoice -> pelunasan,
dengan tanggal asli. Nomor nota memakai prefix `JOB-R` / `INV-R`.

- BE: PR #3 `erp-digital-printing-be` (sudah merge), ikut membawa fix race pembayaran dobel (PR #2).
- FE: PR #5 `erp-digital-printing` (sudah merge).
- Role `data-repair` dan akun data-repair sudah dibuat di DB prod tenant `made`.
- Fitur mati secara default (`DATA_REPAIR_ENABLED=false`).

## A. Rilis (setelah toko tutup, di atas 01:00 WIB)

1. BE (di laptop, repo `erp-digital-printing-be`):
   ```bash
   git switch main && git pull --ff-only
   make release-prod type=patch        # v1.2.16 -> v1.2.17
   ```
2. FE (di laptop, repo `erp-digital-printing`):
   ```bash
   git switch main && git pull --ff-only
   pnpm release:prod                   # pilih patch: v1.2.24 -> v1.2.25
   ```
3. Tunggu CD selesai (`gh run list --limit 3` di masing-masing repo).
   CD BE otomatis: backup DB -> pull image -> recreate app -> migrate -> cek sehat.
4. Cek cepat:
   - `https://pos.madeprinting.com` bisa login dengan akun biasa.
   - Kasir dan Invoice tampil normal.

## B. Nyalakan fitur (hanya selama input data)

```bash
ssh vps-hostinger
cd /root/made-deployment/tenants/made
grep -n DATA_REPAIR env/backend/.env || echo 'DATA_REPAIR_ENABLED=true' >> env/backend/.env
# kalau baris sudah ada tapi bernilai false, ubah jadi true dengan editor
docker compose up -d --force-recreate app
docker compose ps app                  # pastikan Up / healthy
```

Cek: login dengan akun data-repair di `https://pos.madeprinting.com`.
Seharusnya langsung ke Tiket Pesanan, dan form tiket menampilkan
"Tanggal & Jam Transaksi Asli".

## C. Pesan untuk admin yang input

- Login dengan akun data-repair (password diberikan terpisah, jangan ditulis di sini).
- Tiket Pesanan: isi **Tanggal & Jam Transaksi Asli** (14-17 Des; jam boleh perkiraan).
  Setelah simpan, **langsung kirim ke kasir** (jangan dibiarkan draft).
- Kasir: hanya tiket JOB-R yang tampil. **Tanggal & Jam Bayar Asli** otomatis
  tanggal tiket; ubah bila dibayar di hari lain (boleh sampai hari ini).
  Belum bayar = pilih piutang seperti biasa.
- Invoice: pelunasan tiket JOB-R wajib isi **Tanggal & Jam Pelunasan Asli**.
- Jangan input ulang nota yang sudah diperbaiki langsung di database
  (daftar ada di catatan investigasi outage).
- Jangan klik tombol bayar berulang; tunggu sampai selesai.

## D. Setelah semua data selesai

1. Matikan fitur:
   ```bash
   ssh vps-hostinger
   cd /root/made-deployment/tenants/made
   sed -i 's/^DATA_REPAIR_ENABLED=.*/DATA_REPAIR_ENABLED=false/' env/backend/.env
   docker compose up -d --force-recreate app
   ```
2. Nonaktifkan / ganti password akun data-repair (jangan dihapus: order JOB-R merujuk ke akun itu).
3. Cocokkan total kas & omzet 14-17 Des dengan catatan owner.
4. Nanti: cabut kode data-repair (revert squash commit PR #3 dan PR #5), rilis ulang.

## E. Pengingat

- Sampai BE v1.2.17 jalan, bug pembayaran dobel masih mungkin terjadi:
  scan ulang order dengan total bayar > grand total setelah rilis, sekali lagi untuk memastikan.
- Piutang JOB-R yang dibayar setelah fitur dimatikan: lunasi lewat kasir biasa (tanggal hari ini), itu normal.
