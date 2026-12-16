#!/usr/bin/env node
// Minimal RFB 003.008 handshake check for the headless desktop smoke test.
// Usage: node rfb.mjs <host> <port>
// Waits for the server (RFB_WAIT_MS, default 30 s), requires the RFB 003.008
// banner and exactly one security type: 2 (VncAuth). Prints a JSON result.

import net from 'node:net';

const host = process.argv[2] || '127.0.0.1';
const port = Number(process.argv[3] || 5901);
const waitMs = Number(process.env.RFB_WAIT_MS || 30000);

if (!Number.isInteger(port) || port <= 0 || port > 65535) {
  console.error('invalid port: ' + process.argv[3]);
  process.exit(2);
}

function connect(host, port, timeoutMs) {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection({ host, port });
    const timer = setTimeout(() => {
      socket.destroy();
      const err = new Error('timeout connecting to ' + host + ':' + port);
      err.retryable = true;
      reject(err);
    }, timeoutMs);
    socket.once('connect', () => {
      clearTimeout(timer);
      resolve(socket);
    });
    socket.once('error', (err) => {
      clearTimeout(timer);
      reject(err);
    });
  });
}

function readerFor(socket) {
  let buffer = Buffer.alloc(0);
  let ended = null;
  const waiters = [];
  const settle = () => {
    while (waiters.length) {
      const waiter = waiters[0];
      if (ended) {
        waiters.shift();
        waiter.reject(ended);
        continue;
      }
      if (buffer.length >= waiter.n) {
        waiters.shift();
        const out = Buffer.from(buffer.subarray(0, waiter.n));
        buffer = buffer.subarray(waiter.n);
        waiter.resolve(out);
        continue;
      }
      break;
    }
  };
  socket.on('data', (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    settle();
  });
  socket.on('error', (err) => {
    ended = err;
    settle();
  });
  socket.on('close', () => {
    if (!ended) ended = new Error('connection closed');
    settle();
  });
  return (n, timeoutMs = 5000) =>
    new Promise((resolve, reject) => {
      if (ended) return reject(ended);
      if (buffer.length >= n) {
        const out = Buffer.from(buffer.subarray(0, n));
        buffer = buffer.subarray(n);
        return resolve(out);
      }
      let timer;
      const waiter = {
        n,
        resolve: (v) => {
          clearTimeout(timer);
          resolve(v);
        },
        reject: (e) => {
          clearTimeout(timer);
          reject(e);
        },
      };
      timer = setTimeout(() => {
        const i = waiters.indexOf(waiter);
        if (i >= 0) waiters.splice(i, 1);
        reject(new Error('timeout reading ' + n + ' bytes'));
      }, timeoutMs);
      waiters.push(waiter);
    });
}

async function attempt() {
  const socket = await connect(host, port, 3000);
  try {
    const read = readerFor(socket);
    const banner = (await read(12, 5000)).toString('ascii');
    if (banner !== 'RFB 003.008\n') {
      throw new Error('unexpected RFB banner ' + JSON.stringify(banner));
    }
    socket.write('RFB 003.008\n');
    const count = (await read(1, 5000))[0];
    if (count === 0) {
      let reason = '';
      try {
        const len = (await read(4, 5000)).readUInt32BE(0);
        if (len > 0 && len <= 4096) reason = (await read(len, 5000)).toString('utf8');
      } catch {
        // keep the error below useful even if the peer closed early
      }
      throw new Error('server refused the handshake' + (reason ? ': ' + reason : ''));
    }
    const types = Array.from(await read(count, 5000));
    if (types.length !== 1 || types[0] !== 2) {
      throw new Error('expected only VncAuth (2), got [' + types.join(', ') + ']');
    }
    return { banner: 'RFB 003.008', securityTypes: types };
  } finally {
    socket.destroy();
  }
}

const deadline = Date.now() + waitMs;
let lastError;
for (;;) {
  try {
    const result = await attempt();
    console.log(JSON.stringify(result));
    process.exit(0);
  } catch (err) {
    lastError = err;
    const retryable =
      err.retryable ||
      ['ECONNREFUSED', 'ECONNRESET', 'ENOENT', 'EHOSTUNREACH', 'ETIMEDOUT'].includes(err.code);
    if (!retryable || Date.now() >= deadline) break;
    await new Promise((r) => setTimeout(r, 200));
  }
}
console.error('RFB check failed: ' + lastError.message);
process.exit(1);
