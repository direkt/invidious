'use strict';

(function () {
    var KEY = 'watch_later';
    var MAX_ENTRIES = 200;

    function read() {
        var entries = helpers.storage.get(KEY) || [];
        return Array.isArray(entries) ? entries : [];
    }

    function write(entries) {
        if (entries.length > MAX_ENTRIES) entries.length = MAX_ENTRIES;
        helpers.storage.set(KEY, entries);
    }

    function has(id) {
        return read().some(function (e) { return e && e.id === id; });
    }

    function add(entry) {
        if (!entry || !entry.id) return false;
        var entries = read().filter(function (e) { return e && e.id !== entry.id; });
        entries.unshift({
            id: entry.id,
            title: entry.title || '',
            author: entry.author || '',
            ucid: entry.ucid || '',
            duration: Number(entry.duration) || 0,
            ts: Math.floor(Date.now() / 1000)
        });
        write(entries);
        return true;
    }

    function remove(id) {
        write(read().filter(function (e) { return e && e.id !== id; }));
    }

    function toggle(entry) {
        if (!entry || !entry.id) return false;
        if (has(entry.id)) { remove(entry.id); return false; }
        add(entry); return true;
    }

    function updateButtonState(btn) {
        if (!btn) return;
        var id = btn.getAttribute('data-watch-later-id');
        if (!id) return;
        var saved = has(id);
        btn.setAttribute('aria-pressed', saved ? 'true' : 'false');
        var icon = btn.querySelector('i.icon');
        if (icon) {
            icon.classList.toggle('ion-md-bookmark', saved);
            icon.classList.toggle('ion-md-bookmark-outline', !saved);
        }
        var label = btn.getAttribute(saved ? 'data-label-saved' : 'data-label-save');
        if (label) btn.setAttribute('title', label);
    }

    function refreshAllButtons() {
        var btns = document.querySelectorAll('[data-watch-later-id]');
        for (var i = 0; i < btns.length; i++) updateButtonState(btns[i]);
    }

    document.addEventListener('click', function (ev) {
        var btn = ev.target.closest && ev.target.closest('[data-watch-later-id]');
        if (!btn) return;
        ev.preventDefault();
        toggle({
            id: btn.getAttribute('data-watch-later-id'),
            title: btn.getAttribute('data-watch-later-title') || '',
            author: btn.getAttribute('data-watch-later-author') || '',
            ucid: btn.getAttribute('data-watch-later-ucid') || '',
            duration: parseInt(btn.getAttribute('data-watch-later-duration') || '0', 10)
        });
        refreshAllButtons();
    });

    // Initial pass so server-rendered buttons get the right icon.
    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', refreshAllButtons);
    } else {
        refreshAllButtons();
    }

    // Expose a minimal API for other scripts (e.g. player.js).
    window.InvidiousWatchLater = {
        has: has,
        add: add,
        remove: remove,
        toggle: toggle,
        refresh: refreshAllButtons
    };

    // Render function for the dedicated /watch_later page.
    var listContainer = document.getElementById('watch-later-list');
    if (!listContainer) return;

    var emptyLabel = listContainer.getAttribute('data-empty-label') || 'Your watch-later list is empty.';
    var removeLabel = listContainer.getAttribute('data-remove-label') || 'Remove';
    var clearLabel = listContainer.getAttribute('data-clear-label') || 'Clear all';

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

    function render() {
        listContainer.innerHTML = '';
        var entries = read();
        if (entries.length === 0) {
            var empty = document.createElement('p');
            empty.textContent = emptyLabel;
            listContainer.appendChild(empty);
            return;
        }

        var clearBtn = document.createElement('button');
        clearBtn.type = 'button';
        clearBtn.className = 'pure-button pure-button-secondary';
        clearBtn.textContent = clearLabel;
        clearBtn.addEventListener('click', function () {
            write([]);
            render();
            refreshAllButtons();
        });
        listContainer.appendChild(clearBtn);

        var grid = document.createElement('div');
        grid.className = 'pure-g';

        entries.forEach(function (entry) {
            var authorHref = entry.ucid ? '/channel/' + encodeURIComponent(entry.ucid) : null;
            var authorMarkup = authorHref
                ? '<a href="' + authorHref + '"><p class="channel-name" dir="auto">' + escapeHTML(entry.author) + '</p></a>'
                : '<p class="channel-name" dir="auto">' + escapeHTML(entry.author) + '</p>';
            var col = document.createElement('div');
            col.className = 'pure-u-1 pure-u-md-1-4';
            col.innerHTML =
                '<div class="h-box">' +
                    '<div class="thumbnail">' +
                        '<a tabindex="-1" href="/watch?v=' + encodeURIComponent(entry.id) + '">' +
                            '<img loading="lazy" class="thumbnail" src="/vi/' + encodeURIComponent(entry.id) + '/mqdefault.jpg" alt="" />' +
                        '</a>' +
                        '<div class="top-left-overlay">' +
                            '<button type="button" class="pure-button pure-button-secondary low-profile" ' +
                                    'data-watch-later-remove="' + encodeURIComponent(entry.id) + '" ' +
                                    'title="' + escapeHTML(removeLabel) + '">' +
                                '<i class="icon ion-md-close"></i>' +
                            '</button>' +
                        '</div>' +
                        (entry.duration ? '<div class="bottom-right-overlay"><p class="length">' + formatLength(entry.duration) + '</p></div>' : '') +
                    '</div>' +
                    '<div class="video-card-row">' +
                        '<a href="/watch?v=' + encodeURIComponent(entry.id) + '">' +
                            '<p dir="auto">' + escapeHTML(entry.title) + '</p>' +
                        '</a>' +
                    '</div>' +
                    '<div class="video-card-row flexible">' +
                        '<div class="flex-left">' + authorMarkup + '</div>' +
                    '</div>' +
                '</div>';
            grid.appendChild(col);
        });

        listContainer.appendChild(grid);
    }

    listContainer.addEventListener('click', function (ev) {
        var btn = ev.target.closest && ev.target.closest('[data-watch-later-remove]');
        if (!btn) return;
        ev.preventDefault();
        var id = decodeURIComponent(btn.getAttribute('data-watch-later-remove'));
        remove(id);
        render();
        refreshAllButtons();
    });

    render();
})();
