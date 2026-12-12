import glob
import json
import operator
import os
import random
import re
import shutil
import subprocess
import time

import gymnasium as gym
import numpy as np
from gymnasium import spaces
from sb3_contrib import MaskablePPO


BAR_DATA = r"C:\Program Files\Beyond-All-Reason\data"
WORKERS_ROOT = r"C:\ml_projects\bar-rl\workers"
POOL_DIR = r"C:\ml_projects\bar-rl\models_v8\pool"
CURRICULUM_PATH = r"C:\ml_projects\bar-rl\models_v8\curriculum.json"

OBS_SIZE = 78
ACTION_SIZE = 10
SHARED_DIRS = ["engine", "packages", "pool", "maps", "rapid", "pkgs", "games"]

PREFERRED_1V1_MAPS = [
    "Faster Than Light 1.1",
    "Red Comet Remake 1.8",
    "Quicksilver Remake 1.24",
    "Avalanche 3.4",
    "Comet Catcher Remake 1.8",
]

ACTION_NAMES = {
    0: "Hold / Baseline",
    1: "Economy Expansion",
    2: "Production Focus",
    3: "Technology Transition",
    4: "Raider Pressure",
    5: "Line Pressure",
    6: "Air / T2",
    7: "Reclaim / Resurrect",
    8: "Defend",
    9: "All-In",
}

CURRICULUM_STAGES = {
    1: {
        "name": "Stage 1: Macro baseline vs SimpleAI",
        "opponent": "SimpleAI",
        "difficulty": "normal",
        "self_play_ratio": 0.0,
    },
    2: {
        "name": "Stage 2: Macro baseline vs BARb Medium",
        "opponent": "BARb",
        "difficulty": "medium",
        "self_play_ratio": 0.0,
    },
    3: {
        "name": "Stage 3: Strategic policy vs BARb Hard",
        "opponent": "BARb",
        "difficulty": "hard",
        "self_play_ratio": 0.0,
    },
    4: {
        "name": "Stage 4: BARb Hard + Historical Self-Play",
        "opponent": "BARb",
        "difficulty": "hard",
        "self_play_ratio": 0.25,
    },
}

STAGE_MAX_FRAMES = {
    1: 36000,
    2: 54000,
    3: 81000,
    4: 81000,
}


class BeyondAllReasonEnv(gym.Env):
    metadata = {"render_modes": ["human"]}

    def __init__(
        self,
        env_id=0,
        headless=True,
        opponent="BARb",
        self_play_ratio=0.0,
        side=None,
        difficulty="easy",
        map_name=None,
        start_position=1,
        stage_override=None,
    ):
        super().__init__()
        self.env_id = env_id
        self.headless = headless
        self.opponent = opponent
        self.self_play_ratio = self_play_ratio
        self.side = side
        self.difficulty = difficulty
        self.map_name = map_name
        self.start_position = start_position
        self.stage_override = stage_override
        self.action_space = spaces.Discrete(ACTION_SIZE)
        self.observation_space = spaces.Box(
            -5.0,
            5.0,
            shape=(OBS_SIZE,),
            dtype=np.float32,
        )

        self.write_dir = os.path.join(WORKERS_ROOT, f"worker_{env_id}")
        self.infolog_path = os.path.join(self.write_dir, "infolog.txt")
        self.act_path = os.path.join(self.write_dir, "LuaUI", "Config", "rl_action.txt")
        self.act1_path = os.path.join(self.write_dir, "LuaUI", "Config", "rl_action_1.txt")
        self.script_path = os.path.join(self.write_dir, "_script.txt")
        self.last_mask = None
        self.opp_model = None
        self.opp_model_path = None
        self.is_self_play = False
        self.current_stage = 1

        self._setup_worker_dir()
        exe = "spring-headless.exe" if headless else "spring.exe"
        engines = glob.glob(os.path.join(BAR_DATA, "engine", "*", exe))
        if not engines:
            raise FileNotFoundError(f"Could not find {exe} in {BAR_DATA}\\engine")
        self.engine_exe = max(engines, key=os.path.getmtime)
        self.proc = None
        self.log_file = None
        self.seq = 0
        self._reset_reward_state()

    def _reset_reward_state(self):
        self.prev_m_inc = 0.0
        self.prev_e_inc = 0.0
        self.prev_ally_army = 0.0
        self.prev_enemy_army = 0.0
        self.prev_lost_eco = 0
        self.prev_lost_cons = 0
        self.prev_wreck_recovered = 0
        self.prev_wreck_lost = 0
        self.prev_failed_plans = 0
        self.prev_path_rejects = 0
        self.last_effective_win = False

    def _setup_worker_dir(self):
        os.makedirs(os.path.join(self.write_dir, "LuaUI", "Config"), exist_ok=True)
        os.makedirs(POOL_DIR, exist_ok=True)
        with open(self.act_path, "w", encoding="utf-8") as action_file:
            action_file.write("0:0\n")
        with open(self.act1_path, "w", encoding="utf-8") as action_file:
            action_file.write("0:0\n")

        for directory in SHARED_DIRS:
            source = os.path.join(BAR_DATA, directory)
            destination = os.path.join(self.write_dir, directory)
            if os.path.exists(source) and not os.path.exists(destination):
                subprocess.run(
                    ["cmd", "/c", "mklink", "/J", destination, source],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )

        for filename in ["springsettings.cfg", "_script.txt", "chobby_config.json", "config.json"]:
            source = os.path.join(BAR_DATA, filename)
            if not os.path.exists(source):
                continue
            destination = os.path.join(self.write_dir, filename)
            shutil.copy2(source, destination)
            if filename == "springsettings.cfg":
                with open(destination, "r", encoding="utf-8") as settings_file:
                    settings = settings_file.read()
                speed = "20" if self.headless else "2"
                minimum_speed = "20" if self.headless else "0.3"
                settings += (
                    f"\nInitialSpeed = {speed}\n"
                    f"MinSpeed = {minimum_speed}\n"
                    f"MaxSpeed = {speed}\n"
                    f"RecordDemo = {0 if self.headless else 1}\n"
                )
                with open(destination, "w", encoding="utf-8") as settings_file:
                    settings_file.write(settings)

    def _load_random_pool_opponent(self):
        pool_zips = sorted(glob.glob(os.path.join(POOL_DIR, "*.zip")), key=os.path.getmtime)
        if not pool_zips:
            self.opp_model = None
            self.opp_model_path = None
            return False
        chosen = random.choice(pool_zips)
        if chosen != self.opp_model_path or self.opp_model is None:
            try:
                self.opp_model = MaskablePPO.load(chosen, device="cpu")
                self.opp_model_path = chosen
            except (OSError, ValueError):
                self.opp_model = None
                self.opp_model_path = None
                return False
        return True

    def _get_curriculum_cfg(self):
        stage = self.stage_override or 1
        if os.path.exists(CURRICULUM_PATH):
            try:
                with open(CURRICULUM_PATH, "r", encoding="utf-8") as curriculum_file:
                    stage = int(json.load(curriculum_file).get("stage", 1))
            except (OSError, ValueError, TypeError, json.JSONDecodeError):
                stage = 1
        self.current_stage = max(1, min(4, stage))
        return CURRICULUM_STAGES[self.current_stage]

    def _randomize_script(self, script_file):
        source_template = os.path.join(BAR_DATA, "_script.txt")
        target = source_template if os.path.exists(source_template) else script_file
        if not os.path.exists(target):
            return
        with open(target, "r", encoding="utf-8") as script_input:
            script = script_input.read()

        cfg = self._get_curriculum_cfg()
        self.is_self_play = False
        self_play_ratio = cfg["self_play_ratio"] if self.headless else self.self_play_ratio
        base_opponent = cfg["opponent"] if self.headless else self.opponent
        difficulty = cfg["difficulty"] if self.headless else self.difficulty

        if self_play_ratio > 0 and random.random() < self_play_ratio and self._load_random_pool_opponent():
            opponent = "NullAI"
            self.is_self_play = True
        else:
            opponent = base_opponent

        self_play_flag = "1" if self.is_self_play else "0"
        if re.search(r"rl_selfplay=[^;]+;", script):
            script = re.sub(
                r"rl_selfplay=[^;]+;",
                f"rl_selfplay={self_play_flag};",
                script,
            )
        else:
            script = re.sub(
                r"(\[modoptions\]\s*\{)",
                rf"\1\n\trl_selfplay={self_play_flag};",
                script,
                count=1,
            )

        script = re.sub(
            r"gametype=[^;]+;",
            "gametype=BAR RL Headless v0.1;",
            script,
            flags=re.I,
        )
        script = re.sub(r"\[ai1\]\s*\{[^[]*", "", script, count=1)
        script = re.sub(r"numusers=\d+;", "numusers=2;", script)
        script = re.sub(r"spectator=\d+;", "spectator=0;", script)
        script = re.sub(r"startpostype=\d+;", "startpostype=1;", script)
        script = re.sub(r"gamestartdelay=\d+;", "gamestartdelay=0;", script)
        ai_version = "stable" if opponent == "BARb" else "<not-versioned>"
        ai_options = (
            f"\n\t\t[options]\n\t\t{{\n\t\t\tprofile={difficulty};\n\t\t}}"
            if opponent == "BARb"
            else ""
        )
        script = re.sub(
            r"\[ai0\]\s*\{[^[]*",
            (
                "[ai0]\n\t{\n"
                "\t\tteam=1;\n"
                "\t\tisfromdemo=0;\n"
                "\t\thost=0;\n"
                f"\t\tname={opponent}_Opp;\n"
                f"\t\tversion={ai_version};\n"
                f"\t\tshortname={opponent};{ai_options}\n"
                "\t}\n\t"
            ),
            script,
            count=1,
        )

        chosen_side = self.side if self.side else random.choice(["Armada", "Cortex"])
        script = re.sub(
            r"(\[team0\]\s*\{[^}]*?)side=[^;]+;",
            rf"\1side={chosen_side};",
            script,
            count=1,
            flags=re.S,
        )
        team0_ally_team = 1 if self.start_position == 1 else 0
        team1_ally_team = 1 - team0_ally_team
        script = re.sub(
            r"(\[team0\]\s*\{[^}]*?)allyteam=\d+;",
            rf"\1allyteam={team0_ally_team};",
            script,
            count=1,
            flags=re.S,
        )
        script = re.sub(
            r"(\[team1\]\s*\{[^}]*?)allyteam=\d+;",
            rf"\1allyteam={team1_ally_team};",
            script,
            count=1,
            flags=re.S,
        )
        script = re.sub(
            r"side=Random;",
            lambda _: f"side={random.choice(['Armada', 'Cortex'])};",
            script,
        )
        script = re.sub(
            r"mapname=[^;]+;",
            f"mapname={self.map_name or random.choice(PREFERRED_1V1_MAPS)};",
            script,
        )
        with open(script_file, "w", encoding="utf-8") as script_output:
            script_output.write(script)

    def _launch_engine(self):
        self.close()
        self._randomize_script(self.script_path)
        source_mod = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bar_rl.sdd")
        installed_mod = os.path.join(BAR_DATA, "games", "bar_rl.sdd")
        if not os.path.isdir(source_mod):
            raise FileNotFoundError(f"Could not find project mod: {source_mod}")
        try:
            shutil.copytree(source_mod, installed_mod, dirs_exist_ok=True)
        except OSError as error:
            raise OSError(
                f"Could not stage project mod into {installed_mod}; "
                "check write permissions for the BAR data directory."
            ) from error
        time.sleep(0.3)
        with open(self.act_path, "w", encoding="utf-8") as action_file:
            action_file.write("0:0\n")
        with open(self.act1_path, "w", encoding="utf-8") as action_file:
            action_file.write("0:0\n")
        if os.path.exists(self.infolog_path):
            try:
                os.remove(self.infolog_path)
            except PermissionError:
                pass
        self.proc = subprocess.Popen(
            [self.engine_exe, "--write-dir", self.write_dir, "--isolation", self.script_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        for _ in range(150):
            if os.path.exists(self.infolog_path) and os.path.getsize(self.infolog_path) > 0:
                break
            time.sleep(0.1)
        self.log_file = open(
            self.infolog_path,
            "r",
            encoding="utf-8",
            errors="ignore",
        )

    def _read_next_state(self, timeout=45.0):
        deadline = time.time() + timeout
        state0 = None
        while time.time() < deadline:
            position = self.log_file.tell()
            line = self.log_file.readline()
            if not line or not line.endswith("\n"):
                if line:
                    self.log_file.seek(position)
                if state0 is not None:
                    return state0
                if self.proc and self.proc.poll() is not None:
                    return None
                time.sleep(0.005)
                continue

            state1_index = line.find("RL_STATE_1:")
            if state1_index != -1 and self.is_self_play and self.opp_model is not None:
                try:
                    state1 = json.loads(line[state1_index + 11:].strip())
                except json.JSONDecodeError:
                    pass
                else:
                    observation = self._encode_obs(state1)
                    mask = self._extract_mask(state1)
                    action, _ = self.opp_model.predict(
                        observation,
                        action_masks=mask,
                        deterministic=False,
                    )
                    with open(self.act1_path, "w", encoding="utf-8") as action_file:
                        action_file.write(f"{self.seq + 1}:{int(action)}\n")
                continue

            state_index = line.find("RL_STATE:")
            if state_index != -1:
                try:
                    state0 = json.loads(line[state_index + 9:].strip())
                    if not self.is_self_play:
                        return state0
                except json.JSONDecodeError:
                    continue
        return state0

    def action_masks(self):
        if self.last_mask is None:
            raise RuntimeError("Action mask is unavailable before the first environment reset.")
        return self.last_mask.copy()

    def _extract_mask(self, state):
        if not isinstance(state, dict):
            raise ValueError("Cannot extract an action mask from a missing or invalid state.")
        raw_mask = state.get("action_mask")
        if not isinstance(raw_mask, list) or len(raw_mask) != ACTION_SIZE:
            received = len(raw_mask) if isinstance(raw_mask, list) else "no list"
            raise ValueError(
                f"Expected an action_mask with {ACTION_SIZE} entries; received {received}."
            )
        try:
            numeric_mask = np.asarray(raw_mask, dtype=np.float32)
        except (TypeError, ValueError) as error:
            raise ValueError("Action mask entries must be numeric zeroes or ones.") from error
        if not np.isfinite(numeric_mask).all() or not np.isin(numeric_mask, (0.0, 1.0)).all():
            raise ValueError("Action mask entries must be numeric zeroes or ones.")
        mask = numeric_mask.astype(bool)
        if not mask.any():
            raise ValueError("The action mask does not permit any action.")
        return mask

    @staticmethod
    def _bounded(value, scale, limit=1.0):
        return float(np.clip(float(value) / scale, -limit, limit))

    def _encode_obs(self, state):
        if state is None:
            return np.zeros(OBS_SIZE, dtype=np.float32)

        economy = state.get("econ", {})
        army = state.get("army", {})
        plan = state.get("plan", {})
        economy_vector = np.array(
            [
                economy.get("m_ratio", 0),
                economy.get("e_ratio", 0),
                economy.get("m_stall", 0),
                economy.get("e_stall", 0),
                economy.get("m_overflow", 0),
                economy.get("e_overflow", 0),
                self._bounded(economy.get("m_inc", 0), 50),
                self._bounded(economy.get("e_inc", 0), 500),
                self._bounded(economy.get("m_net", 0), 30),
                self._bounded(economy.get("e_net", 0), 200),
                economy.get("w_min", 0),
                economy.get("w_max", 0),
                min(economy.get("mex", 0) / 8.0, 1),
                min(economy.get("uncapped_mex", 0) / 5.0, 1),
                economy.get("fac1", 0),
                economy.get("fac2", 0),
                economy.get("air", 0),
                min(economy.get("cons", 0) / 5.0, 1),
                economy.get("base_con", 0),
                economy.get("home_builder", 0),
                min(economy.get("idle_cons", 0) / 4.0, 1),
                min(economy.get("queue1", 0) / 5.0, 1),
                min(economy.get("queue2", 0) / 5.0, 1),
                min(economy.get("lost_eco", 0) / 5.0, 1),
                min(economy.get("lost_cons", 0) / 5.0, 1),
                min(economy.get("wreck_metal", 0) / 1000.0, 1),
                min(economy.get("wreck_energy", 0) / 1000.0, 1),
                min(economy.get("resurrectable_metal", 0) / 1000.0, 1),
                min(economy.get("wreck_fields", 0) / 5.0, 1),
                min(economy.get("wreck_recovered", 0) / 1000.0, 1),
                min(economy.get("wreck_lost", 0) / 1000.0, 1),
                min(economy.get("unfinished_mex", 0) / 3.0, 1),
                economy.get("factory_progress", 1),
                economy.get("factory_building", 0),
                economy.get("apm_tokens", 1),
                min(economy.get("path_rejects", 0) / 20.0, 1),
                min(economy.get("path_cache_size", 0) / 100.0, 1),
            ],
            dtype=np.float32,
        )
        army_vector = np.array(
            [
                min(army.get("raider", 0) / 8.0, 1),
                min(army.get("skirm", 0) / 8.0, 1),
                min(army.get("riot_assault", 0) / 8.0, 1),
                min(army.get("t2", 0) / 8.0, 1),
                min(army.get("air", 0) / 8.0, 1),
            ],
            dtype=np.float32,
        )

        lane_vector = []
        for lane in state.get("lanes", ())[:3]:
            lane_vector.extend(
                [
                    min(lane.get("ally", 0) / 2500.0, 1),
                    min(lane.get("enemy", 0) / 2500.0, 1),
                    min(lane.get("enemy_con", 0) / 3.0, 1),
                    min(lane.get("sdef", 0) / 1500.0, 1),
                    lane.get("dist", 1),
                    min(lane.get("my_mex", 0) / 5.0, 1),
                    min(lane.get("enemy_mex", 0) / 5.0, 1),
                    min(lane.get("wreck", 0) / 1000.0, 1),
                    min(lane.get("damage", 0), 1),
                    lane.get("pass", 1),
                ]
            )
        if len(lane_vector) != 30:
            lane_vector = [0.0] * 30
        lane_array = np.array(lane_vector, dtype=np.float32)

        plan_vector = np.array(
            [
                plan.get("active", 0) / 9.0,
                plan.get("progress", 0),
                plan.get("remaining", 0),
                plan.get("action", 0) / 9.0,
                plan.get("wasted", 0),
            ],
            dtype=np.float32,
        )
        time_vector = np.array(
            [min(state.get("frame", 0) / STAGE_MAX_FRAMES[self.current_stage], 1)],
            dtype=np.float32,
        )
        observation = np.concatenate(
            [economy_vector, army_vector, lane_array, plan_vector, time_vector]
        )
        if observation.shape != (OBS_SIZE,):
            raise ValueError(f"Unexpected v8 observation shape: {observation.shape}")
        return observation.astype(np.float32)

    def _compute_reward(self, state):
        if state is None:
            return -2.0

        economy = state.get("econ", {})
        army = state.get("army", {})
        plan = state.get("plan", {})
        frame = state.get("frame", 0)
        reward = 0.0

        m_inc = float(economy.get("m_inc", 0))
        e_inc = float(economy.get("e_inc", 0))
        reward += 0.002 * max(0.0, m_inc - self.prev_m_inc)
        reward += 0.0002 * max(0.0, e_inc - self.prev_e_inc)
        self.prev_m_inc, self.prev_e_inc = m_inc, e_inc

        ally_army = float(army.get("total", 0))
        enemy_army = sum(
            lane.get("enemy", 0)
            for lane in state.get("lanes", ())
        )
        reward += 0.0005 * (ally_army - self.prev_ally_army)
        reward -= 0.0005 * max(0.0, enemy_army - self.prev_enemy_army)
        self.prev_ally_army, self.prev_enemy_army = ally_army, enemy_army

        lost_eco = int(economy.get("lost_eco", 0))
        lost_cons = int(economy.get("lost_cons", 0))
        reward -= 1.5 * max(0, lost_eco - self.prev_lost_eco)
        reward -= 2.0 * max(0, lost_cons - self.prev_lost_cons)
        self.prev_lost_eco, self.prev_lost_cons = lost_eco, lost_cons

        wreck_recovered = float(economy.get("wreck_recovered", 0))
        wreck_lost = float(economy.get("wreck_lost", 0))
        reward += 0.0005 * max(0.0, wreck_recovered - self.prev_wreck_recovered)
        reward -= 0.0008 * max(0.0, wreck_lost - self.prev_wreck_lost)
        self.prev_wreck_recovered, self.prev_wreck_lost = wreck_recovered, wreck_lost

        reward -= 0.015 * float(economy.get("idle_cons", 0))
        reward -= 0.18 * float(economy.get("m_stall", 0))
        reward -= 0.12 * float(economy.get("e_stall", 0))
        reward -= 0.15 * float(economy.get("m_overflow", 0))
        reward -= 0.025 * float(economy.get("e_overflow", 0))
        reward -= 0.05 * float(plan.get("wasted", 0))
        failed_plans = int(economy.get("failed_plans", 0))
        reward -= 0.05 * max(0, failed_plans - self.prev_failed_plans)
        self.prev_failed_plans = failed_plans
        path_rejects = int(economy.get("path_rejects", 0))
        reward -= 0.01 * max(0, path_rejects - self.prev_path_rejects)
        self.prev_path_rejects = path_rejects

        lane_control = sum(
            1.0
            for lane in state.get("lanes", ())
            if lane.get("ally", 0) > lane.get("enemy", 0)
        )
        reward += 0.01 * lane_control

        is_done = bool(state.get("game_over", False))
        max_frames = STAGE_MAX_FRAMES[self.current_stage]
        is_truncated = frame > max_frames
        if is_done:
            won = bool(state.get("won", False))
            self.last_effective_win = won
            reward += 100.0 if won else -100.0
        elif is_truncated:
            score = (
                0.001 * (m_inc - float(economy.get("en_m_inc", m_inc)))
                + 0.0001 * (ally_army - enemy_army)
            )
            reward += float(np.clip(score, -10.0, 10.0))
        return float(reward)

    def reset(self, seed=None, options=None):
        super().reset(seed=seed)
        self.seq = 0
        self.last_mask = None
        self._reset_reward_state()
        self._launch_engine()
        state = self._read_next_state(timeout=120.0)
        if state is None:
            self.close()
            raise RuntimeError("The game engine exited before providing its initial state.")
        try:
            self.last_mask = self._extract_mask(state)
        except ValueError:
            self.close()
            raise
        return self._encode_obs(state), {}

    def step(self, action):
        if self.last_mask is None:
            raise RuntimeError("Cannot step the environment before reset has provided an action mask.")
        if isinstance(action, (bool, np.bool_)):
            raise ValueError(f"Action must be an integer in [0, {ACTION_SIZE - 1}].")
        try:
            action_index = operator.index(action)
        except TypeError as error:
            raise ValueError(f"Action must be an integer in [0, {ACTION_SIZE - 1}].") from error
        if not 0 <= action_index < ACTION_SIZE:
            raise ValueError(f"Action {action_index} is outside [0, {ACTION_SIZE - 1}].")
        if not self.last_mask[action_index]:
            raise ValueError(f"Action {action_index} is masked as illegal in the current state.")

        self.seq += 1
        with open(self.act_path, "w", encoding="utf-8") as action_file:
            action_file.write(f"{self.seq}:{action_index}\n")
        state = self._read_next_state(timeout=60.0)
        if state is None:
            return (
                np.zeros(OBS_SIZE, dtype=np.float32),
                -2.0,
                True,
                False,
                {"effective_win": False, "result": "engine_failure"},
            )
        try:
            self.last_mask = self._extract_mask(state)
        except ValueError:
            self.close()
            raise
        reward = self._compute_reward(state)
        done = bool(state.get("game_over", False))
        truncated = state.get("frame", 0) > STAGE_MAX_FRAMES[self.current_stage]
        result = "win" if state.get("won", False) else ("loss" if done else "ongoing")
        return (
            self._encode_obs(state),
            reward,
            done,
            truncated,
            {
                "frame": state.get("frame", 0),
                "effective_win": self.last_effective_win,
                "result": result,
                "failed_plans": state.get("econ", {}).get("failed_plans", 0),
                "apm": state.get("econ", {}).get("apm", 0) * 180,
                "wreck_recovered": state.get("econ", {}).get("wreck_recovered", 0),
                "wreck_lost": state.get("econ", {}).get("wreck_lost", 0),
            },
        )

    def close(self):
        if self.log_file:
            self.log_file.close()
            self.log_file = None
        if self.proc:
            if self.proc.poll() is None:
                self.proc.kill()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            self.proc = None
