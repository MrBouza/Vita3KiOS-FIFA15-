// Compatibility list: search, filters, and each game's reports in a dialog.
// Everything players wrote is shown as text; only images from GitHub's upload hosts are shown.

(async () => {
  const { loadCompat, STATUSES, STATUS_CLASS, STATUS_TEXT, SYSTEM_NAME } = await import("./compat-data.js");
  const $ = (id) => document.getElementById(id);
  const el = (tag, props = {}, ...children) => {
    const node = Object.assign(document.createElement(tag), props);
    children.forEach((c) => c != null && node.append(c));
    return node;
  };
  const statusPill = (status) => el("span", { className: `status ${STATUS_CLASS[status] || "st-broken"}`, textContent: status });
  const safeImage = (url) => /^https:\/\/(github\.com\/user-attachments\/|user-images\.githubusercontent\.com\/|private-user-images\.githubusercontent\.com\/|hinoki-reports\.[a-z0-9-]+\.workers\.dev\/img\/)/.test(url);
  const dateText = (iso) => (iso ? new Date(iso).toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" }) : "");

  // What each status means
  STATUSES.forEach((status) => {
    $("status-list").append(el("div", {}, statusPill(status), el("p", { textContent: STATUS_TEXT[status] })));
    $("status").append(el("option", { value: status, textContent: status }));
  });

  let data;
  try {
    data = await loadCompat();
  } catch (error) {
    $("count").textContent = "The list couldn't load. Check your connection and reload the page.";
    return;
  }
  const games = data.games;
  if (data.generated) $("generated").textContent = `Updated ${dateText(data.generated)}.`;
  if (!games.length) {
    $("empty").hidden = false;
    document.querySelector(".toolbar").hidden = true;
    return;
  }

  // Summary bar
  const counts = Object.fromEntries(STATUSES.map((s) => [s, 0]));
  games.forEach((g) => { counts[g.status] = (counts[g.status] || 0) + 1; });
  $("meter").setAttribute("aria-label", STATUSES.filter((s) => counts[s]).map((s) => `${counts[s]} ${s}`).join(", "));
  STATUSES.forEach((status) => {
    if (!counts[status]) return;
    $("meter").append(el("span", { className: STATUS_CLASS[status], style: `flex:${counts[status]}` }));
    const item = el("li", {}, statusPill(status), el("b", { textContent: ` ${counts[status]}` }));
    $("legend").append(item);
  });
  $("summary").hidden = false;

  // Filters, kept in the address so a search can be shared
  const params = new URLSearchParams(location.search);
  $("q").value = params.get("q") || "";
  $("system").value = params.get("system") || "";
  $("status").value = params.get("status") || "";
  $("sort").value = params.get("sort") || "name";

  const rank = Object.fromEntries(STATUSES.map((s, i) => [s, i]));
  function render() {
    const q = $("q").value.trim().toLowerCase();
    const system = $("system").value;
    const status = $("status").value;
    const sort = $("sort").value;
    let shown = games.filter((g) =>
      (!system || g.system === system) &&
      (!status || g.status === status) &&
      (!q || g.title.toLowerCase().includes(q) || (g.titleId || "").toLowerCase().includes(q)));
    if (sort === "updated") shown = [...shown].sort((a, b) => (b.updated || "").localeCompare(a.updated || ""));
    if (sort === "best") shown = [...shown].sort((a, b) => rank[a.status] - rank[b.status] || a.title.localeCompare(b.title));

    const list = $("games");
    list.replaceChildren(...shown.map((game) => {
      const button = el("button", { className: "game-row", type: "button" },
        el("span", { className: "name" }, game.title, el("small", { textContent: game.titleId || "" })),
        el("span", { className: "sys", textContent: SYSTEM_NAME[game.system] }),
        el("span", { className: "count", textContent: `${game.reports.length} report${game.reports.length === 1 ? "" : "s"}` }),
        statusPill(game.status));
      button.addEventListener("click", () => open(game));
      return el("li", {}, button);
    }));
    $("nomatch").hidden = shown.length > 0;
    $("count").textContent = `${shown.length} of ${games.length} game${games.length === 1 ? "" : "s"}`;

    const next = new URLSearchParams();
    if (q) next.set("q", $("q").value.trim());
    if (system) next.set("system", system);
    if (status) next.set("status", status);
    if (sort !== "name") next.set("sort", sort);
    history.replaceState(null, "", `${location.pathname}${next.toString() ? `?${next}` : ""}${location.hash}`);
  }

  ["q", "system", "status", "sort"].forEach((id) => $(id).addEventListener("input", render));
  render();

  // A game's reports
  const dialog = $("game");
  $("close").addEventListener("click", () => dialog.close());
  dialog.addEventListener("click", (event) => { if (event.target === dialog) dialog.close(); });

  function field(label, value) {
    return value ? [el("dt", { textContent: label }), el("dd", { textContent: value })] : [];
  }

  function open(game) {
    $("game-title").textContent = game.title;
    $("game-meta").textContent = [SYSTEM_NAME[game.system], game.titleId].filter(Boolean).join(", ");
    const body = $("game-body");
    body.replaceChildren(...game.reports.map((r) => {
      const dl = el("dl");
      dl.append(...field("Device", r.device), ...field("iOS", r.ios), ...field("Hinoki", r.hinokiVersion),
        ...field("Speed", r.speed), ...field("JIT", r.jit), ...field("Game version", r.gameVersion));
      const block = el("article", { className: "report" },
        el("div", { className: "actions", style: "margin:0" }, statusPill(r.status),
          el("span", { className: "muted small", textContent: `${r.author ? `${r.author}, ` : ""}${dateText(r.created)}` })),
        dl);
      if (r.settings) block.append(el("p", { className: "small" }, el("b", { textContent: "Settings: " }), r.settings));
      const code = Object.entries(r.settingsCode || {});
      if (code.length) {
        block.append(el("p", { className: "small" }, el("b", { textContent: "Hinoki settings: " }),
          code.map(([k, v]) => `${k.replace(/[-_]/g, " ")} ${v === "true" ? "on" : v === "false" ? "off" : v}`).join(", ")));
      }
      if (r.notes) block.append(el("p", { className: "text", textContent: r.notes }));
      const images = (r.images || []).filter(safeImage);
      if (images.length) {
        block.append(el("div", { className: "shots" }, ...images.map((src) =>
          el("a", { href: src, target: "_blank", rel: "noopener" },
            el("img", { src, alt: `Screenshot from report ${r.issue}`, loading: "lazy", referrerPolicy: "no-referrer" })))));
      }
      block.append(el("p", { className: "small", style: "margin-top:10px" },
        el("a", { href: r.url, textContent: "See this report on GitHub" })));
      return block;
    }));
    body.append(el("p", { className: "small muted" }, "Tried it yourself? ",
      el("a", { href: `report.html?system=${game.system}&game=${encodeURIComponent(game.title)}&title_id=${encodeURIComponent(game.titleId || "")}`, textContent: "Add your report" }), "."));
    dialog.showModal();
    body.scrollTop = 0;
  }
})();
