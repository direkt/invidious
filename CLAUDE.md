# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## This fork

This is a **customized** fork of upstream iv-org/invidious, deployed alongside a companion fork at `/home/dkt/invidious-companion` (separate repo, Deno/TypeScript). Both run as Docker Compose services defined in `docker-compose.yml` on `ubuntu2:3800`, built as the images `invidious-custom:latest` and `invidious-companion-custom:latest`. Docker builds here need **`sudo`**.

Local deviations from upstream worth knowing before editing:
- Shorts handling: `src/invidious/yt_backend/extractors.cr` (improved shorts detection via `extract_text()`, case-insensitive), `src/invidious/channels/channels.cr` + `videos.cr` (fetches a Shorts tab during subscription refresh, `get_shorts()` has an `InvidiousChannel` overload), `src/invidious/jobs/refresh_feeds_job.cr` / `feeds.cr` (length-based shorts filter), `src/invidious/views/user/subscriptions.ecr` (i18n key is `channel_tab_shorts_label`).
- Companion n-transform: `src/invidious/routes/video_playback.cr` calls the companion's custom `/youtubei/v1/n_transform` endpoint. That endpoint and the YouTube.js v17 compatibility shims (`jsInterpreter.ts`, `nTransform.ts`, `dashManifest.ts`) live in the companion repo, not here.

Because companion features depend on endpoints in the adjacent repo, playback-related changes usually need to be verified against both images rebuilt together.

## Build / test / lint

Crystal ≥ 1.10, tested in CI against 1.14.1–1.18.2. Everything is driven from the `Makefile`:

- `make` — release build (`crystal build --release`). Default flags: `RELEASE=1 STATIC=0 MT=0`.
- `make verify` — compile check only (`--no-codegen`), also passes `-Dskip_videojs_download` to avoid the player-deps fetch.
- `make test` — runs `crystal spec`. For a single file: `crystal spec spec/invidious/videos/parser_spec.cr`. For a single example: `crystal spec -e "description substring"`.
- `make format` — `crystal tool format`. CI enforces formatter + `bin/ameba` (installed via `shards install`).
- `make get-libs` — `shards install --production`.
- Build flags: `API_ONLY=1` for headless build, `STATIC=1` for static linking, `MT=1` for experimental multi-threading (`-Dpreview_mt`, unstable).
- Run the binary with `--migrate` to execute pending DB migrations (`Invidious::Database::Migrator`).

Player assets are downloaded at compile time by `scripts/fetch-player-dependencies.cr` (driven from `videojs-dependencies.yml`). This runs via a Crystal macro in `src/invidious.cr`, so compilation triggers a network fetch unless `-Dskip_videojs_download` is set. `-Dminified_player_dependencies` selects minified builds.

Builds require a `.git` directory. A plain `crystal build` bakes the git metadata (`CURRENT_BRANCH`, `CURRENT_COMMIT`, `CURRENT_VERSION`, `CURRENT_TAG`) into the binary. The Dockerfile instead writes it to `build_info.txt` in a separate stage and compiles with `-Dexternal_build_info`, so commits don't trigger a recompile. `ASSET_COMMIT` is computed from `assets/` at startup, so CSS/JS edits need an image rebuild (seconds) and a restart, but no compile.

## Architecture

Entry point is `src/invidious.cr`, which wires up global singletons before starting Kemal:

- `CONFIG` (`Config.load` → `src/invidious/config.cr`) — YAML config merged with `INVIDIOUS_CONFIG` env var. Holds DB creds, companion URL/key, feature toggles, default user prefs.
- `PG_DB` — single PostgreSQL connection pool. `HMAC_KEY`, `HOST_URL`.
- `YT_POOL` / `GGPHT_POOL` / `COMPANION_POOL` — `YoutubeConnectionPool` and `CompanionConnectionPool` in `src/invidious/yt_backend/connection_pool.cr`. The companion pool is used for all video-playback traffic when `invidious_companion` is configured.
- Background jobs (`src/invidious/jobs/*`) are registered conditionally and started via `Invidious::Jobs.start_all`: `RefreshChannelsJob`, `RefreshFeedsJob`, `StatisticsRefreshJob`, `SubscribeToFeedsJob` (PubSubHubbub), `PullPopularVideosJob`, `NotificationJob` (listens on `NOTIFICATION_CHANNEL`), `ClearExpiredItemsJob`, `InstanceListRefreshJob`.

HTTP layer (Kemal):

- `src/invidious/routing.cr` defines per-HTTP-method macros (`get`, `post`, …) that wire a path to `Controller.method(env)`. `Routing.register_all` is the master list; it calls per-area registrars (`register_user_routes`, `register_api_v1_routes`, `register_video_playback_routes`, `register_companion_routes`, etc.).
- Controllers live in `src/invidious/routes/` (one file per area, e.g. `watch.cr`, `channels.cr`, `feeds.cr`, `video_playback.cr`, `companion.cr`). The JSON API is `src/invidious/routes/api/v1/*.cr` plus `api/manifest.cr` for DASH/HLS.
- ECR views live in `src/invidious/views/`. `template.ecr` is the outer layout; pages and partials are rendered with Kemal's `render` and have access to locals via method args from the controller.
- Request-scoped middleware and static-file handling: `src/invidious/helpers/handlers.cr`, `src/invidious/http_server/`, `src/invidious/ext/kemal_static_file_handler.cr` (a patched Kemal handler — it's loaded explicitly right after `require "kemal"`).

Domain modules under `src/invidious/`:

- `videos/` — video object construction, format negotiation, captions, storyboards, clips, transcripts. `videos/parser.cr` turns raw YouTube InnerTube JSON into `Video` structs.
- `channels/`, `comments/`, `search/`, `user/`, `mixes.cr`, `playlists.cr`, `hashtag.cr`, `trending.cr`, `recommendations.cr` — domain logic and YT scraping helpers per area.
- `yt_backend/` — InnerTube client (`youtube_api.cr`), HTML/JSON extractors (`extractors.cr`, `extractors_utils.cr`), connection pools, URL sanitizer. Most "talk to YouTube" logic lives here.
- `jsonify/` — serializers for the v1 JSON API.
- `frontend/` — server-side renderers for complex pages (`watch_page.cr`, `channel_page.cr`, comments for YT/Reddit, pagination, search filters).
- `database/` — typed queries grouped by table (`users.cr`, `videos.cr`, `channels.cr`, `playlists.cr`, `sessions.cr`, `nonces.cr`, `statistics.cr`, `recommendations.cr`, `annotations.cr`). Migrations are Crystal files in `database/migrations/` discovered by `migrator.cr`; the base SQL schema is in `config/sql/` (one DDL file per table) and shell-based one-off migrations sit in `config/migrate-scripts/`.

Frontend JS:

- `assets/js/` — plain JS, no bundler. `player.js` / `watch.js` / `embed.js` drive the Video.js player; `subscribe_widget.js`, `playlist_widget.js`, `notifications.js`, `sse.js`, etc. are per-feature widgets. Loaded via `<script>` from the ECR templates.
- Third-party player deps (Video.js, plugins) are resolved at compile time into `assets/videojs/` by the fetch script.

Companion integration:

- Configured via `invidious_companion` (list of `private_url`) and `invidious_companion_key` (shared secret) in config.
- `COMPANION_POOL` proxies playback traffic; `src/invidious/routes/companion.cr` exposes `/companion/*` to the browser, and `src/invidious/routes/video_playback.cr` also calls companion endpoints server-side (including the custom `/youtubei/v1/n_transform` one).
- Changes to n-transform, DASH manifest, or JS interpreter behavior usually mean editing the companion repo, not this one.

## Config

- Canonical reference: `config/config.example.yml`. Nothing is validated at startup beyond YAML shape, so silent-ignore of unknown keys is normal.
- In the Compose deployment the effective config comes from the `INVIDIOUS_CONFIG` env var in `docker-compose.yml` (DB host is `invidious-db`, companion URL is `http://companion:8282/companion`).
- Postgres data is bind-mounted from `/opt/invidious/postgresdata` (host) — it lives outside the repo even though `postgresdata/` exists in the working tree path listing.
