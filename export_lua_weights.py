import glob
import os
import shutil
import sys
import torch
from sb3_contrib import MaskablePPO
from bar_env import BAR_DATA

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
MODELS_DIR = os.path.join(BASE_DIR, "models")
OUT_LUA = os.path.join(BASE_DIR, "vanguard_weights.lua")


def resolve_model_path(args):
    if args:
        arg = args[0]
        if os.path.exists(arg):
            return arg
        step_zip = os.path.join(MODELS_DIR, f"bar_ppo_v7_{arg}_steps.zip")
        if os.path.exists(step_zip):
            return step_zip
    latest = os.path.join(MODELS_DIR, "bar_ppo_v7_latest.zip")
    if os.path.exists(latest):
        return latest
    zips = sorted(glob.glob(os.path.join(MODELS_DIR, "bar_ppo_v7_*_steps.zip")), key=os.path.getmtime)
    if zips:
        return zips[-1]
    return None


def fmt_vec(tensor):
    vals = tensor.detach().cpu().numpy().tolist()
    return "{" + ",".join(f"{v:.6g}" for v in vals) + "}"


def fmt_mat(tensor):
    rows = tensor.detach().cpu().numpy().tolist()
    return "{\n" + ",\n".join("  {" + ",".join(f"{v:.6g}" for v in r) + "}" for r in rows) + "\n}"


def main():
    model_path = resolve_model_path(sys.argv[1:])
    if not model_path:
        print(f"No v7 model found yet in {MODELS_DIR} — skipping weight export.")
        return
    print(f"Exporting actor MLP from {os.path.basename(model_path)} -> {OUT_LUA}...")
    model = MaskablePPO.load(model_path, device="cpu")
    policy = model.policy

    # SB3 MlpPolicy actor layers: mlp_extractor.policy_net[0] (Linear 74->128), [2] (Linear 128->128), action_net (Linear 128->21)
    l1 = policy.mlp_extractor.policy_net[0]
    l2 = policy.mlp_extractor.policy_net[2]
    l3 = policy.action_net

    with open(OUT_LUA, "w", encoding="utf-8") as f:
        f.write("-- Auto-generated actor weights for Vanguard (BAR-RL v7)\n")
        f.write("return {\n")
        f.write(f"  w1 = {fmt_mat(l1.weight)},\n")
        f.write(f"  b1 = {fmt_vec(l1.bias)},\n")
        f.write(f"  w2 = {fmt_mat(l2.weight)},\n")
        f.write(f"  b2 = {fmt_vec(l2.bias)},\n")
        f.write(f"  w3 = {fmt_mat(l3.weight)},\n")
        f.write(f"  b3 = {fmt_vec(l3.bias)},\n")
        f.write("}\n")

    size_kb = os.path.getsize(OUT_LUA) / 1024.0
    print(f"Wrote {OUT_LUA} ({size_kb:.1f} KB)")

    bar_gadgets = os.path.join(BAR_DATA, "games", "bar_rl.sdd", "LuaRules", "Configs")
    if os.path.isdir(os.path.join(BAR_DATA, "games", "bar_rl.sdd")):
        os.makedirs(bar_gadgets, exist_ok=True)
        dst = os.path.join(bar_gadgets, "vanguard_weights.lua")
        shutil.copy2(OUT_LUA, dst)
        print(f"Copied to {dst}")


if __name__ == "__main__":
    main()
