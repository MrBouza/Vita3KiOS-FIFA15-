// Report a game: the form becomes a pre-filled GitHub issue (the compatibility issue form)

(async () => {
  const { STATUSES, STATUS_CLASS, STATUS_TEXT } = await import("./compat-data.js");
  const form = document.getElementById("report");
  const pick = document.getElementById("status-pick");
  const error = document.getElementById("error");
  const REMEMBER = ["device", "ios_version", "hinoki_version", "jit"];

  STATUSES.forEach((status, index) => {
    const label = document.createElement("label");
    const input = Object.assign(document.createElement("input"), { type: "radio", name: "status", value: status, required: true });
    const text = document.createElement("span");
    const pill = Object.assign(document.createElement("span"), { className: `status ${STATUS_CLASS[status]}`, textContent: status });
    const small = Object.assign(document.createElement("small"), { textContent: STATUS_TEXT[status] });
    text.append(pill, small);
    label.append(input, text);
    pick.append(label);
  });

  // The system's own title ID example
  const hint = document.getElementById("title-hint");
  const titleId = document.getElementById("title_id");
  const systemChanged = () => {
    const is3DS = form.system.value === "Nintendo 3DS";
    titleId.placeholder = is3DS ? "00040000001B5000" : "PCSA00011";
    hint.textContent = is3DS ? "The 16-character ID on the game's page in Hinoki." : "On the game's page in Hinoki.";
  };
  form.querySelectorAll("input[name=system]").forEach((r) => r.addEventListener("change", systemChanged));

  // Pre-filled from a game's page on the list, or remembered from your last report
  const params = new URLSearchParams(location.search);
  if (params.get("system") === "3ds") form.system.value = "Nintendo 3DS";
  if (params.get("game")) form.game.value = params.get("game");
  if (params.get("title_id")) titleId.value = params.get("title_id");
  systemChanged();
  try {
    const saved = JSON.parse(localStorage.getItem("hinoki.reporter") || "{}");
    REMEMBER.forEach((key) => { if (saved[key] && form[key]) form[key].value = saved[key]; });
  } catch (_) {}
  if (!form.ios_version.value) {
    const match = navigator.userAgent.match(/OS (\d+)_(\d+)(?:_(\d+))? like Mac OS X/);
    if (match) form.ios_version.value = [match[1], match[2], match[3]].filter(Boolean).join(".");
  }

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    error.textContent = "";
    const missing = [];
    if (!form.game.value.trim()) missing.push("the game");
    if (!form.status.value) missing.push("how far it gets");
    if (!form.device.value.trim()) missing.push("your device");
    if (!form.ios_version.value.trim()) missing.push("your iOS version");
    if (!form.hinoki_version.value.trim()) missing.push("your Hinoki version");
    if (!form.notes.value.trim()) missing.push("how it runs");
    if (missing.length) {
      error.textContent = `Add ${missing.join(", ").replace(/, ([^,]*)$/, " and $1")} first.`;
      return;
    }

    try {
      const saved = Object.fromEntries(REMEMBER.map((key) => [key, form[key].value]));
      localStorage.setItem("hinoki.reporter", JSON.stringify(saved));
    } catch (_) {}

    const url = new URL("https://github.com/oledz-i/Hinoki/issues/new");
    const set = (key, value) => { if (value && value.trim()) url.searchParams.set(key, value.trim()); };
    url.searchParams.set("template", "0-compatibility.yml");
    set("title", `[Compat] ${form.game.value.trim()} - ${form.status.value}`);
    set("system", form.system.value);
    set("game", form.game.value);
    set("title_id", titleId.value);
    set("game_version", form.game_version.value);
    set("status", form.status.value);
    set("performance", form.performance.value);
    set("hinoki_version", form.hinoki_version.value);
    set("device", form.device.value);
    set("ios_version", form.ios_version.value);
    set("jit", form.jit.value);
    set("settings", form.settings.value);
    set("notes", form.notes.value);
    window.open(url.toString(), "_blank", "noopener");
  });
})();
