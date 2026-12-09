from datetime import datetime
import os
import time
import numpy as np
import torch
from torch.distributions import kl_divergence
from torch.nn import functional as F
from sb3_contrib import MaskablePPO
from stable_baselines3.common.callbacks import BaseCallback, CheckpointCallback, CallbackList
from stable_baselines3.common.monitor import Monitor
from stable_baselines3.common.utils import explained_variance
from stable_baselines3.common.vec_env import SubprocVecEnv
from bar_env import BeyondAllReasonEnv
import glob
import shutil
from bar_env import BeyondAllReasonEnv, POOL_DIR
from collections import deque
import json
from bar_env import BeyondAllReasonEnv, POOL_DIR, CURRICULUM_PATH, CURRICULUM_STAGES


BASE_DIR = r"C:\ml_projects\bar-rl"
MODELS_DIR = os.path.join(BASE_DIR, "models")
LOGS_DIR = os.path.join(BASE_DIR, "logs")
ANCHOR_ZIP = os.path.join(MODELS_DIR, "bar_ppo_v6_bc_anchor.zip")
NUM_ENVS = 4
PROMOTE_THRESHOLDS = {
    1: (15, 0.75),  # Stage 1 (SimpleAI): promote at >= 75% over 15+ games
    2: (20, 0.65),  # Stage 2 (BARb Medium + 50% SP): promote at >= 65% over 20+ games
    3: (20, 0.60),  # Stage 3 (BARb Hard + 50% SP): promote at >= 60% over 20+ games
}

class KLAnchoredMaskablePPO(MaskablePPO):
    def __init__(self, *args, anchor_path=None, kl_beta=0.02, kl_beta_end=0.002, kl_decay_steps=500_000, **kwargs):
        super().__init__(*args, **kwargs)
        self.kl_beta_start = kl_beta
        self.kl_beta_end = kl_beta_end
        self.kl_decay_steps = max(int(kl_decay_steps), 1)
        self.ref_policy = None
        if anchor_path and os.path.exists(anchor_path):
            self.load_anchor(anchor_path)

    def load_anchor(self, anchor_path):
        ref_model = MaskablePPO.load(anchor_path, device=self.device)
        self.ref_policy = ref_model.policy
        self.ref_policy.eval()
        for p in self.ref_policy.parameters():
            p.requires_grad = False
        print(f"Loaded frozen BC anchor policy from {anchor_path} (beta={self.kl_beta_start} -> {self.kl_beta_end})")

    STAGE_KL_BETA = {1: 0.015, 2: 0.008, 3: 0.003, 4: 0.001}

    def _current_kl_beta(self):
        stage = 1
        if os.path.exists(CURRICULUM_PATH):
            try:
                with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                    stage = max(1, min(4, int(json.load(cf).get("stage", 1))))
            except Exception:
                stage = 1
        return self.STAGE_KL_BETA.get(stage, 0.003)

    def train(self) -> None:
        self.policy.set_training_mode(True)
        self._update_learning_rate(self.policy.optimizer)
        clip_range = self.clip_range(self._current_progress_remaining)
        clip_range_vf = self.clip_range_vf(self._current_progress_remaining) if self.clip_range_vf is not None else None

        entropy_losses, pg_losses, value_losses, clip_fractions, kl_anchor_losses = [], [], [], [], []
        continue_training = True
        current_beta = self._current_kl_beta()

        for epoch in range(self.n_epochs):
            approx_kl_divs = []
            for rollout_data in self.rollout_buffer.get(self.batch_size):
                actions = rollout_data.actions.long()
                if actions.ndim > 1 and actions.shape[-1] == 1:
                    actions = actions.flatten()
                values, log_prob, entropy = self.policy.evaluate_actions(
                    rollout_data.observations, actions, action_masks=rollout_data.action_masks
                )
                values = values.flatten()

                advantages = rollout_data.advantages
                if self.normalize_advantage and len(advantages) > 1:
                    advantages = (advantages - advantages.mean()) / (advantages.std() + 1e-8)

                ratio = torch.exp(log_prob - rollout_data.old_log_prob)
                policy_loss_1 = advantages * ratio
                policy_loss_2 = advantages * torch.clamp(ratio, 1 - clip_range, 1 + clip_range)
                policy_loss = -torch.min(policy_loss_1, policy_loss_2).mean()

                # KL-divergence anchor to frozen pre-trained BC policy
                if self.ref_policy is not None and current_beta > 0.0:
                    anc_masks = rollout_data.action_masks[:, :39] if rollout_data.action_masks is not None else None
                    with torch.no_grad():
                        ref_dist = self.ref_policy.get_distribution(
                            rollout_data.observations, action_masks=anc_masks
                        ).distribution
                    cur_dist_obj = self.policy.get_distribution(
                        rollout_data.observations, action_masks=rollout_data.action_masks
                    )
                    cur_primary = cur_dist_obj.distributions[0] if hasattr(cur_dist_obj, "distributions") else cur_dist_obj.distribution
                    kl_to_ref = kl_divergence(cur_primary, ref_dist).mean()
                    policy_loss = policy_loss + current_beta * kl_to_ref
                    kl_anchor_losses.append(kl_to_ref.item())

                pg_losses.append(policy_loss.item())
                clip_fractions.append(torch.mean((torch.abs(ratio - 1) > clip_range).float()).item())

                if clip_range_vf is None:
                    values_pred = values
                else:
                    values_pred = rollout_data.old_values + torch.clamp(values - rollout_data.old_values, -clip_range_vf, clip_range_vf)
                value_loss = F.mse_loss(rollout_data.returns, values_pred)
                value_losses.append(value_loss.item())

                entropy_loss = -torch.mean(entropy) if entropy is not None else -torch.mean(-log_prob)
                entropy_losses.append(entropy_loss.item())

                loss = policy_loss + self.ent_coef * entropy_loss + self.vf_coef * value_loss

                with torch.no_grad():
                    log_ratio = log_prob - rollout_data.old_log_prob
                    approx_kl_div = torch.mean((torch.exp(log_ratio) - 1) - log_ratio).cpu().numpy()
                    approx_kl_divs.append(approx_kl_div)

                if self.target_kl is not None and approx_kl_div > 1.5 * self.target_kl:
                    continue_training = False
                    break

                self.policy.optimizer.zero_grad()
                loss.backward()
                torch.nn.utils.clip_grad_norm_(self.policy.parameters(), self.max_grad_norm)
                self.policy.optimizer.step()

            self._n_updates += 1
            if not continue_training:
                break

        explained_var = explained_variance(self.rollout_buffer.values.flatten(), self.rollout_buffer.returns.flatten())
        self.logger.record("train/entropy_loss", np.mean(entropy_losses))
        self.logger.record("train/policy_gradient_loss", np.mean(pg_losses))
        self.logger.record("train/value_loss", np.mean(value_losses))
        self.logger.record("train/approx_kl", np.mean(approx_kl_divs))
        self.logger.record("train/clip_fraction", np.mean(clip_fractions))
        self.logger.record("train/loss", loss.item())
        self.logger.record("train/explained_variance", explained_var)
        if kl_anchor_losses:
            self.logger.record("train/kl_to_pretrained", np.mean(kl_anchor_losses))
            self.logger.record("train/kl_beta", current_beta)
        self.logger.record("train/n_updates", self._n_updates, exclude="tensorboard")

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
            snap = os.path.join(self.pool_dir, f"pool_v6_{self.num_timesteps}.zip")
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
            snap = os.path.join(self.pool_dir, f"pool_v6_{self.num_timesteps}.zip")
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
            dt = max(now - self.last_time, 1e-6)
            sps = (self.num_timesteps - self.last_print) / dt
            ts = datetime.now().strftime("%H:%M:%S")
            self.last_print = self.num_timesteps
            self.last_time = now
            st = 1
            if os.path.exists(CURRICULUM_PATH):
                try:
                    with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                        st = int(json.load(cf).get("stage", 1))
                except Exception:
                    st = 1
            st_name = CURRICULUM_STAGES.get(st, CURRICULUM_STAGES[1])["name"]
            print(f"[{ts}] Steps: {self.num_timesteps:,} | {sps:.1f} sps | {st_name}")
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
        dones = self.locals.get("dones", ())
        infos = self.locals.get("infos", ())
        for done, info in zip(dones, infos):
            if done and isinstance(info, dict) and "effective_win" in info:
                self.window.append(1.0 if info["effective_win"] else 0.0)
                win_rate = float(np.mean(self.window))
                self.logger.record("train/curriculum_stage", float(self.stage))
                self.logger.record("train/rolling_win_rate", win_rate)
                if self.stage in PROMOTE_THRESHOLDS:
                    min_games, req_wr = PROMOTE_THRESHOLDS[self.stage]
                    if len(self.window) >= min_games and win_rate >= req_wr:
                        self.stage += 1
                        self.window.clear()
                        self._save_stage()
                        # Refresh self-play pool with current policy on stage promotion
                        for old_zip in glob.glob(os.path.join(POOL_DIR, "*.zip")):
                            try:
                                os.remove(old_zip)
                            except OSError:
                                pass
                        snap = os.path.join(POOL_DIR, f"pool_v6_stage{self.stage}_{self.num_timesteps}.zip")
                        self.model.save(snap)
                        print(f"\n[Curriculum] PROMOTED -> {CURRICULUM_STAGES[self.stage]['name']} (win rate: {win_rate*100:.1f}%)\n")
        return True

def make_env(rank):
    def _init():
        time.sleep(rank * 3.0)
        env = BeyondAllReasonEnv(env_id=rank, headless=True, opponent="BARb", self_play_ratio=0.75)
        return Monitor(env)
    return _init


if __name__ == "__main__":
    os.makedirs(MODELS_DIR, exist_ok=True)
    os.makedirs(LOGS_DIR, exist_ok=True)
    os.makedirs(POOL_DIR, exist_ok=True)

    latest_zip = os.path.join(MODELS_DIR, "bar_ppo_v6_latest.zip")
    if not glob.glob(os.path.join(POOL_DIR, "*.zip")):
        seed_src = latest_zip if os.path.exists(latest_zip) else ANCHOR_ZIP
        if os.path.exists(seed_src):
            shutil.copy2(seed_src, os.path.join(POOL_DIR, "pool_v6_seed.zip"))

    env = SubprocVecEnv([make_env(i) for i in range(NUM_ENVS)])

    def create_multidiscrete_model():
        return KLAnchoredMaskablePPO(
            policy="MlpPolicy",
            env=env,
            anchor_path=ANCHOR_ZIP,
            kl_beta=0.015,
            kl_beta_end=0.008,
            kl_decay_steps=500_000,
            learning_rate=3e-4,
            n_steps=1024,
            batch_size=512,
            n_epochs=10,
            gamma=0.996,
            gae_lambda=0.95,
            ent_coef=0.015,
            policy_kwargs=dict(net_arch=dict(pi=list((256, 256)), vf=list((256, 256)))),
            tensorboard_log=LOGS_DIR,
            device="cpu",
            verbose=1,
        )

    if os.path.exists(latest_zip):
        probe = MaskablePPO.load(latest_zip, device="cpu")
        is_multidiscrete = hasattr(probe.action_space, "nvec") and list(probe.action_space.nvec) == [39, 5]
        if is_multidiscrete:
            print(f"Resuming v6 MultiDiscrete([39, 5]) training from {latest_zip}...")
            model = KLAnchoredMaskablePPO.load(latest_zip, env=env, device="cpu")
            model.ent_coef = 0.015
            model.ref_policy = None
            if os.path.exists(ANCHOR_ZIP):
                model.load_anchor(ANCHOR_ZIP)
        else:
            print(f"Warm-starting MultiDiscrete([39, 5]) policy from {latest_zip} ({probe.num_timesteps:,} steps)...")
            model = create_multidiscrete_model()
            old_sd = probe.policy.state_dict()
            new_sd = model.policy.state_dict()
            with torch.no_grad():
                for k, v in old_sd.items():
                    if k in new_sd:
                        if new_sd[k].shape == v.shape:
                            new_sd[k].copy_(v)
                        elif k.startswith("action_net.") and new_sd[k].shape[0] == 44 and v.shape[0] == 39:
                            new_sd[k][:39].copy_(v)
                            new_sd[k][39:].normal_(0.0, 0.01)
            model.policy.load_state_dict(new_sd)
            model.num_timesteps = int(probe.num_timesteps)
            model._num_timesteps_at_start = int(probe.num_timesteps)
    else:
        print("Initializing fresh v6 KLAnchoredMaskablePPO network (111-obs / MultiDiscrete([39, 5]))...")
        model = create_multidiscrete_model()

    callbacks = CallbackList([
        LiveProgressCallback(),
        CurriculumCallback(window_size=20),
        SelfPlayPoolCallback(pool_dir=POOL_DIR, save_freq=25_000, max_pool_size=15),
        CheckpointCallback(save_freq=max(5_000 // NUM_ENVS, 1), save_path=MODELS_DIR, name_prefix="bar_ppo_v6"),
    ])

    cur_stage = 1
    if os.path.exists(CURRICULUM_PATH):
        try:
            with open(CURRICULUM_PATH, "r", encoding="utf-8") as cf:
                cur_stage = max(1, min(4, int(json.load(cf).get("stage", 1))))
        except Exception:
            cur_stage = 1
    print(f"Launching {NUM_ENVS} parallel BAR v6 instances ({CURRICULUM_STAGES[cur_stage]['name']})...")

    try:
        model.learn(total_timesteps=4_000_000, callback=callbacks, reset_num_timesteps=False)
    except KeyboardInterrupt:
        print("\nTraining paused by user—saving v6 weights...")
    finally:
        model.save(os.path.join(MODELS_DIR, "bar_ppo_v6_latest"))
        print("Saved model to models/bar_ppo_v6_latest.zip")
        try:
            env.close()
        except Exception:
            pass
        os.system("taskkill /F /IM spring-headless.exe >nul 2>&1")
