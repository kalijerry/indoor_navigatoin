import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";

const src = readFileSync(new URL("../src/index.js", import.meta.url), "utf8");
const code = src.slice(src.indexOf("function sameToken("), src.indexOf("const safeName"));
const { authorize, readAllowed } = vm.runInNewContext(code + "({ authorize, readAllowed })", { Object });

const env = { TOKEN: "main-token-0123456789", READ_TOKEN_AGENT: "agent-token-0123456789", READ_TOKEN_SHORT: "short", OTHER: "x" };
const req = (tok, method = "GET", path = "/api/sessions") => {
  const url = new URL("https://h" + path);
  const headers = new Headers(tok ? { authorization: "Bearer " + tok } : {});
  return [{ method, headers }, url];
};
const role = (tok, e = env) => { const [r, u] = req(tok); return authorize(r, e, u); };

test("main token is full, read token is read, others rejected", () => {
  assert.equal(role("main-token-0123456789"), "full");
  assert.equal(role("agent-token-0123456789"), "read");
  assert.equal(role("short"), null); // 太短的只读口令不认
  assert.equal(role("x"), null);
  assert.equal(role("wrong-token-012345678"), null);
  assert.equal(role(null), null);
});

test("revoking a read token (secret removed) rejects it, main token unaffected", () => {
  const e = { TOKEN: env.TOKEN };
  assert.equal(role("agent-token-0123456789", e), null);
  assert.equal(role("main-token-0123456789", e), "full");
});

test("no main TOKEN rejects everything", () => {
  assert.equal(role("agent-token-0123456789", { READ_TOKEN_AGENT: env.READ_TOKEN_AGENT }), null);
});

test("read token only allows GET on data APIs", () => {
  const ok = (m, p) => readAllowed({ method: m }, p);
  assert.ok(ok("GET", "/api/sessions"));
  assert.ok(ok("GET", "/api/sessions/a.zip"));
  assert.ok(ok("GET", "/api/maps/office"));
  assert.ok(ok("HEAD", "/api/reports"));
  assert.ok(!ok("PUT", "/api/maps/office"));
  assert.ok(!ok("POST", "/api/rebuild"));
  assert.ok(!ok("DELETE", "/api/sessions/a.zip"));
  assert.ok(!ok("GET", "/ws"));
  assert.ok(!ok("GET", "/api/builds"));
  assert.ok(!ok("GET", "/api/builds/x.ipa"));
});
