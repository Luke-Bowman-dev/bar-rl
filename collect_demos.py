import json
import os
import random
import re
import subprocess
import time
from concurrent.futures import ProcessPoolExecutor
import numpy as np
from bar_env import BAR_DATA, BeyondAllReasonEnv

BASE_DIR = r"C:\ml_projects\bar-rl"
NUM_WORKERS = 6
MATCHES_PER_WORKER = 10  # 6 x 10 = 60 BARb vs BARb matches (~40,000+ transitions)


def run_record_worker(worker_id):
    helper = BeyondAllReasonEnv(env_id=worker_id, headless=True, opponent="BARb")
    script_path = os.path.join(helper.write_dir, "_script.txt")
    log_path = os.path.join(helper.write_dir, "infolog.txt")

    with open(script_path, "r", encoding="utf-8") as f:
        base_sc = f.read()

    base_sc = re.sub(r"^\[ai1\]\s*\{[^\}]*\}\s*", "", base_sc, flags=re.MULTILINE)
    base_sc = re.sub(r"(\[player0\]\s*\{)", r"\1\n\tspectator=1;", base_sc, count=1)
    ai1_block = "[ai1]\n{\n\tteam=0;\n\tisfromdemo=0;\n\thost=0;\n\tname=BARb_0;\n\tversion=stable;\n\tshortname=BARb;\n}\n"
    base_sc = re.sub(r"(\[ai0\][^\[]*?)shortname=[^;]+;", r"\1shortname=CircuitAI;", base_sc, flags=re.DOTALL)
    base_sc = base_sc.replace("[ai0]", ai1_block + "[ai0]", 1)

    all_obs, all_acts = [], []
    for m in range(MATCHES_PER_WORKER):
        sc = base_sc
        if len(helper.available_maps) >= 2:
            chosen_map = random.choice(helper.available_maps)
            sc = re.sub(r"mapname=[^;]+;", f"mapname={chosen_map};", sc)
        with open(script_path, "w", encoding="utf-8") as f:
            f.write(sc)

        if os.path.exists(log_path):
            try:
                os.remove(log_path)
            except OSError:
                pass

        proc = subprocess.Popen(
            [helper.engine_exe, "--write-dir", helper.write_dir, "--isolation", script_path],
            cwd=BAR_DATA, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
        start = time.time()
        while proc.poll() is None and (time.time() - start) < 240:
            time.sleep(1.0)
        if proc.poll() is None:
            proc.kill()
        if not os.path.exists(log_path):
            continue
        m_obs, m_acts, won = [], [], False
        with open(log_path, "r", encoding="utf-8", errors="ignore") as lf:
            for line in lf:
                idx = line.find("RL_DEMO:")
                if idx != -1:
                    try:
                        act_s, js = line[idx + 8:].strip().split("|", 1)
                        st = json.loads(js)
                        act_int = int(act_s)
                        if 0 <= act_int < 24:
                            m_obs.append(helper._encode_obs(st))
                            m_acts.append(act_int)
                        if st.get("won"):
                            won = True
                    except Exception as ex:
                        print("Parse err:", ex)
                        break

        if m_obs and (won or len(m_obs) > 600):
            all_obs.extend(m_obs)
            all_acts.extend(m_acts)
        print(f"[Worker {worker_id}] Match {m+1}/{MATCHES_PER_WORKER}: {len(m_obs)} steps (won={won})")

    return all_obs, all_acts


if __name__ == "__main__":
    print(f"Recording {NUM_WORKERS * MATCHES_PER_WORKER} BARb vs BARb v3 matches at 20x speed...")
    with ProcessPoolExecutor(max_workers=NUM_WORKERS) as ex:
        results = list(ex.map(run_record_worker, range(NUM_WORKERS)))

    obs_list, act_list = [], []
    for o, a in results:
        obs_list.extend(o)
        act_list.extend(a)

    obs_arr = np.array(obs_list, dtype=np.float32)
    act_arr = np.array(act_list, dtype=np.int64)
    out_path = os.path.join(BASE_DIR, "demos_dataset.npz")
    np.savez_compressed(out_path, obs=obs_arr, acts=act_arr)
    print(f"Saved {len(act_arr):,} BARb demonstration steps (shape={obs_arr.shape}) to {out_path}!")
