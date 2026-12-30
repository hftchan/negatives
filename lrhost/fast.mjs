// A quicker road for originals.
// The permanent address (Tailscale Funnel) enters the network next to the mini PC, so a device far away has one long, slow
// connection. A Cloudflare quick tunnel enters next to the device and is several times faster, but its address changes at every
// restart. So devices keep the permanent address, and a request for an original is sent on to the tunnel for as long as that works.
// The link that is handed out opens one photo for a few hours. The secret of the permanent address is never in it.
import { createHmac, timingSafeEqual } from 'node:crypto';

/** cfg: { status: address of cloudflared's own status page } */
export function fastRoute(cfg, secret, { every = 60e3, patience = 20e3, rest = 10 * 60e3, life = 6 * 3600e3 } = {}) {
  ({ every = every, patience = patience, rest = rest } = cfg);
  let base = '', off = 0, missed = 0;
  const given = new Map(); // device + photo -> { at, came, sig }: sent this way lately
  const key = (roll, name) => roll + '\n' + name;
  const sign = (until, k) => createHmac('sha256', secret).update('fast\n' + until + '\n' + k).digest('base64url');
  const link = (roll, name) => {
    const until = Date.now() + life, sig = sign(until, key(roll, name));
    return { sig, url: '/fast/' + sig + '?' + new URLSearchParams({ roll, name, until }) };
  };
  async function check() {
    let next = '';
    try {
      const { hostname } = await (await fetch(cfg.status + '/quicktunnel', { signal: AbortSignal.timeout(5000) })).json();
      const at = /^https?:/.test(hostname) ? hostname : 'https://' + hostname;
      // the whole way round: out to the tunnel and back in here
      if (hostname && (await fetch(at + link('', 'ping').url, { signal: AbortSignal.timeout(10000) })).status === 200) next = at;
    } catch {}
    if (next !== base) console.log(next ? 'originals: fast route on' : 'originals: fast route off, using the permanent address');
    base = next;
    for (const [k, g] of given) if (Date.now() - g.at > rest) given.delete(k);
  }
  setTimeout(check, 200).unref();
  setInterval(check, every).unref();
  return {
    /** where to send this device for this photo, or null: serve it here. goesOn: it asks for the rest of a photo it has a part of */
    offer(roll, name, device = '', goesOn = false) {
      const k = device + '\n' + key(roll, name), now = Date.now(), before = given.get(k);
      // The same device asks again, so the photo did not arrive. Nobody else can tell: the tunnel takes a whole photo from here
      // long before the device has it. From now on this one comes from here.
      // With a part of it in hand the tunnel did work and was only cut off, so it may go that way twice more.
      const again = before && now - before.at < rest ? before.again + 1 : 0;
      if (again && !(goesOn && before.came && again <= 2)) { before.at = now; return null; }
      if (!base || now < off) return null;
      const { sig, url } = link(roll, name), g = { at: now, came: false, sig, again };
      given.set(k, g);
      // nobody came for three in a row: this device or network cannot reach the tunnel
      setTimeout(() => { if (!g.came && ++missed >= 3) { missed = 0; off = Date.now() + rest; } }, patience).unref();
      return base + url;
    },
    mine: url => url.startsWith('/fast/'),
    open(url) {
      const u = URL.parse(url, 'http://x'), get = k => u?.searchParams.get(k) ?? '';
      const roll = get('roll'), name = get('name'), until = Number(get('until'));
      const got = Buffer.from(u?.pathname.slice(6) ?? ''), want = Buffer.from(sign(until, key(roll, name)));
      if (!(until > Date.now()) || got.length !== want.length || !timingSafeEqual(got, want)) return null;
      return { roll, name, sig: String(got), ping: !roll && name === 'ping' };
    },
    /** somebody came for it */
    follow(f, s) {
      const g = [...given.values()].find(g => g.sig === f.sig);
      missed = 0;
      if (!g) return;
      g.came = true;
      s.on('close', () => { g.at = Date.now(); });
    },
  };
}
