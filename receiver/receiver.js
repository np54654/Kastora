/* Kastora TV receiver. ES5 on purpose: many TV browsers are several years old. */
(function () {
  'use strict';

  var FIRST_FRAME_TIMEOUT_MS = 10000;
  var MAX_RECONNECTS = 5;

  function byId(id) { return document.getElementById(id); }

  var video = byId('video');
  var mjpeg = byId('mjpeg');
  var join = byId('join');
  var hud = byId('hud');
  var info = byId('info');
  var message = byId('message');
  var pinView = byId('pin');
  var soundButton = byId('sound');

  var PeerConnection = window.RTCPeerConnection || window.webkitRTCPeerConnection;
  var forceMjpeg = /[?&]mjpeg\b/.test(location.search);

  var pin = '';
  var socket = null;
  var peer = null;
  var transport = 'webrtc';
  var pendingCandidates = [];
  var remoteReady = false;
  var reconnects = 0;
  var timers = {};
  var rttMs = null;
  var previousStats = null;

  // ---------- screens ----------

  function renderPin() {
    pinView.textContent = (pin + '____').slice(0, 4);
  }

  function showJoin(text) {
    teardown();
    document.body.className = '';
    join.className = '';
    hud.className = 'hidden';
    video.className = 'hidden';
    mjpeg.className = 'hidden';
    message.textContent = text || '';
    pin = '';
    renderPin();
    document.querySelector('[data-key="1"]').focus();
  }

  function showPlayer() {
    document.body.className = document.body.className.indexOf('fill') >= 0 ? 'playing fill' : 'playing';
    join.className = 'hidden';
    video.className = transport === 'webrtc' ? '' : 'hidden';
    mjpeg.className = transport === 'mjpeg' ? '' : 'hidden';
    revealHud();
  }

  function revealHud() {
    if (join.className !== 'hidden') { return; }
    hud.className = '';
    clearTimeout(timers.hud);
    timers.hud = setTimeout(function () { hud.className = 'faded'; }, 5000);
  }

  // ---------- connection ----------

  function teardown() {
    clearTimeout(timers.firstFrame);
    clearTimeout(timers.reconnect);
    clearInterval(timers.ping);
    clearInterval(timers.stats);
    if (socket) {
      socket.onopen = socket.onmessage = socket.onclose = socket.onerror = null;
      socket.close();
      socket = null;
    }
    if (peer) {
      peer.onicecandidate = peer.ontrack = peer.onaddstream = peer.oniceconnectionstatechange = null;
      peer.close();
      peer = null;
    }
    video.onplaying = null;
    video.srcObject = null;
    mjpeg.onerror = null;
    mjpeg.onload = null;
    mjpeg.removeAttribute('src');
    pendingCandidates = [];
    remoteReady = false;
    previousStats = null;
    rttMs = null;
  }

  function send(payload) {
    if (socket && socket.readyState === 1) { socket.send(JSON.stringify(payload)); }
  }

  function connect(nextTransport) {
    var code = pin;
    teardown();
    transport = nextTransport;
    message.textContent = 'Connecting…';
    info.textContent = 'Connecting…';

    socket = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/ws');
    socket.onopen = function () {
      send({ type: 'hello', pin: code, transport: transport, name: deviceName() });
      timers.ping = setInterval(function () { send({ type: 'ping', t: Date.now() }); }, 2000);
    };
    socket.onmessage = function (event) { handle(JSON.parse(event.data)); };
    socket.onclose = function () { retry('Connection to the phone was lost.'); };
  }

  function retry(reason) {
    if (reconnects >= MAX_RECONNECTS) {
      showJoin(reason + ' Check that both devices are on the same network.');
      return;
    }
    reconnects += 1;
    info.textContent = reason + ' Reconnecting…';
    message.textContent = reason + ' Reconnecting…';
    clearTimeout(timers.reconnect);
    var next = transport;
    clearInterval(timers.ping);
    timers.reconnect = setTimeout(function () { connect(next); }, 1000 * reconnects);
  }

  function deviceName() {
    var ua = navigator.userAgent;
    if (/Tizen/i.test(ua)) { return 'Samsung TV'; }
    if (/Web0S|webOS/i.test(ua)) { return 'LG TV'; }
    if (/Android.*TV|AFT/i.test(ua)) { return 'Android TV'; }
    return 'Web browser';
  }

  var errorText = {
    bad_pin: 'Wrong PIN. Check the phone and try again.',
    locked: 'Too many wrong PINs. Wait a minute, or restart casting on the phone.',
    busy: 'Another screen is already connected.',
    protocol: 'The phone rejected the connection. Reload this page.'
  };

  function handle(msg) {
    if (msg.type === 'welcome') {
      showPlayer();
      if (transport === 'mjpeg') { startMjpeg(msg.token); } else { armFirstFrameWatchdog(); }
    } else if (msg.type === 'offer') {
      acceptOffer(msg.sdp);
    } else if (msg.type === 'candidate') {
      addCandidate(msg);
    } else if (msg.type === 'pong') {
      rttMs = Date.now() - msg.t;
    } else if (msg.type === 'error') {
      showJoin(errorText[msg.code] || 'Connection failed.');
    } else if (msg.type === 'bye') {
      showJoin(msg.reason === 'replaced' ? 'This session was opened again elsewhere.' : 'Casting stopped on the phone.');
    }
  }

  function fallBackToMjpeg() {
    if (transport === 'mjpeg') { return; }
    connect('mjpeg');
  }

  function armFirstFrameWatchdog() {
    clearTimeout(timers.firstFrame);
    timers.firstFrame = setTimeout(fallBackToMjpeg, FIRST_FRAME_TIMEOUT_MS);
  }

  // ---------- WebRTC ----------

  function acceptOffer(sdp) {
    try {
      peer = new PeerConnection({ iceServers: [] });
    } catch (e) {
      fallBackToMjpeg();
      return;
    }
    var current = peer;

    current.onicecandidate = function (event) {
      if (event.candidate) {
        send({
          type: 'candidate',
          candidate: event.candidate.candidate,
          sdpMid: event.candidate.sdpMid,
          sdpMLineIndex: event.candidate.sdpMLineIndex
        });
      }
    };
    if ('ontrack' in current) {
      current.ontrack = function (event) {
        // Ask the jitter buffer to stay small. Ignored where unsupported.
        if (event.receiver && 'playoutDelayHint' in event.receiver) { event.receiver.playoutDelayHint = 0; }
        attach(event.streams[0]);
      };
    } else {
      current.onaddstream = function (event) { attach(event.stream); };
    }
    current.oniceconnectionstatechange = function () {
      if (current.iceConnectionState === 'failed') { fallBackToMjpeg(); }
    };

    current.setRemoteDescription({ type: 'offer', sdp: sdp })
      .then(function () {
        remoteReady = true;
        pendingCandidates.forEach(addCandidate);
        pendingCandidates = [];
        return current.createAnswer();
      })
      .then(function (answer) {
        var local = { type: 'answer', sdp: enableStereo(answer.sdp) };
        return current.setLocalDescription(local).then(function () {
          send({ type: 'answer', sdp: local.sdp });
        });
      })
      .catch(function () { if (peer === current) { fallBackToMjpeg(); } });
  }

  function enableStereo(sdp) {
    var opus = /a=rtpmap:(\d+) opus\/48000/i.exec(sdp);
    if (!opus) { return sdp; }
    return sdp.replace(new RegExp('a=fmtp:' + opus[1] + ' ([^\\r\\n]*)'), function (line, params) {
      return params.indexOf('stereo=1') >= 0 ? line : line + ';stereo=1';
    });
  }

  function addCandidate(msg) {
    if (!peer || !remoteReady) { pendingCandidates.push(msg); return; }
    var result = peer.addIceCandidate({
      candidate: msg.candidate,
      sdpMid: msg.sdpMid,
      sdpMLineIndex: msg.sdpMLineIndex
    });
    if (result && result.catch) { result.catch(function () { /* one bad candidate is not fatal */ }); }
  }

  function attach(stream) {
    if (video.srcObject === stream) { return; }
    video.srcObject = stream;
    video.onplaying = function () {
      clearTimeout(timers.firstFrame);
      reconnects = 0;
      clearInterval(timers.stats);
      timers.stats = setInterval(reportStats, 1000);
      updateSoundButton();
    };
    play();
  }

  /* Try with sound; browsers that forbid that get muted playback and a button. */
  function play() {
    video.muted = false;
    var started = video.play();
    if (started && started.catch) {
      started.catch(function () {
        video.muted = true;
        updateSoundButton();
        var muted = video.play();
        if (muted && muted.catch) { muted.catch(function () { info.textContent = 'Press OK to start'; }); }
        soundButton.focus();
      });
    }
  }

  function updateSoundButton() {
    soundButton.textContent = video.muted ? 'Sound off · turn on' : 'Sound on · mute';
  }

  // ---------- MJPEG fallback ----------

  function startMjpeg(token) {
    soundButton.className = 'hidden';
    mjpeg.onload = function () { reconnects = 0; };
    mjpeg.onerror = function () { retry('The picture stream stopped.'); };
    mjpeg.src = '/stream.mjpg?token=' + encodeURIComponent(token);
    timers.stats = setInterval(function () {
      publish(rttMs === null ? null : Math.round(rttMs / 2), mjpeg.naturalWidth, mjpeg.naturalHeight, 0);
    }, 1000);
  }

  // ---------- statistics ----------

  function reportStats() {
    if (!peer || !peer.getStats) { return; }
    peer.getStats(null).then(function (report) {
      var inbound = null;
      var pairRtt = null;
      report.forEach(function (item) {
        if (item.type === 'inbound-rtp' && (item.kind || item.mediaType) === 'video') { inbound = item; }
        if (item.type === 'candidate-pair' && item.state === 'succeeded' && item.nominated &&
            typeof item.currentRoundTripTime === 'number') {
          pairRtt = item.currentRoundTripTime * 1000;
        }
      });
      if (!inbound) { return; }

      var network = pairRtt !== null ? pairRtt : rttMs;
      var latency = network === null ? null : network / 2;
      if (previousStats && latency !== null) {
        latency += average(inbound, previousStats, 'jitterBufferDelay', 'jitterBufferEmittedCount');
        latency += average(inbound, previousStats, 'totalDecodeTime', 'framesDecoded');
      }
      previousStats = inbound;
      publish(latency === null ? null : Math.round(latency),
        inbound.frameWidth || video.videoWidth,
        inbound.frameHeight || video.videoHeight,
        Math.round(inbound.framesPerSecond || 0));
    });
  }

  /* Milliseconds per item since the previous sample; 0 when the browser omits the counters. */
  function average(now, before, totalKey, countKey) {
    var count = now[countKey] - before[countKey];
    var total = now[totalKey] - before[totalKey];
    return count > 0 && total >= 0 ? (total / count) * 1000 : 0;
  }

  function publish(latency, width, height, fps) {
    var parts = [transport === 'mjpeg' ? 'Basic mode (no sound)' : 'Live'];
    if (latency !== null) { parts.push('≈ ' + latency + ' ms'); }
    if (width) { parts.push(width + '×' + height); }
    if (fps) { parts.push(fps + ' fps'); }
    info.textContent = parts.join(' · ');
    send({ type: 'stats', latencyMs: latency, width: width || 0, height: height || 0, fps: fps });
  }

  // ---------- input ----------

  function press(key) {
    if (key === 'del') {
      pin = pin.slice(0, -1);
    } else if (key === 'go') {
      if (pin.length === 4) { start(); } else { message.textContent = 'The PIN has 4 digits.'; }
      return;
    } else if (pin.length < 4) {
      pin += key;
      if (pin.length === 4) { document.querySelector('[data-key="go"]').focus(); }
    }
    renderPin();
  }

  function start() {
    reconnects = 0;
    soundButton.className = '';
    connect(forceMjpeg || !PeerConnection ? 'mjpeg' : 'webrtc');
  }

  var keys = Array.prototype.slice.call(document.querySelectorAll('#keypad button'));
  keys.forEach(function (button) {
    button.onclick = function () { press(button.getAttribute('data-key')); };
  });

  soundButton.onclick = function () {
    video.muted = !video.muted;
    if (video.paused) { video.play(); }
    updateSoundButton();
  };
  byId('fill').onclick = function () {
    var filled = document.body.className.indexOf('fill') >= 0;
    document.body.className = filled ? 'playing' : 'playing fill';
    byId('fill').textContent = filled ? 'Fill screen' : 'Fit screen';
  };
  byId('leave').onclick = function () { showJoin('Disconnected.'); };

  document.addEventListener('keydown', function (event) {
    var code = event.keyCode;
    var playing = join.className === 'hidden';
    if (playing) {
      var wasHidden = hud.className !== '';
      revealHud();
      var inHud = document.activeElement && document.activeElement.parentNode === hud;
      if (wasHidden || !inHud) {
        byId(soundButton.className === 'hidden' ? 'fill' : 'sound').focus();
        event.preventDefault();
      } else if (code === 37 || code === 39) {
        var buttons = Array.prototype.slice.call(hud.querySelectorAll('button:not(.hidden)'));
        var at = buttons.indexOf(document.activeElement);
        buttons[(at + (code === 39 ? 1 : buttons.length - 1)) % buttons.length].focus();
        event.preventDefault();
      }
      return;
    }
    if (code >= 48 && code <= 57) { press(String(code - 48)); return; }
    if (code >= 96 && code <= 105) { press(String(code - 96)); return; }
    if (code === 8) { press('del'); event.preventDefault(); return; }
    var steps = { 37: -1, 38: -3, 39: 1, 40: 3 };
    if (steps[code]) {
      var index = keys.indexOf(document.activeElement);
      var target = index < 0 ? 0 : index + steps[code];
      if (target >= 0 && target < keys.length) { keys[target].focus(); }
      event.preventDefault();
    }
  });
  document.addEventListener('mousemove', revealHud);

  // A QR code carries the PIN in the fragment, which is never sent in the HTTP request.
  function joinFromAddress() {
    var match = /[#&]pin=(\d{4})\b/.exec(location.hash);
    if (!match) { return false; }
    pin = match[1];
    renderPin();
    if (window.history && history.replaceState) {
      history.replaceState(null, '', location.pathname + location.search);
    }
    start();
    return true;
  }

  window.addEventListener('hashchange', joinFromAddress);
  renderPin();
  if (!joinFromAddress()) { keys[0].focus(); }
})();
