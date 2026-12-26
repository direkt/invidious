import importlib.util
import json
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("release", ROOT / "scripts/create-release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseTests(unittest.TestCase):
    def test_merged_prs_across_pages_and_timezones(self):
        # 00:00 +02 is 22:00 UTC on the preceding day.
        rows = [{"number": n, "mergedAt": "2026-06-01T22:00:00Z"} for n in range(1000)]
        rows += [
            {"number": 1001, "mergedAt": "2026-06-01T23:00:00Z"},
            {"number": 1002, "mergedAt": "2026-06-02T00:00:00Z"},
        ]

        def gh(cmd, capture):
            if "--paginate" not in cmd:
                return json.dumps(rows[:1000])
            self.assertEqual(cmd[:3], ["gh", "api", "graphql"])
            self.assertIn("owner=someone", cmd)
            self.assertIn("name=fork", cmd)
            query = next(arg for arg in cmd if arg.startswith("query="))
            self.assertIn("after: $endCursor", query)
            self.assertIn("hasNextPage", query)
            self.assertIn('baseRefName: "master"', query)
            self.assertIn("MERGED", query)
            return "\n".join(json.dumps(row) for row in rows)

        with patch.object(release, "run", gh), patch.object(release, "tag_date", return_value="2026-06-02T00:00:00+02:00"):
            prs = release.collect_prs("someone/fork", "v1", None)
        self.assertEqual([pr["number"] for pr in prs], [1002, 1001])

    def test_fork_link(self):
        url = "https://github.com/someone/fork/pull/42"
        line = release.format_pr_list([{"title": "Example", "number": 42, "url": url}])
        self.assertEqual(line, f"* Example ({url}, by @ghost)")

    def test_default_public_port_matches_published_port(self):
        compose = (ROOT / "docker-compose.yml").read_text()
        published = re.search(r'"(\d+):3000"', compose).group(1)
        default = re.search(r'external_port: \$\{INVIDIOUS_PUBLIC_PORT:-(\d+)\}', compose).group(1)
        self.assertEqual(default, published)

    def test_offline_dry_run(self):
        for key, prs in [("", []), ("", [{"title": "Test fix", "number": 13}]),
                         ("unused", [{"title": "Test fix", "number": 13}])]:
            with self.subTest(key=key, prs=prs), tempfile.TemporaryDirectory() as directory:
                shard = Path(directory) / "shard.yml"
                changelog = Path(directory) / "CHANGELOG.md"
                source = Path(directory) / "prs.json"
                shard.write_text("version: 2.20000101.0-dev\n")
                changelog.write_text("# CHANGELOG\n")
                source.write_text(json.dumps(prs))
                args = ["create-release.py", "--dry-run", "--pr-json", str(source), "--repo", "owner/project"]
                with patch("sys.argv", args), patch.dict("os.environ", OPENAI_API_KEY=key), \
                        patch.object(release, "SHARD_FILE", shard), patch.object(release, "CHANGELOG_FILE", changelog), \
                        patch.object(release, "run", return_value="") as run, \
                        patch.object(release, "call_llm", side_effect=AssertionError("offline request")):
                    release.main()
                self.assertTrue(all(call.args[0][:2] == ["git", "tag"] for call in run.call_args_list))
                self.assertNotIn("-dev", shard.read_text())
                notes = changelog.read_text()
                if prs:
                    self.assertIn("Test fix (https://github.com/owner/project/pull/13", notes)
                else:
                    self.assertIn("No pull requests", notes)
