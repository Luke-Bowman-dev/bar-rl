import glob, json, os, random, re, shutil, subprocess, time
import gymnasium as gym
import numpy as np
from gymnasium import spaces
from sb3_contrib import MaskablePPO


BAR_DATA = r"C:\Program Files\Beyond-All-Reason\data"
WORKERS_ROOT = r"C:\ml_projects\bar-rl\workers"
POOL_DIR = r"C:\ml_projects\bar-rl\models\pool"

OBS_SIZE = 111
ACTION_SIZE = 39
SQUAD_TIERS = 5
TOTAL_MASK_SIZE = ACTION_SIZE + SQUAD_TIERS
SHARED_DIRS = ["engine", "packages", "pool", "maps", "rapid", "pkgs", "games"]

PREFERRED_1V1_MAPS = [
    "Faster Than Light 1.1",
    "Red Comet Remake 1.8",
    "Quicksilver Remake 1.24",
    "Avalanche 3.4",
    "Comet Catcher Remake 1.8",
]

CURRICULUM_PATH = r"C:\ml_projects\bar-rl\models\curriculum.json"

CURRICULUM_STAGES = {
    1: {"name": "Stage 1: SimpleAI (100%)", "opponent": "SimpleAI", "difficulty": "normal", "self_play_ratio": 0.0},
    2: {"name": "Stage 2: BARb Medium (50%) + Self-Play (50%)", "opponent": "BARb", "difficulty": "medium", "self_play_ratio": 0.50},
    3: {"name": "Stage 3: BARb Hard (50%) + Self-Play (50%)", "opponent": "BARb", "difficulty": "hard", "self_play_ratio": 0.50},
    4: {"name": "Stage 4: BARb Hard (25%) + Self-Play (75%)", "opponent": "BARb", "difficulty": "hard", "self_play_ratio": 0.75},
}



class BeyondAllReasonEnv(gym.Env):
    metadata = {"render_modes": ["human"]}

    def __init__(self, env_id=0, headless=True, opponent="BARb", self_play_ratio=0.75, side=None, difficulty="hard"):
        super().__init__()
        self.env_id = env_id
        self.headless = headless
        self.opponent = opponent
        self.self_play_ratio = self_play_ratio
        self.side = side
        self.difficulty = difficulty
        self.action_space = spaces.MultiDiscrete([ACTION_SIZE, SQUAD_TIERS])
        self.observation_space = spaces.Box(-5.0, 5.0, shape=(OBS_SIZE,), dtype=np.float32)

        self.write_dir = os.path.join(WORKERS_ROOT, f"worker_{env_id}")
        self.infolog_path = os.path.join(self.write_dir, "infolog.txt")
        self.act_path = os.path.join(self.write_dir, "LuaUI", "Config", "rl_action.txt")
        self.act1_path = os.path.join(self.write_dir, "LuaUI", "Config", "rl_action_1.txt")
        self.opp_model = None
        self.opp_model_path = None
        self.last_mask = np.ones(TOTAL_MASK_SIZE, dtype=bool)
        self.script_path = os.path.join(self.write_dir, "_script.txt")
        self.available_maps = list(PREFERRED_1V1_MAPS)
        self._setup_worker_dir()

        exe = "spring-headless.exe" if headless else "spring.exe"
        engines = glob.glob(os.path.join(BAR_DATA, "engine", "*", exe))
        if not engines:
            raise FileNotFoundError(f"Could not find {exe} in {BAR_DATA}\\engine")
        self.engine_exe = max(engines, key=os.path.getmtime)
        self.proc, self.log_file, self.seq = None, None, 0
        self.prev_m_inc, self.prev_e_inc, self.prev_bp = 0.0, 0.0, 0.0
        self.prev_army_metal, self.prev_bldg_metal, self.prev_enemy_metal = 0.0, 0.0, 0.0
        self.prev_en_m_inc, self.prev_en_e_inc = None, None
        self.prev_dmg_dealt = 0.0
        self.last_aggression_frame = 0
        self.com_alive = True
        self.got_first_lab = False
        self.got_first_t2_lab = False
    def _setup_worker_dir(self):
        os.makedirs(os.path.join(self.write_dir, "LuaUI", "Widgets"), exist_ok=True)
        os.makedirs(os.path.join(self.write_dir, "LuaUI", "Config"), exist_ok=True)
        os.makedirs(POOL_DIR, exist_ok=True)

        for d in SHARED_DIRS:
            src = os.path.join(BAR_DATA, d)
            dst = os.path.join(self.write_dir, d)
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
                    init_s = "20" if self.headless else "2"
                    min_s = "20" if self.headless else "0.3"
                    max_s = "20" if self.headless else "2"
                    cc += f"\nInitialSpeed = {init_s}\nMinSpeed = {min_s}\nMaxSpeed = {max_s}\n"
                    with open(dst, "w", encoding="utf-8") as cf:
                        cf.write(cc)
                if fname == "_script.txt":
                    self._randomize_script(dst)

    def _load_random_pool_opponent(self):
        pool_zips = sorted(glob.glob(os.path.join(POOL_DIR, "*.zip")), key=os.path.getmtime)
        if not pool_zips:
            self.opp_model, self.opp_model_path = None, None
            return False
        chosen = random.choice(pool_zips)
        if chosen != self.opp_model_path or self.opp_model is None:
            try:
                self.opp_model = MaskablePPO.load(chosen, device="cpu")
                self.opp_model_path = chosen
            except Exception:
                self.opp_model, self.opp_model_path = None, None
                return False
        return True

    def _get_curriculum_cfg(self):
        stage = 1
        if os.path.exists(CURRICULUM_PATH):
            try:
                with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                    stage = int(json.load(cf).get("stage", 1))
            except Exception:
                stage = 1
        stage = max(1, min(4, stage))
        self.current_stage = stage
        return CURRICULUM_STAGES[stage]

    def _randomize_script(self, script_file):
        if not os.path.exists(script_file):
            return
        with open(script_file, "r", encoding="utf-8") as sf:
            sc = sf.read()
        sc = re.sub(r"gametype=[^;]+;", "gametype=BAR RL Headless v0.1;", sc)

        cfg = self._get_curriculum_cfg()
        self.is_self_play = False
        if self.headless:
            sp_ratio = cfg["self_play_ratio"]
            base_opp = cfg["opponent"]
            diff = cfg["difficulty"]
        else:
            sp_ratio = self.self_play_ratio
            base_opp = self.opponent
            diff = getattr(self, "difficulty", "hard")

        if base_opp != "BARb" and sp_ratio <= 0.0:
            opp = base_opp
        elif random.random() < sp_ratio and self._load_random_pool_opponent():
            opp = "NullAI"
            self.is_self_play = True
        else:
            opp = base_opp

        sp_flag = "1" if self.is_self_play else "0"
        if re.search(r"rl_selfplay=[^;]+;", sc):
            sc = re.sub(r"rl_selfplay=[^;]+;", f"rl_selfplay={sp_flag};", sc)
        else:
            sc = re.sub(r"(\[modoptions\]\s*\{)", rf"\1\n\trl_selfplay={sp_flag};", sc, count=1)

        src_template = os.path.join(BAR_DATA, "_script.txt")
        if os.path.exists(src_template):
            with open(src_template, "r", encoding="utf-8") as tf:
                sc = tf.read()
            sc = re.sub(r"gametype=[^;]+;", "gametype=BAR RL Headless v0.1;", sc, flags=re.I)
            if re.search(r"rl_selfplay=[^;]+;", sc):
                sc = re.sub(r"rl_selfplay=[^;]+;", f"rl_selfplay={sp_flag};", sc)
            else:
                sc = re.sub(r"(\[modoptions\]\s*\{)", rf"\1\n\trl_selfplay={sp_flag};", sc, count=1)

        sc = re.sub(r"\[ai1\]\s*\{[^[]*", "", sc, count=1)
        sc = re.sub(r"numusers=\d+;", "numusers=2;", sc)
        sc = re.sub(r"spectator=\d+;", "spectator=0;", sc)
        sc = re.sub(r"startpostype=\d+;", "startpostype=1;", sc)
        sc = re.sub(r"gamestartdelay=\d+;", "gamestartdelay=0;", sc)
        sc = re.sub(r"mapmetadata_startbox[^;]*;", "", sc, flags=re.I)

        ai_ver = "stable" if opp == "BARb" else "<not-versioned>"
        ai_opts = f"\n\t\t[options]\n\t\t{{\n\t\t\tprofile={diff};\n\t\t}}" if opp == "BARb" else ""
        sc = re.sub(
            r"\[ai0\]\s*\{[^[]*",
            f"[ai0]\n\t{{\n\t\tteam=1;\n\t\tisfromdemo=0;\n\t\thost=0;\n\t\tname={opp}_Opponent;\n\t\tversion={ai_ver};\n\t\tshortname={opp};{ai_opts}\n\t}}\n\t",
            sc,
            count=1,
        )

        t0_side = self.side if self.side else random.choice(["Armada", "Cortex"])
        sc = re.sub(r"(\[team0\]\s*\{[^}]*?)side=[^;]+;", rf"\1side={t0_side};", sc, count=1, flags=re.S)
        sc = re.sub(r"side=Random;", lambda _: f"side={random.choice(['Armada', 'Cortex'])};", sc)
        if len(self.available_maps) >= 2:
            chosen_map = random.choice(self.available_maps)
            sc = re.sub(r"mapname=[^;]+;", f"mapname={chosen_map};", sc)
        with open(script_file, "w", encoding="utf-8") as sf:
            sf.write(sc)


    def _cleanup_old_replays(self):
        demos_dir = os.path.join(self.write_dir, "demos")
        if os.path.exists(demos_dir):
            replays = sorted(glob.glob(os.path.join(demos_dir, "*.sdfz")), key=os.path.getmtime)
            for old_rep in replays[:-5]:
                try:
                    os.remove(old_rep)
                except OSError:
                    pass

    def _launch_engine(self):
        self.close()
        self._cleanup_old_replays()
        self._randomize_script(self.script_path)
        time.sleep(0.4)
        with open(self.act_path, "w", encoding="utf-8") as f:
            f.write("0:0\n")
        with open(self.act1_path, "w", encoding="utf-8") as f:
            f.write("0:0\n")

        if os.path.exists(self.infolog_path):
            try:
                os.remove(self.infolog_path)
            except PermissionError:
                pass

        self.proc = subprocess.Popen(
            [self.engine_exe, "--write-dir", self.write_dir, self.script_path],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )

        for _ in range(150):
            if os.path.exists(self.infolog_path) and os.path.getsize(self.infolog_path) > 0:
                break
            time.sleep(0.1)

        self.log_file = open(self.infolog_path, "r", encoding="utf-8", errors="ignore")

    def _read_next_state(self, timeout=30.0):
        deadline = time.time() + timeout
        state0 = None
        while time.time() < deadline:
            pos = self.log_file.tell()
            line = self.log_file.readline()
            if not line or not line.endswith("\n"):
                if line:
                    self.log_file.seek(pos)
                if state0 is not None:
                    return state0
                if self.proc and self.proc.poll() is not None:
                    return None
                time.sleep(0.005)
                continue

            idx1 = line.find("RL_STATE_1:")
            if idx1 != -1 and self.is_self_play and self.opp_model is not None:
                try:
                    state1 = json.loads(line[idx1 + 11:].strip())
                    obs1 = self._encode_obs(state1)
                    is_opp_md = isinstance(self.opp_model.action_space, spaces.MultiDiscrete)
                    mask1 = self._extract_mask(state1) if is_opp_md else self._extract_mask(state1)[:ACTION_SIZE]
                    act1, _ = self.opp_model.predict(obs1, action_masks=mask1, deterministic=False)
                    if is_opp_md:
                        a1_id, a1_tier = int(act1[0]), int(act1[1])
                    else:
                        a1_id, a1_tier = int(act1), 2
                    with open(self.act1_path, "w", encoding="utf-8") as f1:
                        f1.write(f"{self.seq + 1}:{a1_id}:{a1_tier}\n")
                except Exception:
                    pass
                continue

            idx0 = line.find("RL_STATE:")
            if idx0 != -1:
                try:
                    state0 = json.loads(line[idx0 + 9:].strip())
                    if not self.is_self_play:
                        return state0
                except json.JSONDecodeError:
                    continue
        return state0

    def action_masks(self):
        return self.last_mask

    def _extract_mask(self, state):
        full = np.ones(TOTAL_MASK_SIZE, dtype=bool)
        if not state or "action_mask" not in state:
            return full
        raw = state["action_mask"]
        if len(raw) != ACTION_SIZE:
            return full
        m = np.array([bool(x) for x in raw], dtype=bool)
        if not m.any():
            m[:] = True
        full[:ACTION_SIZE] = m
        return full

    def _encode_obs(self, state):
        if state is None:
            return np.zeros(OBS_SIZE, dtype=np.float32)
        e = state["econ"]
        econ_vec = np.array([
            e["m_ratio"], e["e_ratio"],
            np.tanh(e["m_inc"] / 50.0), np.tanh(e["m_pull"] / 50.0),
            np.tanh(e["e_inc"] / 500.0), np.tanh(e["e_pull"] / 500.0),
            e["wind_min"] / 25.0, e["wind_max"] / 25.0,
            e["com_hp"], np.tanh(e["build_power"] / 500.0),
            min(e["fac1"] / 3.0, 1.0), min(e["fac2"] / 2.0, 1.0),
            np.tanh(e["army_metal"] / 3000.0), np.tanh(e["enemy_metal"] / 3000.0),
            min(e.get("idle_cons", 0) / 5.0, 1.0), float(e.get("under_attack", 0)),
            float(e.get("apm_ratio", 1.0)), min(float(e.get("min_threat", 1.42)) / 1.42, 1.0),
            float(e.get("last_target_cell", 0.0)), 0.0,
            float(e.get("pending_lab", 0)), min(float(e.get("pending_mex", 0)) / 3.0, 1.0),
            min(float(e.get("pending_econ", 0)) / 5.0, 1.0),
        ], dtype=np.float32)

        grid_vec = np.zeros(80, dtype=np.float32)
        for i, cell in enumerate(state.get("grid", ())[:16]):
            base = i * 5
            grid_vec[base] = np.tanh(cell.get("ally", 0.0) / 1500.0)
            grid_vec[base + 1] = np.tanh(cell.get("enemy", 0.0) / 1500.0)
            grid_vec[base + 2] = np.tanh(cell.get("wreck", 0.0) / 800.0)
            grid_vec[base + 3] = np.tanh(cell.get("static_def", 0.0) / 600.0)
            grid_vec[base + 4] = float(cell.get("passability", 1.0))

        ar = state.get("ally_roles", {})
        er = state.get("enemy_roles", {})
        a_tot = max(sum(ar.values()), 1.0)
        e_tot = max(sum(er.values()), 1.0)
        roles_vec = np.array([
            ar.get("raider", 0.0) / a_tot, ar.get("riot", 0.0) / a_tot,
            ar.get("skirm", 0.0) / a_tot, ar.get("t2", 0.0) / a_tot,
            er.get("raider", 0.0) / e_tot, er.get("riot", 0.0) / e_tot,
            er.get("skirm", 0.0) / e_tot, er.get("t2", 0.0) / e_tot,
        ], dtype=np.float32)

        return np.concatenate([econ_vec, grid_vec, roles_vec])

    def _compute_reward(self, state, action=None):
        if state is None:
            return -2.0
        e = state["econ"]
        frame = state.get("frame", 0)
        reward = 0.0
        early_mult = 1.75 if frame < 9000 else 1.0

        m_gain = e["m_inc"] - self.prev_m_inc
        if m_gain > 0:
            reward += 1.50 * m_gain
        self.prev_m_inc = e["m_inc"]

        e_gain = e["e_inc"] - self.prev_e_inc
        if e_gain > 0:
            reward += 0.025 * e_gain
        self.prev_e_inc = e["e_inc"]

        bp_gain = e["build_power"] - self.prev_bp
        if bp_gain > 0:
            reward += 0.001 * bp_gain
        self.prev_bp = e["build_power"]

        if not self.got_first_lab and e["fac1"] >= 1 and e["m_inc"] >= 4.0:
            self.got_first_lab = True
            reward += 1.5

        if not getattr(self, "queued_t2_lab", False) and e["fac1"] >= 1 and e.get("pending_lab", 0) == 1:
            self.queued_t2_lab = True
            reward += 3.0

        if not self.got_first_t2_lab and e["fac2"] >= 1:
            self.got_first_t2_lab = True
            reward += 10.0

        t2_metal = float(state.get("ally_roles", {}).get("t2", 0.0))
        if t2_metal > 0:
            reward += 0.003

        if frame >= 900 and (e["m_inc"] < 3.5 or e["e_inc"] < 40.0):
            reward -= 0.050
        if frame >= 2700 and e["fac1"] < 1:
            reward -= 0.025

        if e["e_ratio"] < 0.10 and e["e_pull"] > e["e_inc"]:
            deficit_ratio = min((e["e_pull"] - e["e_inc"]) / max(e["e_inc"], 1.0), 2.0)
            reward -= (0.055 + 0.030 * deficit_ratio) * early_mult

        if e["m_ratio"] < 0.08 and e["m_pull"] > e["m_inc"] * 1.15:
            reward -= 0.030 * early_mult

        if e["m_ratio"] > 0.85:
            reward -= 0.035 * early_mult
        if e["e_ratio"] > 0.90:
            reward -= 0.025 * early_mult

        con_count = e.get("con_count", 0)
        if frame >= 4500 and con_count < 1:
            reward -= 0.045
        elif frame >= 7200 and con_count < 2:
            reward -= 0.045

        idle_cons = e.get("idle_cons", 0)
        if idle_cons > 0:
            self.idle_con_streak = getattr(self, "idle_con_streak", 0) + 1
            if self.idle_con_streak > 10:
                reward -= (0.025 * idle_cons) * early_mult
        else:
            self.idle_con_streak = 0

        army_delta = e["army_metal"] - self.prev_army_metal
        if army_delta > 0:
            reward += 0.005 * army_delta
        elif army_delta < 0:
            reward += 0.004 * army_delta
        self.prev_army_metal = e["army_metal"]

        bldg_metal = e.get("bldg_metal", 0.0)
        bldg_delta = bldg_metal - self.prev_bldg_metal
        if bldg_delta < 0:
            reward += 0.008 * bldg_delta
        self.prev_bldg_metal = bldg_metal

        enemy_loss = self.prev_enemy_metal - e["enemy_metal"]
        if enemy_loss > 0:
            reward += 0.015 * enemy_loss
        self.prev_enemy_metal = e["enemy_metal"]

        dealt_eco_or_sig_dmg = False
        if enemy_loss >= 150.0:
            dealt_eco_or_sig_dmg = True

        en_m_inc = float(e.get("en_m_inc", 0.0))
        en_e_inc = float(e.get("en_e_inc", 0.0))
        if self.prev_en_m_inc is not None and en_m_inc > 0:
            en_m_drop = self.prev_en_m_inc - en_m_inc
            if en_m_drop > 0.2:
                reward += 2.0 * en_m_drop
                dealt_eco_or_sig_dmg = True
        if self.prev_en_e_inc is not None and en_e_inc > 0:
            en_e_drop = self.prev_en_e_inc - en_e_inc
            if en_e_drop > 5.0:
                reward += 0.04 * en_e_drop
                dealt_eco_or_sig_dmg = True
        if en_m_inc > 0:
            self.prev_en_m_inc = en_m_inc
        if en_e_inc > 0:
            self.prev_en_e_inc = en_e_inc

        dmg_dealt = float(e.get("dmg_dealt", 0.0))
        dmg_delta = dmg_dealt - self.prev_dmg_dealt
        if dmg_delta >= 250.0:
            dealt_eco_or_sig_dmg = True
        self.prev_dmg_dealt = dmg_dealt

        if dealt_eco_or_sig_dmg:
            self.last_aggression_frame = frame
        elif frame >= 5400 and (frame - self.last_aggression_frame) > 3600:
            stagnation_mult = min(2.0, (frame - self.last_aggression_frame) / 3600.0)
            reward -= 0.12 * stagnation_mult

        uncapped_home = int(e.get("uncapped_home_mexes", 0))
        if frame >= 1800 and uncapped_home > 0:
            reward -= 0.04 * uncapped_home

        if self.com_alive and e["com_hp"] <= 0.0 and frame > 60:
            self.com_alive = False
            reward -= 12.0

        if e.get("wasted_act", 0) == 1:
            reward -= 0.015

        act_id = int(action[0]) if isinstance(action, (list, tuple, np.ndarray)) else (int(action) if action is not None else None)
        if act_id is not None and 11 <= act_id <= 26:
            cell_idx = act_id - 11
            grid = state.get("grid", ())
            if cell_idx < len(grid) and float(grid[cell_idx].get("enemy", 0.0)) > 0.0:
                reward += 0.04

        if e["m_inc"] >= 5.0 and e["e_inc"] >= 60.0:
            reward += 0.004
        else:
            reward -= 0.004

        max_frames = 81000 if getattr(self, "current_stage", 1) >= 4 else 36000
        is_terminal = bool(state.get("game_over", False)) or (frame > max_frames)
        if is_terminal:
            fs = state.get("final_stats", {})
            my_mp = float(fs.get("my_m_prod", 0.0))
            en_mp = float(fs.get("en_m_prod", 1.0))
            my_ep = float(fs.get("my_e_prod", 0.0))
            en_ep = float(fs.get("en_e_prod", 1.0))
            dmg_dealt = float(fs.get("my_dmg_dealt", 0.0))
            dmg_recv = float(fs.get("my_dmg_recv", 0.0))

            m_ratio_adv = (my_mp - en_mp) / max(en_mp, 500.0)
            e_ratio_adv = (my_ep - en_ep) / max(en_ep, 5000.0)
            eco_diff = np.clip(0.5 * (m_ratio_adv + e_ratio_adv), -1.0, 1.0)
            dmg_diff = np.clip((dmg_dealt - dmg_recv) / max(dmg_dealt + dmg_recv, 1000.0), -1.0, 1.0)
            reward += 50.0 * float(eco_diff) + 50.0 * float(dmg_diff)

            won_direct = bool(state.get("won", False))
            combined_eco_score = (my_mp / max(en_mp, 100.0)) + (my_ep / max(en_ep, 1000.0))
            higher_eco = (combined_eco_score > 2.0) and (my_mp > 100.0) and (my_ep > 1000.0)
            self.last_effective_win = bool(won_direct or higher_eco)

            if won_direct:
                speed_bonus = max(0.0, 200.0 * (1.0 - frame / float(max_frames)))
                reward += 1000.0 + speed_bonus
            elif higher_eco:
                reward += 1000.0
            else:
                reward -= 500.0

        return float(reward)



    def reset(self, seed=None, options=None):
        super().reset(seed=seed)
        self.seq = 0
        self.prev_m_inc, self.prev_e_inc, self.prev_bp = 0.0, 0.0, 0.0
        self.prev_army_metal, self.prev_bldg_metal, self.prev_enemy_metal = 0.0, 0.0, 0.0
        self.prev_en_m_inc, self.prev_en_e_inc = None, None
        self.prev_dmg_dealt = 0.0
        self.last_aggression_frame = 0
        self.com_alive = True
        self.got_first_lab = False
        self.queued_t2_lab = False
        self.got_first_t2_lab = False
        self.idle_con_streak = 0
        self.last_effective_win = False
        self.last_mask = np.ones(TOTAL_MASK_SIZE, dtype=bool)
        self._launch_engine()
        st = self._read_next_state(timeout=120.0)
        self.last_mask = self._extract_mask(st)
        return self._encode_obs(st), {}

    def step(self, action):
        self.seq += 1
        if isinstance(action, (list, tuple, np.ndarray)):
            act_id, tier_id = int(action[0]), int(action[1])
        else:
            act_id, tier_id = int(action), 2
        with open(self.act_path, "w", encoding="utf-8") as f:
            f.write(f"{self.seq}:{act_id}:{tier_id}\n")
        state = self._read_next_state(timeout=60.0)
        if state is None:
            self.last_mask = np.ones(TOTAL_MASK_SIZE, dtype=bool)
            self.last_effective_win = False
            return np.zeros(OBS_SIZE, dtype=np.float32), -2.0, True, False, {"effective_win": False}
        self.last_mask = self._extract_mask(state)
        obs = self._encode_obs(state)
        reward = self._compute_reward(state, action)
        max_frames = 81000 if getattr(self, "current_stage", 1) >= 4 else 36000
        terminated = bool(state.get("game_over", False))
        truncated = state.get("frame", 0) > max_frames
        e = state.get("econ", {})
        return obs, reward, terminated, truncated, {
            "frame": state.get("frame", 0),
            "self_play": self.is_self_play,
            "fac1": int(e.get("fac1", 0)),
            "fac2": int(e.get("fac2", 0)),
            "con_count": int(e.get("con_count", 0)),
            "effective_win": bool(getattr(self, "last_effective_win", False)),
            "curriculum_stage": int(getattr(self, "current_stage", 1)),
        }

    def close(self):

        if self.log_file:
            self.log_file.close()
            self.log_file = None
        if self.proc:
            if self.proc.poll() is None:
                self.proc.kill()
            try:
                self.proc.wait(timeout=5)
            except Exception:
                pass
            self.proc = None
