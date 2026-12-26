'use strict';

// Both Video.js and the SABR page player expose timeupdate and played ranges.
(function () {
    var recommendation_watch_recorded = false;
    var recommendation_watch_pending = false;
    var recommendation_watch_seconds = 0;

    function maybe_record_recommendation_watch() {
        if (recommendation_watch_pending || !video_data.recommendation_tracking) return;
        if (video_data.live_now || !video_data.length_seconds) return;

        var threshold = Math.min(60, Math.max(15, video_data.length_seconds * 0.2));
        var played = player.played();
        var seconds = 0;
        for (var i = 0; i < played.length; i++) {
            seconds += played.end(i) - played.start(i);
        }
        seconds = Math.min(video_data.length_seconds, Math.floor(seconds));
        if (seconds < threshold || seconds <= recommendation_watch_seconds) return;
        var completed = seconds >= video_data.length_seconds * 0.9;
        if (recommendation_watch_recorded && seconds - recommendation_watch_seconds < 30 && !completed) return;
        // After completion, suppress per-second updates while allowing a final full watch.
        if (recommendation_watch_recorded && completed &&
            recommendation_watch_seconds >= video_data.length_seconds * 0.9 &&
            seconds < video_data.length_seconds && seconds - recommendation_watch_seconds < 30) return;

        recommendation_watch_pending = true;
        var url = '/recommendation_ajax?action=record_watch&redirect=false&id=' +
            encodeURIComponent(video_data.id);
        var payload = 'csrf_token=' + video_data.recommendation_csrf_token +
            '&watched_seconds=' + encodeURIComponent(seconds);

        helpers.xhr('POST', url, {payload: payload}, {
            on200: function () {
                recommendation_watch_pending = false;
                recommendation_watch_recorded = true;
                recommendation_watch_seconds = seconds;
            },
            onNon200: function () {
                recommendation_watch_pending = false;
            },
            onError: function () {
                recommendation_watch_pending = false;
            },
            onTimeout: function () {
                recommendation_watch_pending = false;
            }
        });
    }

    function update_continue_watching(seconds) {
        if (!video_data.id || !video_data.length_seconds) return;
        // Skip livestreams and near-complete videos
        if (video_data.live_now) return;
        if (seconds < 5) return;

        var entries = helpers.storage.get('continue_watching') || [];
        if (!Array.isArray(entries)) entries = [];
        entries = entries.filter(function (e) { return e && e.id !== video_data.id; });
        if (seconds >= video_data.length_seconds - 20) {
            helpers.storage.set('continue_watching', entries);
            return;
        }
        entries.unshift({
            id: video_data.id,
            title: video_data.title || '',
            author: video_data.author || '',
            ucid: video_data.ucid || '',
            duration: video_data.length_seconds,
            position: seconds,
            ts: Math.floor(Date.now() / 1000)
        });
        if (entries.length > 24) entries.length = 24;
        helpers.storage.set('continue_watching', entries);
    }

    var lastPosition = 0;
    player.on('timeupdate', function () {
        maybe_record_recommendation_watch();
        if (!video_data.params.save_player_pos) return;
        var seconds = Math.floor(player.currentTime());
        if (!Number.isFinite(seconds) || lastPosition === seconds) return;
        lastPosition = seconds;
        update_continue_watching(seconds);
    });
})();
