// Home page: a small summary of the compatibility list
import("./compat-data.js").then(async ({ loadCompat, STATUS_CLASS }) => {
  const data = await loadCompat();
  if (!data.games.length) return;
  const counts = Object.fromEntries(data.statuses.map((s) => [s, 0]));
  data.games.forEach((g) => { counts[g.status] = (counts[g.status] || 0) + 1; });
  const total = data.games.length;
  const meter = document.getElementById("compat-meter");
  const legend = document.getElementById("compat-legend");
  meter.setAttribute("aria-label", data.statuses.filter((s) => counts[s]).map((s) => `${counts[s]} ${s}`).join(", "));
  data.statuses.forEach((status) => {
    if (!counts[status]) return;
    const part = document.createElement("span");
    part.className = STATUS_CLASS[status];
    part.style.flex = String(counts[status]);
    part.style.background = "var(--c)";
    meter.append(part);
    const item = document.createElement("li");
    item.innerHTML = `<span class="status ${STATUS_CLASS[status]}"></span>`;
    item.firstChild.textContent = status;
    const count = document.createElement("b");
    count.textContent = ` ${counts[status]}`;
    item.append(count);
    legend.append(item);
  });
  const all = document.createElement("li");
  all.className = "muted";
  all.textContent = `${total} game${total === 1 ? "" : "s"} reported`;
  legend.append(all);
  document.getElementById("compat-summary").hidden = false;
}).catch(() => {});
