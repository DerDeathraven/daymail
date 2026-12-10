// Chromium sends every outbound connection through this proxy, including redirects.
// Connect to the checked DNS answer itself to keep the check valid through the TLS handshake.
import http from 'node:http';
import net from 'node:net';
import { lookup } from 'node:dns/promises';

const reserved = new net.BlockList();
for (const [prefix, bits] of [
  ['0.0.0.0',8], ['10.0.0.0',8], ['100.64.0.0',10], ['127.0.0.0',8],
  ['169.254.0.0',16], ['172.16.0.0',12], ['192.0.0.0',24], ['192.0.2.0',24],
  ['192.88.99.0',24], ['192.168.0.0',16], ['198.18.0.0',15], ['198.51.100.0',24],
  ['203.0.113.0',24], ['224.0.0.0',4], ['240.0.0.0',4],
]) reserved.addSubnet(prefix, bits, 'ipv4');

export function publicURL(value) {
  try {
    const url = new URL(value);
    return url.protocol === 'https:' && !url.username && !url.password && !url.port &&
      /^[a-z0-9.-]+$/i.test(url.hostname) && url.hostname.includes('.') &&
      !net.isIP(url.hostname) && !/\.(?:localhost|local|internal|test|invalid|onion|home\.arpa)\.?$/i.test(url.hostname);
  } catch { return false; }
}

export function publicAddress(address) {
  return net.isIPv4(address) && !reserved.check(address, 'ipv4');
}

export async function makeProxy({offline = false} = {}) {
  const sockets = new Set();
  const proxy = http.createServer((_, res) => { res.writeHead(403); res.end(); });
  proxy.on('connection', socket => {
    sockets.add(socket);
    socket.on('error', () => socket.destroy());
    socket.on('close', () => sockets.delete(socket));
  });
  proxy.on('connect', async (req, downstream, initial) => {
    try {
      if (offline || !/^[a-z0-9.-]+:443$/i.test(req.url) || !publicURL('https://' + req.url)) {
        downstream.destroy(); return;
      }
      const hostname = req.url.slice(0, -4);
      const answers = await lookup(hostname, {family: 4, all: true});
      if (downstream.destroyed || !answers.length || !answers.every(a => publicAddress(a.address))) {
        downstream.destroy(); return;
      }
      const upstream = net.connect({host: answers[0].address, port: 443});
      upstream.setTimeout(60_000, () => upstream.destroy());
      upstream.on('error', () => downstream.destroy());
      downstream.once('close', () => upstream.destroy());
      upstream.once('connect', () => {
        downstream.write('HTTP/1.1 200 Connection Established\r\n\r\n');
        if (initial.length) upstream.write(initial);
        downstream.pipe(upstream).pipe(downstream);
      });
    } catch { downstream.destroy(); }
  });
  await new Promise((resolve, reject) => {
    proxy.once('error', reject);
    proxy.listen(0, '127.0.0.1', resolve);
  });
  return {server: 'http://127.0.0.1:' + proxy.address().port, close() {
    for (const socket of sockets) socket.destroy();
    proxy.close();
  }};
}
