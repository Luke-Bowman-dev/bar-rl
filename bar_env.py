import glob, json, os, random, re, shutil, subprocess, time
import gymnasium as gym
import numpy as np
from gymnasium import spaces
from sb3_contrib import MaskablePPO

BAR_DATA = r"C:\Program Files\Beyond-All-Reason\data"
WORKERS_ROOT = r"C:\ml_projects\bar-rl\workers"
POOL_DIR = r"C:\ml_projects\bar-rl\models_v7\pool"
CURRICULUM_PATH = r"C:\ml_projects\bar-rl\models_v7\curriculum.json"

OBS_SIZE = 77
ACTION_SIZE = 21
SHARED_DIRS = ["engine", "packages", "pool", "maps", "rapid", "pkgs", "games"]

PREFERRED_1V1_MAPS = [
    "Faster Than Light 1.1",
    "Red Comet Remake 1.8",
    "Quicksilver Remake 1.24",
    "Avalanche 3.4",
    "Comet Catcher Remake 1.8",
]

CURRICULUM_STAGES = {
    1: {"name": "Stage 1: SimpleAI (100%)", "opponent": "SimpleAI", "difficulty": "normal", "self_play_ratio": 0.0},
    2: {"name": "Stage 2: BARb Easy (100%)", "opponent": "BARb", "difficulty": "easy", "self_play_ratio": 0.0},
    3: {"name": "Stage 3: BARb Medium (75%) + SP (25%)", "opponent": "BARb", "difficulty": "medium", "self_play_ratio": 0.25},
    4: {"name": "Stage 4: BARb Hard (50%) + SP (50%)", "opponent": "BARb", "difficulty": "hard", "self_play_ratio": 0.50},
}


class BeyondAllReasonEnv(gym.Env):
    metadata = {"render_modes": ["human"]}

    def __init__(self, env_id=0, headless=True, opponent="BARb", self_play_ratio=0.0, side=None, difficulty="easy"):
        super().__init__()
        self.env_id = env_id
        self.headless = headless
        self.opponent = opponent
        self.self_play_ratio = self_play_ratio
        self.side = side
        self.difficulty = difficulty
        self.action_space = spaces.Discrete(ACTION_SIZE)
        self.observation_space = spaces.Box(-5.0, 5.0, shape=(OBS_SIZE,), dtype=np.float32)

        self.write_dir = os.path.join(WORKERS_ROOT, f"worker_{env_id}")
        self.infolog_path = os.path.join(self.write_dir, "infolog.txt")
        self.act_path = os.path.join(self.write_dir, "LuaUI", "Config", "rl_action.txt")
        self.script_path = os.path.join(self.write_dir, "_script.txt")
        self.last_mask = np.ones(ACTION_SIZE, dtype=bool)
        self._setup_worker_dir()

        exe = "spring-headless.exe" if headless else "spring.exe"
        engines = glob.glob(os.path.join(BAR_DATA, "engine", "*", exe))
        if not engines:
            raise FileNotFoundError(f"Could not find {exe} in {BAR_DATA}\\engine")
        self.engine_exe = max(engines, key=os.path.getmtime)
        self.proc, self.log_file, self.seq = None, None, 0
        self.prev_m_inc, self.prev_ally_army, self.prev_en_vis = 0.0, 0.0, 0.0
        self.current_stage = 1
    def _setup_worker_dir(self):
        os.makedirs(os.path.join(self.write_dir, "LuaUI", "Config"), exist_ok=True)
        os.makedirs(POOL_DIR, exist_ok=True)
        with open(self.act_path, "w", encoding="utf-8") as af:
            af.write("0:0\n")
        for d in SHARED_DIRS:
            src, dst = os.path.join(BAR_DATA, d), os.path.join(self.write_dir, d)
            if os.path.exists(src) and not os.path.exists(dst):
                subprocess.run(["cmd", "/c", "mklink", "/J", dst, src], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for fname in ["springsettings.cfg", "_script.txt", "chobby_config.json", "config.json"]:
            src = os.path.join(BAR_DATA, fname)
            if os.path.exists(src):
                dst = os.path.join(self.write_dir, fname)
                shutil.copy2(src, dst)
                if fname == "springsettings.cfg":
                    with open(dst, "r", encoding="utf-8") as cf:
                        cc = cf.read()
                    spd = "20" if self.headless else "2"
                    min_s = "20" if self.headless else "0.3"
                    cc += f"\nInitialSpeed = {spd}\nMinSpeed = {min_s}\nMaxSpeed = {spd}\nRecordDemo = {0 if self.headless else 1}\n"
                    with open(dst, "w", encoding="utf-8") as cf:
                        cf.write(cc)

    def _get_curriculum_cfg(self):
        stage = 1
        if os.path.exists(CURRICULUM_PATH):
            try:
                with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                    stage = int(json.load(cf).get("stage", 1))
            except Exception:
                stage = 1
        self.current_stage = max(1, min(4, stage))
        return CURRICULUM_STAGES[self.current_stage]

    def _randomize_script(self, script_file):
        src_template = os.path.join(BAR_DATA, "_script.txt")
        target = src_template if os.path.exists(src_template) else script_file
        if not os.path.exists(target):
            return
        with open(target, "r", encoding="utf-8") as sf:
            sc = sf.read()
        cfg = self._get_curriculum_cfg()
        opp = cfg["opponent"] if self.headless else self.opponent
        diff = cfg["difficulty"] if self.headless else self.difficulty
        sc = re.sub(r"gametype=[^;]+;", "gametype=BAR RL Headless v0.1;", sc, flags=re.I)
        sc = re.sub(r"\[ai1\]\s*\{[^[]*", "", sc, count=1)
        sc = re.sub(r"numusers=\d+;", "numusers=2;", sc)
        sc = re.sub(r"spectator=\d+;", "spectator=0;", sc)
        sc = re.sub(r"startpostype=\d+;", "startpostype=1;", sc)
        sc = re.sub(r"gamestartdelay=\d+;", "gamestartdelay=0;", sc)
        ai_ver = "stable" if opp == "BARb" else "<not-versioned>"
        ai_opts = f"\n\t\t[options]\n\t\t{{\n\t\t\tprofile={diff};\n\t\t}}" if opp == "BARb" else ""
        sc = re.sub(
            r"\[ai0\]\s*\{[^[]*",
            f"[ai0]\n\t{{\n\t\tteam=1;\n\t\tisfromdemo=0;\n\t\thost=0;\n\t\tname={opp}_Opp;\n\t\tversion={ai_ver};\n\t\tshortname={opp};{ai_opts}\n\t}}\n\t",
            sc, count=1,
        )
        t0_side = self.side if self.side else random.choice(["Armada", "Cortex"])
        sc = re.sub(r"(\[team0\]\s*\{[^}]*?)side=[^;]+;", rf"\1side={t0_side};", sc, count=1, flags=re.S)
        sc = re.sub(r"side=Random;", lambda _: f"side={random.choice(['Armada', 'Cortex'])};", sc)
        sc = re.sub(r"mapname=[^;]+;", f"mapname={random.choice(PREFERRED_1V1_MAPS)};", sc)
        with open(script_file, "w", encoding="utf-8") as sf:
            sf.write(sc)

    def _launch_engine(self):
        self.close()
        self._randomize_script(self.script_path)
        time.sleep(0.3)
        with open(self.act_path, "w", encoding="utf-8") as f:
            f.write("0:0\n")
        if os.path.exists(self.infolog_path):
            try:
                os.remove(self.infolog_path)
            except PermissionError:
                pass
        self.proc = subprocess.Popen([self.engine_exe, "--write-dir", self.write_dir, "--isolation", self.script_path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(150):
            if os.path.exists(self.infolog_path) and os.path.getsize(self.infolog_path) > 0:
                break
            time.sleep(0.1)
        self.log_file = open(self.infolog_path, "r", encoding="utf-8", errors="ignore")
    def _read_next_state(self, timeout=45.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            pos = self.log_file.tell()
            line = self.log_file.readline()
            if not line or not line.endswith("\n"):
                if line:
                    self.log_file.seek(pos)
                if self.proc and self.proc.poll() is not None:
                    return None
                time.sleep(0.005)
                continue
            idx = line.find("RL_STATE:")
            if idx != -1:
                try:
                    return json.loads(line[idx + 9:].strip())
                except json.JSONDecodeError:
                    continue
        return None

    def action_masks(self):
        return self.last_mask

    def _extract_mask(self, state):
        if not state or len(state.get("action_mask", ())) != ACTION_SIZE:
            return np.ones(ACTION_SIZE, dtype=bool)
        m = np.array([bool(x) for x in state["action_mask"]], dtype=bool)
        if not m.any():
            m[:] = True
        return m

    def _encode_obs(self, state):
        if state is None:
            return np.zeros(OBS_SIZE, dtype=np.float32)
        e, b = state["econ"], state["base"]
        spots = max(float(e.get("spots", 1)), 1.0)
        my_m, en_m = float(e.get("my_mex", 0)), float(e.get("en_mex", 0))
        econ_vec = np.array([
            e["m_ratio"], e["e_ratio"], np.tanh(e["m_inc"] / 50.0), np.tanh(e["m_net"] / 30.0),
            np.tanh(e["e_inc"] / 500.0), np.tanh(e["e_net"] / 200.0), e["w_min"], e["w_max"], e["com_hp"],
            np.tanh(e["bp"] / 500.0), min(e["fac1"] / 2.0, 1.0), min(e["fac2"] / 2.0, 1.0), float(e["air"]),
            min(e["cons"] / 5.0, 1.0), min(e["idle"] / 4.0, 1.0), min(e["rads"] / 3.0, 1.0),
            float(e["rad_cov"]), float(e["moho_rat"]), my_m / spots, en_m / spots,
            max(0.0, spots - my_m - en_m) / spots, min(e["blips"] / 15.0, 1.0),
            min(state.get("frame", 0) / 36000.0, 1.0), float(e.get("last_act", 0)) / 21.0,
        ], dtype=np.float32)
        base_vec = np.array([
            np.tanh(b["sdef"] / 1500.0), np.tanh(b["army"] / 2500.0), min(b["radar"] / 10.0, 1.0),
            float(b["com"]), min(b["labs"] / 3.0, 1.0), np.tanh(b["allyAtBase"] / 2500.0),
        ], dtype=np.float32)
        lane_vec = []
        for l in state.get("lanes", ())[:3]:
            lane_vec.extend([
                np.tanh(l["ally"] / 2500.0), np.tanh(l["enVis"] / 2500.0), min(l["radar"] / 8.0, 1.0),
                min(l["enCon"] / 3.0, 1.0), np.tanh(l["sdef"] / 1000.0), float(l["com"]),
                float(l["dist"]), float(l["hasRad"]), min(l["myMex"] / 5.0, 1.0),
                min(l["enMex"] / 5.0, 1.0), np.tanh(l["wreck"] / 800.0), float(l["dmg"]),
                float(l.get("pass", 1.0)),
            ])
        lane_arr = np.array(lane_vec if len(lane_vec) == 39 else [0.0] * 39, dtype=np.float32)
        mr, er = state.get("my_roles", {}), state.get("en_roles", {})
        role_vec = np.array([
            np.tanh(mr.get("raider", 0) / 1500.0), np.tanh(mr.get("skirm", 0) / 1500.0),
            np.tanh(mr.get("riot_assault", 0) / 1500.0), np.tanh(mr.get("t2", 0) / 2500.0),
            er.get("raider", 0) > 0, np.tanh(er.get("skirm", 0) / 1500.0),
            np.tanh(er.get("riot_assault", 0) / 1500.0), np.tanh(er.get("t2", 0) / 2500.0),
        ], dtype=np.float32)
        return np.concatenate([econ_vec, base_vec, lane_arr, role_vec])

    def _compute_reward(self, state):
        if state is None:
            return -2.0
        e = state["econ"]
        frame = state.get("frame", 0)
        rew = 0.0
        m_gain = e["m_inc"] - self.prev_m_inc
        if m_gain > 0:
            rew += 0.8 * m_gain
        self.prev_m_inc = e["m_inc"]
        ally_now = sum(state.get("my_roles", {}).values())
        en_now = sum(state.get("en_roles", {}).values())
        rew += 0.004 * (ally_now - self.prev_ally_army) + 0.010 * max(0.0, self.prev_en_vis - en_now)
        self.prev_ally_army, self.prev_en_vis = ally_now, en_now
        if e.get("wasted", 0) == 1:
            rew -= 0.02
        if frame >= 2400 and e["fac1"] < 1:
            rew -= 0.05
        is_done = bool(state.get("game_over", False)) or (frame > 36000)
        if is_done:
            won = bool(state.get("won", False))
            eco_win = (e["m_inc"] > 12.0) and (e["my_mex"] > e["en_mex"] + 2)
            self.last_effective_win = bool(won or eco_win)
            rew += 100.0 if self.last_effective_win else -100.0
        return float(rew)

    def reset(self, seed=None, options=None):
        super().reset(seed=seed)
        self.seq, self.prev_m_inc, self.prev_ally_army, self.prev_en_vis = 0, 0.0, 0.0, 0.0
        self.last_effective_win = False
        self._launch_engine()
        st = self._read_next_state(timeout=120.0)
        self.last_mask = self._extract_mask(st)
        return self._encode_obs(st), {}

    def step(self, action):
        self.seq += 1
        with open(self.act_path, "w", encoding="utf-8") as f:
            f.write(f"{self.seq}:{int(action)}\n")
        st = self._read_next_state(timeout=60.0)
        if st is None:
            return np.zeros(OBS_SIZE, dtype=np.float32), -2.0, True, False, {"effective_win": False}
        self.last_mask = self._extract_mask(st)
        rew = self._compute_reward(st)
        done = bool(st.get("game_over", False))
        trunc = st.get("frame", 0) > 36000
        return self._encode_obs(st), rew, done, trunc, {"frame": st.get("frame", 0), "effective_win": self.last_effective_win}

    def close(self):
        if self.log_file:
            self.log_file.close(); self.log_file = None
        if self.proc:
            if self.proc.poll() is None:
                self.proc.kill()
            try:
                self.proc.wait(timeout=5)
            except Exception:
                pass
            self.proc = None
