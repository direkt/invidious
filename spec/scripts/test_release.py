import importlib.util
import json
from pathlib import Path
import re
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
