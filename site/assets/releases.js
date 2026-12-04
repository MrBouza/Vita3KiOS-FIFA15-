// Releases page: the newest releases from GitHub, with their notes as simple lists

(async () => {
  const box = document.getElementById("releases");
  const el = (tag, props = {}, ...children) => {
    const node = Object.assign(document.createElement(tag), props);
    children.forEach((c) => c != null && node.append(c));
    return node;
  };

  // Release notes are plain lines and "- " items; links and formatting are shown as text
  function notes(body) {
    const out = el("div", { className: "md" });
    let list = null;
    for (const raw of (body || "").split(/\r?\n/)) {
      const line = raw.trim();
      if (!line) { list = null; continue; }
      if (/^#{1,6}\s/.test(line)) {
        if (/^#+\s*install/i.test(line)) break; // the install part repeats on every release
        out.append(el("h4", { textContent: line.replace(/^#+\s*/, "") }));
        list = null;
      } else if (/^[-*]\s+/.test(line)) {
        if (!list) { list = el("ul"); out.append(list); }
        list.append(el("li", { textContent: line.replace(/^[-*]\s+/, "").replace(/\*\*/g, "") }));
      } else if (/^Build \d+, commit/.test(line)) {
        continue;
      } else {
        if (!/^[-*]/.test(line) && line.length < 40 && !/[.:]$/.test(line)) {
          out.append(el("h4", { textContent: line }));
          list = null;
        } else {
          out.append(el("p", { textContent: line.replace(/\*\*/g, "") }));
          list = null;
        }
      }
    }
    return out;
  }

  try {
    const response = await fetch("https://api.github.com/repos/oledz-i/Hinoki/releases?per_page=12", { headers: { Accept: "application/vnd.github+json" } });
    if (!response.ok) throw new Error(String(response.status));
    const releases = (await response.json()).filter((r) => !r.draft);
    box.replaceChildren(...releases.map((r) => {
      const date = new Date(r.published_at).toLocaleDateString(undefined, { year: "numeric", month: "long", day: "numeric" });
      const ipa = (r.assets || []).find((a) => a.name.endsWith(".ipa"));
      return el("article", { className: "release" },
        el("h3", { textContent: r.name || r.tag_name }),
        el("p", { className: "muted small" }, `${date}${r.prerelease ? ", pre-release" : ""}. `,
          ipa ? el("a", { href: ipa.browser_download_url, textContent: "Download the IPA" }) : null,
          ipa ? ", or " : "",
          el("a", { href: r.html_url, textContent: "see it on GitHub" }), "."),
        notes(r.body));
    }));
  } catch (_) {
    box.replaceChildren(el("p", { className: "muted" }, "GitHub didn't answer just now. ",
      el("a", { href: "https://github.com/oledz-i/Hinoki/releases", textContent: "See the releases on GitHub" }), " instead."));
  }
})();
