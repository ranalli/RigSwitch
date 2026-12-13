# RigSwitch (`RigSwitch.ps1`)

<img src="RigSwitch.png" width="96" alt="RigSwitch icon">

A lightweight Windows system tray utility that switches your rig to match the game you're running: game controllers (VIRPIL, Simucube, Heusinkveld, Xbox, PlayStation and more), companion apps (such as **JoyToKey**, **SimHub** or **VoiceAttack**), default audio devices and audio mirroring, microphone hotkeys, keyboard and mouse settings, VR and performance tweaks. It's all one open PowerShell script.

**Full disclosure:** RigSwitch began as a PowerShell script I wrote in 2020. Its job was to disable my joysticks whenever I closed a game, for two reasons: so my PC could go to sleep, and so the joysticks couldn't send phantom inputs to other games. You've probably seen that problem with console ports on PC. A stray joystick input makes the game think you're on a controller instead of mouse and keyboard, and the button prompts switch over. Since then, the script has been greatly expanded with the help of Claude. This tool is designed for me. If you find a use, awesome!

**Current version: 8.8.6**

## Quick Start

Open **PowerShell** (no need for administrator), paste this and press **Enter**. It downloads RigSwitch to `%LOCALAPPDATA%\RigSwitch`, then starts it:

```powershell
$dir = Join-Path $env:LOCALAPPDATA 'RigSwitch'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$ps1 = Join-Path $dir 'RigSwitch.ps1'
Invoke-WebRequest 'https://raw.githubusercontent.com/ranalli/RigSwitch/refs/heads/main/RigSwitch.ps1' -OutFile $ps1 -UseBasicParsing
Unblock-File $ps1
Start-Process powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1`""
```

Accept the UAC prompt; RigSwitch needs administrator rights to switch devices.

### Updating

Paste **the same command** into PowerShell. It downloads the latest `RigSwitch.ps1` over the installed copy and starts it. The running RigSwitch closes by itself and the new one takes over, keeping your profiles, layouts and settings.

- **Finding out about new versions:** **Check for updates...** (in **Settings** and on the Dashboard) and the optional check at startup tell you when a newer version is out. They only read the version number from GitHub; RigSwitch never downloads or installs anything itself.
- **Updating from 8.8.5 or earlier:** those versions can't hand over automatically. Exit the running copy first (tray icon > **Exit**), then paste the command.
- **Best time to update:** when no game is running, because the handover briefly puts your devices back to their idle state.
- **Checking the download (optional):** `Get-FileHash "$env:LOCALAPPDATA\RigSwitch\RigSwitch.ps1" -Algorithm SHA256` should match the hash listed for the release.

### First run

The first time the app starts, it:

1. Saves a copy of itself to `%LOCALAPPDATA%\RigSwitch\RigSwitch.ps1`. If the copy can't be saved, setup is tried again on the next launch.
2. Creates a **RigSwitch** shortcut on your Desktop. The shortcut starts the local copy. Expect a UAC prompt when you open it, because the app needs Administrator rights.
3. Shows a **Welcome** window with these options, then a **Continue** button:

   | Option | Default |
   |---|---|
   | **Launch at Startup** | On |
   | **Check for new versions at startup (notify only)** | On |

   You can change both later in **Settings**.
4. Offers to create your first profile if none exist.

Users upgrading from v5 will see the first-run steps once.

If you later launch a same-or-newer version from somewhere else (for example `Downloads`), the installed copy in `%LOCALAPPDATA%\RigSwitch` is refreshed automatically.

## Safety and transparency

RigSwitch is a single, readable PowerShell script with no installer, no bundled executables and no telemetry. Everything it does is in `RigSwitch.ps1`, so you can read it before running it.

**What it needs and why:**
- **Administrator rights:** to enable and disable devices, change power settings and register its own startup task.
- **Device control:** it only enables or disables the controllers (and, if you ask, their extra interfaces) that you tick in a profile. Keyboards and mice are protected and can't be added to a profile.
- **Keyboard and mouse hooks:** the mic hotkeys and the optional "Block the Windows keys" option watch key presses system-wide. They only check for the keys you configured, and they never record or send anything. Security tools sometimes flag scripts that use hooks for this reason.
- **Compiled helpers:** parts that PowerShell can't do on its own (audio, controller input, displays, dark mode) are written in C# *inside the script* and compiled on your PC by Windows' own compiler. The compiled copies are cached in `%LOCALAPPDATA%\RigSwitch\cache` and checked against a SHA-256 hash before every load. Turn the cache off in **Settings** to compile in memory each time.
- **System changes:** tweaks, power plans, USB and device power settings, display layouts and keyboard/mouse settings only change when you apply them. Original values are backed up first, and **Revert** (or the end of a profile) puts them back.
- **Network:** RigSwitch only reads one small file, `version.json`, from this repository, to tell you when a newer version is out. It never downloads or runs code. You install and update it yourself with the command in [Quick Start](#quick-start), and you can turn the startup check off in **Settings**.

**Checking it yourself:**
- **Read the source:** it's all plain text in `RigSwitch.ps1`.
- **Compare the hash:** each release lists the script's SHA-256 hash. Check your copy with `Get-FileHash .\RigSwitch.ps1 -Algorithm SHA256`.
- **Scan it:** upload `RigSwitch.ps1` to [VirusTotal](https://www.virustotal.com) or scan it with your own antivirus. Some engines may flag PowerShell that runs as administrator, compiles code or uses keyboard hooks, even when it's harmless.

**VirusTotal:** this version has no self-updater, which two engines flagged in earlier versions. Scan results for this file will be listed here.

## Features

![RigSwitch dashboard in dark mode](screenshots/dashboard.png)

- **Joystick IDs (new in 6.3):** Checks each of Windows' 16 game controller IDs and shows which ones games can actually use. It finds broken, leftover and duplicate IDs and connected controllers with no ID. One click fixes them. You can also move or swap IDs, rebuild the whole list, reset Windows' cached controller data, and remove ghost devices. Every change is backed up first.
- **Dashboard (new in 6.2):** The manager opens on a status overview: active profile, controllers, mic hotkeys, power plan and tweaks, audio, per-profile usage stats, recent activity, and quick actions.
- **Manager window (new in 6.1):** One window to create and manage everything, with tabs for Profiles, Devices, Audio, Mic Hotkeys, Tweaks, and Log. Device scans run in the background with progress bars, so the window stays responsive.
- **Controller order (new in 6.1):** A profile can re-enable its controllers one at a time in an order you choose when it activates. Games and `joy.cpl` generally number controllers in the order they appear, so this keeps your stick, throttle, and pedals in the same slots.
- **Per-profile performance options (new in 6.1):** While a profile is active: switch power plan, turn off USB selective suspend, turn off mouse acceleration, flush DNS, raise the game's process priority, and close background apps (restarting them afterwards). Everything is put back when the profile ends.
- **System-wide tweaks (new in 6.1):** Well-known gaming and network tweaks with one-click apply and revert. Original values are backed up first.
- **Controller test (new in 6.1.4):** See every axis, button and hat switch live, check which buttons have been tested, spot jittery axes, and watch an input event log. It works while a game has focus, and Xbox-style controllers get a rumble test.
- **Profile tools (new in 6.1):** Duplicate, rename, reorder (priority), import/export, and notifications when the active profile changes.

- **Automated profile management:** Polls running processes every 3 seconds. When a profile's trigger executable (`.exe`) is running, the script enables that profile's HID game controllers, disables the other managed controllers, and launches its secondary apps. When the trigger closes, the profile is deactivated and its secondary apps are closed.
- **Audio device switching:** Each profile can set the Windows default **output** (playback) and **input** (recording) device. A **main default** output/input is restored whenever no trigger executable is running and no profile is active.
- **Mic hotkeys (new in v6):** Control any number of audio inputs (microphones, line-in, etc.) with system-wide hotkeys in one of three modes: **Push-to-Talk**, **Push-to-Mute**, or **Toggle**. Supports unlimited hotkeys, modifier combinations, mouse buttons, and a 0–1000 ms release delay. Can be set globally and overridden per profile.
- **First-run setup (new in v6):** On first launch, saves a copy of the script to `%LOCALAPPDATA%\RigSwitch`, creates a Desktop shortcut, and shows a Welcome window for startup and update options.
- **Updates:** tells you when a newer version is out (on demand or at startup); you update with one pasted command. See [Updating](#updating).
- **Settings and logging (new in v6):** A Settings window for startup and the log level (**Disabled**, **Info**, or **Debug**).
- **Interactive setup and device picker:** A guided wizard and tray menu let you create and manage profiles, pick controllers by their USB/bus-reported product names (with `[Enabled]`/`[Disabled]` status), and toggle profiles manually on demand.
- **Auto-elevation and stealth:** Requests Administrator privileges automatically (required for PnP device control and the scheduled task) and hides the PowerShell console.
- **Persistent startup:** Registers an elevated Scheduled Task (`RigSwitch`) that starts the app at logon without a UAC prompt.
- **Safety:** Enforces single-instance execution. On exit it returns to the idle state and unmutes any inputs it was controlling (see [How It Works](#how-it-works)).

## What's new

### Displays (8.8)

![Displays page: monitors and saved layouts](screenshots/displays.png)

A new **Displays** page (under **Set up**) and a **Displays** page in each profile.

- **Monitors:** every connected monitor, with its connection, on/off state, primary, resolution, refresh rate and position.
- **Turn on / Turn off:** a monitor that's turned off is removed from the desktop, and most monitors then go to standby.
- **Make primary.**
- **Set resolution / refresh:** pick from the modes the monitor supports.
- **Safety net:** every manual change asks **Keep / Revert** and goes back by itself if you don't answer, in case you can't see the screen. The time is 15 seconds by default. Raise it with **Undo a change after (s)** on the Displays page (5 seconds to 10 minutes), or under tray > **Displays** > **Undo a change after**, if you need time to walk to another desk or rig. Profile switches never ask.
- **Saved layouts:** arrange the monitors the way you want, then click **Save current layout as...** (for example "Desk" with two monitors on, or "Racing rig" with the three rig monitors on). A layout records which monitors are on, the primary, positions, resolution and refresh rate.
- **Default layout:** **When no profile is active, use:** picks the layout RigSwitch goes back to whenever no profile is running.
- **Tray menu:** right-click the tray icon > **Displays** for the same actions without opening the window: switch layouts, turn monitors on or off, change the primary monitor and pick the default layout.
- **Per profile:** on a profile's **Displays** page, choose a layout, **Use the default layout**, or **Don't change displays**. When the profile turns on, the monitors switch to its layout; when it ends, the default layout returns. Nothing happens if the monitors are already set up that way.

### Keyboard & mouse, and VR (8.7)

Two new pages in the sidebar under **Set up**.

**Keyboard & Mouse**
- **Windows settings, applied with Apply:** pointer speed (1-20), mouse acceleration (Enhance pointer precision), scroll lines (or one screen at a time), key repeat delay and rate, and the Sticky/Filter/Toggle Keys shortcut pop-ups.
- **Keyboard and mouse software:** Wootility, Logitech G HUB, Razer Synapse, SteelSeries GG and Corsair iCUE, each shown as running, installed or not found. Select one and click **Open selected**, or double-click it. The keyboards and mice themselves are listed on the Devices tab (tick **Show all USB HID devices**).
- **Vendor profiles:** Wooting and Logitech keep per-game profiles in their own software and on the device; RigSwitch doesn't change those. To have the software open with a game, add it as a companion app.

**Per-profile keyboard and mouse settings:** each profile's page is now called **Performance & input** and has a **Keyboard and mouse** section. While the profile is active it can set:
- **Pointer speed, scroll lines, key repeat delay and rate**
- **Block the Windows keys** (left and right Win; Win+L still works)
- **Turn off the Sticky/Filter/Toggle Keys shortcuts**

Everything is put back when the profile ends, or at the next start after a crash.

**VR**
- **Status:** whether SteamVR is installed (found in any Steam library) and running, and whether the headset, controller dongles and headset speakers and mic are detected. A list of the Valve devices Windows sees is shown too.
- **Start SteamVR** and **Restart SteamVR:** restart closes every SteamVR process first. It's the usual fix when tracking or the headset gets stuck.
- **Create a VR profile:** a profile that turns on while SteamVR runs, switches to the headset's speakers and mic, and keeps USB ports awake.
- **Stability tweaks:** **Keep VR headset USB devices powered** (also on the Tweaks tab, category VR) and **USB selective suspend off**. Both are reversible.
- **Controller battery, tracking and base stations** stay in SteamVR itself.

### Xbox pads, Bluetooth pairings and Steam Input on the Joystick IDs page (8.6)

- **XInput:** Xbox-style controllers are read by most games through XInput, not DirectInput. When DirectInput can't see one but an XInput controller is connected, the row shows **OK - games see it through XInput (slot N)** instead of a red error. It's only flagged as not seen when no XInput controller is connected at all.
- **Idle Bluetooth pairings:** when a controller is plugged in by USB, its Bluetooth pairing (a different PID, e.g. Elite Series 2 0B22 vs 0B00 on USB) shows as **Bluetooth pairing - idle while connected by USB** and isn't counted as a problem.
- **Steam Input:** the Joystick IDs summary (when console-style pads are connected) and the Controller Test header show a Steam Input status line:
  - whether Steam is running;
  - whether Steam's **virtual pad** exists right now. Steam creates it while Steam Input is feeding a game, and that game then sees the virtual pad instead of the real one;
  - which controller types have Steam Input turned on in Steam's settings.

  This can't prove that Steam is using one particular pad, because Steam doesn't hide the real controller from Windows, but the virtual pad is the clearest sign.
- **Steam's virtual pad (28DE:11FF):** listed as such and never offered in profile controller lists. Disabling it would break Steam Input.

### Hiding devices from profile lists (8.5.1)

Some entries are never worth picking for a profile, for example Bluetooth plumbing such as "Bluetooth LE Device" or "Bluetooth LE Service". You can hide them:
- **Devices tab:** select one or more devices and click **Hide from profiles** (or right-click > **Hide from profile lists**). Hidden devices stay on the Devices tab, greyed out and marked *hidden* in the Type column. Select them and click **Unhide** to bring them back.
- **Profile Controllers page:** right-click an unticked device > **Hide from profile lists**. Right-click > **Unhide all hidden devices (N)** brings every hidden device back.
- **What hiding does:** a hidden device no longer appears in any profile's controller list or controller picker. A device that a profile already uses stays visible in that profile, so you can untick it first.
- **Copy instance ID:** this button moved to the Devices tab's right-click menu to make room.

### Console and Bluetooth controllers (8.5)

**Detection (Devices tab and profile controller lists):**
- **Bluetooth:** Xbox, PlayStation (DualShock 4, DualSense, DualSense Edge), Switch Pro, 8BitDo and other controllers connected over Bluetooth are recognised. Their VID/PID is now read from Bluetooth device IDs, so naming, extra interfaces, Joystick IDs and ghost clean-up work for them.
- **Wired and Xbox Wireless Adapter:** Xbox controllers on Microsoft's own drivers (XInput, not HID) are listed as game controllers. A profile can switch them on and off like any other controller.
- **Names:** common controllers get their model name instead of "Wireless Controller" or "HID-compliant game controller".
- **Connection:** the **Type** column shows how each controller is connected: USB, Bluetooth, Bluetooth LE, or USB/Wireless (XInput).

**Controller Test:**
- **Names:** PlayStation and Switch Pro buttons are labelled the console way (Cross, Circle, Square, Triangle, L1/R1, L2/R2, Create/Share, Options, PS, Touchpad, Mute; B/A/Y/X, ZL/ZR, Plus/Minus, Home, Capture).
- **Connection and battery:** the device line shows the connection type, and for Xbox (XInput) controllers whether they're wired or the battery level.
- **Xbox over Bluetooth:** these pads appear twice, once through XInput and once as a "(HID view)" entry, so the two can be told apart.

**New tweaks (Tweaks tab, category Controllers):**
- **Xbox button does not open Game Bar:** frees the guide button for games and Steam. Win+G still opens Game Bar.
- **Keep Bluetooth and Xbox wireless adapters powered:** turns off Windows power saving on Bluetooth radios and Xbox Wireless Adapters, a common fix for wireless controllers that drop out or need re-pairing after idle or sleep. Revert restores each adapter's previous setting.

### Extra interfaces per profile (8.4)

Many controllers expose more than one HID interface under the same VID/PID, such as a dash's lights channel or a stick's vendor channel. The Devices tab lists these as indented **extra interface** rows. By default, a profile only switches the controllers you ticked, so their extra interfaces stay enabled even when the controller is off.

On a profile's **Controllers** page, tick **Include their extra interfaces** (off by default) and click **Save controllers**:
- **What it does:** each ticked controller's extra interfaces are turned off whenever the profile isn't active and on when it is. The note beside the option shows how many extra devices that covers.
- **Devices tab:** the **Used by profiles** column shows those interfaces as *Profile (extra)*.
- **Turning it off again:** the interfaces are switched back on and left to Windows.

Interfaces are matched by VID/PID, the same way the Devices tab groups them. Two identical devices with the same VID/PID would share their extra interfaces.

If a controller disappears from games when its extra interface is switched on (the Apex dash problem), keep **Settings > Fix joysticks hidden by a second interface on activation** ticked. It re-registers the joystick after the profile turns on.

### Taskbar icon (8.3.2)

RigSwitch now has its own taskbar identity, so its window shows the RigSwitch icon and name instead of PowerShell's, and isn't grouped with other PowerShell windows. Right-click the taskbar button and choose **Pin to taskbar** to get a RigSwitch button that starts the installed copy.

### Dark mode (8.2)

- **Turning it on:** click the moon/sun button in the header to switch between light and dark. In **Settings > Theme** you can also choose **Match Windows**, which follows your Windows app colour setting at startup. The default is Light.
- **When it applies:** switching redraws the manager window straight away, on the same page and at the same size and position.
- **What turns dark:** the title bar, header, sidebar, pages, lists (including column headers), text boxes, dropdowns, scrollbars, the Controller Test view and every RigSwitch dialog.
- **What stays light:** standard Windows message boxes, tooltips and the tray menu.
- **Profile editor:** its page row (Controllers, Triggers & Apps, Audio & Mic, Performance) is now a segmented bar that matches either theme.

### New look in 8.1

The manager window has been redesigned around the RigSwitch icon colours (kelly green into black since 8.3):
- **Header:** a kelly-green-to-black gradient with the app icon, and rounded status badges (active profile, mic state).
- **Sidebar:** a left sidebar replaces the row of tabs. Pages are grouped into **Overview**, **Set up**, **Troubleshoot** and **System**, each with an icon, and hovering an item explains the page.
- **Buttons:** flat buttons; main actions are green, the rest white with a light border.
- **Pages:** white pages with thin borders, also in every dialog.

Nothing moved inside the pages, so every button and setting is where it was before.

## Usage

### Manager window

![Profile editor: controllers ticked for the Space profile](screenshots/profiles.png)

Double-click the tray icon, or right-click it and choose **Open RigSwitch...**. Closing the window keeps the app running in the tray.

The header shows the active profile and the mic state, with **Pause poller** and **Settings** buttons. The status bar at the bottom shows what the app is doing, with a progress bar during slow tasks.

| Tab | What it's for |
|---|---|
| **Dashboard** | Everything at a glance, plus quick actions. See [Dashboard](#dashboard). |
| **Profiles** | Create, duplicate, rename, delete, reorder, import and export profiles, or activate one manually. The profile nearest the top wins when several trigger programs run. Each profile has four pages, described below. |
| **Devices** | All connected game controllers (optionally every USB HID device) with status, VID/PID, and which profiles use them. Enable or disable devices, copy instance IDs, open Game Controllers (`joy.cpl`) or Device Manager, or click **Test input** to open the selected device in the Controller Test tab. |
| **Controller Test** | Live diagnostics for one controller at a time. See [Controller test](#controller-test). |
| **Joystick IDs** | Windows' controller ID list, with problem detection, fixes and reset tools. See [Joystick IDs](#joystick-ids). |
| **USB Ports** | The USB tree: every USB controller, hub and port, with game controllers highlighted, plus a summary of where each game controller is plugged in. See [USB ports](#usb-ports). |
| **Audio** | The main default output and input, plus every connected audio device and where it is used. |
| **Mic Hotkeys** | A large LIVE / MUTED / OFF indicator, the global mic hotkey settings, a suspend switch, and each profile's mic hotkey mode. |
| **Tweaks** | System-wide gaming and network tweaks. See [Tweaks](#tweaks). |
| **Log** | The last 500 lines of the log, refreshed automatically, with the log level and a Clear button. |

### Dashboard

The first tab, refreshed every 1.5 seconds while it's open.

| Area | What it shows |
|---|---|
| **Active profile** | The active profile, whether it's manual or automatic (and which program triggered it), how long it has been active, and how many profile switches happened this session. Turns orange while the poller is paused. |
| **Controllers** | How many game controllers are enabled out of those connected, how many the profiles use, and any profile controllers that aren't connected. |
| **Mic hotkeys** | LIVE / MUTED / Off, with the current mode and where the settings come from. |
| **Power and tweaks** | The current power plan, which performance changes the active profile has made, how many system tweaks this app applied, and the last update check result. |
| **Audio** | The output and input Windows should be using right now. |
| **Quick actions** | Activate any profile manually (or release it), pause or resume the poller, rescan devices, open the Controller Test, and check for updates. |
| **Profiles table** | Each profile's status (Active, Active (manual), Trigger running, or Idle), controllers connected, which trigger programs are running, how many times it has been activated, total time active, and when it was last active. Double-click a row to open that profile. |
| **Recent activity** | The latest Info-level log entries, newest first. |

Activation counts and time active are saved in `profiles_config.json`, so they add up across sessions. They follow a profile when you rename it.

#### Profile pages

| Page | What it does |
|---|---|
| **Controllers** | Tick the controllers the profile uses and put them in order with **Up** / **Down**. Optionally re-enable them one by one in that order whenever the profile activates, with an adjustable delay. **Apply order now** runs it straight away for the active profile. |
| **Triggers & Apps** | **Trigger programs** turn the profile on. **Companion apps** start with it and close after. **Close while active** closes background apps when it starts, and can restart them when it ends. Add programs by file or by picking from what is running now. |
| **Audio & Mic** | Default output and input while the profile is active, and its mic hotkeys. |
| **Performance** | Power plan, USB selective suspend off, mouse acceleration off, DNS flush, and the trigger programs' priority. |

### Tray menu

Right-click the tray icon to access:

| Menu item | What it does |
|---|---|
| **Open RigSwitch...** | Opens the manager window (also double-click the icon). |
| **Displays** | Apply a saved display layout (the current one is ticked), turn single monitors on or off, choose the primary monitor, pick the layout used when no profile is active, save the current layout, or open the display settings. Each change asks **Keep / Revert** and goes back by itself after the undo time, which **Undo a change after** sets (15 s by default). |
| **Enable '*Profile*' Profile (Manual)** | Forces a profile on, overriding automatic detection. Click again to return to automatic mode. |
| **+ Create New Profile...** | Wizard: controllers, trigger executables, secondary apps, optional audio devices, and optional profile-specific mic hotkeys. |
| **Manage Profiles** | Per profile: select controllers, set audio devices, set mic hotkeys, add/remove trigger executables, add/remove secondary apps, or delete the profile. |
| **Main Default Audio Devices...** | Sets the output/input Windows returns to when no profile is active. |
| **Mic Hotkeys** | Shows the current status, opens **Global Mic Hotkey Settings...**, and has **Suspend Mic Hotkeys**, which unmutes all controlled inputs until you turn it off. |
| **Pause Poller** | Temporarily stops automatic switching. |
| **Settings...** | Profile change notifications, Launch at Startup, **Check for updates...**, installed version, log level, and **Open config and logs folder**. See [Settings](#settings). |
| **Exit** | Returns to the idle state and closes the app. |

The tray tooltip shows the active profile and, while mic hotkeys are on, whether the mic is **LIVE** or **MUTED**.

### Audio devices

- Choose a playback device, a recording device, or both. Devices left on **(Use main default)** (per profile) or **(Don't change)** (main default) are not switched for that direction.
- A profile that does not set a device uses the main default for that direction, if one is set.
- If a chosen device is not currently connected, the script falls back to the main default and logs it.
- Audio is switched when a profile activates or deactivates, when toggled manually, on exit, and once at launch if nothing is running. It does not continuously override changes you make while idle.
- By default both the *Default Device* and *Default Communications Device* roles are set. To leave the Communications role alone, set `$script:AudioSetCommunicationsDevice = $false` near the top of the script.
- Audio switching uses Windows' undocumented `IPolicyConfig` interface (the same one the Sound control panel uses). It is long-standing and works on Windows 10 and 11, but Microsoft could change it.


If Windows gives a USB audio device a new ID (it shows up as "2- USB Audio Device" after a port change or reinstall), the app finds it again by name, uses it, and updates the saved setting. This applies to profile audio, the main defaults, and the microphones that mic hotkeys control. A device that's genuinely unplugged is skipped, and the next choice is used: the profile's setting first, then the main default.
### Audio mirroring

![Audio tab: main default devices, mirror output and format matching](screenshots/audio.png)

Plays whatever your default output plays on other output devices at the same time, for example headphones, a digital-output speaker and a capture device.

- **Main list (Audio tab):** tick the devices to mirror to, optionally set an **extra delay** per device to line it up with the others, choose a **mirror buffer** (15 ms suits most PCs), then click **Save mirroring**.
- **Per profile (Audio & Mic page):** choose **Use the main mirror list**, **No mirroring**, or **Mirror to the devices ticked below**, then click **Save audio**.
- **The default output itself** is never mirrored into itself. When a profile changes the default output, the mirror follows it.
- **Status column:** shows each mirror's measured delay and any dropouts.
- **Recovery:** if a device is unplugged or the default output changes, mirroring restarts on its own within a few seconds. A mirror device you saved still works if Windows gives it a new ID (for example "2- USB Audio Device").

**Sleep and the display.** Mirroring never stops your monitor from turning off, because the display timeout only looks at your input. Open audio streams do stop the PC from *sleeping*, though, so **Pause mirroring after N seconds of silence while the PC is idle** is on by default (30 s). It works like this:
- Once there has been no sound **and** no keyboard, mouse or controller input for that long, every mirror stream is closed. While you're using the PC, mirroring stays on even if nothing is playing. The Status column shows *Paused (silent) - PC can sleep*.
- While paused, the app only reads the default output's level meter, the same thing the volume mixer bars show. That opens no stream and doesn't keep the PC awake.
- When sound starts, mirroring reopens within about 0.1 s. Only that first moment is missing on the mirror devices; your main output is never affected.

Untick the option if you'd rather mirroring never pauses. To confirm the PC can sleep, run `powercfg /requests` while mirroring is paused: you should see no audio entry from this app.

**How it works:** the app uses Windows' own audio engine (WASAPI). It records the default output (loopback) and plays it into each mirror device on a high-priority "Pro Audio" thread. It needs no driver and no virtual cable, and it's all C# embedded in the script.
- **Delay:** the main output gets no added delay. Wired mirror devices typically run about 15–30 ms behind, depending on the buffer. Bluetooth devices add their own delay on top.
- **Clock drift:** each device runs on its own clock, so the app keeps drift in check by occasionally dropping or holding a few milliseconds.

**Match output formats** and **Match input formats** are separate buttons, and outputs are only ever compared with other outputs and inputs with other inputs. Each button first checks which sample rates every device in its group supports natively. It then picks the rate they all share, preferring 48 kHz, then 44.1 kHz, then higher rates. Each device is set to that rate at the best bit depth it supports (24-bit, else 16-bit). If no rate is shared by every device, the most widely supported one is used and the rest are left alone. You see the full plan (current format and what will change) before anything changes.

Matching **outputs** matters for mirroring: when they all share a rate, the copy needs no resampling, which keeps delay and CPU use down and avoids crackles. Matching **inputs** helps when several microphones or capture devices are recorded together. Current formats are saved first. **Undo format changes** asks whether to restore outputs, inputs or both.

### Mic hotkeys

Pick the inputs to control, one or more hotkeys, and a hotkey mode:

| Mode | Default state | While a hotkey is held |
|---|---|---|
| **Push-to-Talk** | Muted | Live |
| **Push-to-Mute** | Live | Muted |
| **Toggle** | Starts muted | Each press switches between muted and live |

- **Hotkeys:** Add as many as you like; any one of them works. Click **Add Hotkey...** and press the key:
  - Hold **Ctrl / Shift / Alt / Win** and press another key for a combination.
  - Press and release a modifier on its own to use just that key (for example **Left Ctrl**).
  - **Middle** and **side mouse buttons (4 / 5)** work too.
- **Extra modifiers are allowed:** A hotkey of `V` still works while you hold Shift to sprint. A hotkey of `Ctrl + V` requires Ctrl.
- **Release delay (0–1000 ms):** In Push-to-Talk and Push-to-Mute, the held state lasts this long after you release the hotkey, so the end of a sentence isn't cut off. It does not apply to Toggle.
- **Hotkeys are not blocked:** The key still reaches your game or app.
- **Keys from other programs count:** A joystick button mapped to a key with JoyToKey can act as a mic hotkey.
- **Global vs. per profile:** The global settings apply when no profile is active. Each profile can **use the global settings**, use its own **custom** settings (inputs, hotkeys, mode, and delay), or turn mic hotkeys **off** while that profile is active.
- **Mute is applied to the Windows input device itself,** so every app (Discord, the game, etc.) sees the same state. The state is re-applied every 2 seconds, which covers re-plugged microphones but also means manual mute changes to a controlled input don't last while mic hotkeys are on.
- **Inputs are unmuted** when mic hotkeys are turned off or suspended, when an input is removed from the list, and when the app exits. If the app is force-closed while an input is muted, the next launch unmutes it before applying your settings.

### Settings

| Setting | What it does |
|---|---|
| **Launch at Startup** | Enables or disables the elevated logon Scheduled Task. |
| **Check for new versions at startup (notify only)** | Reads the latest version number from GitHub 15 seconds after launch and tells you if there's a newer one. |
| **Check for updates...** | Checks now. If there's a newer version, it offers to open the update instructions. The installed version is shown next to it. |
| **Show a notification when the active profile changes** | A tray notification each time a profile turns on or off. On by default. |
| **Logging** | **Disabled**: no log is written. **Info**: what the app does (profiles, devices, audio, mic hotkeys). **Debug**: Info plus detailed diagnostics. |
| **Open config and logs folder** | Opens `%LOCALAPPDATA%\RigSwitch` with `profiles_config.json` selected. |

### Performance and the helper cache

The app is built to stay light while you play:
- **Event-driven polling:** Windows reports when any program starts or stops, and the profile check only runs then, plus a safety check every 15 seconds. You can turn that safety check off in Settings (**Extra profile check every 15 s while process events are active**). Then the app works only when a program starts or stops. If Windows' process-trace events can't be used, it falls back to WMI's own 2-second process check, and only if that also fails does it go back to checking every 3 seconds. The status bar shows which mode is active, and the log records why events weren't available. Each check takes one snapshot of the running programs.
- **Memory trim:** closing the manager window to the tray hands unused memory back to Windows.
- **Compiled-helper cache:** the C# helpers embedded in the script (audio, audio mirroring, mic hotkeys, controller reading, USB tree, process events, DirectInput checks) are compiled once and reused from `%LOCALAPPDATA%\RigSwitch\cache`. Before, they were compiled on every launch, which took several seconds.
  - Each cached DLL is named after a SHA-256 hash of its C# source, so editing or updating the script rebuilds it.
  - The DLL's own SHA-256 is stored beside it and checked before every load. A file that doesn't match is deleted and rebuilt from the script.
  - The C# source stays in the `.ps1`, so everything the app runs can still be inspected there.
  - If your security software objects to DLLs in AppData, untick **Cache compiled helpers for faster startup** in Settings. The app then compiles in memory on every start, as before, and deletes the cache.

### Updates

RigSwitch tells you about new versions but never installs them itself. See [Updating](#updating) for the one-command update.

### Controller test

**Enable all controllers** switches on every game controller, including ones your profiles keep disabled, and pauses the poller so nothing switches them off again. Click **Restore profile state** to put everything back. Exiting the app also puts things back.

Pick a controller from the list on the **Controller Test** tab (or select one on the **Devices** tab and click **Test input**). The view shows:

| Area | What it shows |
|---|---|
| **Header** | Name, VID/PID (or XInput slot), how many reports per second the device sends, and how many axes, buttons and hats it has. |
| **Stick plots** | X/Y, plus Rx/Ry (or Z/Rz) as a moving dot with a short trail, to check centring and circularity. |
| **Axis bars** | Every axis, including sliders, dials, throttle, rudder, brake and clutch. Each shows the raw value and percent, the range reached so far (shaded), and **jitter**: how much it moved in the last 0.6 s. Leave the control untouched; jitter should be at or near 0. A larger number points to a worn or noisy pot or sensor. |
| **Hats** | Each hat switch as a compass, with its angle. |
| **Button grid** | Every button the device reports, with no 32-button limit. Solid green means held now, pale green means pressed at least once, and a counter shows how many you've tested. |
| **Input events** | A timestamped list of button presses, releases, hat moves and connects/disconnects. Optionally it also lists keyboard and mouse keys, which helps when testing macro or JoyToKey mappings. **Copy events** puts the list on the clipboard. |

- If the profile picked for **Display all joystick axes enabled for this profile** isn't active, its controllers are disabled and can't be read. An **Activate '*profile*'** button appears next to the picker. It switches the profile on manually, so its controllers are enabled and appear in the view as Windows brings them up. While it's on manually, the button changes to **Release '*profile*'**.
- **Display all joystick axes enabled for this profile** shows every controller the chosen profile uses in one scrolling view, in the profile's controller order. Each controller gets compact axis bars (two columns on wide windows), its hats and its button grid. The event list then shows only input from those controllers. Pick **(Active profile)** to follow whichever profile is active, or pick a specific profile. Controllers that aren't sending input (unplugged or disabled) are listed at the top.
- **Reset min/max** clears the range reached, the jitter readings and the tested buttons (for every shown controller in the all-controllers view).
- **Rumble test** runs both motors for 0.8 s on Xbox-style (XInput) controllers.
- The test reads input directly from Windows, so it keeps working while a game has focus.
- The reader starts automatically the first time you open the tab and keeps running while you switch tabs (so controllers aren't detected again each time). **Stop reader** turns it off and it stays off, even when you come back to the tab, until you click **Start reader**. It also stops when you close the manager window.
- Controllers that the active profile has disabled won't appear. Activate a profile that uses them, or enable them on the Devices tab.
- Keyboard and mouse keys are only collected while that option is ticked and the tab is open, and they're never saved.

### Tooltips

Hover over any tab, button, checkbox, list or drop-down, in the manager window or in Settings, to see what it does.

### Extra interfaces of game controllers

![Devices tab: game controllers, their extra interfaces and the profiles that use them](screenshots/devices.png)

Some controllers expose more than one HID interface under the same VID/PID: for example, an Apex dash has a joystick interface plus a vendor-defined interface for its lights and display. The Devices tab always lists these extra interfaces, indented under the controller's name, with Type **Extra interface**. You don't need **Show all USB HID devices** to see them, and they can be enabled or disabled like any other device. They don't appear in a profile's controller list unless that list's own **Show all USB HID devices** box is ticked.

### What keeps the PC awake

On the **Devices** tab, click **What keeps the PC awake? (10 s)** and leave the keyboard, mouse and controllers alone for 10 seconds. The **Keeps PC awake** column then shows, for each device:

- **INPUT: … keeps the PC awake:** a keyboard or mouse sent input during the 10 seconds. This counts as user activity, so the PC won't sleep. A drifting mouse sensor or a stuck key is a common cause.
- **Input: … reports:** a game controller or other HID device sent data, such as a noisy axis. Controller input on its own doesn't stop Windows sleeping.
- **Power request (…):** the device's driver is asking Windows to stay awake, for example a USB audio device while a sound stream is open. This comes from `powercfg /requests`.
- **Can wake the PC from sleep:** the device is allowed to wake the PC. Turn this off in Device Manager (device → Power Management) if it's waking the PC unexpectedly.

The note under the list says when Windows last counted user input. It also lists any keyboard or mouse input sent by **programs**, such as JoyToKey, Steam Input or macro tools, which also keeps the PC awake, and any other stay-awake requests from programs or services.

The check turns on **Show all USB HID devices**, which also lists keyboards and mice. They're shown for information only: the app never disables them and they can't be added to a profile. The controller reader on the Controller Test tab pauses during the check and restarts the next time you open that tab.

### Joystick IDs

![Joystick IDs tab](screenshots/joystick-ids.png)

Windows keeps a list of up to 16 game controller IDs. ID 1 in Game Controllers (`joy.cpl`) is the first entry, and DirectInput games and older joystick APIs use the same list. If a controller's ID entry goes bad, games and `joy.cpl` stop seeing the controller. Software that reads it directly, such as the maker's configuration tool or this app's Controller Test, still works.

The tab lists Windows' ID table (IDs 1-16) plus every other connected game controller, whichever profile uses it. It tests every ID and labels it:

| Status | Meaning |
|---|---|
| **OK** | Windows can use it. Shows the axes and buttons Windows reports. |
| **BROKEN** | The controller is connected and enabled, but Windows can't use its ID, and games don't see it. |
| **OK - games see it (old joystick API can't use this ID)** | Games and joy.cpl see the controller through DirectInput. Only the legacy winmm joystick API can't open its ID. This is harmless for nearly all games. |
| **NOT SEEN BY GAMES** | A connected, enabled controller that DirectInput can't see. An ID fix won't help here, so use **Diagnose**. |
| **No ID yet** | Games can see it through DirectInput, but `joy.cpl` hasn't given it an ID yet. Opening Game Controllers usually does. |
| **Stale** | The ID belongs to a controller that isn't connected. |
| **Duplicate** | More IDs than connected controllers of that model. |
| **ID CLASH** | The controller has the same saved joystick ID as another connected controller. DirectInput then shows only one of them, so it disappears from games and `joy.cpl` while the other one is connected. **Fix problems** gives it a free ID. |
| **Disabled - but Windows still sees …** | The controller is disabled by a profile, but another interface of the same USB device is still active, so Windows still uses its ID. The row names that interface. |
| **Reserved** | The controller is disabled by a profile, so it can't be tested. It is never changed automatically. Activate the profile that uses it to check it. |

**Repair & reboot (start here)**

This one button runs the steps that fix controllers missing from games and joy.cpl. It works on every *enabled* controller that games can't see, so activate the profile that uses the missing controller first, or use **Enable all controllers** on the Controller Test tab. It then:

1. Closes controller tools such as SimHub, JoyToKey and the VPC software.
2. Removes the controller's leftover device entries from ports it used before.
3. Resets Windows' saved data for that model: the DirectInput record, the OEM settings (including any `OEMData` flags that can hide a device), and its joystick ID slots.
4. Reconnects it. If a second interface of the same device (such as a dash's lights) took the joystick's registration, it re-registers the joystick.
5. Shows which controllers games now see, and asks **Restart Windows now? Yes / No**. Some of this data is only reloaded at startup. Choosing **No** reopens your profile's apps.

Everything is backed up first. Calibration done in joy.cpl for these controllers is reset; calibration in the maker's software isn't.

**Fixing IDs**

Windows keeps joystick IDs in two places: the 16-slot list, and a `Joystick Id` value that DirectInput saves for each controller model (under `DirectInput\VID_xxxx&PID_xxxx\Calibration`). The tab checks both, and whether they agree. Diagnose shows each enabled controller's saved ID next to what the table holds at that ID, and whether games see it. If the table is out of step, **Fix problems** lines it up with the saved IDs. Moving, swapping, rebuilding and fixing update both, and each change is backed up to `.reg` files first.

- **Fix problems:** first closes programs that can hold controllers open, such as JoyToKey, the VPC/Virpil software, Joystick Gremlin, x360ce, DS4Windows, SimHub, and the active profile's companion apps. It then clears broken, stale and duplicate IDs and reconnects affected controllers, including any that games can't see. Afterwards it reopens the active profile's companion apps (for example JoyToKey for a Space profile) and reports whether games can now see each controller. Other closed tools stay closed. Working IDs are left alone, and every step is listed before anything happens.
- **Move / swap:** gives the selected controller another ID, including connected controllers that have no working ID yet. If that ID is taken, the controller holding it gets the old ID (or the first free one). Both DirectInput's saved IDs and the ID table are updated, and the result shows whether games now see each controller.
- **Clear ID:** removes one entry, and reconnects the controller if it's present.
- **Reset all DirectInput data:** deletes your account's whole joystick ID table, DirectInput records and per-model entries (for every controller Windows has ever seen), then reconnects the enabled controllers one at a time so Windows rebuilds everything. Controller tools are closed and your profile's apps reopened, as with Fix problems. joy.cpl calibration is lost; calibration in makers' software is not. Everything is exported to `.reg` files first.
- **Reset cache (this controller):** deletes Windows' cached DirectInput data for that controller model so it's rebuilt. This removes any calibration made in `joy.cpl`, but calibration made in the maker's software isn't affected.

- **Diagnose** (or double-click a row): checks why games can't see a controller. The DirectInput checks run in a separate helper process (`diprobe.ps1` in the app folder), so a faulty driver can't crash the app; a crash there is reported as a finding. It asks DirectInput, the same layer games and `joy.cpl` use, which controllers it can see, then tries to open the controller the way DirectInput does. It also checks HidHide's hide list, HidGuardian, filter drivers on the device and the HID class, running tools that grab or hide controllers, and DirectInput's saved settings for that model. It also lists DirectInput's instance GUIDs and each enabled controller's saved DirectInput records, and flags any GUID saved for two different controllers (DirectInput lists only one controller per GUID; **Fix problems** removes the duplicate so Windows makes a new one). It lists the device's other HID interfaces and flags when DirectInput registered one of those instead of the joystick interface (common on dashes and button boxes with several interfaces). It also reads how the controller describes itself (device type, axes and button count) and flags things DirectInput is known to skip. The report states the likely cause and can be copied.

**Controllers with a second interface (dashes, button boxes)**

Some devices expose a joystick interface and a second, vendor-defined interface (often used for lights or a display) under the same VID/PID. DirectInput keeps one record per model. If it registers the vendor interface, games never see the joystick. Diagnose flags this case.

There are three ways to fix it:
- **Re-register joystick:** right-click the controller in the list. Its other interfaces are switched off for a moment so Windows registers the joystick, then switched back on.
- **Fix problems:** does the same automatically for any controller in this state.
- **Fix joysticks hidden by a second interface on activation:** in Settings, on by default. Whenever a profile activates, its controllers are checked and re-registered if needed, before the profile's apps (such as SimHub) start.

**Reset tools**

- **Reconnect controllers:** switches every enabled controller off and on again, one at a time.
- **Rebuild all IDs:** clears saved IDs held by devices that aren't connected and duplicate entries (the whole DirectInput key is backed up first), then numbers every connected controller 1, 2, 3..., enabled controllers first. It also empties the list, then brings every controller back one by one, about 2 seconds each. Controllers that a profile keeps disabled are briefly switched on so they get an ID too. Your current profile state is then put back.
- **Remove ghost devices:** lists USB and HID devices that Windows remembers but that aren't connected, and removes the ones you tick. Anything you plug in again is set up fresh.
- **Unplug & clean up...:** a guided full reinstall of the selected controller. Unplug it, and the window shows it as unplugged and lists every greyed-out entry Windows remembers for it (HID-compliant game controller, USB Input Device, the named device, and so on). Optionally, it also lists old entries from the same maker under another PID. Click **Clean up** to remove them, optionally clearing its joystick IDs and DirectInput cache too (backed up first). Then plug it back into the same USB port. The window notices when it's set up again, re-applies the active profile, and warns if Windows gave it a new device ID that a profile needs re-ticking for. Connected devices are never removed.
- **Restore backup / Backups:** every change first exports the affected registry keys to `.reg` files in `%LOCALAPPDATA%\RigSwitch\Backups`. Restoring an ID list backup replaces the current list.

**Notes**

- Close games before making changes. Controllers disconnect briefly.
- The list is stored per controller model (VID/PID), so two identical controllers can't be told apart or given specific IDs.
- Moving IDs can change which controller a game calls "joystick 1". Check your bindings afterwards. Games that bind by device GUID, which most modern ones do, aren't affected.
- [Controller order](#controller-order) changes the order devices appear in, but Windows keeps existing IDs for models it already knows. To renumber, use **Move / swap** or **Rebuild all IDs**.
- IDs are stored per Windows account. If the app runs under a different admin account than the one you sign in with, the tab warns you, because changes would go to the wrong account.

### USB ports

![USB Ports tab: where each game controller is plugged in](screenshots/usb-ports.png)

Shows the whole USB tree:
- **USB controllers:** each one, with how many USB devices sit on it.
- **Hubs:** every hub below each controller, with how many devices sit beneath it.
- **Devices:** each one with its port number. Game controllers are highlighted, and disabled ones are marked.

The summary under the tree first lists each USB controller with its device count and game controllers, marking busy ones (12+ devices) and quiet ones (2 or fewer). It then gives each game controller's full path, for example `USB controller 2 > Generic USB Hub (port 4) > VPC Rudder Pedals (port 2)`, and whether it goes through a hub or plugs straight in.

- **Only branches with game controllers** hides everything else.
- **Show interfaces and HID details** adds each device's sub-entries.
- Hover over an entry to see its device ID and location.
- **Copy as text** copies the tree and the summary.

Use it to spot game controllers sharing a busy controller or sitting behind chained hubs. Windows and games can drop controllers in those setups.

### Controller order

Windows can't renumber a device directly. Instead, the app disables the profile's ticked controllers, then enables them one at a time, top to bottom, waiting the set delay between each (750 ms by default). Most games, and the Game Controllers control panel, number controllers in the order they appear, so this sets that order.

- Turn it on per profile on the **Controllers** page, then **Save controllers**.
- Check the result in **Game Controllers...** (`joy.cpl`) or in the game. If a controller still lands in the wrong slot, increase the delay.
- Some games keep their own device list keyed by device ID and ignore order. Those games are unaffected, for better or worse.
- Ordering happens each time the profile activates, so the controllers briefly disconnect and reconnect at that moment.

### Performance options

Set on each profile's **Performance** page and **Triggers & Apps** page. They apply when the profile activates and are put back when it ends:

| Option | Effect |
|---|---|
| **Power plan** | Switches to the chosen plan, then back to the previous one. |
| **USB selective suspend off** | Stops Windows powering down idle USB ports on the active plan, a common cause of controllers dropping out. |
| **Mouse acceleration off** | Turns off *Enhance pointer precision*. |
| **Flush DNS** | Clears the DNS cache when the profile starts. |
| **Trigger program priority** | Sets the game's process priority (Normal, Above normal, or High). |
| **Close while active** | Closes the listed programs, and restarts them afterwards if you choose. |

If the app is closed unexpectedly while a profile is active, these are put back the next time it starts.

### Tweaks

System-wide settings that stay in effect even when the app isn't running. Each checkbox shows whether a tweak is currently on: **tick it to turn it on, untick it to turn it off**. The change happens straight away, the status column updates, and the change is written to the log (with every registry value at the **Debug** log level).

- The app saves the original values the first time you turn a tweak on, and unticking restores them (or Windows' defaults if the tweak was turned on some other way).
- **Undo all tweaks made here** restores everything the app has a backup for.
- **Create restore point** makes a Windows restore point, if System Protection is on.
- If the app is elevated with a different administrator account than the one you're signed in with, the tab warns you: per-user tweaks (Game Mode, Game Bar recording, mouse acceleration) would change that other account.

| Tweak | What it changes | Takes effect |
|---|---|---|
| **Windows Game Mode on** | `AutoGameModeEnabled` / `AllowAutoGameMode` | Immediately |
| **Xbox Game Bar background recording off** | `GameDVR_Enabled` / `AppCaptureEnabled` | After sign-out |
| **Higher multimedia scheduling priority for games** | MMCSS *Games* task: Priority 6, Scheduling and SFIO High | After restart |
| **Network throttling off** | `NetworkThrottlingIndex` = 0xFFFFFFFF, `SystemResponsiveness` = 10 | After restart |
| **Nagle's algorithm off** | `TcpAckFrequency` / `TCPNoDelay` = 1 on connected adapters. Only affects games that use TCP. | After restart |
| **USB selective suspend off** | Current power plan, plugged in and on battery | Immediately |
| **Mouse acceleration off** | *Enhance pointer precision* | Immediately |
| **Add the Ultimate Performance power plan** | Adds Windows' hidden plan so profiles can use it | Immediately |

These are widely used tweaks, but results vary by system, and some (like Nagle) only matter for certain games. Apply them one at a time if you want to measure the difference.

## How It Works

- **Profile priority:** Profiles are checked in list order, and the first one with a running trigger executable wins. A manual override takes precedence over detection.
- **Idle state:** When no profile is active, **all controllers assigned to any profile are disabled**, the main default audio devices (if set) are restored, and the global mic hotkey settings apply. Exiting the app also returns to this state and unmutes controlled inputs.
- **Secondary apps:** Launched when a profile activates (if not already running) and force-closed when it deactivates, unless the next profile also uses them.
- **Detection is by process name**, so any `.exe` with the same file name as a trigger will activate the profile.
- **Mic hotkeys run on their own threads** with a low-level keyboard hook, so hotkeys respond immediately even while the poller is busy. The mouse hook is only installed while a mouse-button hotkey is configured.

## Files

Stored in `%LOCALAPPDATA%\RigSwitch\`:

- **`profiles_config.json`:** Profiles (controller IDs and order, trigger and secondary executables, audio devices, mic hotkey settings, performance options), the main default audio devices, global mic hotkey settings, tweak backups, profile usage stats, and app settings (first-run flag, update preferences, log level, notifications). Configs from v4 and v5 load unchanged; mic hotkeys start turned off and every profile starts on **Use global**.
- **`session.running`:** Exists while the app runs. If it's still there at the next start, the app looks up the crash in the Windows Application event log and writes the details (faulting module and error code) to the log.
- **`diprobe.ps1`:** Helper that runs the DirectInput and joystick ID checks in a separate process, so a driver fault can't take the app down.
- **`service_log.txt`:** Activity log, reset when it exceeds 1 MB. Each line is tagged `[INFO ]` or `[DEBUG]`. Set the level in **Settings**.
- **`Backups\`:** `.reg` exports made before any Joystick IDs change.
- **`RigSwitch.ps1`:** Installed copy, created on first run. The Desktop shortcut and the startup task use this copy. Running a newer downloaded `RigSwitch.ps1` replaces it.
- **`RigSwitch.ico`:** The icon used by the Desktop shortcut, written from the icon built into the script.
- **Custom icon** *(optional)*: put a `RigSwitch.png` or `RigSwitch.ico` next to the script to replace the built-in tray and shortcut icon.

A **RigSwitch** shortcut is also created on your Desktop.

## Requirements

- **OS:** Windows 10 or 11
- **PowerShell:** 5.1 or newer (Windows PowerShell)
- **Permissions:** Administrator rights (the script prompts via UAC)
- **Internet access:** only to install or update with the Quick Start command and, optionally, to check for new versions. The icon is built into the script.

## Publishing a new version

1. Raise `$script:AppVersion` near the top of the script.
2. Commit it to the repository as `RigSwitch.ps1`.
3. Update **`version.json`** in the repository root with the same version (and optionally a short note and the hash). This is what **Check for updates** reads:
   ```json
   { "version": "8.8.6", "notes": "Short description of the changes.", "sha256": "..." }
   ```
4. List the script's SHA-256 hash in the release or commit notes (`Get-FileHash .\RigSwitch.ps1 -Algorithm SHA256`), and scan it on VirusTotal.
5. Optionally commit `RigSwitch.png` (shown at the top of this README) and `RigSwitch.ico`. The app doesn't need them, because the icon is built in.

## Notes

- Disabling controllers, changing default audio devices, and muting inputs affect the whole system. Test with a profile you can easily switch back from before relying on it.
