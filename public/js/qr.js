// 生成二维码（只支持字节模式、M 级纠错、版本 1–10，够放一个登录链接）。
// 自己实现而不用第三方服务：二维码里是登录代码，不能发给别人生成
const CAPACITY = [0, 14, 26, 42, 62, 84, 106, 122, 152, 180, 213]; // 各版本 M 级能放的字节数
const EC = [null, [10, 1, 16, 0, 0], [16, 1, 28, 0, 0], [26, 1, 44, 0, 0], [18, 2, 32, 0, 0], [24, 2, 43, 0, 0], [16, 4, 27, 0, 0], [18, 4, 31, 0, 0], [22, 2, 38, 2, 39], [22, 3, 36, 2, 37], [26, 4, 43, 1, 44]];
const ALIGN = [null, [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50]];

// GF(256)
const EXP = new Uint8Array(512);
const LOG = new Uint8Array(256);
for (let i = 0, x = 1; i < 255; i++) {
  EXP[i] = EXP[i + 255] = x;
  LOG[x] = i;
  x = (x << 1) ^ (x & 128 ? 0x11d : 0);
}
const mul = (a, b) => (a && b ? EXP[LOG[a] + LOG[b]] : 0);

function errorWords(data, n) {
  let gen = [1];
  for (let i = 0; i < n; i++) {
    const next = new Array(gen.length + 1).fill(0);
    gen.forEach((g, j) => {
      next[j] ^= g;
      next[j + 1] ^= mul(g, EXP[i]);
    });
    gen = next;
  }
  const rem = [...data, ...new Array(n).fill(0)];
  for (let i = 0; i < data.length; i++) {
    const f = rem[i];
    if (f) gen.forEach((g, j) => (rem[i + j] ^= mul(g, f)));
  }
  return rem.slice(data.length);
}

function codewords(bytes, version) {
  const [ecc, n1, k1, n2, k2] = EC[version];
  const total = n1 * k1 + n2 * k2;
  const bits = [];
  const push = (v, len) => {
    for (let i = len - 1; i >= 0; i--) bits.push((v >> i) & 1);
  };
  push(4, 4);
  push(bytes.length, version < 10 ? 8 : 16);
  bytes.forEach((b) => push(b, 8));
  push(0, Math.min(4, total * 8 - bits.length));
  while (bits.length % 8) bits.push(0);
  const data = [];
  for (let i = 0; i < bits.length; i += 8) data.push(parseInt(bits.slice(i, i + 8).join(""), 2));
  for (let i = 0; data.length < total; i++) data.push(i % 2 ? 0x11 : 0xec);
  const blocks = [];
  for (let i = 0, at = 0; i < n1 + n2; i++) {
    const k = i < n1 ? k1 : k2;
    const d = data.slice(at, at + k);
    at += k;
    blocks.push({ d, e: errorWords(d, ecc) });
  }
  const out = [];
  for (let i = 0; i < Math.max(k1, k2); i++) for (const b of blocks) if (i < b.d.length) out.push(b.d[i]);
  for (let i = 0; i < ecc; i++) for (const b of blocks) out.push(b.e[i]);
  return out;
}

const MASKS = [
  (r, c) => (r + c) % 2 === 0,
  (r) => r % 2 === 0,
  (_, c) => c % 3 === 0,
  (r, c) => (r + c) % 3 === 0,
  (r, c) => (Math.floor(r / 2) + Math.floor(c / 3)) % 2 === 0,
  (r, c) => ((r * c) % 2) + ((r * c) % 3) === 0,
  (r, c) => (((r * c) % 2) + ((r * c) % 3)) % 2 === 0,
  (r, c) => (((r + c) % 2) + ((r * c) % 3)) % 2 === 0,
];

function penalty(m) {
  const n = m.length;
  let score = 0;
  const line = (get) => {
    for (let a = 0; a < n; a++) {
      let run = 1;
      let s = "";
      for (let b = 0; b < n; b++) {
        const v = get(a, b);
        s += v ? "1" : "0";
        if (b && v === get(a, b - 1)) {
          run++;
          if (run === 5) score += 3;
          else if (run > 5) score++;
        } else run = 1;
      }
      for (const p of ["10111010000", "00001011101"]) for (let i = s.indexOf(p); i >= 0; i = s.indexOf(p, i + 1)) score += 40;
    }
  };
  line((a, b) => m[a][b]);
  line((a, b) => m[b][a]);
  let dark = 0;
  for (let r = 0; r < n; r++) {
    for (let c = 0; c < n; c++) {
      if (m[r][c]) dark++;
      if (r && c && m[r][c] === m[r - 1][c] && m[r][c] === m[r][c - 1] && m[r][c] === m[r - 1][c - 1]) score += 3;
    }
  }
  return score + Math.floor(Math.abs((dark * 20) / (n * n) - 10)) * 10;
}

// 返回布尔矩阵，true 是黑点
export function qrMatrix(text) {
  const bytes = [...new TextEncoder().encode(text)];
  const version = CAPACITY.findIndex((cap, v) => v && bytes.length <= cap);
  if (version < 1) throw new Error("内容太长，放不进二维码");
  const n = version * 4 + 17;
  const m = Array.from({ length: n }, () => new Array(n).fill(false));
  const fixed = Array.from({ length: n }, () => new Array(n).fill(false));
  const set = (r, c, v) => {
    if (r < 0 || c < 0 || r >= n || c >= n) return;
    m[r][c] = v;
    fixed[r][c] = true;
  };
  for (const [r0, c0] of [[0, 0], [0, n - 7], [n - 7, 0]]) {
    for (let r = -1; r < 8; r++) for (let c = -1; c < 8; c++) {
      const inside = r >= 0 && r < 7 && c >= 0 && c < 7;
      set(r0 + r, c0 + c, inside && (r === 0 || r === 6 || c === 0 || c === 6 || (r > 1 && r < 5 && c > 1 && c < 5)));
    }
  }
  for (let i = 8; i < n - 8; i++) {
    set(6, i, i % 2 === 0);
    set(i, 6, i % 2 === 0);
  }
  const at = ALIGN[version];
  for (const r0 of at) for (const c0 of at) {
    if ((r0 === 6 && c0 === 6) || (r0 === 6 && c0 === n - 7) || (r0 === n - 7 && c0 === 6)) continue;
    for (let r = -2; r < 3; r++) for (let c = -2; c < 3; c++) set(r0 + r, c0 + c, Math.max(Math.abs(r), Math.abs(c)) !== 1);
  }
  const format = (mask) => {
    let d = (0 << 3) | mask; // M 级的编号是 00
    let e = d << 10;
    for (let i = 14; i >= 10; i--) if ((e >> i) & 1) e ^= 0x537 << (i - 10);
    d = ((d << 10) | e) ^ 0x5412;
    const bit = (i) => ((d >> i) & 1) === 1;
    for (let i = 0; i < 6; i++) set(i, 8, bit(i));
    set(7, 8, bit(6));
    set(8, 8, bit(7));
    set(8, 7, bit(8));
    for (let i = 9; i < 15; i++) set(8, 14 - i, bit(i));
    for (let i = 0; i < 8; i++) set(8, n - 1 - i, bit(i));
    for (let i = 8; i < 15; i++) set(n - 15 + i, 8, bit(i));
    set(n - 8, 8, true);
  };
  format(0);
  if (version >= 7) {
    let e = version << 12;
    for (let i = 17; i >= 12; i--) if ((e >> i) & 1) e ^= 0x1f25 << (i - 12);
    const v = (version << 12) | e;
    for (let i = 0; i < 18; i++) {
      const on = ((v >> i) & 1) === 1;
      set(Math.floor(i / 3), n - 11 + (i % 3), on);
      set(n - 11 + (i % 3), Math.floor(i / 3), on);
    }
  }
  const bits = codewords(bytes, version).flatMap((w) => [7, 6, 5, 4, 3, 2, 1, 0].map((i) => (w >> i) & 1));
  let k = 0;
  for (let right = n - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let i = 0; i < n; i++) {
      const up = ((right + 1) & 2) === 0;
      const r = up ? n - 1 - i : i;
      for (const c of [right, right - 1]) if (!fixed[r][c]) m[r][c] = bits[k++] === 1;
    }
  }
  let best = null;
  for (let mask = 0; mask < 8; mask++) {
    const flip = () => {
      for (let r = 0; r < n; r++) for (let c = 0; c < n; c++) if (!fixed[r][c] && MASKS[mask](r, c)) m[r][c] = !m[r][c];
    };
    format(mask);
    flip();
    const score = penalty(m);
    if (!best || score < best.score) best = { score, m: m.map((row) => [...row]) };
    flip();
  }
  return best.m;
}

export function qrSvg(text, label = "") {
  const m = qrMatrix(text);
  const n = m.length;
  let d = "";
  for (let r = 0; r < n; r++) for (let c = 0; c < n; c++) if (m[r][c]) d += `M${c + 4} ${r + 4}h1v1h-1z`;
  // 深色模式下也必须是白底黑点，否则很多扫码程序认不出来
  return `<svg class="qr" viewBox="0 0 ${n + 8} ${n + 8}" role="img" aria-label="${label}" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="#fff"/><path d="${d}" fill="#000"/></svg>`;
}
