/* ==========================================================================
   Virtual Machine Manager (vmm.whs.hk) — Shared Site & Docs Interactive JS
   ========================================================================== */
(function () {
  // 1. Theme Toggle
  var themeBtn = document.getElementById('themeToggle');
  if (themeBtn) {
    themeBtn.addEventListener('click', function () {
      var cur = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
      document.documentElement.setAttribute('data-theme', cur);
      localStorage.setItem('vmm-theme', cur);
    });
  }

  // 2. Mobile Docs Sidebar Drawer
  var mobileMenuBtn = document.getElementById('mobileMenuBtn');
  var docsSidebar = document.getElementById('docsSidebar');
  if (mobileMenuBtn && docsSidebar) {
    mobileMenuBtn.addEventListener('click', function () {
      docsSidebar.classList.toggle('open');
    });
  }

  // 3. Live GitHub Star Count Badge
  var navStars = document.getElementById('navStars');
  if (navStars) {
    fetch('https://api.github.com/repos/swimming-bookstore/virtual-machine-manager')
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (repo) {
        if (repo && typeof repo.stargazers_count === 'number' && repo.stargazers_count > 0) {
          navStars.textContent = '\u2605 ' + repo.stargazers_count.toLocaleString();
        }
      }).catch(function () {});
  }

  // 4. Add Icon Copy Buttons to Every <pre> Block in Documentation (.prose) — docs.ankiweb.net style
  var copySvg = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2" ry="2"></rect><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"></path></svg>';
  var checkSvg = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><polyline points="20 6 9 17 4 12"></polyline></svg>';

  document.querySelectorAll('.prose pre').forEach(function (pre) {
    var wrapper = document.createElement('div');
    wrapper.className = 'code-block-wrap';
    pre.parentNode.insertBefore(wrapper, pre);
    wrapper.appendChild(pre);

    var btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'code-copy-btn';
    btn.setAttribute('aria-label', 'Copy code');
    btn.setAttribute('title', 'Copy code');
    btn.innerHTML = copySvg;
    btn.addEventListener('click', function () {
      var code = pre.querySelector('code') ? pre.querySelector('code').innerText : pre.innerText;
      navigator.clipboard.writeText(code.replace(/\n$/, '')).then(function () {
        btn.classList.add('copied');
        btn.innerHTML = checkSvg;
        setTimeout(function () {
          btn.classList.remove('copied');
          btn.innerHTML = copySvg;
        }, 1500);
      });
    });
    wrapper.appendChild(btn);
  });

  // 5. Right-Hand TOC Active Heading Scroll-Spy
  var tocLinks = Array.prototype.slice.call(document.querySelectorAll('.toc-list a'));
  if (tocLinks.length > 0) {
    var headings = tocLinks.map(function (a) {
      var id = decodeURIComponent(a.getAttribute('href') || '').replace(/^#/, '');
      return document.getElementById(id);
    }).filter(Boolean);

    function updateToc() {
      var scrollY = window.scrollY + 100;
      var currentId = headings[0] ? headings[0].id : '';
      for (var i = 0; i < headings.length; i++) {
        if (headings[i].offsetTop <= scrollY) {
          currentId = headings[i].id;
        }
      }
      tocLinks.forEach(function (a) {
        var id = decodeURIComponent(a.getAttribute('href') || '').replace(/^#/, '');
        a.classList.toggle('active', id === currentId);
      });
    }
    window.addEventListener('scroll', updateToc, { passive: true });
    updateToc();
  }

  // 6. Instant Cmd+K / '/' Documentation Search Modal (Zola fuse_json index)
  var searchBackdrop = document.getElementById('searchBackdrop');
  var searchInput = document.getElementById('searchInput');
  var searchResults = document.getElementById('searchResults');
  var openSearchBtn = document.getElementById('openSearchBtn');
  var searchIndex = null;
  var searchLoading = false;
  var focusedIdx = 0;
  var currentMatches = [];

  function toRelativePath(urlStr) {
    try {
      var u = new URL(urlStr);
      return u.pathname + u.hash;
    } catch (e) {
      return urlStr;
    }
  }

  function escapeHtml(s) {
    return (s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }

  function loadSearchIndex(cb) {
    if (searchIndex) return cb(searchIndex);
    if (searchLoading) return;
    searchLoading = true;
    fetch('/search_index.en.json')
      .then(function (r) { return r.ok ? r.json() : []; })
      .then(function (data) {
        searchIndex = Array.isArray(data) ? data : [];
        searchLoading = false;
        cb(searchIndex);
      })
      .catch(function () {
        searchIndex = [];
        searchLoading = false;
        cb(searchIndex);
      });
  }

  function renderMatches(query) {
    if (!searchIndex) return;
    var q = (query || '').trim().toLowerCase();
    var terms = q ? q.split(/\s+/).filter(Boolean) : [];

    var scored = searchIndex.map(function (doc) {
      var title = (doc.title || '').toLowerCase();
      var desc = (doc.description || '').toLowerCase();
      var body = (doc.body || '').toLowerCase();
      if (terms.length === 0) {
        return { doc: doc, score: doc.url.indexOf('/docs/') !== -1 ? 10 : 5, pos: 0 };
      }
      var score = 0;
      var firstPos = -1;
      for (var i = 0; i < terms.length; i++) {
        var t = terms[i];
        var inTitle = title.indexOf(t) !== -1;
        var inDesc = desc.indexOf(t) !== -1;
        var bIdx = body.indexOf(t);
        if (!inTitle && !inDesc && bIdx === -1) return null;
        if (inTitle) score += 12;
        if (inDesc) score += 5;
        if (bIdx !== -1) {
          score += 2;
          if (firstPos === -1) firstPos = bIdx;
        }
      }
      return { doc: doc, score: score, pos: firstPos };
    }).filter(Boolean);

    scored.sort(function (a, b) { return b.score - a.score; });
    currentMatches = scored.slice(0, 10);
    focusedIdx = 0;

    if (currentMatches.length === 0) {
      searchResults.innerHTML = '<div class="search-empty">No matching guides or MCP tools found for "' + escapeHtml(query) + '".</div>';
      return;
    }

    searchResults.innerHTML = currentMatches.map(function (m, idx) {
      var bodyText = (m.doc.body || '').replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/\s+/g, ' ').trim();
      var descText = (m.doc.description || '').trim();
      var snippet = '';
      if (m.pos > 0 && bodyText.length > 0) {
        var start = m.pos > 45 ? m.pos - 40 : 0;
        snippet = (start > 0 ? '\u2026' : '') + bodyText.slice(start, start + 145) + (bodyText.length > start + 145 ? '\u2026' : '');
      } else {
        var base = descText || bodyText;
        snippet = base.slice(0, 145) + (base.length > 145 ? '\u2026' : '');
      }
      var href = toRelativePath(m.doc.url);
      return '<a class="search-item' + (idx === 0 ? ' focused' : '') + '" href="' + escapeHtml(href) + '" data-idx="' + idx + '">' +
        '<div class="search-item-title">' + escapeHtml(m.doc.title || href) + '</div>' +
        '<div class="search-item-snip">' + escapeHtml(snippet) + '</div>' +
      '</a>';
    }).join('');
  }

  function openSearch() {
    if (!searchBackdrop) return;
    searchBackdrop.classList.add('open');
    searchInput.focus();
    loadSearchIndex(function () {
      renderMatches(searchInput.value);
    });
  }

  function closeSearch() {
    if (!searchBackdrop) return;
    searchBackdrop.classList.remove('open');
  }

  if (openSearchBtn) {
    openSearchBtn.addEventListener('click', openSearch);
  }
  if (searchBackdrop) {
    searchBackdrop.addEventListener('click', function (e) {
      if (e.target === searchBackdrop) closeSearch();
    });
  }
  if (searchInput) {
    searchInput.addEventListener('input', function () {
      renderMatches(searchInput.value);
    });
  }

  document.addEventListener('keydown', function (e) {
    var isOpen = searchBackdrop && searchBackdrop.classList.contains('open');
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      isOpen ? closeSearch() : openSearch();
      return;
    }
    if (!isOpen && e.key === '/' && !/^(INPUT|TEXTAREA)$/.test((document.activeElement || {}).tagName || '')) {
      e.preventDefault();
      openSearch();
      return;
    }
    if (!isOpen) return;

    if (e.key === 'Escape') {
      e.preventDefault();
      closeSearch();
    } else if (e.key === 'ArrowDown' && currentMatches.length > 0) {
      e.preventDefault();
      focusedIdx = (focusedIdx + 1) % currentMatches.length;
      updateSearchFocus();
    } else if (e.key === 'ArrowUp' && currentMatches.length > 0) {
      e.preventDefault();
      focusedIdx = (focusedIdx - 1 + currentMatches.length) % currentMatches.length;
      updateSearchFocus();
    } else if (e.key === 'Enter' && currentMatches[focusedIdx]) {
      e.preventDefault();
      window.location.href = toRelativePath(currentMatches[focusedIdx].doc.url);
    }
  });

  function updateSearchFocus() {
    var items = searchResults.querySelectorAll('.search-item');
    items.forEach(function (el, i) {
      el.classList.toggle('focused', i === focusedIdx);
      if (i === focusedIdx) el.scrollIntoView({ block: 'nearest' });
    });
  }

  // 7. Gallery Category Filters & macOS Light/Dark Appearance Switcher (/gallery/)
  var galleryGrid = document.getElementById('galleryGrid');
  if (galleryGrid) {
    document.querySelectorAll('.gfilter').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var cat = btn.getAttribute('data-gcat') || 'all';
        galleryGrid.setAttribute('data-active-cat', cat);
        document.querySelectorAll('.gfilter').forEach(function (b) {
          b.classList.toggle('active', b === btn);
        });
        galleryGrid.querySelectorAll('.gcard').forEach(function (card) {
          var cats = (card.getAttribute('data-cat') || '').split(/\s+/);
          var show = cat === 'all' || cats.indexOf(cat) !== -1;
          card.classList.toggle('hidden', !show);
        });
      });
    });

    document.querySelectorAll('.gapp-btn').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var mode = btn.getAttribute('data-gmode') || 'auto';
        document.querySelectorAll('.gapp-btn').forEach(function (b) {
          b.classList.toggle('active', b === btn);
        });
        if (mode === 'auto') {
          galleryGrid.removeAttribute('data-gmode');
        } else {
          galleryGrid.setAttribute('data-gmode', mode);
        }
      });
    });
  }

  // 8. Shared 2x Retina Lightbox Viewer (Homepage Hero, Teaser Cards & /gallery/)
  var lbBackdrop = document.getElementById('lightboxBackdrop');
  var lbImage = document.getElementById('lbImage');
  var lbTitle = document.getElementById('lbTitle');
  var lbShortcut = document.getElementById('lbShortcut');
  var lbCounter = document.getElementById('lbCounter');
  var lbDesc = document.getElementById('lbDesc');
  var lbDocLink = document.getElementById('lbDocLink');
  var lbPrevBtn = document.getElementById('lbPrevBtn');
  var lbNextBtn = document.getElementById('lbNextBtn');
  var lbCloseBtn = document.getElementById('lbCloseBtn');

  var shotCards = Array.prototype.slice.call(document.querySelectorAll('[data-shot-light]'));
  var lbIdx = 0;
  var lbTheme = 'light';

  function activeShotCards() {
    return shotCards.filter(function (el) { return !el.classList.contains('hidden'); });
  }

  function currentPreferredShotTheme() {
    if (galleryGrid) {
      var override = galleryGrid.getAttribute('data-gmode');
      if (override === 'light' || override === 'dark') return override;
    }
    return document.documentElement.getAttribute('data-theme') === 'dark' ? 'dark' : 'light';
  }

  function renderLightbox() {
    var list = activeShotCards();
    if (!lbBackdrop || list.length === 0) return;
    if (lbIdx < 0) lbIdx = list.length - 1;
    if (lbIdx >= list.length) lbIdx = 0;
    var card = list[lbIdx];

    var src = card.getAttribute(lbTheme === 'dark' ? 'data-shot-dark' : 'data-shot-light');
    var title = card.getAttribute('data-shot-title') || '';
    var shortcut = card.getAttribute('data-shot-shortcut') || '';
    var desc = card.getAttribute('data-shot-desc') || '';
    var docHref = card.getAttribute('data-shot-doc') || '/docs/';
    var docLabel = card.getAttribute('data-shot-doc-label') || 'Read Guide';

    lbImage.src = src;
    lbImage.alt = title + ' (' + lbTheme + ' mode)';
    lbTitle.textContent = title;
    lbShortcut.textContent = shortcut;
    lbCounter.textContent = (lbIdx + 1) + ' / ' + list.length;
    lbDesc.textContent = desc;
    lbDocLink.href = docHref;
    lbDocLink.innerHTML = escapeHtml(docLabel) + ' &rarr;';

    var showNav = list.length > 1;
    lbPrevBtn.style.display = showNav ? '' : 'none';
    lbNextBtn.style.display = showNav ? '' : 'none';

    document.querySelectorAll('.lb-tbtn').forEach(function (b) {
      b.classList.toggle('active', b.getAttribute('data-lb-theme') === lbTheme);
    });
  }

  function openLightboxForCard(card) {
    if (!lbBackdrop) return;
    var list = activeShotCards();
    var idx = list.indexOf(card);
    lbIdx = idx >= 0 ? idx : 0;
    lbTheme = currentPreferredShotTheme();
    renderLightbox();
    lbBackdrop.classList.add('open');
  }

  function closeLightbox() {
    if (!lbBackdrop) return;
    lbBackdrop.classList.remove('open');
  }

  shotCards.forEach(function (card) {
    var trigger = card.querySelector('.hero-shot-btn, .hg-media, .gcard-media');
    if (trigger) {
      trigger.addEventListener('click', function () {
        openLightboxForCard(card);
      });
    }
  });

  if (lbBackdrop) {
    lbBackdrop.addEventListener('click', function (e) {
      if (e.target === lbBackdrop) closeLightbox();
    });
    lbCloseBtn.addEventListener('click', closeLightbox);
    lbPrevBtn.addEventListener('click', function () {
      lbIdx -= 1;
      renderLightbox();
    });
    lbNextBtn.addEventListener('click', function () {
      lbIdx += 1;
      renderLightbox();
    });
    document.querySelectorAll('.lb-tbtn').forEach(function (btn) {
      btn.addEventListener('click', function () {
        lbTheme = btn.getAttribute('data-lb-theme') === 'dark' ? 'dark' : 'light';
        renderLightbox();
      });
    });

    document.addEventListener('keydown', function (e) {
      if (!lbBackdrop.classList.contains('open')) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        closeLightbox();
      } else if (e.key === 'ArrowLeft') {
        e.preventDefault();
        lbIdx -= 1;
        renderLightbox();
      } else if (e.key === 'ArrowRight') {
        e.preventDefault();
        lbIdx += 1;
        renderLightbox();
      }
    });
  }
})();
