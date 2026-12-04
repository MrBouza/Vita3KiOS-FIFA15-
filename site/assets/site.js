// Hinoki website: menu, the latest release, tabs and copy buttons (every page)

const REPO = "oledz-i/Hinoki";
const RELEASES_PAGE = `https://github.com/${REPO}/releases/latest`;

// Menu on small screens
const menuButton = document.querySelector(".menu-button");
const nav = document.getElementById("nav");
if (menuButton && nav) {
  menuButton.addEventListener("click", () => {
    const open = nav.classList.toggle("open");
    menuButton.setAttribute("aria-expanded", String(open));
  });
}

// The latest release: version, date and a direct link to the IPA
async function latestRelease() {
  const cacheKey = "hinoki.latestRelease";
  try {
    const cached = JSON.parse(sessionStorage.getItem(cacheKey) || "null");
    if (cached && Date.now() - cached.at < 10 * 60 * 1000) return cached.release;
  } catch (_) {}
  const response = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, { headers: { Accept: "application/vnd.github+json" } });
  if (!response.ok) throw new Error(`GitHub answered ${response.status}`);
  const data = await response.json();
  const ipa = (data.assets || []).find((asset) => asset.name.endsWith(".ipa"));
  const release = {
    version: (data.tag_name || "").replace(/^v/, ""),
    date: data.published_at,
    page: data.html_url || RELEASES_PAGE,
    ipa: ipa ? ipa.browser_download_url : null,
    size: ipa ? ipa.size : 0,
    body: data.body || "",
  };
  try { sessionStorage.setItem(cacheKey, JSON.stringify({ at: Date.now(), release })); } catch (_) {}
  return release;
}

function formatDate(iso) {
  if (!iso) return "";
  return new Date(iso).toLocaleDateString(undefined, { year: "numeric", month: "long", day: "numeric" });
}

const releaseTargets = document.querySelectorAll("[data-release]");
if (releaseTargets.length) {
  latestRelease().then((release) => {
    releaseTargets.forEach((el) => {
      switch (el.dataset.release) {
        case "version": el.textContent = release.version; break;
        case "date": el.textContent = formatDate(release.date); break;
        case "ipa":
          if (release.ipa) el.href = release.ipa;
          break;
        case "line":
          el.textContent = `Version ${release.version}, released ${formatDate(release.date)}`;
          break;
      }
    });
  }).catch(() => {
    // offline or rate-limited: the links already point at the releases page
  });
}

// Tabs (install methods, JIT by iOS version)
document.querySelectorAll("[role=tablist]").forEach((list) => {
  const tabs = [...list.querySelectorAll("[role=tab]")];
  const select = (tab, focus) => {
    tabs.forEach((t) => {
      const on = t === tab;
      t.setAttribute("aria-selected", String(on));
      t.tabIndex = on ? 0 : -1;
      document.getElementById(t.getAttribute("aria-controls")).hidden = !on;
    });
    if (focus) tab.focus();
  };
  tabs.forEach((tab, index) => {
    tab.addEventListener("click", () => select(tab));
    tab.addEventListener("keydown", (event) => {
      const move = { ArrowRight: 1, ArrowLeft: -1 }[event.key];
      if (move) select(tabs[(index + move + tabs.length) % tabs.length], true);
    });
  });
  // a link straight to one of them (#sidestore)
  const wanted = tabs.find((t) => `#${t.getAttribute("aria-controls")}` === location.hash);
  if (wanted) select(wanted);
});

// Copy buttons
document.querySelectorAll("[data-copy]").forEach((button) => {
  button.addEventListener("click", async () => {
    const text = document.getElementById(button.dataset.copy).textContent.trim();
    try {
      await navigator.clipboard.writeText(text);
      const label = button.textContent;
      button.textContent = "Copied";
      setTimeout(() => { button.textContent = label; }, 1600);
    } catch (_) {
      const range = document.createRange();
      range.selectNodeContents(document.getElementById(button.dataset.copy));
      const selection = getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
    }
  });
});
