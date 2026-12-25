'use strict';

function toggle_parent(target) {
    var body = target.parentNode.parentNode.children[1];
    if (body.style.display === 'none') {
        target.textContent = '[ − ]';
        body.style.display = '';
    } else {
        target.textContent = '[ + ]';
        body.style.display = 'none';
    }
}

var continue_button = document.getElementById('continue');
if (continue_button) {
    continue_button.onclick = continue_autoplay;
}

var sponsorBlockSegments = [];
var sponsorBlockReady = false;
var sponsorBlockInitialized = false;
var sponsorBlockSkipNotice = document.getElementById('sponsor_block_skip_notice');
var sponsorBlockSkipNoticeTimeout = null;

function hideSponsorBlockSkipNotice() {
    if (sponsorBlockSkipNoticeTimeout) {
        clearTimeout(sponsorBlockSkipNoticeTimeout);
        sponsorBlockSkipNoticeTimeout = null;
    }
    if (sponsorBlockSkipNotice) {
        sponsorBlockSkipNotice.classList.remove('active');
    }
}

function showSponsorBlockSkipNotice(category) {
    if (!sponsorBlockSkipNotice) {
        return;
    }

    var messageTemplate = sponsorBlockSkipNotice.dataset.skipMessage || 'Sponsor segment skipped';
    var message = messageTemplate;

    if (category) {
        message += ' (' + category + ')';
    }

    sponsorBlockSkipNotice.textContent = message;

    var unskipButton = document.createElement('button');
    unskipButton.type = 'button';
    unskipButton.className = 'sponsor-block-unskip';
    unskipButton.textContent = sponsorBlockSkipNotice.dataset.unskipLabel || 'Unskip';
    unskipButton.addEventListener('click', sponsorBlockUnskip);
    sponsorBlockSkipNotice.appendChild(unskipButton);

    sponsorBlockSkipNotice.classList.add('active');

    if (sponsorBlockSkipNoticeTimeout) {
        clearTimeout(sponsorBlockSkipNoticeTimeout);
    }

    // Long enough to reach the Unskip button.
    sponsorBlockSkipNoticeTimeout = setTimeout(hideSponsorBlockSkipNotice, 5000);
}

function next_video() {
    var url = new URL('https://example.com/watch?v=' + video_data.next_video);

    if (video_data.params.autoplay || video_data.params.continue_autoplay)
        url.searchParams.set('autoplay', '1');
    if (video_data.params.listen !== video_data.preferences.listen)
        url.searchParams.set('listen', video_data.params.listen);
    if (video_data.params.speed !== video_data.preferences.speed)
        url.searchParams.set('speed', video_data.params.speed);
    if (video_data.params.local !== video_data.preferences.local)
        url.searchParams.set('local', video_data.params.local);
    url.searchParams.set('continue', '1');

    location.assign(url.pathname + url.search);
}

// The page has no player when the video can't be played (only its error is shown).
var has_player = typeof player !== 'undefined';

function continue_autoplay(event) {
    if (!has_player) return;
    if (event.target.checked) {
        player.on('ended', next_video);
    } else {
        player.off('ended');
    }
}

function setupSponsorBlock(forceRefresh) {
    if (sponsorBlockInitialized) {
        return;
    }

    sponsorBlockInitialized = true;
    // Segments are timed against a finished video, so they mean nothing on a live stream.
    if (!video_data.sponsor_block || video_data.live_now) {
        return;
    }

    var url = '/api/v1/sponsors/' + video_data.id + (forceRefresh ? '?refresh=1' : '');
    helpers.xhr('GET', url, {retries: 3, entity_name: 'sponsor segments'}, {
        on200: function (response) {
            var segments = Array.isArray(response) ? response : response.segments;
            if (!Array.isArray(segments)) {
                return;
            }

            sponsorBlockSegments = [];
            var allowedCategories = Array.isArray(video_data.sponsor_block_categories)
                ? video_data.sponsor_block_categories
                : [];

            segments.forEach(function (segment) {
                if (!segment || !segment.segment || segment.segment.length < 2) {
                    return;
                }

                if (segment.actionType && segment.actionType !== 'skip') {
                    return;
                }

                var category = typeof segment.category === 'string' ? segment.category : '';
                if (allowedCategories.indexOf(category) === -1) {
                    return;
                }

                var start = parseFloat(segment.segment[0]);
                var end = parseFloat(segment.segment[1]);
                if (!isFinite(start) || !isFinite(end) || start < 0 || end <= start) {
                    return;
                }

                sponsorBlockSegments.push({
                    start: start,
                    end: end,
                    category: category
                });
            });

            sponsorBlockSegments.sort(function (segmentA, segmentB) {
                return segmentA.start - segmentB.start;
            });
            sponsorBlockReady = true;
            player.off('timeupdate', sponsorBlockTimeUpdate);
            player.on('timeupdate', sponsorBlockTimeUpdate);
            player.off('seeking', sponsorBlockSeeking);
            player.on('seeking', sponsorBlockSeeking);
            renderSponsorBlockMarkers();
        },
        onNon200: function (xhr) {},
        onError: function (xhr) {},
        onTimeout: function (xhr) {}
    });
}

var sponsorBlockCategoryColors = {
    sponsor: '#00d400',
    selfpromo: '#ffff00',
    interaction: '#cc00ff',
    intro: '#00ffff',
    outro: '#0202ed',
    preview: '#008fd6',
    music_offtopic: '#ff9900',
    filler: '#7300ff'
};

function renderSponsorBlockMarkers() {
    if (!sponsorBlockReady) return;

    // Remove any previous markers (e.g. after a reload that returned nothing)
    var previous = document.querySelectorAll('.vjs-progress-holder .iv-sb-marker');
    for (var i = 0; i < previous.length; i++) previous[i].remove();

    if (sponsorBlockSegments.length === 0) return;

    function draw() {
        var duration = player.duration();
        if (!duration || !isFinite(duration) || duration <= 0) return false;

        var holder = document.querySelector('.vjs-progress-holder');
        if (!holder) return false;

        sponsorBlockSegments.forEach(function (segment) {
            var start = Math.max(0, segment.start);
            var end = Math.min(duration, segment.end);
            if (end <= start) return;

            var marker = document.createElement('div');
            marker.className = 'iv-sb-marker';
            marker.style.left = ((start / duration) * 100).toFixed(3) + '%';
            marker.style.width = (((end - start) / duration) * 100).toFixed(3) + '%';
            marker.style.backgroundColor = sponsorBlockCategoryColors[segment.category] || '#888888';
            marker.title = segment.category;
            holder.appendChild(marker);
        });

        return true;
    }

    if (!draw()) {
        var attempts = 0;
        var handler = function () {
            attempts++;
            if (draw() || attempts > 20) {
                player.off('loadedmetadata', handler);
                player.off('durationchange', handler);
            }
        };
        player.on('loadedmetadata', handler);
        player.on('durationchange', handler);
    }
}

var SPONSOR_BLOCK_SKIP_TOLERANCE = 0.25;
var sponsorBlockLastTime = null;
var sponsorBlockLastSkip = null;
var sponsorBlockSkipTarget = null;
var sponsorBlockUnskipTarget = null;

function sponsorBlockTimeUpdate() {
    if (!video_data.sponsor_block_auto_skip || !sponsorBlockReady || sponsorBlockSegments.length === 0) {
        return;
    }

    var currentTime = player.currentTime();
    if (currentTime === null || isNaN(currentTime)) {
        return;
    }

    var duration = player.duration();
    var hasDuration = isFinite(duration) && duration > 0;

    // A segment the viewer chose to watch is skippable again once playback leaves it.
    sponsorBlockSegments.forEach(function (segment) {
        if (segment.ignored && !sponsorBlockSegmentContains(segment, currentTime)) {
            segment.ignored = false;
        }
    });

    for (var i = 0; i < sponsorBlockSegments.length; i++) {
        var segment = sponsorBlockSegments[i];
        if (segment.ignored) {
            continue;
        }

        // Segments may end slightly past the real duration. Seeking there gets
        // clamped back inside the segment, which would re-trigger the skip on
        // every timeupdate, so clamp the target and treat "already at the
        // target" as done.
        var end = hasDuration ? Math.min(segment.end, duration) : segment.end;
        if (currentTime >= end - SPONSOR_BLOCK_SKIP_TOLERANCE) {
            continue;
        }

        if (currentTime >= segment.start) {
            sponsorBlockLastSkip = {segment: segment, from: currentTime};
            sponsorBlockSkipTarget = end;
            showSponsorBlockSkipNotice(segment.category);
            player.currentTime(end);
        }
        break;
    }

    sponsorBlockLastTime = currentTime;
}

function sponsorBlockSegmentContains(segment, time) {
    return time >= segment.start && time < segment.end;
}

function sponsorBlockIgnoreSegmentsAt(time) {
    sponsorBlockSegments.forEach(function (segment) {
        if (sponsorBlockSegmentContains(segment, time)) {
            segment.ignored = true;
        }
    });
}

// Seeking backwards into a segment (or pressing Unskip) means the viewer wants
// to watch it, so leave it alone until playback moves out of it. Seeking
// forwards into a segment still skips, as that is rarely on purpose.
function sponsorBlockSeeking() {
    if (!video_data.sponsor_block_auto_skip || !sponsorBlockReady) {
        return;
    }

    var target = player.currentTime();
    if (target === null || isNaN(target)) {
        return;
    }

    var isOwnSkip = sponsorBlockSkipTarget !== null && Math.abs(target - sponsorBlockSkipTarget) < 0.5;
    var isUnskip = sponsorBlockUnskipTarget !== null && Math.abs(target - sponsorBlockUnskipTarget) < 0.5;
    var isBackwards = sponsorBlockLastTime !== null && target < sponsorBlockLastTime;
    sponsorBlockSkipTarget = null;
    sponsorBlockUnskipTarget = null;

    if (isUnskip || (!isOwnSkip && isBackwards)) {
        sponsorBlockIgnoreSegmentsAt(target);
    }

    sponsorBlockLastTime = target;
}

function sponsorBlockUnskip() {
    var lastSkip = sponsorBlockLastSkip;
    if (!lastSkip) {
        return;
    }

    sponsorBlockLastSkip = null;
    lastSkip.segment.ignored = true;
    sponsorBlockIgnoreSegmentsAt(lastSkip.from);
    sponsorBlockUnskipTarget = lastSkip.from;
    hideSponsorBlockSkipNotice();
    player.currentTime(lastSkip.from);
}

function get_playlist(plid) {
    var playlist = document.getElementById('playlist');

    playlist.innerHTML = spinnerHTMLwithHR;

    var plid_url;
    if (plid.startsWith('RD')) {
        plid_url = '/api/v1/mixes/' + plid +
            '?continuation=' + video_data.id +
            '&format=html&hl=' + video_data.preferences.locale;
    } else {
        plid_url = '/api/v1/playlists/' + plid +
            '?index=' + video_data.index +
            '&continuation=' + video_data.id +
            '&format=html&hl=' + video_data.preferences.locale;
    }

    if (video_data.params.listen) {
        plid_url += '&listen=1'
    }

    helpers.xhr('GET', plid_url, {retries: 5, entity_name: 'playlist'}, {
        on200: function (response) {
            playlist.innerHTML = response.playlistHtml;

            if (!response.nextVideo || !has_player) return;

            var nextVideo = document.getElementById(response.nextVideo);
            nextVideo.parentNode.parentNode.scrollTop = nextVideo.offsetTop;

            player.on('ended', function () {
                var url = new URL('https://example.com/watch?v=' + response.nextVideo);

                url.searchParams.set('list', plid);
                if (!plid.startsWith('RD'))
                    url.searchParams.set('index', response.index);
                if (video_data.params.autoplay || video_data.params.continue_autoplay)
                    url.searchParams.set('autoplay', '1');
                if (video_data.params.listen !== video_data.preferences.listen)
                    url.searchParams.set('listen', video_data.params.listen);
                if (video_data.params.speed !== video_data.preferences.speed)
                    url.searchParams.set('speed', video_data.params.speed);
                if (video_data.params.local !== video_data.preferences.local)
                    url.searchParams.set('local', video_data.params.local);

                location.assign(url.pathname + url.search);
            });
        },
        onNon200: function (xhr) {
            playlist.innerHTML = '';
            document.getElementById('continue').style.display = '';
        },
        onError: function (xhr) {
            playlist.innerHTML = spinnerHTMLwithHR;
        },
        onTimeout: function (xhr) {
            playlist.innerHTML = spinnerHTMLwithHR;
        }
    });
}

if (video_data.play_next && has_player) {
    player.on('ended', function () {
        var url = new URL('https://example.com/watch?v=' + video_data.next_video);

        if (video_data.params.autoplay || video_data.params.continue_autoplay)
            url.searchParams.set('autoplay', '1');
        if (video_data.params.listen !== video_data.preferences.listen)
            url.searchParams.set('listen', video_data.params.listen);
        if (video_data.params.speed !== video_data.preferences.speed)
            url.searchParams.set('speed', video_data.params.speed);
        if (video_data.params.local !== video_data.preferences.local)
            url.searchParams.set('local', video_data.params.local);
        url.searchParams.set('continue', '1');

        location.assign(url.pathname + url.search);
    });
}

addEventListener('load', function (e) {
    if (video_data.plid)
        get_playlist(video_data.plid);

    setupSponsorBlock();
    if (!video_data.comments_enabled && video_data.params.comments.includes("youtube")) {
        return;
    }

    if (video_data.params.comments[0] === 'youtube') {
        get_youtube_comments();
    } else if (video_data.params.comments[1] === 'youtube') {
        get_youtube_comments();
    }
});
