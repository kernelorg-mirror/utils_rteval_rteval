#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright 2026 Sana Sharma <sansshar@redhat.com>
""" Unit tests for the new stressng input validation """

import os
import sys
import shutil
import tempfile
import subprocess
import unittest
from unittest.mock import patch, MagicMock
sys.path.insert(0,'.')
from rteval.modules.loads import stressng
from rteval.rtevalConfig import rtevalConfig
from rteval.Log import Log


_TEST_TMPDIRS = []


def _cleanup_test_tmpdirs():
    while _TEST_TMPDIRS:
        shutil.rmtree(_TEST_TMPDIRS.pop(), ignore_errors=True)


def make_stressng(**opts):
    """Build a Stressng instance from a real rtevalCfgSection.

    Mirrors how rteval-cmd wires up the module: a genuine config section
    (not a mock), with logging disabled and build/report dirs pointed at a
    temp dir so construction has no side effects on the tree.  'workers'
    defaults to '0' here to match ModuleParameters()'s default, which
    argparse applies on every real run.  Pass workers=None explicitly to
    model a run where the value was never set.  Caller is responsible for
    patching get_valid_stressors().
    """
    tmp = tempfile.mkdtemp(prefix="rteval-test-stressng-")
    section = {
        'stressor': None,
        'stressors': None,
        'workers': '0',
        'timeout': None,
        'logging': False,
        'builddir': tmp,
        'reportdir': tmp,
        'cpulist': '0-1',
    }
    section.update(opts)
    _TEST_TMPDIRS.append(tmp)
    cfg = rtevalConfig(logger=Log())
    cfg.AppendConfig('stressng', section)
    return stressng.Stressng(cfg.GetSection('stressng'), Log())

class TestGetValidStressors(unittest.TestCase):
    """Test suite for the function get_valid_stressors"""

    @patch('rteval.modules.loads.stressng.subprocess.run')
    def test_parses_stressor_list(self, mock_run):
        """Test parsing a valid stress-ng stressor list"""
        mock_run.return_value = MagicMock(stdout="cpu vm matrix\n")
        self.assertEqual(stressng.get_valid_stressors(), ['cpu', 'vm', 'matrix'])

    @patch('rteval.modules.loads.stressng.subprocess.run',
           side_effect=FileNotFoundError)
    def test_not_installed_exits(self, _):
        """Test when stress-ng is not installed"""
        with self.assertRaises(SystemExit) as cm:
            stressng.get_valid_stressors()
        self.assertEqual(cm.exception.code, 1)

    @patch('rteval.modules.loads.stressng.subprocess.run',
           side_effect=subprocess.CalledProcessError(1, 'stress-ng'))
    def test_query_failure_exits(self, _):
        """Test when the stress-ng query fails"""
        with self.assertRaises(SystemExit):
            stressng.get_valid_stressors()

class TestValidateStressor(unittest.TestCase):
    """Test suite for the function validate_stressor"""

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_valid_passes(self, _):
        """Test that a valid stressor is accepted"""
        stressng.validate_stressors('cpu, vm')   # should not raise

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_invalid_exits(self, _):
        """Test that an invalid stressor is rejected"""
        with self.assertRaises(SystemExit) as cm:
            stressng.validate_stressors('bogus')
        self.assertEqual(cm.exception.code, 1)

class TestDonotrun(unittest.TestCase):
    """Whether the module opts in/out of running via _donotrun.

    stressng is listed in the default [loads] config and is exclusive, so a
    wrong _donotrun does not just misfire stressng - it disables kcompile
    and hackbench too.  It must opt out whenever no stressor was requested,
    regardless of the always-present 'workers' default.
    """

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_no_stressor_opts_out_despite_workers_default(self, _):
        """No stressor + default workers='0' must leave _donotrun True"""
        mod = make_stressng(stressor=None, stressors=None, workers='0')
        self.assertTrue(mod._donotrun)

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_stressors_string_opts_in_and_validates(self, _):
        """--stressng-stressors cpu,vm runs and is validated to a list"""
        mod = make_stressng(stressors='cpu,vm', workers='0')
        self.assertFalse(mod._donotrun)
        self.assertEqual(mod.cfg.stressors, ['cpu', 'vm'])

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_stressor_append_opts_in(self, _):
        """Repeated --stressng-stressor (action='append') runs"""
        mod = make_stressng(stressor=['cpu', 'vm'], workers='0')
        self.assertFalse(mod._donotrun)

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_negative_workers_rejected(self, _):
        """A negative worker count must opt out, not be passed to stress-ng"""
        mod = make_stressng(stressor=['cpu'], workers='-1')
        self.assertTrue(mod._donotrun)

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_noninteger_workers_rejected(self, _):
        """A non-integer worker count must opt out"""
        mod = make_stressng(stressor=['cpu'], workers='abc')
        self.assertTrue(mod._donotrun)

    def tearDown(self):
        _cleanup_test_tmpdirs()


class TestArgBuilding(unittest.TestCase):
    """_WorkloadPrepare() builds the stress-ng command line correctly."""

    def _prepare(self, mod):
        """Run _WorkloadPrepare() with a deterministic, fake topology."""
        with patch('rteval.modules.loads.stressng.SysTopology') as systop:
            systop.return_value.getnodes.return_value = ['0']
            systop.return_value.getcpus.return_value = [0, 1]
            mod._WorkloadPrepare()
        return mod.args

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_multi_stressor_with_workers(self, _):
        """Each stressor gets its own flag with the worker count"""
        mod = make_stressng(stressor=['cpu', 'vm'], workers='2')
        args = self._prepare(mod)
        self.assertIn('--cpu', args)
        self.assertIn('--vm', args)
        # worker count follows each stressor flag
        self.assertEqual(args[args.index('--cpu') + 1], '2')
        self.assertEqual(args[args.index('--vm') + 1], '2')

    @patch('rteval.modules.loads.stressng.get_valid_stressors',
           return_value=['cpu', 'vm'])
    def test_no_workers_leaves_no_none_in_args(self, _):
        """workers=None must not inject a None into argv (crashes join/Popen)"""
        mod = make_stressng(stressor=['cpu'], workers=None)
        args = self._prepare(mod)
        self.assertNotIn(None, args)
        # _WorkloadTask does " ".join(self.args); it must not raise
        " ".join(args)

    def tearDown(self):
        _cleanup_test_tmpdirs()


def main():
    """Run the test suite"""
    unittest.main(verbosity=2)

if __name__ == '__main__':
    main()
