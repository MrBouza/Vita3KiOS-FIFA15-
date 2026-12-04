// Hinoki reports: the website's "Report a game" form, sent on the site itself.
//
// POST /report   a report from the form (multipart): checked by Cloudflare Turnstile, screenshots
//                kept in KV, then filed as a "compatibility" issue on GitHub in the same layout as
//                the issue form, so the website's list picks it up like any other report
// GET  /img/<id> a screenshot from a report
//
// Secrets: REPORT_GITHUB_TOKEN (issues: read and write on the repository), TURNSTILE_SECRET
// Vars:    REPO, ALLOWED_ORIGINS (comma-separated)
// KV:      MEDIA

const SYSTEMS = ["PS Vita", "Nintendo 3DS"];
const STATUSES = ["Playable", "Ingame+", "Ingame-", "Menu", "Intro", "Boots", "Crashes", "Broken"];
const SPEEDS = ["Full speed", "Mostly full speed", "Slow but playable", "Very slow", "Doesn't get far enough to tell"];
const JITS = ["StikDebug", "Built-in JIT", "SideStore", "AltStore (AltJIT)", "TrollStore", "LiveContainer", "Other", "No JIT"];
const MAX_IMAGES = 4;
const MAX_IMAGE_BYTES = 4 * 1024 * 1024;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const cors = corsHeaders(request, env);
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });

    if (request.method === "GET" && url.pathname.startsWith("/img/")) return image(url.pathname.slice(5), env);
    if (request.method === "GET" && url.pathname === "/") return new Response("Hinoki reports\n", { headers: { "Content-Type": "text/plain" } });
    if (request.method === "POST" && url.pathname === "/report") {
      try {
        return json(await report(request, env), 200, cors);
      } catch (error) {
        const status = error instanceof Problem ? error.status : 500;
        const message = error instanceof Problem ? error.message : "The report couldn't be sent. Try again in a minute.";
        if (!(error instanceof Problem)) console.log("report failed", error && error.stack);
        return json({ ok: false, error: message }, status, cors);
      }
    }
    return new Response("Not found\n", { status: 404 });
  },
};

class Problem extends Error {
  constructor(message, status = 400) {
    super(message);
    this.status = status;
  }
}

function corsHeaders(request, env) {
  const allowed = (env.ALLOWED_ORIGINS || "https://oledz-i.github.io").split(",").map((s) => s.trim());
  const origin = request.headers.get("Origin") || "";
  return {
    "Access-Control-Allow-Origin": allowed.includes(origin) ? origin : allowed[0],
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Access-Control-Max-Age": "86400",
    Vary: "Origin",
  };
}

function json(body, status, headers) {
  return new Response(JSON.stringify(body), { status, headers: { ...headers, "Content-Type": "application/json" } });
}

async function image(id, env) {
  if (!/^[a-f0-9-]{36}\.(jpg|png|webp)$/.test(id)) return new Response("Not found\n", { status: 404 });
  const { value, metadata } = await env.MEDIA.getWithMetadata(id, { type: "arrayBuffer" });
  if (!value) return new Response("Not found\n", { status: 404 });
  return new Response(value, {
    headers: {
      "Content-Type": (metadata && metadata.type) || "image/jpeg",
      "Cache-Control": "public, max-age=31536000, immutable",
      "Access-Control-Allow-Origin": "*",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

// Plain text from the form: no control characters, a length limit
function text(form, name, { max = 200, required = false, label = name } = {}) {
  const raw = form.get(name);
  const value = (typeof raw === "string" ? raw : "").replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g, "").trim();
  if (required && !value) throw new Problem(`Add ${label}.`);
  if (value.length > max) throw new Problem(`${label[0].toUpperCase()}${label.slice(1)} is too long (${max} characters at most).`);
  return value;
}

function oneOf(form, name, options, { required = false, label = name } = {}) {
  const value = text(form, name, { max: 60 });
  if (!value && !required) return "";
  if (!options.includes(value)) throw new Problem(`Choose ${label}.`);
  return value;
}

// User text inside the issue: no @mentions (they'd notify people), no headings that would break
// the layout the website reads
function safe(value) {
  return value.replace(/@/g, "@​").replace(/^(\s*)#/gm, "$1\\#");
}

function imageType(bytes) {
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return ["jpg", "image/jpeg"];
  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return ["png", "image/png"];
  if (bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
      bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) return ["webp", "image/webp"];
  return null;
}

async function turnstile(form, request, env) {
  const token = form.get("cf-turnstile-response");
  if (!token) throw new Problem("Confirm you're not a bot first.");
  const body = new FormData();
  body.append("secret", env.TURNSTILE_SECRET);
  body.append("response", token);
  const ip = request.headers.get("CF-Connecting-IP");
  if (ip) body.append("remoteip", ip);
  const result = await (await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", { method: "POST", body })).json();
  if (!result.success) throw new Problem("The bot check didn't go through. Reload the page and try again.", 403);
}

async function report(request, env) {
  const type = request.headers.get("Content-Type") || "";
  if (!type.startsWith("multipart/form-data")) throw new Problem("Send the report from the website's form.");
  const length = Number(request.headers.get("Content-Length") || 0);
  if (length > MAX_IMAGES * MAX_IMAGE_BYTES + 200 * 1024) throw new Problem("The screenshots are too big. Pick fewer or smaller ones.", 413);
  const form = await request.formData();
  await turnstile(form, request, env);

  const r = {
    system: oneOf(form, "system", SYSTEMS, { required: true, label: "the system" }),
    game: text(form, "game", { max: 120, required: true, label: "the game" }),
    titleId: text(form, "title_id", { max: 20, label: "the title ID" }),
    gameVersion: text(form, "game_version", { max: 60, label: "the game version" }),
    status: oneOf(form, "status", STATUSES, { required: true, label: "how far it gets" }),
    speed: oneOf(form, "performance", SPEEDS, { label: "the speed" }),
    hinokiVersion: text(form, "hinoki_version", { max: 24, required: true, label: "your Hinoki version" }),
    device: text(form, "device", { max: 60, required: true, label: "your device" }),
    ios: text(form, "ios_version", { max: 24, required: true, label: "your iOS version" }),
    jit: oneOf(form, "jit", JITS, { label: "the JIT" }),
    settings: text(form, "settings", { max: 600, label: "the settings" }),
    notes: text(form, "notes", { max: 4000, required: true, label: "how it runs" }),
    name: text(form, "name", { max: 40, label: "your name" }),
  };

  // Screenshots: checked by their bytes, kept in KV
  const files = form.getAll("screenshots").filter((f) => f && typeof f !== "string" && f.size > 0);
  if (files.length > MAX_IMAGES) throw new Problem(`Up to ${MAX_IMAGES} screenshots, please.`);
  const base = new URL(request.url).origin;
  // (all checked before any is kept)
  const checked = [];
  for (const file of files) {
    if (file.size > MAX_IMAGE_BYTES) throw new Problem("A screenshot is too big (4 MB at most).", 413);
    const bytes = new Uint8Array(await file.arrayBuffer());
    const kind = imageType(bytes);
    if (!kind) throw new Problem("Screenshots have to be JPEG, PNG or WebP pictures.");
    checked.push([bytes, kind]);
  }
  const images = [];
  for (const [bytes, kind] of checked) {
    const id = `${crypto.randomUUID()}.${kind[0]}`;
    await env.MEDIA.put(id, bytes, { metadata: { type: kind[1] } });
    images.push(`${base}/img/${id}`);
  }

  const section = (label, value) => `### ${label}\n\n${value || "_No response_"}\n\n`;
  const body =
    "<sub>Sent from the Hinoki website.</sub>\n\n" +
    section("System", r.system) +
    section("Game", safe(r.game)) +
    section("Title ID", safe(r.titleId)) +
    section("Game version and region", safe(r.gameVersion)) +
    section("Status", r.status) +
    section("Speed", r.speed) +
    section("Hinoki version", safe(r.hinokiVersion)) +
    section("Device", safe(r.device)) +
    section("iOS version", safe(r.ios)) +
    section("JIT", r.jit) +
    section("Settings that matter", safe(r.settings)) +
    section("How it runs", safe(r.notes)) +
    section("Screenshots", images.map((src, i) => `![Screenshot ${i + 1}](${src})`).join("\n")) +
    section("Reported by", safe(r.name));

  const response = await fetch(`https://api.github.com/repos/${env.REPO}/issues`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${env.REPORT_GITHUB_TOKEN}`,
      Accept: "application/vnd.github+json",
      "User-Agent": "hinoki-reports",
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      title: `[Compat] ${r.game.replace(/@/g, "@​")} - ${r.status}`,
      body,
      labels: ["compatibility"],
    }),
  });
  if (!response.ok) {
    console.log("GitHub answered", response.status, await response.text());
    throw new Problem("The report couldn't be saved just now. Try again in a minute.", 502);
  }
  const issue = await response.json();
  return { ok: true, issue: issue.number, url: issue.html_url };
}
