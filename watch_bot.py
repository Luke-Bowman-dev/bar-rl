from collections import Counter
import glob
import os
import sys

from sb3_contrib import MaskablePPO

from bar_env import ACTION_NAMES, BeyondAllReasonEnv


MODELS_DIR = r"C:\ml_projects\bar-rl\models_v8"


def resolve_model_path(arguments):
    if arguments:
        argument = arguments[0]
        if os.path.exists(argument):
            return argument
        step_model = os.path.join(MODELS_DIR, f"bar_ppo_v8_{argument}_steps.zip")
        if os.path.exists(step_model):
            return step_model
    checkpoints = glob.glob(os.path.join(MODELS_DIR, "bar_ppo_v8_*_steps.zip"))
    if checkpoints:
        return max(checkpoints, key=os.path.getmtime)
    latest = os.path.join(MODELS_DIR, "bar_ppo_v8_latest.zip")
    return latest if os.path.exists(latest) else None


def main():
    arguments = [arg for arg in sys.argv[1:] if arg not in ("--selfplay", "--cortex")]
    use_selfplay = "--selfplay" in sys.argv[1:]
    use_cortex = "--cortex" in sys.argv[1:]
    model_path = resolve_model_path(arguments)

    environment = BeyondAllReasonEnv(
        env_id=99,
        headless=False,
        opponent="BARb",
        self_play_ratio=1.0 if use_selfplay else 0.0,
        side="Cortex" if use_cortex else None,
        difficulty="hard",
    )
    model = (
        MaskablePPO.load(model_path, device="cpu")
        if model_path and os.path.exists(model_path)
        else MaskablePPO("MlpPolicy", environment, device="cpu")
    )
    print(f"Loaded: {model_path or 'Untrained random policy'}")

    counts = Counter()
    total_reward = 0.0
    last_frame = 0
    lines = []
    try:
        observation, _ = environment.reset()
        done = False
        while not done:
            action, _ = model.predict(
                observation,
                action_masks=environment.action_masks(),
                deterministic=False,
            )
            action_id = int(action)
            observation, reward, terminated, truncated, info = environment.step(action_id)
            total_reward += reward
            last_frame = info.get("frame", last_frame)
            counts[action_id] += 1
            done = terminated or truncated
            minutes, seconds = divmod(last_frame // 30, 60)
            if action_id != 0:
                line = (
                    f"[{minutes:02d}:{seconds:02d}] "
                    f"{ACTION_NAMES[action_id]:<24} | Rew: {reward:+.2f} "
                    f"| Total: {total_reward:+.1f}"
                )
                print(line)
                lines.append(line)
    except KeyboardInterrupt:
        print("\nClosing watch window...")
    finally:
        environment.close()
        os.system("taskkill /F /IM spring.exe >nul 2>&1")
        minutes, seconds = divmod(last_frame // 30, 60)
        summary = [
            "\n=== V8 WATCH MATCH SUMMARY ===",
            f"Duration: {minutes:02d}:{seconds:02d} | Total Reward: {total_reward:+.2f}",
            "Action Counts:",
        ] + [
            f"  [{action:02d}] {ACTION_NAMES[action]:<24}: {count}"
            for action, count in sorted(counts.items())
        ]
        print("\n".join(summary))
        os.makedirs(r"C:\ml_projects\bar-rl\logs_v8", exist_ok=True)
        with open(
            r"C:\ml_projects\bar-rl\logs_v8\last_watch_match.txt",
            "w",
            encoding="utf-8",
        ) as output_file:
            output_file.write("\n".join(lines + summary) + "\n")


if __name__ == "__main__":
    main()
