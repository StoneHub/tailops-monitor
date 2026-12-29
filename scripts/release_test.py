#!/usr/bin/env python3
"""Runs the install step of release.py on throwaway folders, with stand-ins for every tool that could touch the real app."""
import os
from pathlib import Path
import plistlib
import shutil
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name('release.py')
TOOLS = {'osascript': '', 'pkill': '', 'ditto': 'cp -R "$1" "$2"', 'codesign': '', 'open': '', 'mv': 'exec /bin/mv "$@"'}


class InstallTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='tailops-release-test-'))
        self.addCleanup(shutil.rmtree, self.root)
        self.target = self.root / 'Applications/TailOps.app'
        self.new = self.root / 'new/TailOps.app'
        self.make_app(self.target, 'old')
        self.make_app(self.new, 'new')
        (self.root / 'bin').mkdir()
        (self.root / 'temp').mkdir()
        for name, body in TOOLS.items():
            self.stub(name, body)
        saved = (os.environ['PATH'], sys.argv, os.getcwd(), tempfile.tempdir)
        self.addCleanup(self.restore, *saved)
        os.environ['PATH'] = f'{self.root}/bin:/usr/bin:/bin'
        tempfile.tempdir = str(self.root / 'temp')
        sys.argv = ['release.py']
        # Everything before this line only defines things; what follows acts.
        definitions, marker, _ = SCRIPT.read_text().partition('\nif options.install_only:\n')
        self.assertTrue(marker)
        self.release = {'__file__': str(SCRIPT), '__name__': 'release', '__doc__': ''}
        exec(compile(definitions, str(SCRIPT), 'exec'), self.release)
        self.release['INSTALL_PATH'] = self.target

    def restore(self, path, argv, folder, temporary):
        os.environ['PATH'], sys.argv, tempfile.tempdir = path, argv, temporary
        os.chdir(folder)

    def make_app(self, app, version):
        (app / 'Contents').mkdir(parents=True)
        info = {'CFBundleShortVersionString': version, 'CFBundleVersion': '1'}
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))

    def stub(self, name, body):
        tool = self.root / 'bin' / name
        tool.write_text(f'#!/bin/sh\n{body}\n')
        tool.chmod(0o755)

    def version(self, app):
        return plistlib.loads((app / 'Contents/Info.plist').read_bytes())['CFBundleShortVersionString']

    def kept(self):
        """The copies of the previous app that are left in the temporary folder."""
        return [plist for plist in (self.root / 'temp').rglob('Info.plist') if b'>old<' in plist.read_bytes()]

    def install(self):
        # As the two callers do it: inside a temporary folder that goes away with the error.
        with tempfile.TemporaryDirectory():
            self.release['install_app'](self.new)

    def test_the_new_app_replaces_the_old_one(self):
        self.install()
        self.assertEqual(self.version(self.target), 'new')
        self.assertEqual(self.kept(), [])

    def test_the_old_app_returns_when_the_new_one_fails_its_check(self):
        self.stub('codesign', 'exit 1')
        with self.assertRaises(SystemExit):
            self.install()
        self.assertEqual(self.version(self.target), 'old')
        self.assertEqual(self.kept(), [])

    def test_the_old_app_is_kept_when_it_cannot_return(self):
        self.stub('codesign', 'exit 1')
        self.stub('mv', 'case "$2" in */Applications/*) exit 1;; esac; exec /bin/mv "$@"')
        with self.assertRaises(SystemExit) as failure:
            self.install()
        self.assertEqual(len(self.kept()), 1)
        self.assertIn(str(self.kept()[0].parents[1]), str(failure.exception))

    def test_the_old_app_is_kept_when_the_new_one_does_not_open(self):
        self.stub('open', 'exit 1')
        with self.assertRaises(SystemExit) as failure:
            self.install()
        self.assertEqual(self.version(self.target), 'new')
        self.assertIn(str(self.kept()[0].parents[1]), str(failure.exception))


if __name__ == '__main__':
    unittest.main()
