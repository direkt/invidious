(function () {
    'use strict';
    var indicators = document.querySelectorAll('.watched-indicator');
    if (!indicators.length) return;

    var times = helpers.storage.get('save_player_pos') || {};
    indicators.forEach(function (indicator) {
        var watched_part = times[indicator.dataset.id];
        var total = parseInt(indicator.dataset.length, 10);
        if (watched_part === undefined) {
            watched_part = total;
        }
        var percentage = Math.round((watched_part / total) * 100);

        if (percentage < 5) {
            percentage = 5;
        }
        if (percentage > 90) {
            percentage = 100;
        }

        indicator.style.width = percentage + '%';
    });
})();
