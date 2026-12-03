"""The same trusted evaluator subprocess interface, using only synthetic commands."""

import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))

from replay_dispatch import ReplayCommand, ReplayDispatchError, dispatch_replay_commands


class ReplayDispatchTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    @staticmethod
    def python(script, *args, outputs=()):
        return ReplayCommand((sys.executable, "-c", script, *args), outputs)

    @staticmethod
    def content(results):
        return tuple(tuple(path.read_bytes() for path in result.outputs) for result in results)

    def test_serial_and_parallel_preserve_exact_order_arguments_env_and_outputs(self):
        command = ("import os, pathlib, sys, time; time.sleep(float(sys.argv[2])); "
                   "pathlib.Path('result.txt').write_text(os.environ['REPLAY_SENTINEL'] + sys.argv[1]); "
                   "print(sys.argv[1])")
        commands = [self.python(command, label, delay, outputs=("result.txt",))
                    for label, delay in (("first", "0.05"), ("second", "0"), ("third", "0"))]
        env = {"REPLAY_SENTINEL": "synthetic "}
        serial = dispatch_replay_commands(self.root / "serial", commands, env=env)
        parallel = dispatch_replay_commands(self.root / "parallel", commands, env=env, jobs=2)
        self.assertEqual(self.content(serial), ((b"synthetic first",), (b"synthetic second",), (b"synthetic third",)))
        self.assertEqual(self.content(serial), self.content(parallel))
        self.assertEqual([item.log.read_text().strip() for item in parallel], ["first", "second", "third"])
        self.assertEqual(len({item.log.parent for item in parallel}), 3)

    def test_two_workers_overlap_without_sharing_output_directories(self):
        command = """
from pathlib import Path
import sys
import time
barrier = Path(sys.argv[1])
peer = Path(sys.argv[2])
barrier.touch()
while not peer.exists():
    time.sleep(0.01)
Path('result').touch()
"""
        markers = [self.root / name for name in ("ready-one", "ready-two")]
        jobs = [self.python(command, str(marker), str(peer), outputs=("result",))
                for marker, peer in [markers, markers[::-1]]]
        result = dispatch_replay_commands(self.root / "run", jobs, env=os.environ, jobs=2, timeout_s=10)
        self.assertEqual(len(result), 2)

    def test_failure_stops_serial_queue_and_hides_evaluator_log(self):
        commands = [self.python("import sys; print('private-evaluator-text'); sys.exit(3)"),
                    self.python("from pathlib import Path; Path('sentinel').touch()")]
        root = self.root / "run"
        with self.assertRaisesRegex(ReplayDispatchError, "^Evaluator command 1 failed\\.$"):
            dispatch_replay_commands(root, commands, env={})
        self.assertIn("private-evaluator-text", (root / "run-001" / "replay.log").read_text())
        self.assertFalse((root / "run-002" / "sentinel").exists())

    def test_missing_required_output_and_timeout_fail_closed(self):
        with self.assertRaisesRegex(ReplayDispatchError, "omitted a required output"):
            dispatch_replay_commands(self.root / "missing", [self.python("pass", outputs=("expected",))], env={})
        with self.assertRaisesRegex(ReplayDispatchError, "timed out"):
            dispatch_replay_commands(self.root / "timed", [self.python("import time; time.sleep(10)")],
                                     env={}, timeout_s=0.05)

    def test_rejects_output_collisions_traversal_and_existing_root(self):
        for output in ("../outside", "nested/file", "REPLAY.LOG", "."):
            with self.subTest(output=output), self.assertRaisesRegex(ReplayDispatchError, "output basenames"):
                dispatch_replay_commands(self.root / "run", [self.python("pass", outputs=(output,))], env={})
        with self.assertRaisesRegex(ReplayDispatchError, "isolated evaluator directories"):
            dispatch_replay_commands(self.root, [self.python("pass")], env={})


if __name__ == "__main__":
    unittest.main()
