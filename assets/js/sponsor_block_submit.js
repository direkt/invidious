'use strict';

(function () {
    var widget = document.getElementById('sb-submit-widget');
    if (!widget || typeof player === 'undefined') return;

    var UUID_KEY = 'sponsorblock_uuid';
    var API_BASE = 'https://sponsor.ajay.app';

    function getOrCreateUUID() {
        var existing = helpers.storage.get(UUID_KEY);
        if (typeof existing === 'string' && existing.length >= 30) return existing;
        // 32 random bytes as hex. The ID acts as a private credential, so it must
        // come from a CSPRNG. getRandomValues (unlike randomUUID) is also available
        // in insecure contexts, i.e. when the instance is served over plain HTTP.
        if (!window.crypto || !window.crypto.getRandomValues) return null;
        var bytes = window.crypto.getRandomValues(new Uint8Array(32));
        var uuid = '';
        for (var i = 0; i < bytes.length; i++) uuid += (bytes[i] + 0x100).toString(16).slice(1);
        helpers.storage.set(UUID_KEY, uuid);
        return uuid;
    }

    var startInput = widget.querySelector('[data-sb-start]');
    var endInput = widget.querySelector('[data-sb-end]');
    var categorySelect = widget.querySelector('[data-sb-category]');
    var setStartBtn = widget.querySelector('[data-sb-set-start]');
    var setEndBtn = widget.querySelector('[data-sb-set-end]');
    var submitBtn = widget.querySelector('[data-sb-submit]');
    var statusEl = widget.querySelector('[data-sb-status]');

    function formatTime(t) {
        if (t === null || isNaN(t)) return '';
        return Number(t).toFixed(3);
    }

    function setStart() {
        startInput.value = formatTime(player.currentTime());
    }

    function setEnd() {
        endInput.value = formatTime(player.currentTime());
    }

    function setStatus(msg, isError) {
        if (!statusEl) return;
        statusEl.textContent = msg;
        statusEl.style.color = isError ? '#cc0000' : '';
    }

    var lastSubmitAt = 0;

    function submit() {
        var start = parseFloat(startInput.value);
        var end = parseFloat(endInput.value);
        var category = categorySelect.value;
        var videoId = (typeof video_data !== 'undefined' && video_data.id) || null;

        if (!videoId) { setStatus('No video id', true); return; }
        if (!isFinite(start) || !isFinite(end) || start < 0 || end <= start) {
            setStatus('Invalid start/end', true); return;
        }
        if (end - start < 1) {
            setStatus('Segment too short (min 1s)', true); return;
        }
        if (!category) { setStatus('Pick a category', true); return; }

        // SB API rate limits per-user; avoid hammering if the user double-clicks.
        var now = Date.now();
        if (now - lastSubmitAt < 3000) {
            setStatus('Slow down (wait 3s)', true); return;
        }

        var confirmMsg = 'Submit ' + category + ' segment ' +
            start.toFixed(1) + 's \u2013 ' + end.toFixed(1) + 's to SponsorBlock?';
        if (!window.confirm(confirmMsg)) {
            setStatus('Cancelled');
            return;
        }

        var uuid = getOrCreateUUID();
        if (!uuid) { setStatus('Secure random generator unavailable', true); return; }

        lastSubmitAt = now;
        var url = API_BASE + '/api/skipSegments';
        var payload = {
            videoID: videoId,
            userID: uuid,
            userAgent: 'Invidious/submit',
            segments: [{
                segment: [start, end],
                category: category,
                actionType: 'skip'
            }]
        };

        submitBtn.disabled = true;
        setStatus('Submitting...');

        fetch(url, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(payload),
            credentials: 'omit'
        }).then(function (res) {
            submitBtn.disabled = false;
            if (res.ok) {
                setStatus('Submitted');
                // Reload SB data so the new segment appears on the scrubber.
                if (typeof setupSponsorBlock === 'function') {
                    // Reset module state.
                    if (typeof sponsorBlockSegments !== 'undefined') sponsorBlockSegments = [];
                    if (typeof sponsorBlockReady !== 'undefined') sponsorBlockReady = false;
                    if (typeof sponsorBlockInitialized !== 'undefined') sponsorBlockInitialized = false;
                    setupSponsorBlock(true);
                }
            } else {
                res.text().then(function (body) {
                    setStatus('Error ' + res.status + ': ' + (body || res.statusText), true);
                }).catch(function () {
                    setStatus('Error ' + res.status, true);
                });
            }
        }).catch(function (err) {
            submitBtn.disabled = false;
            setStatus('Network error: ' + (err && err.message ? err.message : err), true);
        });
    }

    setStartBtn.addEventListener('click', setStart);
    setEndBtn.addEventListener('click', setEnd);
    submitBtn.addEventListener('click', submit);

    // Keyboard shortcuts: '[' for start, ']' for end.
    addEventListener('keydown', function (e) {
        if (e.target.tagName && e.target.tagName.toLowerCase() === 'input') return;
        if (e.target.tagName && e.target.tagName.toLowerCase() === 'select') return;
        if (e.target.tagName && e.target.tagName.toLowerCase() === 'textarea') return;
        if (e.ctrlKey || e.metaKey || e.altKey) return;
        if (e.key === '[') { setStart(); e.preventDefault(); }
        else if (e.key === ']') { setEnd(); e.preventDefault(); }
    }, false);
})();
