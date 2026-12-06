import os
import shutil
import numpy as np
import torch
import torch.nn as nn
from torch.utils.data import TensorDataset, DataLoader
import gymnasium as gym
from gymnasium import spaces
from sb3_contrib import MaskablePPO
from stable_baselines3.common.vec_env import DummyVecEnv
from bar_env import OBS_SIZE, ACTION_SIZE

BASE_DIR = r"C:\ml_projects\bar-rl"
MODELS_DIR = os.path.join(BASE_DIR, "models")
DATA_PATH = os.path.join(BASE_DIR, "demos_dataset.npz")
NUM_ACTIONS = ACTION_SIZE


def upgrade_v5_dataset_to_v6(raw_obs, raw_acts):
    if raw_obs.shape[1] == OBS_SIZE:
        return raw_obs.astype(np.float32), raw_acts.astype(np.int64)

    n = raw_obs.shape[0]
    obs_v6 = np.zeros((n, OBS_SIZE), dtype=np.float32)
    obs_v6[:, :18] = raw_obs[:, :18]
    obs_v6[:, 20:23] = raw_obs[:, 20:23]

    grid_v5 = raw_obs[:, 23:71].reshape(n, 16, 3)
    grid_v6 = np.zeros((n, 16, 5), dtype=np.float32)
    grid_v6[:, :, :3] = grid_v5
    grid_v6[:, :, 4] = 1.0
    obs_v6[:, 23:103] = grid_v6.reshape(n, 80)
    obs_v6[:, 103:111] = raw_obs[:, 71:79]

    acts_v6 = raw_acts.astype(np.int64).copy()
    remap = {11: 19, 12: 26, 13: 14}
    for old_a in range(14, 24):
        remap[old_a] = old_a + 13
    for old_a, new_a in remap.items():
        acts_v6[raw_acts == old_a] = new_a
    return obs_v6, acts_v6


class InstantDummyMaskEnv(gym.Env):
    def __init__(self):
        super().__init__()
        self.observation_space = spaces.Box(-5.0, 5.0, shape=(OBS_SIZE,), dtype=np.float32)
        self.action_space = spaces.Discrete(NUM_ACTIONS)

    def action_masks(self):
        return np.ones(NUM_ACTIONS, dtype=bool)

    def reset(self, seed=None, options=None):
        return np.zeros(OBS_SIZE, dtype=np.float32), {}

    def step(self, action):
        return np.zeros(OBS_SIZE, dtype=np.float32), 0.0, True, False, {}
if __name__ == "__main__":
    os.makedirs(MODELS_DIR, exist_ok=True)
    data = np.load(DATA_PATH)
    obs_np, acts_np = upgrade_v5_dataset_to_v6(data["obs"], data["acts"])
    obs = torch.tensor(obs_np, dtype=torch.float32)
    acts = torch.tensor(acts_np, dtype=torch.long)

    counts = np.bincount(acts_np, minlength=NUM_ACTIONS).astype(np.float32)
    weights = np.where(counts > 0, np.minimum((counts.max() / np.maximum(counts, 1.0)) ** 0.25, 3.0), 0.0)
    for idx, mult in ((0, 0.08), (1, 2.2), (2, 1.6), (4, 1.3), (27, 0.35), (30, 1.5), (33, 0.15)):
        weights[idx] = float(weights[idx]) * mult
    class_weights = torch.tensor(weights, dtype=torch.float32)

    dummy_env = DummyVecEnv([lambda: InstantDummyMaskEnv()])
    model = MaskablePPO(
        policy="MlpPolicy",
        env=dummy_env,
        learning_rate=3e-4,
        n_steps=1024,
        batch_size=512,
        n_epochs=10,
        gamma=0.996,
        gae_lambda=0.95,
        ent_coef=0.025,
        policy_kwargs=dict(net_arch=dict(pi=list((256, 256)), vf=list((256, 256)))),
        tensorboard_log=os.path.join(BASE_DIR, "logs"),
        device="cpu",
    )

    policy = model.policy
    optimizer = torch.optim.AdamW(policy.parameters(), lr=5e-4, weight_decay=1e-4)
    criterion = nn.CrossEntropyLoss(weight=class_weights, label_smoothing=0.05)
    loader = DataLoader(TensorDataset(obs, acts), batch_size=256, shuffle=True)

    for epoch in range(1, 21):
        total_loss, correct = 0.0, 0
        for bx, by in loader:
            optimizer.zero_grad()
            dist = policy.get_distribution(bx)
            logits = dist.distribution.logits
            loss = criterion(logits, by)
            loss.backward()
            optimizer.step()
            total_loss += loss.item() * len(by)
            correct += (logits.argmax(dim=1) == by).sum().item()
        if epoch % 5 == 0 or epoch == 1:
            print(f"Epoch {epoch:02d}/20 | Loss: {total_loss/len(acts):.4f} | Top-1 Acc: {100*correct/len(acts):.1f}%")

    anchor_zip = os.path.join(MODELS_DIR, "bar_ppo_v6_bc_anchor.zip")
    latest_zip = os.path.join(MODELS_DIR, "bar_ppo_v6_latest.zip")
    model.save(anchor_zip)
    shutil.copy2(anchor_zip, latest_zip)
    print(f"Saved v6 MaskablePPO BC anchor to {anchor_zip} and {latest_zip}!")
