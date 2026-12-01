# AJAK MAIN — Fitur Voting

Fitur voting untuk platform AJAK MAIN (ajakmain.inlifesurabaya.com). Suara (ballot) dihasilkan dari:

1. **Pembelian paket ballot.** Paket 1/10/25/50/100 suara, atau jumlah custom seharga Rp2.000 per suara.
2. **Pembelian produk marketplace.** Setiap produk (paket data, merchandise, kebutuhan kampus) memberi bonus suara, dan admin bisa mengatur jumlahnya.
3. **Penukaran kode ballot** yang dicetak di label produk atau struk penjualan offline. Kode dibuat oleh admin.

## Arsitektur

| Lapisan | Teknologi |
|---|---|
| Frontend | HTML + CSS + JavaScript (tanpa framework, satu file `index.html`), di-host di GitHub Pages |
| Backend | Supabase: PostgreSQL, Auth (email + password), Row Level Security, fungsi RPC (PL/pgSQL), Realtime |
| Hosting | GitHub Pages (frontend) + Supabase Free Tier (backend), semuanya gratis |

**Keamanan.** Saldo suara dan jumlah suara kandidat tidak bisa diubah dari browser. Semua perubahan lewat fungsi server:

| Fungsi | Tugas |
|---|---|
| `create_order(items)` | Harga dan jumlah suara dihitung ulang dari database, jadi harga dari browser tidak dipercaya |
| `pay_order(order_id)` | Menandai pesanan lunas, memasukkan suara ke saldo, dan membuat kode ballot |
| `cast_vote(candidate, qty)` | Mengecek saldo dan memastikan event masih buka, lalu mengurangi saldo dan menambah suara secara atomik (row lock) |
| `redeem_code(code)` | Menukar kode ballot. Satu kode hanya bisa dipakai sekali |
| `admin_*` | Statistik, generate kode, ubah role, reset suara (khusus admin) |

RLS aktif di semua tabel. Kolom `role` dan `wallet` di `profiles` tidak bisa di-update oleh user, dan pendaftaran baru selalu mendapat role `user`.

## Akun demo

| Role | Email | Password |
|---|---|---|
| Admin | admin@ajakmain.id | Admin#2026 |
| User | user@ajakmain.id | User#2026 (saldo awal 30 suara) |

Kode ballot demo: `AJM-DEMO-2026` (+15 suara, sekali pakai).

> Angka suara awal kandidat adalah data contoh. Admin bisa menekan **Reset suara** per event sebelum dipakai sungguhan.

## Cara deploy (±15 menit)

### 1. Backend — Supabase
1. Buat akun di https://supabase.com, lalu **New project** (region Singapore). Catat password database.
2. Buka **SQL Editor → New query**, tempel seluruh isi `supabase/schema.sql`, lalu **Run**. Tabel, keamanan, data contoh, dan dua akun demo akan dibuat.
3. Buka **Authentication → Sign In / Providers → Email**, matikan **Confirm email**, lalu Save. Dengan begitu pendaftar baru bisa langsung masuk tanpa verifikasi email.
4. Buka **Project Settings → API** (atau **Data API**), lalu salin **Project URL** dan **anon public key**.

### 2. Konfigurasi
Edit `config.js`:
```js
window.AJAKMAIN_CONFIG = {
  SUPABASE_URL: 'https://xxxxxxxx.supabase.co',
  SUPABASE_ANON_KEY: 'eyJhbGciOi...'
};
```
Anon key memang dirancang untuk dipakai di frontend. Data tetap dilindungi oleh RLS.

### 3. Frontend — GitHub Pages
1. Buat repo publik baru, misalnya `ajakmain-voting`.
2. Upload `index.html`, `config.js`, `README.md`, dan folder `supabase/`.
3. Buka **Settings → Pages**. Pilih Source **Deploy from a branch**, Branch **main** / **root**, lalu Save.
4. Setelah 1–2 menit, situs tersedia di `https://<username>.github.io/ajakmain-voting/`.

Alternatif: drag folder ke https://app.netlify.com/drop.

## Fitur

- Daftar event voting dengan hitung mundur. Voting tertutup otomatis, dan validasinya di server.
- Halaman kandidat dengan persentase, peringkat, dan pendukung teratas (nama disamarkan).
- Klasemen dengan podium, diperbarui **realtime** lewat Supabase Realtime.
- Marketplace dan paket ballot, keranjang, checkout.
- Halaman pembayaran (QRIS / GoPay / OVO / DANA / VA BCA / VA Mandiri) dengan batas waktu 15 menit.
- Saldo suara, riwayat pesanan beserta kode ballot, dan riwayat voting.
- Tukar kode ballot.
- Panel admin:
  - Pendapatan (produk vs ballot) dan konfirmasi pembayaran manual
  - Kelola event dan kandidat (tambah, perpanjang, tutup, reset, hapus)
  - Atur harga dan bonus suara produk
  - Generate kode ballot
  - Kelola role user
  - Export CSV

## Catatan

Pembayaran berjalan dalam **mode sandbox**: tombol "Saya Sudah Bayar" memanggil `pay_order` langsung. Di produksi, `pay_order` dipanggil dari Supabase Edge Function yang menerima webhook Midtrans/Xendit (pakai service key), dan izin eksekusi untuk user dicabut:

```sql
revoke execute on function public.pay_order(text, text) from authenticated;
```
