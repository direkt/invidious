import js from '@eslint/js';
import globals from 'globals';

// Classic scripts share bindings through the page. Scope imports to their
// consumers so a misspelling or accidental global still fails lint.
function shared(files, names) {
    return {
        files: files.map(file => `assets/js/${file}.js`),
        languageOptions: {globals: Object.fromEntries(names.map(name => [name, 'readonly']))},
    };
}

export default [
    {ignores: ['**/*.min.js', 'assets/js/sabr/**']},
    {
        files: ['assets/js/**/*.js'],
        languageOptions: {sourceType: 'script', globals: {...globals.browser, helpers: 'readonly'}},
        rules: {
            ...js.configs.recommended.rules,
            'no-unused-vars': ['error', {vars: 'local', args: 'none', caughtErrors: 'none'}],
            'no-empty': ['error', {allowEmptyCatch: true}],
            'array-callback-return': 'error',
        },
    },
    {files: ['assets/js/sabr_loader.js'], languageOptions: {sourceType: 'module'}},
    shared(['embed', 'handlers', 'player_progress', 'sponsor_block_submit', 'watch'], ['player']),
    shared(['watch', 'player_progress', 'sponsor_block_submit', 'sabr_page_player'], ['video_data']),
    shared(['handlers'], ['add_playlist_item', 'add_playlist_video', 'remove_playlist_item',
        'mark_watched', 'mark_unwatched', 'get_youtube_replies']),
    shared(['watch', 'post'], ['get_youtube_comments']),
    shared(['watch'], ['spinnerHTMLwithHR']),
    shared(['player'], ['next_video', 'videojs', 'youtubeAnnotationsPlugin']),
    shared(['notifications'], ['SSE']),
    shared(['sse'], ['exports']),
    shared(['sponsor_block_submit'], ['setupSponsorBlock']),
    {
        files: ['assets/js/sponsor_block_submit.js'],
        languageOptions: {globals: {
            sponsorBlockSegments: 'writable', sponsorBlockReady: 'writable', sponsorBlockInitialized: 'writable',
        }},
    },
    shared(['sabr_helpers', 'sabr_init', 'sabr_player'], ['shaka']),
    shared(['sabr_init'], ['SABRPagePlayer', 'SABRPlayer']),
    shared(['sabr_onesie', 'sabr_player'], ['Constants']),
    shared(['sabr_onesie', 'sabr_player', 'sabr_potoken', 'sabr_scheme_plugin'], ['SABRHelpers']),
    shared(['sabr_player'], ['Platform', 'Innertube', 'BotguardService']),
    shared(['sabr_potoken'], ['BG']),
    shared(['sabr_webm_index'], ['EbmlParser']),
];
