"""Exercise the opt-in path end to end with a synthetic Swift/evaluator pair."""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))

import office_wall_replay as replay


BASE = "1" * 40
HEAD = "2" * 40
FAKE_SWIFT = r'''
import json
import os
from pathlib import Path
import subprocess
import sys

args = sys.argv[1:]

def option(name):
    return args[args.index(name) + 1]

def capture(kind, revision, payload):
    record = dict(kind=kind, revision=revision, payload=payload, cwd=str(Path.cwd()),
                  deterministic=os.environ.get("SWIFT_DETERMINISTIC_HASHING"),
                  secrets=any(k in os.environ for k in ("HPASS_URL", "HPASS_KEY")))
    with open(os.environ["CAPTURE"], "ab", buffering=0) as out:
        out.write((json.dumps(record) + "\n").encode())

if args[0] == "build":
    package = Path(option("--package-path"))
    revision = (package / "revision").read_text()
    scratch = Path(option("--scratch-path"))
    capture("build", revision, args)
    exe = scratch / "platform" / "release" / "hpass-eval"
    exe.parent.mkdir(parents=True)
    exe.write_bytes(Path(__file__).read_bytes())
    exe.chmod(0o700)
    (scratch / "release").symlink_to(exe.parent, target_is_directory=True)
    (exe.parent / "revision").write_text(revision)
    sys.exit(0)
elif args[0] == "run":
    revision = (Path(option("--package-path")) / "revision").read_text()
    args = args[args.index("hpass-eval") + 1:]
else:
    revision = Path(__file__).with_name("revision").read_text()

capture("eval", revision, args)
if Path(option("--test")).name == os.environ.get("FAIL_COHORT"):
    print("private evaluator details")
    sys.exit(7)
estimate = 25 if revision[0] == "1" else 35
with Path(option("--odo-out")).open("w") as out:
    print("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged", file=out)
    for path in option("--test").split(","):
        for seed in range(1, int(option("--runs")) + 1):
            session = Path(path).name
            print(f"{session},{seed},1000,,,0,0,0,0,1", file=out)
            print(f"{session},{seed},1250,,,35,0,{estimate},0,1", file=out)
'''


class ParallelOfficeReplayTests(unittest.TestCase):
    def invoke(self, jobs, fail=False):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            swift = root / "swift"
            swift.write_text(f"#!{sys.executable}\n{FAKE_SWIFT}", encoding="utf-8")
            swift.chmod(0o700)
            capture = root / "capture.jsonl"
            archives = []
            refs = []

            def archive(commit, repo, out, env):
                archives.append(commit)
                package = out / "ios" / "HPASSKit"
                package.mkdir(parents=True)
                (package / "revision").write_text(commit, encoding="utf-8")
                return package

            def resolve(command, **kwargs):
                self.assertEqual(command[:4], ["git", "rev-parse", "--verify", "--end-of-options"])
                refs.append(command[4])
                return {"base-ref^{commit}": BASE + "\n", "head-ref^{commit}": HEAD + "\n"}[command[4]]

            captured = io.StringIO()
            args = ["--baseline", "base-ref", "--candidate", "head-ref", "--runs", "3"]
            if jobs is not None:
                args += ["--jobs", str(jobs)]
            fixture = (root / "map.json", [root / "survey"], [root / "dev"], [root / "extra"])
            env = {"CAPTURE": str(capture), "HPASS_KEY": "no-child", "HPASS_URL": "no-child",
                   "FAIL_COHORT": "extra" if fail else ""}
            with patch.object(replay.shutil, "which", return_value=str(swift)), \
                    patch.object(replay, "source_tree", side_effect=archive), \
                    patch.object(replay.subprocess, "check_output", side_effect=resolve), \
                    patch.object(replay, "download_dev", return_value=fixture), \
                    patch.dict(os.environ, env), redirect_stdout(captured):
                if fail:
                    with self.assertRaisesRegex(replay.ReplayError, r"Evaluator command [24] failed\.") as error:
                        replay.main(args)
                    self.assertNotIn("private", str(error.exception))
                else:
                    replay.main(args)
            self.assertEqual(refs, ["base-ref^{commit}", "head-ref^{commit}"])
            self.assertEqual(archives, [BASE, HEAD])
            log = [json.loads(line) for line in capture.read_text().splitlines()]
            return captured.getvalue(), log

    def test_opt_in_preserves_argv_env_exact_revisions_and_report_bytes(self):
        serial, serial_log = self.invoke(None)
        parallel, parallel_log = self.invoke(2)
        self.assertEqual(serial, parallel)
        result = json.loads(parallel)
        self.assertEqual(result["baseline_commit"], BASE)
        self.assertEqual(result["candidate_commit"], HEAD)
        self.assertEqual(result["runs_per_session"], 3)
        self.assertNotEqual(result["baseline"]["fused_pdr_ratio"], result["candidate"]["fused_pdr_ratio"])
        self.assertNotIn("capture.jsonl", parallel)

        def calls(log):
            rows = {}
            for line in log:
                self.assertEqual(line["deterministic"], "1")
                self.assertFalse(line["secrets"])
                if line["kind"] == "eval":
                    args = line["payload"][:-1]  # Only the isolated output filename can differ.
                    self.assertEqual(args[-1], "--odo-out")
                    for flag in ("--no-reference", "--no-ble", "--rooms", "--carry-motion"):
                        self.assertIn(flag, args)
                    # Input roots differ between independent invocations; compare every option and basename.
                    for flag in ("--map", "--build", "--test"):
                        i = args.index(flag) + 1
                        args[i] = Path(args[i]).name
                    rows[line["revision"], args[args.index("--test") + 1]] = args
            return rows

        self.assertEqual(len(calls(serial_log)), 4)
        self.assertEqual(calls(serial_log), calls(parallel_log))
        self.assertFalse(any(r["kind"] == "build" for r in serial_log))
        builds = [r for r in parallel_log if r["kind"] == "build"]
        self.assertEqual([r["revision"] for r in builds], [BASE, HEAD])
        for row in builds:
            args = row["payload"]
            self.assertEqual(args[-2:], ["--product", "hpass-eval"])
            self.assertIn(revision_name := ("baseline" if row["revision"] == BASE else "candidate"),
                          Path(args[args.index("--package-path") + 1]).parts)
            self.assertEqual(Path(args[args.index("--scratch-path") + 1]).name, revision_name + "-swift-build")
        self.assertEqual(len({row["cwd"] for row in parallel_log if row["kind"] == "eval"}), 4)

    def test_partial_parallel_run_has_no_report(self):
        report, _ = self.invoke(2, fail=True)
        self.assertEqual(report, "")


if __name__ == "__main__":
    unittest.main()
