// Vercel Serverless Function — POST /api/rpc  { fn, args }  (Authorization: Bearer <token>)
// Daftar putih fungsi database + autentikasi token sesi.
let pool;
function query(text, params) {
  if (!pool) {
    if (!process.env.DATABASE_URL) throw new Error('DATABASE_URL belum diset di Vercel');
    const { Pool } = require('pg');
    pool = new Pool({ connectionString: process.env.DATABASE_URL, max: 3, idleTimeoutMillis: 10000 });
  }
  return pool.query(text, params);
}

// nama: [jenis_auth, fungsi_sql, nama_argumen]
//  public   → tanpa login
//  optional → id user dikirim jika login (boleh null)
//  user     → wajib login; id user selalu argumen pertama
//  token    → menerima token mentah (logout)
const FN = {
  catalog:                ['optional', 'catalog', []],
  event_supporters:       ['public',   'event_supporters', ['event']],
  register:               ['public',   'auth_register', ['email', 'password', 'full_name', 'contact', 'campus']],
  login:                  ['public',   'auth_login', ['email', 'password']],
  logout:                 ['token',    'auth_logout', []],
  me:                     ['user',     'me', []],
  update_profile:         ['user',     'update_profile', ['full_name', 'contact', 'campus']],
  create_order:           ['user',     'create_order', ['items']],
  get_order:              ['user',     'get_order', ['order']],
  my_orders:              ['user',     'my_orders', []],
  my_votes:               ['user',     'my_votes', []],
  set_order_method:       ['user',     'set_order_method', ['order', 'method']],
  pay_order:              ['user',     'pay_order', ['order', 'method']],
  cancel_order:           ['user',     'cancel_order', ['order']],
  cast_vote:              ['user',     'cast_vote', ['candidate', 'qty']],
  redeem_code:            ['user',     'redeem_code', ['code']],
  admin_dashboard:        ['user',     'admin_dashboard', []],
  admin_generate_codes:   ['user',     'admin_generate_codes', ['n', 'votes', 'source']],
  admin_set_role:         ['user',     'admin_set_role', ['user', 'role']],
  admin_reset_votes:      ['user',     'admin_reset_votes', ['event']],
  admin_add_event:        ['user',     'admin_add_event', ['title', 'org', 'description', 'days']],
  admin_set_event_end:    ['user',     'admin_set_event_end', ['event', 'mode']],
  admin_delete_event:     ['user',     'admin_delete_event', ['event']],
  admin_add_candidate:    ['user',     'admin_add_candidate', ['event', 'name', 'bio', 'color']],
  admin_delete_candidate: ['user',     'admin_delete_candidate', ['candidate']],
  admin_update_product:   ['user',     'admin_update_product', ['product', 'price', 'votes', 'active']],
};

function send(res, status, obj) {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(obj));
}

class BadRequest extends Error {}

function readArgs(names, args) {
  return names.map((k) => {
    let v = args[k];
    if (k === 'items') {
      if (!Array.isArray(v)) throw new BadRequest('Keranjang tidak valid');
      return JSON.stringify(v);
    }
    if (v === undefined) return null;
    if (v !== null && typeof v === 'object') throw new BadRequest('Argumen tidak valid: ' + k);
    if (typeof v === 'string' && v.length > 500) throw new BadRequest('Argumen terlalu panjang: ' + k);
    return v;
  });
}

async function readBody(req) {
  if (req.body && typeof req.body === 'object') return req.body;
  if (typeof req.body === 'string') return JSON.parse(req.body || '{}');
  const chunks = []; let size = 0;
  for await (const c of req) { size += c.length; if (size > 100000) throw new BadRequest('Body terlalu besar'); chunks.push(c); }
  return JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
}

function createHandler(query) {
  return async function handler(req, res) {
    res.setHeader('Access-Control-Allow-Origin', process.env.ALLOW_ORIGIN || '*');
    res.setHeader('Access-Control-Allow-Methods', 'POST, GET, OPTIONS');
    res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
    if (req.method === 'OPTIONS') { res.statusCode = 204; return res.end(); }
    if (req.method === 'GET') return send(res, 200, { ok: true, service: 'ajakmain-voting-api' });
    if (req.method !== 'POST') return send(res, 405, { error: 'Method not allowed' });

    try {
      const body = await readBody(req);
      const spec = FN[body && body.fn];
      if (!spec) return send(res, 404, { error: 'Fungsi tidak dikenal' });
      const [auth, sqlFn, names] = spec;
      const token = String(req.headers.authorization || '').replace(/^Bearer\s+/i, '').trim();
      const vals = readArgs(names, (body.args && typeof body.args === 'object') ? body.args : {});

      let params;
      if (auth === 'public') params = vals;
      else if (auth === 'token') {
        if (!token) return send(res, 200, { data: true });
        params = [token];
      } else {
        let uid = null;
        if (token) {
          const r = await query('select session_uid($1) as uid', [token]);
          uid = (r.rows[0] && r.rows[0].uid) || null;
        }
        if (auth === 'user' && !uid) return send(res, 401, { error: 'Sesi berakhir, silakan masuk lagi' });
        params = [uid, ...vals];
      }
      const ph = params.map((_, i) => '$' + (i + 1)).join(', ');
      const r = await query(`select to_json(${sqlFn}(${ph})) as data`, params);
      return send(res, 200, { data: r.rows[0] ? r.rows[0].data : null });
    } catch (e) {
      if (e instanceof BadRequest || e instanceof SyntaxError) return send(res, 400, { error: e.message });
      // P0001 = RAISE EXCEPTION dari fungsi kita → pesannya ramah pengguna
      if (e && e.code === 'P0001') return send(res, 400, { error: e.message });
      // 22xxx / 23xxx = input tidak valid (uuid salah, angka di luar batas, dll.)
      if (e && /^2[23]/.test(String(e.code))) return send(res, 400, { error: 'Data yang dikirim tidak valid' });
      console.error(e);
      return send(res, 500, { error: 'Terjadi kesalahan di server' });
    }
  };
}


module.exports = createHandler(query);
module.exports.createHandler = createHandler;
