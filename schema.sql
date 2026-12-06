-- =====================================================================
--  AJAK MAIN Voting — skema database PostgreSQL (Neon)
--  Jalankan seluruh file ini sekali di Neon → SQL Editor → Run.
--  Aman dijalankan ulang (IF NOT EXISTS / CREATE OR REPLACE; data contoh
--  hanya diisi jika masih kosong).
--
--  Semua logika bisnis ada di fungsi PostgreSQL di bawah. API serverless
--  (api/rpc.js) hanya:
--    1. mencocokkan token sesi → id user (session_uid)
--    2. memanggil fungsi yang ada di daftar putih, dengan id user tsb.
--  Saldo suara TIDAK bisa diubah dari browser; hanya lewat:
--    create_order → pay_order → (saldo +)   |   redeem_code (saldo +)
--    cast_vote (saldo −, suara kandidat +)
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- TABEL
-- ---------------------------------------------------------------------
create table if not exists users (
  id             uuid primary key default gen_random_uuid(),
  email          text not null unique,
  password_hash  text not null,
  full_name      text not null default '',
  contact        text not null default '',
  campus         text not null default '',
  role           text not null default 'user' check (role in ('user','admin')),
  wallet         integer not null default 0 check (wallet >= 0),
  created_at     timestamptz not null default now()
);

create table if not exists sessions (
  token_hash  text primary key,
  user_id     uuid not null references users(id) on delete cascade,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '30 days'
);
create index if not exists sessions_user_idx on sessions(user_id);

create table if not exists events (
  id           text primary key,
  title        text not null,
  org          text not null default '',
  description  text not null default '',
  ends_at      timestamptz not null,
  created_at   timestamptz not null default now()
);

create table if not exists candidates (
  id          uuid primary key default gen_random_uuid(),
  event_id    text not null references events(id) on delete cascade,
  no          text not null default '01',
  name        text not null,
  bio         text not null default '',
  color       text not null default '#E4002B',
  votes       integer not null default 0 check (votes >= 0),
  created_at  timestamptz not null default now()
);
create index if not exists candidates_event_idx on candidates(event_id);

create table if not exists packages (
  id      text primary key,
  votes   integer not null check (votes > 0),
  price   integer not null check (price >= 0),
  tag     text,
  sort    integer not null default 0,
  active  boolean not null default true
);

create table if not exists products (
  id        text primary key,
  name      text not null,
  category  text not null default 'Lainnya',
  price     integer not null check (price >= 0),
  votes     integer not null default 0 check (votes >= 0),
  sort      integer not null default 0,
  active    boolean not null default true
);

create table if not exists orders (
  id          text primary key,
  user_id     uuid not null references users(id) on delete cascade,
  total       integer not null default 0,
  votes       integer not null default 0,
  status      text not null default 'pending' check (status in ('pending','paid','cancelled','expired')),
  method      text,
  code        text,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '15 minutes',
  paid_at     timestamptz
);
create index if not exists orders_user_idx on orders(user_id, created_at desc);

create table if not exists order_items (
  id         bigserial primary key,
  order_id   text not null references orders(id) on delete cascade,
  item_type  text not null check (item_type in ('product','ballot','custom')),
  ref        text not null,
  name       text not null,
  price      integer not null,
  votes      integer not null,
  qty        integer not null check (qty > 0)
);
create index if not exists order_items_order_idx on order_items(order_id);

create table if not exists ballot_codes (
  code        text primary key,
  votes       integer not null check (votes > 0),
  source      text not null default '',
  used_by     uuid references users(id) on delete set null,
  used_at     timestamptz,
  created_at  timestamptz not null default now()
);

create table if not exists votes (
  id            bigserial primary key,
  user_id       uuid not null references users(id) on delete cascade,
  event_id      text not null references events(id) on delete cascade,
  candidate_id  uuid not null references candidates(id) on delete cascade,
  qty           integer not null check (qty > 0),
  created_at    timestamptz not null default now()
);
create index if not exists votes_user_idx  on votes(user_id, created_at desc);
create index if not exists votes_event_idx on votes(event_id);

-- ---------------------------------------------------------------------
-- HELPER
-- ---------------------------------------------------------------------
create or replace function is_admin(p_uid uuid) returns boolean language sql stable as $$
  select exists (select 1 from users where id = p_uid and role = 'admin');
$$;

create or replace function require_admin(p_uid uuid) returns void language plpgsql as $$
begin
  if not is_admin(p_uid) then raise exception 'Khusus admin'; end if;
end $$;

create or replace function gen_ballot_code() returns text language plpgsql volatile as $$
declare a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; s text; i int;
begin
  loop
    s := '';
    for i in 1..8 loop
      s := s || substr(a, 1 + floor(random()*32)::int, 1);
      if i = 4 then s := s || '-'; end if;
    end loop;
    s := 'AJM-' || s;
    exit when not exists (select 1 from ballot_codes where code = s);
  end loop;
  return s;
end $$;

create or replace function user_json(p_uid uuid) returns json language sql stable as $$
  select json_build_object('id',id,'email',email,'full_name',full_name,'contact',contact,
                           'campus',campus,'role',role,'wallet',wallet,'created_at',created_at)
    from users where id = p_uid;
$$;

-- ---------------------------------------------------------------------
-- AUTH (email + password, bcrypt via pgcrypto; token sesi disimpan sebagai hash)
-- ---------------------------------------------------------------------
create or replace function new_session(p_uid uuid) returns json language plpgsql as $$
declare v_token text := encode(gen_random_bytes(32), 'hex');
begin
  delete from sessions where user_id = p_uid and expires_at < now();
  insert into sessions (token_hash, user_id) values (encode(digest(v_token,'sha256'),'hex'), p_uid);
  return json_build_object('token', v_token, 'user', user_json(p_uid));
end $$;

create or replace function auth_register(p_email text, p_password text, p_full_name text, p_contact text, p_campus text)
returns json language plpgsql as $$
declare v_email text := lower(trim(p_email)); v_id uuid;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Format email tidak valid'; end if;
  if length(coalesce(p_password,'')) < 6 then raise exception 'Password minimal 6 karakter'; end if;
  if length(trim(coalesce(p_full_name,''))) < 2 then raise exception 'Nama wajib diisi'; end if;
  if exists (select 1 from users where email = v_email) then raise exception 'Email sudah terdaftar, silakan masuk'; end if;
  insert into users (email, password_hash, full_name, contact, campus)
  values (v_email, crypt(p_password, gen_salt('bf', 10)), left(trim(p_full_name),60),
          left(coalesce(trim(p_contact),''),30), left(coalesce(trim(p_campus),''),60))
  returning id into v_id;
  return new_session(v_id);
end $$;

create or replace function auth_login(p_email text, p_password text) returns json language plpgsql as $$
declare v_id uuid;
begin
  select id into v_id from users
   where email = lower(trim(p_email)) and password_hash = crypt(coalesce(p_password,''), password_hash);
  if v_id is null then raise exception 'Email atau password salah'; end if;
  return new_session(v_id);
end $$;

create or replace function session_uid(p_token text) returns uuid language sql stable as $$
  select user_id from sessions
   where token_hash = encode(digest(coalesce(p_token,''),'sha256'),'hex') and expires_at > now();
$$;

create or replace function auth_logout(p_token text) returns boolean language sql as $$
  delete from sessions where token_hash = encode(digest(coalesce(p_token,''),'sha256'),'hex') returning true;
$$;

create or replace function me(p_uid uuid) returns json language sql stable as $$ select user_json(p_uid); $$;

create or replace function update_profile(p_uid uuid, p_full_name text, p_contact text, p_campus text)
returns json language plpgsql as $$
begin
  if length(trim(coalesce(p_full_name,''))) < 2 then raise exception 'Nama wajib diisi'; end if;
  update users set full_name = left(trim(p_full_name),60), contact = left(coalesce(trim(p_contact),''),30),
                   campus = left(coalesce(trim(p_campus),''),60)
   where id = p_uid;
  return user_json(p_uid);
end $$;

-- ---------------------------------------------------------------------
-- KATALOG (publik)
-- ---------------------------------------------------------------------
create or replace function catalog(p_uid uuid default null) returns json language sql stable as $$
  select json_build_object(
    'events', coalesce((select json_agg(json_build_object(
        'id',e.id,'title',e.title,'org',e.org,'description',e.description,'ends_at',e.ends_at,'created_at',e.created_at,
        'candidates', coalesce((select json_agg(json_build_object('id',c.id,'event_id',c.event_id,'no',c.no,'name',c.name,
                                 'bio',c.bio,'color',c.color,'votes',c.votes) order by c.no)
                                from candidates c where c.event_id = e.id), '[]'::json))
        order by e.created_at, e.id) from events e), '[]'::json),
    'packages', coalesce((select json_agg(p order by p.sort) from packages p where p.active or is_admin(p_uid)), '[]'::json),
    'products', coalesce((select json_agg(p order by p.sort) from products p where p.active or is_admin(p_uid)), '[]'::json),
    'server_time', now()
  );
$$;

create or replace function event_supporters(p_event text) returns json language sql stable as $$
  select coalesce(json_agg(json_build_object('name', n, 'total', t)), '[]'::json) from (
    select split_part(u.full_name,' ',1) ||
           case when position(' ' in u.full_name) > 0
                then ' ' || left(split_part(u.full_name,' ',2),1) || '.' else '' end as n,
           sum(v.qty) as t
      from votes v join users u on u.id = v.user_id
     where v.event_id = p_event
     group by u.id, u.full_name
     order by 2 desc limit 5) s;
$$;

-- ---------------------------------------------------------------------
-- PESANAN & PEMBAYARAN
-- ---------------------------------------------------------------------
-- p_items: [{"type":"product|ballot|custom","ref":"P1","qty":2}, ...]
create or replace function create_order(p_uid uuid, p_items jsonb) returns text language plpgsql as $$
declare
  v_id text; it jsonb; v_qty int; v_name text; v_price int; v_votes int;
  v_total int := 0; v_sum int := 0;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Keranjang masih kosong';
  end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'Terlalu banyak item dalam satu pesanan'; end if;

  v_id := 'INV-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));
  insert into orders (id, user_id) values (v_id, p_uid);

  for it in select * from jsonb_array_elements(p_items) loop
    v_qty := case when (it->>'qty') ~ '^\d{1,4}$' then (it->>'qty')::int end;
    if v_qty is null or v_qty < 1 or v_qty > 1000 then raise exception 'Jumlah item tidak valid'; end if;

    if it->>'type' = 'product' then
      select name, price, votes into v_name, v_price, v_votes from products where id = it->>'ref' and active;
    elsif it->>'type' = 'ballot' then
      select 'Paket ' || votes || ' Suara', price, votes into v_name, v_price, v_votes from packages where id = it->>'ref' and active;
    elsif it->>'type' = 'custom' then
      select 'Ballot Satuan', 2000, 1 into v_name, v_price, v_votes;
    else
      raise exception 'Tipe item tidak dikenal';
    end if;
    if not found then raise exception 'Item % tidak tersedia', coalesce(it->>'ref','?'); end if;

    insert into order_items (order_id, item_type, ref, name, price, votes, qty)
    values (v_id, it->>'type', coalesce(it->>'ref','custom'), v_name, v_price, v_votes, v_qty);
    v_total := v_total + v_price * v_qty;
    v_sum   := v_sum   + v_votes * v_qty;
  end loop;

  update orders set total = v_total, votes = v_sum where id = v_id;
  return v_id;
end $$;

create or replace function order_json(p_order text) returns json language sql stable as $$
  select json_build_object('id',o.id,'user_id',o.user_id,'total',o.total,'votes',o.votes,'status',o.status,
           'method',o.method,'code',o.code,'created_at',o.created_at,'expires_at',o.expires_at,'paid_at',o.paid_at,
           'buyer', json_build_object('full_name',u.full_name,'email',u.email),
           'items', coalesce((select json_agg(json_build_object('item_type',i.item_type,'ref',i.ref,'name',i.name,
                       'price',i.price,'votes',i.votes,'qty',i.qty) order by i.id) from order_items i where i.order_id=o.id),'[]'::json))
    from orders o join users u on u.id = o.user_id where o.id = p_order;
$$;

create or replace function get_order(p_uid uuid, p_order text) returns json language plpgsql stable as $$
declare v_owner uuid;
begin
  select user_id into v_owner from orders where id = p_order;
  if v_owner is null or (v_owner <> p_uid and not is_admin(p_uid)) then return null; end if;
  return order_json(p_order);
end $$;

create or replace function my_orders(p_uid uuid) returns json language sql stable as $$
  select coalesce(json_agg(order_json(id) order by created_at desc), '[]'::json)
    from (select id, created_at from orders where user_id = p_uid order by created_at desc limit 50) s;
$$;

create or replace function set_order_method(p_uid uuid, p_order text, p_method text) returns boolean language sql as $$
  update orders set method = left(p_method, 30)
   where id = p_order and user_id = p_uid and status = 'pending' returning true;
$$;

-- Simulasi pembayaran berhasil. Di produksi dipanggil oleh webhook payment
-- gateway (Midtrans/Xendit) setelah verifikasi signature, bukan dari browser.
create or replace function pay_order(p_uid uuid, p_order text, p_method text default null)
returns json language plpgsql as $$
declare o orders; v_code text; v_admin boolean := is_admin(p_uid);
begin
  select * into o from orders where id = p_order for update;
  if not found then raise exception 'Pesanan tidak ditemukan'; end if;
  if o.user_id <> p_uid and not v_admin then raise exception 'Tidak diizinkan'; end if;
  if o.status <> 'pending' then raise exception 'Pesanan sudah berstatus %', o.status; end if;
  if o.expires_at < now() and not v_admin then
    update orders set status = 'expired' where id = p_order;
    return order_json(p_order);
  end if;

  v_code := gen_ballot_code();
  insert into ballot_codes (code, votes, source, used_by, used_at)
  values (v_code, o.votes, 'Order ' || o.id, o.user_id, now());
  update orders set status = 'paid', paid_at = now(), code = v_code,
                    method = coalesce(nullif(p_method,''), method, 'QRIS')
   where id = p_order;
  update users set wallet = wallet + o.votes where id = o.user_id;
  return order_json(p_order);
end $$;

create or replace function cancel_order(p_uid uuid, p_order text) returns boolean language plpgsql as $$
begin
  update orders set status = 'cancelled'
   where id = p_order and status = 'pending' and (user_id = p_uid or is_admin(p_uid));
  if not found then raise exception 'Pesanan tidak bisa dibatalkan'; end if;
  return true;
end $$;

-- ---------------------------------------------------------------------
-- VOTING & KODE BALLOT
-- ---------------------------------------------------------------------
create or replace function cast_vote(p_uid uuid, p_candidate uuid, p_qty int) returns json language plpgsql as $$
declare v_event text; v_ends timestamptz; v_wallet int; v_votes int;
begin
  if p_qty is null or p_qty < 1 then raise exception 'Jumlah suara tidak valid'; end if;
  select c.event_id, e.ends_at into v_event, v_ends
    from candidates c join events e on e.id = c.event_id
   where c.id = p_candidate for update of c;
  if not found then raise exception 'Kandidat tidak ditemukan'; end if;
  if v_ends <= now() then raise exception 'Voting untuk event ini sudah ditutup'; end if;

  update users set wallet = wallet - p_qty where id = p_uid and wallet >= p_qty returning wallet into v_wallet;
  if not found then raise exception 'Saldo suara tidak cukup'; end if;

  update candidates set votes = votes + p_qty where id = p_candidate returning votes into v_votes;
  insert into votes (user_id, event_id, candidate_id, qty) values (p_uid, v_event, p_candidate, p_qty);
  return json_build_object('wallet', v_wallet, 'candidate_votes', v_votes);
end $$;

create or replace function my_votes(p_uid uuid) returns json language sql stable as $$
  select coalesce(json_agg(json_build_object('created_at',v.created_at,'event_id',v.event_id,'candidate_id',v.candidate_id,
            'qty',v.qty,'event_title',e.title,'candidate_name',c.name) order by v.created_at desc), '[]'::json)
    from (select * from votes where user_id = p_uid order by created_at desc limit 50) v
    join events e on e.id = v.event_id join candidates c on c.id = v.candidate_id;
$$;

create or replace function redeem_code(p_uid uuid, p_code text) returns int language plpgsql as $$
declare c ballot_codes;
begin
  select * into c from ballot_codes where code = upper(trim(p_code)) for update;
  if not found then raise exception 'Kode tidak ditemukan. Periksa kembali penulisannya.'; end if;
  if c.used_at is not null then raise exception 'Kode ini sudah pernah ditukarkan'; end if;
  update ballot_codes set used_by = p_uid, used_at = now() where code = c.code;
  update users set wallet = wallet + c.votes where id = p_uid;
  return c.votes;
end $$;

-- ---------------------------------------------------------------------
-- ADMIN
-- ---------------------------------------------------------------------
create or replace function admin_dashboard(p_uid uuid) returns json language plpgsql stable as $$
begin
  perform require_admin(p_uid);
  return json_build_object(
    'stats', json_build_object(
      'revenue',          coalesce((select sum(total) from orders where status='paid'),0),
      'revenue_products', coalesce((select sum(i.price*i.qty) from order_items i join orders o on o.id=i.order_id where o.status='paid' and i.item_type='product'),0),
      'revenue_ballots',  coalesce((select sum(i.price*i.qty) from order_items i join orders o on o.id=i.order_id where o.status='paid' and i.item_type<>'product'),0),
      'orders_paid',      (select count(*) from orders where status='paid'),
      'orders_total',     (select count(*) from orders),
      'votes_cast',       coalesce((select sum(qty) from votes),0),
      'users',            (select count(*) from users),
      'codes_active',     (select count(*) from ballot_codes where used_at is null)),
    'orders', coalesce((select json_agg(order_json(id) order by created_at desc)
                         from (select id, created_at from orders order by created_at desc limit 100) s), '[]'::json),
    'codes',  coalesce((select json_agg(json_build_object('code',code,'votes',votes,'source',source,'used_at',used_at) order by created_at desc)
                         from (select * from ballot_codes order by created_at desc limit 100) s), '[]'::json),
    'users',  coalesce((select json_agg(user_json(id) order by created_at desc)
                         from (select id, created_at from users order by created_at desc limit 200) s), '[]'::json)
  );
end $$;

create or replace function admin_generate_codes(p_uid uuid, p_n int, p_votes int, p_source text) returns json language plpgsql as $$
declare i int; v text; arr text[] := '{}';
begin
  perform require_admin(p_uid);
  if p_n < 1 or p_n > 100 or p_votes < 1 then raise exception 'Parameter tidak valid'; end if;
  for i in 1..p_n loop
    v := gen_ballot_code();
    insert into ballot_codes (code, votes, source) values (v, p_votes, left(coalesce(nullif(p_source,''),'Generate admin'),60));
    arr := arr || v;
  end loop;
  return to_json(arr);
end $$;

create or replace function admin_set_role(p_uid uuid, p_user uuid, p_role text) returns boolean language plpgsql as $$
begin
  perform require_admin(p_uid);
  if p_role not in ('user','admin') then raise exception 'Role tidak valid'; end if;
  if p_user = p_uid and p_role <> 'admin' then raise exception 'Tidak bisa menurunkan role sendiri'; end if;
  update users set role = p_role where id = p_user;
  return true;
end $$;

create or replace function admin_reset_votes(p_uid uuid, p_event text) returns boolean language plpgsql as $$
begin
  perform require_admin(p_uid);
  update candidates set votes = 0 where event_id = p_event;
  delete from votes where event_id = p_event;
  return true;
end $$;

create or replace function admin_add_event(p_uid uuid, p_title text, p_org text, p_description text, p_days int)
returns text language plpgsql as $$
declare v_id text;
begin
  perform require_admin(p_uid);
  if length(trim(coalesce(p_title,''))) < 3 then raise exception 'Judul event terlalu pendek'; end if;
  v_id := left(trim(both '-' from regexp_replace(lower(p_title), '[^a-z0-9]+', '-', 'g')), 40) || '-' || substr(md5(random()::text),1,4);
  insert into events (id, title, org, description, ends_at)
  values (v_id, left(p_title,80), left(coalesce(p_org,''),80), left(coalesce(p_description,''),300),
          now() + make_interval(days => greatest(1, least(coalesce(p_days,7), 365))));
  return v_id;
end $$;

create or replace function admin_set_event_end(p_uid uuid, p_event text, p_mode text) returns boolean language plpgsql as $$
begin
  perform require_admin(p_uid);
  if p_mode = 'close' then
    update events set ends_at = now() where id = p_event;
  elsif p_mode = 'extend7' then
    update events set ends_at = greatest(ends_at, now()) + interval '7 days' where id = p_event;
  else raise exception 'Mode tidak valid'; end if;
  return true;
end $$;

create or replace function admin_delete_event(p_uid uuid, p_event text) returns boolean language plpgsql as $$
begin perform require_admin(p_uid); delete from events where id = p_event; return true; end $$;

create or replace function admin_add_candidate(p_uid uuid, p_event text, p_name text, p_bio text, p_color text)
returns uuid language plpgsql as $$
declare v_id uuid; v_no int;
begin
  perform require_admin(p_uid);
  if not exists (select 1 from events where id = p_event) then raise exception 'Event tidak ditemukan'; end if;
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Nama kandidat wajib diisi'; end if;
  select count(*) + 1 into v_no from candidates where event_id = p_event;
  insert into candidates (event_id, no, name, bio, color)
  values (p_event, lpad(v_no::text, 2, '0'), left(p_name,60), left(coalesce(p_bio,''),120),
          case when p_color ~ '^#[0-9a-fA-F]{6}$' then p_color else '#E4002B' end)
  returning id into v_id;
  return v_id;
end $$;

create or replace function admin_delete_candidate(p_uid uuid, p_candidate uuid) returns boolean language plpgsql as $$
begin perform require_admin(p_uid); delete from candidates where id = p_candidate; return true; end $$;

create or replace function admin_update_product(p_uid uuid, p_product text, p_price int, p_votes int, p_active boolean)
returns boolean language plpgsql as $$
begin
  perform require_admin(p_uid);
  update products set price = greatest(0, p_price), votes = greatest(0, p_votes), active = p_active where id = p_product;
  if not found then raise exception 'Produk tidak ditemukan'; end if;
  return true;
end $$;

-- ---------------------------------------------------------------------
-- DATA CONTOH (hanya jika masih kosong)
-- ---------------------------------------------------------------------
insert into packages (id, votes, price, tag, sort) values
  ('B1',1,2000,null,1), ('B10',10,19000,null,2), ('B25',25,45000,null,3),
  ('B50',50,85000,'Populer',4), ('B100',100,160000,'Paling Hemat',5)
on conflict (id) do nothing;

insert into products (id, name, category, price, votes, sort) values
  ('P1','Paket Data 10 GB / 30 hari','Paket Data',35000,5,1),
  ('P2','Paket Data 25 GB / 30 hari','Paket Data',65000,12,2),
  ('P3','Paket Data Unlimited Kampus','Paket Data',99000,20,3),
  ('P4','Tumbler AJAK MAIN 500 ml','Merchandise',55000,10,4),
  ('P5','Totebag Kanvas Kampus','Merchandise',45000,8,5),
  ('P6','Kaos Official AJAK MAIN','Merchandise',99000,20,6),
  ('P7','Hoodie AJAK MAIN Edisi 2026','Merchandise',189000,40,7),
  ('P8','Snack Box Begadang','Kebutuhan Kampus',25000,3,8),
  ('P9','Paket Alat Tulis Ujian','Kebutuhan Kampus',30000,4,9)
on conflict (id) do nothing;

do $$
begin
  if not exists (select 1 from events) then
    insert into events (id, title, org, description, ends_at, created_at) values
      ('duta-kampus','Duta Kampus Surabaya 2026','AJAK MAIN × Forum BEM Surabaya',
       'Pilih Duta Kampus yang akan mewakili mahasiswa Surabaya di berbagai kegiatan kampus dan komunitas sepanjang 2027.',
       now() + interval '14 days', now()),
      ('band-kampus','Band Kampus Terfavorit','AJAK MAIN Music Fest',
       'Band dengan suara terbanyak tampil sebagai opening act di AJAK MAIN Music Fest dan mendapat sesi rekaman gratis.',
       now() + interval '7 days', now() + interval '1 second'),
      ('ukm-hits','UKM Paling Hits 2026','AJAK MAIN Community',
       'Komunitas dengan dukungan terbanyak mendapat dana kegiatan dan voucher event dari AJAK MAIN.',
       now() + interval '21 days', now() + interval '2 seconds');

    insert into candidates (event_id, no, name, bio, color, votes) values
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

insert into ballot_codes (code, votes, source) values
  ('AJM-DEMO-2026', 15, 'Kode demo'),
  ('AJM-KAOS-0001', 20, 'Label Kaos Official')
on conflict (code) do nothing;

-- Akun demo:
--   admin@ajakmain.id / Admin#2026   (role admin)
--   user@ajakmain.id  / User#2026    (role user, saldo awal 30 suara)
insert into users (email, password_hash, full_name, campus, role, wallet) values
  ('admin@ajakmain.id', crypt('Admin#2026', gen_salt('bf', 10)), 'Admin Inlife', 'Demo', 'admin', 0),
  ('user@ajakmain.id',  crypt('User#2026',  gen_salt('bf', 10)), 'Pengguna Demo', 'Demo', 'user', 30)
on conflict (email) do nothing;
