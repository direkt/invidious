'use strict';
var notification_data = JSON.parse(document.getElementById('notification_data').textContent);

/** Identity of the tab currently holding the stream. */
const STORAGE_KEY_STREAM = 'stream';
/** Number of notifications. May be increased or reset */
const STORAGE_KEY_NOTIF_COUNT = 'notification_count';

var notifications, delivered;
var notification_page = {};
var notifications_mock = { close: function () { } };

var reconnect_delay = 1000;

function reconnect_notifications(page, owner) {
    if (!page || page !== notification_page || notifications !== owner) return;
    notifications = notifications_mock;
    setTimeout(function () {
        if (page === notification_page && notifications === notifications_mock) get_subscriptions();
    }, reconnect_delay);
    reconnect_delay = Math.min(reconnect_delay * 2, 60000);
}

function get_subscriptions() {
    var page = notification_page;
    function retry() { reconnect_notifications(page, notifications_mock); }
    helpers.xhr('GET', '/api/v1/auth/subscriptions', {
        retries: 5,
        entity_name: 'subscriptions'
    }, {
        onNon200: retry,
        onTotalFail: retry,
        on200: function (subscriptions) {
            if (page && page === notification_page) create_notification_stream(subscriptions);
        }
    });
}

function create_notification_stream(subscriptions) {
    // sse.js can't be replaced to EventSource in place as it lack support of payload and headers
    // see https://developer.mozilla.org/en-US/docs/Web/API/EventSource/EventSource
    notifications = new SSE(
        '/api/v1/auth/notifications', {
            payload: 'topics=' + subscriptions.map(function (subscription) { return subscription.authorId; }).join(','),
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' }
        });
    delivered = [];

    var start_time = Math.round(new Date() / 1000);

    notifications.onmessage = function (event) {
        if (!event.id) return;

        var notification = JSON.parse(event.data);
        console.info('Got notification:', notification);

        // Ignore not actual and delivered notifications
        if (start_time > notification.published || delivered.includes(notification.videoId)) return;

        delivered.push(notification.videoId);

        let notification_count = helpers.storage.get(STORAGE_KEY_NOTIF_COUNT) || 0;
        notification_count++;
        helpers.storage.set(STORAGE_KEY_NOTIF_COUNT, notification_count);

        update_ticker_count();

        // permission for notifications handled on settings page. JS handler is in handlers.js
        if (window.Notification && Notification.permission === 'granted') {
            var notification_text = notification.liveNow ? notification_data.live_now_text : notification_data.upload_text;
            notification_text = notification_text.replace('`x`', notification.author);

            var system_notification = new Notification(notification_text, {
                body: notification.title,
                icon: '/ggpht' + new URL(notification.authorThumbnails[2].url).pathname,
                img: '/ggpht' + new URL(notification.authorThumbnails[4].url).pathname
            });

            system_notification.onclick = function (e) {
                open('/watch?v=' + notification.videoId, '_blank');
            };
        }
    };

    var stream = notifications;
    var page = notification_page;
    function retry() { reconnect_notifications(page, stream); }
    stream.addEventListener('error', retry);
    stream.addEventListener('readystatechange', function (event) {
        if (event.readyState === stream.CLOSED) retry();
        if (notifications === stream && event.readyState === stream.OPEN) reconnect_delay = 1000;
    });

    notifications.stream();
}

function update_ticker_count() {
    var notification_ticker = document.getElementById('notification_ticker');

    const notification_count = helpers.storage.get(STORAGE_KEY_NOTIF_COUNT) || 0;
    if (notification_count > 0) {
        notification_ticker.innerHTML =
            '<span id="notification_count">' + notification_count + '</span> <i class="icon ion-ios-notifications"></i>';
    } else {
        notification_ticker.innerHTML =
            '<i class="icon ion-ios-notifications-outline"></i>';
    }
}

function start_stream_if_needed() {
    var page = notification_page;
    // random wait for other tabs set 'stream' flag
    setTimeout(function () {
        if (!page || page !== notification_page || notifications || page.waiting) return;
        function start() {
            page.owner = Math.random().toString(36).slice(2);
            helpers.storage.set(STORAGE_KEY_STREAM, page.owner);
            notifications = notifications_mock;
            get_subscriptions();
        }

        // The storage flag alone cannot arbitrate simultaneous readers.
        if (navigator.locks) {
            page.waiting = true;
            navigator.locks.request('invidious-notifications', {mode: 'exclusive'}, function (lock) {
                if (!lock || page !== notification_page) return;
                return new Promise(function (release) {
                    page.release = release;
                    start();
                });
            }).catch(function () {
                page.waiting = false;
                if (page === notification_page && !helpers.storage.get(STORAGE_KEY_STREAM)) start();
            });
        } else if (!helpers.storage.get(STORAGE_KEY_STREAM)) {
            start();
        }
    }, Math.random() * 1000 + 50); // [0.050 .. 1.050) second
}


addEventListener('storage', function (e) {
    if (e.key === STORAGE_KEY_NOTIF_COUNT)
        update_ticker_count();

    if (e.key !== STORAGE_KEY_STREAM || !notification_page) return;
    var owner = helpers.storage.get(STORAGE_KEY_STREAM);
    if (!owner) {
        if (notifications) helpers.storage.set(STORAGE_KEY_STREAM, notification_page.owner);
        else start_stream_if_needed();
    } else if (notifications && !notification_page.release && owner !== notification_page.owner) {
        // Without Web Locks two tabs can both start. The last storage write
        // wins. Detach stale callbacks before closing the losing connection.
        var stream = notifications;
        notifications = null;
        notification_page = {};
        stream.close();
    }
});

addEventListener('load', function () {
    var notification_count_el = document.getElementById('notification_count');
    var notification_count = notification_count_el ? parseInt(notification_count_el.textContent) : 0;
    helpers.storage.set(STORAGE_KEY_NOTIF_COUNT, notification_count);

    if (helpers.storage.get(STORAGE_KEY_STREAM))
        helpers.storage.remove(STORAGE_KEY_STREAM);
    start_stream_if_needed();
});

// Release the connection on navigation, including back/forward cache entries.
// Detach first so aborting the stream cannot schedule a reconnect.
addEventListener('pagehide', function () {
    var page = notification_page;
    notification_page = null;
    if (page && page.release) page.release();
    var stream = notifications;
    notifications = null;
    if (stream) {
        if (page && helpers.storage.get(STORAGE_KEY_STREAM) === page.owner)
            helpers.storage.remove(STORAGE_KEY_STREAM);
        stream.close();
    }
});

addEventListener('pageshow', function (event) {
    if (!event.persisted) return;
    notification_page = {};
    start_stream_if_needed();
});
