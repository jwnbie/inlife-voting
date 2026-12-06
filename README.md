# AJAK MAIN — Fitur Voting

Fitur voting untuk platform AJAK MAIN (ajakmain.inlifesurabaya.com). Suara (ballot) didapat dari tiga sumber:

1. **Pembelian paket ballot**: paket 1, 10, 25, 50, atau 100 suara, atau jumlah custom seharga Rp2.000 per suara.
2. **Pembelian produk marketplace**: setiap produk (paket data, merchandise, kebutuhan kampus) memberi bonus suara. Admin bisa mengatur besarnya.
3. **Penukaran kode ballot**: kode yang dicetak di label produk atau struk penjualan offline. Kodenya di-generate oleh admin.

## Arsitektur

| Lapisan | Teknologi |
|---|---|
| Frontend | HTML + CSS + JavaScript (tanpa framework), `index.html` |
| Backend API | Vercel Serverless Function (Node.js): `api/rpc.js` → `lib/handler.js` |
| Database | PostgreSQL di Neon: `schema.sql` (tabel + fungsi PL/pgSQL) |
| Hosting | Vercel (frontend + API dalam satu project) dan Neon Free Tier, semuanya gratis |

```
Browser ──POST /api/rpc {fn, args} + Bearer token──▶ Vercel Function ──▶ Neon PostgreSQL
                                                     (daftar putih fungsi)   (logika bisnis)
```

**Keamanan**

- Password di-hash dengan bcrypt (`pgcrypto`). Token sesi berupa 32 byte acak; yang disimpan di database hanya hash SHA-256-nya, berlaku 30 hari.
- API hanya bisa memanggil fungsi yang ada di daftar putih (`lib/handler.js`). Id user selalu diambil dari token, tidak pernah dari browser.
- Saldo suara hanya berubah lewat fungsi server:

| Fungsi | Yang dilakukan |
|---|---|
| `create_order` | Harga dan jumlah suara dihitung ulang dari database |
| `pay_order` | Pesanan ditandai lunas, saldo bertambah, kode ballot dibuat |
| `cast_vote` | Saldo dicek dan dikurangi, status event dicek, suara kandidat bertambah. Semua dalam satu transaksi dengan row lock |
| `redeem_code` | Kode hanya bisa dipakai sekali |

- Fungsi admin memeriksa role di database. Pendaftar baru selalu mendapat role `user`.

## Akun demo

| Role | Email | Password |
|---|---|---|
| Admin | admin@ajakmain.id | Admin#2026 |
| User | user@ajakmain.id | User#2026 (saldo awal 30 suara) |

Kode ballot demo: `AJM-DEMO-2026` (+15 suara, sekali pakai).

> Angka suara awal kandidat adalah data contoh. Admin bisa menekan **Reset suara** per event sebelum event dipakai sungguhan.

## Cara deploy (±15 menit)

### 1. Database — Neon
1. Daftar di https://neon.tech (bisa login pakai GitHub), lalu buat **New Project**. Pilih region **AWS Asia Pacific (Singapore)**.
2. Buka **SQL Editor**, tempel seluruh isi `schema.sql`, lalu **Run**. Tabel, fungsi, data contoh, dan akun demo akan terbentuk.
3. Klik **Connect** di dashboard, lalu salin **connection string**. Bentuknya `postgresql://user:pass@ep-xxx-pooler.ap-southeast-1.aws.neon.tech/neondb?sslmode=require`.

### 2. Backend + frontend — Vercel
1. Upload semua file ini ke repo GitHub, termasuk folder `api/` dan `lib/`.
2. Login ke https://vercel.com dengan GitHub, pilih **Add New → Project**, lalu import repo-nya.
3. Pilih Framework Preset **Other**. Build Command dan Output Directory biarkan kosong.
4. Di **Environment Variables**, tambahkan `DATABASE_URL` dengan connection string dari Neon.
5. Klik **Deploy**. Situs akan tersedia di `https://<nama-project>.vercel.app`.

Cek API dengan membuka `https://<nama-project>.vercel.app/api/rpc`. Hasilnya harus `{"ok":true,...}`.

> Alternatif langkah 1 + 2.4: di Vercel buka **Storage → Create Database → Neon**. Database dibuat otomatis dan `DATABASE_URL` langsung terisi. Setelah itu tetap jalankan `schema.sql` lewat SQL Editor Neon.

### Troubleshooting

- **"Terjadi kesalahan di server"**: buka Vercel → project → **Logs**. Paling sering penyebabnya `DATABASE_URL` belum diisi atau salah. Setelah mengubah env var, lakukan **Redeploy**.
- **Error terkait `channel_binding`**: hapus `&channel_binding=require` dari connection string.
- **Request pertama terasa lambat**: database Neon gratis "tidur" saat tidak dipakai. Request pertama butuh ±1 detik untuk membangunkannya, normal.

## Fitur

- Event voting dengan hitung mundur. Voting otomatis ditutup, dan penutupannya divalidasi di server.
- Kartu kandidat menampilkan persentase, peringkat, dan pendukung teratas (nama disamarkan).
- Klasemen dengan podium, diperbarui otomatis setiap 5 detik.
- Marketplace dan paket ballot, lengkap dengan keranjang, checkout, dan pembayaran (QRIS, GoPay, OVO, DANA, VA BCA, VA Mandiri). Batas waktu bayar 15 menit.
- Halaman saldo suara, riwayat pesanan beserta kode ballot, riwayat voting, dan tukar kode.
- Panel admin:
  - pendapatan (dipisah produk vs ballot) dan konfirmasi pembayaran;
  - kelola event dan kandidat (tambah, perpanjang, tutup, reset, hapus);
  - atur harga dan bonus suara produk;
  - generate kode ballot;
  - kelola role user;
  - export CSV.

## Catatan pengembangan lanjut

- Pembayaran masih berjalan dalam **mode sandbox**. Tombol "Saya Sudah Bayar" langsung memanggil `pay_order`. Untuk produksi:
  1. Tambahkan endpoint webhook Midtrans/Xendit.
  2. Verifikasi signature dari gateway, lalu panggil `pay_order` dari endpoint itu.
  3. Hapus `pay_order` dari daftar fungsi publik di `lib/handler.js`.
- Tambahkan rate limiting untuk login (misalnya Vercel Firewall atau Upstash).
