/* Keep a minimized portal tab inside the shell: hide chrome and restore embed=1. */
(function () {
    'use strict';
    if (window.self === window.top) { return; }
    try { document.documentElement.classList.add('os-in-frame'); } catch (e) { /* ignore */ }
    try {
        var framed = new URL(location.href);
        if (framed.searchParams.get('embed') !== '1' && !/\/login\/?$/.test(framed.pathname)) {
            framed.searchParams.set('embed', '1');
            location.replace(framed.toString());
            return;
        }
    } catch (e2) { /* ignore */ }
    var keepAlive = /\/(web-dialer|dialer)(\/|$)/.test(location.pathname);
    window.osTabParked = false;
    var rawInterval = window.setInterval.bind(window);
    window.setInterval = function (fn, ms) {
        if (typeof fn !== 'function') { return rawInterval.apply(window, arguments); }
        var rest = Array.prototype.slice.call(arguments, 2);
        return rawInterval(function () {
            if (window.osTabParked && !keepAlive) { return; }
            fn.apply(window, rest);
        }, ms);
    };
    window.addEventListener('message', function (ev) {
        if (ev.origin !== location.origin || !ev.data || ev.data.osTab == null) { return; }
        window.osTabParked = ev.data.osTab === 'park' && !keepAlive;
    });
})();
