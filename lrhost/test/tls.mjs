// node test/tls.mjs <dir with cert.pem and key.pem> <https port> <http port> : what Tailscale Funnel does, on this machine only
import tls from 'node:tls';
import net from 'node:net';
import { readFileSync } from 'node:fs';
const [, , dir, from, to] = process.argv;
tls.createServer({ cert: readFileSync(dir + '/cert.pem'), key: readFileSync(dir + '/key.pem') }, a => {
  const b = net.connect(+to, '127.0.0.1');
  a.pipe(b).pipe(a);
  for (const s of [a, b]) s.on('error', () => { a.destroy(); b.destroy(); });
}).listen(+from, '127.0.0.1', () => console.log('https on', from));
