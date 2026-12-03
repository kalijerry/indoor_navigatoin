"""Opt-in bounded dispatch for trusted, independent replay evaluator commands.

This helper is not a sandbox. Give each command its exact evaluator binary
and an explicit environment free of acquisition credentials. Relative output
arguments are resolved in a fresh, private command directory. Inputs must be
absolute paths, read-only and identical for the two benchmark arms as needed.
"""

from collections.abc import Mapping, Sequence
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import math
from pathlib import Path
import subprocess
from threading import Event


LOG_NAME = "replay.log"


@dataclass(frozen=True)
class ReplayCommand:
    argv: tuple[str, ...]
    outputs: tuple[str, ...] = ()


@dataclass(frozen=True)
class ReplayResult:
    log: Path
    outputs: tuple[Path, ...]


class ReplayDispatchError(RuntimeError):
    """Static diagnostics; never includes an argument, environment, or path."""


def _validate(command: ReplayCommand) -> None:
    if (not command.argv or not all(isinstance(arg, str) and "\0" not in arg for arg in command.argv)
            or not Path(command.argv[0]).is_absolute()):
        raise ReplayDispatchError("Expected an explicit absolute evaluator command.")
    seen = {LOG_NAME.casefold()}
    for name in command.outputs:
        if (not isinstance(name, str) or name in {"", ".", ".."} or "/" in name or "\\" in name
                or "\0" in name or name.casefold() in seen):
            raise ReplayDispatchError("Expected unique command-local output basenames.")
        seen.add(name.casefold())


def dispatch_replay_commands(
    root: Path,
    commands: Sequence[ReplayCommand],
    *,
    env: Mapping[str, str],
    jobs: int = 1,
    timeout_s: float = 600,
) -> tuple[ReplayResult, ...]:
    """Run exact commands and return complete outputs in list order, or raise.

    The non-existing directory `root` must reside under the caller's private
    temporary directory. Logs stay there even on failure. Running subprocesses
    finish or time out; commands not started when a failure is seen are skipped.
    No partial result is returned for scoring.
    """
    if isinstance(jobs, bool) or not isinstance(jobs, int) or jobs < 1:
        raise ReplayDispatchError("Expected a positive worker count.")
    if not math.isfinite(timeout_s) or timeout_s <= 0:
        raise ReplayDispatchError("Expected a finite positive evaluator timeout.")
    commands = tuple(commands)
    for command in commands:
        _validate(command)
    if not commands:
        return ()
    root = Path(root)
    try:
        root.mkdir(mode=0o700)
        dirs = tuple(root / f"run-{index:03d}" for index in range(1, len(commands) + 1))
        for directory in dirs:
            directory.mkdir(mode=0o700)
    except (OSError, ValueError):
        raise ReplayDispatchError("Could not create isolated evaluator directories.") from None

    stop = Event()
    child_env = dict(env)

    def invoke(task):
        command, directory = task
        if stop.is_set():
            return None, None
        log_path = directory / LOG_NAME
        outputs = tuple(directory / name for name in command.outputs)
        try:
            with log_path.open("xb") as log:
                process = subprocess.run(command.argv, cwd=directory, env=child_env, stdin=subprocess.DEVNULL,
                                         stdout=log, stderr=subprocess.STDOUT, timeout=timeout_s, check=False)
            if process.returncode != 0:
                stop.set()
                return None, "failed"
            if not all(not path.is_symlink() and path.is_file() for path in outputs):
                stop.set()
                return None, "omitted a required output"
            return ReplayResult(log_path, outputs), None
        except subprocess.TimeoutExpired:
            stop.set()
            return None, "timed out"
        except (OSError, ValueError, TypeError):
            stop.set()
            return None, "could not run"

    tasks = tuple(zip(commands, dirs))
    if jobs == 1:
        returned = tuple(map(invoke, tasks))
    else:
        with ThreadPoolExecutor(max_workers=min(jobs, len(tasks))) as pool:
            returned = tuple(pool.map(invoke, tasks))
    for index, (_, error) in enumerate(returned, 1):
        if error is not None:
            raise ReplayDispatchError(f"Evaluator command {index} {error}.")
    results = tuple(result for result, _ in returned if result is not None)
    if len(results) != len(commands):
        raise ReplayDispatchError("Missing evaluator results.")
    return results
