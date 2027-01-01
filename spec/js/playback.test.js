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
    const mocks = context.helpers;
    delete context.helpers;
    Object.assign(context, {NodeList: class {}, HTMLDetailsElement: class {}});
    vm.runInNewContext(script('_helpers.js'), context);
    Object.assign(context.helpers, mocks);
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

function playback({position = 40, sabr = false, query = '', projection, save = true, track = false, live = false, quality} = {}) {
    const data = {
        id: 'video', length_seconds: 100, vr: !!projection, projection_type: projection,
        params: {quality, vr_mode: true, save_player_pos: save, video_start: query ? 10 : 0},
        recommendation_tracking: track, recommendation_csrf_token: 'token', live_now: live,
    };
    const fixture = page(data);
    const {context} = fixture;
    fixture.storage.save_player_pos.video = position;
    context.location.search = query;
    const noop = () => {};
    const events = new EventTarget();
    const video = {currentTime: 0, readyState: 1, addEventListener: events.addEventListener.bind(events)};
    const projections = [];
    const player = {
        reloadSourceOnError: noop, httpSourceSelector: noop,
        on: video.addEventListener, ready: noop, volume: noop, playbackRate: noop, markers: noop,
        textTracks: () => ({on: noop}), vttThumbnails: noop, crossOrigin: noop,
        vr: options => projections.push(options.projection),
        currentTime: value => value === undefined ? video.currentTime : (video.currentTime = value),
        played: () => video.played,
    };
    const components = {};
    context.videojs = Object.assign(() => player, {
        getComponent: noop, extend: (_, component) => component,
        registerComponent: (key, component) => { components[key] = component; },
    });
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
    return {...fixture, video, projections, tick, components, events};
}

test('DASH retries only the latest pending seek once and cancels on completion or teardown', () => {
    const {context, events, video} = playback({quality: 'dash'});
    const timers = new Set();
    context.setTimeout = fn => { timers.add(fn); return fn; };
    context.clearTimeout = fn => timers.delete(fn);
    const retries = [];
    context.player.tech_ = {vhs: {setCurrentTime: time => retries.push(time)}};
    context.player.seeking = () => true;
    context.player.readyState = () => 1;
    const emit = name => events.dispatchEvent(new Event(name));

    emit('seeking');
    video.currentTime = 7100;
    emit('seeking');
    assert.equal(timers.size, 1);
    const [retry] = timers;
    timers.delete(retry);
    retry();
    assert.deepEqual(retries, [7100]);
    assert.equal(timers.size, 0);

    for (const event of ['seeked', 'loadstart', 'error', 'dispose']) {
        emit('seeking');
        emit(event);
        assert.equal(timers.size, 0);
    }
});

test('the fullscreen shortcut exits native fullscreen before using Video.js', () => {
    const {context, listener, video} = playback();
    const calls = [];
    context.document.fullscreenElement = video;
    context.document.querySelector = selector => selector === '#player_html5_api' ? video : null;
    context.document.exitFullscreen = () => calls.push('native');
    context.player.isFullscreen = () => false;
    context.player.requestFullscreen = () => calls.push('videojs');
    const event = {target: {tagName: 'VIDEO'}, key: 'f', preventDefault() {}};
    listener.keydown(event);
    context.document.fullscreenElement = null;
    listener.keydown(event);
    assert.deepEqual(calls, ['native', 'videojs']);
});

test('MediaStop pauses and rewinds without replacing the browser stop function', () => {
    const {context, listener, video} = playback();
    let paused = false;
    context.player.pause = () => { paused = true; };
    video.currentTime = 30;
    listener.keydown({target: {tagName: 'VIDEO'}, key: 'MediaStop', preventDefault() {}});
    assert.equal(paused, true);
    assert.equal(video.currentTime, 0);
    assert.equal(context.stop, undefined);
});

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

test('finished videos restart while an unfinished video resumes', () => {
    assert.equal(playback({position: 95}).video.currentTime, 0);
    assert.equal(playback({position: 60}).video.currentTime, 60);
});

test('relative and external links follow backward seeks and clear stale timestamps', () => {
    const {elements, tick} = playback();
    const embed = elements['link-iv-embed'] = {getAttribute: () => '/embed/video?start=50'};
    const watch = elements['link-yt-watch'] = {getAttribute: () => 'https://youtube.com/watch?v=video&t=50'};
    for (const time of [60, 15, 0]) {
        tick(time);
        for (const link of [embed, watch]) {
            const url = new URL(link.href);
            assert.equal(url.origin, link === embed ? 'https://test' : 'https://youtube.com');
            assert.equal(url.searchParams.get('t'), time ? String(time) : null);
            assert.equal(url.searchParams.has('start'), false);
        }
    }
});

test('the notification ticker reads the count even when another tab owns the stream', () => {
    const {context, elements, storage, listener} = page({});
    elements.notification_data = {textContent: '{}'};
    elements.notification_ticker = {};
    storage.stream = true;
    storage.notification_count = 7;
    vm.runInNewContext(script('notifications.js'), context);
    listener.storage({key: 'notification_count'});
    assert.match(elements.notification_ticker.innerHTML, />7<\/span>/);
    storage.notification_count = 0;
    listener.storage({key: 'notification_count'});
    assert.doesNotMatch(elements.notification_ticker.innerHTML, /notification_count/);
});

test('continuation pages render a localized previous button in both directions', () => {
    for (const rtl of [true, false]) {
        const {context, elements, listener} = page({});
        context.document.location = 'https://test/search?continuation=abc';
        elements['pagination-data'] = {textContent: JSON.stringify({is_rtl: rtl, prev_page: 'Previous'})};
        const container = {getElementsByClassName: () => [{addEventListener() {}}]};
        context.document.getElementsByClassName = name => name === 'page-prev-container' ? [container] : [];
        vm.runInNewContext(script('pagination.js'), context);
        listener.DOMContentLoaded();
        assert.match(container.innerHTML, /Previous/);
        assert.match(container.innerHTML, rtl ? /arrow-forward/ : /arrow-back/);
    }
});

test('Previous on a direct continuation falls back to the filtered first page', () => {
    for (const history of [[], ['older'], [null], ['abc', 'next']]) {
        const {context, elements, listener} = page({});
        context.location = context.document.location = new URL('https://test/videos?sort=new&continuation=abc');
        context.URLSearchParams = URLSearchParams;
        context.sessionStorage = {
            getItem: () => JSON.stringify(history),
            setItem() {},
            removeItem() {},
        };
        elements['pagination-data'] = {textContent: '{}'};
        const container = {getElementsByClassName: () => [{addEventListener: context.addEventListener}]};
        context.document.getElementsByClassName = name => name === 'page-prev-container' ? [container] : [];
        vm.runInNewContext(script('pagination.js'), context);
        listener.DOMContentLoaded();
        listener.click();
        assert.equal(context.location.searchParams.get('continuation'), history[0] === 'older' ? 'older' : null);
        assert.equal(context.location.searchParams.get('sort'), 'new');
    }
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

function navigation(file, data) {
    const {context, elements, listener, requests} = page(data);
    context.video_data = data;
    context.player = {on: context.addEventListener};
    context.spinnerHTMLwithHR = '';
    elements.playlist = {};
    elements.next = {parentNode: {parentNode: {}}};
    let comments = 0;
    context.get_youtube_comments = () => comments++;
    let destination;
    context.location.assign = url => { destination = url; };
    vm.runInNewContext(script(file), context);
    listener.load();
    if (data.plid) requests[0][3].on200({nextVideo: 'next', index: 2});
    if (listener.ended) listener.ended();
    return {destination, comments};
}

test('embed and watch advance with playback overrides and the right playlist context', () => {
    const data = {
        id: 'id', preferences: {listen: false, speed: 1, local: true},
        params: {continue_autoplay: true, listen: true, speed: 1.5, local: false, comments: []},
    };
    const flags = 'autoplay=1&listen=true&speed=1.5&local=false';
    for (const [file, url] of [['embed.js', '/embed/next?'], ['watch.js', '/watch?v=next&']]) {
        assert.equal(navigation(file, {...data, plid: 'PL1'}).destination, url + 'list=PL1&index=2&' + flags);
        assert.equal(navigation(file, {...data, plid: 'RD1'}).destination, url + 'list=RD1&' + flags);
    }
    assert.equal(navigation('embed.js', {...data, video_series: ['next', 'a', 'b']}).destination,
        '/embed/next?' + flags + '&playlist=a%2Cb');
    assert.equal(navigation('watch.js', {...data, play_next: true, next_video: 'next'}).destination,
        '/watch?v=next&' + flags + '&continue=1');
    assert.equal(navigation('embed.js', {preferences: {}, params: {}, video_series: ['next']}).destination, '/embed/next');
});

test('watch requests enabled YouTube comments once for the first two slots only', () => {
    const count = (comments, comments_enabled = true) =>
        navigation('watch.js', {params: {comments}, comments_enabled}).comments;
    assert.equal(count(['youtube', 'youtube']), 1);
    assert.equal(count(['', 'youtube']), 1);
    assert.equal(count(['', '', 'youtube']), 0);
    assert.equal(count(['youtube'], false), 0);
});

test('SABR media keys follow keyboard playback and seek limits on the current player', () => {
    const video = {paused: true, currentTime: 8, duration: 10,
        play() { this.paused = false; return Promise.resolve(); }, pause() { this.paused = true; }};
    const context = {video, instance: {}};
    vm.runInNewContext(script('sabr_player.js').replace('function handleKeydown(e)', `
        globalThis.press = handleKeydown;
        player = instance;
        videoElement = video;
        function handleKeydown(e)`), context);
    assert.equal(context.SABRPlayer.getPlayer(), context.instance);
    const press = key => context.press({key, preventDefault() {}});
    for (const key of ['k', 'MediaPlayPause', ' ']) {
        press(key);
        assert.equal(video.paused, false);
        press(key);
        assert.equal(video.paused, true);
    }
    for (const [key, expected] of [['MediaFastForward', 10], ['ArrowLeft', 5], ['MediaRewind', 0],
        ['ArrowRight', 5], ['MediaTrackPrevious', 0], ['MediaRewind', 0]]) {
        press(key);
        assert.equal(video.currentTime, expected, key);
    }
});

test('classic fill toggle persists the applied mode and can be turned off', () => {
    const {components, storage} = playback();
    const classes = new Set();
    const player_ = {getChild() {}, hasClass: key => classes.has(key),
        addClass: key => classes.add(key), removeClass: key => classes.delete(key)};
    for (const expected of [true, false]) {
        components.fillToggle.handleClick.call({player_, updateState: value => assert.equal(value, expected)});
        assert.equal(storage.video_fill_mode, expected);
        assert.equal(classes.has('vjs-video-fill'), expected);
    }
});

function element() {
    return {
        children: [], style: {}, innerHTML: '',
        appendChild(node) { this.children.push(node); node.parentNode = this; },
        removeChild(node) { this.children.splice(this.children.indexOf(node), 1); },
        get lastElementChild() { return this.children.at(-1); },
        getAttribute(key) { return this[key]; },
        setAttribute(key, value) { this[key] = value; },
        addEventListener() {},
    };
}

test('saved cards escape titles and authors and show full or remaining duration', () => {
    for (const [file, id, duration] of [['continue_watching', 'continue-watching', '59:03 left'],
        ['watch_later', 'watch-later-list', '1:01:03']]) {
        const {context, elements, storage} = page({});
        const list = elements[id] = element();
        context.document.createElement = element;
        context.document.querySelectorAll = () => [];
        context.document.addEventListener = () => {};
        storage[file] = [{id: 'video', title: '<A & B>', author: '"Author"', duration: 3663.9, position: 120}];
        vm.runInNewContext(script(file + '.js'), context);
        const html = list.children.find(child => child.className === 'pure-g').children[0].innerHTML;
        assert.ok(html.includes('&lt;A &amp; B&gt;'));
        assert.ok(html.includes('&quot;Author&quot;'));
        assert.ok(html.includes('class="length">' + duration + '</p>'));
    }
});

for (const community of [true, false]) {
    test((community ? 'community' : 'post') + ' replies preserve translated controls, pagination and fallback', () => {
        const data = {base_url: '/api/v1/post/id/comments', ucid: 'channel',
            preferences: {locale: 'fr', thin_mode: true}, hide_replies_text: 'Cacher', show_replies_text: 'Montrer'};
        const {context, requests, elements} = page(data);
        elements.community_data = elements.video_data;
        context.document.createElement = element;
        vm.runInNewContext(script(community ? 'community.js' : 'comments.js'), context);
        const outer = element(), body = element(), button = element();
        body.innerHTML = 'fallback';
        body.appendChild(element());
        body.lastElementChild.appendChild(button);
        button.setAttribute('data-continuation', 'token');
        const load = more => {
            context.get_youtube_replies(button, more, true);
            const [, url, , callbacks] = requests.shift();
            const base = community ? '/api/v1/channels/comments/channel' : data.base_url;
            const action = community ? '' : '&ucid=channel&action=action_get_comment_replies';
            assert.equal(url, base + '?format=html&hl=fr&thin_mode=true&continuation=token' + action);
            return callbacks;
        };
        for (const failure of ['onNon200', 'onTimeout', 'onError']) {
            const callbacks = load(false);
            assert.equal(body.innerHTML, context.helpers.commentSpinner);
            callbacks[failure]?.();
            assert.equal(body.innerHTML, 'fallback');
        }
        load(false).on200({contentHtml: 'first'});
        const anchor = body.children[0].children[0];
        assert.equal(anchor.textContent, 'Cacher');
        assert.equal(body.children[1].innerHTML, 'first');
        for (const display of ['none', '']) {
            anchor.onclick({target: anchor});
            assert.equal(body.children[1].style.display, display);
            assert.equal(community ? anchor.innerHTML : anchor.textContent, display ? 'Montrer' : 'Cacher');
        }
        outer.innerHTML = 'first';
        outer.appendChild(element());
        outer.lastElementChild.appendChild(body);
        let appended;
        outer.insertAdjacentHTML = (...args) => { appended = args; };
        load(true).on200({contentHtml: 'more'});
        if (community) assert.equal(outer.innerHTML, 'firstmore');
        else assert.deepEqual(appended, ['beforeend', 'more']);
    });
}

test('SABR retries post the updated playback cookie with the same headers and cancellation signal', async () => {
    let request;
    const requests = [];
    const context = {
        URL, Headers, AbortController,
        shaka: {
            net: {NetworkingEngine: {registerScheme: (_, handler) => { request = handler; }}},
            util: {
                AbortableOperation: class { constructor(promise) { this.promise = promise; } },
                Error: Object.assign(class extends Error {}, {Severity: {}, Category: {}, Code: {}}),
            },
        },
        googlevideo: {
            utils: {EventEmitterLike: class {}, base64ToU8: () => new Uint8Array()},
            protos: {
                UMPPartId: {NEXT_REQUEST_POLICY: 1},
                NextRequestPolicy: {decode: () => ({playbackCookie: 7})},
                VideoPlaybackAbrRequest: {encode: data => ({finish: () => Uint8Array.of(data.streamerContext.playbackCookie)})},
            },
            ump: {UmpReader: class {
                constructor({onPart}) { this.onPart = onPart; }
                feed(data) { this.onPart(1, {chunks: [data]}); }
            }},
        },
        SABRHelpers: {fetchWithProxy: (url, options) => {
            requests.push(options);
            return requests.length === 1 ? new Response(Uint8Array.of(1)) : new Response(null, {status: 403});
        }},
    };
    context.window = context;
    vm.runInNewContext(script('sabr_scheme_plugin.js'), context);
    const player = {isAudioOnly: () => true, getVariantTracks: () => [], getStats: () => ({}), getPlaybackRate: () => 1};
    context.setupSabrScheme({url: 'https://test/video', clientInfo: {}}, () => player, null, () => 320, () => 240);
    const uri = 'sabr:audio?formatId=140&init';
    await assert.rejects(request(uri, {uris: [uri], retryParameters: {}}, 1, null, () => {}).promise, context.shaka.util.Error);
    assert.deepEqual(requests.map(r => r.body[0]), [0, 7]);
    assert.equal(requests[1].method, 'POST');
    assert.equal(requests[1].signal, requests[0].signal);
    assert.deepEqual([...requests[1].headers], [...requests[0].headers]);
});

test('leaving a feed closes notifications and ignores callbacks from previous views', () => {
    const {context, elements, listener, storage, requests} = page({});
    elements.notification_data = {textContent: '{}'};
    const timers = [];
    context.setTimeout = fn => timers.push(fn);
    let active = 0;
    context.SSE = class {
        addEventListener(name, fn) { this[name] = fn; }
        stream() { active++; }
        close() { active--; this.error(); }
    };
    vm.runInNewContext(script('notifications.js'), context);
    listener.load();
    timers.shift()();
    listener.pagehide();
    listener.pageshow({persisted: true});
    timers.shift()();
    requests[0][3].on200([]);
    assert.equal(active, 0);
    requests[1][3].on200([]);
    assert.equal(active, 1);
    listener.pagehide();
    assert.equal(active, 0);
    assert.equal(storage.stream, undefined);
    assert.equal(timers.length, 0);
});

for (const failure of ['onNon200', 'onTotalFail', 'eof']) {
    test('notification owner reconnects once after ' + failure, () => {
        const {context, elements, listener, requests} = page({});
        elements.notification_data = {textContent: '{}'};
        const timers = [];
        context.setTimeout = fn => timers.push(fn);
        let stream;
        context.SSE = class {
            constructor() { this.CLOSED = 2; stream = this; }
            addEventListener(name, fn) { this[name] = fn; }
            stream() {}
            close() {}
        };
        vm.runInNewContext(script('notifications.js'), context);
        listener.load();
        timers.shift()();
        const callbacks = requests[0][3];
        if (failure === 'eof') {
            callbacks.on200([]);
            stream.readystatechange?.({readyState: stream.CLOSED});
        } else {
            callbacks[failure]?.({});
        }
        assert.equal(timers.length, 1);
        if (stream) stream.error();
        timers.shift()();
        assert.equal(timers.length, 0);
        assert.equal(requests.length, 2);
        listener.pagehide();
        requests[1][3].onTotalFail();
        assert.equal(timers.length, 0);
    });
}

for (const action of ['add_playlist_item', 'remove_playlist_item', 'mark_watched', 'mark_unwatched']) {
    test(action + ' restores the row and count after transport failures', () => {
        for (const failure of ['onError', 'onTimeout', 'onNon200']) {
            const {context, elements, requests} = page({});
            const widget = action.startsWith('mark') ? 'watched' : 'playlist';
            elements[widget + '_data'] = {textContent: '{}'};
            elements.count = {textContent: 2};
            vm.runInNewContext(script(widget + '_widget.js'), context);
            const tile = {style: {}};
            let target = tile;
            for (let i = 0; i < 5; i++) target = {parentNode: target};
            target.getAttribute = () => 'video';
            context[action](target);
            assert.equal(tile.style.display, 'none');
            requests[0][3][failure]?.({});
            assert.equal(tile.style.display, '');
            assert.equal(elements.count.textContent, 2);
        }
    });
}

test('playlist stops spinning after exhausted retries', () => {
    const {context, elements, requests} = page({});
    context.video_data = {preferences: {}, params: {}};
    context.spinnerHTMLwithHR = 'loading';
    elements.playlist = {};
    elements.continue = {style: {display: 'none'}};
    vm.runInNewContext(script('watch.js'), context);
    context.get_playlist('PLtest');
    assert.equal(elements.playlist.innerHTML, 'loading');
    requests[0][3].onTotalFail?.();
    assert.equal(elements.playlist.innerHTML, '');
    assert.equal(elements.continue.style.display, '');
});

test('two notification tabs reading the same empty flag elect one owner', () => {
    const timers = [];
    let locked = false;
    const locks = {request(name, options, run) {
        if (locked) return Promise.resolve(run(null));
        locked = true;
        return Promise.resolve(run({name})).finally(() => { locked = false; });
    }};
    const tabs = [page({}), page({})];
    for (const {context, elements, listener} of tabs) {
        elements.notification_data = {textContent: '{}'};
        context.navigator.locks = locks;
        context.setTimeout = fn => timers.push(fn);
        vm.runInNewContext(script('notifications.js'), context);
        listener.load();
    }
    timers.splice(0).forEach(fn => fn());
    assert.equal(tabs.flatMap(tab => tab.requests).length, 1);
    tabs.forEach(tab => tab.listener.pagehide());
});

function sponsorRequests() {
    const {context, requests} = page({});
    context.video_data = {id: 'video', sponsor_block: true, sponsor_block_categories: ['intro']};
    context.player = {on() {}, off() {}, duration: () => 90};
    context.document.querySelectorAll = () => [];
    vm.runInNewContext(script('watch.js'), context);
    context.setupSponsorBlock();
    return {context, requests};
}

test('a late SponsorBlock response cannot replace refreshed segments', () => {
    const {context, requests} = sponsorRequests();
    context.sponsorBlockInitialized = false;
    context.setupSponsorBlock(true);
    requests[1][3].on200([{category: 'intro', segment: [20, 30]}]);
    requests[0][3].on200([{category: 'intro', segment: [1, 9]}]);
    assert.equal(context.sponsorBlockSegments[0].start, 20);
});

test('failed SponsorBlock fetch permits another attempt', () => {
    const {context, requests} = sponsorRequests();
    requests[0][3].onTotalFail?.();
    context.setupSponsorBlock();
    assert.equal(requests.length, 2);
});

function webPlayer(getInfo, decipher, choose) {
    const installed = [], timers = new Map();
    const context = {URL, TextEncoder, btoa, AbortController, installed, choose,
        setTimeout(fn, ms) { timers.set(fn, ms); return fn; },
        clearTimeout(fn) { timers.delete(fn); },
        SABRHelpers: {generateRandomString: () => 'test'},
        tube: {getInfo, session: {player: {decipher}}},
        setupSabrScheme(data) { installed.push(data.url); return {cleanup() {}}; }};
    context.window = context;
    vm.runInNewContext(script('sabr_player.js').replace('async function loadVideo(', `
        player = {configure() {}, load() {}, addEventListener() {}};
        videoElement = {removeAttribute() {}};
        innertube = tube;
        playerClient = () => 'WEB';
        requestFiltersInstalled = true;
        fetchOnesieConfig = mintContentWebPO = wireSabrStream = buildClientInfo =
          applyPlaybackSettings = applyQualityPreference = applyCaptionPreference = () => {};
        chooseCodecFamily = choose;
        async function loadVideo(`), context);
    return {installed, timers, load: id => context.SABRPlayer.loadVideo(id, null, {startTime: 0})};
}

const infoFor = id => ({playability_status: {status: 'OK'}, basic_info: {},
    streaming_data: {adaptive_formats: [], server_abr_streaming_url: id && 'https://test/' + id},
    toDash: () => '<MPD/>'});

test('stalled WEB fallback has a deadline even when getInfo never settles', async () => {
    const {load, timers} = webPlayer(() => new Promise(() => {}));
    let outcome;
    load('a').catch(error => { outcome = error.message; });
    await new Promise(setImmediate);
    for (const fn of timers.keys()) fn();
    await new Promise(setImmediate);
    assert.match(outcome || '', /timed out/i);
});

test('late decipher cannot overwrite a newer SABR scheme and DASH does not reuse it', async () => {
    let finishA, finishB;
    const {load, installed} = webPlayer(infoFor,
        url => url.endsWith('/a') ? new Promise(resolve => { finishA = () => resolve(url); }) : url,
        () => new Promise(resolve => { finishB = resolve; }));
    const a = load('a');
    await new Promise(setImmediate);
    const b = load('b');
    await new Promise(setImmediate);
    finishA();
    assert.equal((await a).superseded, true);
    finishB();
    await b;
    assert.deepEqual(installed, ['https://test/b?alr=yes']);
    const dash = load('');
    await new Promise(setImmediate);
    finishB();
    await dash;
    assert.equal(installed.length, 1);
});

test('a tab losing a storage-only election ignores its stale subscription response', () => {
    const {context, elements, listener, requests, storage} = page({});
    elements.notification_data = {textContent: '{}'};
    const timers = [];
    context.setTimeout = fn => timers.push(fn);
    let started = 0;
    context.SSE = class {
        addEventListener() {}
        stream() { started++; }
        close() {}
    };
    vm.runInNewContext(script('notifications.js'), context);
    listener.load();
    timers.shift()();
    storage.stream = 'other-tab';
    listener.storage({key: 'stream'});
    requests[0][3].on200([]);
    listener.pagehide();
    assert.equal(started, 0);
    assert.equal(storage.stream, 'other-tab');
});

test('an unsuccessful forced segment refresh leaves the last good data usable', () => {
    const {context, requests} = sponsorRequests();
    requests[0][3].on200([{category: 'intro', segment: [20, 30]}]);
    context.setupSponsorBlock(true);
    requests[1][3].onNon200();
    assert.equal(context.sponsorBlockReady, true);
    assert.equal(context.sponsorBlockSegments[0].start, 20);
    context.setupSponsorBlock();
    assert.equal(requests.length, 3);
});
