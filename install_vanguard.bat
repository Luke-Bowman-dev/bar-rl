@echo off
setlocal enabledelayedexpansion
title Install Vanguard (BAR-RL v7) for Beyond All Reason

set "BASE_DIR=%~dp0"
set "BAR_DATA=C:\Program Files\Beyond-All-Reason\data"

:: Auto-export latest trained weights if Python and a v7 model checkpoint exist
if exist "%BASE_DIR%export_lua_weights.py" (
    set "PY_EXE="
    if exist "%BASE_DIR%venv\Scripts\python.exe" (
        set "PY_EXE=%BASE_DIR%venv\Scripts\python.exe"
    ) else (
        where python >nul 2>&1 && set "PY_EXE=python"
    )
    if defined PY_EXE (
        if exist "%BASE_DIR%models\bar_ppo_v7_*.zip" (
            echo Exporting latest Vanguard v7 weights to vanguard_weights.lua...
            "!PY_EXE!" "%BASE_DIR%export_lua_weights.py"
        )
    )
)

if not exist "%BAR_DATA%" (
    if exist "%LOCALAPPDATA%\Programs\Beyond-All-Reason\data" (
        set "BAR_DATA=%LOCALAPPDATA%\Programs\Beyond-All-Reason\data"
    ) else (
        echo Could not auto-detect Beyond All Reason data folder.
        set /p "BAR_DATA=Enter full path to Beyond-All-Reason\data: "
    )
)

if not exist "%BAR_DATA%" (
    echo [ERROR] Folder not found: "%BAR_DATA%"
    pause
    exit /b 1
)

set "SDD_SRC=%BASE_DIR%bar_rl.sdd"
set "BRIDGE_SRC=%SDD_SRC%\LuaRules\Gadgets\rl_bridge.lua"
set "WEIGHTS_SRC=%BASE_DIR%vanguard_weights.lua"

if not exist "%WEIGHTS_SRC%" (
    if exist "%SDD_SRC%\LuaRules\Configs\vanguard_weights.lua" set "WEIGHTS_SRC=%SDD_SRC%\LuaRules\Configs\vanguard_weights.lua"
)
if not exist "%WEIGHTS_SRC%" (
    if exist "%SDD_SRC%\LuaRules\Gadgets\vanguard_weights.lua" set "WEIGHTS_SRC=%SDD_SRC%\LuaRules\Gadgets\vanguard_weights.lua"
)

if not exist "%BRIDGE_SRC%" (
    echo [ERROR] Missing rl_bridge.lua in "%SDD_SRC%\LuaRules\Gadgets\"
    pause
    exit /b 1
)
if not exist "%WEIGHTS_SRC%" (
    echo [ERROR] Missing vanguard_weights.lua
    pause
    exit /b 1
)

echo Installing Vanguard (BAR-RL v7) into "%BAR_DATA%"...

:: Detect installed Beyond All Reason archive name from infolog.txt (fallback: rapid://byar:test)
set "BAR_ARCHIVE=rapid://byar:test"
if exist "%BAR_DATA%\infolog.txt" (
    for /f "tokens=*" %%A in ('findstr /C:"Beyond All Reason" "%BAR_DATA%\infolog.txt"') do (
        set "RAW_AR=%%~A"
        set "RAW_AR=!RAW_AR:*arName=!"
        set "RAW_AR=!RAW_AR:~2!"
        for /f "tokens=1 delims=," %%B in ("!RAW_AR!") do set "RAW_AR=%%B"
        set "BAR_ARCHIVE=!RAW_AR:~0,-1!"
    )
)
(
echo return {
echo   name = "BAR RL Headless",
echo   shortName = "BYAR",
echo   version = "v0.1",
echo   mutator = "Official",
echo   description = "Beyond All Reason with Vanguard RL Skirmish AI",
echo   modtype = 1,
echo   depend = {
echo     "!BAR_ARCHIVE!"
echo   }
echo }
) > "%SDD_SRC%\modinfo.lua"

:: Keep repo bar_rl.sdd clean (weights in LuaRules\Configs\, no LuaAI.lua override)
if not exist "%SDD_SRC%\LuaRules\Configs" mkdir "%SDD_SRC%\LuaRules\Configs"
copy /Y "%WEIGHTS_SRC%" "%SDD_SRC%\LuaRules\Configs\vanguard_weights.lua" >nul
if exist "%SDD_SRC%\LuaRules\Gadgets\vanguard_weights.lua" del /F /Q "%SDD_SRC%\LuaRules\Gadgets\vanguard_weights.lua"
if exist "%SDD_SRC%\LuaAI.lua" del /F /Q "%SDD_SRC%\LuaAI.lua"

:: 1. Sync bar_rl.sdd into BAR_DATA\games\bar_rl.sdd
if exist "%BAR_DATA%\games\bar_rl.sdd\LuaRules\Gadgets\vanguard_weights.lua" del /F /Q "%BAR_DATA%\games\bar_rl.sdd\LuaRules\Gadgets\vanguard_weights.lua"
if exist "%BAR_DATA%\games\bar_rl.sdd\LuaAI.lua" del /F /Q "%BAR_DATA%\games\bar_rl.sdd\LuaAI.lua"
xcopy /E /I /Y "%SDD_SRC%" "%BAR_DATA%\games\bar_rl.sdd" >nul

:: 2. Install Chobby AI menu registration
if not exist "%BAR_DATA%\LuaMenu\configs\gameConfig\byar" mkdir "%BAR_DATA%\LuaMenu\configs\gameConfig\byar"
if exist "%BAR_DATA%\LuaMenu\configs\gameConfig\byar\mainconfig.lua" del /F /Q "%BAR_DATA%\LuaMenu\configs\gameConfig\byar\mainconfig.lua"
copy /Y "%BASE_DIR%aisimplename.lua" "%BAR_DATA%\LuaMenu\configs\gameConfig\byar\aisimplename.lua" >nul

:: 3. Find NullAI stub from installed engines
set "NULL_STUB="
for /d %%E in ("%BAR_DATA%\engine\*") do (
    for /d %%N in ("%%E\AI\Skirmish\NullAI\*") do (
        if exist "%%N\SkirmishAI.dll" set "NULL_STUB=%%N"
    )
)

if "%NULL_STUB%"=="" (
    echo [ERROR] Could not locate NullAI stub inside "%BAR_DATA%\engine"
    pause
    exit /b 1
)

:: 4. Register Vanguard\stable across BAR_DATA\AI\Skirmish and every engine folder
if exist "%BAR_DATA%\AI\Skirmish\Vanguard\0.1" rmdir /S /Q "%BAR_DATA%\AI\Skirmish\Vanguard\0.1"
call :register_ai "%BAR_DATA%\AI\Skirmish\Vanguard\stable"
for /d %%E in ("%BAR_DATA%\engine\*") do (
    if exist "%%E\AI\Skirmish\Vanguard\0.1" rmdir /S /Q "%%E\AI\Skirmish\Vanguard\0.1"
    call :register_ai "%%E\AI\Skirmish\Vanguard\stable"
)

(
echo MsgBox "Vanguard ^(BAR-RL v7^) has been successfully installed!" ^& vbCrLf ^& vbCrLf ^& "Launch Beyond All Reason and select Vanguard ^(BAR-RL v7^) in the Skirmish Add AI menu.", vbInformation + vbSystemModal, "Vanguard AI Installer"
) > "%TEMP%\vanguard_ok.vbs"
wscript //nologo "%TEMP%\vanguard_ok.vbs"
del /F /Q "%TEMP%\vanguard_ok.vbs" >nul 2>&1
exit /b 0


:register_ai
set "TARGET=%~1"
if not exist "%TARGET%" mkdir "%TARGET%"
copy /Y "%NULL_STUB%\SkirmishAI.dll" "%TARGET%\SkirmishAI.dll" >nul
if exist "%NULL_STUB%\AIOptions.lua" copy /Y "%NULL_STUB%\AIOptions.lua" "%TARGET%\AIOptions.lua" >nul
(
echo local infos = {
echo 	{ key = 'shortName', value = 'Vanguard', desc = 'machine conform name.' },
echo 	{ key = 'version', value = 'stable', desc = 'AI version' },
echo 	{ key = 'name', value = 'Vanguard ^(BAR-RL v7^)', desc = 'human readable name.' },
echo 	{ key = 'description', value = 'Human-paced ~150 EAPM Reinforcement Learning Bot ^(Armada and Cortex^).' },
echo 	{ key = 'url', value = 'https://github.com' },
echo 	{ key = 'loadSupported', value = 'no' },
echo 	{ key = 'interfaceShortName', value = 'C' },
echo 	{ key = 'interfaceVersion', value = '0.1' },
echo }
echo return infos
) > "%TARGET%\AIInfo.lua"
exit /b 0
