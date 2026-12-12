import os
import tempfile
import unittest

import gymnasium as gym
import numpy as np
from gymnasium import spaces
from sb3_contrib import MaskablePPO
from stable_baselines3.common.monitor import Monitor
from stable_baselines3.common.vec_env import SubprocVecEnv

from bar_env import ACTION_SIZE, BeyondAllReasonEnv


class MaskOnlyEnv(gym.Env):
    def __init__(self):
        super().__init__()
        self.observation_space = spaces.Box(
            -1.0,
            1.0,
            shape=(1,),
            dtype=np.float32,
        )
        self.action_space = spaces.Discrete(ACTION_SIZE)
        self.mask = np.zeros(ACTION_SIZE, dtype=bool)
        self.mask[3] = True

    def action_masks(self):
        return self.mask.copy()

    def reset(self, seed=None, options=None):
        super().reset(seed=seed)
        return np.zeros(1, dtype=np.float32), {}

    def step(self, action):
        if action != 3:
            raise AssertionError(f"MaskablePPO selected masked action {action}.")
        return np.zeros(1, dtype=np.float32), 0.0, False, False, {}


def make_masked_env():
    return Monitor(MaskOnlyEnv())


class ActionMaskTests(unittest.TestCase):
    def setUp(self):
        self.env = BeyondAllReasonEnv.__new__(BeyondAllReasonEnv)

    def test_extracts_the_lua_mask_without_widening_it(self):
        raw_mask = [1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        mask = self.env._extract_mask({"action_mask": raw_mask})
        np.testing.assert_array_equal(mask, np.asarray(raw_mask, dtype=bool))

    def test_invalid_or_missing_masks_fail_closed(self):
        invalid_states = [
            {},
            {"action_mask": [1] * (ACTION_SIZE - 1)},
            {"action_mask": [0] * ACTION_SIZE},
            {"action_mask": [1, 0, 0, 0, 0, 0, 0, 0, 0, 2]},
        ]
        for state in invalid_states:
            with self.subTest(state=state):
                with self.assertRaises(ValueError):
                    self.env._extract_mask(state)

    def test_step_rejects_a_masked_action_before_writing_it(self):
        self.env.last_mask = np.asarray(
            [True] + [False] * (ACTION_SIZE - 1),
            dtype=bool,
        )
        self.env.seq = 0
        with tempfile.TemporaryDirectory() as directory:
            self.env.act_path = os.path.join(directory, "action.txt")
            with self.assertRaisesRegex(ValueError, "masked as illegal"):
                self.env.step(1)
            self.assertEqual(self.env.seq, 0)
            self.assertFalse(os.path.exists(self.env.act_path))

    def test_maskable_ppo_respects_masks_through_monitor_wrapper(self):
        vector_env = SubprocVecEnv([make_masked_env], start_method="spawn")
        try:
            model = MaskablePPO(
                "MlpPolicy",
                vector_env,
                n_steps=4,
                batch_size=4,
                n_epochs=1,
                policy_kwargs=dict(net_arch=dict(pi=[8], vf=[8])),
                device="cpu",
                verbose=0,
            )
            model.learn(total_timesteps=4)
        finally:
            vector_env.close()


if __name__ == "__main__":
    unittest.main()
