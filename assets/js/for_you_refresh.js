(function () {
    'use strict';
    var link = document.getElementById('for_you_refresh');
    if (link) {
        link.addEventListener('click', function () {
            link.classList.add('is-refreshing');
        });
    }

    // Pin the feed generation in the address bar. Without it, Back or reload
    // after watching a video rebuilds the feed, and the rebuild excludes every
    // video already shown. This also drops `refresh=1` so a reload after
    // Refresh doesn't rebuild again.
    var header = document.querySelector('[data-canonical-url]');
    var canonical = header && header.getAttribute('data-canonical-url');
    if (!canonical || !window.history || !window.history.replaceState) return;
    try {
        var target = new URL(canonical, location.href);
        if (target.origin !== location.origin || target.pathname !== '/feed/for_you') return;
        var current = new URL(location.href);
        if (current.search !== target.search) {
            window.history.replaceState(window.history.state, '', target.pathname + target.search + current.hash);
        }
    } catch (e) {
        // URL unsupported: keep the address as is.
    }
})();
