import argparse
import os

import gymnasium as gym
import numpy as np
import torch
from gymnasium import spaces
from sb3_contrib import MaskablePPO
from torch.utils.data import DataLoader, TensorDataset

from bar_env import ACTION_SIZE, OBS_SIZE


BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_DATA = os.path.join(BASE_DIR, "demos_dataset_v8.npz")
DEFAULT_OUTPUT = os.path.join(
    BASE_DIR,
    "models_v8",
    "bar_ppo_v8_bc.zip",
)
REQUIRED_OPENING_ACTIONS = (1, 2, 4)


class DummyV8Env(gym.Env):
    def __init__(self):
        super().__init__()
        self.observation_space = spaces.Box(
            -5.0,
            5.0,
            shape=(OBS_SIZE,),
            dtype=np.float32,
        )
        self.action_space = spaces.Discrete(ACTION_SIZE)

    def action_masks(self):
        return np.ones(ACTION_SIZE, dtype=bool)

    def reset(self, seed=None, options=None):
        super().reset(seed=seed)
        return np.zeros(OBS_SIZE, dtype=np.float32), {}

    def step(self, action):
        return np.zeros(OBS_SIZE, dtype=np.float32), 0.0, True, False, {}


def load_dataset(path):
    with np.load(path, allow_pickle=False) as data:
        required_fields = {"obs", "acts", "masks", "schema_version"}
        missing_fields = required_fields.difference(data.files)
        if missing_fields:
            raise ValueError(
                f"{path} is not a v8 demonstration archive; "
                f"missing fields: {sorted(missing_fields)}."
            )
        schema_version = int(data["schema_version"])
        if schema_version != 8:
            raise ValueError(f"Expected v8 demonstrations, found schema {schema_version}.")
        observations = np.asarray(data["obs"], dtype=np.float32)
        actions = np.asarray(data["acts"], dtype=np.int64)
        masks = np.asarray(data["masks"], dtype=np.bool_)

    if observations.ndim != 2 or observations.shape[1] != OBS_SIZE:
        raise ValueError(
            f"Expected observations shaped (samples, {OBS_SIZE}), "
            f"received {observations.shape}."
        )
    if actions.ndim != 1 or len(actions) != len(observations):
        raise ValueError("Actions must be a one-dimensional label for every observation.")
    if masks.shape != (len(actions), ACTION_SIZE):
        raise ValueError(
            f"Expected masks shaped ({len(actions)}, {ACTION_SIZE}), received {masks.shape}."
        )
    if len(actions) < 2:
        raise ValueError("At least two valid demonstrations are required.")
    if not np.isfinite(observations).all():
        raise ValueError("Demonstration observations contain non-finite values.")
    if np.any(actions < 0) or np.any(actions >= ACTION_SIZE):
        raise ValueError(f"Demonstration labels must be in [0, {ACTION_SIZE - 1}].")
    if not masks.any(axis=1).all():
        raise ValueError("Every demonstration must have at least one legal action.")
    if not masks[np.arange(len(actions)), actions].all():
        invalid_count = int((~masks[np.arange(len(actions)), actions]).sum())
        raise ValueError(
            f"{invalid_count} demonstrations label actions forbidden by their recorded masks."
        )

    unlabeled = actions == 0
    if unlabeled.any():
        print(
            f"Ignoring {int(unlabeled.sum()):,} action-0 intervals without a recorded "
            "construction event."
        )
        observations = observations[~unlabeled]
        actions = actions[~unlabeled]
        masks = masks[~unlabeled]

    counts = np.bincount(actions, minlength=ACTION_SIZE)
    missing_opening = [
        action for action in REQUIRED_OPENING_ACTIONS if counts[action] < 5
    ]
    if missing_opening:
        raise ValueError(
            "The dataset needs at least five BARb Hard examples each for "
            f"opening/unit actions {REQUIRED_OPENING_ACTIONS}; "
            f"insufficient examples for {missing_opening} (counts={counts.tolist()})."
        )
    return observations, actions, masks, counts


def masked_predictions(policy, observations, masks):
    distribution = policy.get_distribution(
        observations,
        action_masks=masks.cpu().numpy(),
    )
    return distribution, distribution.distribution.probs.argmax(dim=1)


def main():
    parser = argparse.ArgumentParser(
        description="Behavior-clone a masked v8 policy from BARb Hard demonstrations."
    )
    parser.add_argument("--data", default=DEFAULT_DATA)
    parser.add_argument("--output", default=DEFAULT_OUTPUT)
    parser.add_argument("--epochs", type=int, default=60)
    parser.add_argument("--batch-size", type=int, default=256)
    parser.add_argument("--seed", type=int, default=8)
    args = parser.parse_args()
    if args.epochs < 1 or args.batch_size < 1:
        parser.error("epochs and batch-size must be positive.")

    observations, actions, masks, counts = load_dataset(args.data)
    rng = np.random.default_rng(args.seed)
    indices = rng.permutation(len(actions))
    validation_size = max(1, int(round(len(indices) * 0.1)))
    validation_indices = indices[:validation_size]
    training_indices = indices[validation_size:]

    training_counts = np.bincount(
        actions[training_indices],
        minlength=ACTION_SIZE,
    ).astype(np.float32)
    present_actions = training_counts > 0
    class_weights = np.zeros(ACTION_SIZE, dtype=np.float32)
    class_weights[present_actions] = np.minimum(
        (
            training_counts[present_actions].max()
            / training_counts[present_actions]
        ) ** 0.5,
        4.0,
    )
    training_observations = torch.as_tensor(
        observations[training_indices],
        dtype=torch.float32,
    )
    training_actions = torch.as_tensor(
        actions[training_indices],
        dtype=torch.long,
    )
    training_masks = torch.as_tensor(
        masks[training_indices],
        dtype=torch.bool,
    )
    sample_weights = torch.as_tensor(
        class_weights[actions[training_indices]],
        dtype=torch.float32,
    )
    training_batches = DataLoader(
        TensorDataset(
            training_observations,
            training_actions,
            training_masks,
            sample_weights,
        ),
        batch_size=args.batch_size,
        shuffle=True,
    )

    model = MaskablePPO(
        policy="MlpPolicy",
        env=DummyV8Env(),
        learning_rate=3e-4,
        n_steps=512,
        batch_size=256,
        n_epochs=10,
        gamma=0.992,
        gae_lambda=0.95,
        ent_coef=0.02,
        policy_kwargs=dict(net_arch=dict(pi=[128, 128], vf=[128, 128])),
        seed=args.seed,
        device="cpu",
        verbose=0,
    )
    optimizer = torch.optim.AdamW(
        model.policy.parameters(),
        lr=5e-4,
        weight_decay=1e-4,
    )
    validation_observations = torch.as_tensor(
        observations[validation_indices],
        dtype=torch.float32,
    )
    validation_actions = torch.as_tensor(
        actions[validation_indices],
        dtype=torch.long,
    )
    validation_masks = torch.as_tensor(
        masks[validation_indices],
        dtype=torch.bool,
    )

    for epoch in range(1, args.epochs + 1):
        model.policy.set_training_mode(True)
        total_loss = 0.0
        total_weight = 0.0
        correct = 0
        seen = 0
        for batch_obs, batch_actions, batch_masks, batch_weights in training_batches:
            distribution, predictions = masked_predictions(
                model.policy,
                batch_obs,
                batch_masks,
            )
            sample_losses = -distribution.log_prob(batch_actions)
            weight_sum = batch_weights.sum().clamp_min(1e-8)
            loss = (sample_losses * batch_weights).sum() / weight_sum
            optimizer.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.policy.parameters(), 0.5)
            optimizer.step()

            total_loss += float(loss.detach()) * float(weight_sum)
            total_weight += float(weight_sum)
            correct += int((predictions == batch_actions).sum())
            seen += len(batch_actions)

        model.policy.set_training_mode(False)
        with torch.no_grad():
            validation_distribution, validation_predictions = masked_predictions(
                model.policy,
                validation_observations,
                validation_masks,
            )
            validation_loss = float(
                -validation_distribution.log_prob(validation_actions).mean()
            )
            validation_accuracy = float(
                (validation_predictions == validation_actions).float().mean()
            )
        if epoch == 1 or epoch % 5 == 0 or epoch == args.epochs:
            action_metrics = []
            for action in REQUIRED_OPENING_ACTIONS:
                selected = validation_actions == action
                sample_count = int(selected.sum())
                if sample_count:
                    correct_count = int(
                        (validation_predictions[selected] == action).sum()
                    )
                    action_metrics.append(
                        f"a{action}={correct_count}/{sample_count}"
                    )
            print(
                f"Epoch {epoch:02d}/{args.epochs} | "
                f"train loss={total_loss / max(total_weight, 1e-8):.4f} | "
                f"train masked accuracy={100 * correct / max(seen, 1):.1f}% | "
                f"validation loss={validation_loss:.4f} | "
                f"validation masked accuracy={100 * validation_accuracy:.1f}% | "
                f"opening/unit actions: {', '.join(action_metrics)}"
            )

    output_path = os.path.abspath(args.output)
    os.makedirs(os.path.dirname(output_path), exist_ok=True)
    model.save(output_path)
    print(
        f"Saved v8 BARb Hard behavior-cloned weights to {output_path}. "
        f"Dataset action counts: {counts.tolist()}."
    )


if __name__ == "__main__":
    main()
