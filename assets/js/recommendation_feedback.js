(function () {
    'use strict';

    var toast = document.getElementById('recommendation_toast');
    var toastMessage = document.getElementById('recommendation_toast_message');
    var undoButton = document.getElementById('recommendation_undo');
    var pendingUndo = null;
    var toastTimer = null;

    function payloadFor(form) {
        var token = form.querySelector('input[name="csrf_token"]');
        return 'csrf_token=' + encodeURIComponent(token ? token.value : '');
    }

    function showToast(message, undo) {
        pendingUndo = undo;
        toastMessage.textContent = message;
        undoButton.hidden = !undo;
        toast.hidden = false;
        clearTimeout(toastTimer);
        toastTimer = setTimeout(function () {
            toast.hidden = true;
            pendingUndo = null;
        }, 8000);
    }

    document.querySelectorAll('[data-recommendation-action]').forEach(function (form) {
        form.addEventListener('submit', function (event) {
            event.preventDefault();

            var card = form.closest('.recommendation-card');
            var actionUrl = new URL(form.action, location.href);
            var undoUrl = new URL(actionUrl.href);
            undoUrl.searchParams.set('action', form.dataset.undoAction);
            var payload = payloadFor(form);
            var keepCard = form.hasAttribute('data-keep-card');

            helpers.xhr('POST', actionUrl.href, {payload: payload}, {
                on200: function (response) {
                    var hiddenCards = [];
                    if (card && !keepCard) {
                        hiddenCards = actionUrl.searchParams.get('action') === 'block_channel' ?
                            Array.from(document.querySelectorAll('.recommendation-card')).filter(function (item) {
                                return item.dataset.channelId === actionUrl.searchParams.get('ucid') && !item.hidden;
                            }) : [card];
                        hiddenCards.forEach(function (item) { item.hidden = true; });
                    }
                    if (actionUrl.searchParams.has('ucid')) {
                        undoUrl.searchParams.set('action', 'restore_channel');
                        undoUrl.searchParams.set('preference', response && response.previousAction || '');
                    }
                    var details = form.closest('details');
                    if (details) details.removeAttribute('open');
                    showToast(form.dataset.message, {
                        url: undoUrl.href,
                        payload: payload,
                        cards: hiddenCards,
                        keepCard: keepCard
                    });
                },
                onNon200: function () {
                    showToast(toast.dataset.errorMessage, null);
                }
            });
        });
    });

    undoButton.addEventListener('click', function () {
        if (!pendingUndo) return;

        var undo = pendingUndo;
        pendingUndo = null;
        helpers.xhr('POST', undo.url, {payload: undo.payload}, {
            on200: function () {
                undo.cards.forEach(function (card) { card.hidden = false; });
                toast.hidden = true;
            },
            onNon200: function () {
                showToast(toast.dataset.undoErrorMessage, null);
            }
        });
    });
})();
