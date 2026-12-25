(function (global) {
  "use strict";

  const IGNORED_IFRAMES = [
    "doubleclick", "googlesyndication", "adservice", "adnxs", "taboola", "outbrain",
    "recaptcha", "hcaptcha", "turnstile", "challenges.cloudflare",
    "facebook.com/plugins", "platform.twitter.com/widgets/widget_iframe",
    "analytics", "googletagmanager", "pixel", "beacon", "consent", "cookie", "onetrust"
  ];
  const VIDEO_HOSTS = [
    "youtube.com", "youtube-nocookie.com", "youtu.be",
    "vimeo.com", "player.vimeo.com", "dailymotion.com",
    "loom.com", "wistia.net", "twitch.tv", "streamable.com", "jwplayer.com"
  ];
  const CARD_KEYWORDS = [
    "card", "panel", "tile", "live-post", "live-update", "liveblog",
    "blog-entry", "timeline-item", "update-item", "feature-box", "grid-item"
  ];
  const EXCLUDED_CONTAINERS = [
    "nav", "menu", "footer", "header", "sidebar", "related", "share",
    "social-bar", "newsletter", "subscribe", "cookie", "modal", "popup", "comment", "promo", "ad-"
  ];
  const PRE_STRIP_TOKENS = [
    "related-content", "related-articles", "related-posts", "related-stories",
    "related-updates", "related-issues", "pane-blog-related", "teaser-feed", "sidebar"
  ];
  const PLACEHOLDER_HANDLES = new Set([
    "cantworkitout", "i", "user", "twitter", "x", "status", "web"
  ]);
  const GENERIC_IDS = new Set([
    "canvas", "embed", "wrapper", "container", "widget", "chart", "root", "app", "iframe"
  ]);
  const VIDEO_EXTS = new Set(["mp4", "m4v", "mov", "webm"]);

  function escapeHTML(str) {
    return String(str || "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function resolveURL(raw, baseHref) {
    if (!raw) return null;
    const trimmed = raw.trim();
    if (!trimmed) return null;
    try {
      return new URL(trimmed, baseHref);
    } catch (_) {
      return null;
    }
  }

  function safeHTTPURL(url) {
    if (!url) return null;
    return (url.protocol === "http:" || url.protocol === "https:") ? url : null;
  }

  function pathExt(url) {
    if (!url) return "";
    const seg = url.pathname.split("/").pop() || "";
    const idx = seg.lastIndexOf(".");
    return idx >= 0 ? seg.slice(idx + 1).toLowerCase() : "";
  }

  function isTinyOrHidden(el) {
    const w = parseInt(el.getAttribute("width") || "", 10);
    const h = parseInt(el.getAttribute("height") || "", 10);
    if (!Number.isNaN(w) && w > 0 && w < 90) return true;
    if (!Number.isNaN(h) && h > 0 && h < 60) return true;
    const style = (el.getAttribute("style") || "").toLowerCase();
    return style.includes("display:none") || style.includes("display: none") || style.includes("visibility:hidden");
  }

  function humanizeIdentifier(raw) {
    const cleaned = (raw || "").trim();
    if (cleaned.length < 4 || cleaned.length > 60) return null;
    const lower = cleaned.toLowerCase();
    if (GENERIC_IDS.has(lower) || lower.startsWith("ember") || lower.startsWith("react")) return null;
    const words = cleaned.replace(/[-_]+/g, " ");
    return words.charAt(0).toUpperCase() + words.slice(1);
  }

  function bestLabel(el, fallbackURL, defaultLabel) {
    for (const attr of ["title", "aria-label", "data-title", "alt", "name"]) {
      const val = (el.getAttribute(attr) || "").trim();
      if (val.length >= 3 && val.length <= 140) return val;
    }
    const parent = el.parentElement;
    if (parent) {
      const cap = parent.querySelector("figcaption");
      if (cap) {
        const txt = (cap.textContent || "").trim();
        if (txt.length >= 3) return txt.slice(0, 120);
      }
      for (const attr of ["aria-label", "data-title", "data-component", "id"]) {
        const readable = humanizeIdentifier(parent.getAttribute(attr));
        if (readable) return readable;
      }
    }
    const selfID = humanizeIdentifier(el.id);
    if (selfID) return selfID;
    if (fallbackURL) {
      const last = fallbackURL.pathname.split("/").filter(Boolean).pop() || "";
      if (last.length >= 4 && last.length <= 60 &&
          !["embed", "watch", "index.html", "player"].includes(last.toLowerCase())) {
        return last.replace(/[-_]/g, " ").replace(/\b\w/g, (c) => c.toUpperCase());
      }
    }
    return defaultLabel;
  }

  function replaceWithHTML(doc, el, html) {
    const tpl = doc.createElement("template");
    tpl.innerHTML = html.trim();
    el.replaceWith(tpl.content);
  }

  function makeEmbedCardHTML(kindClass, badge, title, subtitle, href) {
    return `<figure class="tb-embed ${kindClass}">
      <a class="tb-embed-link" href="${escapeHTML(href)}">
        <span class="tb-embed-badge">${escapeHTML(badge)}</span>
        <p class="tb-embed-title">${escapeHTML(title)}</p>
        <span class="tb-embed-sub">${escapeHTML(subtitle)}</span>
      </a>
    </figure>`;
  }

  function normalizeCustomElements(doc) {
    doc.querySelectorAll("d-front-matter, d-appendix, d-hover-box, d-footnote-list, d-citation-list, d-bibliography")
      .forEach((el) => el.remove());
    const map = [["d-article", "article"], ["d-figure", "figure"]];
    for (const [fromTag, toTag] of map) {
      for (const el of Array.from(doc.querySelectorAll(fromTag))) {
        const replacement = doc.createElement(toTag);
        for (const attr of Array.from(el.attributes)) {
          replacement.setAttribute(attr.name, attr.value);
        }
        while (el.firstChild) replacement.appendChild(el.firstChild);
        el.replaceWith(replacement);
      }
    }
  }

  function removeChromeByTokens(doc) {
    const body = doc.body;
    if (!body) return;
    const totalBodyText = Math.max(1, (body.textContent || "").length);
    for (const el of Array.from(body.querySelectorAll("[class]"))) {
      if (!el.isConnected) continue;
      const rawClass = el.getAttribute("class") || "";
      if (!rawClass) continue;
      const tokens = rawClass.toLowerCase().split(/\s+/).filter(Boolean);
      const matched = tokens.some((tok) => {
        if (tok.includes("[") || tok.includes("]") || tok.includes("(") || tok.includes(":")) return false;
        return PRE_STRIP_TOKENS.some((kw) =>
          tok === kw || tok.startsWith(kw + "-") || tok.endsWith("-" + kw) || tok.includes(kw)
        );
      });
      if (!matched) continue;
      if (el.querySelector("main, article, #content, .mdx-content, [itemprop=articleBody]")) continue;
      const ownLen = (el.textContent || "").length;
      if (totalBodyText > 600 && (ownLen / totalBodyText) > 0.45) continue;
      el.remove();
    }
  }

  function extractDirectVideoURL(video, baseHref) {
    const directRaw = (video.getAttribute("src") || "").trim();
    const sources = [];
    for (const srcEl of Array.from(video.querySelectorAll("source[src]"))) {
      const raw = (srcEl.getAttribute("src") || "").trim();
      const url = resolveURL(raw, baseHref);
      if (url) sources.push({ url, type: (srcEl.getAttribute("type") || "").toLowerCase() });
    }
    const mp4 = sources.find((s) => s.type.includes("mp4") || ["mp4", "m4v", "mov"].includes(pathExt(s.url)));
    if (mp4) return mp4.url;
    if (directRaw) {
      const u = resolveURL(directRaw, baseHref);
      if (u && VIDEO_EXTS.has(pathExt(u))) return u;
    }
    const fallback = sources.find((s) => VIDEO_EXTS.has(pathExt(s.url)) || s.type.startsWith("video/"));
    return fallback ? fallback.url : null;
  }

  function replaceMediaAndInteractive(doc, baseHref, preserveDirectVideos) {
    for (const iframe of Array.from(doc.querySelectorAll("iframe"))) {
      const rawSrc = (iframe.getAttribute("src") || "").trim();
      const resolved = resolveURL(rawSrc, baseHref);
      const lowerSrc = (resolved ? resolved.href : rawSrc).toLowerCase();
      if (isTinyOrHidden(iframe) || IGNORED_IFRAMES.some((s) => lowerSrc.includes(s))) {
        iframe.remove();
        continue;
      }
      const host = resolved ? resolved.hostname.toLowerCase() : "";
      const isVideo = VIDEO_HOSTS.some((h) => host.includes(h));
      const title = bestLabel(iframe, resolved, isVideo ? "Embedded Video" : "Interactive Content");
      let targetHref = safeHTTPURL(resolved) ? resolved.href : baseHref;
      if (resolved && (host.includes("youtube.com") || host.includes("youtube-nocookie.com")) && resolved.pathname.startsWith("/embed/")) {
        const vid = resolved.pathname.split("/").filter(Boolean).pop();
        if (vid) targetHref = `https://www.youtube.com/watch?v=${vid}`;
      }
      if (isVideo) {
        const provider = host.includes("youtu") ? "YOUTUBE" : host.includes("vimeo") ? "VIMEO"
          : host.includes("loom") ? "LOOM" : host.includes("twitch") ? "TWITCH" : "MEDIA";
        replaceWithHTML(doc, iframe, makeEmbedCardHTML(
          "tb-embed-video", `▶ VIDEO · ${provider}`, title, "Tap to watch online when connected", targetHref
        ));
      } else {
        const suffix = host ? ` · ${host.replace(/^www\./, "").toUpperCase()}` : "";
        replaceWithHTML(doc, iframe, makeEmbedCardHTML(
          "tb-embed-interactive", `✦ INTERACTIVE${suffix}`, title, "Interactive media unavailable offline · Open online", targetHref
        ));
      }
    }

    for (const video of Array.from(doc.querySelectorAll("video"))) {
      if (isTinyOrHidden(video)) { video.remove(); continue; }
      const directURL = extractDirectVideoURL(video, baseHref);
      const directSrc = video.getAttribute("src") || "";
      const sourceEl = video.querySelector("source[src]");
      const sourceSrc = sourceEl ? (sourceEl.getAttribute("src") || "") : "";
      const candidate = directURL || resolveURL(directSrc || sourceSrc, baseHref);
      const resolved = safeHTTPURL(candidate) || new URL(baseHref);
      const title = bestLabel(video, resolved, "Embedded Video");
      const safeDirect = safeHTTPURL(directURL);
      if (preserveDirectVideos && safeDirect) {
        const rawPoster = (video.getAttribute("poster") || "").trim();
        const posterURL = safeHTTPURL(resolveURL(rawPoster, baseHref));
        const poster = posterURL ? posterURL.href : "";
        const slotHTML = `<figure class="tb-embed tb-embed-video tb-video-slot">
          <a class="tb-embed-link" href="${escapeHTML(safeDirect.href)}" title="${escapeHTML(poster)}">
            <span class="tb-embed-badge">▶ VIDEO</span><p class="tb-embed-title">${escapeHTML(title)}</p>
            <span class="tb-embed-sub">Tap to watch online when connected</span>
          </a>
        </figure>`;
        replaceWithHTML(doc, video, slotHTML);
      } else {
        replaceWithHTML(doc, video, makeEmbedCardHTML(
          "tb-embed-video", "▶ VIDEO", title, "Tap to watch online when connected", resolved.href
        ));
      }
    }

    for (const canvas of Array.from(doc.querySelectorAll("canvas"))) {
      if (isTinyOrHidden(canvas)) { canvas.remove(); continue; }
      const label = bestLabel(canvas, null, "");
      if (!label) { canvas.remove(); continue; }
      replaceWithHTML(doc, canvas, makeEmbedCardHTML(
        "tb-embed-interactive", "✦ INTERACTIVE VISUALIZATION", label, "Interactive canvas unavailable offline · Open online", baseHref
      ));
    }
  }

  function preserveTableIcons(doc) {
    for (const cell of Array.from(doc.querySelectorAll("td, th"))) {
      if ((cell.textContent || "").trim()) continue;
      const svg = cell.querySelector("svg");
      if (!svg) continue;
      const titleEl = svg.querySelector("title");
      const raw = [
        svg.getAttribute("class") || "",
        svg.getAttribute("aria-label") || "",
        titleEl ? (titleEl.textContent || "") : "",
        cell.getAttribute("aria-label") || ""
      ].join(" ").toLowerCase();
      if (raw.includes("check") || raw.includes("tick") || raw.includes("yes") || raw.includes("included")) {
        svg.replaceWith(doc.createTextNode("✓"));
      } else if (raw.includes("cross") || raw.includes("close") || raw.includes("minus") || raw.includes("x-mark")) {
        svg.replaceWith(doc.createTextNode("—"));
      }
    }
  }

  function parseHandleAndStatus(rawURL) {
    try {
      const u = new URL((rawURL || "").trim());
      const host = u.hostname.toLowerCase();
      if (!host.includes("twitter.com") && !host.includes("x.com")) return null;
      const parts = u.pathname.split("/").filter(Boolean);
      if (parts.length < 3 || parts[1].toLowerCase() !== "status") return null;
      const m = parts[2].match(/^\d+/);
      if (!parts[0] || !m) return null;
      return { handle: parts[0], statusID: m[0] };
    } catch (_) {
      return null;
    }
  }

  function formatEmbeddedTweets(doc) {
    const candidates = Array.from(
      doc.querySelectorAll("blockquote.twitter-tweet, blockquote[class*=twitter-tweet], [data-tweet-id], blockquote")
    ).filter((el) => !el.classList.contains("tb-tweet"));
    if (!candidates.length) return;

    const handlesByStatus = Object.create(null);
    for (const a of Array.from(doc.querySelectorAll('a[href*="/status/"]'))) {
      const parsed = parseHandleAndStatus(a.getAttribute("href"));
      if (parsed && !PLACEHOLDER_HANDLES.has(parsed.handle.toLowerCase())) {
        handlesByStatus[parsed.statusID] = parsed.handle;
      }
    }

    for (const el of candidates) {
      if (!el.isConnected) continue;
      const cls = (el.getAttribute("class") || "").toLowerCase();
      const isTweet = cls.includes("twitter-tweet") || el.hasAttribute("data-tweet-id") || (
        el.tagName === "BLOCKQUOTE" && (
          ((el.getAttribute("cite") || "").toLowerCase().match(/(twitter|x)\.com\/.*\/status\//)) ||
          el.innerHTML.includes("twitter.com/") || el.innerHTML.includes("x.com/") ||
          /(?:—|--)\s+.+\(@[A-Za-z0-9_]{1,30}\)/.test(el.textContent || "")
        )
      );
      if (!isTweet) continue;

      const links = Array.from(el.querySelectorAll("a[href]"));
      let statusLink = null;
      for (let i = links.length - 1; i >= 0; i--) {
        const href = (links[i].getAttribute("href") || "").toLowerCase();
        if ((href.includes("twitter.com/") || href.includes("x.com/")) && href.includes("/status/")) {
          statusLink = links[i];
          break;
        }
      }
      const rawStatus = (statusLink && statusLink.getAttribute("href")) || el.getAttribute("cite") || "";
      const parsedStatus = parseHandleAndStatus(rawStatus);
      let permalink = null;
      if (parsedStatus) {
        const h = PLACEHOLDER_HANDLES.has(parsedStatus.handle.toLowerCase())
          ? (handlesByStatus[parsedStatus.statusID] || parsedStatus.handle)
          : parsedStatus.handle;
        permalink = `https://x.com/${h}/status/${parsedStatus.statusID}`;
      }
      const fullText = (el.textContent || "").trim();
      if (!fullText) continue;

      let displayName = "X Post";
      let handle = "@x";
      const authorMatch = fullText.match(/(?:—|&mdash;|--|\u2014)\s*([^(@\n]{1,60}?)\s*\(@([A-Za-z0-9_]{1,30})\)/);
      if (authorMatch) {
        const n = authorMatch[1].trim();
        displayName = n || authorMatch[2];
        handle = `@${authorMatch[2]}`;
      } else if (permalink) {
        const p2 = parseHandleAndStatus(permalink);
        if (p2 && !PLACEHOLDER_HANDLES.has(p2.handle.toLowerCase())) {
          displayName = p2.handle;
          handle = `@${p2.handle}`;
        }
      }

      const clone = el.cloneNode(true);
      const statusHref = statusLink ? statusLink.getAttribute("href") : null;
      if (statusHref) {
        for (const a of Array.from(clone.querySelectorAll("a[href]"))) {
          if (a.getAttribute("href") === statusHref) a.remove();
        }
      }
      const paras = Array.from(clone.querySelectorAll("p"));
      let bodyHTML = "";
      if (paras.length) {
        const parts = [];
        for (const p of paras) {
          for (const a of Array.from(p.querySelectorAll("a"))) {
            const t = (a.textContent || "").trim().toLowerCase();
            if (t.startsWith("pic.twitter.com/") || t.startsWith("pic.x.com/")) a.remove();
          }
          const inner = p.innerHTML.trim().replace(/\s*https?:\/\/t\.co\/[A-Za-z0-9]+\b/g, "").trim();
          if (inner) parts.push(`<p>${inner}</p>`);
        }
        for (const img of Array.from(clone.querySelectorAll("img"))) parts.push(img.outerHTML);
        bodyHTML = parts.join("\n");
      } else {
        const plain = (clone.textContent || "").trim()
          .replace(/\s*(?:—|--|\u2014)\s*[^(@\n]{1,60}\(@[A-Za-z0-9_]{1,30}\).*$/, "")
          .replace(/\s*https?:\/\/t\.co\/[A-Za-z0-9]+\b/g, "").trim();
        if (plain) bodyHTML = `<p>${escapeHTML(plain)}</p>`;
      }
      if (!bodyHTML.trim()) continue;

      const rawDate = statusLink ? (statusLink.textContent || "").trim() : "";
      const dateText = (rawDate && rawDate.length <= 40) ? rawDate : null;
      const initial = (displayName.trim().charAt(0) || "X").toUpperCase();
      const footer = [];
      if (dateText) footer.push(`<span class="tb-tweet-date">${escapeHTML(dateText)}</span>`);
      if (permalink) footer.push(`<a class="tb-tweet-permalink" href="${escapeHTML(permalink)}">View on X &#8599;</a>`);
      const metaHTML = footer.length ? `<p class="tb-tweet-meta">${footer.join("")}</p>` : "";

      const cardHTML = `<blockquote class="tb-card tb-tweet">
        <p class="tb-tweet-top">
          <span class="tb-tweet-badge">${escapeHTML(initial)}</span>
          <span class="tb-tweet-identity">
            <span class="tb-tweet-name">${escapeHTML(displayName)}</span>
            <span class="tb-tweet-handle">${escapeHTML(handle)}</span>
          </span>
          <span class="tb-tweet-logo">&#120143;</span>
        </p>
        <div class="tb-tweet-body">${bodyHTML}</div>
        ${metaHTML}
      </blockquote>`;

      let target = el;
      const p1 = target.parentElement;
      if (p1 && p1.tagName === "FIGURE" && p1.children.length === 1) target = p1;
      const p2 = target.parentElement;
      if (p2 && p2.tagName === "DIV") {
        const p2Cls = (p2.getAttribute("class") || "").toLowerCase();
        if (p2Cls.includes("see-more") || p2Cls.includes("twitter-embed") || p2Cls.includes("social-embed")) {
          target = p2;
        }
      }
      replaceWithHTML(doc, target, cardHTML);
    }
  }

  function tagBoundedSectionCards(doc) {
    const body = doc.body;
    if (!body) return;
    const byParent = new Map();
    for (const el of Array.from(body.querySelectorAll("section, article, div"))) {
      const parent = el.parentElement;
      if (!parent) continue;
      const tag = el.tagName.toLowerCase();
      const classAndID = ((el.getAttribute("class") || "") + " " + (el.id || "")).toLowerCase();
      if (EXCLUDED_CONTAINERS.some((k) => classAndID.includes(k))) continue;
      if (classAndID.includes("tb-embed") || classAndID.includes("tb-post-card") || classAndID.includes("tb-tweet")) continue;
      const isCardLike = tag === "article" || tag === "section" || CARD_KEYWORDS.some((k) => classAndID.includes(k));
      if (!isCardLike) continue;
      let hasDirectNested = false;
      for (const child of el.children) {
        if (child.tagName === "SECTION" || child.tagName === "ARTICLE") { hasDirectNested = true; break; }
      }
      if (hasDirectNested) continue;
      const textLen = (el.textContent || "").trim().length;
      if (textLen < 40 || textLen > 2800) continue;
      let list = byParent.get(parent);
      if (!list) { list = []; byParent.set(parent, list); }
      list.push(el);
    }
    for (const siblings of byParent.values()) {
      if (siblings.length >= 2 && siblings.length <= 40) {
        for (const s of siblings) s.classList.add("tb-card");
      }
    }
  }

  function separateAdjacentTimes(doc) {
    for (const t of Array.from(doc.querySelectorAll("time"))) {
      const next = t.nextElementSibling;
      if (next && (next.tagName === "SPAN" || next.tagName === "TIME" || next.tagName === "DIV")) {
        t.after(doc.createTextNode(" "));
      }
    }
  }

  global.__tbPreprocessForReadability = function (doc, baseHref, preserveDirectVideos) {
    normalizeCustomElements(doc);
    doc.querySelectorAll("article[class*=teaser], [id*=sidebar], [role=complementary]").forEach((el) => el.remove());
    removeChromeByTokens(doc);
    replaceMediaAndInteractive(doc, baseHref, Boolean(preserveDirectVideos));
    preserveTableIcons(doc);
    formatEmbeddedTweets(doc);
    doc.querySelectorAll("[class*=bsky-embed], [class*=mastodon-embed]").forEach((el) => {
      el.classList.add("tb-card", "tb-post-card");
    });
    tagBoundedSectionCards(doc);
    separateAdjacentTimes(doc);
  };
})(window);
