import json
from pathlib import Path
import unittest


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate translation key {key!r}")
        result[key] = value
    return result


class LocaleTests(unittest.TestCase):
    def test_translation_files(self):
        # Include incomplete languages before they enter the locale selector.
        locales = Path(__file__).resolve().parents[2] / "locales"
        for path in sorted(locales.glob("*.json")):
            with self.subTest(locale=path.stem):
                data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
                self.assertIsInstance(data, dict)
                for key, value in data.items():
                    # Regex-based translations map each pattern to a string.
                    if isinstance(value, dict):
                        for pattern, text in value.items():
                            self.assertIsInstance(text, str, (key, pattern))
                    else:
                        self.assertIsInstance(value, str, key)
