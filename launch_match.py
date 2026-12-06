import glob
import os
import subprocess

BAR_DATA = r"C:\Program Files\Beyond-All-Reason\data"
script_path = os.path.join(BAR_DATA, "_script.txt")

# Pick the most recently modified spring.exe (not alphabetical!)
engines = glob.glob(os.path.join(BAR_DATA, "engine", "*", "spring.exe"))
if not engines:
    raise FileNotFoundError(f"No spring.exe found in {BAR_DATA}\\engine")
engine_exe = max(engines, key=os.path.getmtime)

print(f"Launching newest engine: {engine_exe}")
print(f"With verified script:    {script_path}")
subprocess.Popen([engine_exe, "--write-dir", BAR_DATA, script_path])
