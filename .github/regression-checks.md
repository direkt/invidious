# Regression checks

Use the narrowest check that reproduces a failure. Verify it fails on the
broken behavior and passes after the fix. Prefer a type or lint rule for
invalid code and a small input/output example for valid code with wrong
behavior. Keep external responses as local fixtures.

| Change | Local check |
| --- | --- |
| Crystal and templates | `crystal spec`, `crystal tool format --check`, `crystal run lib/ameba/src/cli.cr` |
| Browser scripts | `npm ci --ignore-scripts`, `npm run lint`, `npm test` |
| Installer, release scripts, locale files and repository tooling | `python3 -B -m unittest discover -s spec/scripts -v` |
| GitHub workflows | `go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.7` |

Initialize the mocks submodule and install frozen development shards first.
The database checks **drop the public schema**. CI supplies an isolated
pgvector service. To reproduce locally, set `INVIDIOUS_TEST_DATABASE_URL`
to a fresh disposable database called `invidious_review`. Run each
`spec/integration/*.check.cr` separately with `crystal spec "$suite"` in
sequence. Their test doubles and schema setup differ.

## Historical replay at de3f7a43

The history contains 6,095 commits. Searching non-merge commit messages
with `git log --no-merges -i --grep='fix\|regress\|bug' de3f7a43` gives
1,036 candidates. That includes maintenance work and misses fixes with
unrelated messages. A warning disappearing across a patch or a test touching
the same file is insufficient evidence of prevention.

For a reproducible browser sample, take the first ten results of

```sh
git log --no-merges --format='%h %s' de3f7a43 -- assets/js |
  grep -Ei '\b(fix(es|ed|ing)?|bugs?|hotfix)\b' | head -10
```

Reintroduce one behavior per commit into a clean copy of the current
scripts, leaving the current tests in place. Run `npm test` after each
change and restore the script before the next case. The existing suite
covered the first three cases. The expanded suite failed on all ten.

| Fix | Behavior reintroduced |
| --- | --- |
| 32c16a5b | Use the missing outline bookmark icon for unsaved videos |
| 2dcd41a8 | Omit the equals sign from the embed continuation query |
| 4ab279f0 | Seek to the raw SponsorBlock end beyond video duration |
| 577e6e6d | Always delegate fullscreen to Video.js |
| 1a5a71b0 | Update share links only when playback time increases |
| a84bb1d2 | Read the stream ownership flag as the notification count |
| e82c965e | Resume even a nearly finished video at its saved position |
| 2b2d67fc | Read the obsolete `is_locale_rtl` pagination flag |
| e307fcc9 | Look up the obsolete `pagination_locale_strings` element |
| 47cc9dc1 | Construct a relative player URL without a base |

Separately, reversing the production patch of 68b74c5a failed the
background worker example in `custom_features.check.cr`. Reversing
de3f7a43 failed type checking in the API serialization spec. ESLint
reported the missing map return in 210c2a88 and duplicate declaration
in 12ab1141 on their pre-fix sources.

These are targeted checks. They do not establish a repository-wide
prevention percentage. Some old fixes depend on removed features, old
toolchains or upstream payloads absent from the repository.
