import http from 'node:http';
import https from 'node:https';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';

const execFileAsync = promisify(execFile);
import { WebSocketServer } from 'ws';
import QRCode from 'qrcode';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.join(__dirname, 'public');
const DATA_DIR = path.join(__dirname, 'data');
const RECORDINGS_DIR = path.join(__dirname, 'recordings');
const STORE_PATH = path.join(DATA_DIR, 'store.json');
const SECRET_PATH = path.join(DATA_DIR, 'secret.key');
const CERT_PATH = path.join(DATA_DIR, 'cert.pem');
const KEY_PATH = path.join(DATA_DIR, 'key.pem');
const PORT = Number(process.env.PORT || 3456);
const HTTPS_PORT = Number(process.env.HTTPS_PORT || 3457);

const MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon',
};

function getLocalIPv4() {
  const interfaces = os.networkInterfaces();
  const candidates = [];
  for (const [name, addrs] of Object.entries(interfaces)) {
    if (!addrs) continue;
    for (const addr of addrs) {
      if (addr.family === 'IPv4' && !addr.internal) {
        const priority = name.startsWith('en') ? 0 : 1;
        candidates.push({ address: addr.address, priority });
      }
    }
  }
  candidates.sort((a, b) => a.priority - b.priority);
  return candidates[0]?.address || '127.0.0.1';
}

// ---------------- Persistence & Auth Helpers ----------------
await fs.mkdir(DATA_DIR, { recursive: true });
await fs.mkdir(RECORDINGS_DIR, { recursive: true });

let AUTH_SECRET = process.env.AUTH_SECRET || '';
if (!AUTH_SECRET) {
  try {
    AUTH_SECRET = (await fs.readFile(SECRET_PATH, 'utf8')).trim();
  } catch {
    AUTH_SECRET = crypto.randomBytes(32).toString('hex');
    await fs.writeFile(SECRET_PATH, AUTH_SECRET, { mode: 0o600 });
  }
}

async function readStore() {
  try {
    const raw = await fs.readFile(STORE_PATH, 'utf8');
    const parsed = JSON.parse(raw);
    return {
      users: Array.isArray(parsed.users) ? parsed.users : [],
      drafts: parsed.drafts && typeof parsed.drafts === 'object' ? parsed.drafts : {},
    };
  } catch {
    return { users: [], drafts: {} };
  }
}

async function writeStore(store) {
  await fs.writeFile(STORE_PATH, JSON.stringify(store, null, 2), 'utf8');
}

function hashPassword(password) {
  const salt = crypto.randomBytes(16).toString('hex');
  const hash = crypto.scryptSync(password, salt, 64).toString('hex');
  return `${salt}:${hash}`;
}

function verifyPassword(password, stored) {
  const [salt, expectedHex] = String(stored || '').split(':');
  if (!salt || !expectedHex) return false;
  const actual = crypto.scryptSync(password, salt, 64);
  const expected = Buffer.from(expectedHex, 'hex');
  if (actual.length !== expected.length) return false;
  return crypto.timingSafeEqual(actual, expected);
}

function signToken(payload) {
  const data = Buffer.from(JSON.stringify(payload)).toString('base64url');
  const sig = crypto.createHmac('sha256', AUTH_SECRET).update(data).digest('base64url');
  return `${data}.${sig}`;
}

function verifyToken(token) {
  if (!token || typeof token !== 'string') return null;
  const [data, sig] = token.split('.');
  if (!data || !sig) return null;
  const expectedSig = crypto.createHmac('sha256', AUTH_SECRET).update(data).digest('base64url');
  if (sig.length !== expectedSig.length) return null;
  if (!crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(expectedSig))) return null;
  try {
    const payload = JSON.parse(Buffer.from(data, 'base64url').toString('utf8'));
    if (payload.exp && Date.now() > payload.exp) return null;
    return payload;
  } catch {
    return null;
  }
}

function parseCookies(req) {
  const header = req.headers.cookie || '';
  const out = {};
  for (const part of header.split(';')) {
    const idx = part.indexOf('=');
    if (idx > 0) {
      const k = part.slice(0, idx).trim();
      const v = part.slice(idx + 1).trim();
      out[k] = decodeURIComponent(v);
    }
  }
  return out;
}

function getAuthUser(req) {
  const cookies = parseCookies(req);
  const token = cookies.tp_session;
  return verifyToken(token);
}

async function readJsonBody(req) {
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > 1024 * 1024) throw new Error('Payload too large');
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString('utf8');
  return text ? JSON.parse(text) : {};
}

function sendJson(res, status, data, extraHeaders = {}) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    ...extraHeaders,
  });
  res.end(JSON.stringify(data));
}

// ---------------- Teleprompter Room State ----------------
const DEFAULT_SCRIPT = `**Gancho forte nos primeiros 3 segundos!**

[PAUSA]

Se você grava Reels ou vídeos para o YouTube, sabe como é difícil olhar direto para a câmera sem perder o ritmo da fala.

Com este teleprompter, o texto fica bem perto da lente no modo 9 por 16, e você controla tudo pelo Mac enquanto grava no iPhone.

[PAUSA]

**Gostou da ideia?** Salve este roteiro e faça seu primeiro teste agora.`;

const rooms = new Map();

function getOrCreateRoom(roomCode) {
  const code =
    String(roomCode || 'LIVE')
      .toUpperCase()
      .replace(/[^A-Z0-9_-]/g, '')
      .slice(0, 12) || 'LIVE';

  if (!rooms.has(code)) {
    rooms.set(code, {
      state: {
        script: DEFAULT_SCRIPT,
        format: '9:16',
        playing: false,
        speed: 45,
        fontSize: 38,
        zoneHeight: 38,
        mirror: false,
        countdown: 3,
        voiceFollow: false,
        scrollRatio: 0,
      },
      clients: new Set(),
    });
  }
  return { code, room: rooms.get(code) };
}

function broadcastRoom(room, senderWs, payload) {
  const raw = JSON.stringify(payload);
  for (const client of room.clients) {
    if (client !== senderWs && client.readyState === 1) {
      client.send(raw);
    }
  }
}

function broadcastPresence(room) {
  const roles = Array.from(room.clients).map((c) => c.role || 'viewer');
  const raw = JSON.stringify({
    type: 'presence',
    count: room.clients.size,
    roles,
  });
  for (const client of room.clients) {
    if (client.readyState === 1) {
      client.send(raw);
    }
  }
}

async function trimSilenceWithDramaticPauses(inputPath, outputPath, dramaticMarks = []) {
  // 1. Detect silences using ffmpeg silencedetect
  const { stderr: detectLog } = await execFileAsync('ffmpeg', [
    '-hide_banner',
    '-i',
    inputPath,
    '-af',
    'silencedetect=noise=-32dB:d=0.45',
    '-f',
    'null',
    '-',
  ]);

  const silences = [];
  let currentStart = null;
  let totalDuration = 0;

  for (const line of detectLog.split('\n')) {
    const durMatch = line.match(/Duration:\s*(\d+):(\d+):([\d.]+)/);
    if (durMatch) {
      totalDuration =
        Number(durMatch[1]) * 3600 + Number(durMatch[2]) * 60 + Number(durMatch[3]);
    }
    const startMatch = line.match(/silence_start:\s*([\d.]+)/);
    if (startMatch) {
      currentStart = Number(startMatch[1]);
    }
    const endMatch = line.match(/silence_end:\s*([\d.]+)/);
    if (endMatch && currentStart !== null) {
      silences.push({ start: currentStart, end: Number(endMatch[1]) });
      currentStart = null;
    }
  }
  if (currentStart !== null && totalDuration > currentStart) {
    silences.push({ start: currentStart, end: totalDuration });
  }

  if (silences.length === 0 || totalDuration <= 0) {
    return false;
  }

  // 2. Build kept segments, preserving dramatic pauses near '?' or [PAUSA] marks
  const pad = 0.08;
  const segments = [];
  let cursor = 0;

  for (const s of silences) {
    const silenceLen = s.end - s.start;
    const isNearDramaticMark = dramaticMarks.some(
      (m) => Math.abs(m - s.start) <= 2.2 || (s.start >= m - 0.5 && s.start <= m + 2.5)
    );
    // Keep dramatic pauses (up to 0.8s beat) instead of hard-cutting them
    if (isNearDramaticMark && silenceLen <= 1.6) {
      continue;
    }

    const segEnd = Math.min(totalDuration, s.start + pad);
    if (segEnd - cursor > 0.12) {
      segments.push({ start: cursor, end: segEnd });
    }
    cursor = Math.max(segEnd, s.end - pad);
  }
  if (totalDuration - cursor > 0.12) {
    segments.push({ start: cursor, end: totalDuration });
  }

  if (segments.length === 0 || (segments.length === 1 && segments[0].start === 0 && segments[0].end >= totalDuration - 0.2)) {
    return false;
  }

  // Safety guard: never destroy a recording if >85% was detected as silence (e.g. muted mic)
  const keptTotal = segments.reduce((acc, s) => acc + (s.end - s.start), 0);
  if (keptTotal < 0.8 || keptTotal < totalDuration * 0.15) {
    return false;
  }

  // 3. Concatenate kept segments with ffmpeg
  const filterParts = [];
  const concatInputs = [];
  segments.forEach((seg, idx) => {
    filterParts.push(
      `[0:v]trim=start=${seg.start.toFixed(3)}:end=${seg.end.toFixed(3)},setpts=PTS-STARTPTS[v${idx}]`
    );
    filterParts.push(
      `[0:a]atrim=start=${seg.start.toFixed(3)}:end=${seg.end.toFixed(3)},asetpts=PTS-STARTPTS[a${idx}]`
    );
    concatInputs.push(`[v${idx}][a${idx}]`);
  });

  const filterComplex = `${filterParts.join(';')};${concatInputs.join('')}concat=n=${segments.length}:v=1:a=1[outv][outa]`;

  await execFileAsync('ffmpeg', [
    '-y',
    '-fflags',
    '+genpts',
    '-i',
    inputPath,
    '-filter_complex',
    filterComplex,
    '-map',
    '[outv]',
    '-map',
    '[outa]',
    '-c:v',
    'libx264',
    '-preset',
    'veryfast',
    '-crf',
    '20',
    '-c:a',
    'aac',
    '-b:a',
    '192k',
    '-movflags',
    '+faststart',
    outputPath,
  ]);
  return true;
}

let httpsEnabled = false;

// ---------------- HTTP & HTTPS Request Handler ----------------
async function handleRequest(req, res) {
  try {
    const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);

    // Auth: Register
    if (reqUrl.pathname === '/api/auth/register' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const name = String(body.name || '').trim();
      const email = String(body.email || '').trim().toLowerCase();
      const password = String(body.password || '');

      if (!name || !email.includes('@') || password.length < 6) {
        return sendJson(res, 400, {
          error: 'Informe nome, e-mail válido e senha com no mínimo 6 caracteres.',
        });
      }

      const store = await readStore();
      if (store.users.some((u) => u.email === email)) {
        return sendJson(res, 409, { error: 'Este e-mail já está cadastrado.' });
      }

      const user = {
        id: crypto.randomUUID(),
        name,
        email,
        passwordHash: hashPassword(password),
        defaultRoom: `S${crypto.randomBytes(2).toString('hex').toUpperCase()}`,
        createdAt: new Date().toISOString(),
      };
      store.users.push(user);
      store.drafts[user.id] = [];
      await writeStore(store);

      const token = signToken({
        id: user.id,
        name: user.name,
        email: user.email,
        defaultRoom: user.defaultRoom,
        exp: Date.now() + 30 * 24 * 60 * 60 * 1000,
      });

      return sendJson(
        res,
        201,
        { user: { id: user.id, name: user.name, email: user.email, defaultRoom: user.defaultRoom } },
        {
          'Set-Cookie': `tp_session=${encodeURIComponent(token)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000`,
        }
      );
    }

    // Auth: Login
    if (reqUrl.pathname === '/api/auth/login' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const email = String(body.email || '').trim().toLowerCase();
      const password = String(body.password || '');

      const store = await readStore();
      const user = store.users.find((u) => u.email === email);
      if (!user || !verifyPassword(password, user.passwordHash)) {
        return sendJson(res, 401, { error: 'E-mail ou senha incorretos.' });
      }

      const token = signToken({
        id: user.id,
        name: user.name,
        email: user.email,
        defaultRoom: user.defaultRoom,
        exp: Date.now() + 30 * 24 * 60 * 60 * 1000,
      });

      return sendJson(
        res,
        200,
        { user: { id: user.id, name: user.name, email: user.email, defaultRoom: user.defaultRoom } },
        {
          'Set-Cookie': `tp_session=${encodeURIComponent(token)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000`,
        }
      );
    }

    // Auth: Logout
    if (reqUrl.pathname === '/api/auth/logout' && req.method === 'POST') {
      return sendJson(
        res,
        200,
        { ok: true },
        { 'Set-Cookie': 'tp_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0' }
      );
    }

    // Auth: Current user
    if (reqUrl.pathname === '/api/auth/me' && req.method === 'GET') {
      const user = getAuthUser(req);
      return sendJson(res, 200, { user: user || null });
    }

    // Drafts per authenticated user
    if (reqUrl.pathname === '/api/drafts' && req.method === 'GET') {
      const user = getAuthUser(req);
      if (!user) return sendJson(res, 401, { error: 'Não autenticado' });
      const store = await readStore();
      return sendJson(res, 200, { drafts: store.drafts[user.id] || [] });
    }

    if (reqUrl.pathname === '/api/drafts' && req.method === 'POST') {
      const user = getAuthUser(req);
      if (!user) return sendJson(res, 401, { error: 'Não autenticado' });
      const body = await readJsonBody(req);
      const title = String(body.title || 'Roteiro').slice(0, 60);
      const format = body.format === '16:9' ? '16:9' : '9:16';
      const script = String(body.script || '');
      if (!script.trim()) return sendJson(res, 400, { error: 'Roteiro vazio' });

      const store = await readStore();
      const list = store.drafts[user.id] || [];
      const draft = {
        id: crypto.randomUUID(),
        title,
        format,
        script,
        createdAt: new Date().toISOString(),
      };
      store.drafts[user.id] = [draft, ...list].slice(0, 30);
      await writeStore(store);
      return sendJson(res, 201, { draft, drafts: store.drafts[user.id] });
    }

    if (reqUrl.pathname.startsWith('/api/drafts/') && req.method === 'DELETE') {
      const user = getAuthUser(req);
      if (!user) return sendJson(res, 401, { error: 'Não autenticado' });
      const draftId = reqUrl.pathname.replace('/api/drafts/', '');
      const store = await readStore();
      store.drafts[user.id] = (store.drafts[user.id] || []).filter((d) => d.id !== draftId);
      await writeStore(store);
      return sendJson(res, 200, { drafts: store.drafts[user.id] });
    }

    if (reqUrl.pathname === '/api/recordings' && req.method === 'POST') {
      const rawName = String(reqUrl.searchParams.get('name') || `video-${Date.now()}.mp4`)
        .replace(/[^a-zA-Z0-9._-]/g, '_');
      const trimSilence = reqUrl.searchParams.get('trimSilence') === '1';
      const marksParam = reqUrl.searchParams.get('dramaticMarks') || '';
      const dramaticMarks = marksParam
        .split(',')
        .map((n) => Number(n))
        .filter((n) => Number.isFinite(n) && n >= 0);

      const chunks = [];
      for await (const chunk of req) {
        chunks.push(chunk);
      }
      const buffer = Buffer.concat(chunks);
      const outPath = path.join(RECORDINGS_DIR, rawName);
      await fs.writeFile(outPath, buffer);

      let finalFile = rawName;
      let edited = false;

      if (trimSilence) {
        const baseName = rawName.replace(/\.[^.]+$/, '');
        const editedName = `${baseName}-reels.mp4`;
        const editedPath = path.join(RECORDINGS_DIR, editedName);
        try {
          edited = await trimSilenceWithDramaticPauses(outPath, editedPath, dramaticMarks);
          if (edited) {
            finalFile = editedName;
          }
        } catch (err) {
          console.warn('Silence trim skipped:', err.message);
        }
      }

      return sendJson(res, 201, {
        ok: true,
        filename: finalFile,
        rawFilename: rawName,
        edited,
        downloadUrl: `/recordings/${encodeURIComponent(finalFile)}`,
      });
    }

    if (reqUrl.pathname === '/api/multicam-upload' && req.method === 'POST') {
      const roomCode = (reqUrl.searchParams.get('room') || 'LIVE').replace(/[^a-zA-Z0-9_-]/g, '');
      const device = reqUrl.searchParams.get('device') === 'iphone' ? 'iphone' : 'mac';
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const buffer = Buffer.concat(chunks);
      const destName = `multicam-${roomCode}-${device}.mp4`;
      const destPath = path.join(RECORDINGS_DIR, destName);
      await fs.writeFile(destPath, buffer);
      return sendJson(res, 200, { ok: true, device, filename: destName, path: destPath });
    }

    if (reqUrl.pathname === '/api/multicam-compile' && req.method === 'POST') {
      try {
        const body = await readJsonBody(req);
        const roomCode = String(body.room || 'LIVE').replace(/[^a-zA-Z0-9_-]/g, '');
        const cuts = Array.isArray(body.cuts) ? body.cuts : [];
        const macPath = path.join(RECORDINGS_DIR, `multicam-${roomCode}-mac.mp4`);
        const iphonePath = path.join(RECORDINGS_DIR, `multicam-${roomCode}-iphone.mp4`);

        const hasMac = await fs.access(macPath).then(() => true).catch(() => false);
        const hasIphone = await fs.access(iphonePath).then(() => true).catch(() => false);
        if (!hasMac || !hasIphone) {
          return sendJson(res, 400, {
            error: `Falta enviar o vídeo do ${!hasMac ? 'Mac' : 'iPhone'} para compilar.`,
          });
        }

        const probeDur = async (file) => {
          try {
            const { stdout } = await execFileAsync('ffprobe', [
              '-v', 'error', '-show_entries', 'format=duration', '-of', 'default=noprint_wrappers=1:nokey=1', file,
            ]);
            return Math.max(0.5, parseFloat(stdout.trim()) || 10);
          } catch {
            return 10;
          }
        };

        const hasAudioStream = async (file) => {
          try {
            const { stdout } = await execFileAsync('ffprobe', [
              '-v', 'error', '-select_streams', 'a', '-show_entries', 'stream=codec_type', '-of', 'csv=p=0', file,
            ]);
            return stdout.trim().length > 0;
          } catch {
            return false;
          }
        };

        const macDur = await probeDur(macPath);
        const ipDur = await probeDur(iphonePath);
        const maxDur = Math.max(macDur, ipDur);

        const cleanCuts = cuts
          .map((c) => ({
            device: c?.device === 'iphone' ? 'iphone' : 'mac',
            atSec: Math.max(0, Number(c?.atSec) || 0),
          }))
          .sort((a, b) => a.atSec - b.atSec);
        if (cleanCuts.length === 0) {
          cleanCuts.push({ device: 'mac', atSec: 0 }, { device: 'iphone', atSec: maxDur / 2 });
        }

        const segFiles = [];
        const tmpPrefix = `seg-${Date.now()}`;
        for (let i = 0; i < cleanCuts.length; i++) {
          const cur = cleanCuts[i];
          const nextAt = i + 1 < cleanCuts.length ? cleanCuts[i + 1].atSec : maxDur;
          const src = cur.device === 'iphone' ? iphonePath : macPath;
          const srcDur = cur.device === 'iphone' ? ipDur : macDur;
          const start = Math.min(cur.atSec, Math.max(0, srcDur - 0.5));
          const end = Math.min(nextAt, srcDur);
          const dur = Math.max(0.3, end - start);
          const segOut = path.join(RECORDINGS_DIR, `${tmpPrefix}-${i}.mp4`);
          await execFileAsync('ffmpeg', [
            '-y', '-ss', start.toFixed(3), '-t', dur.toFixed(3), '-i', src,
            '-an',
            '-vf', 'scale=1080:1920:force_original_aspect_ratio=decrease,pad=1080:1920:(ow-iw)/2:(oh-ih)/2,fps=30,format=yuv420p',
            '-fps_mode', 'cfr', '-r', '30',
            '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '21',
            segOut,
          ]);
          segFiles.push(segOut);
        }

        const listPath = path.join(RECORDINGS_DIR, `${tmpPrefix}-list.txt`);
        await fs.writeFile(listPath, segFiles.map((f) => `file '${f.replace(/'/g, "'\\''")}'`).join('\n'), 'utf8');
        const videoOnlyPath = path.join(RECORDINGS_DIR, `${tmpPrefix}-video.mp4`);
        await execFileAsync('ffmpeg', [
          '-y', '-f', 'concat', '-safe', '0', '-i', listPath, '-c:v', 'copy', videoOnlyPath,
        ]);

        const finalName = `multicam-${roomCode}-${Date.now()}.mp4`;
        const finalPath = path.join(RECORDINGS_DIR, finalName);
        const audioSource = (await hasAudioStream(macPath))
          ? macPath
          : ((await hasAudioStream(iphonePath)) ? iphonePath : null);

        if (audioSource) {
          await execFileAsync('ffmpeg', [
            '-y', '-i', videoOnlyPath, '-i', audioSource,
            '-map', '0:v:0', '-map', '1:a:0',
            '-c:v', 'copy', '-c:a', 'aac', '-ar', '44100', '-ac', '2', '-shortest',
            finalPath,
          ]);
          await fs.unlink(videoOnlyPath).catch(() => {});
        } else {
          await fs.rename(videoOnlyPath, finalPath);
        }

        await Promise.all([
          fs.unlink(listPath).catch(() => {}),
          ...segFiles.map((f) => fs.unlink(f).catch(() => {})),
        ]);

        return sendJson(res, 200, {
          ok: true,
          filename: finalName,
          path: finalPath,
          downloadUrl: `/recordings/${encodeURIComponent(finalName)}`,
        });
      } catch (err) {
        console.error('[multicam-compile]', err);
        return sendJson(res, 500, {
          error: err?.stderr || err?.message || String(err),
        });
      }
    }

    if (reqUrl.pathname.startsWith('/recordings/') && req.method === 'GET') {
      const fileName = path.basename(decodeURIComponent(reqUrl.pathname.replace('/recordings/', '')));
      const targetPath = path.join(RECORDINGS_DIR, fileName);
      const data = await fs.readFile(targetPath);
      res.writeHead(200, {
        'Content-Type': fileName.endsWith('.webm') ? 'video/webm' : 'video/mp4',
        'Content-Disposition': `attachment; filename="${fileName}"`,
      });
      res.end(data);
      return;
    }

    if (reqUrl.pathname === '/api/info') {
      const localIp = getLocalIPv4();
      return sendJson(res, 200, {
        localIp,
        port: PORT,
        httpsPort: httpsEnabled ? HTTPS_PORT : null,
        lanOrigin: httpsEnabled
          ? `https://${localIp}:${HTTPS_PORT}`
          : `http://${localIp}:${PORT}`,
      });
    }

    if (reqUrl.pathname === '/api/qr') {
      const target = reqUrl.searchParams.get('url');
      if (!target) {
        res.writeHead(400, { 'Content-Type': 'text/plain' });
        res.end('Missing url param');
        return;
      }
      const svg = await QRCode.toString(target, {
        type: 'svg',
        margin: 1,
        width: 220,
        color: { dark: '#0f172a', light: '#ffffff' },
      });
      res.writeHead(200, { 'Content-Type': 'image/svg+xml; charset=utf-8' });
      res.end(svg);
      return;
    }

    let filePath = reqUrl.pathname === '/' ? '/index.html' : reqUrl.pathname;
    const resolved = path.normalize(path.join(PUBLIC_DIR, filePath));
    if (!resolved.startsWith(PUBLIC_DIR)) {
      res.writeHead(403);
      res.end('Forbidden');
      return;
    }

    let content;
    try {
      content = await fs.readFile(resolved);
    } catch {
      content = await fs.readFile(path.join(PUBLIC_DIR, 'index.html'));
      filePath = '/index.html';
    }

    const ext = path.extname(filePath);
    res.writeHead(200, {
      'Content-Type': MIME_TYPES[ext] || 'application/octet-stream',
      'Cache-Control': 'no-cache',
    });
    res.end(content);
  } catch (err) {
    res.writeHead(500, { 'Content-Type': 'text/plain' });
    res.end(`Server error: ${err.message}`);
  }
}

const server = http.createServer(handleRequest);

// ---------------- WebSocket Server ----------------
const wss = new WebSocketServer({ noServer: true });

function attachUpgradeHandler(srv) {
  srv.on('upgrade', (req, socket, head) => {
    const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
    if (reqUrl.pathname !== '/ws') {
      socket.destroy();
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws) => {
      wss.emit('connection', ws, req);
    });
  });
}

attachUpgradeHandler(server);

wss.on('connection', (ws, req) => {
  const reqUrl = new URL(req.url || '/ws', `http://${req.headers.host || 'localhost'}`);
  const roomParam = reqUrl.searchParams.get('room') || 'LIVE';
  const roleParam = reqUrl.searchParams.get('role') || 'prompter';

  const { code, room } = getOrCreateRoom(roomParam);
  ws.role = roleParam;
  room.clients.add(ws);

  ws.send(
    JSON.stringify({
      type: 'init',
      room: code,
      state: room.state,
    })
  );
  broadcastPresence(room);

  ws.on('message', (data) => {
    let msg;
    try {
      msg = JSON.parse(String(data));
    } catch {
      return;
    }

    if (msg.type === 'state_patch' && msg.patch && typeof msg.patch === 'object') {
      Object.assign(room.state, msg.patch);
      broadcastRoom(room, ws, { type: 'state_patch', patch: msg.patch });
    } else if (msg.type === 'command' && msg.command) {
      if (msg.command === 'reset_scroll') {
        room.state.scrollRatio = 0;
        room.state.playing = false;
      }
      broadcastRoom(room, ws, {
        type: 'command',
        command: msg.command,
        value: msg.value,
      });
    } else if (msg.type === 'scroll_sync' && typeof msg.scrollRatio === 'number') {
      room.state.scrollRatio = msg.scrollRatio;
      broadcastRoom(room, ws, {
        type: 'scroll_sync',
        scrollRatio: msg.scrollRatio,
      });
    } else if (msg.type === 'set_role' && msg.role) {
      ws.role = msg.role;
      broadcastPresence(room);
    }
  });

  ws.on('close', () => {
    room.clients.delete(ws);
    broadcastPresence(room);
  });
});

server.listen(PORT, '0.0.0.0', async () => {
  const localIp = getLocalIPv4();
  console.log(`\nTeleprompter App rodando em:`);
  console.log(`  Mac (local):    http://localhost:${PORT}`);

  if (process.platform === 'darwin') {
    try {
      const bonjour = spawn(
        'dns-sd',
        ['-R', 'TeleprompterStudio', '_teleprompter._tcp', 'local', String(PORT)],
        { stdio: 'ignore' }
      );
      const cleanupBonjour = () => {
        try {
          bonjour.kill();
        } catch {}
      };
      process.on('SIGINT', cleanupBonjour);
      process.on('SIGTERM', cleanupBonjour);
      process.on('exit', cleanupBonjour);
      console.log(`  Bonjour/mDNS:   _teleprompter._tcp (porta ${PORT})`);
    } catch {}
  }

  try {
    const [cert, key] = await Promise.all([
      fs.readFile(CERT_PATH),
      fs.readFile(KEY_PATH),
    ]);
    const httpsServer = https.createServer({ cert, key }, handleRequest);
    attachUpgradeHandler(httpsServer);
    httpsServer.listen(HTTPS_PORT, '0.0.0.0', () => {
      httpsEnabled = true;
      console.log(`  iPhone (HTTPS): https://${localIp}:${HTTPS_PORT}\n`);
    });
  } catch {
    console.log(`  iPhone (Wi-Fi): http://${localIp}:${PORT}\n`);
  }
});
