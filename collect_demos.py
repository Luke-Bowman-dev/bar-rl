import argparse
from concurrent.futures import ProcessPoolExecutor
from itertools import repeat
import json
import os
import random
import re
import subprocess

import numpy as np

from bar_env import (
    ACTION_SIZE,
    BAR_DATA,
    BeyondAllReasonEnv,
    OBS_SIZE,
    PREFERRED_1V1_MAPS,
)


BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_OUTPUT = os.path.join(BASE_DIR, "demos_dataset_v8.npz")
MIN_SAMPLES_PER_MATCH = 20

CIRCUIT_AI_BLOCK = """[ai0]
{
    team=1;
    isfromdemo=0;
    host=0;
    name=CircuitAI_Expert_Opponent;
    version=<not-versioned>;
    shortname=CircuitAI;
}
"""

BARB_HARD_BLOCK = """[ai1]
{
    team=0;
    isfromdemo=0;
    host=0;
    name=BARb_Hard_Demonstrator;
    version=stable;
    shortname=BARb;
    [options]
    {
        profile=hard;
    }
}
"""


def _replace_or_insert_section(script, section_name, block, insert_before=None):
    section_pattern = re.compile(
        r"(?m)^\[" + re.escape(section_name) + r"\]\s*$"
    )
    match = section_pattern.search(script)

    if match:
        opening_brace = script.find("{", match.end())
        if opening_brace == -1:
            raise ValueError(f"Script section [{section_name}] has no opening brace.")
        depth = 0
        for index in range(opening_brace, len(script)):
            if script[index] == "{":
                depth += 1
            elif script[index] == "}":
                depth -= 1
                if depth == 0:
                    end = index + 1
                    while end < len(script) and script[end] in "\r\n":
                        end += 1
                    return script[:match.start()] + block.rstrip() + "\n" + script[end:]
        raise ValueError(f"Script section [{section_name}] has no matching closing brace.")

    if insert_before:
        before_pattern = re.compile(
            r"(?m)^\[" + re.escape(insert_before) + r"\]\s*$"
        )
        before_match = before_pattern.search(script)
        if before_match:
            return (
                script[:before_match.start()]
                + block.rstrip()
                + "\n\n"
                + script[before_match.start():]
            )

    raise ValueError(f"Could not find script section [{section_name}] or insertion point.")


def _prepare_record_script(helper):
    with open(helper.script_path, "r", encoding="utf-8") as script_file:
        script = script_file.read()

    script = _replace_or_insert_section(script, "ai0", CIRCUIT_AI_BLOCK)
    script = _replace_or_insert_section(
        script,
        "ai1",
        BARB_HARD_BLOCK,
        insert_before="team0",
    )
    script, spectator_changes = re.subn(
        r"(?m)^([ \t]*)spectator=\d+;",
        r"\1spectator=1;",
        script,
        count=1,
    )
    if spectator_changes != 1:
        raise ValueError("Could not set the human player slot to spectator mode.")
    self_play_pattern = re.compile(r"(?m)^([ \t]*)rl_selfplay=[^;]+;")
    if self_play_pattern.search(script):
        script = self_play_pattern.sub(r"\1rl_selfplay=0;", script, count=1)
    else:
        script, inserted = re.subn(
            r"(\[modoptions\]\s*\{)",
            r"\1\n\trl_selfplay=0;",
            script,
            count=1,
        )
        if inserted != 1:
            raise ValueError("Could not add the self-play setting to modoptions.")

    required_settings = (
        (r"gametype=[^;]+;", "gametype=BAR RL Headless v0.1;"),
        (r"numusers=\d+;", "numusers=2;"),
        (r"startpostype=\d+;", "startpostype=1;"),
        (r"gamestartdelay=\d+;", "gamestartdelay=0;"),
    )
    for pattern, replacement in required_settings:
        script, replacements = re.subn(pattern, replacement, script, count=1, flags=re.I)
        if replacements != 1:
            raise ValueError(f"Could not set BAR match option {pattern!r}.")

    with open(helper.script_path, "w", encoding="utf-8") as script_file:
        script_file.write(script)
    return script


def run_record_worker(worker_id, matches_per_worker, max_seconds, min_samples):
    helper = BeyondAllReasonEnv(
        env_id=worker_id,
        headless=True,
        opponent="BARb",
        difficulty="hard",
    )
    all_obs = []
    all_acts = []
    all_masks = []
    rng = random.Random(8000 + worker_id)

    try:
        base_script = _prepare_record_script(helper)
        for match_index in range(matches_per_worker):
            script = re.sub(
                r"mapname=[^;]+;",
                f"mapname={rng.choice(PREFERRED_1V1_MAPS)};",
                base_script,
                count=1,
            )
            with open(helper.script_path, "w", encoding="utf-8") as script_file:
                script_file.write(script)
            if os.path.exists(helper.infolog_path):
                os.remove(helper.infolog_path)

            proc = subprocess.Popen(
                [
                    helper.engine_exe,
                    "--write-dir",
                    helper.write_dir,
                    "--isolation",
                    helper.script_path,
                ],
                cwd=BAR_DATA,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            helper.proc = proc
            timed_out = False
            try:
                proc.wait(timeout=max_seconds)
            except subprocess.TimeoutExpired:
                timed_out = True
                proc.kill()
                proc.wait()
            helper.proc = None

            if not os.path.exists(helper.infolog_path):
                print(
                    f"[Worker {worker_id}] Match {match_index + 1}: "
                    f"engine produced no infolog (exit={proc.returncode})."
                )
                continue

            match_obs = []
            match_acts = []
            match_masks = []
            won = False
            malformed_records = 0
            illegal_labels = 0
            unlabeled_intervals = 0
            with open(
                helper.infolog_path,
                "r",
                encoding="utf-8",
                errors="ignore",
            ) as log_file:
                for line in log_file:
                    marker_index = line.find("RL_DEMO:")
                    if marker_index == -1:
                        continue
                    try:
                        action_text, state_text = (
                            line[marker_index + len("RL_DEMO:"):].strip().split("|", 1)
                        )
                        action = int(action_text)
                        state = json.loads(state_text)
                    except (ValueError, json.JSONDecodeError):
                        malformed_records += 1
                        continue

                    won = won or bool(state.get("won", False))
                    if not 0 <= action < ACTION_SIZE:
                        illegal_labels += 1
                        continue
                    try:
                        mask = helper._extract_mask(state)
                    except ValueError:
                        malformed_records += 1
                        continue
                    if not mask[action]:
                        illegal_labels += 1
                        continue
                    if action == 0:
                        unlabeled_intervals += 1
                        continue

                    observation = helper._encode_obs(state)
                    if observation.shape != (OBS_SIZE,) or not np.isfinite(observation).all():
                        malformed_records += 1
                        continue
                    match_obs.append(observation)
                    match_acts.append(action)
                    match_masks.append(mask)

            if len(match_obs) >= min_samples:
                all_obs.extend(match_obs)
                all_acts.extend(match_acts)
                all_masks.extend(match_masks)
            print(
                f"[Worker {worker_id}] Match {match_index + 1}/{matches_per_worker}: "
                f"{len(match_obs)} legal samples (won={won}, timeout={timed_out}, "
                f"illegal={illegal_labels}, unlabeled={unlabeled_intervals}, "
                f"malformed={malformed_records})."
            )
    finally:
        helper.close()

    return all_obs, all_acts, all_masks


def main():
    parser = argparse.ArgumentParser(
        description="Record v8 behavior-cloning demonstrations from BARb Hard."
    )
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--matches-per-worker", type=int, default=10)
    parser.add_argument("--max-seconds", type=int, default=300)
    parser.add_argument(
        "--min-samples-per-match",
        type=int,
        default=MIN_SAMPLES_PER_MATCH,
    )
    parser.add_argument("--output", default=DEFAULT_OUTPUT)
    args = parser.parse_args()

    if min(
        args.workers,
        args.matches_per_worker,
        args.max_seconds,
        args.min_samples_per_match,
    ) < 1:
        parser.error("worker, match, timeout, and minimum-sample values must be positive.")

    print(
        f"Recording {args.workers * args.matches_per_worker} "
        "BARb Hard vs CircuitAI matches..."
    )
    with ProcessPoolExecutor(max_workers=args.workers) as executor:
        results = list(
            executor.map(
                run_record_worker,
                range(args.workers),
                repeat(args.matches_per_worker),
                repeat(args.max_seconds),
                repeat(args.min_samples_per_match),
            )
        )

    observations = [sample for result in results for sample in result[0]]
    actions = [sample for result in results for sample in result[1]]
    masks = [sample for result in results for sample in result[2]]
    if not observations:
        raise RuntimeError(
            "No valid BARb Hard demonstrations were collected; "
            "check the BAR engine log and the RL_DEMO recorder."
        )

    obs_array = np.asarray(observations, dtype=np.float32)
    acts_array = np.asarray(actions, dtype=np.int64)
    masks_array = np.asarray(masks, dtype=np.bool_)
    if obs_array.shape != (len(acts_array), OBS_SIZE):
        raise RuntimeError(f"Unexpected observation shape: {obs_array.shape}.")
    if masks_array.shape != (len(acts_array), ACTION_SIZE):
        raise RuntimeError(f"Unexpected action-mask shape: {masks_array.shape}.")

    output_path = os.path.abspath(args.output)
    os.makedirs(os.path.dirname(output_path), exist_ok=True)
    temporary_path = output_path + ".tmp.npz"
    np.savez_compressed(
        temporary_path,
        obs=obs_array,
        acts=acts_array,
        masks=masks_array,
        schema_version=np.asarray(8, dtype=np.int16),
        expert=np.asarray("BARb Hard vs CircuitAI"),
    )
    os.replace(temporary_path, output_path)
    counts = np.bincount(acts_array, minlength=ACTION_SIZE)
    print(
        f"Saved {len(acts_array):,} v8 samples to {output_path} "
        f"(observations={obs_array.shape}, masks={masks_array.shape}, "
        f"actions={counts.tolist()})."
    )


if __name__ == "__main__":
    main()
