'use strict';
var player_data = JSON.parse(document.getElementById('player_data').textContent);
var video_data = JSON.parse(document.getElementById('video_data').textContent);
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
const CONFIG = JSON.parse(document.getElementById('config').textContent);

var options = {
    liveui: true,
    liveTracker: {
        trackingThreshold: 0,
        liveTolerance: 15
    },
    playbackRates: [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0],
    fontPercent: [0.5, 0.75, 1.25, 1.5, 1.75, 2, 3, 4],
    windowOpacity: ['0', '0.5', '1'],
    textOpacity: ['0.5', '1'],
    persistTextTrackSettings: true,
    controlBar: {
        children: [
            'playToggle',
            'seekToLive',
            'volumePanel',
            'currentTimeDisplay',
            'timeDivider',
            'durationDisplay',
            'progressControl',
            'remainingTimeDisplay',
            'Spacer',
            'captionsButton',
            'audioTrackButton',
            'qualitySelector',
            'playbackRateMenuButton',
            'fullscreenToggle'
        ]
    },
    html5: {
        preloadTextTracks: false,
        vhs: {
            overrideNative: true
        }
    }
};

if (player_data.aspect_ratio) {
    options.aspectRatio = player_data.aspect_ratio;
}

var embed_url = new URL(location);
embed_url.searchParams.delete('v');
var short_url = location.origin + '/' + video_data.id + embed_url.search;
embed_url = location.origin + '/embed/' + video_data.id + embed_url.search;

function append_local_param(uri) {
    if (!uri || typeof uri !== 'string') {
        return uri;
    }

    if (uri.includes('local=')) {
        return uri;
    }

    try {
        var parsed = new URL(uri, location.href);
        parsed.searchParams.set('local', 'true');
        return parsed.href;
    } catch (error) {
        var separator = uri.includes('?') ? '&' : '?';
        return uri + separator + 'local=true';
    }
}

function normalize_request_uri(uri) {
    if (!uri) {
        return null;
    }

    if (typeof uri === 'string') {
        return uri;
    }

    if (typeof uri === 'object') {
        if (typeof uri.href === 'string') {
            return uri.href;
        }

        if (typeof uri.toString === 'function') {
            var as_string = uri.toString();

            if (typeof as_string === 'string' && as_string !== '[object Object]') {
                return as_string;
            }
        }
    }

    return null;
}

function rewrite_videoplayback_uri(uri) {
    try {
        var parsed = new URL(uri, location.origin);

        if (!parsed.pathname.includes('/videoplayback')) {
            return append_local_param(uri);
        }

        var existing_host = parsed.searchParams.get('host');
        var preserve_host = existing_host ||
            (parsed.hostname && parsed.hostname !== location.hostname ? parsed.hostname : null);

        var rewritten = new URL(parsed.pathname, location.origin);

        parsed.searchParams.forEach(function (value, name) {
            if (name !== 'local' && name !== 'host') {
                rewritten.searchParams.append(name, value);
            }
        });

        if (preserve_host) {
            rewritten.searchParams.set('host', preserve_host);
        }
        rewritten.searchParams.set('local', 'true');

        return rewritten.href;
    } catch (error) {
        return append_local_param(uri);
    }
}

var save_player_pos_key = 'save_player_pos';
var video_fill_mode_key = 'video_fill_mode';

function should_proxy_request(uri) {
    if (!uri || typeof uri !== 'string') {
        return false;
    }

    if (uri.includes('/videoplayback')) {
        try {
            var parsed = new URL(uri, location.origin);
            var is_local_videoplayback = parsed.origin === location.origin &&
                parsed.pathname.startsWith('/videoplayback');
            var pathname = parsed.pathname || '';
            var is_segment = parsed.searchParams.get('file') === 'seg.ts';
            var has_sequence = parsed.searchParams.has('sq');
            var has_inline_sq = /\/sq\/\d+\//.test(pathname);

            if (is_local_videoplayback && (is_segment || has_sequence || has_inline_sq)) {
                return false;
            }
        } catch (error) {
            if (uri.startsWith(location.origin + '/videoplayback') &&
                (uri.includes('file=seg.ts') || /\/sq\/\d+\//.test(uri))) {
                return false;
            }
        }
    }

    if (uri.includes('local=true')) {
        return true;
    }

    if (player && typeof player.currentSrc === 'function') {
        var current_src = player.currentSrc();

        if (typeof current_src === 'string' && current_src.includes('local=true')) {
            return true;
        }
    }

    return false;
}

function rewrite_request(options) {
    // Only proxy requests that belong to a source already using local playback.
    // Avoid re-proxying live HLS segment URLs that already point at the local
    // /videoplayback endpoint.
    if (!options) {
        return options;
    }

    var uri = normalize_request_uri(options.uri || options.url);
    if (!uri) {
        return options;
    }

    if (!should_proxy_request(uri)) {
        return options;
    }

    uri = (uri.includes('videoplayback')
        ? rewrite_videoplayback_uri(uri)
        : append_local_param(uri));

    if (options.uri) {
        options.uri = uri;
    }
    if (options.url) {
        options.url = uri;
    }

    return options;
}

function get_video_fill_mode() {
    return helpers.storage.get(video_fill_mode_key) === true;
}

function set_video_fill_mode(enabled) {
    helpers.storage.set(video_fill_mode_key, enabled);
}

function apply_video_fill_mode(player, enabled) {
    if (enabled) {
        player.addClass('vjs-video-fill');
    } else {
        player.removeClass('vjs-video-fill');
    }

    var control_bar = player.getChild('controlBar');
    var fill_toggle = control_bar && control_bar.getChild('fillToggle');

    if (fill_toggle && typeof fill_toggle.updateState === 'function') {
        fill_toggle.updateState(enabled);
    }
}

function patch_vtt_thumbnails_plugin(plugin) {
    if (!plugin || plugin._invidious_live_patch_applied) {
        return;
    }

    plugin._invidious_live_patch_applied = true;

    plugin.getTimelineDuration = function () {
        var duration = this.player.duration();
        var seekable = this.player.seekable && this.player.seekable();
        var isLive = this.player.liveTracker && this.player.liveTracker.isLive && this.player.liveTracker.isLive();

        if (seekable && seekable.length > 0 && (isLive || !isFinite(duration))) {
            return seekable.end(seekable.length - 1) - seekable.start(0);
        }

        return duration;
    };

    plugin.updateThumbnailStyle = function (x, width) {
        var duration = this.getTimelineDuration();
        if (!isFinite(duration) || duration <= 0) {
            return this.hideThumbnailHolder();
        }

        var fraction = x / width;
        var time = fraction * duration;

        var currentStyle = this.getStyleForTime(time);

        if (!currentStyle) {
            return this.hideThumbnailHolder();
        }

        var xPos = (1 - (width - x) / width) * width;

        this.thumbnailHolder.style.transform = 'translateX(' + xPos + 'px)';
        this.thumbnailHolder.style.marginLeft = '-' + parseInt(currentStyle.width) / 2 + 'px';

        if (this.lastStyle && this.lastStyle === currentStyle) {
            return;
        }
        this.lastStyle = currentStyle;

        for (var style in currentStyle) {
            if (currentStyle.hasOwnProperty(style)) {
                this.thumbnailHolder.style[style] = currentStyle[style];
            }
        }
    };

    plugin.getSecondsFromTimestamp = function (timestamp) {
        var timestampParts = this.doconstructTimestamp(timestamp);
        return timestampParts.hours * (60 * 60) +
            timestampParts.minutes * 60 +
            timestampParts.seconds +
            timestampParts.milliseconds / 1000;
    };
}

function same_dash_quality_group(first, second) {
    if (!first || !second) {
        return false;
    }

    if (first.height && second.height) {
        return first.height === second.height;
    }

    if (first.bitrate && second.bitrate) {
        return first.bitrate === second.bitrate;
    }

    return false;
}

function update_http_source_selector_menu(player) {
    if (!player) {
        return;
    }
    var control_bar = player.getChild && player.getChild('controlBar');
    var source_button = control_bar && control_bar.getChild && control_bar.getChild('SourceMenuButton');

    if (!source_button) {
        return;
    }

    if (typeof source_button.update === 'function') {
        source_button.update();
    }

    if (Array.isArray(source_button.items)) {
        source_button.items.forEach(function (item) {
            if (item && typeof item.update === 'function') {
                item.update();
            }
        });
    }
}

function dash_option_is_selected(levels, optionLevel, optionIndex) {
    var levelList = Array.from(levels);
    var autoSelected = levelList.length > 0 && levelList.every(function (level) {
        return level.enabled;
    });

    if (optionIndex === levelList.length) {
        return autoSelected;
    }

    if (!optionLevel) {
        return false;
    }

    if (!autoSelected) {
        return levelList.some(function (level) {
            return level.enabled && same_dash_quality_group(level, optionLevel);
        });
    }

    var selectedLevel = levelList[levels.selectedIndex];
    return !!(selectedLevel && same_dash_quality_group(selectedLevel, optionLevel));
}

function set_enabled_dash_quality(levels, targetIndex) {
    var levelList = Array.from(levels);
    var targetLevel = levelList[targetIndex];

    if (!targetLevel) {
        return;
    }

    levelList.forEach(function (level, index) {
        if (same_dash_quality_group(level, targetLevel)) {
            level.enabled = true;
        } else if (!targetLevel.height && !targetLevel.bitrate) {
            level.enabled = (index === targetIndex);
        } else {
            level.enabled = false;
        }
    });
}

function apply_dash_quality_preference(player, preference) {
    if (preference === 'auto') {
        return;
    }

    var levels = player.qualityLevels();
    var indexedLevels = Array.from(levels)
        .map(function (level, index) {
            return {level: level, index: index};
        })
        .filter(function (entry) {
            return Number.isFinite(entry.level.height) || Number.isFinite(entry.level.bitrate);
        })
        .sort(function (a, b) {
            var aValue = Number.isFinite(a.level.height) ? a.level.height : a.level.bitrate;
            var bValue = Number.isFinite(b.level.height) ? b.level.height : b.level.bitrate;
            return aValue - bValue;
        });

    if (!indexedLevels.length) {
        return;
    }

    var targetEntry;

    switch (preference) {
        case 'best':
            targetEntry = indexedLevels[indexedLevels.length - 1];
            break;
        case 'worst':
            targetEntry = indexedLevels[0];
            break;
        default: {
            var targetHeight = parseInt(preference, 10);
            if (!Number.isFinite(targetHeight)) {
                return;
            }

            indexedLevels.forEach(function (entry) {
                if (Number.isFinite(entry.level.height) && entry.level.height <= targetHeight) {
                    targetEntry = entry;
                }
            });

            if (!targetEntry) {
                targetEntry = indexedLevels[0];
            }
        }
    }

    if (!targetEntry) {
        return;
    }

    set_enabled_dash_quality(levels, targetEntry.index);
    update_http_source_selector_menu(player);
}

function patch_http_source_selector_plugin() {
    var MenuItem = videojs.getComponent('MenuItem');
    var SourceMenuItem = videojs.getComponent('SourceMenuItem');
    var SourceMenuButton = videojs.getComponent('SourceMenuButton');

    if (!MenuItem || !SourceMenuItem || !SourceMenuButton || SourceMenuItem.prototype._invidiousPatched) {
        return;
    }

    SourceMenuItem.prototype._invidiousPatched = true;

    SourceMenuItem.prototype.handleClick = function () {
        var selected = this.options_;
        var levels = this.player().qualityLevels();
        var levelList = Array.from(levels);

        MenuItem.prototype.handleClick.call(this);

        if (selected.index === levelList.length) {
            levelList.forEach(function (level) {
                level.enabled = true;
            });
        } else {
            set_enabled_dash_quality(levels, selected.index);
        }

        update_http_source_selector_menu(this.player());
    };

    SourceMenuItem.prototype.update = function () {
        var levels = this.player().qualityLevels();
        var levelList = Array.from(levels);
        var optionLevel = levelList[this.options_.index];
        this.selected(dash_option_is_selected(levels, optionLevel, this.options_.index));
    };

    SourceMenuButton.prototype.createItems = function () {
        var menuItems = [];
        var levels = this.player().qualityLevels();
        var levelList = Array.from(levels);
        var labels = [];

        for (var i = 0; i < levelList.length; i++) {
            var index = levelList.length - (i + 1);
            var level = levelList[index];
            var label = '' + index;
            var sortVal = index;

            if (level.height) {
                label = level.height + 'p';
                sortVal = parseInt(level.height, 10);
            } else if (level.bitrate) {
                label = Math.floor(level.bitrate / 1e3) + ' kbps';
                sortVal = parseInt(level.bitrate, 10);
            }

            if (labels.indexOf(label) >= 0) {
                continue;
            }

            labels.push(label);
            menuItems.push(new SourceMenuItem(this.player_, {
                label: label,
                index: index,
                selected: dash_option_is_selected(levels, level, index),
                sortVal: sortVal
            }));
        }

        if (levelList.length > 1) {
            menuItems.push(new SourceMenuItem(this.player_, {
                label: 'Auto',
                index: levelList.length,
                selected: dash_option_is_selected(levels, null, levelList.length),
                sortVal: 99999
            }));
        }

        menuItems.sort(function (a, b) {
            if (a.options_.sortVal < b.options_.sortVal) {
                return 1;
            } else if (a.options_.sortVal > b.options_.sortVal) {
                return -1;
            } else {
                return 0;
            }
        });

        return menuItems;
    };
}

if (videojs.Vhs) {
    if (!videojs.Vhs.xhr) {
        videojs.Vhs.xhr = {};
    }
    videojs.Vhs.xhr.beforeRequest = rewrite_request;

    // Audio-only mode (listen=1) is bandwidth-cheap, so buffer aggressively
    // to survive short network dropouts. These globals are honored by VHS
    // when it schedules its next segment fetch. Only bump for VOD — live
    // streams must stay near the edge.
    if (video_data && video_data.params && video_data.params.listen && !video_data.live_now) {
        try {
            videojs.Vhs.GOAL_BUFFER_LENGTH = 120;      // default: 30
            videojs.Vhs.MAX_GOAL_BUFFER_LENGTH = 240;  // default: 60
            videojs.Vhs.BUFFER_LOW_WATER_LINE = 10;    // default: 0
            videojs.Vhs.MAX_BUFFER_LOW_WATER_LINE = 60;
        } catch (e) {
            // Older VHS builds may not expose these as settable; ignore.
        }
    }
}

if (!video_data.params.listen) {
    const Button = videojs.getComponent('Button');
    const FillToggle = videojs.extend(Button, {
        constructor: function (player, options) {
            Button.call(this, player, options);
            this.addClass('vjs-fill-toggle');
            this.updateState(get_video_fill_mode());
        },

        handleClick: function () {
            var enabled = !this.player_.hasClass('vjs-video-fill');
            set_video_fill_mode(enabled);
            apply_video_fill_mode(this.player_, enabled);
            this.updateState(enabled);
        },

        updateState: function (enabled) {
            if (enabled) {
                this.addClass('vjs-fill-toggle-enabled');
            } else {
                this.removeClass('vjs-fill-toggle-enabled');
            }
            this.controlText(enabled ? 'Fit video inside player' : 'Fill video frame');
            this.el().setAttribute('title', enabled ? 'Fit video inside player' : 'Fill video frame');
            this.el().setAttribute('aria-pressed', enabled ? 'true' : 'false');
        }
    });

    videojs.registerComponent('fillToggle', FillToggle);
    options.controlBar.children.splice(options.controlBar.children.length - 1, 0, 'fillToggle');
}

// Buffer limits
if (CONFIG.videojs.goal_buffer_length) {
    videojs.Vhs.GOAL_BUFFER_LENGTH = CONFIG.videojs.goal_buffer_length;
}
if (CONFIG.videojs.max_goal_buffer_length) {
    videojs.Vhs.MAX_GOAL_BUFFER_LENGTH = CONFIG.videojs.max_goal_buffer_length;
}

var player = videojs('player', options);

player.ready(function () {
    if (!video_data.params.listen) {
        apply_video_fill_mode(player, get_video_fill_mode());
    }

    if (player.tech_ && player.tech_.vhs && player.tech_.vhs.xhr) {
        player.tech_.vhs.xhr.beforeRequest = rewrite_request;
    }

    if (video_data.live_now) {
        patch_live_dvr_sync(player);
        watch_live_end(player);
    }
});

// Once a livestream ends, YouTube answers every live HLS segment with 403 and
// VHS bounces between renditions forever. After a few consecutive segment
// failures, ask the API whether the stream is still live and reload the page
// (which then serves the finished video) once it is not.
var LIVE_END_ERROR_THRESHOLD = 3;
var LIVE_END_POLL_INTERVAL_MS = 20000;
var LIVE_END_MAX_POLLS = 45;

function watch_live_end(player) {
    var tech = player.tech({ IWillNotUseThisInPlugins: true });
    var vhs = tech && tech.vhs;
    var mpc = vhs && vhs.masterPlaylistController_;
    var segment_loader = mpc && mpc.mainSegmentLoader_;
    if (!segment_loader) {
        return;
    }

    var consecutive_errors = 0;
    var polls = 0;
    var poll_timer = null;

    var stop_polling = function () {
        if (poll_timer) {
            clearTimeout(poll_timer);
            poll_timer = null;
        }
    };

    var poll = function () {
        poll_timer = null;
        if (consecutive_errors < LIVE_END_ERROR_THRESHOLD || polls >= LIVE_END_MAX_POLLS) {
            return;
        }
        polls++;

        var schedule_next = function () {
            if (!poll_timer) poll_timer = setTimeout(poll, LIVE_END_POLL_INTERVAL_MS);
        };

        helpers.xhr('GET', '/api/v1/videos/' + video_data.id + '?fields=liveNow', {}, {
            on200: function (response) {
                if (response && response.liveNow === false) {
                    console.warn('Livestream has ended, reloading...');
                    location.reload();
                } else {
                    schedule_next();
                }
            },
            onNon200: schedule_next,
            onError: schedule_next,
            onTimeout: schedule_next
        });
    };

    segment_loader.on('error', function () {
        consecutive_errors++;
        if (consecutive_errors >= LIVE_END_ERROR_THRESHOLD && !poll_timer && polls < LIVE_END_MAX_POLLS) {
            poll_timer = setTimeout(poll, 0);
        }
    });

    segment_loader.on('appended', function () {
        consecutive_errors = 0;
        polls = 0;
        stop_polling();
    });
}

// With our server-synthesized DVR backfill, VHS buffers a segment near the
// end of the playlist first. It records that segment.start at a small MSE
// time (e.g. 5s), picks it as the sync anchor, and computes expired ~=
// (segmentIndex * targetDuration). seekable then collapses to an inverted
// range and the player can't scrub backward through the DVR window.
//
// Pin playlist.syncInfo to {mediaSequence, time: 0} after every refresh so
// VHS keeps anchoring segment[0] to time 0, and seekable stays
// [0, (segments - 3) * targetDuration].
function patch_live_dvr_sync(player) {
    var tech = player.tech({ IWillNotUseThisInPlugins: true });
    var vhs = tech && tech.vhs;
    var mpc = vhs && vhs.masterPlaylistController_;
    var loader = mpc && mpc.masterPlaylistLoader_;
    if (!loader) {
        return;
    }

    var jumped_to_edge = false;

    var pin_sync_info = function () {
        var media = loader.media && loader.media();
        if (!media || media.endList || !media.segments || !media.segments.length) {
            return;
        }
        var desired_time = 0;
        var desired_seq = media.mediaSequence;
        var cur = media.syncInfo;
        if (!cur || cur.mediaSequence !== desired_seq || cur.time !== desired_time) {
            media.syncInfo = { mediaSequence: desired_seq, time: desired_time };
            var sync_ctrl = mpc.syncController_;
            if (sync_ctrl && typeof sync_ctrl.trigger === 'function') {
                sync_ctrl.trigger('syncinfoupdate');
            }
        }

        // VHS decides the initial buffer position before our syncInfo patch
        // lands, so it starts at time 0 (= oldest synthetic segment). Once
        // syncInfo is pinned, seekable becomes [0, (N-3)*targetDuration];
        // snap to the live edge so playback begins there, not 3600s behind.
        if (!jumped_to_edge) {
            var target_duration = media.targetDuration || 5;
            var live_edge = Math.max(
                0,
                (media.segments.length - 3) * target_duration
            );
            if (live_edge > 30) {
                jumped_to_edge = true;
                var do_seek = function () {
                    try { player.currentTime(live_edge); } catch (e) { /* ignore */ }
                };
                if (player.readyState() >= 1) {
                    do_seek();
                } else {
                    player.one('loadedmetadata', do_seek);
                }
            }
        }
    };

    loader.on('loadedplaylist', pin_sync_info);
    pin_sync_info();
}

player.on('error', function () {
    if (video_data.params.quality === 'dash') return;

    var localNotDisabled = (
        !player.currentSrc().includes('local=true') && !video_data.local_disabled
    );
    var reloadMakesSense = (
        player.error().code === MediaError.MEDIA_ERR_NETWORK ||
        player.error().code === MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED
    );

    if (localNotDisabled) {
        // add local=true to all current sources
        player.src(player.currentSources().map(function (source) {
            source.src = source.src.includes('local=') ? source.src : append_local_param(source.src);
            return source;
        }));
    } else if (reloadMakesSense) {
        setTimeout(function () {
            console.warn('An error occurred in the player, reloading...');

            // After load() all parameters are reset. Save them
            var currentTime = player.currentTime();
            var playbackRate = player.playbackRate();
            var paused = player.paused();

            player.load();

            if (currentTime > 0.5) currentTime -= 0.5;

            player.currentTime(currentTime);
            player.playbackRate(playbackRate);
            if (!paused) player.play();
        }, 5000);
    }
});

if (video_data.params.quality === 'dash') {
    player.reloadSourceOnError({
        errorInterval: 10
    });
}

/**
 * Function for add time argument to url
 *
 * @param {String} url
 * @param {String} [base]
 * @param {'t' | 'start'} param
 * @returns {URL} urlWithTimeArg
 */
function addCurrentTimeToURL(url, base, param = 't') {
    var urlUsed = new URL(url, base);
    urlUsed.searchParams.delete('start');
    var currentTime = Math.ceil(player.currentTime());
    if (currentTime > 0)
        urlUsed.searchParams.set(param, currentTime);
    else if (urlUsed.searchParams.has('t'))
        urlUsed.searchParams.delete('t');
    return urlUsed;
}

/**
 * Global variable to save the last timestamp (in full seconds) at which the external
 * links were updated by the 'timeupdate' callback below.
 *
 * It is initialized to 5s so that the video will always restart from the beginning
 * if the user hasn't really started watching before switching to the other website.
 */
var timeupdate_last_ts = 5;

/**
 * Callback that updates the timestamp on all external links
 */
player.on('timeupdate', function () {
    // Only update once every second
    let current_ts = Math.floor(player.currentTime());
    maybe_record_recommendation_watch();
    if (current_ts != timeupdate_last_ts) timeupdate_last_ts = current_ts;
    else return;

    // YouTube links

    if (!video_data.live_now) {
        let elem_yt_watch = document.getElementById('link-yt-watch');
        if (elem_yt_watch) {
            let base_url_yt_watch = elem_yt_watch.getAttribute('data-base-url');
            elem_yt_watch.href = addCurrentTimeToURL(base_url_yt_watch);
        }

        let elem_yt_embed = document.getElementById('link-yt-embed');
        if (elem_yt_embed) {
            let base_url_yt_embed = elem_yt_embed.getAttribute('data-base-url');
            elem_yt_embed.href = addCurrentTimeToURL(base_url_yt_embed, undefined, 'start');
        }
    }

    // Invidious links

    let domain = window.location.origin;

    let elem_iv_embed = document.getElementById('link-iv-embed');
    if (elem_iv_embed) {
        let base_url_iv_embed = elem_iv_embed.getAttribute('data-base-url');
        elem_iv_embed.href = addCurrentTimeToURL(base_url_iv_embed, domain);
    }

    let elem_iv_other = document.getElementById('link-iv-other');
    if (elem_iv_other) {
        let base_url_iv_other = elem_iv_other.getAttribute('data-base-url');
        elem_iv_other.href = addCurrentTimeToURL(base_url_iv_other, domain);
    }

    let elem_iv_listen = document.getElementById('link-iv-listen');
    if (elem_iv_listen) {
        let base_url_iv_listen = elem_iv_listen.getAttribute('data-base-url');
        elem_iv_listen.href = addCurrentTimeToURL(base_url_iv_listen, domain);
    }
});


var shareOptions = {
    socials: ['fbFeed', 'tw', 'reddit', 'email'],

    get url() {
        return addCurrentTimeToURL(short_url);
    },
    title: player_data.title,
    description: player_data.description,
    image: player_data.thumbnail,
    get embedCode() {
        // Single quotes inside here required. HTML inserted as is into value attribute of input
        return "<iframe id='ivplayer' width='640' height='360' src='" +
            addCurrentTimeToURL(embed_url) + "' style='border:none;'></iframe>";
    }
};

if (location.pathname.startsWith('/embed/')) {
    var overlay_content = '<h1><a rel="noopener noreferrer" target="_blank" href="' + location.origin + '/watch?v=' + video_data.id + '">' + player_data.title + '</a></h1>';
    player.overlay({
        overlays: [
            { start: 'loadstart', content: overlay_content, end: 'playing', align: 'top'},
            { start: 'pause',     content: overlay_content, end: 'playing', align: 'top'}
        ]
    });
}

// Detect mobile users and initialize mobileUi for better UX
// Detection code taken from https://stackoverflow.com/a/20293441

function isMobile() {
  try{ document.createEvent('TouchEvent'); return true; }
  catch(e){ return false; }
}

if (isMobile()) {
    player.mobileUi({ touchControls: { seekSeconds: 5 * player.playbackRate() } });

    var buttons = ['playToggle', 'volumePanel', 'captionsButton'];

    if (!video_data.params.listen && video_data.params.quality === 'dash') buttons.push('audioTrackButton');
    if (video_data.params.listen || video_data.params.quality !== 'dash') buttons.push('qualitySelector');
    if (!video_data.params.listen) buttons.push('fillToggle');

    // Create new control bar object for operation buttons
    const ControlBar = videojs.getComponent('controlBar');
    let operations_bar = new ControlBar(player, {
      children: [],
      playbackRates: [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    });
    buttons.slice(1).forEach(function (child) {operations_bar.addChild(child);});

    // Remove operation buttons from primary control bar
    var primary_control_bar = player.getChild('controlBar');
    buttons.forEach(function (child) {primary_control_bar.removeChild(child);});

    var operations_bar_element = operations_bar.el();
    operations_bar_element.classList.add('mobile-operations-bar');
    player.addChild(operations_bar);

    // Playback menu doesn't work when it's initialized outside of the primary control bar
    var playback_element = document.getElementsByClassName('vjs-playback-rate')[0];
    operations_bar_element.append(playback_element);

    // The share and http source selector element can't be fetched till the players ready.
    player.one('playing', function () {
        var share_element = document.getElementsByClassName('vjs-share-control')[0];
        operations_bar_element.append(share_element);

        if (!video_data.params.listen && video_data.params.quality === 'dash') {
            var http_source_selector = document.getElementsByClassName('vjs-http-source-selector vjs-menu-button')[0];
            operations_bar_element.append(http_source_selector);
        }
    });
}

// Enable VR video support
if (!video_data.params.listen && video_data.vr && video_data.params.vr_mode) {
    player.crossOrigin('anonymous');
    switch (video_data.projection_type) {
        case 'EQUIRECTANGULAR':
            player.vr({projection: 'equirectangular'});
        default: // Should only be 'MESH' but we'll use this as a fallback.
            player.vr({projection: 'EAC'});
    }
}

// Add markers
if (video_data.params.video_start > 0 || video_data.params.video_end > 0) {
    var markers = [{ time: video_data.params.video_start, text: 'Start' }];

    if (video_data.params.video_end < 0) {
        markers.push({ time: video_data.length_seconds - 0.5, text: 'End' });
    } else {
        markers.push({ time: video_data.params.video_end, text: 'End' });
    }

    player.markers({
        onMarkerReached: function (marker) {
            if (marker.text === 'End')
                player.loop() ? player.markers.prev('Start') : player.pause();
        },
        markers: markers
    });

    player.currentTime(video_data.params.video_start);
}

player.volume(video_data.params.volume / 100);
player.playbackRate(video_data.params.speed);

/**
 * Method for getting the contents of a cookie
 *
 * @param {String} name Name of cookie
 * @returns {String|null} cookieValue
 */
function getCookieValue(name) {
    var cookiePrefix = name + '=';
    var matchedCookie = document.cookie.split(';').find(function (item) {return item.includes(cookiePrefix);});
    if (matchedCookie)
        return matchedCookie.replace(cookiePrefix, '');
    return null;
}

/**
 * Method for updating the 'PREFS' cookie (or creating it if missing)
 *
 * @param {number} newVolume New volume defined (null if unchanged)
 * @param {number} newSpeed New speed defined (null if unchanged)
 */
function updateCookie(newVolume, newSpeed) {
    var volumeValue = newVolume !== null ? newVolume : video_data.params.volume;
    var speedValue = newSpeed !== null ? newSpeed : video_data.params.speed;

    var cookieValue = getCookieValue('PREFS');
    var cookieData;

    if (cookieValue !== null) {
        var cookieJson = JSON.parse(decodeURIComponent(cookieValue));
        cookieJson.volume = volumeValue;
        cookieJson.speed = speedValue;
        cookieData = encodeURIComponent(JSON.stringify(cookieJson));
    } else {
        cookieData = encodeURIComponent(JSON.stringify({ 'volume': volumeValue, 'speed': speedValue }));
    }

    // Set expiration in 2 year
    var date = new Date();
    date.setFullYear(date.getFullYear() + 2);

    var ipRegex = /^((\d+\.){3}\d+|[\dA-Fa-f]*:[\d:A-Fa-f]*:[\d:A-Fa-f]+)$/;
    var domainUsed = location.hostname;

    // Fix for a bug in FF where the leading dot in the FQDN is not ignored
    if (domainUsed.charAt(0) !== '.' && !ipRegex.test(domainUsed) && domainUsed !== 'localhost')
        domainUsed = '.' + location.hostname;

    var secure = location.protocol.startsWith("https") ? " Secure;" : "";

    document.cookie = 'PREFS=' + cookieData + '; SameSite=Lax; path=/; domain=' +
        domainUsed + '; expires=' + date.toGMTString() + ';' + secure;

    video_data.params.volume = volumeValue;
    video_data.params.speed = speedValue;
}

player.on('ratechange', function () {
    updateCookie(null, player.playbackRate());
    if (isMobile()) {
        player.mobileUi({ touchControls: { seekSeconds: 5 * player.playbackRate() } });
    }
});

player.on('volumechange', function () {
    updateCookie(Math.ceil(player.volume() * 100), null);
});

player.on('waiting', function () {
    if (player.playbackRate() > 1 && player.liveTracker.isLive() && player.liveTracker.atLiveEdge()) {
        console.info('Player has caught up to source, resetting playbackRate');
        player.playbackRate(1);
    }
});

if (video_data.premiere_timestamp && Math.round(new Date() / 1000) < video_data.premiere_timestamp) {
    player.getChild('bigPlayButton').hide();
}

if (video_data.params.save_player_pos) {
    const url = new URL(location);
    const hasTimeParam = url.searchParams.has('t');
    const rememberedTime = get_video_time();
    let lastUpdated = 0;

    if(!hasTimeParam) {
      if (rememberedTime >= video_data.length_seconds - 20)
        set_seconds_after_start(0);
      else
        set_seconds_after_start(rememberedTime);
    }

    player.on('timeupdate', function () {
        const raw = player.currentTime();
        const time = Math.floor(raw);

        if(lastUpdated !== time && raw <= video_data.length_seconds - 15) {
            save_video_time(time);
            lastUpdated = time;
        }
    });
}
else remove_all_video_times();

if (video_data.params.autoplay) {
    var bpb = player.getChild('bigPlayButton');
    bpb.hide();

    player.ready(function () {
        new Promise(function (resolve, reject) {
            setTimeout(function () {resolve(1);}, 1);
        }).then(function (result) {
            var promise = player.play();

            if (promise !== undefined) {
                promise.then(function () {
                }).catch(function (error) {
                    bpb.show();
                });
            }
        });
    });
}

if (!video_data.params.listen && video_data.params.quality === 'dash') {
    player.httpSourceSelector();
    patch_http_source_selector_plugin();

    if (video_data.params.quality_dash !== 'auto') {
        player.ready(function () {
            var qualityLevels = player.qualityLevels();
            var applyDashQuality = function () {
                apply_dash_quality_preference(player, video_data.params.quality_dash);
            };

            player.on('loadedmetadata', applyDashQuality);
            qualityLevels.on('addqualitylevel', applyDashQuality);
        });
    }
}

var storyboard_src = '/api/v1/storyboards/' + video_data.id + '?height=90';
player.vttThumbnails({
    src: storyboard_src,
    showTimestamp: true
});

player.ready(function () {
    if (player.vttThumbnails && typeof player.vttThumbnails.src === 'function') {
        patch_vtt_thumbnails_plugin(player.vttThumbnails);
    }
});

// Enable annotations
if (!video_data.params.listen && video_data.params.annotations) {
    addEventListener('load', function (e) {
        addEventListener('__ar_annotation_click', function (e) {
            const url = e.detail.url,
                  target = e.detail.target,
                  seconds = e.detail.seconds;
            var path = new URL(url);

            if (path.href.startsWith('https://www.youtube.com/watch?') && seconds) {
                path.search += '&t=' + seconds;
            }

            path = path.pathname + path.search;

            if (target === 'current') {
                location.href = path;
            } else if (target === 'new') {
                open(path, '_blank', 'noopener,noreferrer');
            }
        });

        helpers.xhr('GET', '/api/v1/annotations/' + video_data.id, {
            responseType: 'text',
            timeout: 60000
        }, {
            on200: function (response) {
                var video_container = document.getElementById('player');
                videojs.registerPlugin('youtubeAnnotationsPlugin', youtubeAnnotationsPlugin);
                if (player.paused()) {
                    player.one('play', function (event) {
                        player.youtubeAnnotationsPlugin({ annotationXml: response, videoContainer: video_container });
                    });
                } else {
                    player.youtubeAnnotationsPlugin({ annotationXml: response, videoContainer: video_container });
                }
            }
        });

    });
}

function change_volume(delta) {
    const curVolume = player.volume();
    let newVolume = curVolume + delta;
    newVolume = helpers.clamp(newVolume, 0, 1);
    player.volume(newVolume);
}

function toggle_muted() {
    player.muted(!player.muted());
}

function skip_seconds(delta) {
    const curTime = player.currentTime();
    let newTime = curTime + delta;

    if (player.liveTracker && player.liveTracker.isLive()) {
        var seekable = player.seekable();
        if (seekable && seekable.length > 0) {
            newTime = helpers.clamp(newTime, seekable.start(0), seekable.end(seekable.length - 1));
        }
    } else {
        newTime = helpers.clamp(newTime, 0, player.duration());
    }

    player.currentTime(newTime);
}

function set_seconds_after_start(delta) {
    const start = video_data.params.video_start;
    player.currentTime(start + delta);
}

function save_video_time(seconds) {
    const all_video_times = get_all_video_times();
    all_video_times[video_data.id] = seconds;
    helpers.storage.set(save_player_pos_key, all_video_times);
    update_continue_watching(seconds);
}

function update_continue_watching(seconds) {
    if (!video_data.id || !video_data.length_seconds) return;
    // Skip livestreams and near-complete videos
    if (video_data.live_now) return;
    if (seconds < 5) return;

    var entries = helpers.storage.get('continue_watching') || [];
    if (!Array.isArray(entries)) entries = [];
    // Drop any existing entry for this id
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
    // Cap the list
    if (entries.length > 24) entries.length = 24;
    helpers.storage.set('continue_watching', entries);
}

function get_video_time() {
    return get_all_video_times()[video_data.id] || 0;
}

function get_all_video_times() {
    return helpers.storage.get(save_player_pos_key) || {};
}

function remove_all_video_times() {
    helpers.storage.remove(save_player_pos_key);
}

function set_time_percent(percent) {
    if (player.liveTracker && player.liveTracker.isLive()) {
        var seekable = player.seekable();
        if (seekable && seekable.length > 0) {
            var start = seekable.start(0);
            var end = seekable.end(seekable.length - 1);
            player.currentTime(start + (end - start) * (percent / 100));
        }
    } else {
        player.currentTime(player.duration() * (percent / 100));
    }
}

function play()  { player.play(); }
function pause() { player.pause(); }
function stop()  { player.pause(); player.currentTime(0); }
function toggle_play() { player.paused() ? play() : pause(); }

const toggle_captions = (function () {
    let toggledTrack = null;

    function bindChange(onOrOff) {
        player.textTracks()[onOrOff]('change', function (e) {
            toggledTrack = null;
        });
    }

    // Wrapper function to ignore our own emitted events and only listen
    // to events emitted by Video.js on click on the captions menu items.
    function setMode(track, mode) {
        bindChange('off');
        track.mode = mode;
        setTimeout(function () {
            bindChange('on');
        }, 0);
    }

    bindChange('on');
    return function () {
        if (toggledTrack !== null) {
            if (toggledTrack.mode !== 'showing') {
                setMode(toggledTrack, 'showing');
            } else {
                setMode(toggledTrack, 'disabled');
            }
            toggledTrack = null;
            return;
        }

        // Used as a fallback if no captions are currently active.
        // TODO: Make this more intelligent by e.g. relying on browser language.
        let fallbackCaptionsTrack = null;

        const tracks = player.textTracks();
        for (let i = 0; i < tracks.length; i++) {
            const track = tracks[i];
            if (track.kind !== 'captions') continue;

            if (fallbackCaptionsTrack === null) {
                fallbackCaptionsTrack = track;
            }
            if (track.mode === 'showing') {
                setMode(track, 'disabled');
                toggledTrack = track;
                return;
            }
        }

        // Fallback if no captions are currently active.
        if (fallbackCaptionsTrack !== null) {
            setMode(fallbackCaptionsTrack, 'showing');
            toggledTrack = fallbackCaptionsTrack;
        }
    };
})();

// For real-time updates to captions (if currently showing)
function update_captions() {
    if (document.body.querySelector('.vjs-text-track-cue')) {
        toggle_captions(); toggle_captions();
    }
}

function toggle_fullscreen() {
    // if fullscreen is handled by the browser
    if (document.fullscreenElement === document.querySelector('#player_html5_api')) {
        document.exitFullscreen();
        return;
    }
    // otherwise handle by videojs
    player.isFullscreen() ? player.exitFullscreen() : player.requestFullscreen();
}

function increase_playback_rate(steps) {
    const maxIndex = options.playbackRates.length - 1;
    const curIndex = options.playbackRates.indexOf(player.playbackRate());
    let newIndex = curIndex + steps;
    newIndex = helpers.clamp(newIndex, 0, maxIndex);
    player.playbackRate(options.playbackRates[newIndex]);
}

function increase_caption_size(steps) {
    const maxIndex = options.fontPercent.length - 1;
    const fontPercent = player.textTrackSettings.getValues().fontPercent || 1.25;
    const curIndex = options.fontPercent.indexOf(fontPercent);
    let newIndex = curIndex + steps;
    newIndex = helpers.clamp(newIndex, 0, maxIndex);
    player.textTrackSettings.setValues({ fontPercent: options.fontPercent[newIndex] });
    update_captions();
}

function toggle_caption_window() {
    const numOptions = options.windowOpacity.length;
    const windowOpacity = player.textTrackSettings.getValues().windowOpacity || '0';
    const curIndex = options.windowOpacity.indexOf(windowOpacity);
    const newIndex = (curIndex + 1) % numOptions;
    player.textTrackSettings.setValues({ windowOpacity: options.windowOpacity[newIndex] });
    update_captions();
}

function toggle_caption_opacity() {
    const numOptions = options.textOpacity.length;
    const textOpacity = player.textTrackSettings.getValues().textOpacity || '1';
    const curIndex = options.textOpacity.indexOf(textOpacity);
    const newIndex = (curIndex + 1) % numOptions;
    player.textTrackSettings.setValues({ textOpacity: options.textOpacity[newIndex] });
    update_captions();
}

function toggle_shortcut_help() {
    var existing = document.getElementById('iv-shortcut-help');
    if (existing) { existing.remove(); return; }

    var shortcuts = [
        ['Space / k', 'Play / pause'],
        ['f', 'Fullscreen'],
        ['m', 'Mute'],
        ['c', 'Toggle captions'],
        ['j / l', 'Skip \u221210s / +10s'],
        ['\u2190 / \u2192', 'Skip \u22125s / +5s'],
        ['\u2191 / \u2193', 'Volume up / down'],
        ['0\u20139', 'Jump to 0%\u2013 90%'],
        [', / .', 'Previous / next frame (paused)'],
        ['< / >', 'Slower / faster playback'],
        ['- / =', 'Smaller / larger captions'],
        ['w', 'Toggle caption window'],
        ['o', 'Cycle caption opacity'],
        ['N', 'Next video'],
        ['End', 'Seek to live edge (live only)'],
        ['[ / ]', 'SponsorBlock: mark segment start / end'],
        ['?', 'Toggle this help']
    ];

    var overlay = document.createElement('div');
    overlay.id = 'iv-shortcut-help';
    overlay.setAttribute('role', 'dialog');
    overlay.setAttribute('aria-modal', 'true');
    overlay.setAttribute('aria-label', 'Keyboard shortcuts');

    var rows = shortcuts.map(function (row) {
        return '<tr><th scope="row"><kbd>' + row[0] + '</kbd></th><td>' + row[1] + '</td></tr>';
    }).join('');

    overlay.innerHTML =
        '<div class="iv-shortcut-help-panel">' +
            '<div class="iv-shortcut-help-header">' +
                '<h3>Keyboard shortcuts</h3>' +
                '<button type="button" class="iv-shortcut-help-close" aria-label="Close">\u00d7</button>' +
            '</div>' +
            '<table class="iv-shortcut-help-table"><tbody>' + rows + '</tbody></table>' +
        '</div>';

    overlay.addEventListener('click', function (ev) {
        if (ev.target === overlay || ev.target.classList.contains('iv-shortcut-help-close')) {
            overlay.remove();
        }
    });

    document.body.appendChild(overlay);
}

addEventListener('keydown', function (e) {
    if (e.key === 'Escape') {
        var helpOpen = document.getElementById('iv-shortcut-help');
        if (helpOpen) { helpOpen.remove(); e.preventDefault(); return; }
    }

    if (e.target.tagName.toLowerCase() === 'input') {
        // Ignore input when focus is on certain elements, e.g. form fields.
        return;
    }
    // See https://github.com/ctd1500/videojs-hotkeys/blob/bb4a158b2e214ccab87c2e7b95f42bc45c6bfd87/videojs.hotkeys.js#L310-L313
    const isPlayerFocused = false
        || e.target === document.querySelector('.video-js')
        || e.target === document.querySelector('.vjs-tech')
        || e.target === document.querySelector('.iframeblocker')
        || e.target === document.querySelector('.vjs-control-bar')
        ;
    let action = null;

    const code = e.keyCode;
    const decoratedKey =
        e.key
        + (e.altKey ? '+alt' : '')
        + (e.ctrlKey ? '+ctrl' : '')
        + (e.metaKey ? '+meta' : '')
        ;
    switch (decoratedKey) {
        case ' ':
        case 'k':
        case 'MediaPlayPause':
            action = toggle_play;
            break;

        case 'MediaPlay':  action = play; break;
        case 'MediaPause': action = pause; break;
        case 'MediaStop':  action = stop; break;

        case 'ArrowUp':
            if (isPlayerFocused) action = change_volume.bind(this, 0.1);
            break;
        case 'ArrowDown':
            if (isPlayerFocused) action = change_volume.bind(this, -0.1);
            break;

        case 'm':
            action = toggle_muted;
            break;

        case 'ArrowRight':
        case 'MediaFastForward':
            action = skip_seconds.bind(this, 5 * player.playbackRate());
            break;
        case 'ArrowLeft':
        case 'MediaTrackPrevious':
            action = skip_seconds.bind(this, -5 * player.playbackRate());
            break;
        case 'l':
            action = skip_seconds.bind(this, 10 * player.playbackRate());
            break;
        case 'j':
            action = skip_seconds.bind(this, -10 * player.playbackRate());
            break;

        case '0':
        case '1':
        case '2':
        case '3':
        case '4':
        case '5':
        case '6':
        case '7':
        case '8':
        case '9':
            // Ignore numpad numbers
            if (code > 57) break;

            const percent = (code - 48) * 10;
            action = set_time_percent.bind(this, percent);
            break;

        case 'c': action = toggle_captions; break;
        case 'f': action = toggle_fullscreen; break;

        case 'N':
        case 'MediaTrackNext':
            action = next_video;
            break;
        case 'P':
        case 'MediaTrackPrevious':
            // TODO: Add support to play back previous video.
            break;

        // TODO: More precise step. Now FPS is taken equal to 29.97
        // Common FPS: https://forum.videohelp.com/threads/81868#post323588
        // Possible solution is new HTMLVideoElement.requestVideoFrameCallback() https://wicg.github.io/video-rvfc/
        case ',': action = function () { pause(); skip_seconds(-1/29.97); }; break;
        case '.': action = function () { pause(); skip_seconds( 1/29.97); }; break;

        case 'End':
            if (player.liveTracker && player.liveTracker.isLive()) {
                action = function () { player.liveTracker.seekToLiveEdge(); };
            }
            break;

        case '>': action = increase_playback_rate.bind(this, 1); break;
        case '<': action = increase_playback_rate.bind(this, -1); break;

        case '=': action = increase_caption_size.bind(this, 1); break;
        case '-': action = increase_caption_size.bind(this, -1); break;

        case 'w': action = toggle_caption_window; break;
        case 'o': action = toggle_caption_opacity; break;

        case '?': action = toggle_shortcut_help; break;

        default:
            console.info('Unhandled key down event: %s:', decoratedKey, e);
            break;
    }

    if (action) {
        e.preventDefault();
        action();
    }
}, false);

// Add support for controlling the player volume by scrolling over it. Adapted from
// https://github.com/ctd1500/videojs-hotkeys/blob/bb4a158b2e214ccab87c2e7b95f42bc45c6bfd87/videojs.hotkeys.js#L292-L328
(function () {
    const pEl = document.getElementById('player');

    var volumeHover = false;
    var volumeSelector = pEl.querySelector('.vjs-volume-menu-button') || pEl.querySelector('.vjs-volume-panel');
    if (volumeSelector !== null) {
        volumeSelector.onmouseover = function () { volumeHover = true; };
        volumeSelector.onmouseout = function () { volumeHover = false; };
    }

    function mouseScroll(event) {
        // When controls are disabled, hotkeys will be disabled as well
        if (!player.controls() || !volumeHover) return;

        event.preventDefault();
        var wheelMove = event.wheelDelta || -event.detail;
        var volumeSign = Math.sign(wheelMove);

        change_volume(volumeSign * 0.05); // decrease/increase by 5%
    }

    player.on('mousewheel', mouseScroll);
    player.on('DOMMouseScroll', mouseScroll);
}());

// Since videojs-share can sometimes be blocked, we defer it until last
if (player.share) player.share(shareOptions);

// show the preferred caption by default
if (player_data.preferred_caption_found) {
    player.ready(function () {
        if (!video_data.params.listen && video_data.params.quality === 'dash') {
            // play.textTracks()[0] on DASH mode is showing some debug messages
            player.textTracks()[1].mode = 'showing';
        } else {
            player.textTracks()[0].mode = 'showing';
        }
    });
}

// Safari audio double duration fix
if (navigator.vendor === 'Apple Computer, Inc.' && video_data.params.listen) {
    player.on('loadedmetadata', function () {
        player.on('timeupdate', function () {
            if (player.remainingTime() < player.duration() / 2 && player.remainingTime() >= 2) {
                player.currentTime(player.duration() - 1);
            }
        });
    });
}

// Safari screen timeout on looped video playback fix
if (navigator.vendor === 'Apple Computer, Inc.' && !video_data.params.listen && video_data.params.video_loop) {
    player.loop(false);
    player.ready(function () {
        player.on('ended', function () {
            player.currentTime(0);
            player.play();
        });
    });
}

// Watch on Invidious link
if (location.pathname.startsWith('/embed/')) {
    const Button = videojs.getComponent('Button');
    let watch_on_invidious_button = new Button(player);

    // Create hyperlink for current instance
    var redirect_element = document.createElement('a');
    redirect_element.setAttribute('href', location.pathname.replace('/embed/', '/watch?v='));
    redirect_element.appendChild(document.createTextNode('Invidious'));

    watch_on_invidious_button.el().appendChild(redirect_element);
    watch_on_invidious_button.addClass('watch-on-invidious');

    var cb = player.getChild('ControlBar');
    cb.addChild(watch_on_invidious_button);
}

addEventListener('DOMContentLoaded', function () {
    // Save time during redirection on another instance
    const changeInstanceLink = document.querySelector('#watch-on-another-invidious-instance > a');
    if (changeInstanceLink) changeInstanceLink.addEventListener('click', function () {
        changeInstanceLink.href = addCurrentTimeToURL(changeInstanceLink.href);
    });
});
