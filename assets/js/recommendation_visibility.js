(function () {
    'use strict';
    if (!window.IntersectionObserver) return;

    var data = document.getElementById('watched_data');
    var token = data && JSON.parse(data.textContent).csrf_token;
    if (!token) return;

    // Require a continuous second with at least half the card in a visible
    // tab. Batch confirmations and count each card at most once per page.
    var timers = new Map();
    var confirmed = new WeakSet();
    var pending = [];
    var flushTimer;
    function send() {
        flushTimer = null;
        while (pending.length) {
            var ids = pending.splice(0, 50);
            helpers.xhr('POST', '/recommendation_ajax?action=visible&redirect=false', {
                payload: 'csrf_token=' + token + '&ids=' + encodeURIComponent(ids.join(','))
            }, {});
        }
    }
    function cancel(card) {
        clearTimeout(timers.get(card));
        timers.delete(card);
    }
    var observer = new window.IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
            var card = entry.target;
            cancel(card);
            if (confirmed.has(card) || document.hidden || !entry.isIntersecting || entry.intersectionRatio < 0.5) return;
            timers.set(card, setTimeout(function () {
                timers.delete(card);
                if (document.hidden || card.hidden) return;
                confirmed.add(card);
                observer.unobserve(card);
                pending.push(card.dataset.videoId);
                if (!flushTimer) flushTimer = setTimeout(send, 300);
            }, 1000));
        });
    }, {threshold: 0.5});

    var cards = document.querySelectorAll('.recommendation-card[data-video-id]');
    function observe() {
        observer.disconnect();
        timers.forEach(function (_, card) { cancel(card); });
        if (!document.hidden) cards.forEach(function (card) { if (!confirmed.has(card)) observer.observe(card); });
    }
    document.addEventListener('visibilitychange', observe);
    observe();
})();
