const $ = (id) => document.getElementById(id);

const urlParams = new URLSearchParams(window.location.search);
let currentRoom = (urlParams.get('room') || 'LIVE').toUpperCase();
let currentMode = urlParams.get('mode') === 'remote' ? 'remote' : 'prompter';

const state = {
  script: '',
  format: '9:16',
  playing: false,
  speed: 45,
  fontSize: 38,
  zoneHeight: 38,
  mirror: false,
  countdown: 3,
  voiceFollow: false,
  scrollRatio: 0,
};

let ws = null;
let rafId = null;
let lastTs = 0;
let scrollAccum = 0;
let lastSyncSent = 0;
let wakeLock = null;
let cameraStream = null;
let rawMicForVideo = null;
let studioAudioCtx = null;
let studioAudioEnabled = true;
let studioVideoEnabled = true;
let dynamicZoomEnabled = true;
let trimSilenceEnabled = true;
let vocalIntensity = 0;
let currentZoom = 1.0;
let baseCameraZoom = 0.8;
let dramaticMarks = [];
let recStartTs = 0;
let voiceIntensityAnalyser = null;
let videoCanvas = null;
let videoCtx = null;
let videoRafId = null;
let autoBrightness = 1.08;
let mediaRecorder = null;
let recordedChunks = [];
let recTimerInterval = null;
let recSeconds = 0;
let voiceActive = true;
let audioCtx = null;
let micStream = null;
let micInterval = null;
let countdownTimer = null;

// ---------------- Toast ----------------
let toastTimer = null;
function showToast(msg) {
  const el = $('toast');
  el.textContent = msg;
  el.classList.remove('hidden');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.add('hidden'), 2600);
}

// ---------------- Format Script HTML ----------------
function escapeHtml(text) {
  return text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');
}

function renderScriptHtml(raw) {
  let html = escapeHtml(raw || '');
  html = html.replace(/\*\*(.+?)\*\*/g, '<span class="hl">$1</span>');
  html = html.replace(/\[PAUSA\]/gi, '<span class="pause-badge">PAUSA</span>');
  return html;
}

function updateScriptStats(raw) {
  const words = (raw || '').trim().split(/\s+/).filter(Boolean).length;
  // Approximate reading WPM mapped from px/sec speed (45 px/s ~ 130 WPM)
  const wpm = Math.max(80, Math.round((state.speed / 45) * 130));
  const seconds = Math.round((words / wpm) * 60);
  const mins = Math.floor(seconds / 60);
  const secs = seconds % 60;
  $('lblWordCount').textContent = `${words} palavras`;
  $('lblEstDuration').textContent =
    mins > 0 ? `~${mins}m ${String(secs).padStart(2, '0')}s` : `~${secs}s`;
}

// ---------------- Wake Lock ----------------
async function requestWakeLock() {
  if (!('wakeLock' in navigator)) return;
  try {
    wakeLock = await navigator.wakeLock.request('screen');
  } catch {
    // Ignore on unsupported browsers
  }
}

function releaseWakeLock() {
  if (wakeLock) {
    wakeLock.release().catch(() => {});
    wakeLock = null;
  }
}

// ---------------- Apply State to UI ----------------
function applyStateToUI() {
  // Format
  const pv = $('prompterView');
  pv.classList.toggle('format-916', state.format === '9:16');
  pv.classList.toggle('format-169', state.format === '16:9');
  $('btnFormat916').classList.toggle('active', state.format === '9:16');
  $('btnFormat169').classList.toggle('active', state.format === '16:9');
  $('btnRemoteFormat916').classList.toggle('active', state.format === '9:16');
  $('btnRemoteFormat169').classList.toggle('active', state.format === '16:9');
  $('zoneHeightWrapper').classList.toggle('hidden', state.format !== '9:16');

  // Zone height CSS var
  document.documentElement.style.setProperty('--zone-height', `${state.zoneHeight}%`);

  // Text & font
  const pt = $('prompterText');
  pt.innerHTML = renderScriptHtml(state.script);
  pt.style.fontSize = `${state.fontSize}px`;
  pt.classList.toggle('mirrored', Boolean(state.mirror));

  if (document.activeElement !== $('scriptEditor')) {
    $('scriptEditor').value = state.script;
  }
  updateScriptStats(state.script);

  // Sliders & Labels
  $('rngSpeed').value = state.speed;
  $('lblSpeed').textContent = state.speed;
  $('rngRemoteSpeed').value = state.speed;
  $('lblRemoteSpeed').textContent = state.speed;

  $('rngFontSize').value = state.fontSize;
  $('lblFontSize').textContent = state.fontSize;
  $('rngRemoteFont').value = state.fontSize;
  $('lblRemoteFont').textContent = state.fontSize;

  $('rngZoneHeight').value = state.zoneHeight;
  $('lblZoneHeight').textContent = state.zoneHeight;
  $('rngRemoteZone').value = state.zoneHeight;
  $('lblRemoteZone').textContent = state.zoneHeight;

  $('rngRemoteCountdown').value = state.countdown;
  $('lblRemoteCountdown').textContent = state.countdown;

  // Mirror & Voice buttons
  $('btnMirror').classList.toggle('active', state.mirror);
  $('btnRemoteMirror').classList.toggle('active', state.mirror);

  $('btnVoiceFollow').classList.toggle('active', state.voiceFollow);
  $('btnVoiceFollow').textContent = `🎙 Voz: ${state.voiceFollow ? 'On' : 'Off'}`;
  $('btnRemoteVoice').classList.toggle('active', state.voiceFollow);
  $('btnRemoteVoice').textContent = `🎙 Seguir Voz: ${state.voiceFollow ? 'On' : 'Off'}`;

  // Play / Pause buttons
  $('btnPlayPause').textContent = state.playing ? '⏸ Pausar' : '▶ Iniciar';
  $('btnMiniPlay').textContent = state.playing ? '⏸' : '▶';
  $('btnRemotePlay').textContent = state.playing
    ? '⏸ Pausar no iPhone (Espaço)'
    : '▶ Iniciar no iPhone (Espaço)';

  // Progress bar on remote
  const pct = Math.round((state.scrollRatio || 0) * 100);
  $('lblRemoteProgress').textContent = `${pct}%`;
  $('remoteProgressBar').style.width = `${pct}%`;
}

// ---------------- Scroll Engine ----------------
function startScrollLoop() {
  if (rafId) return;
  lastTs = performance.now();
  scrollAccum = 0;
  requestWakeLock();

  const step = (ts) => {
    if (!state.playing) {
      rafId = null;
      releaseWakeLock();
      return;
    }

    const dt = Math.min(0.1, (ts - lastTs) / 1000);
    lastTs = ts;

    const shouldScroll = !state.voiceFollow || voiceActive;
    if (shouldScroll) {
      const container = $('scrollContainer');
      const maxScroll = Math.max(1, container.scrollHeight - container.clientHeight);
      scrollAccum += state.speed * dt;
      if (scrollAccum >= 1) {
        const px = Math.floor(scrollAccum);
        scrollAccum -= px;
        container.scrollTop += px;
      }

      const ratio = Math.min(1, container.scrollTop / maxScroll);
      state.scrollRatio = ratio;

      if (ts - lastSyncSent > 180) {
        lastSyncSent = ts;
        sendWS({ type: 'scroll_sync', scrollRatio: ratio });
      }

      if (container.scrollTop >= maxScroll - 2) {
        patchState({ playing: false, scrollRatio: 1 });
        return;
      }
    }

    rafId = requestAnimationFrame(step);
  };

  rafId = requestAnimationFrame(step);
}

function stopScrollLoop() {
  if (rafId) {
    cancelAnimationFrame(rafId);
    rafId = null;
  }
  releaseWakeLock();
}

function triggerPlayWithCountdown() {
  if (state.playing) {
    patchState({ playing: false });
    return;
  }
  if (currentMode === 'remote' || !state.countdown) {
    patchState({ playing: true });
    return;
  }

  let left = state.countdown;
  const overlay = $('countdownOverlay');
  const num = $('countdownNumber');
  overlay.classList.remove('hidden');
  num.textContent = left;

  clearInterval(countdownTimer);
  countdownTimer = setInterval(() => {
    left -= 1;
    if (left <= 0) {
      clearInterval(countdownTimer);
      overlay.classList.add('hidden');
      patchState({ playing: true });
    } else {
      num.textContent = left;
    }
  }, 1000);
}

function jumpParagraph(direction) {
  const container = $('scrollContainer');
  const stepPx = Math.round(container.clientHeight * 0.45) * direction;
  container.scrollBy({ top: stepPx, behavior: 'smooth' });
}

function resetScroll() {
  clearInterval(countdownTimer);
  $('countdownOverlay').classList.add('hidden');
  $('scrollContainer').scrollTop = 0;
  state.scrollRatio = 0;
  state.playing = false;
  stopScrollLoop();
  applyStateToUI();
  sendWS({ type: 'command', command: 'reset_scroll' });
}

// ---------------- Voice Follow (Web Audio RMS threshold) ----------------
async function toggleVoiceFollow(nextVal) {
  if (nextVal) {
    if (!navigator.mediaDevices?.getUserMedia) {
      showToast('Microfone requer HTTPS ou localhost no Safari.');
      return;
    }
    try {
      micStream = await navigator.mediaDevices.getUserMedia({ audio: true });
      audioCtx = new (window.AudioContext || window.webkitAudioContext)();
      const src = audioCtx.createMediaStreamSource(micStream);
      const analyser = audioCtx.createAnalyser();
      analyser.fftSize = 512;
      src.connect(analyser);
      const buf = new Uint8Array(analyser.fftSize);
      let lastSpeech = performance.now();

      micInterval = setInterval(() => {
        analyser.getByteTimeDomainData(buf);
        let sum = 0;
        for (let i = 0; i < buf.length; i += 1) {
          const v = (buf[i] - 128) / 128;
          sum += v * v;
        }
        const rms = Math.sqrt(sum / buf.length);
        if (rms > 0.022) {
          lastSpeech = performance.now();
          voiceActive = true;
        } else if (performance.now() - lastSpeech > 700) {
          voiceActive = false;
        }
      }, 90);
    } catch {
      showToast('Permissão de microfone negada.');
      return;
    }
  } else {
    clearInterval(micInterval);
    if (micStream) {
      micStream.getTracks().forEach((t) => t.stop());
      micStream = null;
    }
    if (audioCtx) {
      audioCtx.close().catch(() => {});
      audioCtx = null;
    }
    voiceActive = true;
  }

  patchState({ voiceFollow: nextVal });
}

// ---------------- Studio Voice Mastering Chain (Web Audio API) ----------------
const GATE_WORKLET_CODE = `
class VoiceGateProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.env = 0;
    this.gain = 1;
  }
  process(inputs, outputs) {
    const input = inputs[0];
    const output = outputs[0];
    if (!input || !input[0]) return true;
    const chIn = input[0];
    const chOut = output[0];
    const openThresh = 0.014;
    const floorGain = 0.22; // -13 dB on room echo tails without cutting abruptly
    for (let i = 0; i < chIn.length; i += 1) {
      const abs = Math.abs(chIn[i]);
      this.env = abs > this.env ? 0.92 * this.env + 0.08 * abs : 0.9985 * this.env + 0.0015 * abs;
      const target = this.env >= openThresh ? 1.0 : floorGain;
      const coeff = target > this.gain ? 0.015 : 0.0008;
      this.gain += (target - this.gain) * coeff;
      chOut[i] = chIn[i] * this.gain;
    }
    return true;
  }
}
registerProcessor('voice-gate', VoiceGateProcessor);
`;

const isIOS = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
  (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);

async function buildStudioVoiceTrack(rawStream) {
  const AudioCtx = window.AudioContext || window.webkitAudioContext;
  // On iOS Safari, MediaStreamAudioDestinationNode often produces silent audio in MediaRecorder;
  // use the native getUserMedia audio track directly (with hardware noiseSuppression/echoCancellation).
  if (isIOS || !AudioCtx || !studioAudioEnabled) return rawStream;

  if (studioAudioCtx) {
    studioAudioCtx.close().catch(() => {});
  }
  studioAudioCtx = new AudioCtx();
  if (studioAudioCtx.state === 'suspended') {
    await studioAudioCtx.resume().catch(() => {});
  }
  const source = studioAudioCtx.createMediaStreamSource(rawStream);

  // 0. Soft Expander / Noise Gate to suppress room echo tails (skip AudioWorklet on iOS Safari where it can output silence to MediaRecorder)
  let gateNode = null;
  if (!isIOS && studioAudioCtx.audioWorklet) {
    try {
      const blob = new Blob([GATE_WORKLET_CODE], { type: 'application/javascript' });
      const url = URL.createObjectURL(blob);
      await studioAudioCtx.audioWorklet.addModule(url);
      URL.revokeObjectURL(url);
      gateNode = new AudioWorkletNode(studioAudioCtx, 'voice-gate');
    } catch {
      gateNode = null;
    }
  }

  // 1. High-pass filter (75 Hz) removes rumble while keeping full chest bass
  const hpf = studioAudioCtx.createBiquadFilter();
  hpf.type = 'highpass';
  hpf.frequency.value = 75;
  hpf.Q.value = 0.7;

  // 2. Room resonance / boxiness cut (320 Hz, -3.5 dB) reduces room echo coloration
  const roomCut = studioAudioCtx.createBiquadFilter();
  roomCut.type = 'peaking';
  roomCut.frequency.value = 320;
  roomCut.Q.value = 1.4;
  roomCut.gain.value = -3.5;

  // 3. Natural bass warmth (130 Hz, +1.5 dB)
  const warmth = studioAudioCtx.createBiquadFilter();
  warmth.type = 'peaking';
  warmth.frequency.value = 130;
  warmth.Q.value = 0.9;
  warmth.gain.value = 1.5;

  // 4. Vocal clarity & articulation (3.5 kHz, +2.2 dB)
  const presence = studioAudioCtx.createBiquadFilter();
  presence.type = 'peaking';
  presence.frequency.value = 3500;
  presence.Q.value = 1.1;
  presence.gain.value = 2.2;

  // 5. Smooth air shelf (11 kHz, +1.2 dB)
  const air = studioAudioCtx.createBiquadFilter();
  air.type = 'highshelf';
  air.frequency.value = 11000;
  air.gain.value = 1.2;

  // 6. Gentle vocal leveler (avoids pumping room reverb)
  const compressor = studioAudioCtx.createDynamicsCompressor();
  compressor.threshold.value = -18;
  compressor.knee.value = 14;
  compressor.ratio.value = 2.8;
  compressor.attack.value = 0.008;
  compressor.release.value = 0.14;

  // 7. Output makeup gain
  const makeup = studioAudioCtx.createGain();
  makeup.gain.value = 1.15;

  // 8. Master brickwall limiter (-1.5 dB)
  const limiter = studioAudioCtx.createDynamicsCompressor();
  limiter.threshold.value = -1.5;
  limiter.knee.value = 0;
  limiter.ratio.value = 20;
  limiter.attack.value = 0.001;
  limiter.release.value = 0.05;

  const dest = studioAudioCtx.createMediaStreamDestination();
  voiceIntensityAnalyser = studioAudioCtx.createAnalyser();
  voiceIntensityAnalyser.fftSize = 256;

  let chain = source;
  if (gateNode) {
    chain = chain.connect(gateNode);
  }
  chain
    .connect(hpf)
    .connect(roomCut)
    .connect(warmth)
    .connect(presence)
    .connect(air)
    .connect(compressor)
    .connect(makeup)
    .connect(limiter);

  limiter.connect(voiceIntensityAnalyser);
  limiter.connect(dest);

  return new MediaStream([
    ...rawStream.getVideoTracks(),
    ...dest.stream.getAudioTracks(),
  ]);
}

// ---------------- Studio Video WebGL Filmic Pipeline (Anti-Blowout + Shadow Lift + Dynamic Zoom) ----------------
let glProgram = null;
let glTexture = null;
let glExposureLoc = null;
let glShadowLoc = null;
let glZoomLoc = null;

function initWebGLVideo(canvas) {
  const gl = canvas.getContext('webgl', { preserveDrawingBuffer: false });
  if (!gl) return null;

  const vsSrc = `
    attribute vec2 a_pos;
    varying vec2 v_uv;
    void main() {
      v_uv = vec2(a_pos.x * 0.5 + 0.5, 0.5 - a_pos.y * 0.5);
      gl_Position = vec4(a_pos, 0.0, 1.0);
    }
  `;
  const fsSrc = `
    precision mediump float;
    uniform sampler2D u_tex;
    uniform float u_exposure;
    uniform float u_shadowLift;
    uniform float u_zoom;
    varying vec2 v_uv;

    void main() {
      vec2 zoomedUv = (v_uv - 0.5) / u_zoom + 0.5;
      vec3 c = vec3(0.0);
      if (zoomedUv.x >= 0.0 && zoomedUv.x <= 1.0 && zoomedUv.y >= 0.0 && zoomedUv.y <= 1.0) {
        c = texture2D(u_tex, zoomedUv).rgb;
      }
      c *= u_exposure;

      // Soft-knee highlight recovery (prevents blown-out skin highlights)
      float luma = dot(c, vec3(0.299, 0.587, 0.114));
      if (luma > 0.68) {
        float excess = luma - 0.68;
        float compressed = 0.68 + excess / (1.0 + excess * 2.4);
        c *= compressed / max(luma, 0.0001);
      }

      // Gentle shadow lift without affecting highlights
      float shadowMask = pow(1.0 - clamp(luma, 0.0, 1.0), 2.2);
      c += vec3(u_shadowLift * shadowMask);

      // Filmic subtle contrast & natural saturation
      c = clamp(c, 0.0, 1.0);
      c = mix(c, c * c * (3.0 - 2.0 * c), 0.18);
      float newLuma = dot(c, vec3(0.299, 0.587, 0.114));
      c = mix(vec3(newLuma), c, 1.07);

      gl_FragColor = vec4(clamp(c, 0.0, 1.0), 1.0);
    }
  `;

  const compile = (type, src) => {
    const s = gl.createShader(type);
    gl.shaderSource(s, src);
    gl.compileShader(s);
    return s;
  };
  const prog = gl.createProgram();
  gl.attachShader(prog, compile(gl.VERTEX_SHADER, vsSrc));
  gl.attachShader(prog, compile(gl.FRAGMENT_SHADER, fsSrc));
  gl.linkProgram(prog);
  gl.useProgram(prog);

  const buf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
  const posLoc = gl.getAttribLocation(prog, 'a_pos');
  gl.enableVertexAttribArray(posLoc);
  gl.vertexAttribPointer(posLoc, 2, gl.FLOAT, false, 0, 0);

  const tex = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);

  glProgram = prog;
  glTexture = tex;
  glExposureLoc = gl.getUniformLocation(prog, 'u_exposure');
  glShadowLoc = gl.getUniformLocation(prog, 'u_shadowLift');
  glZoomLoc = gl.getUniformLocation(prog, 'u_zoom');
  return gl;
}

function startStudioVideoPipeline(rawStream) {
  const video = $('cameraPreview');
  if (!studioVideoEnabled && !dynamicZoomEnabled) {
    video.style.filter = 'none';
    video.style.transform = 'scaleX(-1)';
    return rawStream;
  }

  if (!videoCanvas) {
    videoCanvas = document.createElement('canvas');
    videoCtx = initWebGLVideo(videoCanvas);
  }

  const sampleCanvas = document.createElement('canvas');
  sampleCanvas.width = 32;
  sampleCanvas.height = 32;
  const sampleCtx = sampleCanvas.getContext('2d', { willReadFrequently: true });
  const audioBuf = voiceIntensityAnalyser ? new Uint8Array(voiceIntensityAnalyser.fftSize) : null;
  let frameCount = 0;
  let targetExposure = 0.96;
  let targetShadowLift = 0.06;

  const drawFrame = () => {
    if (!rawMicForVideo) {
      videoRafId = null;
      return;
    }
    if (video.readyState >= 2 && video.videoWidth > 0) {
      if (videoCanvas.width !== video.videoWidth || videoCanvas.height !== video.videoHeight) {
        videoCanvas.width = video.videoWidth;
        videoCanvas.height = video.videoHeight;
      }

      // Compute vocal intensity for Dynamic Zoom punch-in/pull-back
      if (dynamicZoomEnabled && voiceIntensityAnalyser && audioBuf) {
        voiceIntensityAnalyser.getByteTimeDomainData(audioBuf);
        let sum = 0;
        for (let i = 0; i < audioBuf.length; i += 1) {
          const v = (audioBuf[i] - 128) / 128;
          sum += v * v;
        }
        const rms = Math.sqrt(sum / audioBuf.length);
        vocalIntensity = Math.min(1, Math.max(0, (rms - 0.025) * 6.5));
        const targetZoom = 1.0 + vocalIntensity * 0.14; // up to 1.14x punch-in
        currentZoom += (targetZoom - currentZoom) * 0.06;
      } else {
        currentZoom += (1.0 - currentZoom) * 0.1;
      }

      // Measure both average luminance and 95th percentile highlights every ~1s
      frameCount += 1;
      if (studioVideoEnabled && frameCount % 30 === 1) {
        sampleCtx.drawImage(video, 0, 0, 32, 32);
        const { data } = sampleCtx.getImageData(0, 0, 32, 32);
        const lumas = [];
        let lumaSum = 0;
        for (let i = 0; i < data.length; i += 4) {
          const l = 0.299 * data[i] + 0.587 * data[i + 1] + 0.114 * data[i + 2];
          lumas.push(l);
          lumaSum += l;
        }
        lumas.sort((a, b) => a - b);
        const avgLuma = lumaSum / lumas.length;
        const p95 = lumas[Math.floor(lumas.length * 0.95)];

        if (p95 > 215) {
          targetExposure = Math.max(0.82, 1.0 - (p95 - 215) / 180);
        } else if (avgLuma < 95) {
          targetExposure = Math.min(1.12, 1.0 + (95 - avgLuma) / 300);
        } else {
          targetExposure = 0.98;
        }
        targetShadowLift = avgLuma < 120 ? 0.08 : 0.04;
        autoBrightness = targetExposure;
      } else if (!studioVideoEnabled) {
        targetExposure = 1.0;
        targetShadowLift = 0.0;
        autoBrightness = 1.0;
      }

      if (videoCtx && glProgram) {
        const gl = videoCtx;
        gl.viewport(0, 0, videoCanvas.width, videoCanvas.height);
        gl.bindTexture(gl.TEXTURE_2D, glTexture);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);
        const effectiveZoom = baseCameraZoom * currentZoom;
        gl.uniform1f(glExposureLoc, targetExposure);
        gl.uniform1f(glShadowLoc, targetShadowLift);
        gl.uniform1f(glZoomLoc, effectiveZoom);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      }

      const effectiveZoom = baseCameraZoom * currentZoom;
      video.style.filter = studioVideoEnabled
        ? `brightness(${autoBrightness.toFixed(2)}) contrast(1.02) saturate(1.06)`
        : 'none';
      video.style.transform = `scaleX(-1) scale(${effectiveZoom.toFixed(3)})`;
    }
    videoRafId = requestAnimationFrame(drawFrame);
  };

  cancelAnimationFrame(videoRafId);
  videoRafId = requestAnimationFrame(drawFrame);

  // On iOS Safari, canvas.captureStream() often freezes MediaRecorder frames; keep native video track for recording
  if (!isIOS && typeof videoCanvas.captureStream === 'function') {
    const processedVideoStream = videoCanvas.captureStream(30);
    return new MediaStream([
      ...processedVideoStream.getVideoTracks(),
      ...rawStream.getAudioTracks(),
    ]);
  }
  return rawStream;
}

// ---------------- Camera Preview & High-Quality Recording ----------------
async function ensureCameraWithAudio() {
  if (!navigator.mediaDevices?.getUserMedia) {
    showToast('Câmera/microfone no iPhone exigem HTTPS (no Mac localhost já funciona).');
    return null;
  }
  const hasAudio = cameraStream && cameraStream.getAudioTracks().length > 0;
  if (cameraStream && hasAudio) return cameraStream;

  if (cameraStream) {
    cameraStream.getTracks().forEach((t) => t.stop());
  }
  if (rawMicForVideo) {
    rawMicForVideo.getTracks().forEach((t) => t.stop());
  }

  rawMicForVideo = await navigator.mediaDevices.getUserMedia({
    video: {
      facingMode: 'user',
      width: { ideal: 1280 },
      height: { ideal: 720 },
      frameRate: { ideal: 30, max: 60 },
    },
    audio: {
      echoCancellation: true,
      noiseSuppression: true,
      autoGainControl: isIOS || !studioAudioEnabled,
    },
  });

  const video = $('cameraPreview');
  video.srcObject = rawMicForVideo;
  video.classList.remove('hidden');
  $('btnToggleCamera').classList.add('active');
  enterCleanMode();

  const withAudio = await buildStudioVoiceTrack(rawMicForVideo);
  cameraStream = startStudioVideoPipeline(withAudio);
  return cameraStream;
}

function enterCleanMode() {
  $('topbar').classList.add('hidden');
  $('prompterControls').classList.add('hidden');
  $('btnShowChrome').classList.add('hidden');
  $('minimalBar').classList.remove('hidden');
}

function exitCleanMode() {
  $('topbar').classList.remove('hidden');
  $('prompterControls').classList.remove('hidden');
  $('minimalBar').classList.add('hidden');
  $('btnShowChrome').classList.add('hidden');
}

async function toggleCamera() {
  const video = $('cameraPreview');
  if (cameraStream || rawMicForVideo) {
    if (mediaRecorder && mediaRecorder.state === 'recording') {
      stopRecording();
    }
    cancelAnimationFrame(videoRafId);
    videoRafId = null;
    if (cameraStream) cameraStream.getTracks().forEach((t) => t.stop());
    if (rawMicForVideo) rawMicForVideo.getTracks().forEach((t) => t.stop());
    if (studioAudioCtx) {
      studioAudioCtx.close().catch(() => {});
      studioAudioCtx = null;
    }
    cameraStream = null;
    rawMicForVideo = null;
    video.srcObject = null;
    video.style.filter = 'none';
    video.classList.add('hidden');
    $('btnToggleCamera').classList.remove('active');
    exitCleanMode();
    return;
  }

  try {
    await ensureCameraWithAudio();
  } catch {
    showToast('Não foi possível abrir câmera/microfone.');
  }
}

function pickSupportedMimeType() {
  const candidates = [
    'video/mp4;codecs=avc1,mp4a.40.2',
    'video/mp4',
    'video/webm;codecs=vp9,opus',
    'video/webm;codecs=vp8,opus',
    'video/webm',
  ];
  for (const type of candidates) {
    if (typeof MediaRecorder !== 'undefined' && MediaRecorder.isTypeSupported(type)) {
      return type;
    }
  }
  return '';
}

function stopRecording() {
  if (mediaRecorder && mediaRecorder.state === 'recording') {
    mediaRecorder.stop();
  }
  clearInterval(recTimerInterval);
  $('btnRecordVideo').classList.remove('recording');
  $('btnRecordVideo').textContent = '● Gravar';
  $('btnMiniRecord').classList.remove('recording');
  $('btnMiniRecord').textContent = '● Gravar';
  $('recTimer').classList.add('hidden');
  $('miniRecTimer').classList.add('hidden');
}

async function toggleRecording() {
  if (mediaRecorder && mediaRecorder.state === 'recording') {
    stopRecording();
    return;
  }

  let stream;
  try {
    stream = await ensureCameraWithAudio();
  } catch {
    showToast('Permissão de câmera/microfone negada.');
    return;
  }
  if (!stream) return;

  recordedChunks = [];
  const mimeType = pickSupportedMimeType();
  const options = {
    videoBitsPerSecond: 8_000_000, // 8 Mbps high quality
    audioBitsPerSecond: 192_000,
  };
  if (mimeType) options.mimeType = mimeType;

  try {
    mediaRecorder = new MediaRecorder(stream, options);
  } catch {
    mediaRecorder = new MediaRecorder(stream);
  }

  mediaRecorder.ondataavailable = (ev) => {
    if (ev.data && ev.data.size > 0) recordedChunks.push(ev.data);
  };

  mediaRecorder.onstop = async () => {
    const type = mediaRecorder.mimeType || 'video/mp4';
    const ext = type.includes('webm') ? 'webm' : 'mp4';
    const filename = `teleprompter-${state.format.replace(':', 'x')}-${Date.now()}.${ext}`;
    const blob = new Blob(recordedChunks, { type });

    if (trimSilenceEnabled) {
      showToast('Processando corte de silêncio e pausas dramáticas...');
    }

    // Save to teleprompter-app/recordings/ (and trim silences if enabled)
    let downloadHref = null;
    let downloadName = filename;
    try {
      const qs = new URLSearchParams({
        name: filename,
        trimSilence: trimSilenceEnabled ? '1' : '0',
        dramaticMarks: dramaticMarks.map((m) => m.toFixed(2)).join(','),
      });
      const res = await fetch(`/api/recordings?${qs.toString()}`, {
        method: 'POST',
        headers: { 'Content-Type': type },
        body: blob,
      });
      if (res.ok) {
        const data = await res.json();
        downloadHref = data.downloadUrl;
        downloadName = data.filename || filename;
        showToast(
          data.edited
            ? `Vídeo editado salvo em recordings/${downloadName}`
            : `Vídeo salvo em recordings/${downloadName}`
        );
      }
    } catch {
      // Fallback to browser download only
    }

    const url = downloadHref || URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = downloadName;
    document.body.appendChild(a);
    a.click();
    a.remove();
    if (!downloadHref) {
      setTimeout(() => URL.revokeObjectURL(url), 10000);
    }
  };

  // Reset dramatic pause timestamps for this take
  dramaticMarks = [];
  recStartTs = performance.now();
  // Pre-seed dramatic mark if script has rhetorical questions '?' or [PAUSA]
  const lines = (state.script || '').split('\n');
  const estTotalSec = Math.max(5, Math.round(((state.script || '').split(/\s+/).length / 130) * 60));
  lines.forEach((line, idx) => {
    if (line.includes('?') || /\[PAUSA\]/i.test(line)) {
      const approxSec = (idx / Math.max(1, lines.length)) * estTotalSec;
      dramaticMarks.push(approxSec);
    }
  });

  mediaRecorder.start(1000);
  recSeconds = 0;
  $('recTimer').textContent = '● 00:00';
  $('recTimer').classList.remove('hidden');
  $('miniRecTimer').textContent = '● 00:00';
  $('miniRecTimer').classList.remove('hidden');
  $('btnRecordVideo').classList.add('recording');
  $('btnRecordVideo').textContent = '■ Parar';
  $('btnMiniRecord').classList.add('recording');
  $('btnMiniRecord').textContent = '■ Parar';
  enterCleanMode();

  clearInterval(recTimerInterval);
  recTimerInterval = setInterval(() => {
    recSeconds += 1;
    const m = String(Math.floor(recSeconds / 60)).padStart(2, '0');
    const s = String(recSeconds % 60).padStart(2, '0');
    const label = `● ${m}:${s}`;
    $('recTimer').textContent = label;
    $('miniRecTimer').textContent = label;
  }, 1000);
}

// ---------------- WebSocket Sync ----------------
function sendWS(payload) {
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify(payload));
  }
}

function patchState(patch) {
  Object.assign(state, patch);
  applyStateToUI();
  if ('playing' in patch) {
    if (state.playing) startScrollLoop();
    else stopScrollLoop();
  }
  sendWS({ type: 'state_patch', patch });
}

function connectWS() {
  if (ws) {
    ws.close();
  }
  const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
  const wsUrl = `${proto}//${window.location.host}/ws?room=${encodeURIComponent(
    currentRoom
  )}&role=${encodeURIComponent(currentMode)}`;

  ws = new WebSocket(wsUrl);

  ws.onopen = () => {
    $('wsDot').classList.add('connected');
    $('roomBadge').textContent = `Sala: ${currentRoom}`;
    refreshPairingInfo();
  };

  ws.onclose = () => {
    $('wsDot').classList.remove('connected');
    setTimeout(connectWS, 2000);
  };

  ws.onmessage = (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }

    if (msg.type === 'init' && msg.state) {
      Object.assign(state, msg.state);
      applyStateToUI();
      if (state.playing && currentMode === 'prompter') startScrollLoop();
    } else if (msg.type === 'state_patch' && msg.patch) {
      Object.assign(state, msg.patch);
      applyStateToUI();
      if ('playing' in msg.patch) {
        if (state.playing && currentMode === 'prompter') startScrollLoop();
        else if (!state.playing) stopScrollLoop();
      }
    } else if (msg.type === 'scroll_sync' && typeof msg.scrollRatio === 'number') {
      state.scrollRatio = msg.scrollRatio;
      const pct = Math.round(msg.scrollRatio * 100);
      $('lblRemoteProgress').textContent = `${pct}%`;
      $('remoteProgressBar').style.width = `${pct}%`;
    } else if (msg.type === 'presence') {
      const count = msg.count || 1;
      $('presenceBadge').textContent =
        count === 1 ? '1 dispositivo na sala' : `${count} dispositivos sincronizados`;
    } else if (msg.type === 'command') {
      if (msg.command === 'reset_scroll') {
        $('scrollContainer').scrollTop = 0;
        state.scrollRatio = 0;
        state.playing = false;
        stopScrollLoop();
        applyStateToUI();
      } else if (msg.command === 'jump_paragraph') {
        jumpParagraph(msg.value || 1);
      }
    }
  };
}

// ---------------- Pairing QR & URL ----------------
async function refreshPairingInfo() {
  try {
    const res = await fetch('/api/info');
    const info = await res.json();
    const pairUrl = `${info.lanOrigin}/?room=${encodeURIComponent(currentRoom)}&mode=prompter`;
    $('pairingUrlInput').value = pairUrl;
    $('qrImage').src = `/api/qr?url=${encodeURIComponent(pairUrl)}`;
  } catch {
    const fallback = `${window.location.origin}/?room=${encodeURIComponent(currentRoom)}&mode=prompter`;
    $('pairingUrlInput').value = fallback;
  }
}

// ---------------- Auth & Per-User Drafts ----------------
let currentUser = null;
let authMode = 'login';
const DRAFTS_KEY = 'teleprompter_drafts_v1';

function setAuthMode(mode) {
  authMode = mode;
  $('tabLogin').classList.toggle('active', mode === 'login');
  $('tabRegister').classList.toggle('active', mode === 'register');
  $('fieldNameWrapper').classList.toggle('hidden', mode === 'login');
  $('authTitle').textContent = mode === 'login' ? 'Entrar na conta' : 'Criar conta';
  $('btnAuthSubmit').textContent = mode === 'login' ? 'Entrar' : 'Cadastrar';
  $('authError').classList.add('hidden');
}

function updateAuthUI() {
  if (currentUser) {
    $('btnAuthModal').textContent = `👤 ${currentUser.name.split(' ')[0]}`;
    $('authForm').classList.add('hidden');
    $('accountSummary').classList.remove('hidden');
    $('lblUserName').textContent = currentUser.name;
    $('lblUserEmail').textContent = currentUser.email;
    $('lblUserRoom').textContent = currentUser.defaultRoom || currentRoom;
  } else {
    $('btnAuthModal').textContent = 'Entrar / Conta';
    $('authForm').classList.remove('hidden');
    $('accountSummary').classList.add('hidden');
  }
}

async function fetchMe() {
  try {
    const res = await fetch('/api/auth/me');
    const data = await res.json();
    currentUser = data.user || null;
    updateAuthUI();
    if (currentUser && !urlParams.get('room') && currentUser.defaultRoom) {
      currentRoom = currentUser.defaultRoom;
      $('roomInput').value = currentRoom;
      connectWS();
    }
    await loadAndRenderDrafts();
  } catch {
    // Offline fallback
  }
}

function loadLocalDrafts() {
  try {
    return JSON.parse(localStorage.getItem(DRAFTS_KEY) || '[]');
  } catch {
    return [];
  }
}

async function loadAndRenderDrafts() {
  let drafts = [];
  if (currentUser) {
    try {
      const res = await fetch('/api/drafts');
      if (res.ok) {
        const data = await res.json();
        drafts = data.drafts || [];
      }
    } catch {
      drafts = loadLocalDrafts();
    }
  } else {
    drafts = loadLocalDrafts();
  }

  const list = $('draftsList');
  list.innerHTML = '';
  if (drafts.length === 0) {
    const li = document.createElement('li');
    li.className = 'draft-item';
    li.textContent = currentUser
      ? 'Nenhum rascunho salvo na sua conta.'
      : 'Nenhum rascunho salvo ainda.';
    list.appendChild(li);
    return;
  }

  drafts.forEach((d, idx) => {
    const li = document.createElement('li');
    li.className = 'draft-item';

    const btnLoad = document.createElement('button');
    btnLoad.type = 'button';
    btnLoad.textContent = `${d.title} (${d.format})`;
    btnLoad.onclick = () => {
      $('scriptEditor').value = d.script;
      patchState({ script: d.script, format: d.format });
      showToast('Rascunho enviado para o prompter');
    };

    const btnDel = document.createElement('button');
    btnDel.type = 'button';
    btnDel.className = 'draft-delete';
    btnDel.textContent = 'Excluir';
    btnDel.onclick = async () => {
      if (currentUser && d.id) {
        await fetch(`/api/drafts/${encodeURIComponent(d.id)}`, { method: 'DELETE' });
      } else {
        const next = loadLocalDrafts().filter((_, i) => i !== idx);
        localStorage.setItem(DRAFTS_KEY, JSON.stringify(next));
      }
      await loadAndRenderDrafts();
    };

    li.append(btnLoad, btnDel);
    list.appendChild(li);
  });
}

// ---------------- Mode Switch ----------------
function setMode(mode) {
  currentMode = mode;
  $('prompterView').classList.toggle('hidden', mode !== 'prompter');
  $('remoteView').classList.toggle('hidden', mode !== 'remote');
  $('btnModePrompter').classList.toggle('active', mode === 'prompter');
  $('btnModeRemote').classList.toggle('active', mode === 'remote');
  if (mode === 'prompter') {
    applyStateToUI();
  }
  sendWS({ type: 'set_role', role: mode });
}

// ---------------- Event Bindings ----------------
function bindEvents() {
  $('btnModePrompter').onclick = () => setMode('prompter');
  $('btnModeRemote').onclick = () => setMode('remote');

  $('btnFormat916').onclick = () => patchState({ format: '9:16' });
  $('btnFormat169').onclick = () => patchState({ format: '16:9' });
  $('btnRemoteFormat916').onclick = () => patchState({ format: '9:16' });
  $('btnRemoteFormat169').onclick = () => patchState({ format: '16:9' });

  $('btnPlayPause').onclick = triggerPlayWithCountdown;
  $('btnQuickScript').onclick = () => {
    $('quickScriptInput').value = state.script || '';
    $('quickScriptModal').classList.remove('hidden');
  };
  $('btnCloseQuickScript').onclick = () => $('quickScriptModal').classList.add('hidden');
  $('btnApplyQuickScript').onclick = () => {
    const nextText = $('quickScriptInput').value;
    $('scriptEditor').value = nextText;
    patchState({ script: nextText });
    $('quickScriptModal').classList.add('hidden');
    showToast('Roteiro atualizado!');
  };
  $('btnRemotePlay').onclick = () => patchState({ playing: !state.playing });

  $('btnResetScroll').onclick = resetScroll;
  $('btnRemoteReset').onclick = resetScroll;

  $('btnRemotePrev').onclick = () => sendWS({ type: 'command', command: 'jump_paragraph', value: -1 });
  $('btnRemoteNext').onclick = () => sendWS({ type: 'command', command: 'jump_paragraph', value: 1 });

  $('rngSpeed').oninput = (e) => patchState({ speed: Number(e.target.value) });
  $('rngRemoteSpeed').oninput = (e) => patchState({ speed: Number(e.target.value) });

  $('rngFontSize').oninput = (e) => patchState({ fontSize: Number(e.target.value) });
  $('rngRemoteFont').oninput = (e) => patchState({ fontSize: Number(e.target.value) });

  $('rngZoneHeight').oninput = (e) => patchState({ zoneHeight: Number(e.target.value) });
  $('rngRemoteZone').oninput = (e) => patchState({ zoneHeight: Number(e.target.value) });

  $('rngCameraZoom').oninput = (e) => {
    baseCameraZoom = Number(e.target.value) / 100;
    $('lblCameraZoom').textContent = baseCameraZoom.toFixed(2);
    if (!rawMicForVideo) {
      $('cameraPreview').style.transform = `scaleX(-1) scale(${baseCameraZoom.toFixed(3)})`;
    }
  };

  $('btnMiniPlay').onclick = triggerPlayWithCountdown;
  $('btnMiniRecord').onclick = toggleRecording;
  $('btnMiniSettings').onclick = exitCleanMode;

  $('rngRemoteCountdown').oninput = (e) => patchState({ countdown: Number(e.target.value) });

  $('btnMirror').onclick = () => patchState({ mirror: !state.mirror });
  $('btnRemoteMirror').onclick = () => patchState({ mirror: !state.mirror });

  $('btnVoiceFollow').onclick = () => toggleVoiceFollow(!state.voiceFollow);
  $('btnRemoteVoice').onclick = () => patchState({ voiceFollow: !state.voiceFollow });

  $('btnToggleCamera').onclick = toggleCamera;
  $('btnRecordVideo').onclick = toggleRecording;
  $('btnStudioAudio').onclick = async () => {
    studioAudioEnabled = !studioAudioEnabled;
    $('btnStudioAudio').classList.toggle('active', studioAudioEnabled);
    $('btnStudioAudio').textContent = `🎛 Voz Studio: ${studioAudioEnabled ? 'On' : 'Off'}`;
    if (rawMicForVideo) {
      const withAudio = await buildStudioVoiceTrack(rawMicForVideo);
      cameraStream = startStudioVideoPipeline(withAudio);
    }
    showToast(
      studioAudioEnabled
        ? 'Voz Studio ativada (Gate anti-eco + EQ + Compressor)'
        : 'Voz Studio desativada (áudio puro)'
    );
  };
  $('btnStudioVideo').onclick = async () => {
    studioVideoEnabled = !studioVideoEnabled;
    $('btnStudioVideo').classList.toggle('active', studioVideoEnabled);
    $('btnStudioVideo').textContent = `✨ Imagem Studio: ${studioVideoEnabled ? 'On' : 'Off'}`;
    if (rawMicForVideo) {
      const withAudio = await buildStudioVoiceTrack(rawMicForVideo);
      cameraStream = startStudioVideoPipeline(withAudio);
    }
    showToast(
      studioVideoEnabled
        ? 'Imagem Studio ativada (proteção anti-estouro + luz)'
        : 'Imagem Studio desativada'
    );
  };
  $('btnDynamicZoom').onclick = () => {
    dynamicZoomEnabled = !dynamicZoomEnabled;
    $('btnDynamicZoom').classList.toggle('active', dynamicZoomEnabled);
    $('btnDynamicZoom').textContent = `🔍 Zoom Fala: ${dynamicZoomEnabled ? 'On' : 'Off'}`;
    showToast(
      dynamicZoomEnabled
        ? 'Zoom dinâmico pela intensidade da fala ativado'
        : 'Zoom dinâmico desativado'
    );
  };
  $('btnTrimSilence').onclick = () => {
    trimSilenceEnabled = !trimSilenceEnabled;
    $('btnTrimSilence').classList.toggle('active', trimSilenceEnabled);
    $('btnTrimSilence').textContent = `✂️ Cortar Silêncio: ${trimSilenceEnabled ? 'On' : 'Off'}`;
    showToast(
      trimSilenceEnabled
        ? 'Corte de silêncio (preservando pausas dramáticas) ativado'
        : 'Corte de silêncio desativado'
    );
  };

  $('btnHideChrome').onclick = () => {
    enterCleanMode();
  };
  $('btnShowChrome').onclick = () => {
    exitCleanMode();
  };

  $('btnCopyUrl').onclick = async () => {
    try {
      await navigator.clipboard.writeText($('pairingUrlInput').value);
      showToast('Link copiado!');
    } catch {
      $('pairingUrlInput').select();
    }
  };

  $('btnJoinRoom').onclick = () => {
    const nextRoom = ($('roomInput').value || 'LIVE').trim().toUpperCase();
    currentRoom = nextRoom || 'LIVE';
    $('roomInput').value = currentRoom;
    connectWS();
    showToast(`Conectado à sala ${currentRoom}`);
  };

  $('btnNewRoom').onclick = () => {
    const rand = Math.random().toString(36).substring(2, 6).toUpperCase();
    currentRoom = `S${rand}`;
    $('roomInput').value = currentRoom;
    connectWS();
    showToast(`Nova sala ${currentRoom} criada — escaneie o novo QR Code`);
  };

  let scriptSyncTimer = null;
  $('scriptEditor').oninput = (e) => {
    state.script = e.target.value;
    applyStateToUI();
    clearTimeout(scriptSyncTimer);
    scriptSyncTimer = setTimeout(() => {
      sendWS({ type: 'state_patch', patch: { script: state.script } });
    }, 250);
  };

  $('btnSyncScript').onclick = () => {
    patchState({ script: $('scriptEditor').value });
    showToast('Roteiro atualizado no iPhone!');
  };

  $('btnSaveDraft').onclick = async () => {
    const text = $('scriptEditor').value.trim();
    if (!text) return;
    const title = text.split('\n')[0].replace(/[*#\[\]]/g, '').slice(0, 34) || 'Roteiro';
    if (currentUser) {
      await fetch('/api/drafts', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ title, format: state.format, script: text }),
      });
    } else {
      const drafts = loadLocalDrafts();
      drafts.unshift({ title, format: state.format, script: text });
      localStorage.setItem(DRAFTS_KEY, JSON.stringify(drafts.slice(0, 15)));
    }
    await loadAndRenderDrafts();
    showToast('Rascunho salvo!');
  };

  // Auth Modal bindings
  $('btnAuthModal').onclick = () => $('authModal').classList.remove('hidden');
  $('btnCloseAuth').onclick = () => $('authModal').classList.add('hidden');
  $('tabLogin').onclick = () => setAuthMode('login');
  $('tabRegister').onclick = () => setAuthMode('register');

  $('authForm').onsubmit = async (e) => {
    e.preventDefault();
    const errEl = $('authError');
    errEl.classList.add('hidden');
    const endpoint = authMode === 'login' ? '/api/auth/login' : '/api/auth/register';
    const payload = {
      name: $('authName').value.trim(),
      email: $('authEmail').value.trim(),
      password: $('authPassword').value,
    };
    try {
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
      const data = await res.json();
      if (!res.ok) {
        errEl.textContent = data.error || 'Erro ao autenticar';
        errEl.classList.remove('hidden');
        return;
      }
      currentUser = data.user;
      updateAuthUI();
      if (currentUser.defaultRoom && !urlParams.get('room')) {
        currentRoom = currentUser.defaultRoom;
        $('roomInput').value = currentRoom;
        connectWS();
      }
      await loadAndRenderDrafts();
      $('authModal').classList.add('hidden');
      showToast(`Bem-vindo, ${currentUser.name.split(' ')[0]}!`);
    } catch {
      errEl.textContent = 'Falha de conexão com o servidor.';
      errEl.classList.remove('hidden');
    }
  };

  $('btnLogout').onclick = async () => {
    await fetch('/api/auth/logout', { method: 'POST' });
    currentUser = null;
    updateAuthUI();
    await loadAndRenderDrafts();
    showToast('Você saiu da conta.');
  };

  // Direct paste (Cmd+V / Ctrl+V) on the Prompter screen replaces the script immediately
  window.addEventListener('paste', (e) => {
    const tag = document.activeElement?.tagName;
    if (tag === 'TEXTAREA' || tag === 'INPUT') return;
    if (currentMode !== 'prompter') return;
    const pasted = e.clipboardData?.getData('text');
    if (!pasted || !pasted.trim()) return;
    e.preventDefault();
    $('scriptEditor').value = pasted;
    $('scrollContainer').scrollTop = 0;
    patchState({ script: pasted, scrollRatio: 0, playing: false });
    showToast('Texto colado no Teleprompter!');
  });

  // Keyboard shortcuts on Mac (ignored while typing inside textarea/input)
  window.addEventListener('keydown', (e) => {
    const tag = document.activeElement?.tagName;
    if (tag === 'TEXTAREA' || tag === 'INPUT') return;

    // Ctrl+A / Cmd+A selects ONLY the internal prompter text, never the whole page UI
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'a' && currentMode === 'prompter') {
      e.preventDefault();
      const range = document.createRange();
      range.selectNodeContents($('prompterText'));
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      return;
    }

    // Backspace / Delete when prompter text is selected clears it
    if (
      (e.key === 'Backspace' || e.key === 'Delete') &&
      currentMode === 'prompter' &&
      window.getSelection()?.toString().trim().length > 0
    ) {
      e.preventDefault();
      $('scriptEditor').value = '';
      patchState({ script: '', scrollRatio: 0, playing: false });
      window.getSelection()?.removeAllRanges();
      showToast('Texto limpo. Cole o novo roteiro com Cmd+V / Ctrl+V.');
      return;
    }

    if (e.code === 'Space') {
      e.preventDefault();
      if (currentMode === 'remote') patchState({ playing: !state.playing });
      else triggerPlayWithCountdown();
    } else if (e.code === 'ArrowUp') {
      e.preventDefault();
      patchState({ speed: Math.min(140, state.speed + 5) });
    } else if (e.code === 'ArrowDown') {
      e.preventDefault();
      patchState({ speed: Math.max(10, state.speed - 5) });
    } else if (e.code === 'ArrowLeft') {
      e.preventDefault();
      sendWS({ type: 'command', command: 'jump_paragraph', value: -1 });
      if (currentMode === 'prompter') jumpParagraph(-1);
    } else if (e.code === 'ArrowRight') {
      e.preventDefault();
      sendWS({ type: 'command', command: 'jump_paragraph', value: 1 });
      if (currentMode === 'prompter') jumpParagraph(1);
    } else if (e.key === 'r' || e.key === 'R') {
      e.preventDefault();
      resetScroll();
    }
  });
}

// ---------------- Init ----------------
$('roomInput').value = currentRoom;
setMode(currentMode);
bindEvents();
loadAndRenderDrafts();
connectWS();
fetchMe();
