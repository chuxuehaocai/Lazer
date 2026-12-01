"""Checks the Debian/RPM version translation in ci/package-linux-packages.sh."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "ci" / "package-linux-packages.sh"
BASH = shutil.which("bash")


@unittest.skipIf(BASH is None, "bash is required to run the packaging script")
class LinuxPackageVersionsTest(unittest.TestCase):
    def translate(self, version: str) -> dict[str, str]:
        env = dict(os.environ)
        if version:
            env["LAZER_VERSION"] = version
        else:
            env.pop("LAZER_VERSION", None)
        result = subprocess.run(
            [BASH, str(SCRIPT), "--print-versions"],
            cwd=REPO,
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def pubspec_version(self) -> str:
        for line in (REPO / "pubspec.yaml").read_text(encoding="utf-8").splitlines():
            if line.startswith("version:"):
                return line.split(":", 1)[1].split("+")[0].strip()
        raise AssertionError("pubspec.yaml carries no version")

    def test_stable_tag(self):
        versions = self.translate("v2.1200.0")
        self.assertEqual(versions["version"], "2.1200.0")
        self.assertEqual(versions["deb_version"], "2.1200.0-1")
        self.assertEqual(versions["rpm_version"], "2.1200.0")
        self.assertEqual(versions["rpm_release"], "1")

    def test_prerelease_moves_the_tag_into_the_revision(self):
        versions = self.translate("v2.0.0-beta.2")
        # Debian keeps the hyphen because a revision follows it; RPM forbids one
        # in Version, so the pre-release becomes release 0.1.beta.2 and still
        # sorts below the final 2.0.0.
        self.assertEqual(versions["deb_version"], "2.0.0-beta.2-1")
        self.assertEqual(versions["rpm_version"], "2.0.0")
        self.assertEqual(versions["rpm_release"], "0.1.beta.2")

    def test_multi_part_prerelease(self):
        versions = self.translate("2.0.0-rc.10-hotfix")
        self.assertEqual(versions["deb_version"], "2.0.0-rc.10-hotfix-1")
        self.assertEqual(versions["rpm_version"], "2.0.0")
        self.assertEqual(versions["rpm_release"], "0.1.rc.10.hotfix")

    def test_branch_names_fall_back_to_pubspec(self):
        versions = self.translate("nextgen")
        self.assertEqual(versions["version"], self.pubspec_version())

    def test_no_tag_falls_back_to_pubspec(self):
        self.assertEqual(self.translate("")["version"], self.pubspec_version())


if __name__ == "__main__":
    unittest.main()
