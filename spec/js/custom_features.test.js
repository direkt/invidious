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
        document: {getElementById: () => null, querySelector: () => null},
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
