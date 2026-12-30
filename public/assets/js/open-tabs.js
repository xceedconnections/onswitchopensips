/* Session tabs: keep opened menus for this browser session and switch them like minimize/restore. */
(function () {
    'use strict';

    var STORE = 'osOpenMenus';
    var USER_STORE = 'osOpenMenusUser';

    var clearLegacy = function () {
        try {
            var drop = [];
            for (var i = 0; i < localStorage.length; i++) {
                var k = localStorage.key(i);
                if (k && k.indexOf('osOpenMenus:') === 0) { drop.push(k); }
            }
            drop.forEach(function (k) { localStorage.removeItem(k); });
        } catch (e) { /* ignore */ }
    };

    var clearSessionTabs = function () {
        try {
            sessionStorage.removeItem(STORE);
            sessionStorage.removeItem(USER_STORE);
        } catch (e) { /* ignore */ }
        clearLegacy();
    };

    clearLegacy();

    if (document.body && document.body.classList.contains('os-auth-body')) {
        clearSessionTabs();
        return;
    }

    var basePath = function () {
        var bar = document.getElementById('osOpenTabs');
        return bar ? (bar.getAttribute('data-base') || '') : '';
    };

    var appPath = function (href) {
        var url = new URL(href, location.origin);
        var path = url.pathname || '/';
        var base = basePath();
        if (base && path.indexOf(base) === 0) {
            path = path.slice(base.length) || '/';
        }
        return path.charAt(0) === '/' ? path : '/' + path;
    };

    var readMenus = function () {
        var bar = document.getElementById('osOpenTabs');
        if (!bar) { return []; }
        try {
            var raw = JSON.parse(bar.getAttribute('data-menus') || '[]');
            return Array.isArray(raw) ? raw : [];
        } catch (e) {
            return [];
        }
    };

    var menuForPath = function (path, menus) {
        var best = null;
        (menus || []).forEach(function (item) {
            var menuPath = String(item.path || '');
            if (!menuPath) { return; }
            if (menuPath === '/') {
                if (path === '/') { best = item; }
                return;
            }
            if (path === menuPath || path.indexOf(menuPath + '/') === 0) {
                if (!best || menuPath.length > String(best.path || '').length) {
                    best = item;
                }
            }
        });
        return best;
    };

    var cleanHref = function (href) {
        var url = new URL(href, location.origin);
        url.searchParams.delete('embed');
        return url.pathname + url.search + url.hash;
    };

    var embedHref = function (href) {
        var url = new URL(href, location.origin);
        url.searchParams.set('embed', '1');
        return url.pathname + url.search + url.hash;
    };

    var sameOrigin = function (href) {
        try {
            return new URL(href, location.origin).origin === location.origin;
        } catch (e) {
            return false;
        }
    };

    var isPlainLeftClick = function (ev) {
        return ev.button === 0 && !ev.metaKey && !ev.ctrlKey && !ev.shiftKey && !ev.altKey;
    };

    var shouldSkipLink = function (a) {
        if (!a || !a.getAttribute('href')) { return true; }
        if (a.target && a.target !== '_self') { return true; }
        if (a.hasAttribute('download')) { return true; }
        var href = a.getAttribute('href') || '';
        if (href === '' || href.charAt(0) === '#' || href.indexOf('javascript:') === 0 || href.indexOf('mailto:') === 0) {
            return true;
        }
        if (!sameOrigin(a.href)) { return true; }
        var path = appPath(a.href);
        if (path === '/logout' || path.indexOf('/logout/') === 0) { return true; }
        if (/\.(css|js|png|jpe?g|gif|webp|svg|ico|pdf|csv|zip|wav|mp3)(\?|$)/i.test(path)) { return true; }
        return false;
    };

    document.querySelectorAll('form[action*="/logout"]').forEach(function (form) {
        form.addEventListener('submit', clearSessionTabs);
    });

    /* Framed page: tell the parent shell to open another menu instead of replacing this tab. */
    if (window.self !== window.top) {
        var frameMenus = [];
        try {
            frameMenus = JSON.parse(window.top.document.getElementById('osOpenTabs').getAttribute('data-menus') || '[]');
        } catch (e) {
            frameMenus = [];
        }
        var frameBase = '';
        try {
            frameBase = window.top.document.getElementById('osOpenTabs').getAttribute('data-base') || '';
        } catch (e2) {
            frameBase = '';
        }
        basePath = function () { return frameBase; };
        document.addEventListener('click', function (ev) {
            if (!isPlainLeftClick(ev)) { return; }
            var a = ev.target && ev.target.closest ? ev.target.closest('a[href]') : null;
            if (shouldSkipLink(a)) { return; }
            var destPath = appPath(a.href);
            var herePath = appPath(location.href);
            var destMenu = menuForPath(destPath, frameMenus);
            var hereMenu = menuForPath(herePath, frameMenus);
            var destKey = destMenu ? destMenu.path : destPath;
            var hereKey = hereMenu ? hereMenu.path : herePath;
            if (destKey === hereKey) {
                try {
                    var same = new URL(a.href, location.origin);
                    if (same.searchParams.get('embed') !== '1') {
                        ev.preventDefault();
                        same.searchParams.set('embed', '1');
                        location.href = same.pathname + same.search + same.hash;
                    }
                } catch (eSame) { /* allow the browser navigation */ }
                return;
            }
            ev.preventDefault();
            try {
                window.top.postMessage({ osOpenTab: cleanHref(a.href) }, location.origin);
            } catch (e3) {
                location.href = a.href;
            }
        }, true);
        document.addEventListener('submit', function (ev) {
            var form = ev.target;
            if (!form || form.tagName !== 'FORM') { return; }
            var method = String(form.getAttribute('method') || 'get').toLowerCase();
            try {
                if (method === 'get') {
                    if (!form.querySelector('input[name="embed"]')) {
                        var hidden = document.createElement('input');
                        hidden.type = 'hidden';
                        hidden.name = 'embed';
                        hidden.value = '1';
                        form.appendChild(hidden);
                    }
                    return;
                }
                var action = form.getAttribute('action') || location.href;
                var posted = new URL(action, location.origin);
                if (posted.origin === location.origin && posted.searchParams.get('embed') !== '1') {
                    posted.searchParams.set('embed', '1');
                    form.setAttribute('action', posted.pathname + posted.search + posted.hash);
                }
            } catch (eForm) { /* leave the form alone */ }
        }, true);
        return;
    }

    var bar = document.getElementById('osOpenTabs');
    var row = bar ? bar.querySelector('[data-os-open-tabs-row]') : null;
    var host = document.querySelector('[data-os-tab-frames]');
    if (!bar || !row || !host || !document.body.classList.contains('os-tab-shell')) { return; }

    var menus = readMenus();
    var home = bar.getAttribute('data-home') || '/';
    var userId = bar.getAttribute('data-user') || '0';
    var current = {
        path: bar.getAttribute('data-path') || '/',
        title: bar.getAttribute('data-title') || 'Page',
        icon: bar.getAttribute('data-icon') || 'bi-window',
        href: bar.getAttribute('data-href') || home
    };

    try {
        if (sessionStorage.getItem(USER_STORE) && sessionStorage.getItem(USER_STORE) !== userId) {
            clearSessionTabs();
        }
        sessionStorage.setItem(USER_STORE, userId);
    } catch (e) { /* ignore */ }

    var read = function () {
        try {
            var raw = JSON.parse(sessionStorage.getItem(STORE) || '[]');
            return Array.isArray(raw) ? raw : [];
        } catch (e) {
            return [];
        }
    };
    var write = function (tabs) {
        try { sessionStorage.setItem(STORE, JSON.stringify(tabs.slice(-16))); } catch (e) { /* ignore */ }
    };

    var tabs = read().filter(function (tab) {
        return tab && typeof tab.path === 'string' && typeof tab.href === 'string' && typeof tab.title === 'string';
    });
    var found = false;
    tabs = tabs.map(function (tab) {
        if (tab.path === current.path) {
            found = true;
            return {
                path: current.path,
                title: current.title,
                icon: current.icon,
                href: current.href
            };
        }
        return tab;
    });
    if (!found) { tabs.push(current); }
    write(tabs);

    var activePath = current.path;
    var frames = {};

    var frameFor = function (path) {
        return frames[path] || host.querySelector('[data-os-tab-frame="' + path.replace(/"/g, '') + '"]');
    };

    var parkFrame = function (frame, parked) {
        if (!frame) { return; }
        try {
            frame.contentWindow.postMessage({ osTab: parked ? 'park' : 'resume' }, location.origin);
        } catch (e) { /* ignore */ }
    };

    var bindFrame = function (frame, tab) {
        if (!frame || frame.getAttribute('data-os-bound') === '1') { return; }
        frame.setAttribute('data-os-bound', '1');
        var onLoad = function () {
            var loc;
            try { loc = frame.contentWindow.location; } catch (e) { return; }
            try {
                var live = new URL(loc.href);
                if (live.searchParams.get('embed') !== '1' && !/\/login\/?$/.test(live.pathname || '')) {
                    frame.src = embedHref(loc.href);
                    return;
                }
            } catch (eEmbed) { /* continue with the loaded page */ }
            var body = null;
            try { body = frame.contentDocument && frame.contentDocument.body; } catch (e2) { body = null; }
            if ((body && body.classList.contains('os-auth-body')) || /\/login\/?$/.test(loc.pathname || '')) {
                clearSessionTabs();
                window.location.href = loc.pathname;
                return;
            }
            var landed = cleanHref(loc.href);
            var landedPath = appPath(landed);
            var landedMenu = menuForPath(landedPath, menus);
            var landedKey = landedMenu ? landedMenu.path : landedPath;
            if (landedKey !== tab.path) {
                frame.src = embedHref(tab.href);
                openTab(landed, false);
                return;
            }
            tab.href = landed;
            tabs = tabs.map(function (item) { return item.path === tab.path ? tab : item; });
            write(tabs);
            if (tab.path === activePath) {
                try { history.replaceState({ osTab: tab.path }, '', tab.href); } catch (e3) { /* ignore */ }
                try {
                    if (frame.contentDocument && frame.contentDocument.title) {
                        document.title = frame.contentDocument.title;
                    }
                } catch (e4) { /* ignore */ }
            }
            parkFrame(frame, tab.path !== activePath);
        };
        frame.addEventListener('load', onLoad);
        try {
            if (frame.contentDocument && frame.contentDocument.readyState === 'complete' && frame.contentWindow.location.href !== 'about:blank') {
                onLoad();
            }
        } catch (e) { /* still loading */ }
    };

    var ensureFrame = function (tab) {
        var frame = frameFor(tab.path);
        if (frame) {
            frames[tab.path] = frame;
            bindFrame(frame, tab);
            return frame;
        }
        frame = document.createElement('iframe');
        frame.className = 'os-tab-frame';
        frame.setAttribute('data-os-tab-frame', tab.path);
        frame.setAttribute('title', tab.title);
        frame.setAttribute('allow', 'microphone; camera; autoplay');
        frame.src = embedHref(tab.href);
        host.appendChild(frame);
        frames[tab.path] = frame;
        bindFrame(frame, tab);
        return frame;
    };

    var syncSidebar = function (path) {
        var menu = menuForPath(path, menus);
        var key = menu ? menu.path : path;
        document.querySelectorAll('.os-side-link, .os-side-sublink').forEach(function (link) {
            var linkPath = appPath(link.href);
            var on = key === '/' ? linkPath === '/' : (linkPath === key);
            link.classList.toggle('is-active', on);
        });
        document.querySelectorAll('.os-side-group').forEach(function (group) {
            var open = false;
            group.querySelectorAll('.os-side-sublink').forEach(function (link) {
                if (link.classList.contains('is-active')) { open = true; }
            });
            group.classList.toggle('is-open', open);
            var btn = group.querySelector('.os-side-group-btn');
            if (btn) {
                btn.classList.toggle('is-active', open);
                btn.setAttribute('aria-expanded', open ? 'true' : 'false');
            }
        });
    };

    var showTab = function (path, push) {
        var tab = null;
        tabs.forEach(function (item) { if (item.path === path) { tab = item; } });
        if (!tab) { return; }
        activePath = tab.path;
        var frame = ensureFrame(tab);
        host.querySelectorAll('.os-tab-frame').forEach(function (item) {
            var on = item === frame;
            item.classList.toggle('is-active', on);
            parkFrame(item, !on);
        });
        render();
        syncSidebar(tab.path);
        try {
            if (push) { history.pushState({ osTab: tab.path }, '', tab.href); }
            else { history.replaceState({ osTab: tab.path }, '', tab.href); }
        } catch (e) { /* ignore */ }
        try {
            if (frame.contentDocument && frame.contentDocument.title) {
                document.title = frame.contentDocument.title;
            }
        } catch (e2) { /* ignore */ }
        try { frame.contentWindow.focus(); } catch (e3) { /* ignore */ }
    };

    var openTab = function (href, push) {
        var clean = cleanHref(href);
        var path = appPath(clean);
        var menu = menuForPath(path, menus);
        var key = menu ? menu.path : path;
        var existing = null;
        tabs.forEach(function (item) { if (item.path === key) { existing = item; } });
        if (!existing) {
            existing = {
                path: key,
                title: menu ? menu.title : (document.title.split('·')[0] || 'Page').trim(),
                icon: menu ? menu.icon : 'bi-window',
                href: clean
            };
            tabs.push(existing);
            if (tabs.length > 16) { tabs = tabs.slice(-16); }
        } else if (existing.path !== activePath) {
            /* Keep the parked page as it was. */
        } else {
            existing.href = clean;
        }
        if (menu) {
            existing.title = menu.title;
            existing.icon = menu.icon;
        }
        write(tabs);
        if (existing.path === activePath && frameFor(existing.path) && clean !== existing.href && appPath(existing.href) !== path) {
            existing.href = clean;
            write(tabs);
            frameFor(existing.path).src = embedHref(clean);
        }
        showTab(existing.path, push !== false);
    };

    var render = function () {
        row.textContent = '';
        tabs.forEach(function (tab) {
            var link = document.createElement('a');
            link.className = 'os-open-tab' + (tab.path === activePath ? ' is-active' : '');
            link.href = tab.href;
            link.title = tab.title;
            if (tab.path === activePath) { link.setAttribute('aria-current', 'page'); }
            var icon = document.createElement('i');
            var iconName = /^bi-[a-z0-9-]+$/.test(tab.icon || '') ? tab.icon : 'bi-window';
            icon.className = 'bi ' + iconName;
            icon.setAttribute('aria-hidden', 'true');
            var label = document.createElement('span');
            label.textContent = tab.title;
            var close = document.createElement('button');
            close.type = 'button';
            close.className = 'os-open-tab-close';
            close.setAttribute('aria-label', 'Close ' + tab.title);
            close.innerHTML = '&times;';
            close.addEventListener('click', function (ev) {
                ev.preventDefault();
                ev.stopPropagation();
                var idx = tabs.findIndex(function (item) { return item.path === tab.path; });
                tabs = tabs.filter(function (item) { return item.path !== tab.path; });
                write(tabs);
                var frame = frameFor(tab.path);
                if (frame && frame.parentNode) { frame.parentNode.removeChild(frame); }
                delete frames[tab.path];
                if (tab.path !== activePath) {
                    render();
                    return;
                }
                var next = tabs[idx] || tabs[idx - 1] || null;
                if (next) { showTab(next.path, true); }
                else { openTab(home, true); }
            });
            link.addEventListener('click', function (ev) {
                if (!isPlainLeftClick(ev)) { return; }
                ev.preventDefault();
                showTab(tab.path, true);
            });
            link.appendChild(icon);
            link.appendChild(label);
            link.appendChild(close);
            row.appendChild(link);
        });
        var active = row.querySelector('.os-open-tab.is-active');
        if (active && active.scrollIntoView) {
            active.scrollIntoView({ inline: 'nearest', block: 'nearest' });
        }
    };

    document.addEventListener('click', function (ev) {
        if (!isPlainLeftClick(ev)) { return; }
        var a = ev.target && ev.target.closest ? ev.target.closest('a[href]') : null;
        if (shouldSkipLink(a)) { return; }
        if (a.classList.contains('os-open-tab')) { return; }
        ev.preventDefault();
        openTab(a.href, true);
        var burgerClose = document.getElementById('osSidebarBackdrop');
        if (burgerClose && !burgerClose.hidden) { burgerClose.click(); }
    }, true);

    window.addEventListener('message', function (ev) {
        if (ev.origin !== location.origin || !ev.data) { return; }
        if (typeof ev.data.osOpenTab === 'string' && ev.data.osOpenTab) {
            openTab(ev.data.osOpenTab, true);
        }
    });

    window.addEventListener('popstate', function () {
        var path = appPath(location.href);
        var menu = menuForPath(path, menus);
        var key = menu ? menu.path : path;
        var known = tabs.some(function (tab) { return tab.path === key; });
        if (known) { showTab(key, false); }
        else { openTab(location.href, false); }
    });

    var initial = frameFor(current.path) || host.querySelector('.os-tab-frame');
    if (initial) {
        initial.setAttribute('data-os-tab-frame', current.path);
        frames[current.path] = initial;
        var startTab = null;
        tabs.forEach(function (item) { if (item.path === current.path) { startTab = item; } });
        if (startTab) { bindFrame(initial, startTab); }
    }
    render();
    syncSidebar(current.path);
    try { history.replaceState({ osTab: current.path }, '', current.href); } catch (e) { /* ignore */ }
})();
