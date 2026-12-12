import argparse
import json
import math
import os
from datetime import datetime

from sb3_contrib import MaskablePPO

from bar_env import BeyondAllReasonEnv, PREFERRED_1V1_MAPS


BASE_DIR = r"C:\ml_projects\bar-rl"
DEFAULT_MODEL = os.path.join(BASE_DIR, "models_v8", "bar_ppo_v8_latest.zip")


def wilson_interval(wins, games, z=1.96):
    if games <= 0:
        return (0.0, 0.0)
    proportion = wins / games
    denominator = 1.0 + z * z / games
    center = proportion + z * z / (2.0 * games)
    margin = z * math.sqrt(
        proportion * (1.0 - proportion) / games + z * z / (4.0 * games * games)
    )
    return ((center - margin) / denominator, (center + margin) / denominator)


def parse_args():
    parser = argparse.ArgumentParser(
        description="Run the fixed v8 hard-BARb benchmark."
    )
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--matches-per-cell", type=int, default=5)
    parser.add_argument("--output", default=os.path.join(BASE_DIR, "logs_v8", "benchmark.json"))
    return parser.parse_args()


def main():
    args = parse_args()
    if not os.path.exists(args.model):
        raise FileNotFoundError(f"V8 model not found: {args.model}")

    model = MaskablePPO.load(args.model, device="cpu")
    results = []
    combinations = [
        (map_name, side, position)
        for map_name in PREFERRED_1V1_MAPS
        for side in ("Armada", "Cortex")
        for position in (1, 2)
    ]

    for map_name, side, position in combinations:
        for repeat in range(args.matches_per_cell):
            environment = BeyondAllReasonEnv(
                env_id=99,
                headless=True,
                opponent="BARb",
                difficulty="hard",
                side=side,
                map_name=map_name,
                start_position=position,
                stage_override=3,
            )
            observation, _ = environment.reset()
            done = False
            truncated = False
            info = {}
            while not done and not truncated:
                action, _ = model.predict(
                    observation,
                    action_masks=environment.action_masks(),
                    deterministic=True,
                )
                observation, _, done, truncated, info = environment.step(int(action))
            environment.close()
            result = {
                "map": map_name,
                "side": side,
                "start_position": position,
                "repeat": repeat + 1,
                "result": info.get("result", "unknown"),
                "frame": info.get("frame", 0),
                "failed_plans": info.get("failed_plans", 0),
                "apm": info.get("apm", 0),
                "wreck_recovered": info.get("wreck_recovered", 0),
                "wreck_lost": info.get("wreck_lost", 0),
            }
            results.append(result)
            print(
                f"[{len(results):03d}/{len(combinations) * args.matches_per_cell}] "
                f"{map_name} | {side} | position {position} | "
                f"{result['result']} | frame {result['frame']}"
            )

    wins = sum(result["result"] == "win" for result in results)
    games = len(results)
    lower, upper = wilson_interval(wins, games)
    summary = {
        "generated_at": datetime.now().isoformat(timespec="seconds"),
        "model": args.model,
        "games": games,
        "wins": wins,
        "win_rate": wins / games,
        "wilson_95_lower": lower,
        "wilson_95_upper": upper,
        "mean_apm": sum(result["apm"] for result in results) / games,
        "mean_failed_plans": sum(result["failed_plans"] for result in results) / games,
        "mean_wreck_recovered": sum(result["wreck_recovered"] for result in results) / games,
        "mean_wreck_lost": sum(result["wreck_lost"] for result in results) / games,
        "results": results,
    }
    os.makedirs(os.path.dirname(args.output), exist_ok=True)
    with open(args.output, "w", encoding="utf-8") as output_file:
        json.dump(summary, output_file, indent=2)
    print(
        f"\nBenchmark: {wins}/{games} wins ({summary['win_rate'] * 100:.1f}%), "
        f"95% CI [{lower * 100:.1f}%, {upper * 100:.1f}%]"
    )
    print(f"Saved: {args.output}")


if __name__ == "__main__":
    main()
