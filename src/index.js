// RYU HUB / Demonic Sect key system - Cloudflare Worker
//
// Routes (all JSON):
//   POST /issue        -> if WORKINK_LINK is set: returns that Work.ink link (the key is issued only after
//                         the player completes it). Otherwise: creates a key + unlisted Pastebin paste.
//   GET  /key?token=   -> Work.ink redirect target: validates the token with Work.ink, shows a single-use key
//   POST /verify       -> { key, userId } consumes the key if valid and the UserId is not blocked
//                         permanent keys (KV "perm:RYU-...", value "unbound") are never consumed
//   GET  /admin/list   -> list UserId statuses            (Authorization: Bearer <ADMIN_KEY>)
//   POST /admin/set    -> { userId, status, note? }       (Authorization: Bearer <ADMIN_KEY>)
//   POST /admin/issue-weekly-key -> create reusable 7-day key (Authorization: Bearer <ADMIN_KEY>)
//                         status: "active" | "blocked" | "remove"
// Everything else is served from ./public (the dashboard).
//
// Required bindings (see wrangler.jsonc / README steps):
//   KV namespace   RYU_KEYS
//   Secret         ADMIN_KEY
//   Secret         PASTEBIN_API_DEV_KEY    (only used when WORKINK_LINK is not set)
//   Secret         WORKINK_LINK            (optional) e.g. https://work.ink/1234/ryu-hub
//   Secret         WORKINK_LINK_ID         (optional but recommended) numeric id of that link
const KEY_TTL_SECONDS = 24 * 60 * 60; // existing temporary key redemption window and access duration
const WEEK_TTL_SECONDS = 7 * 24 * 60 * 60; // reusable weekly key lifetime and per-account access duration
const ISSUE_COOLDOWN_SECONDS = 60;    // one /issue per IP per minute (KV minimum TTL is 60)
const VERIFY_RETRY_SECONDS = 120;
const KEY_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"; // 32 chars, no 0/O/1/I
const KEY_REGEX = /^RYU-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}$/;
const USERID_REGEX = /^[0-9]{1,15}$/;
const WORKINK_LINK_REGEX = /^https:\/\/work\.ink\/[A-Za-z0-9\/_-]+$/;
const TOKEN_REGEX = /^[0-9a-fA-F-]{36}$/; // Work.ink tokens are UUID v4
const LINKVERTISE_LINK = "https://link-hub.net/9680800/Il1YnDcLb8Ep";
const LINKVERTISE_HASH_REGEX = /^[0-9a-fA-F]{64}$/;
function json(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
      ...extraHeaders,
    },
  });
}
function fail(status, error) {
  return json({ success: false, error }, status);
}
async function readJson(request) {
  try {
    const text = await request.text();
    if (text.length > 4096) return null;
    const value = text.trim() === "" ? {} : JSON.parse(text);
    return value && typeof value === "object" && !Array.isArray(value) ? value : null;
  } catch {
    return null;
  }
}
function generateKey() {
  const bytes = new Uint8Array(12);
  crypto.getRandomValues(bytes);
  const chars = Array.from(bytes, (b) => KEY_ALPHABET[b % KEY_ALPHABET.length]);
  return `RYU-${chars.slice(0, 4).join("")}-${chars.slice(4, 8).join("")}-${chars.slice(8, 12).join("")}`;
}
// Constant-time string comparison (hashes first so length is not leaked).
async function safeEqual(a, b) {
  const enc = new TextEncoder();
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(String(a))),
    crypto.subtle.digest("SHA-256", enc.encode(String(b))),
  ]);
  const x = new Uint8Array(ha);
  const y = new Uint8Array(hb);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}
async function isAdmin(request, env) {
  if (!env.ADMIN_KEY) return false; // fail closed if the secret is not configured
  const header = request.headers.get("Authorization") || "";
  const match = header.match(/^Bearer\s+(.+)$/i);
  if (!match) return false;
  return safeEqual(match[1].trim(), env.ADMIN_KEY);
}
// ---------------------------------------------------------------- /issue
async function handleIssue(request, env) {
  const data = await readJson(request);
  if (!data) return fail(400, "Invalid request.");
  const provider = data.provider === "linkvertise" ? "linkvertise" : "workink";
  if (provider === "linkvertise") {
    if (!env.LINKVERTISE_ANTI_BYPASS_TOKEN || !/^[A-Za-z0-9]{64}$/.test(env.LINKVERTISE_ANTI_BYPASS_TOKEN)) return fail(500, "Linkvertise verification is not configured yet.");
    return json({ success: true, pasteUrl: LINKVERTISE_LINK, provider: "linkvertise" });
  }
  // Work.ink mode: the player must finish the Work.ink checkpoints; /key then issues the key.
  if (env.WORKINK_LINK) {
    if (!WORKINK_LINK_REGEX.test(env.WORKINK_LINK)) return fail(500, "Key server is not configured yet.");
    return json({ success: true, pasteUrl: env.WORKINK_LINK });
  }
  if (!env.RYU_KEYS || !env.PASTEBIN_API_DEV_KEY) {
    return fail(500, "Key server is not configured yet.");
  }
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  const cooldownKey = `rl:${ip}`;
  if (await env.RYU_KEYS.get(cooldownKey)) {
    return fail(429, "Too many requests. Wait a moment and try again.");
  }
  const key = generateKey();
  const body = new URLSearchParams({
    api_dev_key: env.PASTEBIN_API_DEV_KEY,
    api_option: "paste",
    api_paste_code: `Your RYU HUB key:\n\n${key}\n\nPaste it into the key window. It can be redeemed within 24 hours. Access lasts 24 hours after redemption.`,
    api_paste_name: "RYU HUB Key",
    api_paste_private: "1", // unlisted
    api_paste_expire_date: "1D",
  });
  let pasteUrl;
  try {
    const res = await fetch("https://pastebin.com/api/api_post.php", { method: "POST", body });
    pasteUrl = (await res.text()).trim();
  } catch {
    return fail(502, "Could not create your key link. Try again later.");
  }
  // Pastebin returns plain text; errors start with "Bad API request".
  if (!/^https:\/\/pastebin\.com\/[A-Za-z0-9]+$/.test(pasteUrl)) {
    console.log("Pastebin rejected request:", pasteUrl.slice(0, 120));
    return fail(502, "Could not create your key link. Try again later.");
  }
  await Promise.all([
    env.RYU_KEYS.put(`key:${key}`, JSON.stringify({ created: Date.now() }), { expirationTtl: KEY_TTL_SECONDS }),
    env.RYU_KEYS.put(cooldownKey, "1", { expirationTtl: ISSUE_COOLDOWN_SECONDS }),
  ]);
  return json({ success: true, pasteUrl });
}
// ---------------------------------------------------------------- /key (Work.ink landing page)
function escapeHtml(text) {
  return String(text).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}
function keyPage(status, title, body, extra = "") {
  const html = `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><meta name="robots" content="noindex">
<title>RYU HUB Key</title>
<style>
  body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0e0b14;color:#ece6f5;font:16px/1.5 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;color-scheme:dark}
  .box{max-width:460px;width:100%;margin:16px;padding:24px;background:#17121f;border:1px solid #2c2340;border-radius:14px;text-align:center}
  h1{font-size:20px;margin:0 0 8px}p{color:#9a8fb0;margin:8px 0}
  .key{font:700 22px ui-monospace,Menlo,Consolas,monospace;letter-spacing:1px;background:#0e0b14;border:1px solid #2c2340;border-radius:10px;padding:14px;margin:16px 0;user-select:all;word-break:break-all}
  button{padding:10px 16px;border:0;border-radius:8px;background:#8b5cf6;color:#fff;font:inherit;font-weight:600;cursor:pointer}
  small{display:block;margin-top:16px;color:#6b6180}
</style></head><body><div class="box"><h1>${escapeHtml(title)}</h1>${body}${extra}</div></body></html>`;
  return new Response(html, {
    status,
    headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "X-Robots-Tag": "noindex" },
  });
}
async function handleKeyPage(request, env) {
  const bad = (msg) => keyPage(400, "Key link problem", `<p>${escapeHtml(msg)}</p>`);
  if (!env.RYU_KEYS || !env.WORKINK_LINK) return keyPage(500, "Not configured", "<p>The key server is not configured yet.</p>");
  const token = (new URL(request.url).searchParams.get("token") || "").trim();
  if (!TOKEN_REGEX.test(token)) return bad("Missing or invalid token. Go back to RYU HUB and press Get Key again.");
  const copyUi = (key) => `<p>Copy this key and paste it into RYU HUB.</p><div class="key" id="k">${escapeHtml(key)}</div>
<button type="button" id="c">Copy key</button><p>Redeem within 24 hours. Access lasts 24 hours after redemption.</p>
<script>document.getElementById("c").addEventListener("click",function(){var t=document.getElementById("k").textContent;
if(navigator.clipboard){navigator.clipboard.writeText(t).then(function(){document.getElementById("c").textContent="Copied!"},function(){})}});</script>`;
  // Refreshing the page shows the same key instead of burning a new Work.ink token.
  const existing = await env.RYU_KEYS.get(`wt:${token}`);
  if (existing && KEY_REGEX.test(existing)) return keyPage(200, "Your RYU HUB key", copyUi(existing));
  let result;
  try {
    const res = await fetch(`https://work.ink/_api/v2/token/isValid/${token}?deleteToken=1`);
    result = await res.json();
  } catch {
    return keyPage(502, "Key link problem", "<p>Could not reach the verification service. Try again in a moment.</p>");
  }
  if (!result || result.valid !== true) {
    return bad("This link is invalid or already used. Go back to RYU HUB and press Get Key again.");
  }
  // Work.ink returns details about the link that produced the token (field layout may vary).
  const info = (result.info && typeof result.info === "object") ? result.info : result;
  const linkId = info.linkId !== undefined ? String(info.linkId) : "";
  // Anyone can create their own Work.ink link pointing at this site. Pin tokens to YOUR link.
  if (env.WORKINK_LINK_ID && linkId !== String(env.WORKINK_LINK_ID).trim()) {
    return bad("This token did not come from the official RYU HUB link.");
  }
  const key = generateKey();
  await Promise.all([
    env.RYU_KEYS.put(`key:${key}`, JSON.stringify({ created: Date.now(), via: "workink" }), { expirationTtl: KEY_TTL_SECONDS }),
    env.RYU_KEYS.put(`wt:${token}`, key, { expirationTtl: KEY_TTL_SECONDS }),
  ]);
  // Show the link id so the owner can copy it into WORKINK_LINK_ID (harmless to show).
  const extra = !env.WORKINK_LINK_ID && linkId ? `<small>Link ID: ${escapeHtml(linkId)}</small>` : "";
  return keyPage(200, "Your RYU HUB key", copyUi(key), extra);
}
// ---------------------------------------------------------------- /linkvertise (Linkvertise anti-bypass callback)
async function handleLinkvertise(request, env) {
  const bad = (msg) => keyPage(400, "Linkvertise verification failed", `<p>${escapeHtml(msg)}</p>`);
  if (!env.RYU_KEYS || !env.LINKVERTISE_ANTI_BYPASS_TOKEN) return keyPage(500, "Not configured", "<p>Linkvertise verification is not configured yet.</p>");
  const hash = (new URL(request.url).searchParams.get("hash") || "").trim();
  if (!LINKVERTISE_HASH_REGEX.test(hash)) return bad("Missing or invalid completion hash. Return through the official RYU HUB Linkvertise link.");
  let verification;
  try {
    const verifyUrl = new URL("https://publisher.linkvertise.com/api/v1/anti_bypassing");
    verifyUrl.searchParams.set("token", env.LINKVERTISE_ANTI_BYPASS_TOKEN);
    verifyUrl.searchParams.set("hash", hash);
    const response = await fetch(verifyUrl.toString(), { method: "POST" });
    verification = (await response.text()).trim();
    if (!response.ok) return keyPage(502, "Verification unavailable", "<p>Could not verify your completion. Please try again.</p>");
  } catch {
    return keyPage(502, "Verification unavailable", "<p>Could not reach Linkvertise. Please try again.</p>");
  }
  if (verification.replace(/^["']|["']$/g, "").toUpperCase() !== "TRUE") return bad("Linkvertise did not confirm this completion. Please complete the official link and try again.");
  const key = generateKey();
  await env.RYU_KEYS.put(`key:${key}`, JSON.stringify({ created: Date.now(), via: "linkvertise" }), { expirationTtl: KEY_TTL_SECONDS });
  const copyUi = `<p>Copy this key and paste it into RYU HUB.</p><div class="key" id="k">${escapeHtml(key)}</div>
<button type="button" id="c">Copy key</button><p>Redeem within 24 hours. Access lasts 24 hours after redemption.</p>
<script>document.getElementById("c").addEventListener("click",function(){var t=document.getElementById("k").textContent;
if(navigator.clipboard){navigator.clipboard.writeText(t).then(function(){document.getElementById("c").textContent="Copied!"},function(){})}});</script>`;
  return keyPage(200, "Your RYU HUB key", copyUi);
}
// ---------------------------------------------------------------- /verify

async function handleVerify(request, env) {
  if (!env.RYU_KEYS) return fail(500, "Key server is not configured yet.");

  const data = await readJson(request);
  if (!data) return fail(400, "Invalid request.");

  const key = typeof data.key === "string" ? data.key.trim().toUpperCase() : "";
  const userId = data.userId === undefined || data.userId === null ? "" : String(data.userId).trim();

  if (!USERID_REGEX.test(userId)) return fail(400, "Outdated script. Please get the latest RYU HUB.");

  const userRaw = await env.RYU_KEYS.get(`user:${userId}`);
  if (userRaw) {
    let record = null;
    try { record = JSON.parse(userRaw); } catch { /* ignore corrupt record */ }
    if (record && record.status === "blocked") {
      return fail(403, "This account has been blocked.");
    }
  }

  // An active 24-hour entitlement is tied to the Roblox UserId, not the local key file.
  const accessRaw = await env.RYU_KEYS.get(`access:${userId}`);
  if (accessRaw) {
    try {
      const access = JSON.parse(accessRaw);
      if (access && Number(access.expiresAt) > Date.now()) {
        return json({ success: true, permanent: false, expiresAt: access.expiresAt, existingAccess: true });
      }
    } catch { /* ignore corrupt or outdated access records */ }
  }

  // A blank key is an access-status check only; it cannot redeem a key.
  if (!key) return fail(401, "Enter your key to activate 24-hour access.");
  if (!KEY_REGEX.test(key)) return fail(400, "Wrong format. A key looks like RYU-XXXX-XXXX-XXXX.");

  // Permanent key: reusable, never expires, locks to the first account.
  const owner = await env.RYU_KEYS.get(`perm:${key}`);
  if (owner !== null) {
    const bound = owner.trim();
    if (bound === "unbound") {
      await env.RYU_KEYS.put(`perm:${key}`, userId);
    } else if (bound !== userId) {
      return fail(403, "This key belongs to another account.");
    }
    return json({ success: true, permanent: true });
  }

  // Weekly shared key: redeemable by unlimited distinct Roblox accounts until its 7-day creation expiry.
  // Each account may redeem it once and receives 7 days of access from that redemption.
  const sharedRaw = await env.RYU_KEYS.get(`shared:${key}`);
  if (sharedRaw !== null) {
    let shared;
    try { shared = JSON.parse(sharedRaw); } catch { return fail(401, "Key rejected: invalid or expired."); }
    const now = Date.now();
    if (!shared || shared.type !== "weekly" || !Number.isFinite(Number(shared.expiresAt)) || Number(shared.expiresAt) <= now) {
      await env.RYU_KEYS.delete(`shared:${key}`);
      return fail(401, "Key rejected: invalid or expired.");
    }
    const redemptionKey = `shared-used:${key}:${userId}`;
    if (await env.RYU_KEYS.get(redemptionKey)) {
      return fail(403, "This weekly key has already been redeemed by this account.");
    }
    const expiresAt = now + WEEK_TTL_SECONDS * 1000;
    await Promise.all([
      env.RYU_KEYS.put(redemptionKey, String(now), { expirationTtl: WEEK_TTL_SECONDS }),
      env.RYU_KEYS.put(`access:${userId}`, JSON.stringify({ activatedAt: now, expiresAt, key, type: "weekly" }), { expirationTtl: WEEK_TTL_SECONDS }),
    ]);
    return json({ success: true, permanent: false, expiresAt, weekly: true });
  }

  // Prevent a consumed temporary key from being redeemed by a different account.
  const usedRaw = await env.RYU_KEYS.get(`used:${key}`);
  if (usedRaw) {
    let used = null;
    try { used = JSON.parse(usedRaw); } catch { /* ignore malformed legacy record */ }
    if (used && used.userId !== userId) {
      return fail(403, "This key was already used by another account.");
    }
    if (used && used.userId === userId) {
      // Legacy retry record: grant the new 24-hour entitlement from this successful retry.
      const expiresAt = Date.now() + KEY_TTL_SECONDS * 1000;
      await env.RYU_KEYS.put(`access:${userId}`, JSON.stringify({ activatedAt: Date.now(), expiresAt, key }), { expirationTtl: KEY_TTL_SECONDS });
      return json({ success: true, permanent: false, expiresAt, retry: true });
    }
  }

  const stored = await env.RYU_KEYS.get(`key:${key}`);
  if (!stored) {
    return fail(401, "Key rejected: invalid, expired or already used.");
  }

  // Weekly shared keys remain redeemable by unlimited Roblox accounts until their fixed expiry.
  // Each account receives its own 7-day access period; redeeming never consumes the shared key.
  let storedRecord = null;
  try { storedRecord = JSON.parse(stored); } catch { /* legacy single-use key */ }
  if (storedRecord && storedRecord.weekly === true) {
    const keyExpiresAt = Number(storedRecord.expiresAt);
    if (!Number.isFinite(keyExpiresAt) || keyExpiresAt <= Date.now()) {
      return fail(401, "Key rejected: invalid or expired.");
    }
    const activatedAt = Date.now();
    const expiresAt = activatedAt + 7 * 24 * 60 * 60 * 1000;
    await env.RYU_KEYS.put(`access:${userId}`, JSON.stringify({
      activatedAt, expiresAt, key, weekly: true
    }), { expirationTtl: 7 * 24 * 60 * 60 });
    return json({ success: true, permanent: false, expiresAt, shared: true, keyExpiresAt });
  }

  const now = Date.now();
  const expiresAt = now + KEY_TTL_SECONDS * 1000;
  await Promise.all([
    env.RYU_KEYS.put(`used:${key}`, JSON.stringify({ userId, consumedAt: now }), { expirationTtl: KEY_TTL_SECONDS }),
    env.RYU_KEYS.put(`access:${userId}`, JSON.stringify({ activatedAt: now, expiresAt, key }), { expirationTtl: KEY_TTL_SECONDS }),
    env.RYU_KEYS.delete(`key:${key}`),
  ]);

  return json({ success: true, permanent: false, expiresAt });
}
// ---------------------------------------------------------------- /admin
async function handleAdmin(request, env, pathname) {
  if (!(await isAdmin(request, env))) return fail(401, "Unauthorized.");
  if (!env.RYU_KEYS) return fail(500, "Storage is not configured.");
  if (pathname === "/admin/issue-weekly-key") {
    if (request.method !== "POST") return fail(405, "Method not allowed.");
    const key = generateKey();
    const createdAt = Date.now();
    const expiresAt = createdAt + WEEK_TTL_SECONDS * 1000;
    await env.RYU_KEYS.put(`shared:${key}`, JSON.stringify({ createdAt, expiresAt, type: "weekly" }), { expirationTtl: WEEK_TTL_SECONDS });
    return json({ success: true, key, createdAt, expiresAt, userLimit: null, accessDurationSeconds: WEEK_TTL_SECONDS });
  }
  if (pathname === "/admin/list") {
    if (request.method !== "GET") return fail(405, "Method not allowed.");
    const users = [];
    let cursor;
    do {
      const page = await env.RYU_KEYS.list({ prefix: "user:", cursor });
      for (const k of page.keys) {
        const raw = await env.RYU_KEYS.get(k.name);
        if (!raw) continue;
        try {
          users.push({ userId: k.name.slice(5), ...JSON.parse(raw) });
        } catch { /* skip corrupt */ }
      }
      cursor = page.list_complete ? undefined : page.cursor;
    } while (cursor);
    users.sort((a, b) => (b.updated || 0) - (a.updated || 0));
    return json({ success: true, users });
  }
  if (pathname === "/admin/set") {
    if (request.method !== "POST") return fail(405, "Method not allowed.");
    const data = await readJson(request);
    if (!data) return fail(400, "Invalid request.");
    const userId = data.userId === undefined || data.userId === null ? "" : String(data.userId).trim();
    const status = data.status;
    if (!USERID_REGEX.test(userId)) return fail(400, "userId must be digits only.");
    if (!["active", "blocked", "remove"].includes(status)) {
      return fail(400, 'status must be "active", "blocked" or "remove".');
    }
    if (status === "remove") {
      await env.RYU_KEYS.delete(`user:${userId}`);
      return json({ success: true, userId, status: "removed" });
    }
    const note = typeof data.note === "string" ? data.note.slice(0, 100) : "";
    await env.RYU_KEYS.put(`user:${userId}`, JSON.stringify({ status, note, updated: Date.now() }));
    return json({ success: true, userId, status });
  }
  return fail(404, "Not found.");
}
// ---------------------------------------------------------------- router
export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    try {
      if (pathname === "/issue" || pathname === "/verify") {
        if (request.method !== "POST") return fail(405, "Method not allowed.");
        return pathname === "/issue" ? await handleIssue(request, env) : await handleVerify(request, env);
      }
      if (pathname === "/linkvertise" || pathname === "/linkvertise-v2") {
        if (request.method !== "GET") return fail(405, "Method not allowed.");
        return await handleLinkvertise(request, env);
      }
      if (pathname === "/key") {
        if (request.method !== "GET") return fail(405, "Method not allowed.");
        return await handleKeyPage(request, env);
      }
      if (pathname.startsWith("/admin/")) {
        return await handleAdmin(request, env, pathname);
      }
    } catch (err) {
      console.log("Unhandled error:", err && err.message);
      return fail(500, "Key server error. Try again later.");
    }
     // Dashboard and any other static file
    if (env.ASSETS && typeof env.ASSETS.fetch === "function") {
      return env.ASSETS.fetch(request);
    }

    return fail(404, "Route not found.");
  },
};
