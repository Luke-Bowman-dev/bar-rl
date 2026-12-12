from collections import deque
from datetime import datetime
import glob
import json
import math
import os
import time

import numpy as np
from sb3_contrib import MaskablePPO
from stable_baselines3.common.callbacks import BaseCallback, CallbackList, CheckpointCallback
from stable_baselines3.common.monitor import Monitor
from stable_baselines3.common.vec_env import SubprocVecEnv

from bar_env import BeyondAllReasonEnv, CURRICULUM_PATH, CURRICULUM_STAGES, POOL_DIR


BASE_DIR = r"C:\ml_projects\bar-rl"
MODELS_DIR = os.path.join(BASE_DIR, "models_v8")
LOGS_DIR = os.path.join(BASE_DIR, "logs_v8")
NUM_ENVS = 4

PROMOTION_RULES = {
    1: {"games": 50, "win_rate": 0.55, "lower_bound": 0.50},
    2: {"games": 50, "win_rate": 0.55, "lower_bound": 0.50},
    3: {"games": 100, "win_rate": 0.55, "lower_bound": 0.50},
}


def wilson_lower_bound(wins, games, z=1.96):
    if games <= 0:
        return 0.0
    proportion = wins / games
    denominator = 1.0 + z * z / games
    center = proportion + z * z / (2.0 * games)
    margin = z * math.sqrt(
        proportion * (1.0 - proportion) / games + z * z / (4.0 * games * games)
    )
    return (center - margin) / denominator


def load_stage():
    if not os.path.exists(CURRICULUM_PATH):
        return 1
    try:
        with open(CURRICULUM_PATH, "r", encoding="utf-8") as curriculum_file:
            return max(1, min(4, int(json.load(curriculum_file).get("stage", 1))))
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        return 1


class CurriculumCallback(BaseCallback):
    def __init__(self, window_size=100):
        super().__init__()
        self.window = deque(maxlen=window_size)
        self.stage = 1

    def _save_stage(self):
        os.makedirs(os.path.dirname(CURRICULUM_PATH), exist_ok=True)
        with open(CURRICULUM_PATH, "w", encoding="utf-8") as curriculum_file:
            json.dump({"stage": self.stage}, curriculum_file)

    def _on_training_start(self) -> bool:
        self.stage = load_stage()
        self._save_stage()
        print(f"[Curriculum] Active: {CURRICULUM_STAGES[self.stage]['name']}")
        return True

    def _on_step(self) -> bool:
        for done, info in zip(self.locals.get("dones", ()), self.locals.get("infos", ())):
            if not done or not isinstance(info, dict):
                continue
            if "effective_win" not in info:
                continue
            self.window.append(1.0 if info["effective_win"] else 0.0)
            games = len(self.window)
            wins = int(sum(self.window))
            win_rate = wins / games
            lower_bound = wilson_lower_bound(wins, games)
            self.logger.record("train/curriculum_stage", float(self.stage))
            self.logger.record("train/rolling_win_rate", win_rate)
            self.logger.record("train/win_rate_lower_bound", lower_bound)
            self.logger.record("train/failed_plans", float(info.get("failed_plans", 0)))
            self.logger.record("train/apm", float(info.get("apm", 0)))

            rule = PROMOTION_RULES.get(self.stage)
            if not rule or games < rule["games"]:
                continue
            if win_rate < rule["win_rate"] or lower_bound < rule["lower_bound"]:
                continue

            self.stage += 1
            self.window.clear()
            self._save_stage()
            snapshot = os.path.join(
                POOL_DIR,
                f"pool_v8_stage{self.stage}_{self.num_timesteps}.zip",
            )
            self.model.save(snapshot)
            print(
                f"\n[Curriculum] PROMOTED -> {CURRICULUM_STAGES[self.stage]['name']} "
                f"(win rate: {win_rate * 100:.1f}%, lower bound: {lower_bound * 100:.1f}%)\n"
            )
        return True


class SelfPlayPoolCallback(BaseCallback):
    def __init__(self, pool_dir, save_freq=100_000, max_pool_size=12):
        super().__init__()
        self.pool_dir = pool_dir
        self.save_freq = save_freq
        self.max_pool_size = max_pool_size
        self.last_saved_step = 0

    def _on_training_start(self) -> bool:
        os.makedirs(self.pool_dir, exist_ok=True)
        self.last_saved_step = self.num_timesteps
        return True

    def _on_step(self) -> bool:
        if self.num_timesteps - self.last_saved_step < self.save_freq:
            return True
        self.last_saved_step = self.num_timesteps
        if load_stage() < 4:
            return True

        snapshot = os.path.join(self.pool_dir, f"pool_v8_{self.num_timesteps}.zip")
        self.model.save(snapshot)
        snapshots = sorted(glob.glob(os.path.join(self.pool_dir, "*.zip")), key=os.path.getmtime)
        for old_snapshot in snapshots[: -self.max_pool_size]:
            try:
                os.remove(old_snapshot)
            except OSError:
                pass
        print(
            f"[Self-Play Pool] Added {os.path.basename(snapshot)} "
            f"(pool size: {min(len(snapshots), self.max_pool_size)})"
        )
        return True


class LiveProgressCallback(BaseCallback):
    def __init__(self):
        super().__init__()
        self.last_print = 0
        self.last_time = time.time()

    def _on_step(self) -> bool:
        if self.num_timesteps - self.last_print < 1000:
            return True
        now = time.time()
        steps = self.num_timesteps - self.last_print
        speed = steps / max(now - self.last_time, 1e-6)
        self.last_print = self.num_timesteps
        self.last_time = now
        stage = load_stage()
        print(
            f"[{datetime.now().strftime('%H:%M:%S')}] "
            f"Steps: {self.num_timesteps:,} | {speed:.1f} sps | "
            f"{CURRICULUM_STAGES[stage]['name']}"
        )
        return True


def make_env(rank):
    def _init():
        time.sleep(rank * 2.5)
        return Monitor(BeyondAllReasonEnv(env_id=rank, headless=True))

    return _init


def main():
    os.makedirs(MODELS_DIR, exist_ok=True)
    os.makedirs(LOGS_DIR, exist_ok=True)
    os.makedirs(POOL_DIR, exist_ok=True)

    latest_zip = os.path.join(MODELS_DIR, "bar_ppo_v8_latest.zip")
    behavior_clone_zip = os.path.join(MODELS_DIR, "bar_ppo_v8_bc.zip")
    environment = SubprocVecEnv([make_env(rank) for rank in range(NUM_ENVS)])

    if os.path.exists(latest_zip):
        print(f"Resuming v8 training from {latest_zip}...")
        model = MaskablePPO.load(latest_zip, env=environment, device="cpu")
        model.tensorboard_log = LOGS_DIR
    elif os.path.exists(behavior_clone_zip):
        print(f"Starting v8 PPO from BARb Hard demonstrations in {behavior_clone_zip}...")
        model = MaskablePPO.load(behavior_clone_zip, env=environment, device="cpu")
        model.tensorboard_log = LOGS_DIR
    else:
        print("Initializing fresh v8 MaskablePPO network (78-obs / 10-act)...")
        model = MaskablePPO(
            policy="MlpPolicy",
            env=environment,
            learning_rate=3e-4,
            n_steps=512,
            batch_size=256,
            n_epochs=10,
            gamma=0.992,
            gae_lambda=0.95,
            ent_coef=0.02,
            policy_kwargs=dict(net_arch=dict(pi=[128, 128], vf=[128, 128])),
            tensorboard_log=LOGS_DIR,
            device="cpu",
            verbose=1,
        )

    callbacks = CallbackList(
        [
            LiveProgressCallback(),
            CurriculumCallback(window_size=100),
            SelfPlayPoolCallback(pool_dir=POOL_DIR),
            CheckpointCallback(
                save_freq=max(5_000 // NUM_ENVS, 1),
                save_path=MODELS_DIR,
                name_prefix="bar_ppo_v8",
            ),
        ]
    )

    try:
        model.learn(
            total_timesteps=4_000_000,
            callback=callbacks,
            tb_log_name="MaskablePPO",
            reset_num_timesteps=False,
        )
    except KeyboardInterrupt:
        print("\nTraining paused - saving v8 weights...")
    finally:
        model.save(os.path.join(MODELS_DIR, "bar_ppo_v8_latest"))
        print("Saved model to models_v8/bar_ppo_v8_latest.zip")
        try:
            environment.close()
        except (OSError, RuntimeError):
            pass


if __name__ == "__main__":
    main()
