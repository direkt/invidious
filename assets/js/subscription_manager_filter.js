(function () {
    'use strict';
    var channel = document.getElementById('must-watch-channel');
    if (channel) {
        channel.addEventListener('change', function () {
            channel.form.submit();
        });
    }

    var input = document.getElementById('subscription-manager-filter');
    var list = document.getElementById('subscription-manager-list');
    if (!input || !list) return;
    var rows = list.querySelectorAll('[data-sub-row]');
    var countEl = document.getElementById('subscription-manager-count');

    function apply() {
        var needle = input.value.trim().toLowerCase();
        var shown = 0;
        for (var i = 0; i < rows.length; i++) {
            var match = !needle || rows[i].getAttribute('data-sub-name').indexOf(needle) !== -1;
            rows[i].style.display = match ? '' : 'none';
            if (match) shown++;
        }
        if (countEl) countEl.textContent = shown + ' / ' + rows.length;
    }

    input.addEventListener('input', apply);
    apply();
})();
