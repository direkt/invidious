'use strict';

(function () {
    var subscribe = document.getElementById('subscribe');
    var data = subscribe.dataset;
    var star = document.getElementById('must-watch');
    var subscribed = subscribe.dataset.type === 'unsubscribe';
    var starred = star && star.getAttribute('aria-pressed') === 'true';

    function render() {
        subscribe.dataset.type = subscribed ? 'unsubscribe' : 'subscribe';
        subscribe.querySelector('b').textContent =
            (subscribed ? data.unsubscribe : data.subscribe) + ' | ' + data.count;
        if (!star) return;

        var label = subscribed ? star.dataset.label : star.dataset.combined;
        star.setAttribute('aria-pressed', String(starred));
        star.classList.toggle('pure-button-primary', starred);
        star.classList.toggle('pure-button-secondary', !starred);
        star.querySelector('i').className = 'icon ' + (starred ? 'ion-md-star' : 'ion-md-star-outline');
        star.querySelector('span').textContent = label;
        star.title = starred ? star.dataset.remove : label;
    }

    function setBusy(busy) {
        subscribe.disabled = busy;
        if (star) star.disabled = busy;
    }

    function failed() {
        setBusy(false);
        window.alert(data.error);
    }

    function update(action, nextSubscribed, nextStarred) {
        if (subscribe.disabled) return;
        setBusy(true);
        var url = '/subscription_ajax?action=' + action + '&redirect=false&c=' + encodeURIComponent(data.ucid);
        helpers.xhr('POST', url, {payload: 'csrf_token=' + encodeURIComponent(subscribe.form.elements.csrf_token.value), timeout: 30000}, {
            on200: function () {
                subscribed = nextSubscribed;
                starred = nextStarred;
                render();
                setBusy(false);
            },
            onNon200: failed,
            onTimeout: failed,
            onError: failed
        });
    }

    subscribe.form.onsubmit = function (event) {
        event.preventDefault();
        update(subscribed ? 'remove_subscriptions' : 'create_subscription_to_channel', !subscribed, false);
    };

    if (star) {
        star.form.onsubmit = function (event) {
            event.preventDefault();
            update(starred ? 'remove_must_watch' : 'add_must_watch', true, !starred);
        };
    }
})();
