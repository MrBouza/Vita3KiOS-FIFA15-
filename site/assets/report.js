// Report a game. With the reports service set up (config.js), the report is sent right here, with
// screenshots and a bot check; otherwise the form opens a pre-filled GitHub issue instead.

(async () => {
  const { STATUSES, STATUS_CLASS, STATUS_TEXT } = await import("./compat-data.js");
  const { REPORT_ENDPOINT, TURNSTILE_SITEKEY } = await import("./config.js");
  const onSite = Boolean(REPORT_ENDPOINT && TURNSTILE_SITEKEY);

  const $ = (id) => document.getElementById(id);
  const form = $("report");
  const error = $("error");
  const submit = $("submit");
  const REMEMBER = ["device", "ios_version", "hinoki_version", "jit", "name"];
  const MAX_SHOTS = 4;

  STATUSES.forEach((status) => {
    const label = document.createElement("label");
    const input = Object.assign(document.createElement("input"), { type: "radio", name: "status", value: status, required: true });
    const text = document.createElement("span");
    text.append(
      Object.assign(document.createElement("span"), { className: `status ${STATUS_CLASS[status]}`, textContent: status }),
      Object.assign(document.createElement("small"), { textContent: STATUS_TEXT[status] }));
    label.append(input, text);
    $("status-pick").append(label);
  });

  // The system's own title ID example
  const titleId = $("title_id");
  const systemChanged = () => {
    const is3DS = form.system.value === "Nintendo 3DS";
    titleId.placeholder = is3DS ? "00040000001B5000" : "PCSA00011";
    $("title-hint").textContent = is3DS ? "The 16-character ID on the game's page in Hinoki." : "On the game's page in Hinoki.";
  };
  form.querySelectorAll("input[name=system]").forEach((r) => r.addEventListener("change", systemChanged));

  // Pre-filled from a game on the list, or remembered from your last report
  const params = new URLSearchParams(location.search);
  if (params.get("system") === "3ds") form.system.value = "Nintendo 3DS";
  if (params.get("game")) form.game.value = params.get("game");
  if (params.get("title_id")) titleId.value = params.get("title_id");
  systemChanged();
  try {
    const saved = JSON.parse(localStorage.getItem("hinoki.reporter") || "{}");
    REMEMBER.forEach((key) => { if (saved[key] && form[key]) form[key].value = saved[key]; });
  } catch (_) {}
  // Opened from a game's page in Hinoki: this device, iOS, the app's version and the game's settings
  ["hinoki_version", "device", "ios_version", "settings"].forEach((key) => {
    const value = (params.get(key) || "").slice(0, key === "settings" ? 600 : 60);
    if (value && form[key]) form[key].value = value;
  });
  const jit = params.get("jit");
  if (jit && [...form.jit.options].some((o) => o.value === jit)) form.jit.value = jit;
  if (!form.ios_version.value) {
    const match = navigator.userAgent.match(/OS (\d+)_(\d+)(?:_(\d+))? like Mac OS X/);
    if (match) form.ios_version.value = [match[1], match[2], match[3]].filter(Boolean).join(".");
  }

  function missingFields() {
    const missing = [];
    if (!form.game.value.trim()) missing.push("the game");
    if (!form.status.value) missing.push("how far it gets");
    if (!form.device.value.trim()) missing.push("your device");
    if (!form.ios_version.value.trim()) missing.push("your iOS version");
    if (!form.hinoki_version.value.trim()) missing.push("your Hinoki version");
    if (!form.notes.value.trim()) missing.push("how it runs");
    return missing.length ? `Add ${missing.join(", ").replace(/, ([^,]*)$/, " and $1")} first.` : "";
  }

  function remember() {
    try {
      localStorage.setItem("hinoki.reporter", JSON.stringify(Object.fromEntries(REMEMBER.map((k) => [k, form[k] ? form[k].value : ""]))));
    } catch (_) {}
  }

  // ---- Without the reports service: a pre-filled GitHub issue ----
  if (!onSite) {
    $("intro").textContent = "Fill this in and Hinoki opens a GitHub report with everything already written. Add your screenshots there, submit, and your report shows up on the list within a few minutes.";
    $("intro-note").textContent = "You need a free GitHub account to submit. One game per report.";
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      error.textContent = missingFields();
      if (error.textContent) return;
      remember();
      const url = new URL("https://github.com/oledz-i/Hinoki/issues/new");
      const set = (key, value) => { if (value && value.trim()) url.searchParams.set(key, value.trim()); };
      url.searchParams.set("template", "0-compatibility.yml");
      set("title", `[Compat] ${form.game.value.trim()} - ${form.status.value}`);
      ["system", "game", "game_version", "status", "performance", "hinoki_version", "device", "ios_version", "jit", "settings", "notes"]
        .forEach((key) => set(key, form[key].value));
      set("title_id", titleId.value);
      window.open(url.toString(), "_blank", "noopener");
    });
    return;
  }

  // ---- On the site ----
  document.querySelectorAll("[data-onsite]").forEach((el) => { el.hidden = false; });
  submit.textContent = "Send report";
  $("submit-note").textContent = "";

  // Screenshots: made smaller (1600 px at most, JPEG) before sending, with previews
  let shots = [];
  async function shrink(file) {
    const bitmap = await createImageBitmap(file);
    const scale = Math.min(1, 1600 / Math.max(bitmap.width, bitmap.height));
    const canvas = document.createElement("canvas");
    canvas.width = Math.round(bitmap.width * scale);
    canvas.height = Math.round(bitmap.height * scale);
    canvas.getContext("2d").drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    bitmap.close && bitmap.close();
    return new Promise((resolve, reject) => canvas.toBlob((b) => (b ? resolve(b) : reject(new Error("no image"))), "image/jpeg", 0.85));
  }
  function showPreviews() {
    const box = $("previews");
    box.replaceChildren(...shots.map((blob, index) => {
      const url = URL.createObjectURL(blob);
      const img = Object.assign(document.createElement("img"), { src: url, alt: `Screenshot ${index + 1}` });
      img.onload = () => URL.revokeObjectURL(url);
      const remove = Object.assign(document.createElement("button"), { type: "button", className: "button", textContent: "Remove" });
      remove.style.cssText = "margin-top:6px;padding:6px 12px;font-size:.85rem";
      remove.addEventListener("click", () => { shots.splice(index, 1); showPreviews(); });
      const wrap = document.createElement("div");
      wrap.append(img, remove);
      return wrap;
    }));
  }
  $("screenshots").addEventListener("change", async (event) => {
    error.textContent = "";
    const files = [...event.target.files];
    event.target.value = "";
    for (const file of files) {
      if (shots.length >= MAX_SHOTS) { error.textContent = `Up to ${MAX_SHOTS} screenshots.`; break; }
      try { shots.push(await shrink(file)); } catch (_) { error.textContent = `${file.name} isn't a picture Hinoki's site can read.`; }
    }
    showPreviews();
  });

  // Bot check (Cloudflare Turnstile)
  let widget = null;
  await new Promise((resolve) => {
    window.onTurnstileLoad = resolve;
    const script = document.createElement("script");
    script.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?onload=onTurnstileLoad&render=explicit";
    script.async = true;
    script.onerror = resolve;
    document.head.append(script);
  });
  if (window.turnstile) {
    const dark = matchMedia("(prefers-color-scheme: dark)").matches;
    widget = window.turnstile.render("#bot-check", { sitekey: TURNSTILE_SITEKEY, theme: dark ? "dark" : "light" });
  }

  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    error.textContent = missingFields();
    if (error.textContent) return;
    const token = window.turnstile && widget !== null ? window.turnstile.getResponse(widget) : "";
    if (!token) { error.textContent = "Confirm you're not a bot first (the check above the button)."; return; }
    remember();

    const data = new FormData();
    ["system", "game", "game_version", "status", "performance", "hinoki_version", "device", "ios_version", "jit", "settings", "notes", "name"]
      .forEach((key) => data.append(key, form[key].value.trim()));
    data.append("title_id", titleId.value.trim());
    data.append("cf-turnstile-response", token);
    shots.forEach((blob, i) => data.append("screenshots", blob, `screenshot-${i + 1}.jpg`));

    submit.disabled = true;
    submit.textContent = "Sending…";
    try {
      const response = await fetch(`${REPORT_ENDPOINT.replace(/\/$/, "")}/report`, { method: "POST", body: data });
      const result = await response.json().catch(() => ({}));
      if (!response.ok || !result.ok) throw new Error(result.error || "The report couldn't be sent. Try again in a minute.");
      form.hidden = true;
      $("sent").hidden = false;
      if (result.url) {
        const link = Object.assign(document.createElement("a"), { href: result.url, textContent: `report #${result.issue}` });
        $("sent-link").append("You can also follow your ", link, " on GitHub.");
      }
      $("sent").focus();
      scrollTo({ top: 0 });
    } catch (problem) {
      error.textContent = problem.message || "The report couldn't be sent. Check your connection and try again.";
      if (window.turnstile && widget !== null) window.turnstile.reset(widget);
    } finally {
      submit.disabled = false;
      submit.textContent = "Send report";
    }
  });
})();
