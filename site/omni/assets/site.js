// The home page's motion and buttons. The page reads whole without any of it.
(function () {
  "use strict";
  var $ = function (s, r) { return (r || document).querySelector(s); };
  var $$ = function (s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); };
  var still = matchMedia("(prefers-reduced-motion: reduce)");
  var dark = matchMedia("(prefers-color-scheme: dark)");
  var look = function () { return dark.matches ? "dark" : "light"; };
  // The stylesheet's address carries the build's hash of the clips (Tools/site/build.py).
  var V = (document.currentScript && document.currentScript.src.split("?v=")[1]) || "";
  // Its folder too: a translated page lies one folder deeper, and the clips are beside this script.
  var HERE = document.currentScript ? document.currentScript.src.split("?")[0].replace(/[^\/]*$/, "") : "assets/";
  var clip = function (name, ext) { return HERE + "clips/" + name + "-" + look() + "." + ext + (V ? "?v=" + V : ""); };
  // The page's own words for what this script writes (data-t-* on the body), English where a page has none.
  var T = function (k, english) { return document.body.dataset[k] || english; };
  // The language menu closes on a click elsewhere and on Escape.
  $$("details.lang").forEach(function (d) {
    addEventListener("click", function (e) { if (d.open && !d.contains(e.target)) d.open = false; });
    addEventListener("keydown", function (e) { if (e.key === "Escape" && d.open) { d.open = false; $("summary", d).focus(); } });
  });

  var bar = $("#bar");
  if (bar) {
    var stuck = function () { bar.classList.toggle("stuck", scrollY > 8); };
    addEventListener("scroll", stuck, { passive: true }); stuck();
  }

  /* The demo: one search after another, each a recording of the app. Two videos lie over the picture;
     the next one waits on its first frame, the empty window, and is faded in when its turn comes. */
  var win = $("#win");
  if (win) {
    /* What is said of each search is in the page, so that it is in the page's language. */
    var says = {};
    $$("#says-all").forEach(function (t) { $$("[data-clip]", t.content).forEach(function (p) { says[p.dataset.clip] = p.innerHTML; }); });
    var asks = $$(".ask"), line = $("#says"), hold = $("#hold"), mole = $$(".mole");
    var vids = [0, 1].map(function () {
      var v = document.createElement("video");
      v.muted = true; v.playsInline = true; v.preload = "auto"; v.tabIndex = -1; v.setAttribute("aria-hidden", "true");
      win.appendChild(v); return v;
    });
    var at = 0, front = 0, held = still.matches, seen = false, timer = 0, frame = 0, started = false;

    var load = function (v, i) { v.src = clip(asks[i].dataset.clip, "mp4"); v.load(); v.dataset.i = i; };
    var progress = function () {
      var v = vids[front];
      if (v.duration) asks[at].style.setProperty("--p", v.currentTime / v.duration);
      frame = requestAnimationFrame(progress);
    };
    var run = function () {
      cancelAnimationFrame(frame);
      if (!held && seen && !document.hidden && started) {
        var p = vids[front].play(); if (p) p.catch(function () {});
        frame = requestAnimationFrame(progress);
      } else vids[front].pause();
    };
    var show = function (i, byHand) {
      clearTimeout(timer);
      asks.forEach(function (a, k) {
        a.setAttribute("aria-selected", k === i ? "true" : "false"); a.tabIndex = k === i ? 0 : -1;
        a.style.removeProperty("--p");
      });
      at = i; line.innerHTML = says[asks[i].dataset.clip];
      win.classList.toggle("left", asks[i].hasAttribute("data-left"));
      if (still.matches && held) {   // no motion asked for: the search's last frame, as a picture
        // The phone's own first picture is cut already; the others are whole and cut by the stylesheet.
        var img = $("img", win), src = $("source:last-of-type", win);
        $$("source", win).slice(0, -1).forEach(function (s) { s.media = "not all"; }); win.classList.add("whole");
        src.srcset = HERE + "clips/" + asks[i].dataset.clip + "-dark.webp" + (V ? "?v=" + V : ""); img.src = HERE + "clips/" + asks[i].dataset.clip + "-light.webp" + (V ? "?v=" + V : "");
        return;
      }
      var next = 1 - front, v = vids[next];
      if (Number(v.dataset.i) !== i) load(v, i);
      var swap = function () {
        v.removeEventListener("canplay", swap);
        if (at !== i) return;
        v.currentTime = 0; v.style.zIndex = 2; vids[front].style.zIndex = 1; v.classList.add("on");
        vids[front].pause(); front = next; started = true; run();
        setTimeout(function () { if (front === next) { vids[1 - next].classList.remove("on"); load(vids[1 - next], (i + 1) % asks.length); } }, 320);
      };
      if (v.readyState >= 3) swap(); else v.addEventListener("canplay", swap);
      if (byHand && !still.matches) mole.forEach(function (m) { m.classList.remove("duck"); void m.offsetWidth; m.classList.add("duck"); });
      if (byHand) {
        var row = asks[i].parentNode;
        row.scrollTo({ left: asks[i].offsetLeft - row.clientWidth / 2 + asks[i].offsetWidth / 2, behavior: still.matches ? "auto" : "smooth" });
      }
    };
    vids.forEach(function (v, k) {
      v.addEventListener("ended", function () { if (k === front) timer = setTimeout(function () { if (!held) show((at + 1) % asks.length); }, 1100); });
    });
    asks.forEach(function (a, i) {
      a.tabIndex = i ? -1 : 0;
      a.addEventListener("click", function () { show(i, true); });
      a.addEventListener("keydown", function (e) {
        var d = e.key === "ArrowRight" ? 1 : e.key === "ArrowLeft" ? -1 : 0;
        if (d) { e.preventDefault(); var j = (i + d + asks.length) % asks.length; asks[j].focus(); show(j, true); }
      });
    });
    var press = function () {
      hold.setAttribute("aria-pressed", held ? "true" : "false"); hold.setAttribute("aria-label", held ? T("tPlay", "Play the demo") : T("tPause", "Pause the demo"));
    };
    hold.addEventListener("click", function () {
      held = !held; press();
      if (!started) show(at); else if (!held && vids[front].ended) show((at + 1) % asks.length); else run();
    });
    press();
    new IntersectionObserver(function (es) {
      seen = es[es.length - 1].isIntersecting; if (seen && !started && !held) setTimeout(function () { if (!started) show(0); }, 1600); else run();
    }, { threshold: 0.25 }).observe(win);
    document.addEventListener("visibilitychange", run);
    dark.addEventListener("change", function () { started = false; vids.forEach(function (v) { v.classList.remove("on"); delete v.dataset.i; }); if (!held) show(at); });
  }

  /* The cards' clips play while they are on screen, then hold on the last frame before starting over. */
  if (!still.matches) $$("[data-loop]").forEach(function (box) {
    var v = null, wait = 0;
    new IntersectionObserver(function (es) {
      if (!es[es.length - 1].isIntersecting) { if (v) v.pause(); clearTimeout(wait); return; }
      if (!v) {
        v = document.createElement("video"); v.muted = true; v.playsInline = true; v.preload = "auto"; v.setAttribute("aria-hidden", "true"); v.tabIndex = -1;
        v.src = clip(box.dataset.loop, "mp4");
        v.addEventListener("playing", function () { v.classList.add("on"); });
        v.addEventListener("ended", function () { wait = setTimeout(function () { v.currentTime = 0; v.play().catch(function () {}); }, 2600); });
        box.appendChild(v);
        dark.addEventListener("change", function () { v.classList.remove("on"); v.src = clip(box.dataset.loop, "mp4"); v.play().catch(function () {}); });
      }
      v.play().catch(function () {});
    }, { threshold: 0.45 }).observe(box);
  });

  /* Films play where their pictures are; from a card on a phone, on the film's own page. A line of the script plays the film from there. */
  var play = function (b, at) {
    var v = document.createElement("video"), t = document.createElement("track");
    v.controls = true; v.autoplay = true; v.playsInline = true; v.poster = $("img", b).src; v.src = b.dataset.film + (at ? "#t=" + at : "");
    t.kind = "captions"; t.srclang = "en"; t.label = "English"; t.src = b.dataset.vtt; v.appendChild(t);
    b.replaceWith(v); v.focus(); v.play().catch(function () {}); return v;
  };
  $$("[data-film]").forEach(function (b) {
    b.addEventListener("click", function (e) {
      if (e.metaKey || e.ctrlKey || e.shiftKey || (innerWidth < 720 && !b.closest(".watch"))) return;
      e.preventDefault(); play(b);
    });
  });
  var watch = $(".watch");
  if (watch) {
    var from = function (at) {
      var v = $("video", watch); if (v) { v.currentTime = at; v.play().catch(function () {}); } else play($("[data-film]", watch), at);
      watch.scrollIntoView({ block: "center", behavior: still.matches ? "auto" : "smooth" });
    };
    $$("[data-at]").forEach(function (a) { a.addEventListener("click", function (e) { e.preventDefault(); from(+a.dataset.at); }); });
    var asked = /^#t=(\d+)/.exec(location.hash); if (asked) from(+asked[1]);
  }

  /* The terminal types its commands. */
  var term = $("#term");
  if (term && !still.matches) {
    var cmds = $$(".c", term), outs = $$(".o", term), prompts = $$(".p", term), texts = cmds.map(function (c) { return c.textContent; });
    var hide = function (e, h) { e.style.visibility = h ? "hidden" : ""; };
    cmds.concat(outs, prompts.slice(1)).forEach(function (e) { hide(e, true); });
    var cur = document.createElement("span"); cur.className = "cur";
    new IntersectionObserver(function (es, ob) {
      if (!es[0].isIntersecting) return; ob.disconnect();
      var typeCmd = function (k) {
        if (k === cmds.length) { cur.remove(); return; }
        hide(prompts[k], false); hide(cmds[k], false); cmds[k].textContent = ""; cmds[k].after(cur);
        var n = 0, tick = function () {
          cmds[k].textContent = texts[k].slice(0, ++n);
          if (n < texts[k].length) setTimeout(tick, 26); else setTimeout(function () { hide(outs[k], false); setTimeout(function () { typeCmd(k + 1); }, 900); }, 320);
        }; tick();
      };
      typeCmd(0);
    }, { threshold: 0.5 }).observe(term);
  }

  if (!still.matches && "IntersectionObserver" in window) {
    var io = new IntersectionObserver(function (es) { es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); } }); }, { threshold: 0.12 });
    [".card", ".film-box", ".speed", ".mound"].forEach(function (s) {
      $$(s).forEach(function (e, i) { e.style.setProperty("--n", s === ".speed" ? 0 : i % 2); if (e.getBoundingClientRect().top > innerHeight) { e.classList.add("enter"); io.observe(e); } });
    });
  }

  $$("[data-copy]").forEach(function (b) {
    b.addEventListener("click", function () {
      var t = (b.previousElementSibling || b.parentNode).textContent;
      navigator.clipboard.writeText(t).then(function () { b.textContent = T("tCopied", "Copied"); setTimeout(function () { b.textContent = T("tCopy", "Copy"); }, 1600); }, function () {});
    });
  });

  /* Download: say what comes next. A phone or a tablet cannot open the app, so it passes the page on. */
  var ua = navigator.userAgent, note = $("#dl-note");
  var handheld = /iPhone|iPad|Android/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1);
  $$("[data-dl]").forEach(function (a) {
    if (handheld) {
      a.textContent = a.classList.contains("small") ? T("tSendShort", "Send to Mac") : T("tSend", "Send to my Mac");
      a.addEventListener("click", function (e) {
        e.preventDefault(); var data = { title: document.title, url: location.href.split("#")[0] };
        if (navigator.share) navigator.share(data).catch(function () {});
        else navigator.clipboard.writeText(data.url).then(function () { note.textContent = T("tLinkCopied", "Link copied. Open it on your Mac."); }, function () {});
      });
    } else a.addEventListener("click", function () { if (note) note.textContent = T("tDownloading", "Downloading. Open the disk image and drag Omni to Applications."); });
  });
})();
