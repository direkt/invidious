(function () {
    'use strict';
    var link = document.getElementById('for_you_refresh');
    if (link) {
        link.addEventListener('click', function () {
            link.classList.add('is-refreshing');
        });
    }
})();
