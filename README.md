# Vanguard (BAR-RL v5): Human-Paced Reinforcement Learning Bot for Beyond All Reason

**Vanguard** is an open-source Reinforcement Learning (RL) Skirmish AI and Lua engine bridge for **Beyond All Reason (BAR)**. Trained with **KL-Anchored MaskablePPO** (`sb3-contrib`) and exported to pure Lua (`vanguard_weights.lua`), Vanguard runs **100% natively inside Beyond All Reason** with no external Python process required during gameplay.

---

## Highlights & Playstyle

- **100% Native In-Game Execution:** The trained `(79 -> 256 -> 256 -> 24)` policy network runs directly inside BAR's Lua gadget (`rl_bridge.lua` + `vanguard_weights.lua`)—no Python background script required to play against it.
- **Fair, Human-Paced APM:** Selects 1 of 24 high-level macro-actions every 12 game frames (`0.4s`), governed by a recharging token-bucket APM limiter (`15` max tokens) rather than superhuman per-frame unit micro.
- **Dual-Faction Support (Armada & Cortex):** A single policy plays both Armada and Cortex seamlessly, automatically mapping economy, factories, constructors, and combat units to each faction's roster.
- **Emergent Macro Behavior:** Executes `Mex -> Wind/Solar -> T1 Bot Lab` openings, packs energy & nano grids efficiently without blocking factory exits, leashes a base constructor for home eco scaling, fortifies expansions with LLTs, runs Lazarus/Necro wreck-reclaim loops, and pushes full 20-minute matches against Hard Barbarian (`BARb`).

---

## Playing Against Vanguard (No Python / No Terminal Required)

1. Download or clone this repository and double-click **`install_vanguard.bat`** once to install the Lua gadget, neural network weights, and Skirmish AI menu registration into Beyond All Reason.
2. Launch **Beyond All Reason** normally, open **Single Player -> Skirmish**, pick any 1v1 map, and click **Add AI -> Vanguard (BAR-RL v5)** (Armada or Cortex)—no background Python process needed while playing.

---

## Training, Watching & Exporting Weights (Optional Python Pipeline)

If you want to watch AI vs. AI matches, retrain, or export updated weights:

### 1. Install Python Dependencies

```bash
git clone https://github.com
cd bar-rl
python -m venv venv
venv\Scripts\activate
pip install -r requirements.txt
```

### 2. Watch AI vs. AI Matches (`watch_bot.py`)

```bash
# Watch Vanguard (Armada) vs. Hard Barbarian
python watch_bot.py

# Watch Vanguard (Cortex) vs. Hard Barbarian
python watch_bot.py --cortex

# Watch a live self-play mirror match (requires at least 1 .zip in models/pool/)
python watch_bot.py --selfplay
```

### 3. Train & Export New Weights (`train.py` & `export_lua_weights.py`)

```bash
python train.py
python export_lua_weights.py
```

_(After running `export_lua_weights.py`, double-click **`install_vanguard.bat`** to sync your newly exported weights into Beyond All Reason.)_

### 4. Warm-start v8 from BARb Hard demonstrations

Collect BARb Hard build/production examples against CircuitAI, then train and save a
mask-aware behavior-cloning checkpoint:

```bash
install_vanguard.bat
python collect_demos.py
python pretrain_bc.py
python train.py
```

The collector writes `demos_dataset_v8.npz` with the 78-value v8 observations,
10-action labels, and the legal-action mask recorded for every sample. The BC
training omits intervals with no observed construction event rather than treating
them as explicit Hold decisions. The checkpoint is saved as
`models_v8/bar_ppo_v8_bc.zip`. `train.py` resumes an existing
`bar_ppo_v8_latest.zip` first; otherwise it starts PPO from the BC checkpoint when
available, and only initializes random weights if neither checkpoint exists.

---

## Architecture Overview

- **Observation Space (`79` floats):**
  - `23` economy, build-power, factory, commander HP, threat distance, APM token, and pending-build state features.
  - `48` orientation-normalized 4×4 spatial map grid features (ally metal, enemy metal, and reclaimable wreck metal per sector).
  - `8` proportional army composition features (`raider`, `riot`, `skirm`, `t2`) for allied and visible enemy forces.
- **Action Space (`24` masked macro-actions):**
  - `00` Wait | `01` Mex | `02` Wind/Solar/Adv Solar | `03` Nano/Converter | `04` T1 Lab | `05` T2 Lab | `06` Fusion | `07–09` T1 Combat | `10` Defend/Intercept | `11–13` Left/Center/Right Attack | `14–15` Retreat | `16` Mex LLT | `17` Constructor | `18–21` Scout/Assault/AA/Rez | `22` T2 Mix | `23` Rez/Reclaim.

---

## Known Limitations & Future v6 Ideas

- **Fixed Squad Lane Splits:** Vanguard v5 splits attacks into fixed `25% / 50% / 25%` flank/center roles rather than selecting arbitrary spatial grid coordinates, which prevents full-army timing pushes against entrenched Hard Barbarian lines.
- **v6 Roadmap:** Replace fixed lane commands with spatial grid-cell movement/fight targets (fanning units across the target cell) to enable concentrated raids and multi-angle surrounds.

---

## License

Released under the **MIT License** — see [`LICENSE`](LICENSE) for details. Forking, retraining, and building v6+ improvements on top of this bridge are encouraged!
