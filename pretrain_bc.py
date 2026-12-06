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
from bar_env import OBS_SIZE

BASE_DIR = r"C:\ml_projects\bar-rl"
MODELS_DIR = os.path.join(BASE_DIR, "models")
DATA_PATH = os.path.join(BASE_DIR, "demos_dataset.npz")
NUM_ACTIONS = 24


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
    obs = torch.tensor(data["obs"], dtype=torch.float32)
    acts = torch.tensor(data["acts"], dtype=torch.long)

    counts = np.bincount(data["acts"], minlength=NUM_ACTIONS).astype(np.float32)
    weights = np.where(counts > 0, np.minimum((counts.max() / np.maximum(counts, 1.0)) ** 0.25, 3.0), 0.0)
    for idx, mult in ((0, 0.08), (1, 2.2), (2, 1.6), (4, 1.3), (14, 0.35), (17, 1.5), (20, 0.15)):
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

    anchor_zip = os.path.join(MODELS_DIR, "bar_ppo_v5_bc_anchor.zip")
    latest_zip = os.path.join(MODELS_DIR, "bar_ppo_v5_latest.zip")
    model.save(anchor_zip)
    shutil.copy2(anchor_zip, latest_zip)
    print(f"Saved v5 MaskablePPO BC anchor to {anchor_zip} and {latest_zip}!")
