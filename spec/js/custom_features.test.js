'use strict';

const assert = require('node:assert/strict');
const {test} = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const script = name => fs.readFileSync(path.join(__dirname, '../../assets/js', name), 'utf8');

test('recommendation history measures playback rather than seek position and records once', () => {
    let ranges = [];
    const requests = [];
    const context = {
        document: {getElementById: id => ({textContent: JSON.stringify(id === 'video_data' ? {
            id: 'dQw4w9WgXcQ', recommendation_tracking: true, length_seconds: 100,
            recommendation_csrf_token: encodeURIComponent('token+/='),
        } : {})})},
        player: {
            currentTime: () => 900,
            played: () => ({length: ranges.length, start: i => ranges[i][0], end: i => ranges[i][1]}),
        },
        helpers: {xhr: (...args) => requests.push(args)},
    };
    // Load the player initialization and history tracker before Video.js setup.
    vm.runInNewContext(script('player.js').split('\nvar options =')[0], context);
    context.maybe_record_recommendation_watch();
    assert.equal(requests.length, 0);
    ranges = [[0, 15]];
    context.maybe_record_recommendation_watch();
    assert.equal(requests.length, 0);
    ranges = [[0, 15], [900, 905]];
    context.maybe_record_recommendation_watch();
    context.maybe_record_recommendation_watch();
    assert.equal(requests.length, 1);
    assert.equal(new URLSearchParams(requests[0][2].payload).get('csrf_token'), 'token+/=');
});

test('completed videos leave continue-watching while other videos remain', () => {
    let entries = [{id: 'finished'}, {id: 'other', position: 50}];
    const source = script('player.js');
    const context = {
        video_data: {id: 'finished', length_seconds: 100},
        helpers: {storage: {get: () => entries, set: (_key, value) => { entries = value; }}},
    };
    vm.runInNewContext(source.slice(source.indexOf('function update_continue_watching('), source.indexOf('function get_video_time(')), context);
    context.update_continue_watching(90);
    assert.deepEqual(Array.from(entries, item => item.id), ['other']);
});

test('subscription-group confirmation submits only after acceptance', () => {
    const form = {getAttribute: () => 'Delete this group?'};
    const blockedForm = {};
    let accepted = false;
    const context = {
        document: {
            getElementById: () => null,
            querySelectorAll: selector => selector === '[data-onsubmit="confirm"]' ? [form]
                : selector === '[data-onsubmit="return_false"]' ? [blockedForm] : [],
        },
        addEventListener: () => {},
        window: {confirm: message => { assert.equal(message, 'Delete this group?'); return accepted; }},
    };
    vm.runInNewContext(script('handlers.js'), context);
    assert.equal(form.onsubmit(), false);
    accepted = true;
    assert.equal(form.onsubmit(), true);
    assert.equal(blockedForm.onsubmit(), false);
});

test('SponsorBlock respects empty category selections and does not duplicate skip listeners', () => {
    const listeners = new Map();
    const seeks = [];
    const context = {
        video_data: {id: 'dQw4w9WgXcQ', sponsor_block: true, sponsor_block_auto_skip: true, sponsor_block_categories: []},
        document: {getElementById: () => null, querySelector: () => null, querySelectorAll: () => []},
        addEventListener: () => {},
        player: {
            currentTime: time => time === undefined ? 15 : seeks.push(time),
            duration: () => 100,
            on: (event, fn) => { if (!listeners.has(event)) listeners.set(event, new Set()); listeners.get(event).add(fn); },
            off: (event, fn) => { if (listeners.has(event)) listeners.get(event).delete(fn); },
        },
        helpers: {xhr: (_method, _url, _options, callbacks) => callbacks.on200([
            {category: 'intro', segment: [10, 20]},
            {category: 'sponsor', segment: [50, 60]},
        ])},
    };
    vm.runInNewContext(script('watch.js'), context);
    context.setupSponsorBlock();
    context.sponsorBlockTimeUpdate();
    assert.equal(seeks.length, 0);
    context.video_data.sponsor_block_categories = ['intro'];
    context.sponsorBlockInitialized = false;
    context.setupSponsorBlock();
    context.sponsorBlockTimeUpdate();
    assert.deepEqual(seeks, [20]);
    assert.equal(listeners.get('timeupdate').size, 1);
});

test('SponsorBlock does not loop on a segment that ends past the video duration', () => {
    let now = 95;
    const seeks = [];
    const staleMarker = {removed: false, remove() { this.removed = true; }};
    let response = [{category: 'outro', segment: [90, 100.6]}];
    const context = {
        video_data: {id: 'dQw4w9WgXcQ', sponsor_block: true, sponsor_block_auto_skip: true, sponsor_block_categories: ['outro']},
        document: {getElementById: () => null, querySelector: () => null, querySelectorAll: () => [staleMarker]},
        addEventListener: () => {},
        player: {
            // Like a real player, clamp seeks to the duration.
            currentTime: time => { if (time === undefined) return now; seeks.push(time); now = Math.min(time, 100); },
            duration: () => 100,
            on: () => {},
            off: () => {},
        },
        helpers: {xhr: (_method, _url, _options, callbacks) => callbacks.on200(response)},
    };
    vm.runInNewContext(script('watch.js'), context);
    context.setupSponsorBlock();
    context.sponsorBlockTimeUpdate();
    context.sponsorBlockTimeUpdate();
    context.sponsorBlockTimeUpdate();
    assert.deepEqual(seeks, [100]);

    // A refresh that returns no segments still clears previously drawn markers.
    staleMarker.removed = false;
    response = [];
    context.sponsorBlockInitialized = false;
    context.setupSponsorBlock();
    assert.equal(staleMarker.removed, true);
});

test('SponsorBlock unskip and backward seeks let a segment play, forward seeks still skip', () => {
    let now = 12;
    const seeks = [];
    const listeners = {};
    const requests = [];
    const context = {
        video_data: {id: 'dQw4w9WgXcQ', sponsor_block: true, sponsor_block_auto_skip: true, sponsor_block_categories: ['sponsor']},
        document: {getElementById: () => null, querySelector: () => null, querySelectorAll: () => []},
        addEventListener: () => {},
        player: {
            currentTime: time => { if (time === undefined) return now; seeks.push(time); now = time; },
            duration: () => 200,
            on: (event, fn) => { listeners[event] = fn; },
            off: () => {},
        },
        helpers: {xhr: (_method, url, _options, callbacks) => {
            requests.push(url);
            callbacks.on200([{category: 'sponsor', segment: [10, 60]}]);
        }},
    };
    vm.runInNewContext(script('watch.js'), context);
    context.setupSponsorBlock();
    // Stand in for the browser: a seek fires 'seeking' and then 'timeupdate'.
    const tick = () => listeners.timeupdate();
    const userSeek = time => { now = time; listeners.seeking(); tick(); };

    tick();
    assert.deepEqual(seeks, [60]);
    listeners.seeking();
    tick();

    // Unskip returns to where the skip happened and plays through the segment.
    context.sponsorBlockUnskip();
    assert.deepEqual(seeks, [60, 12]);
    listeners.seeking();
    tick();
    now = 30;
    tick();
    assert.deepEqual(seeks, [60, 12]);

    // Once playback has left the segment, entering it normally skips again.
    now = 61;
    tick();
    userSeek(5);
    now = 10.2;
    tick();
    assert.deepEqual(seeks, [60, 12, 60]);
    listeners.seeking();
    tick();

    // Seeking backwards into the segment is deliberate: no skip.
    userSeek(40);
    now = 45;
    tick();
    assert.deepEqual(seeks, [60, 12, 60]);

    // Seeking forwards into it is not.
    now = 70;
    tick();
    userSeek(2);
    userSeek(20);
    assert.deepEqual(seeks, [60, 12, 60, 60]);

    // A forced refresh (after submitting a segment) bypasses the server cache.
    context.sponsorBlockInitialized = false;
    context.setupSponsorBlock(true);
    assert.deepEqual(requests, ['/api/v1/sponsors/dQw4w9WgXcQ', '/api/v1/sponsors/dQw4w9WgXcQ?refresh=1']);
});

test('SponsorBlock is not loaded for live streams', () => {
    let requests = 0;
    const context = {
        video_data: {id: 'dQw4w9WgXcQ', live_now: true, sponsor_block: true, sponsor_block_auto_skip: true, sponsor_block_categories: ['sponsor']},
        document: {getElementById: () => null, querySelector: () => null, querySelectorAll: () => []},
        addEventListener: () => {},
        player: {on: () => {}, off: () => {}},
        helpers: {xhr: () => { requests++; }},
    };
    vm.runInNewContext(script('watch.js'), context);
    context.setupSponsorBlock();
    assert.equal(requests, 0);
});

test('watch progress records completion updates and retries after network errors', () => {
    let seconds = 20;
    const requests = [];
    const context = {
        document: {getElementById: id => ({textContent: JSON.stringify(id === 'video_data' ? {
            id: 'dQw4w9WgXcQ', recommendation_tracking: true, length_seconds: 100,
            recommendation_csrf_token: encodeURIComponent('token+/='),
        } : {})})},
        player: {played: () => ({length: 1, start: () => 0, end: () => seconds})},
        helpers: {xhr: (...args) => requests.push(args)},
    };
    vm.runInNewContext(script('player.js').split('\nvar options =')[0], context);
    context.maybe_record_recommendation_watch();
    assert.equal(new URLSearchParams(requests[0][2].payload).get('watched_seconds'), '20');
    requests[0][3].on200({});
    seconds = 25;
    context.maybe_record_recommendation_watch();
    assert.equal(requests.length, 1);
    seconds = 60;
    context.maybe_record_recommendation_watch();
    requests[1][3].onTimeout();
    context.maybe_record_recommendation_watch();
    assert.equal(requests.length, 3);
    requests[2][3].on200({});
    seconds = 90;
    context.maybe_record_recommendation_watch();
    requests[3][3].on200({});
    seconds = 91;
    context.maybe_record_recommendation_watch();
    assert.equal(requests.length, 4);
    seconds = 100;
    context.maybe_record_recommendation_watch();
    assert.equal(new URLSearchParams(requests[4][2].payload).get('watched_seconds'), '100');
});

test('blocking hides every visible card from that channel and Undo restores its previous preference', () => {
    const listeners = {};
    const cards = [
        {dataset: {channelId: 'UC123'}, hidden: false},
        {dataset: {channelId: 'UC123'}, hidden: false},
        {dataset: {channelId: 'UC456'}, hidden: false},
        {dataset: {channelId: 'UC123'}, hidden: true},
    ];
    const toast = {dataset: {errorMessage: 'Error', undoErrorMessage: 'Undo error'}, hidden: true};
    const message = {textContent: ''};
    const undo = {addEventListener: (_event, fn) => { listeners.undo = fn; }};
    const form = {
        action: '/recommendation_ajax?action=block_channel&ucid=UC123&redirect=false',
        dataset: {undoAction: 'reset_channel', message: 'Blocked'},
        querySelector: () => ({value: 'token+/='}),
        closest: selector => selector === '.recommendation-card' ? cards[0] : {removeAttribute: () => {}},
        hasAttribute: () => false,
        addEventListener: (_event, fn) => { listeners.submit = fn; },
    };
    const requests = [];
    const context = {
        URL, location: {href: 'http://test/feed/for_you'},
        setTimeout: () => 1, clearTimeout: () => {},
        document: {
            getElementById: id => ({recommendation_toast: toast, recommendation_toast_message: message, recommendation_undo: undo})[id],
            querySelectorAll: selector => selector === '.recommendation-card' ? cards : [form],
        },
        helpers: {xhr: (...args) => requests.push(args)},
    };
    vm.runInNewContext(script('recommendation_feedback.js'), context);
    listeners.submit({preventDefault: () => {}});
    requests[0][3].on200({previousAction: 'boost'});
    assert.deepEqual(cards.map(card => card.hidden), [true, true, false, true]);
    listeners.undo();
    const undoUrl = new URL(requests[1][1]);
    assert.equal(undoUrl.searchParams.get('action'), 'restore_channel');
    assert.equal(undoUrl.searchParams.get('preference'), 'boost');
    requests[1][3].on200({});
    assert.deepEqual(cards.map(card => card.hidden), [false, false, false, true]);
});

function runForYouRefresh(href, canonical) {
    const calls = [];
    const header = canonical === null ? null : {getAttribute: () => canonical};
    const context = {
        URL,
        location: new URL(href),
        window: {history: {state: {kept: true}, replaceState: (...args) => calls.push(args)}},
        document: {
            getElementById: () => null,
            querySelector: () => header,
        },
    };
    vm.runInNewContext(script('for_you_refresh.js'), context);
    return calls;
}

test('For You pins its generation in the address bar and drops refresh=1', () => {
    const canonical = '/feed/for_you?generation=abc123&max_results=72';
    const calls = runForYouRefresh('http://test/feed/for_you?refresh=1#top', canonical);
    assert.equal(calls.length, 1);
    assert.deepEqual(calls[0][0], {kept: true});
    assert.equal(calls[0][2], '/feed/for_you?generation=abc123&max_results=72#top');
});

test('For You leaves an already pinned address alone', () => {
    const url = '/feed/for_you?generation=abc123&max_results=72&page=2';
    assert.equal(runForYouRefresh('http://test' + url, url).length, 0);
});

test('For You never rewrites the address to another page or origin', () => {
    assert.equal(runForYouRefresh('http://test/feed/for_you', '//evil.example/feed/for_you?x=1').length, 0);
    assert.equal(runForYouRefresh('http://test/feed/for_you', '/watch?v=abc').length, 0);
    assert.equal(runForYouRefresh('http://test/feed/for_you', null).length, 0);
});

test('For You only counts cards that remain visible in an active tab for a full second', () => {
    const requests = [];
    const callbacks = new Map();
    const cards = ['abcdefghijk', '12345678901'].map(videoId => ({dataset: {videoId}, hidden: false}));
    let onIntersect, onVisibility, timer = 0;
    const context = {
        window: {IntersectionObserver: class {
            constructor(callback) { onIntersect = callback; }
            disconnect() {}
            observe() {}
            unobserve() {}
        }},
        setTimeout: (fn, ms) => { callbacks.set(++timer, {fn, ms}); return timer; },
        clearTimeout: key => callbacks.delete(key),
        document: {
            hidden: false,
            getElementById: () => ({textContent: JSON.stringify({csrf_token: 'token%2B'})}),
            querySelectorAll: () => cards,
            addEventListener: (_, callback) => { onVisibility = callback; }
        },
        helpers: {xhr: (...args) => requests.push(args)}
    };
    function view(index, fraction) {
        onIntersect([{target: cards[index], isIntersecting: true, intersectionRatio: fraction}]);
    }
    function advance(duration) {
        for (const [key, cb] of [...callbacks]) {
            if (cb.ms === duration) {
                callbacks.delete(key);
                cb.fn();
            }
        }
    }
    vm.runInNewContext(script('recommendation_visibility.js'), context);
    view(0, 1);
    view(0, 0.49);
    view(1, 1);
    context.document.hidden = true;
    onVisibility();
    advance(1000);
    advance(300);
    assert.equal(requests.length, 0);
    context.document.hidden = false;
    onVisibility();
    view(0, 0.5);
    view(1, 1);
    advance(1000);
    advance(300);
    onVisibility();
    view(0, 1);
    advance(1000);
    advance(300);
    assert.equal(requests.length, 1);
    assert.equal(requests[0][0], 'POST');
    const fields = new URLSearchParams(requests[0][2].payload);
    assert.equal(fields.get('csrf_token'), 'token+');
    assert.equal(fields.get('ids'), 'abcdefghijk,12345678901');
});

test('changing the Must Watch channel submits the feed filter', () => {
    const channel = new EventTarget();
    let submissions = 0;
    channel.form = {submit: () => submissions++};
    vm.runInNewContext(script('subscription_manager_filter.js'), {
        document: {getElementById: id => id === 'must-watch-channel' ? channel : null},
    });
    assert.equal(submissions, 0);
    channel.dispatchEvent(new Event('change'));
    assert.equal(submissions, 1);
});
