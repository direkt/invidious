# For You recommendations

For You recommends videos outside the viewer's subscriptions. All sources
respect hidden and watched IDs, channel blocks, content rules and the Shorts
threshold. Most videos must have been published in the past 90 days. A small
number of strong interest matches can be up to 730 days old.

## Language and gaming filters

The Compose instance enables **Only show English videos in For You** and
**Hide gaming videos in For You** by default. Each viewer can change these in
Preferences. They apply to all three modes, including saved pages and the
authenticated API. Search, subscriptions and direct video links are unaffected.

The English filter uses the language of locally cached automatic captions
when available. Otherwise it requires a majority of recognizable English
words in the title and skips mixed scripts and explicit foreign-language
labels. English movies are eligible. Docker installs the `words-en`
dictionary. For a native install, provide `/usr/share/dict/american-english`
or the check has only a small set of common words to work with.

The gaming filter skips YouTube's Gaming feed and checks categories, keywords,
titles and channel names. Both filters use local metadata, so translated or
ambiguous titles can lead to mistakes. Filtering happens before mixing and
again when serving saved pages.

## Page mix

| Mode | Related and boosted | Interest matches | Personalized searches | Independent discovery |
| --- | ---: | ---: | ---: | ---: |
| Familiar | 70% | 20% | 7% | 3% |
| Balanced | 35% | 20% | 5% | 40% |
| Explore | 4% | 4% | 2% | 90% |

On a 72-video page, Balanced targets 29 independent picks and Explore targets
65. These videos come from rotating public topic searches, the local catalog,
regional trends and local popularity. The targets describe where videos come
from. Some can still cover familiar subjects, especially in small catalogs.

The mixer spreads sources across the page. Unavailable sources give their
places to other personalized results first. Independent discovery can fill the
remaining space when the personalized pool runs out. A creator appears once
per generation, or twice on separate pages when explicitly boosted. Repeated
personalized topics lose four points per occurrence up to 20 points per page.
Older videos need at least 36 interest points and are limited to one per 20
cards, with one allowed on smaller pages.

## Finding new topics

Every six hours, the instance rotates eight public searches across nature,
crafts, history, science, food, arts, outdoor activities and culture. For
example, a viewer might see marine biology, ceramics and jazz. The **Explore**
link on a topic card opens more results for that subject. These searches are
shared within a region and never contain personal watch terms.

The local catalog supplies a rotating sample of creators across the 90-day
window. In Balanced and Explore, similarity to recent interests lowers a
discovery video's rank. Overlap with recent watch titles or keywords costs
24 points even without embeddings. Public topic results get 12 extra points.
Repeating a title or topic term costs 12 points per prior occurrence on the
page, up to 36. These adjustments leave room for fresh subjects while
preserving channel feedback and allowing backfill when supplies are limited.

## What affects ranking

- The latest 48 qualifying watches supply related-video candidates. The
  related-video score uses playback, completion and a 14-day half-life.
- Semantic retrieval uses up to 200 embedded watches. The past two days,
  days 3 through 30 and earlier watches receive weights of 35, 35 and 20.
  Each window distributes its weight across its watches. The page mix
  controls how many slots go to these matches.
- Up to six interest groups get separate retrieval capacity. The service
  compares a candidate's best match against a sample of up to 256 recent
  catalog videos. A median match earns zero points. A 95th-percentile match
  normally earns 40, with a minimum spread to avoid amplifying noise and a
  ceiling of 60. Small catalogs use a fixed scale.
- Relevant videos can earn bonuses for matching a second interest, coming
  from a smaller creator, or gaining views faster than the creator's typical
  daily rate. When subscriber counts are unavailable, median views across
  at least three recent uploads are a proxy for creator size. Growth requires
  two observations at least an hour apart.
- Personalized title searches run locally against the indexed catalog.
  Background workers refresh public searches and trending results every
  30 minutes on demand. The first request can use local candidates while the
  regional cache warms up.

## Feedback and privacy

**Don't recommend this channel** blocks the channel, including on saved pages.
**Show less from this channel** lowers its score. **More from this channel**
raises its score. **Not interested** hides the individual video. These actions
can be undone.

**Less like this** hides that video for 14 days and reduces the score of
similar videos with a 14-day half-life. It requires semantic recommendations.
**Don't use this watch for recommendations** on the watch page excludes that
video from learning until the viewer turns it back on. Regular watch history
is a separate preference.

With recommendation history enabled, the browser confirms a card was visible
when at least half of it was on screen for one continuous second in the active
tab. Only repeat visibility on different days can lower a video's rank. The
penalty decays with a three-day half-life. Two or more similar watches left
under 15% complete after playing at most 90 seconds can reduce interest in that
topic after a day. Legacy watches without progress never count as abandoned.

Migration 20 removes watch IDs, titles of watched videos, explanations and
ranking fields from shared catalog records. New writes use an allowlist of
video metadata. The embedder processes title, author and available keywords,
category and a description excerpt. The catalog job copies subscription uploads
and cached videos into the catalog every 30 minutes, so a new upload can take
that long to reach For You. Every three minutes it repairs up to four incomplete
entries. Failures back off up to 30 days. Set `jobs.recommendation_catalog.enable` to false to disable it.

## Pagination and refresh

A generation holds up to 400 videos. Each mode has its own latest cache.
HTML pagination pins generation and page size. The authenticated API returns
`X-Recommendation-Generation` alongside its array response. Pass that value
as the `generation` parameter on subsequent pages. Saved pages last one day.
Live filters run after slicing, so blocking a creator can shorten a saved page.

An unpinned first page refreshes after 15 minutes. Refresh starts a new
generation and excludes pages served within 24 hours across modes. If recent
unseen pages still match the current settings, watches and first-page mix,
refresh can reuse their ranking. Delivery alone never counts as visibility.
Impressions older than seven days are pruned periodically. Clearing
recommendation data clears watches used for ranking, feedback, caches,
saved generations and impressions.

## Deployment and verification

Use PostgreSQL with pgvector. On a fresh database with an empty public schema,
Compose enables `check_tables` and the application runs all migrations on first
startup. For existing databases, run the built binary's `--migrate` command
before starting the new application. The semantic worker requires
`semantic_recommendations_enabled: true` and an `embedder_url` serving
384-dimensional vectors. Compose passes `EMBEDDER_MODEL` to both services
(default `BAAI/bge-small-en-v1.5`). For other deployments, set
`embedder_model` to the model ID returned by the sidecar. Restart both
services together when changing models. The worker rebuilds unversioned
vectors and vectors from older models in batches. Semantic ranking excludes
those vectors until their replacements are ready.

Run `crystal spec` and `node --test spec/js/custom_features.test.js`. Use a
disposable pgvector database named `invidious_review` for the database suite.
It resets the public schema.

```sh
INVIDIOUS_TEST_DATABASE_URL=postgres://localhost/invidious_review crystal spec spec/integration/custom_features.check.cr
```
