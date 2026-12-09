import os, shutil
import numpy as np
import torch
import torch.nn as nn
from torch.utils.data import TensorDataset, DataLoader
import gymnasium as gym
from gymnasium import spaces
from sb3_contrib import MaskablePPO
from bar_env import OBS_SIZE, ACTION_SIZE

BASE_DIR = r"C:\ml_projects\bar-rl"
MODELS_DIR = os.path.join(BASE_DIR, "models_v7")
DATA_PATH = os.path.join(BASE_DIR, "demos_dataset.npz")


class DummyV7Env(gym.Env):
    def __init__(self):
        super().__init__()
        self.observation_space = spaces.Box(-5.0, 5.0, shape=(OBS_SIZE,), dtype=np.float32)
        self.action_space = spaces.Discrete(ACTION_SIZE)
    def action_masks(self): return np.ones(ACTION_SIZE, dtype=bool)
    def reset(self, seed=None, options=None): return np.zeros(OBS_SIZE, dtype=np.float32), {}
    def step(self, action): return np.zeros(OBS_SIZE, dtype=np.float32), 0.0, True, False, {}


if __name__ == "__main__":
    os.makedirs(MODELS_DIR, exist_ok=True)
    data = np.load(DATA_PATH)
    raw_obs = data["obs"].astype(np.float32)
    if raw_obs.shape[1] == 74:
        raw_obs = np.concatenate([raw_obs, np.ones((len(raw_obs), 3), dtype=np.float32)], axis=1)
    obs, acts = torch.tensor(raw_obs, dtype=torch.float32), torch.tensor(data["acts"], dtype=torch.long)
    counts = np.bincount(data["acts"], minlength=ACTION_SIZE).astype(np.float32)
    w = np.where(counts > 0, np.minimum((counts.max() / np.maximum(counts, 1.0)) ** 0.25, 3.0), 0.0)
    w[0] *= 0.02

    model = MaskablePPO("MlpPolicy", DummyV7Env(), policy_kwargs=dict(net_arch=dict(pi=[128, 128], vf=[128, 128])), device="cpu")
    opt = torch.optim.AdamW(model.policy.parameters(), lr=5e-4, weight_decay=1e-4)
    crit = nn.CrossEntropyLoss(weight=torch.tensor(w, dtype=torch.float32), label_smoothing=0.05)

    for ep in range(1, 26):
        tot_loss, correct = 0.0, 0
        for bx, by in DataLoader(TensorDataset(obs, acts), batch_size=256, shuffle=True):
            opt.zero_grad()
            logits = model.policy.get_distribution(bx).distribution.logits
            loss = crit(logits, by)
            loss.backward(); opt.step()
            tot_loss += loss.item() * len(by)
            correct += (logits.argmax(dim=1) == by).sum().item()
        if ep % 5 == 0 or ep == 1:
            print(f"Epoch {ep:02d}/25 | Loss: {tot_loss/len(acts):.4f} | Top-1 Acc: {100*correct/len(acts):.1f}%")

    anchor_zip = os.path.join(MODELS_DIR, "bar_ppo_v7_bc_anchor.zip")
    latest_zip = os.path.join(MODELS_DIR, "bar_ppo_v7_latest.zip")
    model.save(anchor_zip)
    shutil.copy2(anchor_zip, latest_zip)
    print(f"Saved native v7 BC anchor to {anchor_zip} and {latest_zip}!")
