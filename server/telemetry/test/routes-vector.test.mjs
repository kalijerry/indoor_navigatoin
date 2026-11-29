import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";

const html = readFileSync(new URL("../src/routes.html", import.meta.url), "utf8");
const transforms = html.slice(html.indexOf("const T0 ="), html.indexOf("const st ="));
const diagnostic = html.slice(html.indexOf("function vectorChecks("), html.indexOf("function recolor("));
const checks = vm.runInNewContext(transforms + diagnostic + "({ vectorChecks, fromEdit })");
const config = { cellCm: 50, maxDistanceCm: 35, minCells: 6, probeCm: 75, agreementUT: 3, disagreementUT: 6, minContrastUT: 0.5 };
const frame = "map-xy-up-v1";
const base = (session, effect = () => [18, 0, 42]) => ({
  session, vectorReferenceEligible: true, deleted: false, T: checks.fromEdit(null),
  raw: Array.from({ length: 12 }, (_, i) => [25 + 50 * i, 25, Math.hypot(18, 42), 42, ...effect(i)]),
});
const check = (segments, coordinateFrame = frame) => checks.vectorChecks(segments, coordinateFrame, config);

test("opposing fields with equal scalar features disagree", () => {
  const a = base("a"), b = base("b", () => [-18, 0, 42]);
  const [result] = check([a, b]);
  assert.equal(result.status, "disagreement");
  assert.equal(result.matchedCells, 12);
  assert.equal(result.coverage, 1);
  assert.equal(result.pairCount, 1);
  assert.equal(result.residualUT, 36);
  assert.deepEqual(Array.from(result.perAxisResidualUT), [36, 0, 0]);
  assert.equal(check([a, base("b")])[0].status, "inconclusive");
});

test("editing rotation transforms field and geometry without moving the up axis", () => {
  const a = base("a", (i) => [18 * Math.cos(i * .2), 18 * Math.sin(i * .2), 42]);
  for (const sign of [-1, 1]) {
    const b = { ...a, session: "b", T: checks.fromEdit({ rotDeg: sign * 90 }) };
    b.raw = a.raw.map(([x, y, t, v, bx, by, up]) => [sign * y, -sign * x, t, v, sign * by, -sign * bx, up]);
    const [result] = check([a, b]);
    assert.equal(result.status, "agreement");
    assert.equal(result.residualUT, 0);
    assert.ok(result.contrastUT >= config.minContrastUT);
  }
});

test("sparse matches, legacy exports, and ineligible references do not verify", () => {
  const a = base("a"), b = base("b");
  const dense = { ...a, raw: Array(50).fill(a.raw[0]) };
  const [sparse] = check([dense, b]);
  assert.equal(sparse.status, "inconclusive");
  assert.equal(sparse.matchedCells, 1);
  assert.equal(sparse.pairCount, 0);
  assert.equal(check([a, { ...b, deleted: true }])[0].status, "unavailable");
  assert.equal(check([a, { ...b, vectorReferenceEligible: false }])[0].status, "unavailable");
  assert.equal(check([a, { ...b, session: "a" }])[0].status, "unavailable");
  assert.equal(check([a, { ...b, raw: b.raw.map((row) => row.slice(0, 4)) }])[0].status, "unavailable");
  assert.equal(check([a, b], "unknown-frame")[0], null);
});
