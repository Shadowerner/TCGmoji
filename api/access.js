const crypto = require('crypto');

const SUPABASE_URL = process.env.SUPABASE_URL;
const SERVICE_ROLE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY;
const IP_HASH_SECRET = process.env.IP_HASH_SECRET;

function json(res, status, body) {
  res.status(status).setHeader('Content-Type', 'application/json');
  res.end(JSON.stringify(body));
}

function getIp(req) {
  const forwarded = req.headers['x-forwarded-for'];
  if (forwarded) return String(forwarded).split(',')[0].trim();
  return String(req.headers['x-real-ip'] || req.socket?.remoteAddress || 'unknown').trim();
}

function hashIp(ip) {
  return crypto.createHmac('sha256', IP_HASH_SECRET).update(ip).digest('hex');
}

async function sb(path, options = {}) {
  const r = await fetch(`${SUPABASE_URL}${path}`, {
    ...options,
    headers: {
      apikey: SERVICE_ROLE_KEY,
      Authorization: `Bearer ${SERVICE_ROLE_KEY}`,
      'Content-Type': 'application/json',
      ...(options.headers || {})
    }
  });
  const text = await r.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch {}
  if (!r.ok) throw new Error(data?.message || data?.error_description || text || `Supabase ${r.status}`);
  return data;
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return json(res, 405, { ok: false, message: 'Method not allowed.' });
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY || !IP_HASH_SECRET) {
    return json(res, 500, { ok: false, message: 'Ban service is not configured.' });
  }

  try {
    const auth = String(req.headers.authorization || '');
    const token = auth.startsWith('Bearer ') ? auth.slice(7) : '';
    const ipHash = hashIp(getIp(req));

    // Même sans session, une IP bannie reste bloquée.
    const ipBans = await sb(`/rest/v1/banned_ips?ip_hash=eq.${encodeURIComponent(ipHash)}&select=ban_number&order=ban_number.desc&limit=1`);
    if (Array.isArray(ipBans) && ipBans.length) {
      return json(res, 200, { ok: true, banned: true, ban_number: ipBans[0].ban_number });
    }

    if (!token) return json(res, 200, { ok: true, banned: false });

    // Vérifie réellement le JWT auprès de Supabase Auth.
    const user = await sb('/auth/v1/user', {
      headers: {
        Authorization: `Bearer ${token}`
      }
    });
    if (!user?.id) return json(res, 200, { ok: true, banned: false });

    const uid = encodeURIComponent(user.id);
    const profiles = await sb(`/rest/v1/profiles?id=eq.${uid}&select=id,banned,ban_number&limit=1`);
    const profile = Array.isArray(profiles) ? profiles[0] : null;

    // Enregistre la dernière IP connue côté serveur.
    await sb(`/rest/v1/player_ips?on_conflict=user_id`, {
      method: 'POST',
      headers: { Prefer: 'resolution=merge-duplicates,return=minimal' },
      body: JSON.stringify({ user_id: user.id, ip_hash: ipHash, last_seen_at: new Date().toISOString() })
    });

    if (profile?.banned) {
      const bans = await sb(`/rest/v1/banned_ips?user_id=eq.${uid}&select=ban_number&order=ban_number.desc&limit=1`);
      return json(res, 200, {
        ok: true,
        banned: true,
        ban_number: profile.ban_number ?? bans?.[0]?.ban_number ?? null
      });
    }

    return json(res, 200, { ok: true, banned: false });
  } catch (e) {
    console.error(e);
    // Une panne du service IP ne doit pas transformer le jeu en bannissement.
    return json(res, 200, { ok: true, banned: false });
  }
};
