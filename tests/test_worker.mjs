// Tests for worker.js — run from the repo root:  node tests/test_worker.mjs
// Covers the rule guards added 2026-11-25: a panel rule naming an
// outbound the profile does not have, or a rule-set that is not defined
// anywhere, is dropped instead of breaking the profile for every client;
// the built-in Iran bypass stays first; valid panel rules still apply.
import assert from "node:assert/strict";
import { copyFileSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const tmp = mkdtempSync(join(tmpdir(), "worker-test-"));
const workerPath = join(tmp, "worker.mjs");
copyFileSync(new URL("../worker.js", import.meta.url), workerPath);
const worker = (await import(workerPath)).default;

const UUID = "11111111-1111-4111-8111-111111111111";
const link = `vless://${UUID}@try.example.com:443?encryption=none&security=tls&sni=try.example.com&type=ws&path=%2Fws#client-one`;
const b64 = Buffer.from(link).toString("base64");

function kv(entries) {
  const m = new Map(Object.entries(entries));
  return { get: async (k) => (m.has(k) ? m.get(k) : null) };
}

async function fetchProfile(panelExt) {
  const env = {
    SUB_KV: kv({
      "sub:client-one": b64,
      "panel:subjson": panelExt ? JSON.stringify(panelExt) : null,
    }),
  };
  const req = new Request("https://w/sub/client-one", {
    headers: { "user-agent": "sing-box SFA/1.0" },
  });
  const res = await worker.fetch(req, env, {});
  assert.equal(res.status, 200);
  return res.json();
}

const panelExt = {
  rule_set: [
    { tag: "ads-list", type: "inline", rules: [{ domain_suffix: ["ads.example"] }] },
    // Real panel templates carry these third-party CDN definitions. The
    // duplicates must not replace the built-ins, and the known geosite
    // file must be served by this worker instead.
    { tag: "geoip-ir", type: "remote", format: "binary", url: "https://cdn.example.invalid/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/ir.srs" },
    { tag: "site-ir", type: "remote", format: "binary", url: "https://cdn.example.invalid/site-ir.srs" },
    { tag: "geosite-ir", type: "remote", format: "binary", url: "https://cdn.example.invalid/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/category-ir.srs" },
  ],
  rules: [
    { domain_suffix: ["ads.example"], outbound: "block" },          // valid: kept
    { domain_suffix: ["api.example"], outbound: "api" },             // unknown outbound: dropped
    { rule_set: ["no-such-set"], outbound: "direct" },               // undefined rule-set: dropped
    { rule_set: ["site-ir"], outbound: "direct" },                   // built-in set: kept
    { domain_suffix: ["cn.example"], outbound: "direct" },           // valid: kept
    { action: "sniff" },                                             // action-only: kept
  ],
};

const profile = await fetchProfile(panelExt);
const rules = profile.route.rules;
const dump = JSON.stringify(rules);

// Bypass first, before any panel rule.
assert.deepEqual(rules[0], { action: "sniff" });
assert.equal(rules[1].action, "hijack-dns");
assert.ok(rules.findIndex((r) => r.rule_set?.includes("geoip-ir"))
  < rules.findIndex((r) => JSON.stringify(r).includes("ads.example")),
  "Iran bypass before panel rules");
// Valid rules present.
assert.ok(dump.includes("ads.example"), "ads block rule kept");
assert.ok(dump.includes("cn.example"), "direct rule kept");
assert.ok(dump.includes('"action":"sniff"'), "action-only rule kept");
// Bad rules dropped.
assert.ok(!dump.includes("api.example"), "unknown-outbound rule dropped");
assert.ok(!dump.includes("no-such-set"), "undefined rule-set rule dropped");
// The panel rule-set itself merged in.
assert.ok(
  profile.route.rule_set.some((rs) => rs.tag === "ads-list"),
  "panel rule-set merged",
);

// Without panel routing the profile still builds with the bypass only.
const plain = await fetchProfile(null);
assert.ok(plain.route.rules.some((r) =>
  JSON.stringify(r) === JSON.stringify({ rule_set: ["site-ir", "geoip-ir"], outbound: "direct" })));

// geoip-ir comes from this worker itself (not GitHub), downloaded
// directly — no proxy detour, so startup works while the tunnel is down.
// Checked with panel routing merged in and without it.
for (const p of [profile, plain]) {
  const geo = p.route.rule_set.find((rs) => rs.tag === "geoip-ir");
  assert.equal(geo.url, "https://w/geoip-ir.srs");
  assert.equal(geo.http_client, "direct-http");
  assert.ok(p.http_clients.some((c) => c.tag === "direct-http"), "direct-http client exists");
  assert.ok(!JSON.stringify(p).includes("raw.githubusercontent.com"), "no GitHub URL left in the profile");
  assert.ok(!JSON.stringify(p).includes("cdn.example"), "no panel CDN URL left in the profile");
}
assert.equal(
  profile.route.rule_set.find((rs) => rs.tag === "site-ir").type,
  "inline",
  "panel site-ir does not replace the inline built-in",
);
const geosite = profile.route.rule_set.find((rs) => rs.tag === "geosite-ir");
assert.equal(geosite.url, "https://w/geosite-ir.srs");
assert.equal(geosite.http_client, "direct-http");

// --- /geoip-ir.srs: served from the worker, cached from GitHub ---
// Minimal Cache API stand-in: match() honours the stored max-age, like
// Cloudflare's caches.default does; put() records it from Cache-Control.
function fakeCaches() {
  const store = new Map();
  const maxAgeMs = (res) => {
    const m = /max-age=(\d+)/.exec(res.headers.get("cache-control") || "");
    return m ? Number(m[1]) * 1000 : 0;
  };
  return {
    default: {
      async match(req) {
        const e = store.get(req.url);
        // >= so max-age=0 expires at once (as on Cloudflare's edge).
        if (!e || Date.now() >= e.expiresAt) return undefined;
        return new Response(e.body, { headers: e.headers });
      },
      async put(req, res) {
        const headers = {};
        res.headers.forEach((v, k) => { headers[k] = v; });
        store.set(req.url, {
          body: Buffer.from(await res.arrayBuffer()),
          headers,
          expiresAt: Date.now() + maxAgeMs(res),
        });
      },
    },
  };
}

const realFetch = globalThis.fetch;
// Real rule-sets are binary and well over 1 KB; short/HTML bodies are now
// rejected, so fixtures must be realistic too.
const srsBody = (label) => label + ":" + "x".repeat(2048);
const srsReq = () => new Request("https://w/geoip-ir.srs");
const srsEnv = { SUB_KV: kv({}) };

// Cache hit: the file is served without touching GitHub at all.
globalThis.caches = fakeCaches();
await globalThis.caches.default.put(srsReq(), new Response(srsBody("CACHED-BYTES"), {
  headers: { "content-type": "application/octet-stream", "cache-control": "public, max-age=86400" },
}));
globalThis.fetch = async () => { throw new Error("must not fetch on a cache hit"); };
let r = await worker.fetch(srsReq(), srsEnv, {});
assert.equal(r.status, 200);
assert.equal(await r.text(), srsBody("CACHED-BYTES"));
assert.equal(r.headers.get("content-type"), "application/octet-stream");

// Cache miss: fetched from GitHub once, stored, then served from cache.
globalThis.caches = fakeCaches();
let srsInit;
globalThis.fetch = async (url, init) => {
  srsInit = init;
  return new Response(srsBody("GITHUB-BYTES"), {
    status: 200, headers: { "content-type": "application/octet-stream" } });
};
r = await worker.fetch(srsReq(), srsEnv, {});
assert.ok(srsInit.signal instanceof AbortSignal, "SRS fetch carries a timeout signal");
assert.equal(r.status, 200);
assert.equal(await r.text(), srsBody("GITHUB-BYTES"));
globalThis.fetch = async () => { throw new Error("must not fetch after the file is cached"); };
r = await worker.fetch(srsReq(), srsEnv, {});
assert.equal(await r.text(), srsBody("GITHUB-BYTES"));

// GitHub down, fresh copy expired: the long-lived stale copy is served.
globalThis.caches = fakeCaches();
await globalThis.caches.default.put(srsReq(), new Response(srsBody("FRESH-BYTES"), {
  headers: { "content-type": "application/octet-stream", "cache-control": "public, max-age=0" },
}));
await globalThis.caches.default.put(new Request("https://w/geoip-ir.srs?stale=1"), new Response(srsBody("STALE-BYTES"), {
  headers: { "content-type": "application/octet-stream", "cache-control": "public, max-age=2592000" },
}));
globalThis.fetch = async () => { throw new Error("github unreachable"); };
r = await worker.fetch(srsReq(), srsEnv, {});
assert.equal(r.status, 200);
assert.equal(await r.text(), srsBody("STALE-BYTES"));
assert.equal(r.headers.get("cache-control"), "public, max-age=300",
  "stale fallback is not client-cached for 30 days");

// GitHub down and nothing cached: 502, the same failure as before.
globalThis.caches = fakeCaches();
globalThis.fetch = async () => new Response("bad gateway", { status: 502 });
r = await worker.fetch(srsReq(), srsEnv, {});
assert.equal(r.status, 502);
// A 200 that is not a rule-set must never be served or cached: HTML error
// pages, truncated bodies, non-200s, and a body that dies mid-read.
for (const bad of [
  () => new Response("<!DOCTYPE html>" + "x".repeat(2048),
    { status: 200, headers: { "content-type": "application/octet-stream" } }),
  () => new Response(srsBody("PAGE"),
    { status: 200, headers: { "content-type": "text/html; charset=utf-8" } }),
  () => new Response("tiny", { status: 200 }),
  () => new Response(srsBody("CREATED"), { status: 201 }),
  () => ({ status: 200, headers: new Headers(),
           arrayBuffer: async () => { throw new Error("body died"); } }),
]) {
  globalThis.caches = fakeCaches();
  globalThis.fetch = async () => bad();
  r = await worker.fetch(srsReq(), srsEnv, {});
  assert.equal(r.status, 502, "bad SRS upstream rejected");
  globalThis.fetch = async () => { throw new Error("still down"); };
  r = await worker.fetch(srsReq(), srsEnv, {});
  assert.equal(r.status, 502, "bad SRS body was not cached");
}
// A bad body cached before validation existed is refetched, not served.
globalThis.caches = fakeCaches();
await globalThis.caches.default.put(srsReq(), new Response("<html>oops</html>", {
  headers: { "content-type": "application/octet-stream", "cache-control": "public, max-age=86400" },
}));
globalThis.fetch = async () => new Response(srsBody("REFETCHED"), { status: 200 });
r = await worker.fetch(srsReq(), srsEnv, {});
assert.equal(await r.text(), srsBody("REFETCHED"));
// Bad upstream still falls back to a good stale copy.
globalThis.caches = fakeCaches();
await globalThis.caches.default.put(new Request("https://w/geoip-ir.srs?stale=1"),
  new Response(srsBody("STALE-BYTES"), {
    headers: { "content-type": "application/octet-stream", "cache-control": "public, max-age=2592000" },
  }));
globalThis.fetch = async () => new Response("<html>" + "x".repeat(2048), { status: 200 });
r = await worker.fetch(srsReq(), srsEnv, {});
assert.equal(await r.text(), srsBody("STALE-BYTES"));
// Rule-sets are read-only.
r = await worker.fetch(new Request("https://w/geoip-ir.srs", { method: "POST" }), srsEnv, {});
assert.equal(r.status, 405);
r = await worker.fetch(new Request("https://w/geoip-ir.srs", { method: "HEAD" }), srsEnv, {});
assert.equal(r.status, 200, "HEAD still works for SRS");
// The known panel geosite file is fetched from its GitHub source and
// cached by the worker under its own path.
globalThis.caches = fakeCaches();
let geositeUpstream = "";
globalThis.fetch = async (url) => {
  geositeUpstream = String(url);
  return new Response(srsBody("GEOSITE-BYTES"), { status: 200 });
};
r = await worker.fetch(new Request("https://w/geosite-ir.srs"), srsEnv, {});
assert.equal(r.status, 200);
assert.equal(await r.text(), srsBody("GEOSITE-BYTES"));
assert.equal(
  geositeUpstream,
  "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/category-ir.srs",
);
globalThis.fetch = realFetch;
delete globalThis.caches;

// /health answers ok.
const health = await worker.fetch(
  new Request("https://w/health"),
  { SUB_KV: kv({}) }, {},
);
assert.equal(health.status, 200);
assert.equal(await health.text(), "ok\n");

// A plain user-agent still gets the base64 link, not the JSON profile.
const sub = await worker.fetch(
  new Request("https://w/sub/client-one", { headers: { "user-agent": "curl/8" } }),
  { SUB_KV: kv({ "sub:client-one": b64 }) }, {},
);
assert.equal(await sub.text(), b64);

// --- subscription guards ---
const subEnv = { SUB_KV: kv({ "sub:client-one": b64,
  "meta:client-one": JSON.stringify({upload:10,download:20,total:1000,expire:1893456000}) }) };
assert.equal((await worker.fetch(new Request("https://w/sub/client-one"), subEnv, {}))
  .headers.get("subscription-userinfo"),
  "upload=10; download=20; total=1000; expire=1893456000");
assert.equal((await worker.fetch(new Request("https://w/sub/%E0%A4%A"), subEnv, {})).status,
  404, "malformed percent-escapes are 404, not a crash");
assert.equal((await worker.fetch(
  new Request("https://w/sub/" + "a".repeat(257)),
  { SUB_KV: kv({ ["sub:" + "a".repeat(257)]: b64 }) }, {})).status,
  404, "oversized subscription id rejected");
assert.equal((await worker.fetch(
  new Request("https://w/sub/client-one", { method: "POST" }), subEnv, {})).status, 405);
assert.equal((await worker.fetch(
  new Request("https://w/sub/client-one", { method: "HEAD" }), subEnv, {})).status, 200);
// No SUB_SECRET (existing install) keeps working above; with one set, only
// the secret path does.
assert.equal((await worker.fetch(new Request("https://w/sub/client-one"),
  { ...subEnv, SUB_SECRET: "test-secret" }, {})).status, 404);
assert.equal((await worker.fetch(new Request("https://w/sub/test-secret/client-one"),
  { ...subEnv, SUB_SECRET: "test-secret" }, {})).status, 200);

// --- reserved client names and malformed panel rule-sets ---
async function profileForName(displayName, panelExt) {
  const named = link.replace(/#.*$/, "#" + encodeURIComponent(displayName));
  const env = { SUB_KV: kv({
    "sub:client1": Buffer.from(named).toString("base64"),
    "panel:subjson": panelExt ? JSON.stringify(panelExt) : null,
  }) };
  const res = await worker.fetch(new Request("https://w/sub/client1", {
    headers: { "user-agent": "sing-box SFA/1.0" } }), env, {});
  assert.equal(res.status, 200);
  return res.json();
}
for (const reserved of ["direct", "block", "dns", "mixed-in", "proxy-http", "geoip-ir"]) {
  const p = await profileForName(reserved, {
    rules: [
      { domain_suffix: ["via.example"], outbound: "proxy" },
      { domain_suffix: ["home.example"], outbound: "direct" },
    ],
    final: "proxy",
  });
  const tag = reserved + "-proxy";
  const tags = p.outbounds.map((o) => o.tag);
  assert.equal(new Set(tags).size, tags.length, `no duplicate outbound tag for ${reserved}`);
  assert.equal(p.outbounds[0].tag, tag);
  assert.equal(p.route.final, tag);
  assert.equal(p.http_clients.find((c) => c.tag === "proxy-http").detour, tag);
  assert.equal(p.dns.servers.find((s) => s.tag === "remote").detour, tag);
  assert.equal(p.route.rules.find((x) => x.domain_suffix?.includes("via.example")).outbound, tag);
  assert.equal(p.route.rules.find((x) => x.domain_suffix?.includes("home.example")).outbound, "direct");
}
assert.equal((await profileForName("proxy")).outbounds[0].tag, "proxy");
assert.equal((await profileForName("client-one")).outbounds[0].tag, "client-one",
  "normal display name unchanged");

const messy = await profileForName("client-one", {
  rule_set: [
    null, "junk", {}, { tag: 7, type: "inline", rules: [{}] },
    { tag: "unknown-client", type: "remote", url: "https://example.com/a.srs", http_client: "nope" },
    { tag: "unknown-detour", type: "remote", url: "https://example.com/b.srs", download_detour: "nope" },
    { tag: "no-url", type: "remote" },
    { tag: "no-rules", type: "inline", rules: [] },
    { tag: "bad-type", type: "mystery" },
    { tag: "good-remote", type: "remote", format: "binary", url: "https://example.com/good.srs" },
  ],
  rules: [
    { rule_set: ["unknown-client"], outbound: "direct" },
    { type: "logical", mode: "and",
      rules: [{ rule_set: ["nested-missing"] }], outbound: "direct" },
    { type: "logical", mode: "and",
      rules: [{ domain_suffix: ["nested.example"], outbound: "api" }], outbound: "direct" },
    { type: "logical", mode: "and",
      rules: [{ rule_set: ["good-remote"] }], outbound: "direct" },
  ],
});
assert.deepEqual(messy.route.rule_set.map((x) => x.tag),
  ["site-ir", "geoip-ir", "good-remote"], "invalid panel rule-sets dropped, good one kept");
assert.equal(messy.route.rule_set.find((x) => x.tag === "good-remote").http_client, "proxy-http");
const messyDump = JSON.stringify(messy.route.rules);
assert.ok(!messyDump.includes("nested-missing") && !messyDump.includes("nested.example")
  && !messyDump.includes("unknown-client"), "rules with bad nested/dropped refs dropped");
assert.ok(messyDump.includes("good-remote"), "valid logical rule kept");

// --- external alert monitor ---
function alertKv(entries) {
  const m = new Map(Object.entries(entries)); let puts = 0;
  return { map: m, get puts() { return puts; },
    get: async (k) => m.has(k) ? m.get(k) : null,
    put: async (k, v) => { puts++; m.set(k, v); } };
}
async function runScheduled(env, now) {
  let job;
  await worker.scheduled({ scheduledTime: now }, env, { waitUntil: (p) => { job = p; } });
  await job;
}
let vpnCode = 404, panelCode = 404, sent = [], telegramFails = false, alertAttempts = 0;
globalThis.fetch = async (url, init = {}) => {
  url = String(url);
  if (url.includes("api.telegram.org")) {
    alertAttempts++;
    if (telegramFails) throw new Error("telegram down");
    sent.push(["telegram", init.body]); return new Response("{}", {status: 200});
  }
  if (url.includes("vpn-example")) return new Response("", {status: vpnCode});
  if (url.includes("panel-example")) return new Response("", {status: panelCode});
  throw new Error("unexpected fetch " + url);
};
const alertEnv = (kvStore) => ({ SUB_KV: kvStore, ALERTS_ENABLED: "1", ALERT_LABEL: "example",
  ALERT_TELEGRAM_TOKEN: "test-token", ALERT_TELEGRAM_CHAT_ID: "123", });
let akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","panel:host":"panel-example.trycloudflare.com","server:code":"abcd1234"});
await runScheduled(alertEnv(akv), 1000000);
assert.equal(akv.puts, 1, "first run records seen hosts once");
await runScheduled(alertEnv(akv), 1060000);
assert.equal(akv.puts, 1, "steady healthy external run writes no KV");
assert.equal(sent.length, 0);
vpnCode = 502;
await runScheduled(alertEnv(akv), 1120000);
assert.equal(sent.length, 0, "one failure is not an alert");
await runScheduled(alertEnv(akv), 1240000);
assert.deepEqual(sent.map(x => x[0]), ["telegram"]);
assert.ok(!JSON.stringify(sent).includes("trycloudflare"), "alert has no hostname");
let putsAfterDown = akv.puts;
await runScheduled(alertEnv(akv), 1360000);
assert.equal(sent.length, 1, "down alert does not repeat");
assert.equal(akv.puts, putsAfterDown, "steady down writes no KV");
await runScheduled(alertEnv(akv), 1240000 + 6*60*60*1000);
assert.equal(sent.length, 2, "six-hour reminder");
vpnCode = 404;
await runScheduled(alertEnv(akv), 1240000 + 6*60*60*1000 + 120000);
assert.equal(sent.length, 3, "recovery alert");
for (const code of [503, 520, 1016]) {
  vpnCode = code; sent = [];
  akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","panel:host":"panel-example.trycloudflare.com",
    "alert:state": JSON.stringify({vpn:{failures:1,down:false,lastAlert:0},panel:{failures:0,down:false,lastAlert:0}})});
  await runScheduled(alertEnv(akv), 2000000);
  assert.equal(sent.length, 1, `HTTP ${code} alerts`);
}
sent = [];
akv = alertKv({"panel:host":"panel-example.trycloudflare.com",
  "alert:state": JSON.stringify({vpn:{failures:1,down:false,lastAlert:0}})});
await runScheduled(alertEnv(akv), 3000000);
assert.deepEqual(sent.map(x => x[0]), ["telegram"], "seen missing host alerts");
telegramFails = false; vpnCode = 404; panelCode = 530; sent = [];
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","panel:host":"panel-example.trycloudflare.com","health:panel_enabled":"0"});
await runScheduled(alertEnv(akv), 4000000);
assert.equal(sent.length, 0, "panel-off is not an external alert");
assert.equal(akv.puts, 1, "seen VPN recorded once; panel-off skipped");
panelCode = 404;
// Setup grace, then Telegram failure retry/backoff and recovery.
sent = []; alertAttempts = 0;
akv = alertKv({});
await runScheduled(alertEnv(akv), 5000000);
await runScheduled(alertEnv(akv), 5120000);
assert.equal(sent.length, 0, "missing health keys before first sync do not alert");
assert.equal(akv.puts, 0);
vpnCode = 502; telegramFails = true;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","panel:host":"panel-example.trycloudflare.com",
  "alert:state": JSON.stringify({vpn:{failures:1,down:false,lastAlert:0,seen:true},panel:{failures:0,down:false,lastAlert:0,seen:true}})});
await runScheduled(alertEnv(akv), 6000000);
assert.equal(alertAttempts, 1);
await runScheduled(alertEnv(akv), 6120000);
assert.equal(alertAttempts, 2, "Telegram failure retries next tick");
await runScheduled(alertEnv(akv), 6240000);
assert.equal(alertAttempts, 2, "then bounded backoff, no KV/provider spam");
telegramFails = false;
await runScheduled(alertEnv(akv), 6120000 + 10*60*1000);
assert.deepEqual(sent.map(x => x[0]), ["telegram"], "one success dedupes incident");
let alertState = JSON.parse(akv.map.get("alert:state"));
assert.deepEqual(alertState.vpn.failedChannels, []);
vpnCode = 404; telegramFails = true;
await runScheduled(alertEnv(akv), 7000000);
alertState = JSON.parse(akv.map.get("alert:state"));
assert.equal(alertState.vpn.pending, "recovered", "recovery is not lost");
telegramFails = false;
await runScheduled(alertEnv(akv), 7120000);
assert.ok(sent.some(x => x[1].includes("recovered")), "recovery delivered on retry");

// Alerts enabled but Telegram unconfigured is a failed delivery, kept
// pending with backoff — configuring it later still surfaces the outage.
sent = []; vpnCode = 502; panelCode = 404; telegramFails = false;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","health:panel_enabled":"0",
  "alert:state": JSON.stringify({vpn:{failures:1,down:false,lastAlert:0,seen:true}})});
const unconfigured = { SUB_KV: akv, ALERTS_ENABLED: "1", ALERT_LABEL: "example" };
await runScheduled(unconfigured, 8000000);
alertState = JSON.parse(akv.map.get("alert:state"));
assert.equal(alertState.vpn.pending, "down", "unconfigured Telegram does not swallow the alert");
assert.equal(alertState.vpn.attempts, 1);
assert.equal(alertState.vpn.lastAlert, 0);
assert.equal(alertState.vpn.alerted, false);
assert.deepEqual(alertState.vpn.failedChannels, ["telegram"]);
await runScheduled(unconfigured, 8060000);
assert.equal(JSON.parse(akv.map.get("alert:state")).vpn.attempts, 1, "backoff honoured");
await runScheduled(unconfigured, 8120000);
assert.equal(JSON.parse(akv.map.get("alert:state")).vpn.attempts, 2);
await runScheduled(alertEnv(akv), 8120000 + 10*60*1000);
assert.equal(sent.length, 1, "delivered once Telegram is configured");
assert.equal(JSON.parse(akv.map.get("alert:state")).vpn.pending, "");

// A down message that was never delivered gets no phantom recovery.
sent = []; vpnCode = 502; telegramFails = true;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","health:panel_enabled":"0",
  "alert:state": JSON.stringify({vpn:{failures:1,down:false,lastAlert:0,seen:true}})});
await runScheduled(alertEnv(akv), 9000000);
vpnCode = 404; telegramFails = false;
await runScheduled(alertEnv(akv), 9120000);
assert.equal(sent.length, 0, "undelivered down + recovery suppressed whole");
alertState = JSON.parse(akv.map.get("alert:state"));
assert.deepEqual([alertState.vpn.down, alertState.vpn.pending, alertState.vpn.alerted],
  [false, "", false]);

// Present-but-invalid host alerts (grace is for a missing key only).
sent = [];
akv = alertKv({"vpn:host":"junk.example.com","health:panel_enabled":"0"});
await runScheduled(alertEnv(akv), 10000000);
assert.equal(sent.length, 0, "invalid host still needs the failure threshold");
await runScheduled(alertEnv(akv), 10120000);
assert.equal(sent.length, 1, "invalid host is not silent forever");
assert.ok(!JSON.stringify(sent).includes("junk.example"), "alert names no host");

// Corrupt state: non-objects and bad fields are sanitized, never wedging
// the monitor or firing a bogus alert from failures:"9"/down:"yes".
for (const raw of ["[]", '"x"', "42", "null", "{bad"]) {
  sent = []; vpnCode = 404;
  akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com",
    "panel:host":"panel-example.trycloudflare.com", "alert:state": raw});
  await runScheduled(alertEnv(akv), 11000000);
  assert.equal(sent.length, 0, `corrupt state ${raw} is harmless`);
}
sent = []; vpnCode = 502;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","panel:host":"panel-example.trycloudflare.com",
  "alert:state": JSON.stringify({ junk: 1, panel: [],
    vpn: { failures: "9", down: "yes", lastAlert: "x", seen: "yes", pending: "explode",
           attempts: -5, nextRetry: "x", alerted: "yes", failedChannels: "x", extra: 1 } })});
await runScheduled(alertEnv(akv), 12000000);
assert.equal(sent.length, 0, "bad fields do not fabricate an incident");
alertState = JSON.parse(akv.map.get("alert:state"));
assert.deepEqual([alertState.vpn.failures, alertState.vpn.down, alertState.vpn.pending,
  alertState.vpn.attempts, alertState.vpn.alerted], [1, false, "", 0, false]);
assert.ok(!("junk" in alertState) && !("extra" in alertState.vpn));

// Panel-off clears a panel incident; re-enabling fires nothing stale.
sent = []; vpnCode = 404; panelCode = 404;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","panel:host":"panel-example.trycloudflare.com",
  "health:panel_enabled":"0",
  "alert:state": JSON.stringify({
    vpn:{failures:0,down:false,lastAlert:0,seen:true},
    panel:{failures:2,down:true,lastAlert:1000,seen:true,pending:"down",attempts:2,alerted:true}})});
await runScheduled(alertEnv(akv), 13000000);
alertState = JSON.parse(akv.map.get("alert:state"));
assert.deepEqual([alertState.panel.down, alertState.panel.pending, alertState.panel.failures,
  alertState.panel.alerted, alertState.panel.seen], [false, "", 0, false, true]);
akv.map.delete("health:panel_enabled");
await runScheduled(alertEnv(akv), 13120000);
assert.equal(sent.length, 0, "no stale panel alert/recovery after re-enable");

// Down again before a pending recovery is delivered: send down, not recovery.
sent = []; vpnCode = 502;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","health:panel_enabled":"0",
  "alert:state": JSON.stringify({vpn:{failures:0,down:false,lastAlert:1000,seen:true,
    pending:"recovered",attempts:1,nextRetry:14600000,alerted:true}})});
await runScheduled(alertEnv(akv), 14000000);
await runScheduled(alertEnv(akv), 14120000);
assert.equal(sent.length, 1);
assert.ok(!sent[0][1].includes("recovered"), "stale recovery dropped");

// Label is capped at 64 chars in messages.
sent = []; vpnCode = 502;
akv = alertKv({"vpn:host":"vpn-example.trycloudflare.com","health:panel_enabled":"0",
  "alert:state": JSON.stringify({vpn:{failures:1,down:false,lastAlert:0,seen:true}})});
await runScheduled({ ...alertEnv(akv), ALERT_LABEL: "x".repeat(100) }, 15000000);
assert.ok(sent[0][1].includes("x".repeat(64)) && !sent[0][1].includes("x".repeat(65)));
globalThis.fetch = realFetch;

// --- panel proxy ---
// Order matters: a valid panel:host is isolate-cached for 30 s, so the
// missing/invalid cases run before the first valid one, and everything
// after it deliberately uses that same cached host.
let proxyCalls = [];
let proxyReply = () => new Response("panel", { status: 200 });
globalThis.fetch = async (url, init) => {
  proxyCalls.push([String(url), init]);
  return proxyReply();
};
for (const host of [undefined, "", "evil.example.com",
    "a.trycloudflare.com.evil.example.com", "a.trycloudflare.com:443",
    "https://a.trycloudflare.com", "-a.trycloudflare.com", "a-.trycloudflare.com",
    "a_b.trycloudflare.com", "a..trycloudflare.com", "a.trycloudflare.com/path"]) {
  r = await worker.fetch(new Request("https://w/panel/"),
    { SUB_KV: kv(host === undefined ? {} : { "panel:host": host }) }, {});
  assert.equal(r.status, 503, `panel host ${JSON.stringify(host)} rejected`);
}
assert.equal(proxyCalls.length, 0, "invalid panel host is never fetched");
// Foreign/unparseable Origin on a non-GET is refused, not rewritten into
// a same-origin request that would defeat the panel's CSRF guard.
for (const [method, origin] of [["POST", "https://evil.example.com"],
    ["PUT", "null"], ["HEAD", "https://evil.example.com"]]) {
  r = await worker.fetch(new Request("https://w/panel/api", {
    method, headers: { origin } }), { SUB_KV: kv({}) }, {});
  assert.equal(r.status, 403, `${method} with foreign Origin rejected`);
}
assert.equal(proxyCalls.length, 0);

let hostGets = 0, hostValue = "PANEL-EXAMPLE.TRYCLOUDFLARE.COM";
const panelEnv = { SUB_KV: { get: async (k) => {
  if (k === "panel:host") { hostGets++; return hostValue; }
  return null;
} } };
r = await worker.fetch(new Request("https://w/panel/login", {
  method: "POST", body: "x",
  headers: { origin: "https://w", referer: "https://w/panel/login?next=1" },
}), panelEnv, {});
assert.equal(r.status, 200, "same-origin panel POST still works");
assert.equal(proxyCalls.at(-1)[0], "https://panel-example.trycloudflare.com/panel/login");
assert.equal(proxyCalls.at(-1)[1].headers.get("origin"),
  "https://panel-example.trycloudflare.com");
assert.equal(proxyCalls.at(-1)[1].headers.get("referer"),
  "https://panel-example.trycloudflare.com/panel/login?next=1");
// Isolate cache: within 30 s no second KV read, even if KV changed.
hostValue = "other-example.trycloudflare.com";
r = await worker.fetch(new Request("https://w/panel/"), panelEnv, {});
assert.equal(hostGets, 1, "panel:host served from the isolate cache");
assert.ok(proxyCalls.at(-1)[0].startsWith("https://panel-example.trycloudflare.com/"));
// A foreign Origin/Referer on a GET passes through unrewritten; a POST
// with no Origin (non-browser client) still works.
r = await worker.fetch(new Request("https://w/panel/", {
  headers: { origin: "https://evil.example.com", referer: "https://evil.example.com/x" },
}), panelEnv, {});
assert.equal(proxyCalls.at(-1)[1].headers.get("origin"), "https://evil.example.com");
assert.equal(proxyCalls.at(-1)[1].headers.get("referer"), "https://evil.example.com/x");
r = await worker.fetch(new Request("https://w/panel/api", { method: "POST", body: "x" }),
  panelEnv, {});
assert.equal(r.status, 200);
// Absolute redirect naming the tunnel comes back to this worker's origin;
// relative and external Locations are untouched.
proxyReply = () => new Response(null, { status: 302, headers: {
  location: "https://panel-example.trycloudflare.com/panel/home?a=1#x" } });
r = await worker.fetch(new Request("https://w/panel/"), panelEnv, {});
assert.equal(r.status, 302);
assert.equal(r.headers.get("location"), "https://w/panel/home?a=1#x");
for (const location of ["/panel/home", "https://example.com/elsewhere"]) {
  proxyReply = () => new Response(null, { status: 302, headers: { location } });
  r = await worker.fetch(new Request("https://w/panel/"), panelEnv, {});
  assert.equal(r.headers.get("location"), location);
}
proxyReply = () => { throw new Error("tunnel down"); };
r = await worker.fetch(new Request("https://w/panel/"), panelEnv, {});
assert.equal(r.status, 502, "upstream failure is a 502, not a crash");
globalThis.fetch = realFetch;

// --- leak guards (docs/LEAKS_AND_UPDATES.md) ---
{
  const p0 = await fetchProfile(null);
  assert.deepEqual(p0.route.rules[0], { action: "sniff" },
    "sniff first, or protocol/domain rules match nothing on a TUN");
  assert.deepEqual(p0.route.rules[1], { type: "logical", mode: "or",
    rules: [{ protocol: "dns" }, { port: 53 }], action: "hijack-dns" },
    "plaintext DNS hijacked by protocol or port");
  assert.equal(p0.dns.final, "remote");
  assert.equal(p0.dns.strategy, "ipv4_only");
  assert.equal(p0.dns.reverse_mapping, true);
  assert.equal(p0.dns.servers.find((x) => x.tag === "remote").detour, "client-one");
  assert.deepEqual(p0.dns.rules,
    [{ rule_set: "site-ir", action: "route", server: "local" }],
    "local DNS only for Iranian names");
  assert.equal(p0.route.default_domain_resolver, "local", "bootstrap stays local");
  assert.equal(p0.route.final, "client-one");
  const tun = p0.inbounds.find((x) => x.type === "tun");
  assert.deepEqual(tun.address, ["172.19.0.1/30"], "IPv4-only TUN, deliberately");
  assert.equal(tun.strict_route, true);
  const dump0 = JSON.stringify(p0.route.rules);
  assert.ok(!dump0.includes('"stun"') && !dump0.includes('"port":443'),
    "UDP/QUIC/STUN proxied, not blocked wholesale");

  // Global panel leaks are dropped; named direct rules still apply.
  const leaky = await fetchProfile({
    final: "direct",
    rules: [
      { outbound: "direct" },
      { network: "udp", outbound: "direct" },
      { port: 443, outbound: "direct" },
      { ip_cidr: ["0.0.0.0/0"], outbound: "direct" },
      { rule_set: ["site-ir"], invert: true, outbound: "direct" },
      { type: "logical", mode: "or",
        rules: [{ domain_suffix: ["ok.example"] }, { network: "udp" }],
        outbound: "direct" },
      { action: "bypass", domain_suffix: ["bypass.example"] },
      { action: "resolve", server: "local" },
      { domain_suffix: ["ok2.example"], ip_cidr: ["0.0.0.0/0"], outbound: "direct" },
      { domain_regex: [".*"], outbound: "direct" },
      { domain_suffix: ["named.example"], outbound: "direct" },
      { ip_cidr: ["203.0.113.0/24"], outbound: "direct" },
    ],
  });
  const ld = JSON.stringify(leaky.route.rules);
  assert.equal(leaky.route.final, "client-one", "panel final direct ignored");
  assert.ok(!ld.includes("bypass.example") && !ld.includes('"resolve"')
    && !ld.includes("0.0.0.0/0") && !ld.includes('"invert"')
    && !ld.includes('"network":"udp"'), "global direct/bypass/resolve rules dropped");
  assert.ok(ld.includes("named.example") && ld.includes("203.0.113.0/24"),
    "explicit named direct rules kept");

  // Unsafe panel DNS keeps the built-in DNS, in every shape.
  const badDns = [
    { servers: [{ tag: "c", type: "https", server: "1.1.1.1" }] },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "direct" }] },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" },
                { tag: "l", type: "local" }], final: "l" },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" },
                { tag: "l", type: "local" }],
      rules: [{ action: "route", server: "l" }] },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" },
                { tag: "l", type: "local" }],
      rules: [{ domain_suffix: ["example.com"], action: "route", server: "l" }] },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" },
                { tag: "l", type: "local" }],
      rules: [{ rule_set: "site-ir", domain_suffix: ["example.com"],
                action: "route", server: "l" }] },
    { servers: [{ tag: "f", type: "fakeip", inet4_range: "198.18.0.0/15" }] },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" }],
      client_subnet: "203.0.113.0/24" },
    { servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" }],
      rules: [{ rule_set: "no-such-set", action: "route", server: "r" }] },
    { servers: [{ tag: "r", address: "https://1.1.1.1/dns-query" }] },
  ];
  for (const dns of badDns) {
    const p = await fetchProfile({ dns });
    assert.equal(p.dns.final, "remote", "unsafe panel DNS rejected");
    assert.equal(p.route.default_domain_resolver, "local");
  }
  // Provably safe panel DNS applies, normalised, with a local bootstrap
  // even when the panel named the proxied server as the resolver.
  const good = await fetchProfile({
    default_domain_resolver: "r",
    dns: {
      servers: [{ tag: "r", type: "tcp", server: "8.8.8.8", detour: "proxy" },
                { tag: "l", type: "local" }],
      rules: [{ rule_set: "site-ir", action: "route", server: "l" }],
      strategy: "prefer_ipv6", disable_cache: true,
    },
  });
  assert.equal(good.dns.final, "r");
  assert.equal(good.dns.servers.find((x) => x.tag === "r").detour, "client-one");
  assert.equal(good.dns.strategy, "ipv4_only");
  assert.equal(good.dns.reverse_mapping, true);
  assert.equal(good.dns.disable_cache, undefined);
  assert.equal(good.route.default_domain_resolver, "l",
    "bootstrap resolver is never the proxied server");
  const noLocal = await fetchProfile({ dns: {
    servers: [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" }] } });
  assert.equal(noLocal.route.default_domain_resolver, "local",
    "a local bootstrap is added when the panel has none");
}

// Inspector regressions: catch-alls in disguise, action variants, and
// DNS that is only nominally safe.
{
  const p = await fetchProfile({
    rule_set: [
      { tag: "sneaky", type: "inline", rules: [{ ip_cidr: ["0.0.0.0/0"] }] },
      { tag: "named-set", type: "inline", rules: [{ domain_suffix: ["named-set.example"] }] },
      { tag: "phone-file", type: "local", path: "x.srs" },
      { tag: "legacy-dl", type: "remote", format: "binary",
        url: "https://cdn.example.invalid/x.srs", download_detour: "direct" },
    ],
    rules: [
      { rule_set: ["sneaky"], outbound: "direct" },
      { rule_set: ["phone-file"], outbound: "direct" },
      { ip_cidr: ["0.0.0.0/1", "128.0.0.0/1"], outbound: "direct" },
      { ip_cidr: ["::/1"], outbound: "direct" },
      { domain_suffix: [".com"], outbound: "direct" },
      { domain_regex: ["."], outbound: "direct" },
      { package_name_regex: [".*"], outbound: "direct" },
      { domain_keyword: ["om"], outbound: "direct" },
      { geosite: ["cn"], outbound: "direct" },
      { action: "route-options", override_address: "203.0.113.9" },
      { action: "teleport", domain_suffix: ["x.example"] },
      { action: "hijack-dns" },
      { network: "udp", port: 443, action: "reject" },
      { protocol: "stun", action: "reject" },
      { type: "logical", mode: "or",
        rules: [{ domain_suffix: ["ok.example"] }, { domain_regex: ["."] }],
        outbound: "direct" },
      { rule_set: ["named-set"], outbound: "direct" },
    ],
  });
  const d = JSON.stringify(p.route.rules);
  assert.ok(!d.includes("sneaky") && !d.includes("phone-file")
    && !d.includes("/1") && !d.includes('".com"') && !d.includes("domain_regex")
    && !d.includes("package_name_regex") && !d.includes("geosite")
    && !d.includes("route-options") && !d.includes("teleport")
    && !d.includes('"stun"') && !d.includes('"port":443'),
    "disguised catch-alls, action variants and UDP blocks dropped");
  assert.equal(p.route.rules.filter((r) => r.action === "hijack-dns").length, 1,
    "only the built-in DNS hijack");
  assert.ok(d.includes("named-set"), "named inline set still applies");
  const legacy = p.route.rule_set.find((r) => r.tag === "legacy-dl");
  assert.equal(legacy.http_client, "direct-http");
  assert.equal(legacy.download_detour, undefined, "deprecated spelling translated");

  const servers = [{ tag: "r", type: "https", server: "1.1.1.1", detour: "proxy" },
                   { tag: "l", type: "local" }];
  // A set merely tagged geosite-ir, a hostname/missing proxied resolver,
  // and a catch-all DNS reject all keep the built-in DNS.
  for (const ext of [
    { rule_set: [{ tag: "geosite-ir", type: "inline", rules: [{ domain_regex: ["."] }] }],
      dns: { servers, rules: [{ rule_set: "geosite-ir", action: "route", server: "l" }] } },
    { dns: { servers: [{ tag: "r", type: "https", server: "dns.example", detour: "proxy" }] } },
    { dns: { servers: [{ tag: "r", type: "https", detour: "proxy" }] } },
    { dns: { servers, rules: [{ action: "reject" }] } },
    { dns: { servers, rules: [{ domain_suffix: ["ir"], action: "route", server: "l" }] } },
  ]) {
    assert.equal((await fetchProfile(ext)).dns.final, "remote", "nominally safe DNS refused");
  }
  const good = await fetchProfile({ dns: { servers,
    rules: [{ rule_set: "site-ir", action: "route", server: "l", strategy: "prefer_ipv6" }] } });
  assert.equal(good.dns.rules[0].strategy, undefined, "per-rule strategy cannot undo ipv4_only");
}

console.log("worker tests: OK");
