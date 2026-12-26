'use strict';

const assert = require('node:assert/strict');
const {test} = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const read = file => fs.readFileSync(path.join(__dirname, '../..', file), 'utf8');
const script = name => read('assets/js/' + name);

function page(data) {
    const listener = {};
    const requests = [];
    const elements = {
        video_data: {textContent: JSON.stringify(data)},
        player_data: {textContent: '{}'},
        config: {textContent: '{"videojs":{}}'},
        player: {querySelector: () => null},
        comments: {innerHTML: '<noscript>Fallback</noscript>'},
    };
    const storage = {save_player_pos: {video: 40}};
    const context = {
        URL, navigator: {}, location: new URL('https://test/watch?v=video'),
        addEventListener: (event, fn) => { listener[event] = fn; },
        document: {getElementById: id => elements[id], querySelector: () => null},
        helpers: {
            storage: {get: key => storage[key], set: (key, value) => { storage[key] = value; }, remove: key => delete storage[key]},
            xhr: (...args) => requests.push(args),
        },
    };
    context.window = context;
    return {context, listener, requests, elements, storage};
}

for (const [name, data, failure] of [
    ['secondary YouTube comments', {comments_enabled: true, params: {comments: ['', 'youtube']}}, 'onNon200'],
    ['exhausted network retries', {comments_enabled: true, params: {comments: ['youtube']}}, 'onTotalFail'],
    ['post comments', {params: {comments: ['youtube']}, base_url: '/api/v1/post/id/comments'}, 'onNon200'],
]) {
    test(name + ' show a localized failure instead of a spinner or undefined', () => {
        const {context, requests, elements} = page({...data, preferences: {}, comments_error_text: 'Cannot fetch'});
        vm.runInNewContext(script('comments.js'), context);
        context.get_youtube_comments();
        requests[0][3][failure]({});
        assert.equal(elements.comments.textContent, 'Cannot fetch');
    });
}

test('non-mix embed uses the current video as continuation without an index', () => {
    const {context, requests, listener} = page({id: 'video', plid: 'PLabc', preferences: {locale: 'en-US'}});
    context.player = {};
    vm.runInNewContext(script('embed.js'), context);
    listener.load();
    assert.equal(new URL(requests[0][1], context.location).searchParams.get('continuation'), 'video');
});

test('unplayable videos never request SponsorBlock segments', () => {
    const {context, requests, listener} = page({});
    context.video_data = {id: 'video', sponsor_block: true, params: {comments: []}};
    vm.runInNewContext(script('watch.js'), context);
    listener.load();
    assert.equal(requests.length, 0);
});

test('live HLS leaves incomplete itag 139 alone and still supports the 140 fallback', () => {
    const context = {TextDecoder, TextEncoder};
    // Exercise the private response filter without fetching a live manifest.
    vm.runInNewContext(script('sabr_player.js').replace('function patchLiveHlsMainManifest(',
        'globalThis.patch = patchLiveHlsMainManifest; function patchLiveHlsMainManifest('), context);
    const data = new TextEncoder().encode('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=50000\n/sgoap/itag%3D139/a\n');
    const format = {itag: 139, audio_channels: 2, mime_type: 'audio/mp4; codecs="mp4a.40.2"'};
    assert.equal(context.patch(data, [format]), data);
    assert.match(new TextDecoder().decode(context.patch(data, [{...format, itag: 140}])), /SAMPLE-RATE=22050/);
});

function playback({sabr = false, query = '', projection, save = true, track = false, live = false} = {}) {
    const data = {
        id: 'video', length_seconds: 100, vr: !!projection, projection_type: projection,
        params: {vr_mode: true, save_player_pos: save, video_start: query ? 10 : 0},
        recommendation_tracking: track, recommendation_csrf_token: 'token', live_now: live,
    };
    const fixture = page(data);
    const {context} = fixture;
    context.location.search = query;
    const noop = () => {};
    const events = new EventTarget();
    const video = {currentTime: 0, readyState: 1, addEventListener: events.addEventListener.bind(events)};
    const projections = [];
    const player = {
        on: video.addEventListener, ready: noop, volume: noop, playbackRate: noop, markers: noop,
        textTracks: () => ({on: noop}), vttThumbnails: noop, crossOrigin: noop,
        vr: options => projections.push(options.projection),
        currentTime: value => value === undefined ? video.currentTime : (video.currentTime = value),
        played: () => video.played,
    };
    context.videojs = Object.assign(() => player, {getComponent: noop, extend: noop, registerComponent: noop});
    const template = read('src/invidious/views/components/player.ecr');
    for (const [, file] of template.matchAll(/src="\/js\/(player|sabr_page_player|player_progress)\.js/g)) {
        if (file === (sabr ? 'player' : 'sabr_page_player')) continue;
        vm.runInNewContext(script(file + '.js'), context);
    }
    if (sabr) context.SABRPagePlayer.attach(video);
    function tick(position, played = position) {
        video.currentTime = position;
        video.played = {length: 1, start: () => 0, end: () => played};
        events.dispatchEvent(new Event('timeupdate'));
    }
    return {...fixture, video, projections, tick};
}

test('VR starts once with the source projection', () => {
    assert.deepEqual(playback({projection: 'EQUIRECTANGULAR'}).projections, ['equirectangular']);
    assert.deepEqual(playback({projection: 'MESH'}).projections, ['EAC']);
});

test('next shortcuts ignore a missing embed handler and still call the watch handler', () => {
    const {context, listener} = playback();
    const event = {target: {tagName: 'VIDEO'}, key: 'MediaTrackNext', preventDefault() {}};
    listener.keydown(event);
    let next = 0;
    context.next_video = () => next++;
    listener.keydown({...event, key: 'N'});
    assert.equal(next, 1);
});

test('all explicit timestamps override saved classic playback time', () => {
    assert.equal(playback().video.currentTime, 40);
    for (const name of ['start', 'time_continue', 't']) {
        assert.equal(playback({query: '?' + name + '=10'}).video.currentTime, 10, name);
    }
});

for (const sabr of [false, true]) {
    test((sabr ? 'SABR' : 'classic') + ' removes a continue-watching card after a seek near the end', () => {
        const {tick, storage} = playback({sabr});
        tick(40);
        assert.equal(storage.continue_watching[0].position, 40);
        tick(95);
        assert.equal(storage.continue_watching.length, 0);
    });
}

test('SABR records played time independently of saving the position', () => {
    const {tick, requests, storage} = playback({sabr: true, track: true, save: false});
    tick(80, 10);
    assert.equal(requests.length, 0);
    tick(90, 20);
    assert.equal(requests.length, 1);
    assert.match(requests[0][1], /action=record_watch/);
    assert.equal(new URLSearchParams(requests[0][2].payload).get('watched_seconds'), '20');
    assert.equal(storage.continue_watching, undefined);
});

test('live SABR videos do not record or save progress', () => {
    const {tick, requests, storage} = playback({sabr: true, live: true, track: true});
    tick(40);
    assert.equal(requests.length, 0);
    assert.equal(storage.continue_watching, undefined);
});
