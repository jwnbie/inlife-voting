-- =====================================================================
--  AJAK MAIN Voting — skema database Supabase (PostgreSQL)
--  Jalankan seluruh file ini sekali di Supabase → SQL Editor → Run.
--  Aman dijalankan ulang: setiap objek dibuat dengan IF NOT EXISTS /
--  CREATE OR REPLACE, dan data contoh hanya diisi jika tabel masih kosong.
--
--  Konsep:
--  - Suara (ballot) TIDAK bisa ditambah dari browser. Saldo suara hanya
--    berubah lewat fungsi server (RPC) berikut:
--      create_order   → harga & jumlah suara dihitung ulang di server
--      pay_order      → pesanan lunas, suara masuk saldo (+ kode ballot)
--      redeem_code    → tukar kode ballot dari produk/struk offline
--      cast_vote      → kurangi saldo, tambah suara kandidat (atomik)
--  - Row Level Security (RLS) aktif di semua tabel.
--  - Role: 'user' (default) dan 'admin'.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- TABEL
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  email       text,
  full_name   text not null default '',
  contact     text not null default '',
  campus      text not null default '',
  role        text not null default 'user' check (role in ('user','admin')),
  wallet      integer not null default 0 check (wallet >= 0),
  created_at  timestamptz not null default now()
);

create table if not exists public.events (
  id          text primary key,                 -- slug, cth. 'duta-kampus'
  title       text not null,
  org         text not null default '',
  description text not null default '',
  emoji       text not null default '⭐',
  grad        text not null default 'linear-gradient(135deg,#3b1e77,#8e44ad)',
  ends_at     timestamptz not null,
  created_at  timestamptz not null default now()
);

create table if not exists public.candidates (
  id          uuid primary key default gen_random_uuid(),
  event_id    text not null references public.events(id) on delete cascade,
  no          text not null default '01',
  name        text not null,
  bio         text not null default '',
  color       text not null default '#E4002B',
  votes       integer not null default 0 check (votes >= 0),
  created_at  timestamptz not null default now()
);
create index if not exists candidates_event_idx on public.candidates(event_id);

create table if not exists public.packages (
  id     text primary key,
  votes  integer not null check (votes > 0),
  price  integer not null check (price >= 0),
  tag    text,
  sort   integer not null default 0,
  active boolean not null default true
);

create table if not exists public.products (
  id        text primary key,
  name      text not null,
  category  text not null default 'Lainnya',
  price     integer not null check (price >= 0),
  votes     integer not null default 0 check (votes >= 0),   -- bonus suara per item
  emoji     text not null default '🛍️',
  sort      integer not null default 0,
  active    boolean not null default true
);

create table if not exists public.orders (
  id          text primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  total       integer not null default 0,
  votes       integer not null default 0,
  status      text not null default 'pending' check (status in ('pending','paid','cancelled','expired')),
  method      text,
  code        text,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '15 minutes',
  paid_at     timestamptz
);
create index if not exists orders_user_idx on public.orders(user_id, created_at desc);

create table if not exists public.order_items (
  id         bigserial primary key,
  order_id   text not null references public.orders(id) on delete cascade,
  item_type  text not null check (item_type in ('product','ballot','custom')),
  ref        text not null,
  name       text not null,
  emoji      text not null default '🗳️',
  price      integer not null,
  votes      integer not null,
  qty        integer not null check (qty > 0)
);
create index if not exists order_items_order_idx on public.order_items(order_id);

create table if not exists public.ballot_codes (
  code        text primary key,
  votes       integer not null check (votes > 0),
  source      text not null default '',
  used_by     uuid references public.profiles(id) on delete set null,
  used_at     timestamptz,
  created_at  timestamptz not null default now()
);

create table if not exists public.votes (
  id            bigserial primary key,
  user_id       uuid not null references public.profiles(id) on delete cascade,
  event_id      text not null references public.events(id) on delete cascade,
  candidate_id  uuid not null references public.candidates(id) on delete cascade,
  qty           integer not null check (qty > 0),
  created_at    timestamptz not null default now()
);
create index if not exists votes_user_idx  on public.votes(user_id, created_at desc);
create index if not exists votes_event_idx on public.votes(event_id);

-- ---------------------------------------------------------------------
-- HELPER
-- ---------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

create or replace function public.gen_ballot_code()
returns text language plpgsql volatile set search_path = public as $$
declare a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; s text; i int;
begin
  loop
    s := '';
    for i in 1..8 loop
      s := s || substr(a, 1 + floor(random()*32)::int, 1);
      if i = 4 then s := s || '-'; end if;
    end loop;
    s := 'AJM-' || s;
    exit when not exists (select 1 from public.ballot_codes where code = s);
  end loop;
  return s;
end $$;

-- Profil dibuat otomatis saat user mendaftar. Role selalu 'user';
-- role admin hanya bisa diberikan oleh admin lain atau lewat SQL Editor.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, full_name, contact, campus)
  values (
    new.id, new.email,
    coalesce(nullif(new.raw_user_meta_data->>'full_name',''), split_part(new.email,'@',1)),
    coalesce(new.raw_user_meta_data->>'contact',''),
    coalesce(new.raw_user_meta_data->>'campus','')
  ) on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- RPC: PESANAN & PEMBAYARAN
-- ---------------------------------------------------------------------
-- p_items: [{"type":"product|ballot|custom","ref":"P1","qty":2}, ...]
create or replace function public.create_order(p_items jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_id text; it jsonb; v_qty int;
  v_name text; v_emoji text; v_price int; v_votes int;
  v_total int := 0; v_sum int := 0;
begin
  if v_uid is null then raise exception 'Silakan login terlebih dahulu'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Keranjang masih kosong';
  end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'Terlalu banyak item dalam satu pesanan'; end if;

  v_id := 'INV-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));
  insert into public.orders (id, user_id) values (v_id, v_uid);

  for it in select * from jsonb_array_elements(p_items) loop
    v_qty := nullif(it->>'qty','')::int;
    if v_qty is null or v_qty < 1 or v_qty > 1000 then raise exception 'Jumlah item tidak valid'; end if;

    if it->>'type' = 'product' then
      select name, emoji, price, votes into v_name, v_emoji, v_price, v_votes
        from public.products where id = it->>'ref' and active;
    elsif it->>'type' = 'ballot' then
      select 'Paket ' || votes || ' Suara', '🗳️', price, votes into v_name, v_emoji, v_price, v_votes
        from public.packages where id = it->>'ref' and active;
    elsif it->>'type' = 'custom' then
      select 'Ballot Satuan', '🗳️', 2000, 1 into v_name, v_emoji, v_price, v_votes;
    else
      raise exception 'Tipe item tidak dikenal';
    end if;
    if not found then raise exception 'Item % tidak tersedia', it->>'ref'; end if;

    insert into public.order_items (order_id, item_type, ref, name, emoji, price, votes, qty)
    values (v_id, it->>'type', coalesce(it->>'ref','custom'), v_name, v_emoji, v_price, v_votes, v_qty);
    v_total := v_total + v_price * v_qty;
    v_sum   := v_sum   + v_votes * v_qty;
  end loop;

  update public.orders set total = v_total, votes = v_sum where id = v_id;
  return v_id;
end $$;

create or replace function public.set_order_method(p_order text, p_method text)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.orders set method = left(p_method, 30)
   where id = p_order and user_id = auth.uid() and status = 'pending';
end $$;

-- Simulasi pembayaran berhasil. Di produksi, fungsi ini dipanggil oleh
-- webhook payment gateway (Midtrans/Xendit), bukan oleh tombol di browser.
create or replace function public.pay_order(p_order text, p_method text default null)
returns public.orders language plpgsql security definer set search_path = public as $$
declare o public.orders; v_code text; v_admin boolean := public.is_admin();
begin
  select * into o from public.orders where id = p_order for update;
  if not found then raise exception 'Pesanan tidak ditemukan'; end if;
  if o.user_id <> auth.uid() and not v_admin then raise exception 'Tidak diizinkan'; end if;
  if o.status <> 'pending' then raise exception 'Pesanan sudah berstatus %', o.status; end if;
  if o.expires_at < now() and not v_admin then
    update public.orders set status = 'expired' where id = p_order returning * into o;
    return o;
  end if;

  v_code := public.gen_ballot_code();
  insert into public.ballot_codes (code, votes, source, used_by, used_at)
  values (v_code, o.votes, 'Order ' || o.id, o.user_id, now());

  update public.orders
     set status = 'paid', paid_at = now(), code = v_code,
         method = coalesce(nullif(p_method,''), method, 'QRIS')
   where id = p_order returning * into o;

  update public.profiles set wallet = wallet + o.votes where id = o.user_id;
  return o;
end $$;

create or replace function public.cancel_order(p_order text)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.orders set status = 'cancelled'
   where id = p_order and status = 'pending' and (user_id = auth.uid() or public.is_admin());
  if not found then raise exception 'Pesanan tidak bisa dibatalkan'; end if;
end $$;

-- ---------------------------------------------------------------------
-- RPC: VOTING & KODE BALLOT
-- ---------------------------------------------------------------------
create or replace function public.cast_vote(p_candidate uuid, p_qty int)
returns integer language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_event text; v_ends timestamptz; v_wallet int;
begin
  if v_uid is null then raise exception 'Silakan login terlebih dahulu'; end if;
  if p_qty is null or p_qty < 1 then raise exception 'Jumlah suara tidak valid'; end if;

  select c.event_id, e.ends_at into v_event, v_ends
    from public.candidates c join public.events e on e.id = c.event_id
   where c.id = p_candidate for update of c;
  if not found then raise exception 'Kandidat tidak ditemukan'; end if;
  if v_ends <= now() then raise exception 'Voting untuk event ini sudah ditutup'; end if;

  update public.profiles set wallet = wallet - p_qty
   where id = v_uid and wallet >= p_qty returning wallet into v_wallet;
  if not found then raise exception 'Saldo suara tidak cukup'; end if;

  update public.candidates set votes = votes + p_qty where id = p_candidate;
  insert into public.votes (user_id, event_id, candidate_id, qty) values (v_uid, v_event, p_candidate, p_qty);
  return v_wallet;
end $$;

create or replace function public.redeem_code(p_code text)
returns integer language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); c public.ballot_codes;
begin
  if v_uid is null then raise exception 'Silakan login terlebih dahulu'; end if;
  select * into c from public.ballot_codes where code = upper(trim(p_code)) for update;
  if not found then raise exception 'Kode tidak ditemukan. Periksa kembali penulisannya.'; end if;
  if c.used_at is not null then raise exception 'Kode ini sudah pernah ditukarkan'; end if;
  update public.ballot_codes set used_by = v_uid, used_at = now() where code = c.code;
  update public.profiles set wallet = wallet + c.votes where id = v_uid;
  return c.votes;
end $$;

-- Pendukung teratas per event (nama disamarkan: "Nadia P.")
create or replace function public.event_supporters(p_event text)
returns table(name text, total bigint) language sql stable security definer set search_path = public as $$
  select split_part(p.full_name,' ',1) ||
         case when position(' ' in p.full_name) > 0
              then ' ' || left(split_part(p.full_name,' ',2),1) || '.' else '' end,
         sum(v.qty)
    from public.votes v join public.profiles p on p.id = v.user_id
   where v.event_id = p_event
   group by p.id, p.full_name
   order by 2 desc limit 5;
$$;

-- ---------------------------------------------------------------------
-- RPC: ADMIN
-- ---------------------------------------------------------------------
create or replace function public.admin_generate_codes(p_n int, p_votes int, p_source text default 'Generate admin')
returns setof text language plpgsql security definer set search_path = public as $$
declare i int; v text;
begin
  if not public.is_admin() then raise exception 'Khusus admin'; end if;
  if p_n < 1 or p_n > 100 or p_votes < 1 then raise exception 'Parameter tidak valid'; end if;
  for i in 1..p_n loop
    v := public.gen_ballot_code();
    insert into public.ballot_codes (code, votes, source) values (v, p_votes, coalesce(p_source,'Generate admin'));
    return next v;
  end loop;
end $$;

create or replace function public.admin_set_role(p_user uuid, p_role text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Khusus admin'; end if;
  if p_role not in ('user','admin') then raise exception 'Role tidak valid'; end if;
  if p_user = auth.uid() and p_role <> 'admin' then raise exception 'Tidak bisa menurunkan role sendiri'; end if;
  update public.profiles set role = p_role where id = p_user;
end $$;

create or replace function public.admin_reset_votes(p_event text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Khusus admin'; end if;
  update public.candidates set votes = 0 where event_id = p_event;
  delete from public.votes where event_id = p_event;
end $$;

create or replace function public.admin_stats()
returns json language plpgsql stable security definer set search_path = public as $$
declare r json;
begin
  if not public.is_admin() then raise exception 'Khusus admin'; end if;
  select json_build_object(
    'revenue',          coalesce((select sum(total) from orders where status='paid'),0),
    'revenue_products', coalesce((select sum(i.price*i.qty) from order_items i join orders o on o.id=i.order_id where o.status='paid' and i.item_type='product'),0),
    'revenue_ballots',  coalesce((select sum(i.price*i.qty) from order_items i join orders o on o.id=i.order_id where o.status='paid' and i.item_type<>'product'),0),
    'orders_paid',      (select count(*) from orders where status='paid'),
    'orders_total',     (select count(*) from orders),
    'votes_total',      coalesce((select sum(votes) from candidates),0),
    'votes_cast',       coalesce((select sum(qty) from votes),0),
    'users',            (select count(*) from profiles),
    'codes_active',     (select count(*) from ballot_codes where used_at is null)
  ) into r;
  return r;
end $$;

-- ---------------------------------------------------------------------
-- ROW LEVEL SECURITY
-- ---------------------------------------------------------------------
alter table public.profiles     enable row level security;
alter table public.events       enable row level security;
alter table public.candidates   enable row level security;
alter table public.packages     enable row level security;
alter table public.products     enable row level security;
alter table public.orders       enable row level security;
alter table public.order_items  enable row level security;
alter table public.ballot_codes enable row level security;
alter table public.votes        enable row level security;

do $$
declare t text;
begin
  -- hapus policy lama agar file ini bisa dijalankan ulang
  for t in select format('drop policy if exists %I on %I.%I', policyname, schemaname, tablename)
             from pg_policies where schemaname = 'public'
              and tablename in ('profiles','events','candidates','packages','products','orders','order_items','ballot_codes','votes')
  loop execute t; end loop;
end $$;

-- katalog publik: semua orang boleh lihat, hanya admin boleh ubah
create policy "public read"  on public.events     for select using (true);
create policy "admin write"  on public.events     for all using (public.is_admin()) with check (public.is_admin());
create policy "public read"  on public.candidates for select using (true);
create policy "admin write"  on public.candidates for all using (public.is_admin()) with check (public.is_admin());
create policy "public read"  on public.packages   for select using (active or public.is_admin());
create policy "admin write"  on public.packages   for all using (public.is_admin()) with check (public.is_admin());
create policy "public read"  on public.products   for select using (active or public.is_admin());
create policy "admin write"  on public.products   for all using (public.is_admin()) with check (public.is_admin());

-- data pribadi: pemilik atau admin
create policy "own or admin" on public.profiles    for select using (id = auth.uid() or public.is_admin());
create policy "own update"   on public.profiles    for update using (id = auth.uid()) with check (id = auth.uid());
create policy "own or admin" on public.orders      for select using (user_id = auth.uid() or public.is_admin());
create policy "own or admin" on public.order_items for select using (
  exists (select 1 from public.orders o where o.id = order_id and (o.user_id = auth.uid() or public.is_admin())));
create policy "own or admin" on public.votes       for select using (user_id = auth.uid() or public.is_admin());
create policy "admin read"   on public.ballot_codes for select using (public.is_admin() or used_by = auth.uid());

-- Kolom role & wallet tidak boleh diubah langsung dari browser
revoke update on public.profiles from anon, authenticated;
grant  update (full_name, contact, campus) on public.profiles to authenticated;
-- Tidak ada INSERT langsung untuk orders/votes/ballot_codes: semua lewat RPC
revoke insert, update, delete on public.orders, public.order_items, public.votes, public.ballot_codes from anon, authenticated;

revoke execute on function public.gen_ballot_code() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- REALTIME (klasemen update langsung)
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='candidates') then
    execute 'alter publication supabase_realtime add table public.candidates';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- DATA CONTOH (hanya jika masih kosong)
-- ---------------------------------------------------------------------
insert into public.packages (id, votes, price, tag, sort) values
  ('B1',1,2000,null,1), ('B10',10,19000,null,2), ('B25',25,45000,null,3),
  ('B50',50,85000,'Populer',4), ('B100',100,160000,'Paling Hemat',5)
on conflict (id) do nothing;

insert into public.products (id, name, category, price, votes, emoji, sort) values
  ('P1','Paket Data 10 GB / 30 hari','Paket Data',35000,5,'📶',1),
  ('P2','Paket Data 25 GB / 30 hari','Paket Data',65000,12,'📡',2),
  ('P3','Paket Data Unlimited Kampus','Paket Data',99000,20,'🚀',3),
  ('P4','Tumbler AJAK MAIN 500 ml','Merchandise',55000,10,'🥤',4),
  ('P5','Totebag Kanvas Kampus','Merchandise',45000,8,'👜',5),
  ('P6','Kaos Official AJAK MAIN','Merchandise',99000,20,'👕',6),
  ('P7','Hoodie AJAK MAIN Edisi 2026','Merchandise',189000,40,'🧥',7),
  ('P8','Snack Box Begadang','Kebutuhan Kampus',25000,3,'🍪',8),
  ('P9','Paket Alat Tulis Ujian','Kebutuhan Kampus',30000,4,'✏️',9)
on conflict (id) do nothing;

do $$
begin
  if not exists (select 1 from public.events) then
    insert into public.events (id, title, org, description, emoji, grad, ends_at) values
      ('duta-kampus','Duta Kampus Surabaya 2026','AJAK MAIN × Forum BEM Surabaya',
       'Pilih Duta Kampus yang akan mewakili mahasiswa Surabaya di berbagai kegiatan kampus dan komunitas sepanjang 2027.',
       '👑','linear-gradient(135deg,#3b1e77,#8e44ad)', now() + interval '14 days'),
      ('band-kampus','Band Kampus Terfavorit','AJAK MAIN Music Fest',
       'Band dengan suara terbanyak tampil sebagai opening act di AJAK MAIN Music Fest dan mendapat sesi rekaman gratis.',
       '🎸','linear-gradient(135deg,#c0392b,#f39c12)', now() + interval '7 days'),
      ('ukm-hits','UKM Paling Hits 2026','AJAK MAIN Community',
       'Komunitas dengan dukungan terbanyak mendapat dana kegiatan dan voucher event dari AJAK MAIN.',
       '🔥','linear-gradient(135deg,#0f766e,#22c55e)', now() + interval '21 days');

    insert into public.candidates (event_id, no, name, bio, color, votes) values
      ('duta-kampus','01','Nadia Putri Ramadhani','Teknik Informatika · Founder komunitas literasi digital','#E4002B',128),
      ('duta-kampus','02','Rafi Akbar Pratama','Manajemen · Ketua UKM Kewirausahaan','#FF6A13',110),
      ('duta-kampus','03','Salsabila Azzahra','Kedokteran · Relawan kesehatan desa','#8A0B3C',98),
      ('duta-kampus','04','Dimas Arya Wicaksono','Teknik Sipil · Atlet basket kampus','#FF0A54',84),
      ('duta-kampus','05','Aurelia Kirana','Ilmu Komunikasi · Content creator kampus','#C8102E',119),
      ('duta-kampus','06','Bagas Satria Nugraha','Teknik Elektro · Juara lomba robotik nasional','#2B2B35',72),
      ('band-kampus','01','Senja di Keputih','Indie folk · ITS','#E4002B',231),
      ('band-kampus','02','Arek Kampus','Pop punk · UNAIR','#FF6A13',204),
      ('band-kampus','03','Gelombang Biru','Alternative rock · UNESA','#8A0B3C',168),
      ('band-kampus','04','Teras Kopi','Akustik · UPN Veteran Jatim','#FF0A54',142),
      ('ukm-hits','01','UKM Fotografi','Hunting, pameran, dan kelas fotografi','#C8102E',61),
      ('ukm-hits','02','UKM E-Sport','Turnamen dan sparring rutin','#2B2B35',80),
      ('ukm-hits','03','UKM Pecinta Alam','Pendakian & konservasi','#E4002B',54),
      ('ukm-hits','04','UKM Paduan Suara','Juara festival paduan suara','#FF6A13',49),
      ('ukm-hits','05','UKM Robotika','Riset & kompetisi robot','#8A0B3C',57);
  end if;
end $$;

insert into public.ballot_codes (code, votes, source) values
  ('AJM-DEMO-2026', 15, 'Kode demo'),
  ('AJM-KAOS-0001', 20, 'Label Kaos Official')
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
-- AKUN DEMO (admin & user) — bisa langsung login tanpa verifikasi email
--   admin@ajakmain.id / Admin#2026   (role admin)
--   user@ajakmain.id  / User#2026    (role user, saldo awal 30 suara)
-- ---------------------------------------------------------------------
do $$
declare
  acc record; v_id uuid;
begin
  for acc in select * from (values
      ('admin@ajakmain.id','Admin#2026','Admin Inlife','admin',0),
      ('user@ajakmain.id','User#2026','Pengguna Demo','user',30)
    ) as t(email, pass, full_name, role, wallet)
  loop
    select id into v_id from auth.users where email = acc.email;
    if v_id is null then
      v_id := gen_random_uuid();
      insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                              raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                              confirmation_token, email_change, email_change_token_new, recovery_token)
      values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', acc.email,
              extensions.crypt(acc.pass, extensions.gen_salt('bf')), now(),
              '{"provider":"email","providers":["email"]}'::jsonb,
              jsonb_build_object('full_name', acc.full_name, 'campus', 'Demo'),
              now(), now(), '', '', '', '');
      insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
      values (gen_random_uuid(), v_id, v_id::text,
              jsonb_build_object('sub', v_id::text, 'email', acc.email, 'email_verified', true),
              'email', now(), now(), now());
    end if;
    update public.profiles set role = acc.role, wallet = greatest(wallet, acc.wallet), full_name = acc.full_name
     where id = v_id;
  end loop;
end $$;
