from collections import deque
from datetime import datetime
import glob, json, os, time
import numpy as np
from sb3_contrib import MaskablePPO
from stable_baselines3.common.callbacks import BaseCallback, CheckpointCallback, CallbackList
from stable_baselines3.common.monitor import Monitor
from stable_baselines3.common.vec_env import SubprocVecEnv
from bar_env import BeyondAllReasonEnv, CURRICULUM_PATH, CURRICULUM_STAGES, POOL_DIR

BASE_DIR = r"C:\ml_projects\bar-rl"
MODELS_DIR = os.path.join(BASE_DIR, "models_v7")
LOGS_DIR = os.path.join(BASE_DIR, "logs_v7")
NUM_ENVS = 4

PROMOTE_THRESHOLDS = {
    1: (15, 0.75),  # Stage 1 (SimpleAI): promote at >= 75% over 15+ games
    2: (20, 0.65),  # Stage 2 (BARb Medium + 50% SP): promote at >= 65% over 20+ games
    3: (20, 0.60),  # Stage 3 (BARb Hard + 50% SP): promote at >= 60% over 20+ games
}


class SelfPlayPoolCallback(BaseCallback):
    def __init__(self, pool_dir, save_freq=25_000, max_pool_size=15):
        super().__init__()
        self.pool_dir = pool_dir
        self.save_freq = save_freq
        self.max_pool_size = max_pool_size
        self.last_saved_step = 0

    def _on_training_start(self) -> None:
        os.makedirs(self.pool_dir, exist_ok=True)
        self.last_saved_step = self.num_timesteps
        if not glob.glob(os.path.join(self.pool_dir, "*.zip")):
            snap = os.path.join(self.pool_dir, f"pool_v7_{self.num_timesteps}.zip")
            self.model.save(snap)
            print(f"[Self-Play Pool] Seeded initial snapshot: {os.path.basename(snap)}")

    def _on_step(self) -> bool:
        if (self.num_timesteps - self.last_saved_step) >= self.save_freq:
            self.last_saved_step = self.num_timesteps
            st = 1
            if os.path.exists(CURRICULUM_PATH):
                try:
                    with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                        st = int(json.load(cf).get("stage", 1))
                except Exception:
                    st = 1
            if st < 4:
                return True
            snap = os.path.join(self.pool_dir, f"pool_v7_{self.num_timesteps}.zip")
            self.model.save(snap)
            snaps = sorted(glob.glob(os.path.join(self.pool_dir, "*.zip")), key=os.path.getmtime)
            for old_snap in snaps[:-self.max_pool_size]:
                try:
                    os.remove(old_snap)
                except OSError:
                    pass
            print(f"[Self-Play Pool] Added {os.path.basename(snap)} (pool size: {min(len(snaps), self.max_pool_size)})")
        return True


class LiveProgressCallback(BaseCallback):
    def __init__(self):
        super().__init__()
        self.last_print = 0
        self.last_time = time.time()

    def _on_step(self) -> bool:
        if self.num_timesteps - self.last_print >= 1000:
            now = time.time()
            sps = (self.num_timesteps - self.last_print) / max(now - self.last_time, 1e-6)
            self.last_print, self.last_time = self.num_timesteps, now
            st = 1
            if os.path.exists(CURRICULUM_PATH):
                try:
                    with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                        st = int(json.load(cf).get("stage", 1))
                except Exception:
                    st = 1
            name = CURRICULUM_STAGES.get(st, CURRICULUM_STAGES[1])["name"]
            print(f"[{datetime.now().strftime('%H:%M:%S')}] Steps: {self.num_timesteps:,} | {sps:.1f} sps | {name}")
        return True


class CurriculumCallback(BaseCallback):
    def __init__(self, window_size=20):
        super().__init__()
        self.window = deque(maxlen=window_size)
        self.stage = 1

    def _save_stage(self):
        os.makedirs(os.path.dirname(CURRICULUM_PATH), exist_ok=True)
        with open(CURRICULUM_PATH, "w", encoding="utf-8") as cf:
            json.dump({"stage": self.stage}, cf)

    def _on_training_start(self) -> None:
        if os.path.exists(CURRICULUM_PATH):
            try:
                with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                    self.stage = max(1, min(4, int(json.load(cf).get("stage", 1))))
            except Exception:
                self.stage = 1
        self._save_stage()
        print(f"[Curriculum] Active: {CURRICULUM_STAGES[self.stage]['name']}")

    def _on_step(self) -> bool:
        for done, info in zip(self.locals.get("dones", ()), self.locals.get("infos", ())):
            if done and isinstance(info, dict) and "effective_win" in info:
                self.window.append(1.0 if info["effective_win"] else 0.0)
                wr = float(np.mean(self.window))
                self.logger.record("train/curriculum_stage", float(self.stage))
                self.logger.record("train/rolling_win_rate", wr)
                if self.stage in PROMOTE_THRESHOLDS:
                    min_g, req_wr = PROMOTE_THRESHOLDS[self.stage]
                    if len(self.window) >= min_g and wr >= req_wr:
                        self.stage += 1
                        self.window.clear()
                        self._save_stage()
                        for old_zip in glob.glob(os.path.join(POOL_DIR, "*.zip")):
                            try:
                                os.remove(old_zip)
                            except OSError:
                                pass
                        snap = os.path.join(POOL_DIR, f"pool_v7_stage{self.stage}_{self.num_timesteps}.zip")
                        self.model.save(snap)
                        print(f"\n[Curriculum] PROMOTED -> {CURRICULUM_STAGES[self.stage]['name']} (win rate: {wr*100:.1f}%)\n")
        return True


def make_env(rank):
    def _init():
        time.sleep(rank * 2.5)
        return Monitor(BeyondAllReasonEnv(env_id=rank, headless=True))
    return _init


if __name__ == "__main__":
    os.makedirs(MODELS_DIR, exist_ok=True)
    os.makedirs(LOGS_DIR, exist_ok=True)
    os.makedirs(POOL_DIR, exist_ok=True)

    latest_zip = os.path.join(MODELS_DIR, "bar_ppo_v7_latest.zip")
    env = SubprocVecEnv([make_env(i) for i in range(NUM_ENVS)])

    if os.path.exists(latest_zip):
        print(f"Resuming v7 training from {latest_zip}...")
        model = MaskablePPO.load(latest_zip, env=env, device="cpu")
        model.tensorboard_log = LOGS_DIR
    else:
        print("Initializing fresh v7 MaskablePPO network (77-obs / 21-act)...")
        model = MaskablePPO(
            policy="MlpPolicy",
            env=env,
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

    callbacks = CallbackList([
        LiveProgressCallback(),
        CurriculumCallback(window_size=20),
        SelfPlayPoolCallback(pool_dir=POOL_DIR, save_freq=25_000, max_pool_size=15),
        CheckpointCallback(save_freq=max(5_000 // NUM_ENVS, 1), save_path=MODELS_DIR, name_prefix="bar_ppo_v7"),
    ])

    try:
        model.learn(total_timesteps=2_000_000, callback=callbacks, tb_log_name="MaskablePPO", reset_num_timesteps=False)
    except KeyboardInterrupt:
        print("\nTraining paused—saving v7 weights...")
    finally:
        model.save(os.path.join(MODELS_DIR, "bar_ppo_v7_latest"))
        print("Saved model to models_v7/bar_ppo_v7_latest.zip")
        try:
            env.close()
        except Exception:
            pass
        os.system("taskkill /F /IM spring-headless.exe >nul 2>&1")
