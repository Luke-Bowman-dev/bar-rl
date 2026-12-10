from collections import Counter
import glob, os, sys
from sb3_contrib import MaskablePPO
from bar_env import BeyondAllReasonEnv

MODELS_DIR = r"C:\ml_projects\bar-rl\models_v7"
ACTION_NAMES = {
    0: "Wait / Save", 1: "Expand Mex", 2: "Build Energy", 3: "Build Nano / Converter",
    4: "Build / Upgrade Lab", 5: "Build Air Lab", 6: "Fortify Mexes & Radar", 7: "Rez / Reclaim",
    8: "Queue Raiders", 9: "Queue Mainline T1", 10: "Queue Constructor", 11: "Queue T2 Combat",
    12: "Queue Aircraft", 13: "Raid Left Lane", 14: "Raid Center Lane", 15: "Raid Right Lane",
    16: "Push Left Lane (50%)", 17: "Push Center Lane (50%)", 18: "Push Right Lane (50%)",
    19: "All-In Enemy Base", 20: "Defend & Retreat Wounded",
}

diff_flags = {"--easy": "easy", "--medium": "medium", "--hard": "hard"}
cli_args = [a for a in sys.argv[1:] if a not in ("--selfplay", "--cortex") and a not in diff_flags]
use_selfplay, use_cortex = "--selfplay" in sys.argv[1:], "--cortex" in sys.argv[1:]
barb_diff = next((diff_flags[a] for a in sys.argv[1:] if a in diff_flags), "easy")

ckpts = glob.glob(os.path.join(MODELS_DIR, "bar_ppo_v7_*_steps.zip"))
if cli_args:
    model_path = os.path.join(MODELS_DIR, f"bar_ppo_v7_{cli_args[0]}_steps.zip") if cli_args[0].isdigit() else cli_args[0]
else:
    model_path = max(ckpts, key=os.path.getmtime) if ckpts else os.path.join(MODELS_DIR, "bar_ppo_v7_latest.zip")

env = BeyondAllReasonEnv(env_id=99, headless=False, opponent="BARb", self_play_ratio=1.0 if use_selfplay else 0.0, side="Cortex" if use_cortex else None, difficulty=barb_diff)
model = MaskablePPO.load(model_path, device="cpu") if os.path.exists(model_path) else MaskablePPO("MlpPolicy", env, device="cpu")
print(f"Loaded: {model_path if os.path.exists(model_path) else 'Untrained Random Policy'} (BARb profile: {barb_diff})")

counts, milestones, last_frame, total_rew, lines, opp_name = Counter(), {}, 0, 0.0, [], "BARb"
try:
    obs, _ = env.reset()
    opp_name = os.path.basename(env.opp_model_path) if env.is_self_play and env.opp_model_path else f"BARb ({barb_diff})"
    print(f"Match started -> Opponent: {opp_name}")
    done = False
    while not done:
        act, _ = model.predict(obs, action_masks=env.action_masks(), deterministic=False)
        act_id = int(act)
        obs, rew, term, trunc, info = env.step(act_id)
        total_rew += rew; last_frame = info.get("frame", last_frame); counts[act_id] += 1; done = term or trunc
        m, s = divmod(last_frame // 30, 60)
        ts = f"{m:02d}:{s:02d}"
        if act_id in (3, 4, 5, 11, 12) and ACTION_NAMES[act_id] not in milestones:
            milestones[ACTION_NAMES[act_id]] = ts
        if act_id != 0:
            line = f"[{ts}] {ACTION_NAMES.get(act_id, act_id):<25} | Rew: {rew:+.2f} | Total: {total_rew:+.1f}"
            print(line); lines.append(line)
except KeyboardInterrupt:
    print("\nClosing watch window...")
finally:
    env.close(); os.system("taskkill /F /IM spring.exe >nul 2>&1")
    m, s = divmod(last_frame // 30, 60)
    summary = [
        "\n=== WATCH MATCH SUMMARY ===",
        f"Opponent: {opp_name} | Duration: {m:02d}:{s:02d} | Total Reward: {total_rew:+.2f}",
        "Milestones: " + ", ".join(f"{k}@{v}" for k, v in milestones.items()),
        "Action Counts:",
    ] + [f"  [{k:02d}] {ACTION_NAMES.get(k, k):<26}: {cnt}" for k, cnt in sorted(counts.items())]
    summary_text = "\n".join(summary)
    print(summary_text)
    os.makedirs(r"C:\ml_projects\bar-rl\logs_v7", exist_ok=True)
    log_out = r"C:\ml_projects\bar-rl\logs_v7\last_watch_match.txt"
    with open(log_out, "w", encoding="utf-8") as lf:
        lf.write("\n".join(lines) + "\n" + summary_text + "\n")
    print(f"Full match log saved to: {log_out}")
