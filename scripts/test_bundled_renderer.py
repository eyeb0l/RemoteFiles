import hashlib
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent
BUNDLE = ROOT / "Sources" / "RemoteFilesCore" / "Resources" / "MarkdownRenderer"


class BundledRendererTests(unittest.TestCase):
    def recorded(self):
        return json.loads((BUNDLE / "upstream.json").read_text())

    def test_every_bundled_library_matches_its_recorded_hash(self):
        recorded = self.recorded()
        self.assertEqual(set(recorded), {"mermaid", "katex", "marked", "dompurify"})
        for library, release in recorded.items():
            with self.subTest(library=library):
                actual = hashlib.sha256((BUNDLE / (library + ".js")).read_bytes()).hexdigest()
                self.assertEqual(actual, release["sha256"], library + ".js differs from the recorded distribution")
                self.assertEqual(release["distribution"],
                                 f"https://registry.npmjs.org/{library}/-/{library}-{release['version']}.tgz")
                self.assertTrue((BUNDLE / (library + "-LICENSE.txt")).stat().st_size)

    def test_no_other_script_is_bundled_without_a_recorded_hash(self):
        scripts = {path.stem for path in BUNDLE.glob("*.js")}
        # markdown-renderer.js is this project's own integration, reviewed as source.
        self.assertEqual(scripts - {"markdown-renderer"}, set(self.recorded()))


if __name__ == "__main__":
    unittest.main()
