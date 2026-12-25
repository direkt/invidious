'use strict';

(function () {
    var container = document.getElementById('continue-watching');
    if (!container) return;

    var maxItems = parseInt(container.getAttribute('data-max') || '8', 10);
    var labelWatching = container.getAttribute('data-label') || 'Continue watching';
    var labelRemove = container.getAttribute('data-remove-label') || 'Remove';

    var entries = helpers.storage.get('continue_watching') || [];
    if (!Array.isArray(entries) || entries.length === 0) return;

    // Filter out entries at/past end-of-video in case duration changed
    entries = entries.filter(function (e) {
        return e && e.id && e.duration && e.position < e.duration - 20;
    });
    if (entries.length === 0) return;

    entries = entries.slice(0, maxItems);

    function formatLength(seconds) {
        seconds = Math.max(0, Math.floor(seconds));
        var h = Math.floor(seconds / 3600);
        var m = Math.floor((seconds % 3600) / 60);
        var s = seconds % 60;
        var pad = function (n) { return n < 10 ? '0' + n : '' + n; };
        return h > 0 ? h + ':' + pad(m) + ':' + pad(s) : m + ':' + pad(s);
    }

    function escapeHTML(str) {
        return String(str)
            .replace(/&/g, '&amp;').replace(/</g, '&lt;')
            .replace(/>/g, '&gt;').replace(/"/g, '&quot;')
            .replace(/'/g, '&#39;');
    }

    function buildCard(entry) {
        var pct = Math.min(100, Math.max(0, (entry.position / entry.duration) * 100));
        var col = document.createElement('div');
        col.className = 'pure-u-1 pure-u-md-1-4';
        var authorHref = entry.ucid ? '/channel/' + encodeURIComponent(entry.ucid) : null;
        var authorMarkup = authorHref
            ? '<a href="' + authorHref + '"><p class="channel-name" dir="auto">' + escapeHTML(entry.author) + '</p></a>'
            : '<p class="channel-name" dir="auto">' + escapeHTML(entry.author) + '</p>';
        col.innerHTML =
            '<div class="h-box">' +
                '<div class="thumbnail">' +
                    '<a tabindex="-1" href="/watch?v=' + encodeURIComponent(entry.id) + '&t=' + Math.floor(entry.position) + '">' +
                        '<img loading="lazy" class="thumbnail" src="/vi/' + encodeURIComponent(entry.id) + '/mqdefault.jpg" alt="" />' +
                        '<div class="continue-watching-progress" style="width:' + pct.toFixed(1) + '%"></div>' +
                    '</a>' +
                    '<div class="top-left-overlay">' +
                        '<button type="button" class="pure-button pure-button-secondary low-profile" ' +
                                'data-continue-remove="' + encodeURIComponent(entry.id) + '" ' +
                                'title="' + escapeHTML(labelRemove) + '">' +
                            '<i class="icon ion-md-close"></i>' +
                        '</button>' +
                    '</div>' +
                    '<div class="bottom-right-overlay">' +
                        '<p class="length">' + formatLength(entry.duration - entry.position) + ' left</p>' +
                    '</div>' +
                '</div>' +
                '<div class="video-card-row">' +
                    '<a href="/watch?v=' + encodeURIComponent(entry.id) + '&t=' + Math.floor(entry.position) + '">' +
                        '<p dir="auto">' + escapeHTML(entry.title) + '</p>' +
                    '</a>' +
                '</div>' +
                '<div class="video-card-row flexible">' +
                    '<div class="flex-left">' + authorMarkup + '</div>' +
                '</div>' +
            '</div>';
        return col;
    }

    var heading = document.createElement('div');
    heading.className = 'h-box';
    heading.innerHTML = '<h3>' + escapeHTML(labelWatching) + '</h3>';
    container.appendChild(heading);

    var grid = document.createElement('div');
    grid.className = 'pure-g';
    entries.forEach(function (e) { grid.appendChild(buildCard(e)); });
    container.appendChild(grid);

    var separator = document.createElement('div');
    separator.className = 'h-box';
    separator.innerHTML = '<hr>';
    container.appendChild(separator);

    container.addEventListener('click', function (ev) {
        var btn = ev.target.closest && ev.target.closest('[data-continue-remove]');
        if (!btn) return;
        ev.preventDefault();
        var id = decodeURIComponent(btn.getAttribute('data-continue-remove'));
        var current = helpers.storage.get('continue_watching') || [];
        current = current.filter(function (e) { return e && e.id !== id; });
        helpers.storage.set('continue_watching', current);
        var card = btn.closest('.pure-u-1');
        if (card && card.parentNode) card.parentNode.removeChild(card);
        if (grid.children.length === 0) container.innerHTML = '';
    });
})();
