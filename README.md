# RigSwitch (`RigSwitch.ps1`)

<img src="RigSwitch.png" width="96" alt="RigSwitch icon">

A lightweight Windows system tray utility that switches your rig to match the game you're running: game controllers (VIRPIL, Simucube, Heusinkveld, Xbox, PlayStation and more), companion apps (such as **JoyToKey**, **SimHub** or **VoiceAttack**), default audio devices and audio mirroring, microphone hotkeys, keyboard and mouse settings, VR and performance tweaks. It's all one open PowerShell script.

**Full disclosure:** RigSwitch began as a PowerShell script I wrote in 2020. Its job was to disable my joysticks whenever I closed a game, for two reasons: so my PC could go to sleep, and so the joysticks couldn't send phantom inputs to other games. You've probably seen that problem with console ports on PC. A stray joystick input makes the game think you're on a controller instead of mouse and keyboard, and the button prompts switch over. Since then, the script has been greatly expanded with the help of Claude. This tool is designed for me. If you find a use, awesome!

**Current version: 9.0.1**

## Quick Start

Open **PowerShell** (no need for administrator), paste this single line and press **Enter**. It downloads RigSwitch to `%LOCALAPPDATA%\RigSwitch` and starts it:

```powershell
$d = "$env:LOCALAPPDATA\RigSwitch"; $f = "$d\RigSwitch.ps1"; New-Item -ItemType Directory -Path $d -Force | Out-Null; Invoke-WebRequest 'https://raw.githubusercontent.com/ranalli/RigSwitch/refs/heads/main/RigSwitch.ps1' -OutFile $f -UseBasicParsing; Unblock-File $f; Start-Process powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$f`""
```

Accept the UAC prompt (RigSwitch needs administrator rights to switch devices). On first run it adds a **RigSwitch** Desktop shortcut and asks whether to launch at startup and check for new versions.

**Updating:** when RigSwitch finds a new version (**Check for updates...** or the optional check at startup), choose **Yes** and a PowerShell window opens with this same command already typed: press Enter. Or paste the line above yourself. The running RigSwitch closes and the new version takes over, keeping your profiles and settings. RigSwitch never downloads or runs anything itself. Versions 8.8.5 and earlier can't hand over, so exit them from the tray first.

## How it works

You create **profiles** (for example *Space* and *Racing*) and give each one **trigger programs** (the game's `.exe`). When a trigger starts, its profile turns on; when it closes, RigSwitch goes back to your defaults. A profile can:

- **Switch controllers:** enable the controllers it uses and disable the rest, optionally in a fixed order.
- **Run companion apps:** start apps such as JoyToKey or SimHub with the game, and close apps that get in the way.
- **Set audio:** pick the default speakers and microphone, and mirror sound to extra devices.
- **Set displays:** switch to a saved monitor layout and put your app windows back where they belong.
- **Use mic hotkeys:** push-to-talk, push-to-mute or toggle.
- **Change performance and input:** power plan, USB power saving, process priority, pointer speed, Windows key blocking and more.
- **Tune the game itself:** digital vibrance on the profile's Displays page (NVIDIA, or saturation on a dedicated AMD card); which CPU cores the game may use and lower priority for background apps (Chrome, Edge, Firefox, Discord, Spotify and OneDrive out of the box) on its Performance page. All of it is undone when the profile ends.

Everything a profile changes is put back when it ends.

![Dashboard](screenshots/dashboard.png)

The Dashboard shows what's active, recent activity and quick actions. Everything else is in the sidebar.

## Features

### Profiles

![Profile editor](screenshots/profiles.png)

Each profile has pages for **Controllers**, **Triggers & Apps**, **Audio & Mic**, **Displays** and **Performance & input**. If several triggers run at once, the profile highest in the list wins. You can also activate a profile manually from the Dashboard or the tray.

- **Categories:** group profiles (for example *Racing* and *Flight*). Click a category's arrow to open or close it. Use **New > New category...**, the **Category** box on a profile, or right-click a profile to move it.
- **Shared settings:** a category has the same pages as a profile, except trigger programs. On any page of a profile, tick **Use the category settings** to take that page from the category. Changes to the category then reach every profile using it, including the active one. Untick it to get the profile's own settings back.
- **Displays page:** the monitor layout and digital vibrance for the profile.
- **Performance & input page:** power plan, USB selective suspend, trigger program priority, keyboard and mouse settings, which CPU cores the game may use, and lower priority for background apps.

<table>
<tr>
<td><img src="screenshots/profile-displays.png" alt="A profile's Displays page"></td>
<td><img src="screenshots/profile-performance.png" alt="A profile's Performance & input page"></td>
</tr>
</table>

### Devices and controllers

![Devices](screenshots/devices.png)

- **Detected controllers:** USB and Bluetooth game controllers, including Xbox, PlayStation, Switch and 8BitDo, with their connection type.
- **Extra interfaces:** extra interfaces of a controller (such as a dash's lights channel) are listed under it, and a profile can switch them along with the controller.
- **Hide from profiles:** keep entries you never need out of the profile lists.
- **What keeps the PC awake:** shows which devices send input or block sleep.

### Audio

![Audio](screenshots/audio.png)

- **Defaults:** default output and input for when no profile is active; each profile can set its own.
- **Audio mirroring:** plays your default output on other devices at the same time (for example headphones plus a capture device), with per-device delay. It pauses only when the PC is idle *and* silent, so the PC can still sleep.
- **Match output / input formats:** sets matching sample rates to avoid resampling.

### Mic hotkeys

Push-to-talk, push-to-mute or toggle on any keyboard key, mouse button or combination, with a release delay. There are global settings, and any profile can use its own.

### Displays

![Displays](screenshots/displays.png)

- **Monitor controls:** turn monitors on or off, set the primary monitor, and change the resolution and refresh rate.
- **Layouts:** save layouts (for example *Desk* and *Triples*), pick the one used when no profile is active, and let each profile switch to its own.
- **Window positions:** a layout also remembers which app windows were open, which monitor each was on, where it sat and whether it was maximized. Switching to the layout moves them back. Under **Windows...** you can untick apps to leave alone, capture the windows again, and have RigSwitch open ticked apps that aren't running. Apps are opened as you, not as administrator. Games in exclusive fullscreen pick their own monitor, so leave those unticked.
- **Safety net:** every manual change asks you to keep it and goes back by itself if you don't answer. The wait is adjustable, for walking between rigs.
- **Tray menu:** the same controls are under **Displays** in the tray menu.

### Keyboard, mouse and VR

- **Keyboard & Mouse:**
  - Windows pointer speed, acceleration, scroll lines and key repeat.
  - The Sticky Keys pop-ups.
  - Status of vendor software (Wootility, G HUB and others).
- **VR:**
  - SteamVR and headset status.
  - Start and restart SteamVR.
  - A one-click VR profile.
  - USB power tweaks for the headset.

### Troubleshooting tools

<table><tr>
<td><img src="screenshots/joystick-ids.png" alt="Joystick IDs"></td>
<td><img src="screenshots/usb-ports.png" alt="USB Ports"></td>
</tr></table>

- **Controller Test:**
  - Live axes, buttons and hats.
  - Button names for PlayStation and Switch pads.
  - Battery level for Xbox pads.
  - Steam Input status.
- **Joystick IDs:** finds and fixes controllers that games or `joy.cpl` can't see (ID clashes, stale DirectInput data, multi-interface devices). It includes reset and **Repair & reboot** tools, and backs up before every change.
- **USB Ports:** shows every USB controller and hub and which game controllers hang off each, to spot an overloaded port.
- **Tweaks:** optional system tweaks (Game Mode, mouse acceleration, Xbox button opening Game Bar, Bluetooth power saving and more). Each one can be reverted.

### Look and feel

Light and dark mode (toggle in the header, or **Match Windows** in Settings), tooltips on every control, and its own taskbar icon.

## Tray menu

| Item | What it does |
|---|---|
| **Open RigSwitch...** | Opens the window (or double-click the icon). |
| **Enable '*profile*' Profile (Manual)** | Turns a profile on by hand (or off again), whatever is running. Profiles in a category are in that category's flyout. |
| **+ Create New Profile... / Manage Profiles** | Create a profile, or set a profile's controllers, audio devices and mic hotkeys straight from the tray. Profiles are listed by name, grouped by category; each category also has **Category settings...**. |
| **Displays** | Apply a saved layout, put windows back for the current layout, turn monitors on or off, choose the primary monitor and set the default layout. |
| **Move windows now** | Shown when the current display layout has saved windows: moves them all back into place. |
| **Pause / Settings / Exit** | Pause profile switching, open Settings, or close RigSwitch (your defaults are restored). |

## Safety and transparency

RigSwitch is a single, readable PowerShell script with no installer, no bundled executables and no telemetry.

- **Administrator rights:** needed to switch devices and change power settings. Keyboards and mice can never be disabled by a profile.
- **Keyboard hooks:** mic hotkeys and Windows-key blocking only watch for the keys you set, and never record or send anything.
- **Compiled helpers:** C# written inside the script for audio, controller input, displays and dark mode. Windows compiles them on your PC, and the cached copies are hash-checked before every load.
- **Reversible changes:** system changes only happen when you apply them, and are backed up and reversible.
- **Network:** the only connection reads `version.json` from this repository to tell you about new versions. RigSwitch never downloads or runs code itself.
- **VirusTotal:** [version 8.9.3 scored 0 of 59](https://www.virustotal.com/gui/file/2bee46e924c25a1c5a1e9035852def68fc71f2c120eacc0eb4a59e5963d283eb). Each new version is a different file, so it gets its own scan; the hash of the current one is in `version.json`.
- **Check it yourself:** read the script, compare `Get-FileHash "$env:LOCALAPPDATA\RigSwitch\RigSwitch.ps1" -Algorithm SHA256` with the hash in `version.json`, or scan the file yourself.

## Files and requirements

- **Requirements:** Windows 10 or 11 and Windows PowerShell 5.1 (built in).
- **Where things are stored:** everything lives in `%LOCALAPPDATA%\RigSwitch`:
  - `RigSwitch.ps1`, the installed copy;
  - `profiles_config.json`, with profiles, layouts and settings;
  - the log, and backups of anything RigSwitch changed;
  - `cache\`, with the compiled helpers.
- **Uninstall:**
  1. Turn off **Launch at Startup** in Settings.
  2. Exit from the tray.
  3. Delete that folder and the Desktop shortcut.

## Publishing a new version

1. Raise `$script:AppVersion` near the top of `RigSwitch.ps1` and commit it.
2. Update `version.json` in the repository root with the same version, a short note and the script's SHA-256 hash. **Check for updates** reads this file.
3. Scan the new file on VirusTotal and add the link above.
