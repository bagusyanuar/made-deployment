# Planning: Branding per Tenant (nama, logo, teks nota)

> **Status:** SEBAGIAN, nama tenant + header nota sudah jalan di prod (2026-12-31).
> - FE: PR #7 (nama + logo, rilis v1.2.28) dan PR #10 (header nota dari `receiptName` + `receiptLines`, rilis v1.2.29).
> - Server: `/branding/` aktif (mount `./branding`, `shared-nginx` sudah di-recreate). Tenant tanpa `logo.png` memakai logo bawaan bundle FE (logo MADE).
> - Belum: logo per tenant, BE `receipt_settings` + halaman Pengaturan Nota, keputusan `dark:invert` logo login.
> Menyentuh 3 repo: BE (`erp-digital-printing-be`), FE (`erp-digital-printing`), dan repo deployment ini.

## 1. Masalah

Satu build FE dipakai semua tenant (container `frontend` di `shared-nginx`). Tenant cuma dibedakan dari host:
`/api/` diteruskan ke `$tenant_app` masing-masing. Brand masih hardcode di FE:

| Lokasi (repo FE) | Isi hardcode |
|---|---|
| `apps/back-office-app/src/components/NavSidebar.tsx` (~baris 150) | teks `MADE` + "Digital Printing ERP", icon `LuBox` (belum pakai logo) |
| `apps/back-office-app/src/router/modules/auth.routes.tsx` | `import brandLogo from "../../assets/brand-logo.png"`, dibundel Vite jadi sama untuk semua tenant |
| `apps/back-office-app/index.html` | `<title>back-office-app</title>`, `favicon.svg` |
| `modules/presentation/src/invoice/utils/invoice-receipt.utils.ts` (~baris 50-54) | header nota thermal (raw ESC/POS) |
| `modules/presentation/src/order/pages/OrderPage.tsx` (3 tempat) | header nota thermal + preview JSX |
| `modules/presentation/src/invoice/pages/InvoicePage.tsx` (~baris 3300) | preview nota JSX |

Karena FE cuma satu build, branding **harus diambil runtime** dari URL yang sama, dan isinya beda tergantung host.

## 2. Keputusan

| Data | Disimpan di | Alasan |
|---|---|---|
| Logo + nama brand (UI, login, title tab, favicon) | **Static file per tenant di server** (`shared-nginx/branding/<tenant>/`) | Jarang berubah, perlu tersedia sebelum login, tanpa kode BE |
| Alamat + teks pendukung nota (header/footer) | **DB tenant**, tabel `receipt_settings` | Data operasional yang sering berubah (jam buka, WA, alamat), owner bisa edit sendiri, ikut backup DB |
| Logo di nota thermal | **Memori printer** (NV bit image) | Kode sudah kirim `\x1c\x70\x01\x00` (*Print NV Bit Image #1*). Tiap tenant flash logo ke printernya sendiri pakai tool vendor. App tidak perlu mengurusnya |

Opsi yang ditolak untuk logo (untuk sekarang):
- Upload lewat app + simpan `bytea` di DB. Lebih rapi untuk self-service, tapi butuh endpoint upload. **Jalur upgrade nanti**: FE cuma kenal URL `/branding/...`, jadi nginx tinggal diarahkan ke endpoint BE tanpa ubah FE.
- Upload ke volume file: berlebihan untuk satu logo (volume baru + backup terpisah).

## 3. Static branding (repo deployment ini)

### Struktur
```
shared-nginx/branding/
  _default/        logo.png  branding.json   <- masuk git
  <tenant>/        logo.png  branding.json   <- TIDAK masuk git (hanya di server)
```
`<tenant>` = nilai `TENANT_NAME`, contoh `made`, `cashpro-maxis`.

`branding.json`:
```json
{
  "name": "MADE",
  "tagline": "Digital Printing ERP",
  "receiptName": "MADE DIGITAL PRINTING",
  "receiptLines": ["INDOOR - OUTDOOR - A3+ - DTF - SPANDUK KAIN", "Jl. ...", "Buka : ...", "WA. ..."]
}
```
- `receiptName` + `receiptLines`: header nota (cetak thermal, preview, gambar WA). Jalur sementara sampai `receipt_settings`
  (PR #10 repo FE). Field tidak ada = default bundle (header MADE); `[]` = tanpa baris tambahan.
  Tiap baris maks 48 karakter supaya muat di printer 80mm (58mm: 32).

### Git: opsi 2 (hanya di server)
Repo ini **PUBLIC**. Kalau folder tenant di-commit, daftar klien ikut terlihat. Jadi:
- `.gitignore`: `shared-nginx/branding/*` kecuali `!shared-nginx/branding/_default/` (pola sama dengan `tenants/*/.env`).
- File tenant di-upload pakai `scp`, atau dibuat oleh `create-tenant.sh` dengan menyalin `_default`, lalu isinya diganti.
- Tambahkan `shared-nginx/branding/` ke `backup-gdrive.sh`.
- Kalau repo nanti dijadikan private, boleh pindah ke commit langsung.

### Nginx
- `shared-nginx/docker-compose.yaml`: mount `./branding:/srv/branding:ro`.
  **Jangan mount folder `tenants/`**, karena isinya `.env` dan password DB.
- `snippets/tenant-locations.conf`: tambah `location /branding/`. Nama tenant diturunkan dari `$tenant_app`
  (buang akhiran `-app`: `made-app` jadi `made`, `cashpro-maxis-app` jadi `cashpro-maxis`), jadi conf wildcard cashpro tidak perlu diedit.
  Kalau file tenant tidak ada, fallback ke `_default/`.
- Header `Cache-Control: no-cache` (tetap revalidasi via ETag) supaya logo yang diganti dengan nama file sama langsung kelihatan.

## 4. Teks nota di DB (repo BE)

### Tabel
Migration `000031_create_receipt_settings` (cek nomor terakhir saat implementasi). Satu baris per DB tenant:
```sql
CREATE TABLE receipt_settings (
  id           smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  header_title text,
  header_lines text[],   -- layanan, alamat, jam buka, WA, dll (teks bebas)
  footer_lines text[],   -- ucapan, info rekening, dll
  updated_at   timestamptz
);
```
- Pakai baris teks bebas, **bukan** kolom `address`/`phone`/`hours`, supaya tenant bisa menulis apa saja (IG, rekening) tanpa migration baru.
- Migration sekaligus seed isi header/footer MADE yang sekarang hardcode (salin dari `invoice-receipt.utils.ts`), supaya nota tenant `made` tidak berubah setelah deploy.

### Endpoint
Modul baru `internal/setting/` (domain, repository, usecase, delivery/http), polanya sama dengan `internal/supplier/`.
Route didaftarkan di `internal/shared/bootstrap/app.go` dalam group `protected`:

```
GET  /api/v1/settings/receipt   -> semua user login (kasir butuh untuk print)
PUT  /api/v1/settings/receipt   -> administrator saja
```
- Response GET: `{ header_title, header_lines[], footer_lines[], updated_at }`. Body PUT sama tanpa `updated_at`, upsert ke `id = 1`.
- Validasi: `header_title` maks 48 karakter, header maks 6 baris, footer maks 4 baris, tiap baris maks 48 karakter, baris kosong dibuang.
  Apa pun yang lolos validasi pasti muat di printer thermal 48 kolom.
- **Cek role administrator di handler PUT** (`c.Locals("roles")`, contoh pola di `internal/order/delivery/http/data_repair_handler.go`).
  Jangan mengandalkan middleware RBAC untuk endpoint ini.

## 5. FE

### Branding
- `BrandingProvider`: fetch `/branding/branding.json` saat app start. Kalau gagal, fallback ke default di kode ("MADE").
- Logo: `<img src="/branding/logo.png">` dengan `onError` fallback ke logo bundle.
- Pakai di sidebar (teks `MADE` + tagline diganti nama tenant; icon `LuBox` **tetap**, logo di sidebar menunggu permintaan klien), `LoginPage` (prop `logo` sudah ada; judul "ERP Printing" juga diganti nama brand),
  `document.title`, dan favicon (di-set via JS).
- **Belum diputuskan:** logo di `LoginPage` memakai `dark:invert dark:hue-rotate-180`. Cocok untuk logo MADE (hitam-putih),
  tapi logo berwarna tenant lain jadi aneh di dark mode. Pilihan: hapus efek itu, atau tambah field opsional `logoDark`
  di `branding.json`.

### Halaman Pengaturan > Nota
- Menu baru di sidebar, hanya untuk `isAdministrator`. Route `/settings/receipt`.
- Kiri: form judul, list baris header dan footer (tambah, hapus, urut naik/turun), tiap input ada counter `32/48`.
- Kanan: preview langsung bentuk nota thermal 48 kolom (font monospace, di-center).
- Simpan lalu toast.

### Pemakaian di nota
- Hook `useReceiptSettings()`: fetch sekali dan di-cache.
- Satu fungsi `buildReceiptHeader(settings, charWidth)` untuk raw ESC/POS, plus satu komponen header untuk preview JSX.
  Keduanya mengganti 5 blok hardcode di tabel bagian 1.
- Fallback kalau fetch gagal: judul dari `branding.json` (`receiptName`), tanpa baris tambahan. **Kasir tetap bisa print.**

## 6. Urutan kerja

1. **BE**: migration + seed, modul `setting`, route, cek role. Rilis duluan (FE lama tidak terpengaruh).
2. **Deploy (repo ini)**: folder `branding/_default`, `.gitignore`, mount + location nginx, `backup-gdrive.sh`,
   opsional `create-tenant.sh` menyalin `_default`. Isi `branding/made/` di server.
3. **FE**: `BrandingProvider`, halaman Pengaturan Nota, refactor header nota. Rilis.
4. Verifikasi sesuai bagian 7.3.

Catatan urutan: tenant baru yang dibuat sebelum fitur ini rilis akan tampil
dengan brand MADE (nama, logo, header nota) sampai fitur ini jadi.

## 7. Cara tes

### 7.1 FE di local (Vite dev)
Tambah plugin dev kecil di `apps/back-office-app/vite.config.ts` (hanya aktif saat `pnpm dev`, `apply: 'serve'`)
yang meniru nginx: `/branding/*` di-serve dari folder lokal, dengan fallback ke `_default/`.
```
apps/back-office-app/.dev-branding/     <- masuk .gitignore
  _default/  logo.png  branding.json
  tenant-a/  logo.png  branding.json
  tenant-b/    logo.png  branding.json
```
Pilih tenant lewat `.env` lokal, lalu restart `pnpm dev`:
```
VITE_DEV_BRANDING_TENANT=tenant-a
```
**Jangan** taruh file contoh di `public/branding/`: isi `public/` ikut masuk build produksi, sehingga bisa menutupi bug
fallback dan logo tenant ikut terbawa ke image FE.

Login dan data tetap butuh BE: `VITE_DEV_PROXY_TARGET=http://localhost:8000` (BE lokal). Branding sendiri tidak butuh BE.

Checklist:
- [ ] `tenant-a`: halaman login, sidebar, title tab, favicon, preview nota memakai brand tenant-a.
- [ ] Tenant tanpa folder (mis. `xxx`): fallback ke `_default`.
- [ ] Folder `.dev-branding/` dihapus: fallback ke default di kode, tidak ada ikon gambar rusak.
- [ ] Dark mode: logo berwarna tampil wajar (lihat catatan `dark:invert` di bagian 5).
- [ ] Teks nota dari `receipt_settings`: ubah di Pengaturan > Nota, preview dan print thermal ikut berubah, maks 48 kolom rapi.
- [ ] BE dimatikan: nota tetap bisa di-print dengan judul dari `branding.json`.

### 7.2 Config nginx (tanpa menyentuh produksi)
Jalankan container nginx sementara di server (port lain, cert asli, folder branding contoh), lalu cek pakai curl dengan host palsu.
Pola sama dengan tes `nginx -t` yang pernah dipakai: copy `conf.d` + `snippets` ke `/tmp`, `docker run --rm`, lalu hapus.
```bash
curl -sk --resolve tenant-a.madeprinting.com:8443:127.0.0.1 \
  https://tenant-a.madeprinting.com:8443/branding/branding.json
```
- [ ] Tenant yang punya folder mendapat file miliknya.
- [ ] Tenant tanpa folder mendapat `_default`.
- [ ] Path traversal (`/branding/../`, `/branding/%2e%2e/`) ditolak, tidak bisa keluar dari `/srv/branding`.
- [ ] Header `Cache-Control: no-cache` + `ETag` ada.

Bisa juga di laptop kalau Docker Desktop menyala (pakai cert dummy self-signed).

### 7.3 Setelah deploy
- [ ] `pos.madeprinting.com` tampil **persis** seperti sebelum rilis (regresi tenant `made`), termasuk print nota thermal.
- [ ] `tenant-a.madeprinting.com` dan `tenant-b.madeprinting.com` tampil dengan brand masing-masing.
- [ ] Ganti `logo.png` salah satu tenant di server: setelah refresh biasa, logo baru langsung tampil.

## 8. Onboarding tenant baru (setelah fitur jadi)

1. `create-tenant.sh <domain> <sub>`
2. Taruh `logo.png` + `branding.json` di `shared-nginx/branding/<tenant>/` di server.
3. Owner tenant login, buka Pengaturan > Nota, isi alamat dan teks.
4. Owner flash logo ke printer thermal mereka (tool vendor printer) kalau mau logo di struk.

## 9. Isu terkait (di luar scope)
- Otorisasi per endpoint di BE belum ditegakkan secara umum. Perlu dibereskan terpisah.
- Logo di struk thermal dari app (kirim gambar ESC/POS `GS v 0`) tidak dikerjakan. Cukup pakai NV image di printer.
