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
barb_diff = next((diff_flags[a] for a in sys.argv[1:] if a in diff_flags), "easy")
ckpts = glob.glob(os.path.join(MODELS_DIR, "bar_ppo_v7_*_steps.zip"))
model_path = max(ckpts, key=os.path.getmtime) if ckpts else os.path.join(MODELS_DIR, "bar_ppo_v7_latest.zip")

env = BeyondAllReasonEnv(env_id=99, headless=False, opponent="BARb", side="Cortex" if "--cortex" in sys.argv[1:] else None, difficulty=barb_diff)
model = MaskablePPO.load(model_path, device="cpu") if os.path.exists(model_path) else MaskablePPO("MlpPolicy", env, device="cpu")
print(f"Loaded: {model_path if os.path.exists(model_path) else 'Untrained Random Policy'} vs BARb ({barb_diff})")

counts, last_frame, total_rew, lines = Counter(), 0, 0.0, []
try:
    obs, _ = env.reset()
    done = False
    while not done:
        act, _ = model.predict(obs, action_masks=env.action_masks(), deterministic=False)
        act_id = int(act)
        obs, rew, term, trunc, info = env.step(act_id)
        total_rew += rew; last_frame = info.get("frame", last_frame); counts[act_id] += 1; done = term or trunc
        m, s = divmod(last_frame // 30, 60)
        if act_id != 0:
            line = f"[{m:02d}:{s:02d}] {ACTION_NAMES.get(act_id, act_id):<25} | Rew: {rew:+.2f} | Total: {total_rew:+.1f}"
            print(line); lines.append(line)
finally:
    env.close(); os.system("taskkill /F /IM spring.exe >nul 2>&1")
    os.makedirs(r"C:\ml_projects\bar-rl\logs_v7", exist_ok=True)
    with open(r"C:\ml_projects\bar-rl\logs_v7\last_watch_match.txt", "w", encoding="utf-8") as lf:
        lf.write("\n".join(lines) + f"\nTotal Reward: {total_rew:+.2f}\n")
