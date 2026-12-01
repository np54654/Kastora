// Reference implementation of docs/protocol.md. SignalingHub.kt and
// SignalingHub.swift follow the same rules.
import { randomBytes, randomInt, timingSafeEqual } from 'node:crypto';

const ATTEMPTS_PER_ADDRESS = 5;
const ATTEMPTS_PER_SESSION = 20;
const LOCK_MS = 60_000;

export const generatePin = () => String(randomInt(0, 10_000)).padStart(4, '0');

function samePin(a, b) {
  const left = Buffer.from(String(a));
  const right = Buffer.from(String(b));
  return left.length === right.length && timingSafeEqual(left, right);
}

export class SignalingHub {
  /**
   * delegate: { joined(transport, name), answer(msg), candidate(msg), stats(msg), left() }
   */
  constructor({ pin = generatePin(), settings, delegate, now = Date.now }) {
    this.pin = pin;
    this.settings = settings;
    this.delegate = delegate;
    this.now = now;
    this.viewer = null;
    this.failures = 0;
    this.attempts = new Map();
  }

  /** socket: { send(object), close() } */
  open(socket, address) {
    const session = { socket, address, token: null, transport: null };
    return {
      message: (text) => this.#receive(session, text),
      closed: () => this.#drop(session),
    };
  }

  sendToViewer(message) {
    this.viewer?.socket.send(message);
  }

  isValidToken(token) {
    return Boolean(this.viewer && token && samePin(this.viewer.token, token));
  }

  stop() {
    const viewer = this.viewer;
    if (!viewer) return;
    this.#drop(viewer);
    viewer.socket.send({ type: 'bye', reason: 'stopped' });
    viewer.socket.close();
  }

  #reject(session, code) {
    session.socket.send({ type: 'error', code });
    session.socket.close();
  }

  #receive(session, text) {
    let msg;
    try {
      msg = JSON.parse(text);
    } catch {
      return this.#reject(session, 'protocol');
    }
    if (!session.token) return this.#hello(session, msg);
    if (this.viewer !== session) return;

    switch (msg.type) {
      case 'ping': session.socket.send({ type: 'pong', t: msg.t }); break;
      case 'answer': this.delegate.answer(msg); break;
      case 'candidate': this.delegate.candidate(msg); break;
      case 'stats': this.delegate.stats(msg); break;
      default: break;
    }
  }

  #hello(session, msg) {
    if (msg?.type !== 'hello' || !['webrtc', 'mjpeg'].includes(msg.transport)) {
      return this.#reject(session, 'protocol');
    }
    const record = this.attempts.get(session.address) ?? { count: 0, lockedUntil: 0 };
    if (this.failures >= ATTEMPTS_PER_SESSION || record.lockedUntil > this.now()) {
      return this.#reject(session, 'locked');
    }
    if (!samePin(msg.pin, this.pin)) {
      this.failures += 1;
      record.count += 1;
      if (record.count >= ATTEMPTS_PER_ADDRESS) {
        record.count = 0;
        record.lockedUntil = this.now() + LOCK_MS;
      }
      this.attempts.set(session.address, record);
      return this.#reject(session, 'bad_pin');
    }
    this.attempts.delete(session.address);

    const previous = this.viewer;
    if (previous) {
      if (previous.address !== session.address) return this.#reject(session, 'busy');
      this.#drop(previous);
      previous.socket.send({ type: 'bye', reason: 'replaced' });
      previous.socket.close();
    }

    session.token = randomBytes(16).toString('hex');
    session.transport = msg.transport;
    this.viewer = session;
    session.socket.send({
      type: 'welcome',
      token: session.token,
      transport: session.transport,
      settings: this.settings,
    });
    this.delegate.joined(session.transport, String(msg.name ?? 'Screen').slice(0, 40));
  }

  #drop(session) {
    if (this.viewer !== session) return;
    this.viewer = null;
    this.delegate.left();
  }
}
