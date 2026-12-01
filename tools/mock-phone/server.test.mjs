import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createMockPhone } from './server.mjs';
import { SignalingHub } from './hub.mjs';

const PIN = '4821';

async function start(t) {
  const mock = createMockPhone({ pin: PIN });
  await new Promise((resolve) => mock.server.listen(0, '127.0.0.1', resolve));
  const sockets = [];
  t.after(() => {
    sockets.forEach((socket) => socket.close());
    mock.server.closeAllConnections();
    mock.server.close();
  });
  const base = `127.0.0.1:${mock.server.address().port}`;

  const connect = async (path = '/ws') => {
    const socket = new WebSocket(`ws://${base}${path}`);
    sockets.push(socket);
    const inbox = [];
    const waiting = [];
    socket.onmessage = ({ data }) => {
      const message = JSON.parse(data);
      if (waiting.length) waiting.shift()(message);
      else inbox.push(message);
    };
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    return {
      send: (message) => socket.send(JSON.stringify(message)),
      next: () => (inbox.length
        ? Promise.resolve(inbox.shift())
        : new Promise((resolve) => waiting.push(resolve))),
    };
  };
  return { mock, base, connect };
}

const hello = (extra = {}) => ({ type: 'hello', pin: PIN, transport: 'webrtc', name: 'TV', ...extra });

test('serves the receiver page and info', async (t) => {
  const { base } = await start(t);
  const page = await fetch(`http://${base}/`);
  assert.equal(page.status, 200);
  assert.match(await page.text(), /Kastora Receiver/);
  assert.equal((await fetch(`http://${base}/receiver.js`)).status, 200);
  assert.equal((await (await fetch(`http://${base}/api/info`)).json()).protocol, 1);
  assert.equal((await fetch(`http://${base}/../hub.mjs`)).status, 404);
});

test('relays signaling between viewer and phone', async (t) => {
  const { connect } = await start(t);
  const phone = await connect('/ws-phone');
  const tv = await connect();
  tv.send(hello());
  const welcome = await tv.next();
  assert.equal(welcome.type, 'welcome');
  assert.match(welcome.token, /^[0-9a-f]{32}$/);
  assert.deepEqual(await phone.next(), { type: 'viewer-joined', transport: 'webrtc' });

  phone.send({ type: 'offer', sdp: 'o' });
  assert.deepEqual(await tv.next(), { type: 'offer', sdp: 'o' });
  tv.send({ type: 'answer', sdp: 'a' });
  assert.deepEqual(await phone.next(), { type: 'answer', sdp: 'a' });
  tv.send({ type: 'ping', t: 7 });
  assert.deepEqual(await tv.next(), { type: 'pong', t: 7 });

  phone.send({ type: 'stop' });
  assert.deepEqual(await tv.next(), { type: 'bye', reason: 'stopped' });
});

test('rejects a wrong PIN, then locks the address', async (t) => {
  const { connect } = await start(t);
  for (let i = 0; i < 5; i += 1) {
    const tv = await connect();
    tv.send(hello({ pin: '0000' }));
    assert.equal((await tv.next()).code, 'bad_pin');
  }
  const tv = await connect();
  tv.send(hello());
  assert.equal((await tv.next()).code, 'locked');
});

test('requires hello first', async (t) => {
  const { connect } = await start(t);
  const tv = await connect();
  tv.send({ type: 'answer', sdp: 'a' });
  assert.equal((await tv.next()).code, 'protocol');
});

test('MJPEG needs the current token', async (t) => {
  const { base, connect } = await start(t);
  assert.equal((await fetch(`http://${base}/stream.mjpg?token=nope`)).status, 403);
  const tv = await connect();
  tv.send(hello({ transport: 'mjpeg' }));
  const { token } = await tv.next();
  const stream = await fetch(`http://${base}/stream.mjpg?token=${token}`);
  assert.equal(stream.status, 200);
  assert.match(stream.headers.get('content-type'), /multipart\/x-mixed-replace/);
  await stream.body.cancel();
});

test('one viewer at a time, same address replaces', () => {
  const events = [];
  const delegate = {
    joined: () => events.push('joined'), left: () => events.push('left'),
    answer() {}, candidate() {}, stats() {},
  };
  const hub = new SignalingHub({ pin: PIN, settings: {}, delegate });
  const open = (address) => {
    const sent = [];
    const session = hub.open({ send: (m) => sent.push(m), close() {} }, address);
    session.message(JSON.stringify(hello()));
    return { sent, session };
  };
  const first = open('10.0.0.2');
  assert.equal(open('10.0.0.3').sent[0].code, 'busy');
  const again = open('10.0.0.2');
  assert.equal(again.sent[0].type, 'welcome');
  assert.deepEqual(first.sent.at(-1), { type: 'bye', reason: 'replaced' });
  first.session.closed(); // a late close from the replaced socket must not drop the new one
  assert.ok(hub.isValidToken(again.sent[0].token));
  assert.deepEqual(events, ['joined', 'left', 'joined']);
});

test('lock expires after a minute', () => {
  let time = 0;
  const hub = new SignalingHub({
    pin: PIN, settings: {}, now: () => time,
    delegate: { joined() {}, left() {}, answer() {}, candidate() {}, stats() {} },
  });
  const attempt = (pin) => {
    const sent = [];
    hub.open({ send: (m) => sent.push(m), close() {} }, 'a').message(JSON.stringify(hello({ pin })));
    return sent[0];
  };
  for (let i = 0; i < 5; i += 1) attempt('0000');
  assert.equal(attempt(PIN).code, 'locked');
  time = 60_001;
  assert.equal(attempt(PIN).type, 'welcome');
});
