// Stands in for the phone so the receiver page can be developed and tested on a PC.
// No dependencies. Usage: node tools/mock-phone/server.mjs [--host 0.0.0.0] [--port 8080]
import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { SignalingHub, generatePin } from './hub.mjs';

const MAX_MESSAGE = 4 * 1024 * 1024; // the mock sender uploads JPEG frames
const receiverDir = new URL('../../receiver/', import.meta.url);
const FILES = {
  '/': [new URL('index.html', receiverDir), 'text/html; charset=utf-8'],
  '/receiver.js': [new URL('receiver.js', receiverDir), 'text/javascript; charset=utf-8'],
  '/receiver.css': [new URL('receiver.css', receiverDir), 'text/css; charset=utf-8'],
  '/sender': [new URL('sender.html', import.meta.url), 'text/html; charset=utf-8'],
};

const isLoopback = (address) => ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(address);

function frame(opcode, payload) {
  const length = payload.length;
  let header;
  if (length < 126) {
    header = Buffer.from([0x80 | opcode, length]);
  } else if (length < 65536) {
    header = Buffer.from([0x80 | opcode, 126, length >> 8, length & 0xff]);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | opcode;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(length), 2);
  }
  return Buffer.concat([header, payload]);
}

/** Minimal server side of RFC 6455 (unfragmented frames only). */
function acceptWebSocket(request, socket, { onText, onBinary, onClose }) {
  const accept = createHash('sha1')
    .update(`${request.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
    .digest('base64');
  socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n'
    + `Connection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);

  let buffer = Buffer.alloc(0);
  let open = true;
  const close = () => {
    if (!open) return;
    open = false;
    socket.end(frame(0x8, Buffer.alloc(0)));
  };

  socket.on('data', (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    while (open && buffer.length >= 2) {
      const fin = buffer[0] & 0x80;
      const opcode = buffer[0] & 0x0f;
      const masked = buffer[1] & 0x80;
      let length = buffer[1] & 0x7f;
      let offset = 2;
      if (length === 126) {
        if (buffer.length < 4) return;
        length = buffer.readUInt16BE(2);
        offset = 4;
      } else if (length === 127) {
        if (buffer.length < 10) return;
        length = Number(buffer.readBigUInt64BE(2));
        offset = 10;
      }
      if (!fin || !masked || length > MAX_MESSAGE) return close();
      if (buffer.length < offset + 4 + length) return;
      const mask = buffer.subarray(offset, offset + 4);
      const payload = Buffer.from(buffer.subarray(offset + 4, offset + 4 + length));
      for (let i = 0; i < payload.length; i += 1) payload[i] ^= mask[i % 4];
      buffer = buffer.subarray(offset + 4 + length);

      if (opcode === 0x1) onText(payload.toString('utf8'));
      else if (opcode === 0x2) onBinary?.(payload);
      else if (opcode === 0x9) socket.write(frame(0xa, payload));
      else if (opcode === 0x8) close();
    }
  });
  socket.on('error', () => {});
  socket.on('close', () => {
    open = false;
    onClose();
  });

  return {
    send: (object) => { if (open) socket.write(frame(0x1, Buffer.from(JSON.stringify(object)))); },
    close,
  };
}

export function createMockPhone({ pin = generatePin(), log = () => {} } = {}) {
  let phone = null;
  const mjpegClients = new Set();
  const toPhone = (message) => phone?.send(message);
  const endStreams = () => {
    for (const response of mjpegClients) response.end();
    mjpegClients.clear();
  };

  const hub = new SignalingHub({
    pin,
    settings: { width: 1280, height: 720, fps: 30, audio: true },
    delegate: {
      joined: (transport, name) => {
        log(`viewer joined: ${name} (${transport})`);
        toPhone({ type: 'viewer-joined', transport });
      },
      answer: toPhone,
      candidate: toPhone,
      stats: (message) => toPhone(message),
      left: () => {
        log('viewer left');
        endStreams();
        toPhone({ type: 'viewer-left' });
      },
    },
  });

  const server = createServer(async (request, response) => {
    const url = new URL(request.url, 'http://mock');
    if (request.method !== 'GET') return response.writeHead(405).end();

    if (url.pathname === '/api/info') {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      return response.end(JSON.stringify({ app: 'Kastora', protocol: 1, name: 'Mock phone' }));
    }
    if (url.pathname === '/stream.mjpg') {
      if (!hub.isValidToken(url.searchParams.get('token'))) return response.writeHead(403).end();
      response.writeHead(200, {
        'Content-Type': 'multipart/x-mixed-replace; boundary=kastora',
        'Cache-Control': 'no-store',
      });
      response.flushHeaders(); // answer now, before the first frame exists
      mjpegClients.add(response);
      response.on('close', () => mjpegClients.delete(response));
      return;
    }
    if (url.pathname === '/sender' && !isLoopback(request.socket.remoteAddress)) {
      return response.writeHead(403).end();
    }
    const file = FILES[url.pathname];
    if (!file) return response.writeHead(404).end();
    try {
      const body = await readFile(fileURLToPath(file[0]));
      response.writeHead(200, { 'Content-Type': file[1], 'Cache-Control': 'no-store' });
      response.end(body);
    } catch {
      response.writeHead(500).end();
    }
  });

  server.on('upgrade', (request, socket) => {
    const { pathname } = new URL(request.url, 'http://mock');
    const { origin, host } = request.headers;
    const refuse = () => socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
    if (origin && origin !== `http://${host}`) return refuse();

    if (pathname === '/ws') {
      let session;
      const connection = acceptWebSocket(request, socket, {
        onText: (text) => session.message(text),
        onClose: () => session.closed(),
      });
      session = hub.open(connection, request.socket.remoteAddress);
    } else if (pathname === '/ws-phone' && isLoopback(request.socket.remoteAddress)) {
      const connection = acceptWebSocket(request, socket, {
        onText: (text) => {
          const message = JSON.parse(text);
          if (message.type === 'stop') hub.stop();
          else hub.sendToViewer(message);
        },
        onBinary: (jpeg) => {
          for (const response of mjpegClients) {
            if (response.writableNeedDrain) continue; // drop rather than queue
            response.write(`--kastora\r\nContent-Type: image/jpeg\r\nContent-Length: ${jpeg.length}\r\n\r\n`);
            response.write(jpeg);
            response.write('\r\n');
          }
        },
        onClose: () => { if (phone === connection) phone = null; },
      });
      phone = connection;
      if (hub.viewer) connection.send({ type: 'viewer-joined', transport: hub.viewer.transport });
    } else {
      refuse();
    }
  });

  return { server, hub, pin };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const option = (name, fallback) => {
    const at = process.argv.indexOf(`--${name}`);
    return at > 0 ? process.argv[at + 1] : fallback;
  };
  const host = option('host', '127.0.0.1');
  const port = Number(option('port', '8080'));
  const { server, pin } = createMockPhone({ log: console.log });
  server.listen(port, host, () => {
    console.log(`Sender (the pretend phone): http://127.0.0.1:${port}/sender`);
    console.log(`Receiver (the TV):          http://${host === '0.0.0.0' ? '<this-pc-ip>' : host}:${port}/`);
    console.log(`PIN: ${pin}`);
  });
}
