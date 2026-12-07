import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";
import { deflateRawSync } from "node:zlib";

const html = readFileSync(new URL("../src/report.html", import.meta.url), "utf8");
const code = html.slice(html.indexOf("// ==== 分析"), html.indexOf("// ==== 分析 END"));
const ctx = vm.createContext({ Blob, Response, DecompressionStream, TextDecoder, Uint8Array, DataView, Map });
const A = vm.runInContext(code + ";({ unzip, parseCSV, parsePackageField, analyze, fitRigid })", ctx);

// 最小 zip（deflate），只为测解析
function zip(files) {
  const parts = [], central = []; let off = 0;
  for (const [name, text] of Object.entries(files)) {
    const nb = Buffer.from(name), data = deflateRawSync(Buffer.from(text));
    const lh = Buffer.alloc(30); lh.writeUInt32LE(0x04034b50, 0); lh.writeUInt16LE(8, 8); lh.writeUInt32LE(data.length, 18); lh.writeUInt16LE(nb.length, 26);
    const ch = Buffer.alloc(46); ch.writeUInt32LE(0x02014b50, 0); ch.writeUInt16LE(8, 10); ch.writeUInt32LE(data.length, 20); ch.writeUInt16LE(nb.length, 28); ch.writeUInt32LE(off, 42);
    parts.push(lh, nb, data); central.push(ch, nb); off += 30 + nb.length + data.length;
  }
  const cd = Buffer.concat(central), e = Buffer.alloc(22);
  e.writeUInt32LE(0x06054b50, 0); e.writeUInt16LE(Object.keys(files).length, 10); e.writeUInt32LE(cd.length, 12); e.writeUInt32LE(off, 16);
  return Buffer.concat([...parts, cd, e]);
}

const T0 = 1_800_000_000_000;
// 人沿 x 匀速走 1 m/s（30 s，2 步/s），地图坐标 (500 + 100 t, 500)
function session({ jumpAt = null, stuckFrom = null, lockOffset = 0 } = {}) {
  const track = [], ui = [];
  for (let i = 0; i <= 90; i++) {
    const t = T0 + i * 333, s = i / 3;
    track.push({ t_ms: t, steps: Math.floor(2 * s), pdr_x: 100 * s, pdr_y: 0, b_total: 50 });
    if (s < 3) continue; // 3 s 后首锁
    let x = 500 + 100 * s + (s < 6 ? lockOffset : 0), y = 500;
    if (jumpAt != null && s >= jumpAt) y += 600;
    if (stuckFrom != null && s >= stuckFrom && s < stuckFrom + 6) x = 500 + 100 * stuckFrom;
    ui.push({ t_ms: t, x_cm: x, y_cm: y, converged: 1, loc_state: "tracking", unc_cm: 150 });
  }
  return { meta: { start_ms: T0, end_ms: T0 + 30000, app_version: "test", map_id: "m" }, track, ui, review: [], arkit: [], logs: [] };
}

test("zip 解析", async () => {
  const f = await A.unzip(zip({ "s/meta.json": '{"a":1}', "s/track.csv": "t_ms,x\n1,2\n" }));
  assert.equal(new TextDecoder().decode(f["meta.json"]), '{"a":1}');
  assert.deepEqual(JSON.parse(JSON.stringify(A.parseCSV(new TextDecoder().decode(f["track.csv"])))), [{ t_ms: 1, x: 2 }]);
});

test("平稳的一次：没有跳变和卡住", () => {
  const R = A.analyze(session());
  assert.equal(R.M.jumps, 0); assert.equal(R.M.stuck, 0);
  assert.ok(Math.abs(R.M.lockS - 3) < 0.4);
  assert.equal(R.findings.filter((f) => f.level === "bad").length, 0);
});

test("计步没走、蓝点跳 6 m → 跳变", () => {
  const R = A.analyze(session({ jumpAt: 15 }));
  assert.equal(R.M.jumps, 1);
  assert.ok(Math.abs(R.M.maxJumpM - 6) < 0.5);
  assert.equal(R.findings[0].level, "bad");
});

test("走着蓝点不动 → 卡住", () => {
  const R = A.analyze(session({ stuckFrom: 10 }));
  assert.ok(R.M.stuck >= 1);
});

test("ARKit 重定位前后接成一段，首锁误差按推算真值算", () => {
  const S = session({ lockOffset: 500 });
  // ARKit 帧：前 10 s 在自己的坐标系（转了 90°、平移），之后跳到地图对齐的坐标系；review 只在跳之后
  const yawQ = (th) => ({ qx: 0, qy: Math.sin(th / 2), qz: 0, qw: Math.cos(th / 2) });
  for (let i = 0; i <= 900; i++) {
    const t = T0 + i * 33, s = i * 0.033, mx = 500 + 100 * s, my = 500;
    if (s < 10) { // 旧系：(x,z) = R(90°)·(地图 - c)，姿态 yaw 也差 90°
      const ax = -(my - 300), az = mx - 300; // 地图 → 旧系：逆时针 90°
      S.arkit.push({ t_ms: t, x_m: ax / 100, y_m: 0, z_m: az / 100, ...yawQ(-Math.PI / 2), tracking: 2 });
    } else {
      S.arkit.push({ t_ms: t, x_m: mx / 100, y_m: 0, z_m: my / 100, ...yawQ(0), tracking: 2 });
    }
  }
  for (let s = 12; s < 30; s += 0.2) S.review.push({ t_ms: T0 + s * 1000, truth_x_cm: 500 + 100 * s, truth_y_cm: 500 });
  const R = A.analyze(S);
  assert.ok(R.arkit, "接上了");
  assert.equal(R.arkit.breaks, 1);
  assert.ok(Math.abs(R.M.lockErrM - 5) < 0.3, `首锁误差 ${R.M.lockErrM}`);
  assert.equal(R.M.lockErrExtrap, true);
  assert.ok(R.findings.some((f) => f.level === "bad" && f.title.includes("首锁锁错")));
});

test("地图包磁场范围", async () => {
  const meta = Buffer.from("{}"), map = Buffer.from("{}");
  const field = Buffer.alloc(16 + 16 * 2);
  field.writeFloatLE(100, 0); field.writeFloatLE(100, 4); field.writeFloatLE(50, 8); field.writeUInt32LE(2, 12);
  field.writeUInt32LE(0, 16); field.writeInt16LE(4000, 20); field.writeUInt32LE(3, 32); field.writeInt16LE(6000, 36);
  const sec = (b) => { const l = Buffer.alloc(4); l.writeUInt32LE(b.length); return Buffer.concat([l, b]); };
  const raw = Buffer.concat([Buffer.from("HPMP"), Buffer.from([1, 0]), sec(meta), sec(map), sec(field)]);
  const f = await A.parsePackageField(deflateRawSync(raw));
  assert.equal(f.min, 40); assert.equal(f.max, 60); assert.equal(f.cols, 2);
});
