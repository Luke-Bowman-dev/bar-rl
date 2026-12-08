import glob
import os
import sys
from sb3_contrib import MaskablePPO
from bar_env import BeyondAllReasonEnv
from collections import Counter

MODELS_DIR = r"C:\ml_projects\bar-rl\models"

ACTION_NAMES = {
    0: "Wait / Hold",
    1: "Build Mex (T1/Moho)",
    2: "Build Wind / Solar",
    3: "Build Nano / Converter",
    4: "Build T1 Bot Lab",
    5: "Build T2 Bot Lab",
    6: "Build Fusion",
    7: "Queue Pawn / Welder",
    8: "Queue Rocketeer / Hound",
    9: "Queue Centurion / Sniper",
    10: "Build Radar Tower",
    **{10 + c: f"Attack Grid Cell {c:02d} (R{(c-1)//4}C{(c-1)%4})" for c in range(1, 17)},
    27: "Retreat Wounded Army",
    28: "Retreat Wounded Com",
    29: "Build LLT on Mex",
    30: "Queue Constructor (T1/T2)",
    31: "Queue Tick / Flea (Scout)",
    32: "Queue Mace / Thug (Assault)",
    33: "Queue Jethro / Crasher (AA)",
    34: "Queue Lazarus / Necro (Rez)",
    35: "Queue T2 Heavy Mix",
    36: "Rez / Reclaim Frontline",
    37: "Build T1 Aircraft Plant",
    38: "Queue Air Mix (Scout/Fig/Bomb)",
}


def resolve_model_path(args):
    for arg in args:
        if arg.isdigit():
            return os.path.join(MODELS_DIR, f"bar_ppo_v6_{arg}_steps.zip")
        return arg

    ckpts = glob.glob(os.path.join(MODELS_DIR, "bar_ppo_v6_*_steps.zip"))
    if ckpts:
        return max(ckpts, key=os.path.getmtime)
    return os.path.join(MODELS_DIR, "bar_ppo_v6_latest.zip")
diff_flags = {"--easy": "easy", "--medium": "medium", "--hard": "hard"}
cli_args = [a for a in sys.argv[1:] if a not in ("--selfplay", "--cortex") and a not in diff_flags]
use_selfplay = "--selfplay" in sys.argv[1:]
use_cortex = "--cortex" in sys.argv[1:]
barb_diff = next((diff_flags[a] for a in sys.argv[1:] if a in diff_flags), "medium")

model_path = resolve_model_path(cli_args)
print(f"Loading model: {model_path} (BARb profile: {barb_diff})")
model = MaskablePPO.load(model_path, device="cpu")

env = BeyondAllReasonEnv(
    env_id=99,
    headless=False,
    opponent="BARb",
    self_play_ratio=1.0 if use_selfplay else 0.0,
    side="Cortex" if use_cortex else None,
    difficulty=barb_diff,
)

os.makedirs(r"C:\ml_projects\bar-rl\logs", exist_ok=True)
log_out_path = r"C:\ml_projects\bar-rl\logs\last_watch_match.txt"

action_counts = Counter()
milestones = {}
last_frame = 0
total_reward = 0.0
log_lines = []

try:
    obs, _ = env.reset()
    opp_name = os.path.basename(env.opp_model_path) if env.is_self_play and env.opp_model_path else "BARb"
    print(f"Match started -> Opponent: {opp_name}")
    done = False
    TIER_LABELS = {0: "2u", 1: "4u", 2: "8u", 3: "50%", 4: "ALL"}
    while not done:
        action, _ = model.predict(obs, action_masks=env.action_masks(), deterministic=False)
        if hasattr(action, "__len__"):
            act_id, tier_id = int(action[0]), int(action[1])
        else:
            act_id, tier_id = int(action), 2
        obs, reward, terminated, truncated, info = env.step(action)
        total_reward += reward
        last_frame = info.get("frame", last_frame)
        action_counts[act_id] += 1
        done = terminated or truncated
        mins, secs = divmod(last_frame // 30, 60)
        ts = f"{mins:02d}:{secs:02d}"
        if info.get("fac1", 0) >= 1 and "T1 Lab BUILT" not in milestones:
            milestones["T1 Lab BUILT"] = ts
        if info.get("con_count", 0) >= 1 and "1st Con BUILT" not in milestones:
            milestones["1st Con BUILT"] = ts
        if info.get("fac2", 0) >= 1 and "T2 Lab BUILT" not in milestones:
            milestones["T2 Lab BUILT"] = ts
        if act_id in (6, 35, 37, 38) and ACTION_NAMES[act_id] not in milestones:
            milestones[ACTION_NAMES[act_id]] = ts

        if act_id != 0:
            label = ACTION_NAMES.get(act_id, str(act_id))
            if 11 <= act_id <= 26:
                label = f"{label} [{TIER_LABELS.get(tier_id, '8u')}]"
            line = f"[{ts}] {label:<31} | Rew: {reward:+.3f} | Total: {total_reward:+.2f}"
            print(line)
            log_lines.append(line)
except KeyboardInterrupt:
    print("\nClosing watch window...")
finally:
    env.close()
    os.system("taskkill /F /IM spring.exe >nul 2>&1")
    mins, secs = divmod(last_frame // 30, 60)
    summary = [
        "\n=== WATCH MATCH SUMMARY ===",
        f"Opponent: {opp_name} | Duration: {mins:02d}:{secs:02d} | Total Reward: {total_reward:+.2f}",
        "Milestones: " + ", ".join(f"{k}@{v}" for k, v in milestones.items()),
        "Action Counts:",
    ]
    for k, cnt in sorted(action_counts.items()):
        summary.append(f"  [{k:02d}] {ACTION_NAMES.get(k, k):<26}: {cnt}")
    summary_text = "\n".join(summary)
    print(summary_text)
    with open(log_out_path, "w", encoding="utf-8") as lf:
        lf.write("\n".join(log_lines) + "\n" + summary_text + "\n")
    print(f"Full match log saved to: {log_out_path}")
