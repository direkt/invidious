'use strict';

const assert = require('node:assert/strict');
const {test} = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

function widget(withStar = true) {
    const requests = [];
    const alerts = [];
    const label = {}, icon = {}, text = {};
    const subscribe = {
        dataset: {type: 'subscribe', ucid: 'channel-a', subscribe: 'Subscribe', unsubscribe: 'Unsubscribe', count: '10', error: 'Retry'},
        form: {elements: {csrf_token: {value: 'a+b'}}},
        querySelector: () => text
    };
    const star = withStar && {
        dataset: {label: 'Must Watch', combined: 'Subscribe + Must Watch', remove: 'Remove from Must Watch'},
        form: {},
        classList: {toggle() {}},
        getAttribute: () => 'false',
        setAttribute(name, value) { this[name] = value; },
        querySelector: selector => selector === 'i' ? icon : label
    };
    vm.runInNewContext(fs.readFileSync(path.join(__dirname, '../../assets/js/subscribe_widget.js'), 'utf8'), {
        document: {getElementById: id => id === 'subscribe' ? subscribe : star},
        window: {alert: message => alerts.push(message)},
        helpers: {xhr: (method, url, options, callbacks) => requests.push({method, url, options, callbacks})}
    });
    function submit(button) {
        button.form.onsubmit({preventDefault() {}});
        return requests.at(-1);
    }
    return {submit, subscribe, star, requests, alerts, label, text};
}

test('Must Watch subscribes once and removing the star preserves the subscription', () => {
    const {star, subscribe, submit, requests, label, text} = widget();
    const add = submit(star);
    assert.equal(add.method, 'POST');
    assert.match(add.url, /action=add_must_watch&redirect=false&c=channel-a/);
    assert.equal(add.options.payload, 'csrf_token=a%2Bb');
    submit(subscribe);
    assert.equal(requests.length, 1);
    add.callbacks.on200();
    assert.equal(star['aria-pressed'], 'true');
    assert.equal(star.title, 'Remove from Must Watch');
    assert.equal(text.textContent, 'Unsubscribe | 10');
    const remove = submit(star);
    assert.match(remove.url, /action=remove_must_watch/);
    remove.callbacks.on200();
    assert.equal(star['aria-pressed'], 'false');
    assert.equal(text.textContent, 'Unsubscribe | 10');
    submit(star).callbacks.on200();
    submit(subscribe).callbacks.on200();
    assert.equal(star['aria-pressed'], 'false');
    assert.equal(label.textContent, 'Subscribe + Must Watch');
});

test('failed changes leave the star intact and allow retry', () => {
    const {star, subscribe, submit, alerts} = widget();
    submit(star).callbacks.on200();
    submit(star).callbacks.onNon200();
    assert.equal(star['aria-pressed'], 'true');
    assert.equal(subscribe.disabled, false);
    assert.equal(star.disabled, false);
    assert.deepEqual(alerts, ['Retry']);
});

test('subscribe still works on watch pages without a Must Watch button', () => {
    const {subscribe, submit} = widget(false);
    const request = submit(subscribe);
    assert.match(request.url, /action=create_subscription_to_channel/);
    request.callbacks.on200();
    assert.match(submit(subscribe).url, /action=remove_subscriptions/);
});
