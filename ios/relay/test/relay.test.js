// node --test relay/test
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  activityRequest,
  apnsDeliver,
  apnsPayload,
  clearPayload,
  createRateLimiter,
  handle,
  openHandle,
  pushDelivery,
  unb64url,
} from "../src/relay.js";

const keyPair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const pkcs8 = Buffer.from(await crypto.subtle.exportKey("pkcs8", keyPair.privateKey)).toString("base64");
const ENV = {
  APNS_KEY: `-----BEGIN PRIVATE KEY-----\n${pkcs8.match(/.{1,64}/g).join("\n")}\n-----END PRIVATE KEY-----\n`,
  APNS_KEY_ID: "ABC123DEFG",
  APNS_TEAM_ID: "TEAM123456",
  APNS_TOPIC: "nyc.amin.clotho",
  HANDLE_KEYS: JSON.stringify({ 1: Buffer.alloc(32, 7).toString("base64"), 2: Buffer.alloc(32, 9).toString("base64") }),
  HANDLE_KEY_ID: "2",
};
const TOKEN = "ab".repeat(32);
const COLLAPSE = "0123456789abcdef0123456789abcdef";

function post(path, body) {
  return new Request(`https://relay.test${path}`, { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) });
}

async function register(env = ENV) {
  const res = await handle(post("/v1/register", { token: TOKEN.toUpperCase(), env: "sandbox" }), env);
  assert.equal(res.status, 200);
  return (await res.json()).handle;
}

test("register seals the token into a handle only the relay opens", async () => {
  const h = await register();
  assert.equal(unb64url(h)[0], 2, "sealed with the current key id");
  assert.ok(!h.includes(TOKEN));
  assert.deepEqual(await openHandle(ENV, h), { token: TOKEN, env: "sandbox" });
  // An old key id still opens; an unknown one doesn't.
  const old = await register({ ...ENV, HANDLE_KEY_ID: "1" });
  assert.deepEqual(await openHandle(ENV, old), { token: TOKEN, env: "sandbox" });
  assert.equal(await openHandle({ ...ENV, HANDLE_KEYS: JSON.stringify({ 2: JSON.parse(ENV.HANDLE_KEYS)[2] }) }, old), null);
});

test("register rejects bad input", async () => {
  for (const body of [{ token: "xyz", env: "sandbox" }, { token: TOKEN, env: "prod" }, {}, "not json"]) {
    assert.equal((await handle(post("/v1/register", body), ENV)).status, 400);
  }
});

test("push delivers the ciphertext to the sealed token", async () => {
  const h = await register();
  const sent = [];
  const res = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE }), ENV, {
    deliver: async (_env, msg) => { sent.push(msg); return { status: 200 }; },
  });
  assert.equal(res.status, 200);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].token, TOKEN);
  assert.equal(sent[0].env, "sandbox");
  assert.equal(sent[0].collapseID, COLLAPSE);
  assert.equal(sent[0].pushType, "alert");
  assert.equal(sent[0].priority, "10");
  assert.deepEqual(sent[0].payload, {
    aps: {
      alert: { title: "Clotho", body: "An agent needs you" },
      "mutable-content": 1,
      "interruption-level": "active",
      sound: "default",
      "thread-id": COLLAPSE,
    },
    e: "AAEC/w==",
    cid: COLLAPSE,
  });
});

test("silent: false sends the same payload as no field", async () => {
  const h = await register();
  const sent = [];
  const res = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, silent: false }), ENV, {
    deliver: async (_env, msg) => { sent.push(msg); return { status: 200 }; },
  });
  assert.equal(res.status, 200);
  assert.equal(sent[0].pushType, "alert");
  assert.equal(sent[0].priority, "10");
  assert.deepEqual(sent[0].payload, {
    aps: {
      alert: { title: "Clotho", body: "An agent needs you" },
      "mutable-content": 1,
      "interruption-level": "active",
      sound: "default",
      "thread-id": COLLAPSE,
    },
    e: "AAEC/w==",
    cid: COLLAPSE,
  });
  assert.deepEqual(Object.keys(sent[0].payload.aps), ["alert", "mutable-content", "interruption-level", "sound", "thread-id"]);
});

test("a legacy silent push has no sound, is passive with priority 5, and still runs the extension", async () => {
  const h = await register();
  const sent = [];
  const res = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, silent: true }), ENV, {
    deliver: async (_env, msg) => { sent.push(msg); return { status: 200 }; },
  });
  assert.equal(res.status, 200);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].token, TOKEN);
  assert.equal(sent[0].collapseID, COLLAPSE);
  assert.equal(sent[0].pushType, "alert");
  assert.equal(sent[0].priority, "5");
  const { aps, e, cid } = sent[0].payload;
  assert.ok(!("sound" in aps));
  assert.equal(aps["interruption-level"], "passive");
  assert.equal(aps["mutable-content"], 1);
  assert.equal(aps["thread-id"], COLLAPSE);
  assert.equal(e, "AAEC/w==");
  assert.equal(cid, COLLAPSE);
  assert.deepEqual(sent[0].payload, {
    aps: {
      alert: { title: "Clotho", body: "An agent needs you" },
      "mutable-content": 1,
      "interruption-level": "passive",
      "thread-id": COLLAPSE,
    },
    e: "AAEC/w==",
    cid: COLLAPSE,
  });
});

test("silent must be a boolean, null or absent", async () => {
  const h = await register();
  const deliver = async () => assert.fail("must not deliver");
  for (const silent of ["yes", 1]) {
    const res = await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, silent }), ENV, { deliver });
    assert.equal(res.status, 400, JSON.stringify(silent));
    assert.deepEqual(await res.json(), { error: "bad_request" });
  }
});

test("silent: null sends the same payload as no field", async () => {
  const h = await register();
  const sent = [];
  const deliver = async (_env, msg) => { sent.push(msg); return { status: 200 }; };
  const absent = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE }), ENV, { deliver });
  const nulled = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, silent: null }), ENV, { deliver });
  assert.equal(absent.status, 200);
  assert.equal(nulled.status, 200);
  assert.equal(sent.length, 2);
  assert.deepEqual(sent[1].payload, sent[0].payload);
  assert.equal(sent[1].priority, "10");
  assert.deepEqual(sent[1].payload, {
    aps: {
      alert: { title: "Clotho", body: "An agent needs you" },
      "mutable-content": 1,
      "interruption-level": "active",
      sound: "default",
      "thread-id": COLLAPSE,
    },
    e: "AAEC/w==",
    cid: COLLAPSE,
  });
});

test("push tier: action sends time-sensitive alert with priority 10, sound, and top-level cid", async () => {
  const h = await register();
  const sent = [];
  const deliver = async (_env, msg) => { sent.push(msg); return { status: 200 }; };
  for (const extra of [{}, { silent: false }, { silent: true }]) {
    const res = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, tier: "action", ...extra }), ENV, { deliver });
    assert.equal(res.status, 200, JSON.stringify(extra));
  }
  assert.equal(sent.length, 3);
  for (const msg of sent) {
    assert.equal(msg.pushType, "alert");
    assert.equal(msg.priority, "10");
    assert.equal(msg.collapseID, COLLAPSE);
    assert.deepEqual(msg.payload, {
      aps: {
        alert: { title: "Clotho", body: "An agent needs you" },
        "mutable-content": 1,
        "interruption-level": "time-sensitive",
        sound: "default",
        "thread-id": COLLAPSE,
      },
      e: "AAEC/w==",
      cid: COLLAPSE,
    });
  }
});

test("push tier: review maps silent to passive/priority 5 and non-silent to active/priority 10", async () => {
  const h = await register();
  const sent = [];
  const deliver = async (_env, msg) => { sent.push(msg); return { status: 200 }; };

  const silentReview = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, tier: "review", silent: true }), ENV, { deliver });
  assert.equal(silentReview.status, 200);
  assert.equal(sent[0].pushType, "alert");
  assert.equal(sent[0].priority, "5");
  assert.deepEqual(sent[0].payload, {
    aps: {
      alert: { title: "Clotho", body: "An agent needs you" },
      "mutable-content": 1,
      "interruption-level": "passive",
      "thread-id": COLLAPSE,
    },
    e: "AAEC/w==",
    cid: COLLAPSE,
  });
  assert.ok(!("sound" in sent[0].payload.aps));

  for (const extra of [{}, { silent: false }, { silent: null }]) {
    const res = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, tier: "review", ...extra }), ENV, { deliver });
    assert.equal(res.status, 200, JSON.stringify(extra));
  }
  for (const msg of sent.slice(1)) {
    assert.equal(msg.pushType, "alert");
    assert.equal(msg.priority, "10");
    assert.deepEqual(msg.payload, {
      aps: {
        alert: { title: "Clotho", body: "An agent needs you" },
        "mutable-content": 1,
        "interruption-level": "active",
        sound: "default",
        "thread-id": COLLAPSE,
      },
      e: "AAEC/w==",
      cid: COLLAPSE,
    });
  }
});

test("push tier: passive sends passive alert with priority 5 and no sound", async () => {
  const h = await register();
  const sent = [];
  const deliver = async (_env, msg) => { sent.push(msg); return { status: 200 }; };
  for (const extra of [{}, { silent: false }, { silent: true }]) {
    const res = await handle(post("/v1/push", { handle: h, ciphertext: "AAEC/w==", collapse_id: COLLAPSE, tier: "passive", ...extra }), ENV, { deliver });
    assert.equal(res.status, 200, JSON.stringify(extra));
  }
  assert.equal(sent.length, 3);
  for (const msg of sent) {
    assert.equal(msg.pushType, "alert");
    assert.equal(msg.priority, "5");
    assert.ok(!("sound" in msg.payload.aps));
    assert.equal(msg.payload.aps["interruption-level"], "passive");
    assert.equal(msg.payload.cid, COLLAPSE);
  }
});

test("push tier: null falls back to legacy silent mapping; invalid tier returns 400", async () => {
  const h = await register();
  const sent = [];
  const deliver = async (_env, msg) => { sent.push(msg); return { status: 200 }; };
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, tier: null }), ENV, { deliver })).status, 200);
  assert.equal(sent[0].payload.aps["interruption-level"], "active");
  assert.equal(sent[0].priority, "10");
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, tier: null, silent: true }), ENV, { deliver })).status, 200);
  assert.equal(sent[1].payload.aps["interruption-level"], "passive");
  assert.equal(sent[1].priority, "5");

  const failDeliver = async () => assert.fail("must not deliver");
  for (const tier of ["", "urgent", "ACTION", "time-sensitive", "toString", "__proto__", 1, true, false, {}, []]) {
    const res = await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, tier }), ENV, { deliver: failDeliver });
    assert.equal(res.status, 400, JSON.stringify(tier));
    assert.deepEqual(await res.json(), { error: "bad_request" });
  }
});

test("apnsPayload supports legacy boolean third argument and never forwards extra cleartext fields", async () => {
  assert.equal(apnsPayload("AA==", COLLAPSE, true).aps["interruption-level"], "passive");
  assert.ok(!("sound" in apnsPayload("AA==", COLLAPSE, true).aps));
  assert.equal(apnsPayload("AA==", COLLAPSE, false).aps["interruption-level"], "active");
  assert.equal(apnsPayload("AA==", COLLAPSE, false).cid, COLLAPSE);
  assert.deepEqual(pushDelivery("action"), { interruptionLevel: "time-sensitive", priority: "10", sound: "default" });

  // Extra cleartext fields (e.g. badge, pane, summary) must never be forwarded to APNs.
  const h = await register();
  let sent;
  const res = await handle(post("/v1/push", {
    handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, tier: "action",
    badge: 5, pane: 42, summary: "secret",
  }), ENV, { deliver: async (_env, msg) => { sent = msg; return { status: 200 }; } });
  assert.equal(res.status, 200);
  assert.deepEqual(Object.keys(sent.payload), ["aps", "e", "cid"]);
  assert.ok(!("badge" in sent.payload.aps));
});

test("a silent push keeps the size limit and the rate limit", async () => {
  const h = await register();
  const deliver = async () => assert.fail("must not deliver");
  const long = await handle(post("/v1/push", { handle: h, ciphertext: "A".repeat(3004), collapse_id: COLLAPSE, silent: true }), ENV, { deliver });
  assert.equal(long.status, 400);
  const env = { ...ENV, RATE_LIMITER: { limit: async () => ({ success: false }) } };
  const limited = await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, silent: true }), env, { deliver });
  assert.equal(limited.status, 429);
});

test("push rejects tampered handles and bad bodies", async () => {
  const h = await register();
  const bytes = unb64url(h);
  bytes[20] ^= 1;
  const tampered = Buffer.from(bytes).toString("base64url");
  const deliver = async () => assert.fail("must not deliver");
  assert.equal((await handle(post("/v1/push", { handle: tampered, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver })).status, 403);
  assert.equal((await handle(post("/v1/push", { handle: "nope", ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver })).status, 403);
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: "x" }), ENV, { deliver })).status, 400);
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "A".repeat(3004), collapse_id: COLLAPSE }), ENV, { deliver })).status, 400);
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "<script>", collapse_id: COLLAPSE }), ENV, { deliver })).status, 400);
});

test("APNs answers map to what clothod acts on", async () => {
  const h = await register();
  const cases = [
    [{ status: 410, reason: "Unregistered" }, 410],
    [{ status: 400, reason: "BadDeviceToken" }, 410],
    [{ status: 429, reason: "TooManyRequests" }, 429],
    [{ status: 500, reason: "InternalServerError" }, 502],
    [{ status: 403, reason: "InvalidProviderToken" }, 502],
  ];
  for (const [apns, expected] of cases) {
    const res = await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver: async () => apns });
    assert.equal(res.status, expected, JSON.stringify(apns));
  }
});

test("the rate limiter turns pushes away with 429", async () => {
  const h = await register();
  const env = { ...ENV, RATE_LIMITER: { limit: async () => ({ success: false }) } };
  const res = await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), env, {
    deliver: async () => assert.fail("must not deliver"),
  });
  assert.equal(res.status, 429);
});

test("apnsDeliver sends a valid ES256 provider token and the APNs headers", async (t) => {
  let seen;
  t.mock.method(globalThis, "fetch", async (url, init) => { seen = { url, init }; return new Response("", { status: 200 }); });
  const now = 1761512345000;
  const res = await apnsDeliver(ENV, { token: TOKEN, env: "production", payload: { aps: {} }, collapseID: COLLAPSE, now });
  assert.equal(res.status, 200);
  assert.equal(seen.url, `https://api.push.apple.com/3/device/${TOKEN}`);
  const h = seen.init.headers;
  assert.equal(h["apns-topic"], "nyc.amin.clotho");
  assert.equal(h["apns-push-type"], "alert");
  assert.equal(h["apns-collapse-id"], COLLAPSE);
  assert.equal(h["apns-expiration"], String(now / 1000 + 3600));
  const [header, claims, sig] = h.authorization.replace("bearer ", "").split(".");
  assert.deepEqual(JSON.parse(Buffer.from(header, "base64url")), { alg: "ES256", kid: "ABC123DEFG" });
  assert.deepEqual(JSON.parse(Buffer.from(claims, "base64url")), { iss: "TEAM123456", iat: now / 1000 });
  const ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, keyPair.publicKey,
    Buffer.from(sig, "base64url"), new TextEncoder().encode(`${header}.${claims}`));
  assert.ok(ok, "signature verifies with the key's public half");
});

// Live Activities (docs/ios-redesign.md, phase 6).
const ACTIVITY_TOKEN = "cd".repeat(80);
function activity(h, extra = {}) {
  return {
    handle: h, token: ACTIVITY_TOKEN, event: "update", timestamp: 1761512345,
    content: { state: "running", kind: "claude", since: 1761512300, started: 1761512200 }, stale: 1761513245, ...extra,
  };
}

test("an activity update goes to the activity's token as a liveactivity push", async () => {
  const h = await register();
  let sent;
  const res = await handle(post("/v1/activity", activity(h)), ENV, { deliver: async (_, msg) => { sent = msg; return { status: 200 }; } });
  assert.equal(res.status, 200);
  assert.equal(sent.token, ACTIVITY_TOKEN);
  assert.equal(sent.env, "sandbox", "the handle's environment when none is given");
  assert.equal(sent.pushType, "liveactivity");
  assert.equal(sent.topic, "nyc.amin.clotho.push-type.liveactivity");
  assert.equal(sent.priority, "5");
  assert.deepEqual(sent.payload, { aps: {
    timestamp: 1761512345, event: "update", "stale-date": 1761513245,
    "content-state": { state: "running", kind: "claude", since: 1761512300, started: 1761512200 },
  } });
});

test("an activity end is high priority and carries its dismissal date", async () => {
  const h = await register();
  let sent;
  const body = activity(h, { event: "end", dismiss: 1761512645, content: { state: "done", kind: "claude", since: 1761512340, started: 1761512200 } });
  const env = { ...ENV, ACTIVITY_LIMITER: { limit: async () => ({ success: false }) } };
  const res = await handle(post("/v1/activity", body), env, { deliver: async (_, msg) => { sent = msg; return { status: 200 }; } });
  assert.equal(res.status, 200, "an end isn't rate limited");
  assert.equal(sent.priority, "10");
  assert.equal(sent.payload.aps.event, "end");
  assert.equal(sent.payload.aps["dismissal-date"], 1761512645);
});

test("activity content takes no unknown keys or malformed fields", async () => {
  const h = await register();
  const deliver = async () => assert.fail("must not deliver");
  const bad = [
    activity(h, { content: { state: "running", kind: "claude", since: 1, started: 1, message: "rm -rf /" } }),
    activity(h, { content: { state: "Allow rm -rf build?", kind: "claude", since: 1, started: 1 } }),
    activity(h, { content: { state: "running", kind: "claude", since: "now", started: 1 } }),
    activity(h, { event: "start" }),
    activity(h, { token: "not hex" }),
    activity(h, { timestamp: 1.5 }),
    activity(h, { env: "staging" }),
  ];
  for (const body of bad) {
    const res = await handle(post("/v1/activity", body), ENV, { deliver });
    assert.equal(res.status, 400, JSON.stringify(body.content ?? body));
  }
  const tampered = await handle(post("/v1/activity", activity(h.slice(0, -4) + "AAAA")), ENV, { deliver });
  assert.equal(tampered.status, 403);
});

test("activity content passes the tool, detail and message through unchanged", async () => {
  const h = await register();
  let sent;
  const content = { state: "waiting", kind: "claude", since: 1761512300, started: 1761512200, tool: "Bash",
                    detail: "rm -rf build — ünïcødé 🚀", msg: "Claude needs your permission to use Bash" };
  const res = await handle(post("/v1/activity", activity(h, { content })), ENV, { deliver: async (_, msg) => { sent = msg; return { status: 200 }; } });
  assert.equal(res.status, 200);
  assert.deepEqual(sent.payload.aps["content-state"], content);
  // At the caps, counted in Unicode scalars: 300 emoji are 600 UTF-16 units but pass.
  const full = { ...content, tool: "mcp__github__create_pull_request_" + "t".repeat(29), detail: "d".repeat(200), msg: "🚀".repeat(300) };
  assert.equal((await handle(post("/v1/activity", activity(h, { content: full })), ENV, { deliver: async () => ({ status: 200 }) })).status, 200);
});

test("activity text is capped, one line, and only under known keys", async () => {
  const h = await register();
  const deliver = async () => assert.fail("must not deliver");
  const base = { state: "running", kind: "claude", since: 1, started: 1 };
  const bad = [
    { ...base, tool: "t".repeat(65) },
    { ...base, tool: "Bash Edit" },
    { ...base, detail: "d".repeat(201) },
    { ...base, msg: "m".repeat(301) },
    { ...base, msg: "two\nlines" },
    { ...base, detail: "tab\there" },
    { ...base, msg: "sep\u2028arator" },
    { ...base, msg: "" },
    { ...base, tool: 7 },
    { ...base, detail: null },
    { ...base, prompt: "secret" },
  ];
  for (const content of bad) {
    const res = await handle(post("/v1/activity", activity(h, { content })), ENV, { deliver });
    assert.equal(res.status, 400, JSON.stringify(content));
  }
});

test("activity content keys are looked up as own keys only", async () => {
  const h = await register();
  const deliver = async () => assert.fail("must not deliver");
  for (const key of ["constructor", "toString", "__proto__", "hasOwnProperty"]) {
    // As the Worker reads it: JSON.parse makes "__proto__" an own key.
    const raw = `{"state":"running","kind":"claude","since":1,"started":1,${JSON.stringify(key)}:"x"}`;
    const body = { ...activity(h), content: JSON.parse(raw) };
    assert.ok(Object.keys(body.content).includes(key), key);
    assert.equal(activityRequest(body), null, key);
    const res = await handle(post("/v1/activity", body), ENV, { deliver });
    assert.equal(res.status, 400, key);
  }
});

test("activity updates are rate limited, and APNs answers map as for alerts", async () => {
  const h = await register();
  const limited = { ...ENV, ACTIVITY_LIMITER: { limit: async () => ({ success: false }) } };
  const res = await handle(post("/v1/activity", activity(h)), limited, { deliver: async () => assert.fail("must not deliver") });
  assert.equal(res.status, 429);
  for (const [apns, expected] of [[{ status: 410, reason: "Unregistered" }, 410], [{ status: 400, reason: "ExpiredToken" }, 410],
                                  [{ status: 429, reason: "TooManyRequests" }, 429], [{ status: 500 }, 502]]) {
    const r = await handle(post("/v1/activity", activity(h)), ENV, { deliver: async () => apns });
    assert.equal(r.status, expected, JSON.stringify(apns));
  }
});

test("activity content accepts optional src and replyable and rejects invalid values", async () => {
  const h = await register();
  const base = { state: "waiting", kind: "claude", since: 1761512300, started: 1761512200 };
  for (const src of ["hook", "detected", "osc"]) {
    for (const replyable of [true, false]) {
      let sent;
      const content = { ...base, src, replyable };
      const res = await handle(post("/v1/activity", activity(h, { content })), ENV, {
        deliver: async (_, msg) => { sent = msg; return { status: 200 }; },
      });
      assert.equal(res.status, 200, `${src}/${replyable}`);
      assert.deepEqual(sent.payload.aps["content-state"], content);
    }
  }
  const failDeliver = async () => assert.fail("must not deliver");
  const bad = [
    { ...base, src: "unknown" },
    { ...base, src: "" },
    { ...base, src: null },
    { ...base, src: 1 },
    { ...base, replyable: "true" },
    { ...base, replyable: 1 },
    { ...base, replyable: null },
  ];
  for (const content of bad) {
    const res = await handle(post("/v1/activity", activity(h, { content })), ENV, { deliver: failDeliver });
    assert.equal(res.status, 400, JSON.stringify(content));
  }
});

// Encrypted background clears (/v1/clear, Phase 1).
test("clear sends an APNs background push with priority 5, content-available, e, cid, and non-colliding collapse-id", async (t) => {
  const h = await register();
  // Exact size of a 1024-byte padded HPKE ciphertext: 1072 bytes = 1432 base64 chars.
  const ct1024 = Buffer.alloc(1072, 0x42).toString("base64");
  assert.equal(ct1024.length, 1432);

  let seen;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    seen = { url, init };
    return new Response("", { status: 200 });
  });
  const now = 1761520000000;
  const clearLimiter = createRateLimiter();
  const res = await handle(post("/v1/clear", { handle: h, ciphertext: ct1024, collapse_id: COLLAPSE }), ENV, { now, clearLimiter });
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), {});
  assert.equal(seen.url, `https://api.sandbox.push.apple.com/3/device/${TOKEN}`);

  const hdr = seen.init.headers;
  assert.equal(hdr["apns-topic"], "nyc.amin.clotho");
  assert.equal(hdr["apns-push-type"], "background");
  assert.equal(hdr["apns-priority"], "5");
  assert.equal(hdr["apns-collapse-id"], `clear-${COLLAPSE}`);
  assert.ok(hdr["apns-collapse-id"] !== COLLAPSE, "must not collide with alert push collapse-id");
  assert.ok(hdr["apns-collapse-id"].length <= 64, "within APNs 64-byte collapse-id limit");
  assert.equal(hdr["apns-expiration"], String(Math.floor(now / 1000) + 3600));

  const body = JSON.parse(seen.init.body);
  assert.deepEqual(body, clearPayload(ct1024, COLLAPSE));
  assert.deepEqual(body, {
    aps: { "content-available": 1 },
    e: ct1024,
    cid: COLLAPSE,
  });
  assert.deepEqual(Object.keys(body.aps), ["content-available"]);
});

test("clear validates request body, ciphertext bound, and handle without burning rate-limit quota", async () => {
  const h = await register();
  const bytes = unb64url(h);
  bytes[20] ^= 1;
  const tampered = Buffer.from(bytes).toString("base64url");
  const clearLimiter = createRateLimiter();
  const deliver = async () => assert.fail("must not deliver");
  const now = 1761520000000;

  const bad400 = [
    "not json",
    [],
    {},
    { handle: h, ciphertext: "", collapse_id: COLLAPSE },
    { handle: h, ciphertext: "<script>", collapse_id: COLLAPSE },
    { handle: h, ciphertext: "A".repeat(1604), collapse_id: COLLAPSE }, // > 1600 clear cap
    { handle: h, ciphertext: "A".repeat(2796), collapse_id: COLLAPSE }, // 2048B alert record too large for clear
    { handle: h, ciphertext: "AA==", collapse_id: "x" },
    { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE.toUpperCase() },
    { handle: h, ciphertext: "AA==", collapse_id: 12345 },
    { handle: 123, ciphertext: "AA==", collapse_id: COLLAPSE },
  ];
  for (const body of bad400) {
    const res = await handle(post("/v1/clear", body), ENV, { deliver, now, clearLimiter });
    assert.equal(res.status, 400, JSON.stringify(body));
    assert.deepEqual(await res.json(), { error: "bad_request" });
  }
  for (const badHandle of [tampered, "nope"]) {
    const res = await handle(post("/v1/clear", { handle: badHandle, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver, now, clearLimiter });
    assert.equal(res.status, 403, badHandle);
    assert.deepEqual(await res.json(), { error: "bad_handle" });
  }

  // Max allowed clear ciphertext (1600 chars) succeeds, proving none of the invalid requests burned quota.
  const ok = await handle(post("/v1/clear", { handle: h, ciphertext: "A".repeat(1600), collapse_id: COLLAPSE }), ENV, {
    deliver: async () => ({ status: 200 }),
    now,
    clearLimiter,
  });
  assert.equal(ok.status, 200);
});

test("clear enforces 15/hour per-handle rate limit, distinct from alert pushes and other handles", async () => {
  const h1 = await register();
  const h2 = await register();
  const clearLimiter = createRateLimiter();
  const deliver = async () => ({ status: 200 });
  const t0 = 1761520000000;
  const HOUR = 60 * 60 * 1000;

  // Send 10 clears at t0 and 5 clears at t0 + 30 min -> all 15 allowed.
  for (let i = 0; i < 10; i++) {
    const res = await handle(post("/v1/clear", { handle: h1, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver, now: t0, clearLimiter });
    assert.equal(res.status, 200, `clear ${i + 1}`);
  }
  for (let i = 0; i < 5; i++) {
    const res = await handle(post("/v1/clear", { handle: h1, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver, now: t0 + HOUR / 2, clearLimiter });
    assert.equal(res.status, 200, `clear ${i + 11}`);
  }

  // 16th clear within the hour is rejected with 429 and never reaches deliver.
  const limited = await handle(post("/v1/clear", { handle: h1, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, {
    deliver: async () => assert.fail("must not deliver when rate limited"),
    now: t0 + HOUR - 1,
    clearLimiter,
  });
  assert.equal(limited.status, 429);
  assert.deepEqual(await limited.json(), { error: "rate_limited" });

  // A different handle has its own independent 15/hour quota.
  const otherHandle = await handle(post("/v1/clear", { handle: h2, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, {
    deliver,
    now: t0 + HOUR - 1,
    clearLimiter,
  });
  assert.equal(otherHandle.status, 200);

  // Alert pushes (/v1/push) for h1 are unaffected by h1's /v1/clear limit.
  const alertPush = await handle(post("/v1/push", { handle: h1, ciphertext: "AA==", collapse_id: COLLAPSE, tier: "action" }), ENV, {
    deliver,
    now: t0 + HOUR - 1,
    clearLimiter,
  });
  assert.equal(alertPush.status, 200);

  // At t0 + 1h, the first 10 timestamps expire while the 5 at t0 + 30m remain in the window.
  for (let i = 0; i < 10; i++) {
    const res = await handle(post("/v1/clear", { handle: h1, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, { deliver, now: t0 + HOUR, clearLimiter });
    assert.equal(res.status, 200, `reopened slot ${i + 1}`);
  }
  // 11th request at t0 + 1h hits the cap again (5 from t0+30m + 10 from t0+60m = 15).
  const limitedAgain = await handle(post("/v1/clear", { handle: h1, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, {
    deliver: async () => assert.fail("must not deliver on sliding window cap"),
    now: t0 + HOUR,
    clearLimiter,
  });
  assert.equal(limitedAgain.status, 429);
});

test("clear uses CLEAR_LIMITER (not RATE_LIMITER) and maps APNs responses", async () => {
  const h = await register();
  const clearLimiter = createRateLimiter();
  const now = 1761520000000;

  // RATE_LIMITER rejects /v1/push, but must NOT block /v1/clear.
  const pushLimitedEnv = { ...ENV, RATE_LIMITER: { limit: async () => ({ success: false }) } };
  assert.equal((await handle(post("/v1/clear", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), pushLimitedEnv, {
    deliver: async () => ({ status: 200 }), now, clearLimiter,
  })).status, 200);

  // CLEAR_LIMITER blocks /v1/clear with 429 and does not block /v1/push.
  const clearLimitedEnv = { ...ENV, CLEAR_LIMITER: { limit: async () => ({ success: false }) } };
  assert.equal((await handle(post("/v1/clear", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), clearLimitedEnv, {
    deliver: async () => assert.fail("must not deliver"), now, clearLimiter,
  })).status, 429);
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), clearLimitedEnv, {
    deliver: async () => ({ status: 200 }), now, clearLimiter,
  })).status, 200);

  // APNs error mapping matches /v1/push.
  const cases = [
    [{ status: 410, reason: "Unregistered" }, 410],
    [{ status: 400, reason: "BadDeviceToken" }, 410],
    [{ status: 400, reason: "DeviceTokenNotForTopic" }, 410],
    [{ status: 429, reason: "TooManyRequests" }, 429],
    [{ status: 500, reason: "InternalServerError" }, 502],
  ];
  for (const [apns, expected] of cases) {
    const r = await handle(post("/v1/clear", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, {
      deliver: async () => apns, now, clearLimiter,
    });
    assert.equal(r.status, expected, JSON.stringify(apns));
  }
});

test("push end-to-end through apnsDeliver sends exact headers for action and passive tiers", async (t) => {
  const h = await register();
  const seen = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    seen.push({ url, init });
    return new Response("", { status: 200 });
  });
  const now = 1761520000000;
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, tier: "action" }), ENV, { now })).status, 200);
  assert.equal((await handle(post("/v1/push", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE, tier: "passive" }), ENV, { now })).status, 200);
  assert.equal(seen.length, 2);

  assert.equal(seen[0].init.headers["apns-push-type"], "alert");
  assert.equal(seen[0].init.headers["apns-priority"], "10");
  assert.equal(seen[0].init.headers["apns-collapse-id"], COLLAPSE);
  const actionBody = JSON.parse(seen[0].init.body);
  assert.equal(actionBody.aps["interruption-level"], "time-sensitive");
  assert.equal(actionBody.aps.sound, "default");
  assert.equal(actionBody.cid, COLLAPSE);

  assert.equal(seen[1].init.headers["apns-push-type"], "alert");
  assert.equal(seen[1].init.headers["apns-priority"], "5");
  assert.equal(seen[1].init.headers["apns-collapse-id"], COLLAPSE);
  const passiveBody = JSON.parse(seen[1].init.body);
  assert.equal(passiveBody.aps["interruption-level"], "passive");
  assert.ok(!("sound" in passiveBody.aps));
  assert.equal(passiveBody.cid, COLLAPSE);
});

test("clear default module limiter enforces 15/hour and never forwards extra cleartext fields", async () => {
  const h = await register();
  const sent = [];
  const deliver = async (_env, msg) => { sent.push(msg); return { status: 200 }; };
  const now = 1761530000000;
  for (let i = 0; i < 15; i++) {
    const res = await handle(post("/v1/clear", {
      handle: h, ciphertext: "AA==", collapse_id: COLLAPSE,
      badge: 0, cleared: [1, 2], ny: [3],
    }), ENV, { deliver, now });
    assert.equal(res.status, 200);
  }
  assert.deepEqual(Object.keys(sent[0].payload), ["aps", "e", "cid"]);
  assert.deepEqual(Object.keys(sent[0].payload.aps), ["content-available"]);
  const over = await handle(post("/v1/clear", { handle: h, ciphertext: "AA==", collapse_id: COLLAPSE }), ENV, {
    deliver: async () => assert.fail("must not deliver"), now,
  });
  assert.equal(over.status, 429);
});

test("createRateLimiter bounds memory and sweeps expired entries before evicting", () => {
  const limiter = createRateLimiter({ limit: 1, windowMs: 1000, maxKeys: 2 });
  assert.equal(limiter.allow("a", 0), true);
  assert.equal(limiter.allow("a", 500), false);
  assert.equal(limiter.allow("b", 500), true);
  // At t=1000, "a" is expired and swept when "c" arrives, so "b" stays tracked and blocked.
  assert.equal(limiter.allow("c", 1000), true);
  assert.equal(limiter.allow("b", 1000), false);
  // When both "b" and "c" are live at t=1100, adding "d" evicts oldest ("b").
  assert.equal(limiter.allow("d", 1100), true);
  assert.equal(limiter.allow("b", 1100), true);
  limiter.reset();
  assert.equal(limiter.allow("c", 1100), true);
});
