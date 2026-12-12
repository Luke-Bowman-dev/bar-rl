import os
import tempfile
import unittest

import numpy as np

from bar_env import ACTION_SIZE, OBS_SIZE
from pretrain_bc import load_dataset


class BehaviorCloningDatasetTests(unittest.TestCase):
    def test_unlabeled_intervals_are_excluded_from_behavior_cloning(self):
        actions = np.asarray([0] + [1] * 5 + [2] * 5 + [4] * 5, dtype=np.int64)
        observations = np.zeros((len(actions), OBS_SIZE), dtype=np.float32)
        masks = np.ones((len(actions), ACTION_SIZE), dtype=bool)

        with tempfile.TemporaryDirectory() as directory:
            data_path = os.path.join(directory, "demos.npz")
            np.savez_compressed(
                data_path,
                obs=observations,
                acts=actions,
                masks=masks,
                schema_version=np.asarray(8, dtype=np.int16),
            )
            loaded_obs, loaded_actions, loaded_masks, counts = load_dataset(data_path)

        self.assertEqual(len(loaded_actions), 15)
        self.assertEqual(loaded_obs.shape, (15, OBS_SIZE))
        self.assertEqual(loaded_masks.shape, (15, ACTION_SIZE))
        self.assertEqual(counts[0], 0)
        self.assertEqual(counts[1], 5)
        self.assertEqual(counts[2], 5)
        self.assertEqual(counts[4], 5)


if __name__ == "__main__":
    unittest.main()
