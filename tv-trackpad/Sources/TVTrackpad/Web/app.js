(() => {
  'use strict';

  // --- Token persistence (read from ?token=... once, then store in localStorage) ---
  const urlParams = new URLSearchParams(window.location.search);
  let token = urlParams.get('token') || localStorage.getItem('tv_trackpad_token') || '';
  if (urlParams.get('token')) {
    localStorage.setItem('tv_trackpad_token', token);
    // Clean token from URL bar
    const cleanUrl = window.location.pathname;
    window.history.replaceState({}, '', cleanUrl);
  }

  // --- Settings ---
  const prefs = {
    sensitivity: parseFloat(localStorage.getItem('tv_sens') ?? '1.6'),
    accel: parseFloat(localStorage.getItem('tv_accel') ?? '0.5'),
    naturalScroll: localStorage.getItem('tv_nat_scroll') !== 'false',
    naturalSwipe: localStorage.getItem('tv_nat_swipe') !== 'false',
    wakeLock: localStorage.getItem('tv_wakelock') !== 'false',
  };

  // --- DOM ---
  const statusDot = document.getElementById('statusDot');
  const rttLabel = document.getElementById('rttLabel');
  const jumpTvBtn = document.getElementById('jumpTvBtn');
  const lockTvBtn = document.getElementById('lockTvBtn');
  const dimBtn = document.getElementById('dimBtn');
  const dimOverlay = document.getElementById('dimOverlay');
  const settingsBtn = document.getElementById('settingsBtn');
  const settingsSheet = document.getElementById('settingsSheet');
  const closeSettingsBtn = document.getElementById('closeSettingsBtn');
  const pad = document.getElementById('pad');
  const gestureToast = document.getElementById('gestureToast');
  const dragBadge = document.getElementById('dragBadge');
  const kbToggleBtn = document.getElementById('kbToggleBtn');
  const keyboardBar = document.getElementById('keyboardBar');
  const kbInput = document.getElementById('kbInput');

  const sensSlider = document.getElementById('sensSlider');
  const sensVal = document.getElementById('sensVal');
  const accelSlider = document.getElementById('accelSlider');
  const accelVal = document.getElementById('accelVal');
  const naturalScrollToggle = document.getElementById('naturalScrollToggle');
  const naturalSwipeToggle = document.getElementById('naturalSwipeToggle');
  const wakeLockToggle = document.getElementById('wakeLockToggle');
  const jumpMacBtn = document.getElementById('jumpMacBtn');
  const reconnectBtn = document.getElementById('reconnectBtn');

  // --- Binary encoders (pre-allocated reusable buffers for zero-GC hot path) ---
  const buf5 = new ArrayBuffer(5);
  const view5 = new DataView(buf5);
  const buf3 = new Uint8Array(3);
  const buf2 = new Uint8Array(2);
  const buf1 = new Uint8Array([0x0b]);

  let ws = null;
  let reconnectTimer = null;
  let pingTimer = null;
  let lastPingSent = 0;
  let lockedToTV = false;
  let wakeLockSentinel = null;

  function sendMove(dx, dy) {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const qx = Math.max(-32767, Math.min(32767, Math.round(dx * 4)));
    const qy = Math.max(-32767, Math.min(32767, Math.round(dy * 4)));
    if (qx === 0 && qy === 0) return;
    view5.setUint8(0, 0x01);
    view5.setInt16(1, qx, false);
    view5.setInt16(3, qy, false);
    ws.send(buf5);
  }

  function sendScroll(dx, dy) {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const sx = Math.max(-32767, Math.min(32767, Math.round(dx)));
    const sy = Math.max(-32767, Math.min(32767, Math.round(dy)));
    if (sx === 0 && sy === 0) return;
    view5.setUint8(0, 0x05);
    view5.setInt16(1, sx, false);
    view5.setInt16(3, sy, false);
    ws.send(buf5);
  }

  function sendOp2(op, arg) {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    buf2[0] = op;
    buf2[1] = arg;
    ws.send(buf2);
  }

  function sendKey(keyCode, mods = 0) {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    buf3[0] = 0x08;
    buf3[1] = keyCode;
    buf3[2] = mods;
    ws.send(buf3);
  }

  function sendText(str) {
    if (!ws || ws.readyState !== WebSocket.OPEN || !str) return;
    const encoded = new TextEncoder().encode(str);
    const pkt = new Uint8Array(1 + encoded.length);
    pkt[0] = 0x09;
    pkt.set(encoded, 1);
    ws.send(pkt);
  }

  // --- WebSocket Connection ---
  function connect() {
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
    if (ws) {
      try { ws.close(); } catch {}
    }

    statusDot.className = 'dot connecting';
    rttLabel.textContent = '…';

    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const wsUrl = `${proto}//${window.location.host}/ws?token=${encodeURIComponent(token)}`;
    ws = new WebSocket(wsUrl);
    ws.binaryType = 'arraybuffer';

    ws.onopen = () => {
      statusDot.className = 'dot connected';
      startPing();
    };

    ws.onmessage = (ev) => {
      if (typeof ev.data === 'string') {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === 'status') {
            lockedToTV = !!msg.lockedToTV;
            lockTvBtn.classList.toggle('active', lockedToTV);
            jumpTvBtn.disabled = !msg.hasExternalDisplay;
            lockTvBtn.disabled = !msg.hasExternalDisplay;
            if (localStorage.getItem('tv_nat_scroll') === null && typeof msg.naturalScroll === 'boolean') {
              prefs.naturalScroll = msg.naturalScroll;
              naturalScrollToggle.checked = prefs.naturalScroll;
            }
          }
        } catch {}
      } else if (ev.data instanceof ArrayBuffer) {
        const arr = new Uint8Array(ev.data);
        if (arr[0] === 0x0b && lastPingSent > 0) {
          const rtt = Math.round(performance.now() - lastPingSent);
          rttLabel.textContent = `${rtt}ms`;
        }
      }
    };

    ws.onclose = () => {
      statusDot.className = 'dot';
      rttLabel.textContent = 'off';
      stopPing();
      reconnectTimer = setTimeout(connect, 1200);
    };

    ws.onerror = () => {
      ws.close();
    };
  }

  function startPing() {
    stopPing();
    const doPing = () => {
      if (ws && ws.readyState === WebSocket.OPEN) {
        lastPingSent = performance.now();
        ws.send(buf1);
      }
    };
    doPing();
    pingTimer = setInterval(doPing, 4000);
  }

  function stopPing() {
    if (pingTimer) {
      clearInterval(pingTimer);
      pingTimer = null;
    }
  }

  // --- Toast & Haptics ---
  let toastTimer = null;
  function showToast(text) {
    gestureToast.textContent = text;
    gestureToast.classList.add('show');
    if (navigator.vibrate) navigator.vibrate(12);
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => gestureToast.classList.remove('show'), 900);
  }

  // --- Multi-touch Trackpad Engine (rAF-coalesced + velocity-smoothed) ---
  let maxFingers = 0;
  let touchStartTime = 0;
  let movedDist = 0;
  let lastSingleX = 0;
  let lastSingleY = 0;
  let lastMultiX = 0;
  let lastMultiY = 0;
  let threeStartX = 0;
  let threeStartY = 0;
  let threeFired = false;

  // Frame-coalesced motion buffers
  let pendingMoveX = 0;
  let pendingMoveY = 0;
  let pendingScrollX = 0;
  let pendingScrollY = 0;
  let smoothSpeed = 0;
  let lastFlushTime = 0;
  let rafScheduled = false;

  // Double-tap-and-hold drag state
  let lastTapTime = 0;
  let isDragging = false;

  function scheduleFlush() {
    if (rafScheduled) return;
    rafScheduled = true;
    requestAnimationFrame(flushMotion);
  }

  function flushMotion(now) {
    rafScheduled = false;
    const dt = lastFlushTime > 0 ? Math.min(Math.max(now - lastFlushTime, 6), 50) : 16;
    lastFlushTime = now;

    if (pendingMoveX !== 0 || pendingMoveY !== 0) {
      const dx = pendingMoveX;
      const dy = pendingMoveY;
      pendingMoveX = 0;
      pendingMoveY = 0;

      const dist = Math.hypot(dx, dy);
      if (dist >= 0.35) {
        // Time-normalized velocity (px/ms) with EMA smoothing for buttery acceleration
        const instSpeed = dist / dt;
        smoothSpeed = smoothSpeed * 0.55 + instSpeed * 0.45;
        const accelFactor = Math.min(Math.pow(smoothSpeed * 1.15, 1.35), 2.8);
        const gain = prefs.sensitivity * (1 + accelFactor * prefs.accel);
        sendMove(dx * gain, dy * gain);
      }
    }

    if (pendingScrollX !== 0 || pendingScrollY !== 0) {
      const sx = pendingScrollX;
      const sy = pendingScrollY;
      pendingScrollX = 0;
      pendingScrollY = 0;
      const dir = prefs.naturalScroll ? 1 : -1;
      sendScroll(sx * 2.2 * dir, sy * 2.2 * dir);
    }
  }

  function centroid(touches) {
    let x = 0, y = 0;
    for (let i = 0; i < touches.length; i++) {
      x += touches[i].clientX;
      y += touches[i].clientY;
    }
    return { x: x / touches.length, y: y / touches.length };
  }

  pad.addEventListener('touchstart', (e) => {
    e.preventDefault();
    const n = e.touches.length;
    const now = performance.now();

    if (n === 1) {
      maxFingers = 1;
      touchStartTime = now;
      movedDist = 0;
      smoothSpeed = 0;
      lastFlushTime = now;
      pendingMoveX = 0;
      pendingMoveY = 0;
      lastSingleX = e.touches[0].clientX;
      lastSingleY = e.touches[0].clientY;

      // Double-tap-and-hold to drag
      if (now - lastTapTime < 260) {
        isDragging = true;
        sendOp2(0x03, 0); // Left button down
        dragBadge.classList.add('show');
        if (navigator.vibrate) navigator.vibrate(10);
      }
    } else {
      if (isDragging) {
        isDragging = false;
        sendOp2(0x04, 0);
        dragBadge.classList.remove('show');
      }
      maxFingers = Math.max(maxFingers, n);
      pendingMoveX = 0;
      pendingMoveY = 0;
      const c = centroid(e.touches);
      lastMultiX = c.x;
      lastMultiY = c.y;
      if (n === 3) {
        threeStartX = c.x;
        threeStartY = c.y;
        threeFired = false;
      }
    }
  }, { passive: false });

  pad.addEventListener('touchmove', (e) => {
    e.preventDefault();
    const n = e.touches.length;

    if (n === 1 && maxFingers === 1) {
      const x = e.touches[0].clientX;
      const y = e.touches[0].clientY;
      const rawDx = x - lastSingleX;
      const rawDy = y - lastSingleY;
      lastSingleX = x;
      lastSingleY = y;
      movedDist += Math.hypot(rawDx, rawDy);
      pendingMoveX += rawDx;
      pendingMoveY += rawDy;
      scheduleFlush();
    } else if (n === 2 && maxFingers === 2) {
      const c = centroid(e.touches);
      const rawDx = c.x - lastMultiX;
      const rawDy = c.y - lastMultiY;
      lastMultiX = c.x;
      lastMultiY = c.y;
      movedDist += Math.hypot(rawDx, rawDy);
      pendingScrollX += rawDx;
      pendingScrollY += rawDy;
      scheduleFlush();
    } else if (n === 3 && !threeFired) {
      const c = centroid(e.touches);
      const dx = c.x - threeStartX;
      const dy = c.y - threeStartY;
      const threshold = 48;

      if (Math.abs(dx) > threshold && Math.abs(dx) > Math.abs(dy) * 1.3) {
        threeFired = true;
        const goRight = prefs.naturalSwipe ? dx < 0 : dx > 0;
        sendOp2(0x06, goRight ? 2 : 1);
        showToast(goRight ? 'Space →' : '← Space');
      } else if (Math.abs(dy) > threshold && Math.abs(dy) > Math.abs(dx) * 1.3) {
        threeFired = true;
        if (dy < 0) {
          sendOp2(0x06, 3);
          showToast('Mission Control');
        } else {
          sendOp2(0x06, 4);
          showToast('App Exposé');
        }
      }
    }
  }, { passive: false });

  pad.addEventListener('touchend', (e) => {
    e.preventDefault();
    if (e.touches.length > 0) return;

    const dt = performance.now() - touchStartTime;

    if (isDragging) {
      isDragging = false;
      sendOp2(0x04, 0); // Left button up
      dragBadge.classList.remove('show');
      lastTapTime = 0;
      maxFingers = 0;
      return;
    }

    if (dt < 240 && movedDist < 12) {
      if (maxFingers === 1) {
        sendOp2(0x02, 0); // Left click
        lastTapTime = performance.now();
      } else if (maxFingers === 2) {
        sendOp2(0x02, 1); // Right click
        if (navigator.vibrate) navigator.vibrate(10);
      }
    }

    maxFingers = 0;
  }, { passive: false });

  pad.addEventListener('touchcancel', () => {
    if (isDragging) {
      isDragging = false;
      sendOp2(0x04, 0);
      dragBadge.classList.remove('show');
    }
    maxFingers = 0;
  });

  // --- Top bar & Media controls ---
  jumpTvBtn.addEventListener('click', () => {
    sendOp2(0x0a, 1);
    showToast('Jumped to TV');
  });

  lockTvBtn.addEventListener('click', () => {
    lockedToTV = !lockedToTV;
    lockTvBtn.classList.toggle('active', lockedToTV);
    sendOp2(0x0a, lockedToTV ? 2 : 3);
    showToast(lockedToTV ? 'Locked to TV' : 'Unlocked');
  });

  jumpMacBtn.addEventListener('click', () => {
    sendOp2(0x0a, 4);
    settingsSheet.classList.add('hidden');
    showToast('Jumped to MacBook');
  });

  document.querySelectorAll('.media-btn[data-media]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const id = parseInt(btn.dataset.media, 10);
      sendOp2(0x07, id);
      if (navigator.vibrate) navigator.vibrate(8);
    });
  });

  // --- Keyboard ---
  kbToggleBtn.addEventListener('click', () => {
    const opening = keyboardBar.classList.toggle('hidden') === false;
    if (opening) {
      kbInput.focus();
    } else {
      kbInput.blur();
    }
  });

  kbInput.addEventListener('input', () => {
    const val = kbInput.value;
    if (val) {
      sendText(val);
      kbInput.value = '';
    }
  });

  kbInput.addEventListener('keydown', (e) => {
    if (e.key === 'Backspace') {
      e.preventDefault();
      sendKey(51, 0);
    } else if (e.key === 'Enter') {
      e.preventDefault();
      sendKey(36, 0);
    } else if (e.key === 'Escape') {
      e.preventDefault();
      sendKey(53, 0);
    }
  });

  document.querySelectorAll('.kb-btn[data-key]').forEach((btn) => {
    btn.addEventListener('click', () => {
      sendKey(parseInt(btn.dataset.key, 10), 0);
    });
  });

  // --- Dim overlay ---
  dimBtn.addEventListener('click', () => dimOverlay.classList.remove('hidden'));
  dimOverlay.addEventListener('click', () => dimOverlay.classList.add('hidden'));

  // --- Settings ---
  sensSlider.value = prefs.sensitivity;
  sensVal.textContent = `${prefs.sensitivity.toFixed(1)}×`;
  accelSlider.value = prefs.accel;
  accelVal.textContent = prefs.accel.toFixed(1);
  naturalScrollToggle.checked = prefs.naturalScroll;
  naturalSwipeToggle.checked = prefs.naturalSwipe;
  wakeLockToggle.checked = prefs.wakeLock;

  settingsBtn.addEventListener('click', () => settingsSheet.classList.remove('hidden'));
  closeSettingsBtn.addEventListener('click', () => settingsSheet.classList.add('hidden'));
  settingsSheet.addEventListener('click', (e) => {
    if (e.target === settingsSheet) settingsSheet.classList.add('hidden');
  });

  sensSlider.addEventListener('input', () => {
    prefs.sensitivity = parseFloat(sensSlider.value);
    sensVal.textContent = `${prefs.sensitivity.toFixed(1)}×`;
    localStorage.setItem('tv_sens', String(prefs.sensitivity));
  });

  accelSlider.addEventListener('input', () => {
    prefs.accel = parseFloat(accelSlider.value);
    accelVal.textContent = prefs.accel.toFixed(1);
    localStorage.setItem('tv_accel', String(prefs.accel));
  });

  naturalScrollToggle.addEventListener('change', () => {
    prefs.naturalScroll = naturalScrollToggle.checked;
    localStorage.setItem('tv_nat_scroll', String(prefs.naturalScroll));
  });

  naturalSwipeToggle.addEventListener('change', () => {
    prefs.naturalSwipe = naturalSwipeToggle.checked;
    localStorage.setItem('tv_nat_swipe', String(prefs.naturalSwipe));
  });

  wakeLockToggle.addEventListener('change', () => {
    prefs.wakeLock = wakeLockToggle.checked;
    localStorage.setItem('tv_wakelock', String(prefs.wakeLock));
    if (prefs.wakeLock) requestWakeLock();
    else releaseWakeLock();
  });

  reconnectBtn.addEventListener('click', () => {
    settingsSheet.classList.add('hidden');
    connect();
  });

  // --- Screen Wake Lock ---
  async function requestWakeLock() {
    if (!prefs.wakeLock || !('wakeLock' in navigator)) return;
    try {
      wakeLockSentinel = await navigator.wakeLock.request('screen');
    } catch {}
  }

  function releaseWakeLock() {
    if (wakeLockSentinel) {
      wakeLockSentinel.release().catch(() => {});
      wakeLockSentinel = null;
    }
  }

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') {
      requestWakeLock();
      if (!ws || ws.readyState !== WebSocket.OPEN) connect();
    }
  });

  requestWakeLock();
  connect();
})();
