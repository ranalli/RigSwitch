#Requires -Version 5.1
<#
  RigSwitch.ps1
  Dynamic System Tray application for managing custom hardware & game controller profiles.
  - Manager window (tray double-click or 'Open RigSwitch...'): Profiles, Devices, Audio, Mic Hotkeys, Tweaks and Log
    tabs. Slow scans run in the background with progress bars.
  - Controller order: a profile can re-enable its controllers one by one in a set order when it activates, which
    sets the order games and joy.cpl number them in.
  - Per-profile performance options while active: power plan, USB selective suspend off, mouse acceleration off,
    DNS flush, trigger program priority, and apps to close (restarted afterwards). All put back when it ends.
  - System-wide tweaks (Tweaks tab) with backup and revert: Game Mode, Game DVR off, MMCSS games priority, network
    throttling off, Nagle off, USB selective suspend off, mouse acceleration off, Ultimate Performance plan.
  - Import / export profiles, duplicate, reorder, profile change notifications.
  - Controller Test tab: live stick plots, every axis (with range reached and jitter), hats, a button grid that tracks
    which buttons have been tested, report rate, an input event list (optionally with keyboard/mouse keys), and a
    rumble test for Xbox-style controllers. Reads raw HID input, so it works while a game has focus.
  - Create custom named profiles (e.g., Space, Racing, Flight, Arcade).
  - Select specific game controllers by their actual USB/bus-reported product names for any profile.
  - Assign trigger executables (.exe) to automatically activate a profile when launched.
  - Assign optional secondary applications (.exe) to launch when a profile activates and close when it deactivates.
  - Add or remove controllers, trigger executables, secondary apps, or entire profiles dynamically via the tray menu.
  - Toggle any profile manually on-demand from the right-click menu.
  - Optionally set Windows' default audio OUTPUT and INPUT devices per profile. When no trigger exe is running
    and no profile is active, Windows returns to a MAIN DEFAULT output/input that you choose.
  - Mic hotkeys: pick any number of audio inputs (mics, line-in, etc.) and control them with hotkeys in one of three
    modes: Push-to-Talk (muted until held), Push-to-Mute (live until held) or Toggle (each press flips muted/live).
    Unlimited hotkeys (keyboard keys with optional Ctrl/Shift/Alt/Win modifiers, modifier keys on their own, or
    middle/side mouse buttons), plus a 0-1000 ms release delay. Global settings apply by default; each profile can use
    the global settings, its own custom settings (including its own mode), or turn mic hotkeys off.
  - Settings (tray menu > Settings...): Launch at Startup and log level (Disabled / Info / Debug).
  - First run: saves a copy to %LOCALAPPDATA%\RigSwitch, adds a Desktop shortcut and shows a Welcome window
    (Launch at Startup).
  - Updates: RigSwitch never downloads or replaces its own code. "Check for updates..." (and the optional check at
    startup) reads a small version.json from GitHub and, if there's a newer version, opens the update instructions.
    Running a newer RigSwitch.ps1 closes the running copy and takes over automatically.
#>

# Bump this before publishing a new release: running copies compare it with the published script to detect updates.
$script:AppVersion  = '9.0.1'
$script:AppName     = 'RigSwitch'
# Project page, opened in your browser from Settings and the Dashboard. RigSwitch itself makes no network connections.
$script:ProjectPage = 'https://github.com/ranalli/RigSwitch'
# Version information only (JSON): the update check never downloads the script itself
$script:VersionUrl = 'https://raw.githubusercontent.com/ranalli/RigSwitch/refs/heads/main/version.json'
$script:AppDir      = Join-Path $env:LOCALAPPDATA 'RigSwitch'
$script:LocalPs1    = Join-Path $script:AppDir 'RigSwitch.ps1'
$script:ConfigPath  = Join-Path $script:AppDir 'profiles_config.json'
$script:LogPath     = Join-Path $script:AppDir 'service_log.txt'
$script:TaskName    = 'RigSwitch'
$script:PollMs      = 3000
$script:DesktopLnk  = Join-Path ([Environment]::GetFolderPath('Desktop')) "$($script:AppName).lnk"

# Audio: also set the "Default Communication Device" role when switching (set $false to leave that role alone)
$script:AudioSetCommunicationsDevice = $true

# Resolve source script path immediately at top-level execution
$script:SourceScriptPath = $null
foreach ($candidate in @(
    $PSCommandPath,
    $MyInvocation.MyCommand.Path,
    $script:MyInvocation.MyCommand.Path
)) {
    if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) {
        $script:SourceScriptPath = (Resolve-Path -LiteralPath $candidate).ProviderPath
        break
    }
}

if (-not $script:SourceScriptPath) {
    $cmdLine = [Environment]::CommandLine
    if ($cmdLine -match '(?i)-File\s+(?:"([^"]+\.ps1)"|([^\s]+\.ps1))') {
        $extracted = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
        if (Test-Path -LiteralPath $extracted) {
            $script:SourceScriptPath = (Resolve-Path -LiteralPath $extracted).ProviderPath
        }
    }
}

$script:CapturedScriptBody = if ($MyInvocation.MyCommand.ScriptBlock) {
    $MyInvocation.MyCommand.ScriptBlock.ToString()
} else {
    $null
}

# ---------- Auto-elevate (required for PnP device toggling & Scheduled Task) ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

if (-not $isAdmin) {
    if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', "`"$($script:SourceScriptPath)`""
        )
    } elseif ($script:CapturedScriptBody) {
        if (-not (Test-Path -LiteralPath $script:AppDir)) {
            New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
        }
        Set-Content -LiteralPath $script:LocalPs1 -Value $script:CapturedScriptBody -Encoding UTF8
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', "`"$($script:LocalPs1)`""
        )
    } else {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show(
            'Please save this script to a .ps1 file and run it again so it can self-elevate.',
            'Elevation Required'
        )
    }
    exit
}

# ---------- Single instance ----------
# A newer version started while an older one runs asks the older one to close and takes over (that's how updating works).
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\RigSwitch_SingleInstance')
$script:InstanceFile = Join-Path $script:AppDir 'instance.txt'
$gotMutex = $false
# (an "abandoned" mutex means the previous copy exited without releasing it: that counts as acquired)
$isAbandoned = { param($err) ($err.Exception -is [System.Threading.AbandonedMutexException]) -or ($err.Exception.InnerException -is [System.Threading.AbandonedMutexException]) }
try { $gotMutex = $script:Mutex.WaitOne(0) } catch { if (& $isAbandoned $_) { $gotMutex = $true } else { throw } }
if (-not $gotMutex) {
    $runningVer = $null
    try { $runningVer = [version]([System.IO.File]::ReadAllText($script:InstanceFile).Trim()) } catch { }
    $handover = $false
    if ($runningVer -and [version]$script:AppVersion -gt $runningVer) {
        try { [void]([System.Threading.EventWaitHandle]::OpenExisting('Local\RigSwitch_Handover')).Set(); $handover = $true } catch { }
    }
    if ($handover) {
        try { $gotMutex = $script:Mutex.WaitOne(30000) } catch { if (& $isAbandoned $_) { $gotMutex = $true } }
    }
    if (-not $gotMutex) {
        Add-Type -AssemblyName System.Windows.Forms
        $msg = if ($handover) { "The running RigSwitch ($runningVer) didn't close in time. Exit it from the tray icon, then start this one again." }
               elseif ($runningVer -and [version]$script:AppVersion -le $runningVer) { "RigSwitch $runningVer is already running - check the system tray." }
               else { 'RigSwitch is already running - check the system tray. To start this copy, exit the running one first (tray icon > Exit).' }
        [void][System.Windows.Forms.MessageBox]::Show($msg, 'RigSwitch')
        exit
    }
}
try {
    if (-not (Test-Path -LiteralPath $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }
    [System.IO.File]::WriteAllText($script:InstanceFile, [string]$script:AppVersion)
} catch { }
$script:Handover = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\RigSwitch_Handover')

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------- Compiled-helper cache ----------
# The C# helpers below are compiled from the source text in this script. Normally that happens on every launch
# (several seconds). With the cache on, the result is kept in %LOCALAPPDATA%\RigSwitch\cache and reused:
#  - each DLL is named after a SHA-256 hash of its C# source, so editing or updating the script rebuilds it;
#  - the DLL's own SHA-256 is stored beside it and checked before every load; a changed file is discarded and rebuilt.
# The source of truth stays in this .ps1. Turn the cache off in Settings to compile in memory every time instead.
$script:TypeCacheDir = Join-Path $script:AppDir 'cache'
$script:UseTypeCache = $true
try {
    if (Test-Path -LiteralPath $script:ConfigPath) {
        $cfgPeek = Get-Content -LiteralPath $script:ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($cfgPeek.Settings -and $null -ne $cfgPeek.Settings.CacheCompiledHelpers) { $script:UseTypeCache = [bool]$cfgPeek.Settings.CacheCompiledHelpers }
    }
} catch { }

function Get-TextSha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '') }
    finally { $sha.Dispose() }
}

# Loads (or builds, then loads) a cached helper DLL. Returns the DLL path, or $null when compiled in memory instead.
# -NoLoad: only make sure the DLL exists (used for helpers that run in a separate process).
function Import-CachedType([string]$Name, [string]$Source, [string[]]$References = @(), [string]$ProbeType = '', [switch]$NoLoad) {
    $compileInMemory = {
        $p = @{ Language = 'CSharp'; IgnoreWarnings = $true; TypeDefinition = $Source; ErrorAction = 'Stop' }
        if ($References.Count) { $p.ReferencedAssemblies = $References }
        Add-Type @p
    }
    if (-not $script:UseTypeCache) { if (-not $NoLoad) { & $compileInMemory }; return $null }
    try {
        $key = (Get-TextSha256 ($Source + '|' + ($References -join ',') + '|' + $PSVersionTable.PSVersion + '|' + [Environment]::Version)).Substring(0, 16)
        if (-not (Test-Path -LiteralPath $script:TypeCacheDir)) { New-Item -ItemType Directory -Path $script:TypeCacheDir -Force | Out-Null }
        $dll = Join-Path $script:TypeCacheDir "$Name-$key.dll"
        $sig = "$dll.sha256"
        $valid = $false
        if ((Test-Path -LiteralPath $dll) -and (Test-Path -LiteralPath $sig)) {
            $valid = ((Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash -eq (Get-Content -LiteralPath $sig -Raw).Trim())
            if (-not $valid) { Remove-Item -LiteralPath $dll, $sig -Force -ErrorAction SilentlyContinue }
        }
        if (-not $valid) {
            # Old builds of this helper (left by earlier versions of the script)
            Get-ChildItem -LiteralPath $script:TypeCacheDir -Filter "$Name-*.dll*" -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -ne $dll -and $_.FullName -ne $sig } | Remove-Item -Force -ErrorAction SilentlyContinue
            $p = @{ Language = 'CSharp'; IgnoreWarnings = $true; TypeDefinition = $Source; OutputAssembly = $dll; OutputType = 'Library'; ErrorAction = 'Stop' }
            if ($References.Count) { $p.ReferencedAssemblies = $References }
            Add-Type @p
            Set-Content -LiteralPath $sig -Value (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash -Encoding ASCII
        }
        if (-not $NoLoad -and -not ($ProbeType -and ($ProbeType -as [type]))) { Add-Type -LiteralPath $dll -ErrorAction Stop }
        return $dll
    } catch {
        # Any cache problem: fall back to the normal in-memory compile
        if (-not $NoLoad -and -not ($ProbeType -and ($ProbeType -as [type]))) { & $compileInMemory }
        return $null
    }
}

# ---------- Native console hiding ----------
$script:SrcConsole = @'
using System;
using System.Runtime.InteropServices;

public static class Win32Console
{
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}

// Mouse acceleration ("Enhance pointer precision"): SPI_GETMOUSE / SPI_SETMOUSE take {threshold1, threshold2, acceleration}
public static class Win32Tweaks
{
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool SystemParametersInfo(uint action, uint param, int[] values, uint winIni);

    public static int[] GetMouse()
    {
        int[] v = new int[3];
        if (!SystemParametersInfo(0x0003, 0, v, 0)) return null;
        return v;
    }

    public static bool SetMouse(int threshold1, int threshold2, int accel)
    {
        int[] v = new int[] { threshold1, threshold2, accel };
        return SystemParametersInfo(0x0004, 0, v, 0x01 | 0x02);   // SPIF_UPDATEINIFILE | SPIF_SENDCHANGE
    }
}
'@
Import-CachedType 'Console' $script:SrcConsole @() 'Win32Console' | Out-Null

[Win32Console]::Hide()

# ---------- Native audio endpoint enumeration & default switching (Core Audio + IPolicyConfig) ----------
$script:SrcAudio = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class AudioEndpoint
{
    public string Id;
    public string Name;
}

[StructLayout(LayoutKind.Sequential)]
internal struct AudioPropertyKey
{
    public Guid fmtid;
    public uint pid;
}

// Padded so it is large enough for the native PROPVARIANT on both x86 (16 bytes) and x64 (24 bytes)
[StructLayout(LayoutKind.Explicit)]
internal struct AudioPropVariant
{
    [FieldOffset(0)]  public ushort vt;
    [FieldOffset(8)]  public IntPtr pointerValue;
    [FieldOffset(16)] public IntPtr padding;
}

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMMDeviceEnumerator
{
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IAudioMMDeviceCollection devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IAudioMMDevice endpoint);
    [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IAudioMMDevice device);
    [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr client);
    [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr client);
}

[ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMMDeviceCollection
{
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int Item(int index, out IAudioMMDevice device);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMMDevice
{
    [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    [PreserveSig] int OpenPropertyStore(int access, out IAudioPropertyStore properties);
    [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetState(out int state);
}

[ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioPropertyStore
{
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int GetAt(int index, out AudioPropertyKey key);
    [PreserveSig] int GetValue(ref AudioPropertyKey key, out AudioPropVariant value);
}

// Undocumented but long-stable interface used by the Windows Sound control panel.
// Slots 1-10 are placeholders that preserve the vtable layout; only SetDefaultEndpoint is called.
[ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioPolicyConfig
{
    [PreserveSig] int Slot1();
    [PreserveSig] int Slot2();
    [PreserveSig] int Slot3();
    [PreserveSig] int Slot4();
    [PreserveSig] int Slot5();
    [PreserveSig] int Slot6();
    [PreserveSig] int Slot7();
    [PreserveSig] int Slot8();
    [PreserveSig] int Slot9();
    [PreserveSig] int Slot10();
    [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceId, int role);
}

// IAudioEndpointVolume - used by push-to-talk to mute / unmute capture endpoints.
[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioEndpointVolumeCtl
{
    [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
    [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
    [PreserveSig] int GetChannelCount(out uint count);
    [PreserveSig] int SetMasterVolumeLevel(float levelDb, ref Guid eventContext);
    [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid eventContext);
    [PreserveSig] int GetMasterVolumeLevel(out float levelDb);
    [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
    [PreserveSig] int SetChannelVolumeLevel(uint channel, float levelDb, ref Guid eventContext);
    [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid eventContext);
    [PreserveSig] int GetChannelVolumeLevel(uint channel, out float levelDb);
    [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
    [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid eventContext);
    [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
}

// ---------------------------------------------------------------------------------------------
// Push-to-talk engine.
//  - A dedicated thread owns low-level keyboard (and, only when needed, mouse) hooks, so the
//    PowerShell UI thread being busy (device polling, dialogs) never delays or drops key events.
//  - A second worker thread does the actual mute/unmute calls and the release-delay timing.
//  - Keys are never swallowed: the hotkey still reaches the game / app.
// ---------------------------------------------------------------------------------------------
public static class PushToTalk
{
    delegate IntPtr LowLevelProc(int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    struct KbdLLHookStruct { public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct MsLLHookStruct { public int x; public int y; public uint mouseData; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct NativeMsg { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int ptX; public int ptY; }

    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookEx(int idHook, LowLevelProc fn, IntPtr hMod, uint threadId);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern int GetMessage(out NativeMsg msg, IntPtr hwnd, uint filterMin, uint filterMax);
    [DllImport("user32.dll")] static extern bool PeekMessage(out NativeMsg msg, IntPtr hwnd, uint filterMin, uint filterMax, uint remove);
    [DllImport("user32.dll")] static extern bool PostThreadMessage(uint threadId, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint mapType);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetKeyNameText(int lParam, StringBuilder buffer, int size);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);

    const int WH_KEYBOARD_LL = 13, WH_MOUSE_LL = 14;
    const int WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_SYSKEYDOWN = 0x0104, WM_SYSKEYUP = 0x0105;
    const int WM_MBUTTONDOWN = 0x0207, WM_MBUTTONUP = 0x0208, WM_XBUTTONDOWN = 0x020B, WM_XBUTTONUP = 0x020C;
    const uint WM_QUIT = 0x0012, WM_APP_REFRESH = 0x8001;

    public const int ModCtrl = 1, ModShift = 2, ModAlt = 4, ModWin = 8;
    static readonly int[] ModifierVks = new int[] { 0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C };

    static readonly Guid IID_EndpointVolume = new Guid("5CDF2C82-841E-4546-9722-0CF74078229A");
    static readonly Guid CLSID_DeviceEnumerator = new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E");

    static readonly object sync = new object();
    static readonly LowLevelProc kbProc = KeyboardProc;
    static readonly LowLevelProc msProc = MouseProc;
    static readonly ManualResetEvent hookReady = new ManualResetEvent(false);
    static readonly Stopwatch clock = Stopwatch.StartNew();

    static Thread hookThread, workerThread;
    static volatile uint hookThreadId;
    static IntPtr kbHook = IntPtr.Zero, msHook = IntPtr.Zero;
    static bool started, shutdownRequested;

    static readonly bool[] keyDown = new bool[256];

    // Active configuration
    static bool enabled;
    static string[] deviceIds = new string[0];
    static int[] hkVk = new int[0];
    static int[] hkMods = new int[0];
    static bool[] hkLatched = new bool[0];
    static int delayMs = 150;
    static int mode = ModePushToTalk;

    // Hotkey modes
    public const int ModePushToTalk = 0, ModePushToMute = 1, ModeToggle = 2;

    // Runtime state
    static bool talking, signal, configDirty;
    static bool toggleOpen;              // Toggle mode: true = inputs live
    static volatile bool micOpen;        // current applied state of the managed inputs (true = unmuted)
    static volatile bool engineActive;   // true while inputs are being managed

    public static bool IsMicOpen { get { return micOpen; } }
    public static bool IsManaging { get { return engineActive; } }
    static readonly HashSet<string> managed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

    // Hotkey recording (used by the "Add Hotkey" dialog)
    static bool capturing, captureReady;
    static int captureVk, captureMods, captureLastMod;

    public static bool HookInstalled { get { return kbHook != IntPtr.Zero; } }
    public static bool IsTalking { get { lock (sync) { return talking; } } }

    static int ModGroup(int vk)
    {
        switch (vk)
        {
            case 0x10: case 0xA0: case 0xA1: return ModShift;
            case 0x11: case 0xA2: case 0xA3: return ModCtrl;
            case 0x12: case 0xA4: case 0xA5: return ModAlt;
            case 0x5B: case 0x5C: return ModWin;
        }
        return 0;
    }

    static int CurrentModsLocked()
    {
        int m = 0;
        foreach (int vk in ModifierVks) if (keyDown[vk]) m |= ModGroup(vk);
        return m;
    }

    static void UpdateTalkingLocked()
    {
        bool any = false;
        for (int i = 0; i < hkLatched.Length; i++) { if (hkLatched[i]) { any = true; break; } }
        if (any != talking)
        {
            // Toggle mode flips on each new press (key repeat is ignored because hotkeys latch).
            if (any && enabled && mode == ModeToggle) toggleOpen = !toggleOpen;
            talking = any;
            signal = true;
            Monitor.PulseAll(sync);
        }
    }

    // Key/mouse-button feed for the Test tab (only collected while that tab asks for it)
    public static bool KeyEventsEnabled;
    static readonly List<int> keyEvents = new List<int>();

    public static int[] DrainKeyEvents()
    {
        lock (sync) { int[] a = keyEvents.ToArray(); keyEvents.Clear(); return a; }
    }

    static void OnInput(int vk, bool isDown)
    {
        if (vk <= 0 || vk > 255) return;
        lock (sync)
        {
            if (KeyEventsEnabled && keyDown[vk] != isDown && keyEvents.Count < 2000) keyEvents.Add(isDown ? vk : -vk);
            if (isDown)
            {
                if (capturing)
                {
                    if (ModGroup(vk) != 0) { captureLastMod = vk; }
                    else
                    {
                        captureVk = vk; captureMods = CurrentModsLocked();
                        captureReady = true; capturing = false;
                    }
                }
                keyDown[vk] = true;
                if (enabled)
                {
                    int mods = CurrentModsLocked();
                    for (int i = 0; i < hkVk.Length; i++)
                    {
                        // Required modifiers must be held; extra modifiers are allowed (e.g. sprinting with Shift).
                        if (!hkLatched[i] && hkVk[i] == vk && (mods & hkMods[i]) == hkMods[i]) hkLatched[i] = true;
                    }
                }
            }
            else
            {
                if (capturing && captureLastMod != 0 && vk == captureLastMod)
                {
                    // A modifier pressed and released on its own becomes the hotkey (e.g. "Left Ctrl").
                    captureVk = vk; captureMods = CurrentModsLocked() & ~ModGroup(vk);
                    captureReady = true; capturing = false;
                }
                keyDown[vk] = false;
                for (int i = 0; i < hkVk.Length; i++) { if (hkVk[i] == vk) hkLatched[i] = false; }
            }
            UpdateTalkingLocked();
        }
    }

    static IntPtr KeyboardProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = wParam.ToInt32();
            if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN || msg == WM_KEYUP || msg == WM_SYSKEYUP)
            {
                KbdLLHookStruct data = (KbdLLHookStruct)Marshal.PtrToStructure(lParam, typeof(KbdLLHookStruct));
                OnInput((int)(data.vkCode & 0xFF), msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN);
            }
        }
        return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
    }

    static IntPtr MouseProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = wParam.ToInt32();
            if (msg == WM_MBUTTONDOWN || msg == WM_MBUTTONUP)
            {
                OnInput(0x04, msg == WM_MBUTTONDOWN);
            }
            else if (msg == WM_XBUTTONDOWN || msg == WM_XBUTTONUP)
            {
                MsLLHookStruct data = (MsLLHookStruct)Marshal.PtrToStructure(lParam, typeof(MsLLHookStruct));
                int button = (int)((data.mouseData >> 16) & 0xFFFF);
                int vk = button == 1 ? 0x05 : (button == 2 ? 0x06 : 0);
                if (vk != 0) OnInput(vk, msg == WM_XBUTTONDOWN);
            }
        }
        return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
    }

    static void RefreshMouseHook(IntPtr hMod)
    {
        // The mouse hook is only installed while a mouse-button hotkey is configured or a hotkey is being
        // recorded, so high-polling-rate mice don't pay for it otherwise.
        bool need;
        lock (sync)
        {
            need = capturing;
            if (enabled) { foreach (int vk in hkVk) { if (vk >= 0x04 && vk <= 0x06) need = true; } }
        }
        if (need && msHook == IntPtr.Zero) msHook = SetWindowsHookEx(WH_MOUSE_LL, msProc, hMod, 0);
        else if (!need && msHook != IntPtr.Zero) { UnhookWindowsHookEx(msHook); msHook = IntPtr.Zero; }
    }

    static void RequestHookRefresh()
    {
        if (hookThreadId != 0) PostThreadMessage(hookThreadId, WM_APP_REFRESH, IntPtr.Zero, IntPtr.Zero);
    }

    static void HookThreadMain()
    {
        NativeMsg msg;
        PeekMessage(out msg, IntPtr.Zero, 0x0400, 0x0400, 0); // force creation of this thread's message queue
        hookThreadId = GetCurrentThreadId();
        IntPtr hMod = GetModuleHandle("user32.dll");
        kbHook = SetWindowsHookEx(WH_KEYBOARD_LL, kbProc, hMod, 0);
        RefreshMouseHook(hMod);
        hookReady.Set();
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
        {
            if (msg.message == WM_APP_REFRESH) RefreshMouseHook(hMod);
        }
        if (msHook != IntPtr.Zero) { UnhookWindowsHookEx(msHook); msHook = IntPtr.Zero; }
        if (kbHook != IntPtr.Zero) { UnhookWindowsHookEx(kbHook); kbHook = IntPtr.Zero; }
        hookThreadId = 0;
    }

    static void SetMute(List<string> ids, bool mute)
    {
        if (ids == null || ids.Count == 0) return;
        IAudioMMDeviceEnumerator en = null;
        try
        {
            en = (IAudioMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_DeviceEnumerator));
            foreach (string id in ids)
            {
                IAudioMMDevice dev = null;
                object obj = null;
                try
                {
                    if (en.GetDevice(id, out dev) != 0 || dev == null) continue;
                    int state;
                    if (dev.GetState(out state) != 0 || state != 1) continue; // 1 = DEVICE_STATE_ACTIVE
                    Guid iid = IID_EndpointVolume;
                    if (dev.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0 || obj == null) continue;
                    IAudioEndpointVolumeCtl vol = (IAudioEndpointVolumeCtl)obj;
                    Guid ctx = Guid.Empty;
                    vol.SetMute(mute, ref ctx);
                }
                catch { }
                finally
                {
                    if (obj != null) Marshal.ReleaseComObject(obj);
                    if (dev != null) Marshal.ReleaseComObject(dev);
                }
            }
        }
        catch { }
        finally
        {
            if (en != null) Marshal.ReleaseComObject(en);
        }
    }

    static void WorkerMain()
    {
        long nextReassert = 0;
        long releaseAt = -1;
        bool open = false;       // true while our managed inputs are unmuted
        bool held = false;       // hotkey held, including the release-delay hold-over
        bool forceApply = false;
        bool hiRes = false;

        while (true)
        {
            List<string> toMute = new List<string>();
            List<string> toUnmute = new List<string>();
            bool exit = false;
            bool wantHiRes = false;
            int waitMs = 1000;

            lock (sync)
            {
                signal = false;
                long now = clock.ElapsedMilliseconds;
                if (shutdownRequested)
                {
                    toUnmute.AddRange(managed);
                    managed.Clear();
                    micOpen = false;
                    engineActive = false;
                    exit = true;
                }
                else
                {
                    if (configDirty)
                    {
                        configDirty = false;
                        HashSet<string> want = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        if (enabled) { foreach (string id in deviceIds) { if (!string.IsNullOrEmpty(id)) want.Add(id); } }
                        foreach (string id in new List<string>(managed))
                        {
                            if (!want.Contains(id)) { toUnmute.Add(id); managed.Remove(id); } // hand back inputs we no longer manage
                        }
                        foreach (string id in want) managed.Add(id);
                        forceApply = true;
                        releaseAt = -1;
                        held = talking;
                    }

                    if (managed.Count > 0)
                    {
                        if (talking) { held = true; releaseAt = -1; }
                        else if (held)
                        {
                            if (mode == ModeToggle) { held = false; releaseAt = -1; }
                            else
                            {
                                // Release delay: the "held" state lingers this long after the hotkey is let go.
                                if (releaseAt < 0) releaseAt = now + delayMs;
                                if (now >= releaseAt) { held = false; releaseAt = -1; }
                                else { waitMs = (int)(releaseAt - now); wantHiRes = true; }
                            }
                        }

                        bool wantOpen;
                        if (mode == ModePushToMute) wantOpen = !held;
                        else if (mode == ModeToggle) wantOpen = toggleOpen;
                        else wantOpen = held;

                        // Re-assert the state every 2 s (covers re-plugged mics or other apps toggling mute).
                        if (wantOpen != open || forceApply || now >= nextReassert)
                        {
                            if (wantOpen) toUnmute.AddRange(managed); else toMute.AddRange(managed);
                            open = wantOpen;
                            forceApply = false;
                            nextReassert = now + 2000;
                        }
                        waitMs = (int)Math.Max(1, Math.Min((long)waitMs, nextReassert - now));
                    }
                    else
                    {
                        open = false;
                        held = false;
                        releaseAt = -1;
                    }
                    micOpen = open;
                    engineActive = managed.Count > 0;
                }
            }

            // 1 ms timer resolution only while a release delay is counting down, for accurate short delays.
            if (wantHiRes && !hiRes) { timeBeginPeriod(1); hiRes = true; }
            else if (!wantHiRes && hiRes) { timeEndPeriod(1); hiRes = false; }

            SetMute(toUnmute, false);
            SetMute(toMute, true);

            if (exit)
            {
                if (hiRes) timeEndPeriod(1);
                break;
            }

            lock (sync)
            {
                if (!signal && !shutdownRequested) Monitor.Wait(sync, waitMs);
            }
        }
    }

    static bool SameStrings(string[] a, string[] b)
    {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++) { if (!string.Equals(a[i], b[i], StringComparison.OrdinalIgnoreCase)) return false; }
        return true;
    }

    static bool SameInts(int[] a, int[] b)
    {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++) { if (a[i] != b[i]) return false; }
        return true;
    }

    public static void Start()
    {
        lock (sync)
        {
            if (started) return;
            started = true;
            shutdownRequested = false;
        }
        hookReady.Reset();
        workerThread = new Thread(WorkerMain);
        workerThread.IsBackground = true;
        workerThread.Name = "PTT worker";
        workerThread.SetApartmentState(ApartmentState.MTA);
        workerThread.Start();

        hookThread = new Thread(HookThreadMain);
        hookThread.IsBackground = true;
        hookThread.Name = "PTT hook";
        hookThread.Start();
        hookReady.WaitOne(3000);
    }

    public static void Shutdown()
    {
        lock (sync)
        {
            if (!started) return;
            started = false;
            shutdownRequested = true;
            enabled = false;
            signal = true;
            Monitor.PulseAll(sync);
        }
        if (workerThread != null) workerThread.Join(3000);
        if (hookThreadId != 0) PostThreadMessage(hookThreadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        if (hookThread != null) hookThread.Join(2000);
    }

    // enable=false (or no inputs / no hotkeys) releases every managed input (unmutes it).
    // hotkeyMode: 0 = push-to-talk, 1 = push-to-mute, 2 = toggle (Toggle starts MUTED whenever it is (re)entered).
    public static void Configure(bool enable, string[] ids, int[] vks, int[] mods, int delay, int hotkeyMode)
    {
        if (ids == null) ids = new string[0];
        if (vks == null) vks = new int[0];
        int[] m = new int[vks.Length];
        for (int i = 0; i < vks.Length; i++) m[i] = (mods != null && i < mods.Length) ? mods[i] : 0;
        if (delay < 0) delay = 0;
        if (delay > 1000) delay = 1000;
        if (hotkeyMode < 0 || hotkeyMode > 2) hotkeyMode = ModePushToTalk;

        lock (sync)
        {
            if (enable == enabled && delay == delayMs && hotkeyMode == mode && SameStrings(ids, deviceIds) && SameInts(vks, hkVk) && SameInts(m, hkMods)) return;

            if (!enabled || hotkeyMode != mode) toggleOpen = false;
            mode = hotkeyMode;
            enabled = enable;
            delayMs = delay;
            deviceIds = (string[])ids.Clone();
            hkVk = (int[])vks.Clone();
            hkMods = m;
            hkLatched = new bool[hkVk.Length];
            if (enabled)
            {
                // Keep talking through a profile switch if a (new) hotkey is already held.
                int cur = CurrentModsLocked();
                for (int i = 0; i < hkVk.Length; i++)
                {
                    int vk = hkVk[i];
                    if (vk > 0 && vk < 256 && keyDown[vk] && (cur & hkMods[i]) == hkMods[i]) hkLatched[i] = true;
                }
            }
            configDirty = true;
            signal = true;
            UpdateTalkingLocked();
            Monitor.PulseAll(sync);
        }
        RequestHookRefresh();
    }

    // Unmutes the given inputs right away (used at startup in case a previous run was killed while muted).
    public static void ReleaseDevices(string[] ids)
    {
        if (ids == null || ids.Length == 0) return;
        SetMute(new List<string>(ids), false);
    }

    public static void BeginCapture()
    {
        lock (sync) { capturing = true; captureReady = false; captureLastMod = 0; }
        RequestHookRefresh();
    }

    public static void CancelCapture()
    {
        lock (sync) { capturing = false; captureReady = false; captureLastMod = 0; }
        RequestHookRefresh();
    }

    public static bool TryGetCapture(out int vk, out int mods)
    {
        lock (sync)
        {
            vk = captureVk;
            mods = captureMods;
            if (captureReady) { captureReady = false; return true; }
            return false;
        }
    }

    public static string GetKeyName(int vk)
    {
        uint scan = MapVirtualKey((uint)vk, 0);
        if (scan == 0) return null;
        int lp = (int)(scan << 16);
        switch (vk)
        {
            case 0x21: case 0x22: case 0x23: case 0x24: case 0x25: case 0x26: case 0x27: case 0x28:
            case 0x2D: case 0x2E: case 0x6F: case 0x90: case 0xA3: case 0xA5: case 0x5B: case 0x5C: case 0x5D:
                lp |= 1 << 24; // extended key
                break;
        }
        StringBuilder sb = new StringBuilder(64);
        int n = GetKeyNameText(lp, sb, sb.Capacity);
        return n > 0 ? sb.ToString() : null;
    }
}

public static class AudioSwitcher
{
    static readonly Guid FriendlyNameFmt = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0");

    [DllImport("ole32.dll")]
    static extern int PropVariantClear(ref AudioPropVariant pv);

    static IAudioMMDeviceEnumerator CreateEnumerator()
    {
        Type t = Type.GetTypeFromCLSID(new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E"));
        return (IAudioMMDeviceEnumerator)Activator.CreateInstance(t);
    }

    static string GetFriendlyName(IAudioMMDevice dev)
    {
        IAudioPropertyStore store = null;
        try
        {
            if (dev.OpenPropertyStore(0, out store) != 0 || store == null) return null;
            AudioPropertyKey key = new AudioPropertyKey();
            key.fmtid = FriendlyNameFmt;
            key.pid = 14;
            AudioPropVariant pv;
            if (store.GetValue(ref key, out pv) != 0) return null;
            string name = null;
            if (pv.vt == 31 && pv.pointerValue != IntPtr.Zero) name = Marshal.PtrToStringUni(pv.pointerValue);
            PropVariantClear(ref pv);
            return name;
        }
        finally
        {
            if (store != null) Marshal.ReleaseComObject(store);
        }
    }

    // capture = false -> playback (output) devices; capture = true -> recording (input) devices. Active devices only.
    public static List<AudioEndpoint> GetEndpoints(bool capture)
    {
        List<AudioEndpoint> list = new List<AudioEndpoint>();
        IAudioMMDeviceEnumerator en = null;
        IAudioMMDeviceCollection col = null;
        try
        {
            en = CreateEnumerator();
            if (en.EnumAudioEndpoints(capture ? 1 : 0, 1, out col) != 0 || col == null) return list;
            int count;
            col.GetCount(out count);
            for (int i = 0; i < count; i++)
            {
                IAudioMMDevice dev = null;
                try
                {
                    if (col.Item(i, out dev) != 0 || dev == null) continue;
                    string id;
                    if (dev.GetId(out id) != 0) continue;
                    string name = GetFriendlyName(dev);
                    AudioEndpoint ep = new AudioEndpoint();
                    ep.Id = id;
                    ep.Name = string.IsNullOrEmpty(name) ? id : name;
                    list.Add(ep);
                }
                finally
                {
                    if (dev != null) Marshal.ReleaseComObject(dev);
                }
            }
        }
        finally
        {
            if (col != null) Marshal.ReleaseComObject(col);
            if (en != null) Marshal.ReleaseComObject(en);
        }
        return list;
    }

    // Roles: 0 = Console (default device), 1 = Multimedia, 2 = Communications
    public static bool SetDefault(string deviceId, bool includeCommunications)
    {
        if (string.IsNullOrEmpty(deviceId)) return false;
        IAudioPolicyConfig policy = null;
        try
        {
            Type t = Type.GetTypeFromCLSID(new Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9"));
            policy = (IAudioPolicyConfig)Activator.CreateInstance(t);
            int[] roles = includeCommunications ? new int[] { 0, 1, 2 } : new int[] { 0, 1 };
            bool ok = true;
            foreach (int role in roles)
            {
                if (policy.SetDefaultEndpoint(deviceId, role) < 0) ok = false;
            }
            return ok;
        }
        finally
        {
            if (policy != null) Marshal.ReleaseComObject(policy);
        }
    }
}
'@
Import-CachedType 'Audio' $script:SrcAudio @() 'AudioSwitcher' | Out-Null

# Form used while recording a push-to-talk hotkey: it swallows keystrokes so pressing Space/Enter/Alt etc.
# doesn't click a button or open the window menu. (The global hook records the key independently.)
$script:SrcPttForm = @'
using System;
using System.Windows.Forms;

public class PttCaptureForm : Form
{
    protected override bool ProcessCmdKey(ref Message msg, Keys keyData) { return true; }
    protected override bool ProcessDialogKey(Keys keyData) { return true; }
    protected override void WndProc(ref Message m)
    {
        // Ignore SC_KEYMENU (Alt / F10 activating the window menu)
        if (m.Msg == 0x0112 && (m.WParam.ToInt64() & 0xFFF0) == 0xF100) return;
        base.WndProc(ref m);
    }
}
'@
Import-CachedType 'PttForm' $script:SrcPttForm @('System.Windows.Forms', 'System.Drawing') 'PttCaptureForm' | Out-Null

# ---------- Controller test: raw HID input + XInput, read directly (works while a game has focus) ----------
# Compiled separately and inside try/catch: if it fails, only the Test tab is unavailable.
$script:JoySource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

public class JoyAxis
{
    public string Name;
    public ushort UsagePage;
    public ushort Usage;
    public ushort LinkCollection;
    public byte ReportId;
    public int BitSize;
    public int Min;
    public int Max;
    public int Value;
    public bool HasValue;
    public int SeenMin;
    public int SeenMax;
    public int Noise;
    internal int WinMin;
    internal int WinMax;
    internal long WinStart;
}

public class JoyDevice
{
    public string Key;
    public string Name;
    public string Path;
    public string InstanceId;
    public int Vid;
    public int Pid;
    public bool IsXInput;
    public int XIndex;
    public string Family = "";       // PlayStation, Xbox, Nintendo, ... (known controllers only)
    public string Connection = "";   // USB, Bluetooth, Bluetooth LE, Wireless
    public string Battery = "";      // XInput controllers: battery level or "wired"
    public bool Connected = true;
    public List<JoyAxis> Axes = new List<JoyAxis>();
    public List<JoyAxis> Hats = new List<JoyAxis>();
    public int[] HatAngles = new int[0];
    public bool[] Buttons = new bool[0];
    public bool[] Tested = new bool[0];
    public string[] ButtonNames = new string[0];
    public double Hz;
    public long Reports;
    internal IntPtr Handle;
    internal IntPtr Preparsed;
    internal bool UsesReportIds;
    internal int[] ButtonReport = new int[0];
    internal Dictionary<int, int> UsageToIndex = new Dictionary<int, int>();
    internal long RateStart;
    internal long RateCount;
    internal uint XPacket;
    internal HashSet<int> Baselined = new HashSet<int>();   // report IDs whose first state was taken silently
}

public class JoyMonitor : NativeWindow
{
    [StructLayout(LayoutKind.Sequential)]
    struct RawInputDevice { public ushort UsagePage; public ushort Usage; public uint Flags; public IntPtr Target; }
    [StructLayout(LayoutKind.Sequential)]
    struct RawInputDeviceList { public IntPtr Device; public uint Type; }
    [StructLayout(LayoutKind.Sequential)]
    struct XState { public uint Packet; public ushort Buttons; public byte LT; public byte RT; public short LX; public short LY; public short RX; public short RY; }
    [StructLayout(LayoutKind.Sequential)]
    struct XVibration { public ushort Left; public ushort Right; }

    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RawInputDevice[] devices, uint count, uint size);
    [DllImport("user32.dll", SetLastError = true)] static extern uint GetRawInputDeviceList([Out] RawInputDeviceList[] list, ref uint count, uint size);
    [DllImport("user32.dll", SetLastError = true, EntryPoint = "GetRawInputDeviceInfoW")] static extern uint GetRawInputDeviceInfo(IntPtr device, uint command, IntPtr data, ref uint size);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "GetRawInputDeviceInfoW")] static extern uint GetRawInputDeviceName(IntPtr device, uint command, StringBuilder data, ref uint size);
    [DllImport("user32.dll", SetLastError = true)] static extern uint GetRawInputData(IntPtr rawInput, uint command, IntPtr data, ref uint size, uint headerSize);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr preparsed, byte[] caps);
    [DllImport("hid.dll")] static extern int HidP_GetButtonCaps(int reportType, byte[] caps, ref ushort length, IntPtr preparsed);
    [DllImport("hid.dll")] static extern int HidP_GetValueCaps(int reportType, byte[] caps, ref ushort length, IntPtr preparsed);
    [DllImport("hid.dll")] static extern int HidP_GetUsages(int reportType, ushort usagePage, ushort linkCollection, [Out] ushort[] usages, ref uint usageLength, IntPtr preparsed, byte[] report, uint reportLength);
    [DllImport("hid.dll")] static extern int HidP_GetUsageValue(int reportType, ushort usagePage, ushort linkCollection, ushort usage, out uint value, IntPtr preparsed, byte[] report, uint reportLength);
    [DllImport("hid.dll", CharSet = CharSet.Unicode)] static extern bool HidD_GetProductString(IntPtr file, StringBuilder buffer, int length);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("xinput1_4.dll")] static extern int XInputGetState(int index, out XState state);
    [DllImport("xinput1_4.dll")] static extern int XInputSetState(int index, ref XVibration vibration);
    [DllImport("xinput1_4.dll")] static extern int XInputGetBatteryInformation(int index, byte devType, out XBattery info);
    [StructLayout(LayoutKind.Sequential)]
    struct XBattery { public byte Type; public byte Level; }
    static long[] xBatteryAt = new long[4];

    const int WM_INPUT = 0x00FF, WM_INPUT_DEVICE_CHANGE = 0x00FE;
    const uint RID_INPUT = 0x10000003, RIDI_DEVICENAME = 0x20000007, RIDI_DEVICEINFO = 0x2000000B, RIDI_PREPARSEDDATA = 0x20000005;
    const uint RIDEV_REMOVE = 0x1, RIDEV_INPUTSINK = 0x100, RIDEV_DEVNOTIFY = 0x2000;
    const int HIDP_STATUS_SUCCESS = 0x00110000;
    static readonly ushort[] WatchedUsages = new ushort[] { 4, 5, 8 };   // joystick, gamepad, multi-axis controller

    static JoyMonitor instance;
    static readonly Dictionary<IntPtr, JoyDevice> devices = new Dictionary<IntPtr, JoyDevice>();
    static readonly JoyDevice[] xdevs = new JoyDevice[4];
    static readonly List<string> events = new List<string>();
    static readonly List<System.Threading.Timer> rumbleTimers = new List<System.Threading.Timer>();
    static readonly Stopwatch clock = Stopwatch.StartNew();
    static bool xinputOk = true;
    static bool xFirstPoll = true;
    public static int Version;
    public static string LastError = "";
    public static bool Running { get { return instance != null; } }

    public static bool Start()
    {
        if (instance != null) return true;
        try
        {
            instance = new JoyMonitor();
            instance.CreateHandle(new CreateParams());
            RawInputDevice[] reg = new RawInputDevice[WatchedUsages.Length];
            for (int i = 0; i < WatchedUsages.Length; i++)
            {
                reg[i].UsagePage = 1; reg[i].Usage = WatchedUsages[i];
                reg[i].Flags = RIDEV_INPUTSINK | RIDEV_DEVNOTIFY; reg[i].Target = instance.Handle;
            }
            if (!RegisterRawInputDevices(reg, (uint)reg.Length, (uint)Marshal.SizeOf(typeof(RawInputDevice))))
                LastError = "RegisterRawInputDevices failed (error " + Marshal.GetLastWin32Error() + ")";
            EnumerateExisting();
            xFirstPoll = true;
            Version++;
            return true;
        }
        catch (Exception ex) { LastError = ex.Message; return false; }
    }

    public static void Stop()
    {
        if (instance == null) return;
        try
        {
            RawInputDevice[] reg = new RawInputDevice[WatchedUsages.Length];
            for (int i = 0; i < WatchedUsages.Length; i++) { reg[i].UsagePage = 1; reg[i].Usage = WatchedUsages[i]; reg[i].Flags = RIDEV_REMOVE; reg[i].Target = IntPtr.Zero; }
            RegisterRawInputDevices(reg, (uint)reg.Length, (uint)Marshal.SizeOf(typeof(RawInputDevice)));
            instance.DestroyHandle();
        }
        catch { }
        foreach (JoyDevice d in devices.Values) { if (d.Preparsed != IntPtr.Zero) { Marshal.FreeHGlobal(d.Preparsed); d.Preparsed = IntPtr.Zero; } }
        devices.Clear();
        for (int i = 0; i < 4; i++) xdevs[i] = null;
        instance = null;
        Version++;
    }

    static void EnumerateExisting()
    {
        uint count = 0;
        uint size = (uint)Marshal.SizeOf(typeof(RawInputDeviceList));
        GetRawInputDeviceList(null, ref count, size);
        if (count == 0) return;
        RawInputDeviceList[] list = new RawInputDeviceList[count];
        if (GetRawInputDeviceList(list, ref count, size) == unchecked((uint)-1)) return;
        for (int i = 0; i < count; i++) { if (list[i].Type == 2) { try { AddDevice(list[i].Device, false); } catch { } } }
    }

    static string AxisName(ushort page, ushort usage)
    {
        if (page == 1)
        {
            switch (usage)
            {
                case 0x30: return "X";
                case 0x31: return "Y";
                case 0x32: return "Z";
                case 0x33: return "Rx";
                case 0x34: return "Ry";
                case 0x35: return "Rz";
                case 0x36: return "Slider";
                case 0x37: return "Dial";
                case 0x38: return "Wheel";
            }
        }
        if (page == 2)
        {
            switch (usage)
            {
                case 0xBA: return "Rudder";
                case 0xBB: return "Throttle";
                case 0xC4: return "Accelerator";
                case 0xC5: return "Brake";
                case 0xC6: return "Clutch";
                case 0xC8: return "Steering";
            }
            return "Sim 0x" + usage.ToString("X2");
        }
        return "0x" + page.ToString("X2") + ":0x" + usage.ToString("X2");
    }

    static void AddDevice(IntPtr h, bool announce)
    {
        if (devices.ContainsKey(h)) return;
        int vid = 0, pid = 0; ushort page = 0, usage = 0;
        uint size = 32;
        IntPtr info = Marshal.AllocHGlobal(32);
        try
        {
            Marshal.WriteInt32(info, 0, 32);
            if (GetRawInputDeviceInfo(h, RIDI_DEVICEINFO, info, ref size) == unchecked((uint)-1)) return;
            if (Marshal.ReadInt32(info, 4) != 2) return;
            vid = Marshal.ReadInt32(info, 8); pid = Marshal.ReadInt32(info, 12);
            page = (ushort)Marshal.ReadInt16(info, 20); usage = (ushort)Marshal.ReadInt16(info, 22);
        }
        finally { Marshal.FreeHGlobal(info); }
        if (page != 1 || Array.IndexOf(WatchedUsages, usage) < 0) return;

        JoyDevice d = new JoyDevice();
        d.Handle = h; d.Vid = vid & 0xFFFF; d.Pid = pid & 0xFFFF;
        d.Key = "HID:" + h.ToInt64().ToString("X");

        uint chars = 0;
        GetRawInputDeviceName(h, RIDI_DEVICENAME, null, ref chars);
        if (chars > 0)
        {
            StringBuilder sb = new StringBuilder((int)chars + 2);
            if (GetRawInputDeviceName(h, RIDI_DEVICENAME, sb, ref chars) != unchecked((uint)-1)) d.Path = sb.ToString();
        }
        if (!string.IsNullOrEmpty(d.Path))
        {
            string p = d.Path;
            if (p.StartsWith(@"\\?\")) p = p.Substring(4);
            int brace = p.IndexOf("#{");
            if (brace > 0) p = p.Substring(0, brace);
            d.InstanceId = p.Replace('#', '\\').ToUpperInvariant();
            IntPtr file = CreateFile(d.Path, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (file != IntPtr.Zero && file != new IntPtr(-1))
            {
                StringBuilder name = new StringBuilder(128);
                if (HidD_GetProductString(file, name, 256)) d.Name = name.ToString().Trim();
                CloseHandle(file);
            }
        }
        if (string.IsNullOrEmpty(d.Name)) d.Name = "Controller " + d.Vid.ToString("X4") + ":" + d.Pid.ToString("X4");

        uint psize = 0;
        GetRawInputDeviceInfo(h, RIDI_PREPARSEDDATA, IntPtr.Zero, ref psize);
        if (psize == 0) return;
        d.Preparsed = Marshal.AllocHGlobal((int)psize);
        if (GetRawInputDeviceInfo(h, RIDI_PREPARSEDDATA, d.Preparsed, ref psize) == unchecked((uint)-1)) { Marshal.FreeHGlobal(d.Preparsed); return; }

        byte[] caps = new byte[64];
        if (HidP_GetCaps(d.Preparsed, caps) != HIDP_STATUS_SUCCESS) { Marshal.FreeHGlobal(d.Preparsed); return; }
        ushort nBtn = BitConverter.ToUInt16(caps, 46);
        ushort nVal = BitConverter.ToUInt16(caps, 48);

        // Buttons (usage page 9): numbered in usage order, so Button 1 = usage 1
        List<int> usages = new List<int>();
        Dictionary<int, int> usageReport = new Dictionary<int, int>();
        if (nBtn > 0)
        {
            byte[] bc = new byte[72 * nBtn];
            ushort len = nBtn;
            if (HidP_GetButtonCaps(0, bc, ref len, d.Preparsed) == HIDP_STATUS_SUCCESS)
            {
                for (int i = 0; i < len; i++)
                {
                    int o = i * 72;
                    ushort bpage = BitConverter.ToUInt16(bc, o);
                    if (bpage != 9) continue;
                    byte rid = bc[o + 2];
                    if (rid != 0) d.UsesReportIds = true;
                    bool isRange = bc[o + 12] != 0;
                    int umin = BitConverter.ToUInt16(bc, o + 56);
                    int umax = isRange ? BitConverter.ToUInt16(bc, o + 58) : umin;
                    for (int u = umin; u <= umax && u - umin < 512; u++)
                    {
                        if (!usageReport.ContainsKey(u)) { usages.Add(u); usageReport[u] = rid; }
                    }
                }
            }
        }
        usages.Sort();
        d.Buttons = new bool[usages.Count];
        d.Tested = new bool[usages.Count];
        d.ButtonNames = new string[usages.Count];
        d.ButtonReport = new int[usages.Count];
        for (int i = 0; i < usages.Count; i++)
        {
            d.UsageToIndex[usages[i]] = i;
            d.ButtonNames[i] = (i + 1).ToString();
            d.ButtonReport[i] = usageReport[usages[i]];
        }
        ApplyKnownController(d, usages);

        // Axes and hat switches
        if (nVal > 0)
        {
            byte[] vc = new byte[72 * nVal];
            ushort len = nVal;
            if (HidP_GetValueCaps(0, vc, ref len, d.Preparsed) == HIDP_STATUS_SUCCESS)
            {
                for (int i = 0; i < len; i++)
                {
                    int o = i * 72;
                    ushort vpage = BitConverter.ToUInt16(vc, o);
                    byte rid = vc[o + 2];
                    if (rid != 0) d.UsesReportIds = true;
                    ushort link = BitConverter.ToUInt16(vc, o + 6);
                    bool isRange = vc[o + 12] != 0;
                    int bits = BitConverter.ToUInt16(vc, o + 18);
                    int count = BitConverter.ToUInt16(vc, o + 20);
                    int lmin = BitConverter.ToInt32(vc, o + 40);
                    int lmax = BitConverter.ToInt32(vc, o + 44);
                    int umin = BitConverter.ToUInt16(vc, o + 56);
                    int umax = isRange ? BitConverter.ToUInt16(vc, o + 58) : umin;
                    if (count > 1 && !isRange) continue;
                    if (lmax < lmin) { lmin = 0; lmax = bits >= 31 ? int.MaxValue : (1 << bits) - 1; }
                    for (int u = umin; u <= umax && u - umin < 32; u++)
                    {
                        bool hat = (vpage == 1 && u == 0x39);
                        bool axis = (vpage == 1 && u >= 0x30 && u <= 0x38) || vpage == 2;
                        if (!hat && !axis) continue;
                        JoyAxis a = new JoyAxis();
                        a.UsagePage = vpage; a.Usage = (ushort)u; a.LinkCollection = link; a.ReportId = rid;
                        a.BitSize = bits; a.Min = lmin; a.Max = lmax;
                        a.Name = hat ? "Hat" : AxisName(vpage, (ushort)u);
                        if (hat) d.Hats.Add(a); else d.Axes.Add(a);
                    }
                }
            }
        }
        d.Axes.Sort(delegate(JoyAxis x, JoyAxis y) { int c = x.UsagePage.CompareTo(y.UsagePage); return c != 0 ? c : x.Usage.CompareTo(y.Usage); });
        Dictionary<string, int> seen = new Dictionary<string, int>();
        foreach (JoyAxis a in d.Axes)
        {
            int n;
            if (seen.TryGetValue(a.Name, out n)) { seen[a.Name] = n + 1; a.Name = a.Name + " " + (n + 1); }
            else seen[a.Name] = 1;
        }
        d.HatAngles = new int[d.Hats.Count];
        for (int i = 0; i < d.HatAngles.Length; i++) d.HatAngles[i] = -1;
        d.RateStart = clock.ElapsedMilliseconds;
        devices[h] = d;
        Version++;
        if (announce) AddEvent(d, "connected (" + d.Axes.Count + " axes, " + d.Buttons.Length + " buttons, " + d.Hats.Count + " hats)");
    }

    static void RemoveDevice(IntPtr h)
    {
        JoyDevice d;
        if (!devices.TryGetValue(h, out d)) return;
        d.Connected = false;
        if (d.Preparsed != IntPtr.Zero) { Marshal.FreeHGlobal(d.Preparsed); d.Preparsed = IntPtr.Zero; }
        devices.Remove(h);
        Version++;
        AddEvent(d, "disconnected");
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_INPUT) { try { OnRawInput(m.LParam); } catch { } }
        else if (m.Msg == WM_INPUT_DEVICE_CHANGE)
        {
            try
            {
                int what = m.WParam.ToInt32();
                if (what == 1) AddDevice(m.LParam, true); else if (what == 2) RemoveDevice(m.LParam);
            }
            catch { }
        }
        base.WndProc(ref m);
    }

    static void OnRawInput(IntPtr raw)
    {
        uint header = (uint)(8 + IntPtr.Size * 2);
        uint size = 0;
        GetRawInputData(raw, RID_INPUT, IntPtr.Zero, ref size, header);
        if (size == 0) return;
        IntPtr buf = Marshal.AllocHGlobal((int)size);
        try
        {
            if (GetRawInputData(raw, RID_INPUT, buf, ref size, header) != size) return;
            if (Marshal.ReadInt32(buf, 0) != 2) return;
            IntPtr hdev = Marshal.ReadIntPtr(buf, 8);
            JoyDevice d;
            if (!devices.TryGetValue(hdev, out d))
            {
                AddDevice(hdev, true);
                if (!devices.TryGetValue(hdev, out d)) return;
            }
            int off = (int)header;
            int sizeHid = Marshal.ReadInt32(buf, off);
            int count = Marshal.ReadInt32(buf, off + 4);
            if (sizeHid <= 0 || count <= 0) return;
            for (int i = 0; i < count; i++)
            {
                byte[] report = new byte[sizeHid];
                Marshal.Copy(IntPtr.Add(buf, off + 8 + i * sizeHid), report, 0, sizeHid);
                ParseReport(d, report);
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
    }

    static void CountReport(JoyDevice d, long now)
    {
        d.Reports++;
        d.RateCount++;
        if (now - d.RateStart >= 1000)
        {
            d.Hz = d.RateCount * 1000.0 / (now - d.RateStart);
            d.RateStart = now;
            d.RateCount = 0;
        }
    }

    static void SetAxis(JoyAxis a, int val, long now)
    {
        a.Value = val;
        if (!a.HasValue)
        {
            a.HasValue = true;
            a.SeenMin = val; a.SeenMax = val;
            a.WinMin = val; a.WinMax = val; a.WinStart = now;
            return;
        }
        if (val < a.SeenMin) a.SeenMin = val;
        if (val > a.SeenMax) a.SeenMax = val;
        if (now - a.WinStart > 600)
        {
            a.Noise = a.WinMax - a.WinMin;
            a.WinMin = val; a.WinMax = val; a.WinStart = now;
        }
        else
        {
            if (val < a.WinMin) a.WinMin = val;
            if (val > a.WinMax) a.WinMax = val;
        }
    }

    // silent = the first state seen for a device: record it, but it isn't new input, so no event
    static void SetButtons(JoyDevice d, bool[] state, bool silent)
    {
        for (int b = 0; b < state.Length; b++)
        {
            if (state[b] == d.Buttons[b]) continue;
            d.Buttons[b] = state[b];
            if (silent) continue;
            if (state[b]) d.Tested[b] = true;
            AddEvent(d, "Button " + d.ButtonNames[b] + (state[b] ? " pressed" : " released"));
        }
    }

    static void SetHat(JoyDevice d, int index, int angle, bool silent)
    {
        if (d.HatAngles[index] == angle) return;
        d.HatAngles[index] = angle;
        if (silent) return;
        AddEvent(d, "Hat " + (index + 1) + (angle < 0 ? " centered" : " " + angle + " deg"));
    }

    static void ParseReport(JoyDevice d, byte[] report)
    {
        long now = clock.ElapsedMilliseconds;
        CountReport(d, now);
        int rid = d.UsesReportIds ? report[0] : 0;
        uint rlen = (uint)report.Length;
        bool silent = !d.Baselined.Contains(rid);
        d.Baselined.Add(rid);

        if (d.Buttons.Length > 0 && Array.IndexOf(d.ButtonReport, rid) >= 0)
        {
            uint n = (uint)d.Buttons.Length + 16;
            ushort[] list = new ushort[n];
            if (HidP_GetUsages(0, 9, 0, list, ref n, d.Preparsed, report, rlen) == HIDP_STATUS_SUCCESS)
            {
                bool[] state = new bool[d.Buttons.Length];
                for (int b = 0; b < state.Length; b++) { if (d.ButtonReport[b] != rid) state[b] = d.Buttons[b]; }
                for (int k = 0; k < n; k++)
                {
                    int idx;
                    if (d.UsageToIndex.TryGetValue(list[k], out idx)) state[idx] = true;
                }
                SetButtons(d, state, silent);
            }
        }
        foreach (JoyAxis a in d.Axes)
        {
            int v;
            if (ReadValue(d, a, report, rid, out v)) SetAxis(a, v, now);
        }
        for (int i = 0; i < d.Hats.Count; i++)
        {
            JoyAxis a = d.Hats[i];
            int v;
            if (!ReadValue(d, a, report, rid, out v)) continue;
            a.Value = v; a.HasValue = true;
            int angle = (v < a.Min || v > a.Max) ? -1 : (int)((v - a.Min) * 360L / (a.Max - a.Min + 1));
            SetHat(d, i, angle, silent);
        }
    }

    static bool ReadValue(JoyDevice d, JoyAxis a, byte[] report, int rid, out int value)
    {
        value = 0;
        if (d.UsesReportIds && a.ReportId != rid) return false;
        uint raw;
        if (HidP_GetUsageValue(0, a.UsagePage, a.LinkCollection, a.Usage, out raw, d.Preparsed, report, (uint)report.Length) != HIDP_STATUS_SUCCESS) return false;
        long v = raw;
        if (a.Min < 0 && a.BitSize > 0 && a.BitSize < 32)
        {
            long sign = 1L << (a.BitSize - 1);
            if ((v & sign) != 0) v -= (1L << a.BitSize);
        }
        value = (int)v;
        return true;
    }

    // ----- Known controllers: friendly names, connection type and button labels -----
    static readonly string[] PsButtons = new string[] { "Square", "Cross", "Circle", "Triangle", "L1", "R1", "L2", "R2", "Share", "Options", "L3", "R3", "PS", "Touchpad", "Mute" };
    static readonly string[] Ps5Buttons = new string[] { "Square", "Cross", "Circle", "Triangle", "L1", "R1", "L2", "R2", "Create", "Options", "L3", "R3", "PS", "Touchpad", "Mute", "Fn L", "Fn R", "Paddle L", "Paddle R" };
    static readonly string[] SwitchButtons = new string[] { "B", "A", "Y", "X", "L", "R", "ZL", "ZR", "Minus", "Plus", "LS", "RS", "Home", "Capture" };

    static string KnownName(int vid, int pid, out string family, out string[] buttons)
    {
        family = ""; buttons = null;
        if (vid == 0x054C)
        {
            family = "PlayStation";
            switch (pid)
            {
                case 0x05C4: case 0x09CC: buttons = PsButtons; return "DualShock 4";
                case 0x0BA0: buttons = PsButtons; return "DualShock 4 (USB wireless adapter)";
                case 0x0CE6: buttons = Ps5Buttons; return "DualSense";
                case 0x0DF2: buttons = Ps5Buttons; return "DualSense Edge";
                case 0x0268: return "DualShock 3";
            }
            return "PlayStation controller";
        }
        if (vid == 0x057E)
        {
            family = "Nintendo";
            switch (pid)
            {
                case 0x2009: buttons = SwitchButtons; return "Switch Pro Controller";
                case 0x2006: return "Joy-Con (L)";
                case 0x2007: return "Joy-Con (R)";
                case 0x2017: return "SNES Controller (Switch Online)";
                case 0x2019: return "N64 Controller (Switch Online)";
            }
            return "Nintendo controller";
        }
        if (vid == 0x045E)
        {
            family = "Xbox";
            switch (pid)
            {
                case 0x02E0: case 0x02FD: return "Xbox One S controller";
                case 0x0B05: case 0x0B22: return "Xbox Elite Series 2 controller";
                case 0x0B13: case 0x0B20: return "Xbox Series X|S controller";
                case 0x0B21: return "Xbox Adaptive Controller";
            }
            return "Xbox controller";
        }
        if (vid == 0x2DC8) { family = "8BitDo"; return "8BitDo controller"; }
        if (vid == 0x28DE) { family = "Steam"; return pid == 0x1205 ? "Steam Deck controls" : "Steam Controller"; }
        if (vid == 0x046D && (pid == 0xC216 || pid == 0xC218 || pid == 0xC219 || pid == 0xC21D || pid == 0xC21E || pid == 0xC21F)) { family = "Logitech"; return "Logitech gamepad (F310/F510/F710)"; }
        if (vid == 0x0F0D) { family = "HORI"; return "HORI controller"; }
        if (vid == 0x0E6F) { family = "PDP"; return "PDP controller"; }
        if (vid == 0x24C6) { family = "PowerA"; return "PowerA controller"; }
        if (vid == 0x1532) { family = "Razer"; return null; }
        if (vid == 0x2563 || vid == 0x0079) { family = "Generic"; return null; }
        return null;
    }

    static void ApplyKnownController(JoyDevice d, List<int> usages)
    {
        string id = (d.InstanceId ?? "").ToUpperInvariant();
        if (id.Contains("{00001124-")) d.Connection = "Bluetooth";
        else if (id.Contains("{00001812-")) d.Connection = "Bluetooth LE";
        else if (id.StartsWith("HID\\VID_") || id.Contains("\\VID_")) d.Connection = "USB";
        string family; string[] buttons;
        string known = KnownName(d.Vid, d.Pid, out family, out buttons);
        d.Family = family;
        // Replace generic product strings ("Wireless Controller", "Controller 054C:0CE6") with the model name
        if (known != null)
        {
            string n = d.Name ?? "";
            bool generic = n.Length == 0 || n.StartsWith("Controller ") || n.Equals("Wireless Controller", StringComparison.OrdinalIgnoreCase)
                || n.IndexOf("game controller", StringComparison.OrdinalIgnoreCase) >= 0 || n.Equals("Pro Controller", StringComparison.OrdinalIgnoreCase);
            if (generic) d.Name = known;
            else if (n.IndexOf(known, StringComparison.OrdinalIgnoreCase) < 0 && family == "PlayStation") d.Name = known + " (" + n + ")";
        }
        // Xbox pads over Bluetooth also appear through XInput; label this one so the two entries can be told apart
        if (family == "Xbox") d.Name += " (HID view)";
        if (buttons != null)
        {
            for (int i = 0; i < d.ButtonNames.Length && i < buttons.Length; i++)
            {
                if (usages[i] == i + 1) d.ButtonNames[i] = buttons[i];   // only when the buttons are numbered 1..n as expected
            }
        }
    }

    // ----- XInput (Xbox-compatible controllers): polled by the view -----
    static readonly ushort[] XMasks = new ushort[] { 0x1000, 0x2000, 0x4000, 0x8000, 0x0100, 0x0200, 0x0020, 0x0010, 0x0040, 0x0080 };
    static readonly string[] XNames = new string[] { "A", "B", "X", "Y", "LB", "RB", "Back", "Start", "LS", "RS" };

    static JoyDevice NewXDevice(int index)
    {
        JoyDevice d = new JoyDevice();
        d.IsXInput = true; d.XIndex = index;
        d.Key = "XI:" + index;
        d.Name = "Xbox controller " + (index + 1) + " (XInput)";
        string[] names = new string[] { "Left X", "Left Y", "Right X", "Right Y", "Left trigger", "Right trigger" };
        for (int i = 0; i < names.Length; i++)
        {
            JoyAxis a = new JoyAxis();
            a.Name = names[i];
            if (i < 4) { a.Min = -32768; a.Max = 32767; } else { a.Min = 0; a.Max = 255; }
            d.Axes.Add(a);
        }
        JoyAxis hat = new JoyAxis(); hat.Name = "D-pad"; hat.Min = 0; hat.Max = 7;
        d.Hats.Add(hat);
        d.HatAngles = new int[] { -1 };
        d.Buttons = new bool[XNames.Length];
        d.Tested = new bool[XNames.Length];
        d.ButtonNames = (string[])XNames.Clone();
        d.RateStart = clock.ElapsedMilliseconds;
        return d;
    }

    public static void PollXInput()
    {
        if (!xinputOk) return;
        long now = clock.ElapsedMilliseconds;
        for (int i = 0; i < 4; i++)
        {
            XState s = new XState();
            int r;
            try { r = XInputGetState(i, out s); }
            catch { xinputOk = false; return; }
            if (r != 0)
            {
                if (xdevs[i] != null) { AddEvent(xdevs[i], "disconnected"); xdevs[i].Connected = false; xdevs[i] = null; Version++; }
                continue;
            }
            JoyDevice d = xdevs[i];
            if (d == null) { d = NewXDevice(i); xdevs[i] = d; Version++; if (!xFirstPoll) AddEvent(d, "connected"); }
            bool silent = !d.Baselined.Contains(0);
            d.Baselined.Add(0);
            if (s.Packet != d.XPacket) { d.XPacket = s.Packet; CountReport(d, now); }
            else if (now - d.RateStart >= 1000) { d.Hz = d.RateCount * 1000.0 / (now - d.RateStart); d.RateStart = now; d.RateCount = 0; }
            if (now - xBatteryAt[i] > 5000 || d.Battery.Length == 0)
            {
                xBatteryAt[i] = now;
                try
                {
                    XBattery b;
                    if (XInputGetBatteryInformation(i, 0, out b) == 0)
                    {
                        if (b.Type == 1) { d.Battery = "wired"; d.Connection = "USB"; }
                        else if (b.Type == 2 || b.Type == 3)
                        {
                            d.Connection = "Wireless";
                            d.Battery = "battery " + (b.Level == 3 ? "full" : b.Level == 2 ? "medium" : b.Level == 1 ? "low" : "empty");
                        }
                        else if (b.Type == 0xFF) { d.Battery = "battery unknown"; d.Connection = "Wireless"; }
                    }
                }
                catch { d.Battery = " "; }
            }
            SetAxis(d.Axes[0], s.LX, now); SetAxis(d.Axes[1], s.LY, now);
            SetAxis(d.Axes[2], s.RX, now); SetAxis(d.Axes[3], s.RY, now);
            SetAxis(d.Axes[4], s.LT, now); SetAxis(d.Axes[5], s.RT, now);
            bool[] state = new bool[XMasks.Length];
            for (int b = 0; b < XMasks.Length; b++) state[b] = (s.Buttons & XMasks[b]) != 0;
            SetButtons(d, state, silent);
            bool up = (s.Buttons & 1) != 0, down = (s.Buttons & 2) != 0, left = (s.Buttons & 4) != 0, right = (s.Buttons & 8) != 0;
            int angle = -1;
            if (up && right) angle = 45; else if (right && down) angle = 135; else if (down && left) angle = 225; else if (left && up) angle = 315;
            else if (up) angle = 0; else if (right) angle = 90; else if (down) angle = 180; else if (left) angle = 270;
            SetHat(d, 0, angle, silent);
        }
        xFirstPoll = false;
    }

    public static bool Rumble(int index, int left, int right, int milliseconds)
    {
        if (!xinputOk) return false;
        try
        {
            XVibration v = new XVibration();
            v.Left = (ushort)Math.Max(0, Math.Min(65535, left)); v.Right = (ushort)Math.Max(0, Math.Min(65535, right));
            if (XInputSetState(index, ref v) != 0) return false;
            System.Threading.Timer t = null;
            t = new System.Threading.Timer(delegate(object o)
            {
                XVibration z = new XVibration();
                try { XInputSetState(index, ref z); } catch { }
                lock (rumbleTimers) { rumbleTimers.Remove(t); }
                t.Dispose();
            }, null, milliseconds, System.Threading.Timeout.Infinite);
            lock (rumbleTimers) { rumbleTimers.Add(t); }
            return true;
        }
        catch { return false; }
    }

    // ----- Access for the window -----
    static void AddEvent(JoyDevice d, string text)
    {
        lock (events)
        {
            events.Add(d.Key + "\t" + DateTime.Now.ToString("HH:mm:ss.fff") + "   " + d.Name + ":  " + text);
            if (events.Count > 500) events.RemoveRange(0, events.Count - 500);
        }
    }

    public static string[] DrainEvents()
    {
        lock (events) { string[] a = events.ToArray(); events.Clear(); return a; }
    }

    public static JoyDevice[] GetDevices()
    {
        List<JoyDevice> list = new List<JoyDevice>(devices.Values);
        list.Sort(delegate(JoyDevice a, JoyDevice b) { return string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase); });
        for (int i = 0; i < 4; i++) { if (xdevs[i] != null) list.Add(xdevs[i]); }
        return list.ToArray();
    }

    public static JoyDevice GetDevice(string key)
    {
        if (string.IsNullOrEmpty(key)) return null;
        foreach (JoyDevice d in devices.Values) { if (d.Key == key) return d; }
        for (int i = 0; i < 4; i++) { if (xdevs[i] != null && xdevs[i].Key == key) return xdevs[i]; }
        return null;
    }

    public static void ResetStats(string key)
    {
        JoyDevice d = GetDevice(key);
        if (d == null) return;
        foreach (JoyAxis a in d.Axes) { a.SeenMin = a.Value; a.SeenMax = a.Value; a.Noise = 0; }
        for (int i = 0; i < d.Tested.Length; i++) d.Tested[i] = d.Buttons[i];
    }
}

// Live view of one controller: stick plots, axis bars, hats and a button grid
public class JoystickView : Control
{
    public string DeviceKey;
    public string[] DeviceKeys;   // when set: show every listed controller, stacked (compact layout)
    public string Note;          // shown above the stacked controllers (e.g. which ones aren't connected)
    public string EmptyText = "Pick a controller above. If yours isn't listed, move a stick or press a button.";
    readonly Timer timer = new Timer();
    readonly List<PointF> trail1 = new List<PointF>();
    readonly List<PointF> trail2 = new List<PointF>();
    string lastKey;
    // Colours follow the app theme (SetDark)
    static Color Accent = Color.FromArgb(46, 125, 14);
    static Color TestedFill = Color.FromArgb(205, 238, 214);
    static Color IdleFill = Color.FromArgb(236, 238, 241);
    static Color Ink = Color.FromArgb(30, 34, 42);
    static Color Muted = Color.FromArgb(115, 122, 135);
    static Color Surface = Color.White;
    static Color GridLine = Color.FromArgb(225, 228, 233);
    static Color Outline = Color.FromArgb(190, 196, 204);
    static Color RangeFill = Color.FromArgb(214, 240, 200);
    static Color CenterLine = Color.FromArgb(160, 166, 176);
    static Color Edge = Color.FromArgb(200, 205, 212);

    public static void SetDark(bool on)
    {
        Accent     = on ? Color.FromArgb(110, 210, 60) : Color.FromArgb(46, 125, 14);
        TestedFill = on ? Color.FromArgb(20, 83, 45)   : Color.FromArgb(205, 238, 214);
        IdleFill   = on ? Color.FromArgb(44, 46, 44)   : Color.FromArgb(236, 238, 241);
        Ink        = on ? Color.FromArgb(232, 236, 232) : Color.FromArgb(30, 34, 42);
        Muted      = on ? Color.FromArgb(160, 166, 160) : Color.FromArgb(115, 122, 135);
        Surface    = on ? Color.FromArgb(30, 31, 30)   : Color.White;
        GridLine   = on ? Color.FromArgb(52, 56, 52)   : Color.FromArgb(225, 228, 233);
        Outline    = on ? Color.FromArgb(80, 86, 80)   : Color.FromArgb(190, 196, 204);
        RangeFill  = on ? Color.FromArgb(32, 72, 20)   : Color.FromArgb(214, 240, 200);
        CenterLine = on ? Color.FromArgb(100, 110, 126) : Color.FromArgb(160, 166, 176);
        Edge       = on ? Color.FromArgb(72, 78, 72)   : Color.FromArgb(200, 205, 212);
    }

    public JoystickView()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Surface;
        timer.Interval = 33;
        timer.Tick += delegate(object s, EventArgs e) { JoyMonitor.PollXInput(); Invalidate(); };
    }

    public void StartView() { timer.Start(); }
    public void StopView() { timer.Stop(); }

    protected override void Dispose(bool disposing)
    {
        if (disposing) timer.Dispose();
        base.Dispose(disposing);
    }

    static JoyAxis Find(JoyDevice d, string a, string b)
    {
        foreach (JoyAxis x in d.Axes) { if (x.Name == a || (b != null && x.Name == b)) return x; }
        return null;
    }

    static double Norm(JoyAxis a)
    {
        if (a.Max <= a.Min) return 0.5;
        double n = (double)(a.Value - a.Min) / (a.Max - a.Min);
        return Math.Max(0, Math.Min(1, n));
    }

    void DrawPlot(Graphics g, Rectangle r, JoyAxis ax, JoyAxis ay, List<PointF> trail, bool invertY, Font small)
    {
        using (SolidBrush mutedBrush = new SolidBrush(Muted))
        using (Pen grid = new Pen(GridLine))
        using (Pen border = new Pen(Outline))
        {
            g.DrawString(ax.Name + " / " + ay.Name, small, mutedBrush, r.X, r.Y - 16);
            using (SolidBrush sf0 = new SolidBrush(Surface)) g.FillRectangle(sf0, r);
            g.DrawLine(grid, r.X + r.Width / 2, r.Y, r.X + r.Width / 2, r.Bottom);
            g.DrawLine(grid, r.X, r.Y + r.Height / 2, r.Right, r.Y + r.Height / 2);
            g.DrawEllipse(grid, r);
            g.DrawRectangle(border, r);
            if (!ax.HasValue && !ay.HasValue) return;
            double nx = Norm(ax), ny = Norm(ay);
            if (invertY) ny = 1 - ny;
            PointF p = new PointF((float)(r.X + nx * r.Width), (float)(r.Y + ny * r.Height));
            if (trail.Count == 0 || Math.Abs(trail[trail.Count - 1].X - p.X) + Math.Abs(trail[trail.Count - 1].Y - p.Y) > 0.5f) trail.Add(p);
            while (trail.Count > 50) trail.RemoveAt(0);
            for (int i = 1; i < trail.Count; i++)
            {
                int alpha = 30 + 160 * i / trail.Count;
                using (Pen tp = new Pen(Color.FromArgb(alpha, Accent), 2f)) g.DrawLine(tp, trail[i - 1], trail[i]);
            }
            using (SolidBrush dot = new SolidBrush(Color.FromArgb(196, 48, 58))) g.FillEllipse(dot, p.X - 5, p.Y - 5, 10, 10);
        }
    }

    void DrawHat(Graphics g, Rectangle r, int angle, string label, Font small)
    {
        using (SolidBrush mutedBrush = new SolidBrush(Muted))
        using (Pen ring = new Pen(Outline, 2f))
        {
            g.DrawString(label, small, mutedBrush, r.X, r.Y - 16);
            using (SolidBrush sf1 = new SolidBrush(Surface)) g.FillEllipse(sf1, r);
            g.DrawEllipse(ring, r);
            float cx = r.X + r.Width / 2f, cy = r.Y + r.Height / 2f;
            if (angle >= 0)
            {
                double rad = angle * Math.PI / 180.0;
                float ex = cx + (float)(Math.Sin(rad) * (r.Width / 2f - 6)), ey = cy - (float)(Math.Cos(rad) * (r.Height / 2f - 6));
                using (Pen arrow = new Pen(Accent, 4f)) { arrow.EndCap = LineCap.Round; arrow.StartCap = LineCap.Round; g.DrawLine(arrow, cx, cy, ex, ey); }
                g.DrawString(angle + " deg", small, mutedBrush, r.X, r.Bottom + 2);
            }
            else
            {
                g.FillEllipse(mutedBrush, cx - 3, cy - 3, 6, 6);
                g.DrawString("centered", small, mutedBrush, r.X, r.Bottom + 2);
            }
        }
    }

    void DrawAxisRow(Graphics g, JoyAxis a, int x, int y, int labelW, int barW, bool compact, Font small, Brush ink, Brush muted,
                     Brush track, Brush range, Brush fill, Pen center)
    {
        g.DrawString(a.Name, compact ? small : Font, ink, x, y + 2);
        Rectangle bar = new Rectangle(x + labelW, y + 4, barW, compact ? 12 : 14);
        g.FillRectangle(track, bar);
        if (a.HasValue && a.Max > a.Min)
        {
            double span = a.Max - a.Min;
            int rx1 = bar.X + (int)(bar.Width * (a.SeenMin - a.Min) / span);
            int rx2 = bar.X + (int)(bar.Width * (a.SeenMax - a.Min) / span);
            g.FillRectangle(range, rx1, bar.Y, Math.Max(1, rx2 - rx1), bar.Height);
            int vx = bar.X + (int)(bar.Width * Norm(a));
            g.FillRectangle(fill, bar.X, bar.Y + 3, Math.Max(1, vx - bar.X), bar.Height - 6);
            g.FillRectangle(fill, vx - 2, bar.Y - 2, 4, bar.Height + 4);
            int pct = (int)Math.Round(Norm(a) * 100);
            string txt = compact
                ? a.Value + " (" + pct + "%)   jitter " + a.Noise
                : a.Value + "   (" + pct + "%)     seen " + a.SeenMin + " .. " + a.SeenMax + "     jitter " + a.Noise;
            g.DrawString(txt, small, muted, bar.Right + 8, y + (compact ? 2 : 4));
        }
        else
        {
            g.DrawString("waiting for input...", small, muted, bar.Right + 8, y + (compact ? 2 : 4));
        }
        g.DrawLine(center, bar.X + bar.Width / 2, bar.Y - 2, bar.X + bar.Width / 2, bar.Bottom + 2);
    }

    // One controller in the stacked (all-controllers) layout; returns the next free y
    int DrawSection(Graphics g, JoyDevice d, int x, int y, int width, Font small, Font bold, Brush ink, Brush muted)
    {
        g.DrawString(d.Name, bold, ink, x, y);
        string info = (d.IsXInput ? "XInput slot " + (d.XIndex + 1) : "VID " + d.Vid.ToString("X4") + "  PID " + d.Pid.ToString("X4"))
            + (d.Connection.Length > 0 ? "   |   " + d.Connection : "") + (d.Battery.Trim().Length > 0 ? ", " + d.Battery : "")
            + "   |   " + Math.Round(d.Hz) + " reports/s   |   " + d.Axes.Count + " axes, " + d.Buttons.Length + " buttons, " + d.Hats.Count + " hat(s)";
        g.DrawString(info, small, muted, x, y + 20);
        y += 42;

        // Axes in two columns when there is room
        int cols = width >= 900 ? 2 : 1;
        int colW = (width - (cols - 1) * 24) / cols;
        int labelW = 78, textW = 170;
        int barW = Math.Max(80, colW - labelW - textW);
        using (SolidBrush track = new SolidBrush(IdleFill))
        using (SolidBrush range = new SolidBrush(RangeFill))
        using (SolidBrush fill = new SolidBrush(Accent))
        using (Pen center = new Pen(CenterLine))
        {
            for (int i = 0; i < d.Axes.Count; i++)
            {
                int cx = x + (i % cols) * (colW + 24);
                int cy = y + (i / cols) * 22;
                DrawAxisRow(g, d.Axes[i], cx, cy, labelW, barW, true, small, ink, muted, track, range, fill, center);
            }
        }
        if (d.Axes.Count > 0) y += ((d.Axes.Count + cols - 1) / cols) * 22 + 6;

        // Hats in a row
        if (d.HatAngles.Length > 0)
        {
            for (int h = 0; h < d.HatAngles.Length; h++)
            {
                Rectangle hr = new Rectangle(x + h * 110, y + 16, 44, 44);
                DrawHat(g, hr, d.HatAngles[h], d.IsXInput ? "D-pad" : "Hat " + (h + 1), small);
            }
            y += 84;
        }

        // Buttons
        if (d.Buttons.Length > 0)
        {
            int cell = 30;
            int bcols = Math.Max(1, width / cell);
            StringFormat sf = new StringFormat();
            sf.Alignment = StringAlignment.Center; sf.LineAlignment = StringAlignment.Center;
            using (SolidBrush on = new SolidBrush(Accent))
            using (SolidBrush tested = new SolidBrush(TestedFill))
            using (SolidBrush idle = new SolidBrush(IdleFill))
            using (Pen edge = new Pen(Edge))
            {
                for (int i = 0; i < d.Buttons.Length; i++)
                {
                    Rectangle r = new Rectangle(x + (i % bcols) * cell, y + (i / bcols) * cell, cell - 4, cell - 4);
                    g.FillRectangle(d.Buttons[i] ? on : (d.Tested[i] ? tested : idle), r);
                    g.DrawRectangle(edge, r);
                    g.DrawString(d.ButtonNames[i], small, d.Buttons[i] ? Brushes.White : ink, r, sf);
                }
            }
            sf.Dispose();
            int done = 0;
            foreach (bool t in d.Tested) { if (t) done++; }
            y += ((d.Buttons.Length + bcols - 1) / bcols) * cell + 2;
            g.DrawString(done + " of " + d.Buttons.Length + " buttons tested", small, muted, x, y);
            y += 18;
        }
        return y;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(BackColor);
        if (DeviceKey != lastKey) { lastKey = DeviceKey; trail1.Clear(); trail2.Clear(); }
        JoyDevice d = JoyMonitor.GetDevice(DeviceKey);
        using (Font small = new Font(Font.FontFamily, 8f))
        using (Font bold = new Font(Font.FontFamily, 10.5f, FontStyle.Bold))
        using (SolidBrush ink = new SolidBrush(Ink))
        using (SolidBrush muted = new SolidBrush(Muted))
        {
            int pad = 14;
            if (DeviceKeys != null)
            {
                int my = pad;
                if (!string.IsNullOrEmpty(Note)) { g.DrawString(Note, small, muted, pad, my); my += 22; }
                int shown = 0;
                using (Pen sep = new Pen(GridLine))
                {
                    foreach (string k in DeviceKeys)
                    {
                        JoyDevice md = JoyMonitor.GetDevice(k);
                        if (md == null) continue;
                        if (shown > 0) { g.DrawLine(sep, pad, my, Width - pad, my); my += 12; }
                        my = DrawSection(g, md, pad, my, Width - 2 * pad, small, bold, ink, muted) + 12;
                        shown++;
                    }
                }
                if (shown == 0) { g.DrawString("None of this profile's controllers are sending input right now.", Font, muted, pad, my); my += 30; }
                int mneed = my + pad;
                if (Math.Abs(Height - mneed) > 2) Height = mneed;
                return;
            }
            if (d == null)
            {
                g.DrawString(EmptyText, Font, muted, pad, pad);
                if (Height != 80) Height = 80;
                return;
            }
            int y = pad;
            g.DrawString(d.Name + (d.Connected ? "" : "   (disconnected)"), bold, ink, pad, y);
            y += 24;
            string info = (d.IsXInput ? "XInput slot " + (d.XIndex + 1) : "VID " + d.Vid.ToString("X4") + "   PID " + d.Pid.ToString("X4"))
                + (d.Connection.Length > 0 ? "     |     " + d.Connection : "") + (d.Battery.Trim().Length > 0 ? ", " + d.Battery : "")
                + "     |     " + Math.Round(d.Hz) + " reports/s"
                + "     |     " + d.Axes.Count + " axes, " + d.Buttons.Length + " buttons, " + d.Hats.Count + " hat(s)";
            g.DrawString(info, small, muted, pad, y);
            y += 30;
            int top = y;

            // Left column: stick plots and hats
            int plot = 150, leftW = 0, ly = top;
            JoyAxis ax1 = Find(d, "X", "Left X"), ay1 = Find(d, "Y", "Left Y");
            JoyAxis ax2 = Find(d, "Rx", "Right X"), ay2 = Find(d, "Ry", "Right Y");
            if (ax2 == null || ay2 == null) { ax2 = Find(d, "Z", null); ay2 = Find(d, "Rz", null); }
            if (ax1 != null && ay1 != null) { DrawPlot(g, new Rectangle(pad, ly + 16, plot, plot), ax1, ay1, trail1, d.IsXInput, small); ly += plot + 34; leftW = plot; }
            if (ax2 != null && ay2 != null) { DrawPlot(g, new Rectangle(pad, ly + 16, plot, plot), ax2, ay2, trail2, d.IsXInput, small); ly += plot + 34; leftW = plot; }
            for (int h = 0; h < d.HatAngles.Length; h++)
            {
                Rectangle hr = new Rectangle(pad + (h % 2) * 80, ly + 16 + (h / 2) * 104, 64, 64);
                DrawHat(g, hr, d.HatAngles[h], d.IsXInput ? "D-pad" : "Hat " + (h + 1), small);
            }
            if (d.HatAngles.Length > 0) { ly += ((d.HatAngles.Length + 1) / 2) * 104 + 8; leftW = Math.Max(leftW, d.HatAngles.Length > 1 ? 144 : 64); }
            int x0 = leftW > 0 ? pad + leftW + 30 : pad;

            // Axis bars
            int ry = top;
            int labelW = 92, textW = 300;
            int barW = Math.Max(120, Width - x0 - labelW - textW - pad);
            g.DrawString("Axes  (shaded = range reached, jitter = movement in the last 0.6 s; hands off should be near 0)", small, muted, x0, ry);
            ry += 20;
            using (SolidBrush track = new SolidBrush(IdleFill))
            using (SolidBrush range = new SolidBrush(RangeFill))
            using (SolidBrush fill = new SolidBrush(Accent))
            using (Pen center = new Pen(CenterLine))
            {
                foreach (JoyAxis a in d.Axes)
                {
                    DrawAxisRow(g, a, x0, ry, labelW, barW, false, small, ink, muted, track, range, fill, center);
                    ry += 28;
                }
            }
            if (d.Axes.Count == 0) { g.DrawString("This controller reports no axes.", small, muted, x0, ry); ry += 20; }
            ry += 12;

            // Button grid
            if (d.Buttons.Length > 0)
            {
                g.DrawString("Buttons  (solid green = held now, pale green = pressed at least once since you opened this or clicked Reset)", small, muted, x0, ry);
                ry += 20;
                int cell = 36;
                int cols = Math.Max(1, (Width - x0 - pad) / cell);
                StringFormat sf = new StringFormat();
                sf.Alignment = StringAlignment.Center; sf.LineAlignment = StringAlignment.Center;
                using (SolidBrush on = new SolidBrush(Accent))
                using (SolidBrush tested = new SolidBrush(TestedFill))
                using (SolidBrush idle = new SolidBrush(IdleFill))
                using (Pen edge = new Pen(Edge))
                {
                    for (int i = 0; i < d.Buttons.Length; i++)
                    {
                        Rectangle r = new Rectangle(x0 + (i % cols) * cell, ry + (i / cols) * cell, cell - 5, cell - 5);
                        g.FillRectangle(d.Buttons[i] ? on : (d.Tested[i] ? tested : idle), r);
                        g.DrawRectangle(edge, r);
                        g.DrawString(d.ButtonNames[i], small, d.Buttons[i] ? Brushes.White : ink, r, sf);
                    }
                }
                sf.Dispose();
                int tested2 = 0;
                foreach (bool t in d.Tested) { if (t) tested2++; }
                ry += ((d.Buttons.Length + cols - 1) / cols) * cell + 4;
                g.DrawString(tested2 + " of " + d.Buttons.Length + " buttons tested", small, muted, x0, ry);
                ry += 20;
            }
            int need = Math.Max(ly, ry) + pad;
            if (Math.Abs(Height - need) > 2) Height = need;
        }
    }
}
'@

$script:JoyAvailable = $false
$script:JoyError = ''
try {
    [void](Import-CachedType 'JoySource' $script:JoySource @('System.Windows.Forms', 'System.Drawing') 'JoyMonitor')
    $script:JoyAvailable = $true
} catch {
    $script:JoyError = ($_.Exception.Message -split "`n" | Select-Object -First 6) -join ' '
}

# ---------- Joystick ID probe (winmm): which of the 16 joystick IDs Windows can actually use ----------
# Like the DirectInput check, this runs only in the helper process (Invoke-DiHelper), never inside the app.
$script:JoyIdApiOk = $true
$script:JoyIdProbeSource = @'
using System;
using System.Runtime.InteropServices;

public static class JoyIdProbe
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct JOYCAPS
    {
        public ushort wMid; public ushort wPid;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szPname;
        public uint wXmin, wXmax, wYmin, wYmax, wZmin, wZmax, wNumButtons, wPeriodMin, wPeriodMax;
        public uint wRmin, wRmax, wUmin, wUmax, wVmin, wVmax, wCaps, wMaxAxes, wNumAxes, wMaxButtons;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szRegKey;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szOEMVxD;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct JOYINFOEX
    {
        public uint dwSize, dwFlags, dwXpos, dwYpos, dwZpos, dwRpos, dwUpos, dwVpos, dwButtons, dwButtonNumber, dwPOV, dwReserved1, dwReserved2;
    }

    [DllImport("winmm.dll", CharSet = CharSet.Unicode)] static extern int joyGetDevCapsW(int id, ref JOYCAPS caps, int size);
    [DllImport("winmm.dll")] static extern int joyGetPosEx(int id, ref JOYINFOEX info);
    [DllImport("winmm.dll")] static extern int joyConfigChanged(int flags);

    // Result: 0 = working, 165 = no usable device at this ID, 167 = unplugged
    public static int Probe(int id, out int vid, out int pid, out int axes, out int buttons)
    {
        vid = 0; pid = 0; axes = 0; buttons = 0;
        JOYINFOEX info = new JOYINFOEX();
        info.dwSize = (uint)Marshal.SizeOf(typeof(JOYINFOEX));
        info.dwFlags = 255;
        int r = joyGetPosEx(id, ref info);
        JOYCAPS caps = new JOYCAPS();
        if (joyGetDevCapsW(id, ref caps, Marshal.SizeOf(typeof(JOYCAPS))) == 0)
        {
            vid = caps.wMid; pid = caps.wPid; axes = (int)caps.wNumAxes; buttons = (int)caps.wNumButtons;
        }
        return r;
    }

    // Tells winmm / DirectInput the joystick table changed
    public static void NotifyChanged()
    {
        try { joyConfigChanged(0); } catch { }
    }
}
'@

# ---------- DirectInput enumeration + HID open test (what games actually see) ----------
# This C# is NOT loaded into the app. A DirectInput driver fault would kill the whole process with no error,
# so it runs in a short-lived helper process (Invoke-DiHelper) and only its text output comes back.
$script:DiProbeSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

[ComImport, Guid("BF798031-483A-4DA2-AA99-5D64ED369700"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IDirectInput8WMin
{
    [PreserveSig] int CreateDevice(ref Guid rguid, out IntPtr dev, IntPtr outer);
    [PreserveSig] int EnumDevices(int devType, [MarshalAs(UnmanagedType.FunctionPtr)] DiEnumCallback cb, IntPtr pvRef, int flags);
    [PreserveSig] int GetDeviceStatus(ref Guid rguid);
}

[UnmanagedFunctionPointer(CallingConvention.StdCall)]
public delegate int DiEnumCallback(IntPtr lpddi, IntPtr pvRef);

public class DiDeviceInfo
{
    public string Name;
    public string Product;
    public string Instance;
    public int Vid;
    public int Pid;
    public int UsagePage;
    public int Usage;
    public int DevType;
}

public static class DiProbe
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DIDEVICEINSTANCEW
    {
        public int dwSize;
        public Guid guidInstance;
        public Guid guidProduct;
        public int dwDevType;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string tszInstanceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string tszProductName;
        public Guid guidFFDriver;
        public ushort wUsagePage;
        public ushort wUsage;
    }

    [DllImport("dinput8.dll")]
    static extern int DirectInput8Create(IntPtr hinst, int version, ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv, IntPtr outer);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string path, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

    public static string LastError = "";
    static List<DiDeviceInfo> found;

    static int OnDevice(IntPtr p, IntPtr r)
    {
        DIDEVICEINSTANCEW d = (DIDEVICEINSTANCEW)Marshal.PtrToStructure(p, typeof(DIDEVICEINSTANCEW));
        DiDeviceInfo i = new DiDeviceInfo();
        i.Name = d.tszInstanceName; i.Product = d.tszProductName; i.Instance = d.guidInstance.ToString();
        byte[] b = d.guidProduct.ToByteArray();
        i.Vid = b[0] | (b[1] << 8); i.Pid = b[2] | (b[3] << 8);
        i.UsagePage = d.wUsagePage; i.Usage = d.wUsage; i.DevType = d.dwDevType;
        found.Add(i);
        return 1;
    }

    // Game controllers DirectInput can see right now (DI8DEVCLASS_GAMECTRL, attached only)
    public static DiDeviceInfo[] Enumerate() { return Enumerate(1); }

    // flags: 1 = DIEDFL_ATTACHEDONLY, 0 = every device DirectInput knows (attached or not)
    public static DiDeviceInfo[] Enumerate(int flags)
    {
        found = new List<DiDeviceInfo>();
        LastError = "";
        try
        {
            Guid iid = new Guid("BF798031-483A-4DA2-AA99-5D64ED369700");
            object o;
            int hr = DirectInput8Create(GetModuleHandle(IntPtr.Zero), 0x0800, ref iid, out o, IntPtr.Zero);
            if (hr != 0 || o == null) { LastError = "DirectInput8Create failed: 0x" + hr.ToString("X8"); return found.ToArray(); }
            IDirectInput8WMin di = (IDirectInput8WMin)o;
            DiEnumCallback cb = new DiEnumCallback(OnDevice);
            hr = di.EnumDevices(4, cb, IntPtr.Zero, flags);
            GC.KeepAlive(cb);
            if (hr != 0) LastError = "EnumDevices failed: 0x" + hr.ToString("X8");
            Marshal.ReleaseComObject(o);
        }
        catch (Exception ex) { LastError = ex.Message; }
        return found.ToArray();
    }

    [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(IntPtr h, out IntPtr pp);
    [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr pp);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr pp, IntPtr caps);
    [DllImport("hid.dll")] static extern int HidP_GetButtonCaps(int type, IntPtr caps, ref ushort len, IntPtr pp);
    [DllImport("hid.dll")] static extern int HidP_GetValueCaps(int type, IntPtr caps, ref ushort len, IntPtr pp);

    // "page:usage|buttons|axis,axis,..." (axis = page:usage) or "ERR..." - how the device describes itself
    public static string ReadCaps(string path)
    {
        IntPtr h = CreateFileW(path, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return "ERR open " + Marshal.GetLastWin32Error();
        IntPtr pp = IntPtr.Zero;
        IntPtr buf = Marshal.AllocHGlobal(64);
        try
        {
            if (!HidD_GetPreparsedData(h, out pp)) return "ERR preparsed " + Marshal.GetLastWin32Error();
            HidP_GetCaps(pp, buf);
            int usage = (ushort)Marshal.ReadInt16(buf, 0);
            int page = (ushort)Marshal.ReadInt16(buf, 2);
            int nBtnCaps = (ushort)Marshal.ReadInt16(buf, 46);
            int nValCaps = (ushort)Marshal.ReadInt16(buf, 48);
            int buttons = 0;
            System.Text.StringBuilder axes = new System.Text.StringBuilder();
            if (nBtnCaps > 0)
            {
                ushort n = (ushort)nBtnCaps;
                IntPtr bc = Marshal.AllocHGlobal(72 * n);
                try
                {
                    if (HidP_GetButtonCaps(0, bc, ref n, pp) == 0x110000)
                        for (int i = 0; i < n; i++)
                        {
                            IntPtr c = new IntPtr(bc.ToInt64() + 72 * i);
                            bool range = Marshal.ReadByte(c, 12) != 0;
                            int lo = (ushort)Marshal.ReadInt16(c, 56), hi = (ushort)Marshal.ReadInt16(c, 58);
                            buttons += range ? (hi - lo + 1) : 1;
                        }
                }
                finally { Marshal.FreeHGlobal(bc); }
            }
            if (nValCaps > 0)
            {
                ushort n = (ushort)nValCaps;
                IntPtr vc = Marshal.AllocHGlobal(72 * n);
                try
                {
                    if (HidP_GetValueCaps(0, vc, ref n, pp) == 0x110000)
                        for (int i = 0; i < n; i++)
                        {
                            IntPtr c = new IntPtr(vc.ToInt64() + 72 * i);
                            int vp = (ushort)Marshal.ReadInt16(c, 0);
                            bool range = Marshal.ReadByte(c, 12) != 0;
                            int lo = (ushort)Marshal.ReadInt16(c, 56), hi = range ? (ushort)Marshal.ReadInt16(c, 58) : lo;
                            int bits = (ushort)Marshal.ReadInt16(c, 18);
                            for (int u = lo; u <= hi && u - lo < 32; u++)
                            {
                                if (axes.Length > 0) axes.Append(",");
                                axes.Append(vp.ToString("X2") + ":" + u.ToString("X2") + "/" + bits);
                            }
                        }
                }
                finally { Marshal.FreeHGlobal(vc); }
            }
            return page.ToString("X2") + ":" + usage.ToString("X2") + "|" + buttons + "|" + axes.ToString();
        }
        finally
        {
            if (pp != IntPtr.Zero) HidD_FreePreparsedData(pp);
            Marshal.FreeHGlobal(buf);
            CloseHandle(h);
        }
    }

    // 0 = opened fine; 5 = access denied (hidden / filtered); 32 = another program has it open exclusively; 2/3 = not found
    public static int TryOpen(string path, bool readWrite)
    {
        uint access = readWrite ? 0xC0000000u : 0u;
        IntPtr h = CreateFileW(path, access, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return Marshal.GetLastWin32Error();
        CloseHandle(h);
        return 0;
    }
}
'@

# ---------- USB tree (cfgmgr32): which controller, hub and port every device is plugged into ----------
$script:UsbTreeOk = $false
try {
    $script:SrcDevTree = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class DevNodeInfo
{
    public string Id;
    public string ParentId;
    public string Desc;
    public string Friendly;
    public string Location;
    public string Service;
    public int Depth;
    public int Problem;
}

public static class DevTree
{
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Locate_DevNodeW(out uint dn, string id, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_Child(out uint child, uint dn, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_Sibling(out uint sib, uint dn, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Get_Device_IDW(uint dn, StringBuilder buf, int len, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Get_DevNode_Registry_PropertyW(uint dn, uint prop, IntPtr type, byte[] buf, ref uint len, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_DevNode_Status(out uint status, out uint problem, uint dn, uint flags);

    static string Id(uint dn)
    {
        StringBuilder sb = new StringBuilder(512);
        return CM_Get_Device_IDW(dn, sb, sb.Capacity, 0) == 0 ? sb.ToString() : "";
    }

    static string Prop(uint dn, uint prop)
    {
        uint len = 0;
        CM_Get_DevNode_Registry_PropertyW(dn, prop, IntPtr.Zero, null, ref len, 0);
        if (len == 0) return "";
        byte[] buf = new byte[len];
        if (CM_Get_DevNode_Registry_PropertyW(dn, prop, IntPtr.Zero, buf, ref len, 0) != 0) return "";
        string s = Encoding.Unicode.GetString(buf, 0, (int)len);
        int z = s.IndexOf('\0');
        return z >= 0 ? s.Substring(0, z) : s;
    }

    // Every present device node in the system, parents before children
    public static DevNodeInfo[] Walk()
    {
        List<DevNodeInfo> list = new List<DevNodeInfo>();
        uint root;
        if (CM_Locate_DevNodeW(out root, null, 0) != 0) return list.ToArray();
        Stack<KeyValuePair<uint, int>> stack = new Stack<KeyValuePair<uint, int>>();
        Dictionary<uint, string> ids = new Dictionary<uint, string>();
        stack.Push(new KeyValuePair<uint, int>(root, 0));
        Dictionary<uint, uint> parentOf = new Dictionary<uint, uint>();
        while (stack.Count > 0 && list.Count < 20000)
        {
            KeyValuePair<uint, int> cur = stack.Pop();
            uint dn = cur.Key;
            DevNodeInfo n = new DevNodeInfo();
            n.Id = Id(dn);
            ids[dn] = n.Id;
            uint p;
            n.ParentId = parentOf.TryGetValue(dn, out p) && ids.ContainsKey(p) ? ids[p] : "";
            n.Desc = Prop(dn, 0x1);       // CM_DRP_DEVICEDESC
            n.Friendly = Prop(dn, 0xD);   // CM_DRP_FRIENDLYNAME
            n.Location = Prop(dn, 0xE);   // CM_DRP_LOCATION_INFORMATION
            n.Service = Prop(dn, 0x5);    // CM_DRP_SERVICE
            n.Depth = cur.Value;
            uint st, prob;
            n.Problem = CM_Get_DevNode_Status(out st, out prob, dn, 0) == 0 ? (int)prob : -1;
            list.Add(n);
            // children, pushed in reverse so they come out in order
            List<uint> kids = new List<uint>();
            uint c;
            if (CM_Get_Child(out c, dn, 0) == 0)
            {
                kids.Add(c);
                uint s;
                while (CM_Get_Sibling(out s, c, 0) == 0) { kids.Add(s); c = s; }
            }
            for (int i = kids.Count - 1; i >= 0; i--) { parentOf[kids[i]] = dn; stack.Push(new KeyValuePair<uint, int>(kids[i], cur.Value + 1)); }
        }
        return list.ToArray();
    }
}
'@
    [void](Import-CachedType 'DevTree' $script:SrcDevTree @() 'DevTree')
    $script:UsbTreeOk = $true
} catch {
    $script:UsbTreeError = $_.Exception.Message
}

# ---------- Process start/stop events (so the poller only works when something actually changed) ----------
$script:ProcWatchSource = @'
using System;
using System.Management;
using System.Runtime.InteropServices;

public static class ProcWatch
{
    static volatile bool dirty = true;
    static ManagementEventWatcher startW, stopW;

    public static string LastError = "";
    public static string Mode = "";

    // WMI event subscriptions are set up on an MTA thread (the UI thread is STA, where this can fail)
    public static bool Start()
    {
        bool ok = false;
        System.Threading.Thread t = new System.Threading.Thread(delegate ()
        {
            ok = TryStart("SELECT ProcessName FROM Win32_ProcessStartTrace", "SELECT ProcessName FROM Win32_ProcessStopTrace", "process trace events");
            if (!ok)
            {
                string first = LastError;
                // Fallback: WMI checks for new/ended processes itself every 2 s (still far cheaper than scanning from PowerShell)
                ok = TryStart("SELECT * FROM __InstanceCreationEvent WITHIN 2 WHERE TargetInstance ISA 'Win32_Process'",
                              "SELECT * FROM __InstanceDeletionEvent WITHIN 2 WHERE TargetInstance ISA 'Win32_Process'", "WMI process events (2 s)");
                if (!ok) LastError = first + " | fallback: " + LastError;
            }
        });
        t.SetApartmentState(System.Threading.ApartmentState.MTA);
        t.IsBackground = true;
        t.Start();
        t.Join(15000);
        return ok;
    }

    static bool TryStart(string startQuery, string stopQuery, string mode)
    {
        try
        {
            startW = new ManagementEventWatcher(new ManagementScope(@"\\.\root\cimv2"), new WqlEventQuery(startQuery));
            stopW = new ManagementEventWatcher(new ManagementScope(@"\\.\root\cimv2"), new WqlEventQuery(stopQuery));
            startW.EventArrived += OnEvent;
            stopW.EventArrived += OnEvent;
            startW.Start();
            stopW.Start();
            Mode = mode;
            return true;
        }
        catch (Exception ex) { LastError = ex.GetType().Name + ": " + ex.Message; Stop(); return false; }
    }

    static void OnEvent(object sender, EventArrivedEventArgs e) { dirty = true; }

    // True once after any process started or stopped
    public static bool TakeDirty() { bool d = dirty; dirty = false; return d; }

    public static void Stop()
    {
        try { if (startW != null) { startW.Stop(); startW.Dispose(); } } catch { }
        try { if (stopW != null) { stopW.Stop(); stopW.Dispose(); } } catch { }
        startW = null; stopW = null;
    }

    [DllImport("psapi.dll")] static extern bool EmptyWorkingSet(IntPtr hProcess);

    // Hands unused memory back to Windows (used when the manager window is closed to the tray)
    public static void TrimMemory()
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        try { EmptyWorkingSet(System.Diagnostics.Process.GetCurrentProcess().Handle); } catch { }
    }
}
'@
$script:ProcWatchOk = $false
try {
    [void](Import-CachedType 'ProcWatch' $script:ProcWatchSource @('System.Management') 'ProcWatch')
    $script:ProcWatchLoaded = $true
} catch { $script:ProcWatchLoaded = $false }
$script:LastFullPoll = [DateTime]::MinValue
$script:PollHeartbeatSec = 15

# ---------- Input activity watcher (raw input from every keyboard, mouse, controller and media-key device) ----------
$script:InputActivitySource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

public class InputActivity : NativeWindow
{
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTDEVICE { public ushort usUsagePage; public ushort usUsage; public uint dwFlags; public IntPtr hwndTarget; }
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTHEADER { public uint dwType; public uint dwSize; public IntPtr hDevice; public IntPtr wParam; }
    [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RAWINPUTDEVICE[] devices, uint count, uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr hRawInput, uint command, out RAWINPUTHEADER data, ref uint size, uint headerSize);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint GetRawInputDeviceInfo(IntPtr hDevice, uint command, StringBuilder data, ref uint size);
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO info);

    static readonly ushort[,] Usages = { { 1, 1 }, { 1, 2 }, { 1, 4 }, { 1, 5 }, { 1, 6 }, { 1, 7 }, { 1, 8 }, { 0x0C, 1 } };
    readonly Dictionary<IntPtr, string> names = new Dictionary<IntPtr, string>();
    readonly Dictionary<string, int> counts = new Dictionary<string, int>();
    readonly Dictionary<string, int> lastTick = new Dictionary<string, int>();
    readonly Dictionary<string, uint> types = new Dictionary<string, uint>();
    public string LastError = "";

    public bool Start()
    {
        CreateHandle(new CreateParams());
        int n = Usages.GetLength(0);
        RAWINPUTDEVICE[] devs = new RAWINPUTDEVICE[n];
        for (int i = 0; i < n; i++) { devs[i].usUsagePage = Usages[i, 0]; devs[i].usUsage = Usages[i, 1]; devs[i].dwFlags = 0x100; devs[i].hwndTarget = Handle; }
        if (!RegisterRawInputDevices(devs, (uint)n, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE)))) { LastError = "RegisterRawInputDevices failed: " + Marshal.GetLastWin32Error(); return false; }
        return true;
    }

    public void Stop()
    {
        int n = Usages.GetLength(0);
        RAWINPUTDEVICE[] devs = new RAWINPUTDEVICE[n];
        for (int i = 0; i < n; i++) { devs[i].usUsagePage = Usages[i, 0]; devs[i].usUsage = Usages[i, 1]; devs[i].dwFlags = 0x1; devs[i].hwndTarget = IntPtr.Zero; }
        RegisterRawInputDevices(devs, (uint)n, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE)));
        if (Handle != IntPtr.Zero) DestroyHandle();
    }

    string NameOf(IntPtr h)
    {
        if (h == IntPtr.Zero) return "";   // injected by software (SendInput): JoyToKey, Steam Input, macro tools...
        string s;
        if (names.TryGetValue(h, out s)) return s;
        uint size = 0;
        GetRawInputDeviceInfo(h, 0x20000007, null, ref size);
        StringBuilder sb = new StringBuilder((int)size + 2);
        GetRawInputDeviceInfo(h, 0x20000007, sb, ref size);
        s = sb.ToString();
        names[h] = s;
        return s;
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == 0x00FF)
        {
            RAWINPUTHEADER hdr;
            uint size = (uint)Marshal.SizeOf(typeof(RAWINPUTHEADER));
            if (GetRawInputData(m.LParam, 0x10000005, out hdr, ref size, (uint)Marshal.SizeOf(typeof(RAWINPUTHEADER))) != unchecked((uint)-1))
            {
                string key = NameOf(hdr.hDevice);
                int c;
                counts.TryGetValue(key, out c);
                counts[key] = c + 1;
                lastTick[key] = Environment.TickCount;
                types[key] = hdr.dwType;
            }
        }
        base.WndProc(ref m);
    }

    // "type|count|msAgo|devicePath" (type 0 = mouse, 1 = keyboard, 2 = other HID; empty path = input from software)
    public string[] Results()
    {
        List<string> list = new List<string>();
        int now = Environment.TickCount;
        foreach (KeyValuePair<string, int> kv in counts)
            list.Add(types[kv.Key] + "|" + kv.Value + "|" + (now - lastTick[kv.Key]) + "|" + kv.Key);
        return list.ToArray();
    }

    // Milliseconds since Windows last counted user input (what the sleep timer uses)
    public static long IdleMs()
    {
        LASTINPUTINFO li = new LASTINPUTINFO();
        li.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref li)) return -1;
        return (long)(uint)(Environment.TickCount - (int)li.dwTime);
    }
}
'@
$script:InputActivityOk = $false
try { [void](Import-CachedType 'InputActivity' $script:InputActivitySource @('System.Windows.Forms') 'InputActivity'); $script:InputActivityOk = $true } catch { $script:InputActivityError = $_.Exception.Message }

# ---------- Audio mirroring engine (WASAPI loopback -> other outputs) and device-format tools ----------
# Captures what the default output plays (loopback) and writes it to other output devices in shared mode.
# Windows converts sample rate / channels per target (AUTOCONVERTPCM); drift is kept in check by dropping or holding
# a few milliseconds. Runs on its own MTA thread with "Pro Audio" scheduling and a 1 ms timer.
$script:AudioMirrorSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

namespace AudioMirrorNs
{
    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumeratorM
    {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDeviceM endpoint);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDeviceM device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceM
    {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        [PreserveSig] int OpenPropertyStore(int access, out IntPtr properties);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }

    [ComImport, Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioClientM
    {
        [PreserveSig] int Initialize(int shareMode, int streamFlags, long bufferDuration, long periodicity, IntPtr format, IntPtr sessionGuid);
        [PreserveSig] int GetBufferSize(out uint frames);
        [PreserveSig] int GetStreamLatency(out long latency);
        [PreserveSig] int GetCurrentPadding(out uint frames);
        [PreserveSig] int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
        [PreserveSig] int GetMixFormat(out IntPtr format);
        [PreserveSig] int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
        [PreserveSig] int Start();
        [PreserveSig] int Stop();
        [PreserveSig] int Reset();
        [PreserveSig] int SetEventHandle(IntPtr handle);
        [PreserveSig] int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    }

    [ComImport, Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioCaptureClientM
    {
        [PreserveSig] int GetBuffer(out IntPtr data, out uint frames, out uint flags, out ulong devicePosition, out ulong qpcPosition);
        [PreserveSig] int ReleaseBuffer(uint frames);
        [PreserveSig] int GetNextPacketSize(out uint frames);
    }

    [ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioRenderClientM
    {
        [PreserveSig] int GetBuffer(uint frames, out IntPtr data);
        [PreserveSig] int ReleaseBuffer(uint frames, uint flags);
    }

    // Endpoint peak meter (what the volume mixer bars show). Reading it opens no audio stream,
    // so it doesn't stop the PC from sleeping.
    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioMeterM
    {
        [PreserveSig] int GetPeakValue(out float peak);
    }

    // Undocumented, long-stable interface behind the Sound control panel (format get/set)
    [ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfigM
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr format);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int useDefault, out IntPtr format);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr endpointFormat, IntPtr mixFormat);
    }

    static class Native
    {
        public static readonly Guid IID_IAudioClient = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
        public static readonly Guid IID_Capture = new Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317");
        public static readonly Guid IID_Render = new Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
        [DllImport("winmm.dll")] public static extern int timeBeginPeriod(int ms);
        [DllImport("winmm.dll")] public static extern int timeEndPeriod(int ms);
        [DllImport("avrt.dll", CharSet = CharSet.Unicode)] public static extern IntPtr AvSetMmThreadCharacteristics(string task, ref int index);
        [DllImport("avrt.dll")] public static extern bool AvRevertMmThreadCharacteristics(IntPtr handle);
        [DllImport("ole32.dll")] public static extern void CoTaskMemFree(IntPtr p);

        public static IMMDeviceEnumeratorM Enumerator()
        {
            return (IMMDeviceEnumeratorM)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")));
        }
        public static object PolicyConfig()
        {
            return Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")));
        }
        public static IAudioClientM Client(IMMDeviceEnumeratorM en, string id, out string deviceId)
        {
            IMMDeviceM dev;
            int hr = string.IsNullOrEmpty(id) ? en.GetDefaultAudioEndpoint(0, 0, out dev) : en.GetDevice(id, out dev);
            if (hr != 0) throw new COMException("Device not found", hr);
            dev.GetId(out deviceId);
            Guid iid = IID_IAudioClient;
            object o;
            hr = dev.Activate(ref iid, 23, IntPtr.Zero, out o);
            if (hr != 0) throw new COMException("Activate failed", hr);
            return (IAudioClientM)o;
        }
        public static IAudioMeterM Meter(IMMDeviceEnumeratorM en, string id)
        {
            try
            {
                IMMDeviceM dev;
                if (en.GetDevice(id, out dev) != 0 || dev == null) return null;
                Guid iid = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
                object o;
                if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return null;
                return (IAudioMeterM)o;
            }
            catch { return null; }
        }
        [StructLayout(LayoutKind.Sequential)] struct LastInput { public uint Size; public uint Time; }
        [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LastInput li);
        // Milliseconds since the last keyboard or mouse input (Windows also counts controller input that resets the idle timer)
        public static uint IdleMs()
        {
            LastInput li = new LastInput(); li.Size = 8;
            if (!GetLastInputInfo(ref li)) return uint.MaxValue;
            return unchecked((uint)Environment.TickCount - li.Time);
        }
        public static void Release(object o)
        {
            try { if (o != null && Marshal.IsComObject(o)) Marshal.FinalReleaseComObject(o); } catch { }
        }
    }

    class Target
    {
        public string Id;
        public int DelayFrames;
        public IAudioClientM Client;
        public IAudioRenderClientM Render;
        public uint BufferFrames;
        public byte[] Ring;
        public int RingStart, RingBytes;
        public string Error = "";
        public bool Alive;
        public int Underruns, Drops;
        public double LatencyMs;
    }

    public static class AudioMirror
    {
        static Thread worker;
        static volatile bool run;
        static readonly object sync = new object();
        static string wantSource = "";
        static string[] wantTargets = new string[0];
        static int[] wantDelays = new int[0];
        static int bufferMs = 15;
        static List<Target> targets = new List<Target>();
        public static string SourceId = "";
        public static string LastError = "";
        public static bool Running { get { return worker != null && worker.IsAlive; } }
        // Seconds of silence before all streams are closed so the PC can sleep (0 = never pause). Can change while running.
        public static volatile int PauseAfterSec = 30;
        static volatile bool paused;
        public static bool Paused { get { return paused && Running; } }

        // sourceId "" = current default output. delaysMs: extra delay per target. buffer: target fill in ms (lower = less delay, more risk of crackle)
        public static void Start(string sourceId, string[] targetIds, int[] delaysMs, int buffer)
        {
            Stop();
            wantSource = sourceId ?? "";
            wantTargets = targetIds ?? new string[0];
            wantDelays = delaysMs ?? new int[0];
            bufferMs = Math.Max(3, Math.Min(100, buffer));
            LastError = "";
            run = true;
            worker = new Thread(Loop);
            worker.IsBackground = true;
            worker.SetApartmentState(ApartmentState.MTA);
            worker.Priority = ThreadPriority.Highest;
            worker.Start();
        }

        public static void Stop()
        {
            run = false;
            Thread t = worker;
            if (t != null && t.IsAlive) t.Join(2000);
            worker = null;
        }

        // Windows' current default output device ID ("" if none)
        public static string DefaultRenderId()
        {
            try
            {
                IMMDeviceEnumeratorM en = Native.Enumerator();
                IMMDeviceM d;
                if (en.GetDefaultAudioEndpoint(0, 0, out d) != 0 || d == null) return "";
                string id;
                d.GetId(out id);
                return id ?? "";
            }
            catch { return ""; }
        }

        // "SRC|id|error" then one "TGT|id|alive|latencyMs|underruns|drops|error" per target
        public static string[] Status()
        {
            List<string> s = new List<string>();
            lock (sync)
            {
                s.Add("SRC|" + SourceId + "|" + LastError + "|" + (Running ? "1" : "0") + "|" + (Paused ? "1" : "0"));
                foreach (Target t in targets)
                    s.Add("TGT|" + t.Id + "|" + (t.Alive ? "1" : "0") + "|" + t.LatencyMs.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + "|" + t.Underruns + "|" + t.Drops + "|" + t.Error);
            }
            return s.ToArray();
        }

        // Runs mirroring sessions. After PauseAfterSec of silence a session closes every stream (nothing then
        // keeps the PC awake) and this waits on the source's peak meter; the first sound reopens everything.
        static void Loop()
        {
            paused = false;
            while (run)
            {
                if (!Session()) break;   // false = stopped or failed
                paused = true;
                IAudioMeterM meter = null;
                try
                {
                    meter = Native.Meter(Native.Enumerator(), SourceId);
                    while (run && meter != null)
                    {
                        float pk;
                        if (meter.GetPeakValue(out pk) != 0 || pk > 0.0001f) break;
                        Thread.Sleep(25);
                    }
                }
                catch { }
                finally { Native.Release(meter); paused = false; }
            }
        }

        // One mirroring session. Returns true when it ended because of silence (the caller then waits for sound).
        static bool Session()
        {
            bool pause = false;
            IAudioMeterM meter = null;
            IAudioCaptureClientM capRef = null;
            List<Target> opened = new List<Target>();
            int mmIndex = 0;
            IntPtr mm = IntPtr.Zero;
            IntPtr fmt = IntPtr.Zero;
            IAudioClientM src = null;
            Native.timeBeginPeriod(1);
            try
            {
                mm = Native.AvSetMmThreadCharacteristics("Pro Audio", ref mmIndex);
                IMMDeviceEnumeratorM en = Native.Enumerator();
                string sid;
                src = Native.Client(en, wantSource, out sid);
                lock (sync) { SourceId = sid; }
                int hr = src.GetMixFormat(out fmt);
                if (hr != 0) throw new COMException("GetMixFormat failed", hr);
                int rate = Marshal.ReadInt32(fmt, 4);
                int block = Marshal.ReadInt16(fmt, 12);
                hr = src.Initialize(0, 0x00020000, 200000, 0, fmt, IntPtr.Zero);   // shared, loopback, 20 ms
                if (hr != 0) throw new COMException("Loopback initialise failed", hr);
                Guid ic = Native.IID_Capture;
                object co;
                src.GetService(ref ic, out co);
                IAudioCaptureClientM cap = (IAudioCaptureClientM)co;
                capRef = cap;

                List<Target> list = new List<Target>();
                for (int i = 0; i < wantTargets.Length; i++)
                {
                    Target t = new Target();
                    t.Id = wantTargets[i];
                    t.DelayFrames = (i < wantDelays.Length ? Math.Max(0, wantDelays[i]) : 0) * rate / 1000;
                    t.Ring = new byte[rate * block * 2];
                    try
                    {
                        string tid;
                        t.Client = Native.Client(en, t.Id, out tid);
                        // shared, AUTOCONVERTPCM | SRC_DEFAULT_QUALITY: Windows converts rate/channels for this device
                        int h = t.Client.Initialize(0, unchecked((int)0x88000000), 400000, 0, fmt, IntPtr.Zero);
                        if (h != 0) throw new COMException("Initialise failed", h);
                        t.Client.GetBufferSize(out t.BufferFrames);
                        Guid ir = Native.IID_Render;
                        object ro;
                        t.Client.GetService(ref ir, out ro);
                        t.Render = (IAudioRenderClientM)ro;
                        t.Client.Start();
                        t.Alive = true;
                    }
                    catch (Exception ex) { t.Error = ex.Message + (ex is COMException ? " (0x" + ((COMException)ex).ErrorCode.ToString("X8") + ")" : ""); t.Alive = false; }
                    list.Add(t);
                }
                lock (sync) { targets = list; }
                opened = list;
                src.Start();
                meter = Native.Meter(en, sid);   // null = can't detect silence, so never pause
                int lastSound = Environment.TickCount;
                int nextCheck = Environment.TickCount;

                int fill = bufferMs * rate / 1000;
                int slack = Math.Max(fill, 20 * rate / 1000);
                while (run)
                {
                    uint packet;
                    hr = cap.GetNextPacketSize(out packet);
                    if (hr != 0) throw new COMException("Source device stopped", hr);
                    while (packet > 0)
                    {
                        IntPtr data; uint frames, flags; ulong p1, p2;
                        hr = cap.GetBuffer(out data, out frames, out flags, out p1, out p2);
                        if (hr != 0) break;
                        int bytes = (int)frames * block;
                        bool silent = (flags & 0x2) != 0;
                        foreach (Target t in list)
                        {
                            if (!t.Alive) continue;
                            Push(t, data, bytes, silent);
                        }
                        cap.ReleaseBuffer(frames);
                        cap.GetNextPacketSize(out packet);
                    }

                    foreach (Target t in list)
                    {
                        if (!t.Alive) continue;
                        try
                        {
                            uint pad;
                            int h = t.Client.GetCurrentPadding(out pad);
                            if (h != 0) throw new COMException("Device stopped", h);
                            int ringFrames = t.RingBytes / block;
                            int hold = t.DelayFrames;
                            // Drift / backlog: never let the queue grow past fill + delay + slack
                            int max = fill + hold + slack;
                            if (ringFrames > max)
                            {
                                int drop = ringFrames - (fill + hold);
                                t.RingStart = (t.RingStart + drop * block) % t.Ring.Length;
                                t.RingBytes -= drop * block;
                                ringFrames -= drop;
                                t.Drops++;
                            }
                            int want = fill - (int)pad;
                            int avail = ringFrames - hold;
                            int n = Math.Min(Math.Min(want, avail), (int)t.BufferFrames - (int)pad);
                            if (pad == 0 && avail <= 0 && ringFrames > 0) t.Underruns++;
                            if (n > 0)
                            {
                                IntPtr dst;
                                h = t.Render.GetBuffer((uint)n, out dst);
                                if (h == 0)
                                {
                                    int bytes = n * block;
                                    int first = Math.Min(bytes, t.Ring.Length - t.RingStart);
                                    Marshal.Copy(t.Ring, t.RingStart, dst, first);
                                    if (bytes > first) Marshal.Copy(t.Ring, 0, new IntPtr(dst.ToInt64() + first), bytes - first);
                                    t.RingStart = (t.RingStart + bytes) % t.Ring.Length;
                                    t.RingBytes -= bytes;
                                    t.Render.ReleaseBuffer((uint)n, 0);
                                    pad += (uint)n;
                                }
                            }
                            t.LatencyMs = (pad + (uint)(t.RingBytes / block)) * 1000.0 / rate;
                        }
                        catch (Exception ex) { t.Alive = false; t.Error = ex.Message; }
                    }
                    int limit = PauseAfterSec;
                    if (limit > 0 && meter != null && unchecked(Environment.TickCount - nextCheck) >= 0)
                    {
                        nextCheck = Environment.TickCount + 200;
                        float pk;
                        if (meter.GetPeakValue(out pk) == 0 && pk > 0.0001f) lastSound = Environment.TickCount;
                        else if (unchecked(Environment.TickCount - lastSound) > limit * 1000 && Native.IdleMs() > (uint)limit * 1000) { pause = true; break; }   // silent AND no keyboard/mouse/controller input
                    }
                    Thread.Sleep(1);
                }
                foreach (Target t in list) { try { if (t.Client != null) t.Client.Stop(); } catch { } t.LatencyMs = 0; }
                src.Stop();
            }
            catch (Exception ex)
            {
                LastError = ex.Message + (ex is COMException ? " (0x" + ((COMException)ex).ErrorCode.ToString("X8") + ")" : "");
            }
            finally
            {
                // Release every stream so Windows drops its "audio stream in use" request
                foreach (Target t in opened) { Native.Release(t.Render); Native.Release(t.Client); t.Render = null; t.Client = null; }
                Native.Release(capRef); Native.Release(src); Native.Release(meter);
                if (fmt != IntPtr.Zero) Native.CoTaskMemFree(fmt);
                if (mm != IntPtr.Zero) Native.AvRevertMmThreadCharacteristics(mm);
                Native.timeEndPeriod(1);
            }
            return pause;
        }

        static void Push(Target t, IntPtr data, int bytes, bool silent)
        {
            if (bytes > t.Ring.Length) return;
            if (t.RingBytes + bytes > t.Ring.Length)
            {
                int drop = t.RingBytes + bytes - t.Ring.Length;
                t.RingStart = (t.RingStart + drop) % t.Ring.Length;
                t.RingBytes -= drop;
                t.Drops++;
            }
            int end = (t.RingStart + t.RingBytes) % t.Ring.Length;
            int first = Math.Min(bytes, t.Ring.Length - end);
            if (silent || data == IntPtr.Zero)
            {
                Array.Clear(t.Ring, end, first);
                if (bytes > first) Array.Clear(t.Ring, 0, bytes - first);
            }
            else
            {
                Marshal.Copy(data, t.Ring, end, first);
                if (bytes > first) Marshal.Copy(new IntPtr(data.ToInt64() + first), t.Ring, 0, bytes - first);
            }
            t.RingBytes += bytes;
        }
    }

    // Reads and sets the shared-mode format of audio devices (what the Sound control panel's "Default Format" does)
    public static class AudioFormatTool
    {
        static byte[] Copy(IntPtr p)
        {
            if (p == IntPtr.Zero) return null;
            int cb = Marshal.ReadInt16(p, 16);
            int tag = Marshal.ReadInt16(p, 0) & 0xFFFF;
            int size = 18 + (tag == 0xFFFE ? Math.Max(22, cb) : cb);
            byte[] b = new byte[size];
            Marshal.Copy(p, b, 0, size);
            return b;
        }

        // "rate|bits|channels" of the device's current format, or "" if unknown
        public static string Describe(string id)
        {
            try
            {
                IPolicyConfigM pc = (IPolicyConfigM)Native.PolicyConfig();
                IntPtr p;
                if (pc.GetDeviceFormat(id, 0, out p) != 0 || p == IntPtr.Zero) return "";
                string r = Marshal.ReadInt32(p, 4) + "|" + Marshal.ReadInt16(p, 14) + "|" + Marshal.ReadInt16(p, 2);
                Native.CoTaskMemFree(p);
                return r;
            }
            catch { return ""; }
        }

        // Base64 of the device format and mix format, for undo
        public static string Backup(string id)
        {
            try
            {
                IPolicyConfigM pc = (IPolicyConfigM)Native.PolicyConfig();
                IntPtr d, m;
                if (pc.GetDeviceFormat(id, 0, out d) != 0) return "";
                if (pc.GetMixFormat(id, out m) != 0) { Native.CoTaskMemFree(d); return ""; }
                string r = Convert.ToBase64String(Copy(d)) + "|" + Convert.ToBase64String(Copy(m));
                Native.CoTaskMemFree(d); Native.CoTaskMemFree(m);
                return r;
            }
            catch { return ""; }
        }

        public static bool Restore(string id, string backup)
        {
            try
            {
                string[] parts = backup.Split('|');
                byte[] d = Convert.FromBase64String(parts[0]), m = Convert.FromBase64String(parts[1]);
                IntPtr pd = Marshal.AllocHGlobal(d.Length), pm = Marshal.AllocHGlobal(m.Length);
                try
                {
                    Marshal.Copy(d, 0, pd, d.Length); Marshal.Copy(m, 0, pm, m.Length);
                    IPolicyConfigM pc = (IPolicyConfigM)Native.PolicyConfig();
                    return pc.SetDeviceFormat(id, pd, pm) == 0;
                }
                finally { Marshal.FreeHGlobal(pd); Marshal.FreeHGlobal(pm); }
            }
            catch { return false; }
        }

        static byte[] Ext(int rate, int channels, int container, int valid, int mask, bool isFloat)
        {
            byte[] b = new byte[40];
            int block = channels * container / 8;
            BitConverter.GetBytes((short)-2).CopyTo(b, 0);            // WAVE_FORMAT_EXTENSIBLE
            BitConverter.GetBytes((short)channels).CopyTo(b, 2);
            BitConverter.GetBytes(rate).CopyTo(b, 4);
            BitConverter.GetBytes(rate * block).CopyTo(b, 8);
            BitConverter.GetBytes((short)block).CopyTo(b, 12);
            BitConverter.GetBytes((short)container).CopyTo(b, 14);
            BitConverter.GetBytes((short)22).CopyTo(b, 16);
            BitConverter.GetBytes((short)valid).CopyTo(b, 18);
            BitConverter.GetBytes(mask).CopyTo(b, 20);
            Guid sub = isFloat ? new Guid("00000003-0000-0010-8000-00aa00389b71") : new Guid("00000001-0000-0010-8000-00aa00389b71");
            sub.ToByteArray().CopyTo(b, 24);
            return b;
        }

        static readonly int[] Rates = { 44100, 48000, 88200, 96000, 176400, 192000 };

        // Formats the device supports natively (exclusive-mode check), as "rate:bits,rate:bits,..."
        // bits is the best of 24 (packed or in 32) and 16 for that rate. "" if it can't be probed.
        public static string Probe(string id)
        {
            try
            {
                IMMDeviceEnumeratorM en = Native.Enumerator();
                string did;
                IAudioClientM ac = Native.Client(en, id, out did);
                IntPtr mix;
                if (ac.GetMixFormat(out mix) != 0) return "";
                int channels = Marshal.ReadInt16(mix, 2);
                int tag = Marshal.ReadInt16(mix, 0) & 0xFFFF;
                int mask = tag == 0xFFFE ? Marshal.ReadInt32(mix, 20) : (channels == 1 ? 0x4 : channels == 2 ? 0x3 : 0);
                Native.CoTaskMemFree(mix);
                int[,] tries = { { 24, 24 }, { 32, 24 }, { 16, 16 } };
                System.Text.StringBuilder sb = new System.Text.StringBuilder();
                foreach (int rate in Rates)
                {
                    for (int i = 0; i < 3; i++)
                    {
                        byte[] dev = Ext(rate, channels, tries[i, 0], tries[i, 1], mask, false);
                        IntPtr p = Marshal.AllocHGlobal(dev.Length);
                        try
                        {
                            Marshal.Copy(dev, 0, p, dev.Length);
                            IntPtr closest;
                            if (ac.IsFormatSupported(1, p, out closest) == 0)
                            {
                                if (sb.Length > 0) sb.Append(',');
                                sb.Append(rate).Append(':').Append(tries[i, 1]);
                                break;
                            }
                        }
                        finally { Marshal.FreeHGlobal(p); }
                    }
                }
                return sb.ToString();
            }
            catch { return ""; }
        }

        public static string SetTo48k(string id) { return SetFormat(id, 48000); }

        // Sets the device to the given rate at the best bit depth it supports natively (24 packed, 24-in-32, then 16).
        // Returns "48000 Hz, 24-bit" style text, or "" if nothing suitable was accepted.
        public static string SetFormat(string id, int rate)
        {
            try
            {
                IMMDeviceEnumeratorM en = Native.Enumerator();
                string did;
                IAudioClientM ac = Native.Client(en, id, out did);
                IntPtr mix;
                if (ac.GetMixFormat(out mix) != 0) return "";
                int channels = Marshal.ReadInt16(mix, 2);
                int tag = Marshal.ReadInt16(mix, 0) & 0xFFFF;
                int mask = tag == 0xFFFE ? Marshal.ReadInt32(mix, 20) : (channels == 1 ? 0x4 : channels == 2 ? 0x3 : 0);
                Native.CoTaskMemFree(mix);
                int[,] tries = { { 24, 24 }, { 32, 24 }, { 16, 16 } };
                for (int i = 0; i < 3; i++)
                {
                    byte[] dev = Ext(rate, channels, tries[i, 0], tries[i, 1], mask, false);
                    IntPtr p = Marshal.AllocHGlobal(dev.Length);
                    Marshal.Copy(dev, 0, p, dev.Length);
                    try
                    {
                        IntPtr closest;
                        if (ac.IsFormatSupported(1, p, out closest) != 0) continue;   // exclusive-mode check = native support
                        byte[] mx = Ext(rate, channels, 32, 32, mask, true);
                        IntPtr pm = Marshal.AllocHGlobal(mx.Length);
                        Marshal.Copy(mx, 0, pm, mx.Length);
                        try
                        {
                            IPolicyConfigM pc = (IPolicyConfigM)Native.PolicyConfig();
                            if (pc.SetDeviceFormat(id, p, pm) == 0) return rate + " Hz, " + tries[i, 1] + "-bit";
                        }
                        finally { Marshal.FreeHGlobal(pm); }
                    }
                    finally { Marshal.FreeHGlobal(p); }
                }
                return "";
            }
            catch { return ""; }
        }
    }
}
'@
$script:AudioMirrorOk = $false
try { [void](Import-CachedType 'AudioMirror' $script:AudioMirrorSource @() 'AudioMirrorNs.AudioMirror'); $script:AudioMirrorOk = $true } catch { $script:AudioMirrorError = $_.Exception.Message }

# ---------- Paths & Logging ----------
$baseDir = if ($script:SourceScriptPath) { Split-Path -Parent $script:SourceScriptPath } else { $script:AppDir }
# Optional custom icon: put RigSwitch.png or RigSwitch.ico next to the script to override the built-in one
$script:BaseIconPng = Join-Path $baseDir 'RigSwitch.png'
$script:BaseIconIco = Join-Path $baseDir 'RigSwitch.ico'
$script:AppIconIco  = Join-Path $script:AppDir 'RigSwitch.ico'   # written from the built-in icon; used by the shortcut

# Built-in RigSwitch icon: a multi-size .ico (16-256 px, PNG frames)
$script:EmbeddedIcoBase64 = 'AAABAAkAEBAAAAEAIABDAgAAlgAAABQUAAABACAA4AIAANkCAAAYGAAAAQAgAFIDAAC5BQAAICAAAAEAIABIBAAACwkAACgoAAABACAAmgUAAFMNAAAwMAAAAQAgAAsHAADtEgAAQEAAAAEAIAAkCAAA+BkAAICAAAABACAAMxAAABwiAAAAAAAAAQAgAPAiAABPMgAAiVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACCklEQVR42o2STUhUURTHf++przGZYgKxBK3GFg0DRdQmEoYCKaE2gkSGRLWKwBYKLqIPCMEWLSKoVURYm6KgTdSybCBopX1hUIsRZ8ZGU8f5aO6dd0+L1ww2voHO6t7D/f3POf9zrf4nUSe7IXPDKBk0Sra5WjAKjBZcJZi/dy8vGA2ukqTRZsJeyF9t6Dhtjxkto0ZJcC3cFuhkYN8QBzpiJDI/WMkuV2CMlqDRdGvbcayep63J2sqhpjYeDcbZFAgBsFL4Rd+tg8wvpLyOtOB6b9O2X9ux8PEqDLB54xaORE7UwrhKttp+M+cKOWpjNZ+thRENtp9hr6aeM5OarsJfZ6d4+f7ZOtgosP3c/l0oMvLwTFXg0r1BioXSOtgosOutqlRSVQFVKvvCoqGxzp6ZX0zzJTGFGCH1M+kLGwWNFbjZauHKyTvEIr0EnOZ/DJyZWCadS/Ap/YGl2SKXbw6Tza96ApXK53pGOLq3D79I5xKcfdFNsZynKxTl4qlhxm5fR7SFXWk73LqbevFtcZpiOQ/A96XPbO/cgWirsgVv5jcfX9cV2N8eoysUBaB31wDxd/GqD1Z0KDhntLRLGfoPnefwnmM0NTggIAYQwIARYSW/xOTkJA8e3/cMV8xZkQst40Yz6vdJ1rrtna2anIw3tO3Ub7XtOKIl7CoJ/g/sKpKi5O5qpnjtD65r7a+OgmdQAAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAACp0lEQVR42pWTTUhUURiGn3PHxkabVIh+sKgIKS2CLCyMdlGLiCKCiBZBUbkopIgW0SJa9COFbYQ2QWUEQZt+oYKi6P9PCUsjpNJE04w2zsy959zztbgz16YZR/rg8n3ncu/De877HgWw9uaUWtHqrBjqrJZia8BqwRphdAYxEs5hN+JazSuM3/jxXKJNBTDnuRiJZn8czMqPMLtsPuIL3f1daM/8DcPqoIsRz/dkRVGgLD9sRskcTq5vZd6UGgA+//jAgdZt9Ax++ReG1UTFqmYnvU3ybfPImpYQBlA1bSFHN7XkgwXvPFnhjHVmMSfO4srl/Fu1c+spicRzYUEvdsYyIJVKoo2bA/SMSyKZzAdDDDhjuem5HtffXc4BXnt6Ee16uTANVoNTKBqnbx3mSdf9EPb4wz1OXT2cV1nwLziFcpZKuTzsuBMCH7TdIZV08yqT9OOME1qskRBofRlTmZgAXFQQpuH9l7cYXwPQ/vl1tjKTVpaGiQFVd6JcMhCMYuPS7aysWk0sWgoCIlAcmYiI4HouIgICI4kRHry8y5UbFzCeDVRqUMuOlUlG2aF1TWxduYdC1f2rg6ZnjQwnB9gwfwfupxhHzhxMK1ajpsQik9hSv4vxqulZI5+G2/mZGOB823HqVtVSOiGONSrblHi0HEc54wJ/Jvqz1sOpASaXVoRn6WQM6Bv6Tnd/17jAjQt2hnNlfC7l3kx6e3pHz3DR/njKaoqtEeZNXUDz7ktUVVYXhHYMvmIw0UeFN4t9Bxvo7OrMuO6qmr3xx9bIqr/vZmXFHCbHysOc4TOaOR8wMPzrN9++fg2VWQNo9UjVNJQs8Y16YTXRnBuQJ2cZNyVrDaLxfKuWR4be6IGKRRNuW19Vi2a6NVL0nzAXrZ76Vm0eGRpp/wNy5t4QXIAHjQAAAABJRU5ErkJggolQTkcNChoKAAAADUlIRFIAAAAYAAAAGAgGAAAA4Hc9+AAAAxlJREFUeNqtlEtsVGUUx3/fnUcfUAsYSGwUaRukgQghihRogAQ1logLVtZ0aUKiYHAFGwxQFvWRKGhkAemuTUhcIA2RotBQ6JRFBayRh33YGBZASOxMp9PS+b5zXMxwOxWm94Z4kpub8937/f45TwOwo7OqfFrsfs3qB+JYplYjYkGdIhbEKWpBrKIu/86fiwW1ijhQq04so+q0PRVPt979mkmzo7Oq/JGzF7Ban/+JZ4TPuqeOvolkelt0Wuz+IHh5pIJdDQdoqHkHRem58xPf/dzC+FSyCFwRy4bSkvJ95u0fFg+Jo7YYPEYJbU3dVD+/gkIbeXCb949tZWoy8zT440iHvHzOi6alae3uJ+AANUvqaN74UXG4A3Fa7QUV9NUX1lPM1i7bUByeiyDiBRU082i8qEB6KjUXHLXgBXXLmRsdRQVOJzrmhKsDL6gVL986z8nur1DUByvK8bOfc+m3rjnhYsEL0+ffnmvh1+FeX6D/z16Onm4JhOdSFHKIkpkxXyA58U8ouFrwQk+oFKRINBRcHXhhx/+P0eu+wMDItVBwtWDeaF2g/4W/vOgVXq9uYF78OVQUFTBqqHtpDSrKrdEBnBUQUIFUOkni+mUG/7ozC64WzLojC7QQ3rxpD3sbDxLxogTZ2NRDuoZP4STL5qXv0dZ+guMdR2eisBAthK+seo1Ptx/GM14o+IedW3iYuQdA++/f8H3Tefr6e7k20J+PxOTm4HHOt9Y1hoIDdA2f8uEAE9lxfhxs462NjT4836YzBY2YGGHNSvbJM5clHi3x4bk2LeiWxM2LoQW2Ve9kXqzC96NejO3Lm+m+cmFWDSJL1scPiM3tpL/vj1JZtpA1NesCBebHK9m89F2MMSxftJq99V/Scy5BW/sJHy4OZ1Z9UjGkTmsLt2L9ii00rHqTirJKVADNPZpvy0IfgWRqjItXfqGn91IhHLVm0Kz8eP4hsXwWtBWfNkQzvpnlS/67ZDnopeLpVnX0/d9wtSTSpZkvIqmr2LLa6Y6oF7NqeVGcVqrNLcFngDvNMiKWY+nSzC7uMvkvBikGqxDxCjsAAAAASUVORK5CYIKJUE5HDQoaCgAAAA1JSERSAAAAIAAAACAIBgAAAHN6evQAAAQPSURBVHjazZddTJtVGMd/LS0dA2mBIoMMtwuJYITFGfBroLjFGRLnt5mJGGNiREm27MLEmBi82S62JUJ0fiy4+RGzaMKmyQJmi0oZzMHcFtSg4jQDceOj0BY2COU95/GipVBaWV+m6HvTc05Oz+//nuf5P+c98B8/loUDmz/PLlcGtRhSrhU5okgSQ9AKRAmiQCtBDOba837FmNdWglYoDBnUihNKW/b17p9ojyvg3m+wOXzuN7Wy1IT/GF7wmuCIMTsnPKbl7dUXJre3tmIAWGcFLAs8NO+l/pyVDVE7cH9TdoVoPInCnQ43O+7bRXnBA4gInp9b2Hv0VUYDI4vDw2voUH9D/+GpDhuAaGoTha9ISuVA9XHyXGsicaxa9yQl+WU8sfcuJoKXrwoXBRaDWqDDCiBKNiS67dVl28lzrUEQfgmcpXf8HIKwOnMtz9yzLSG4KNBCBYANIJztCcW8aNWtAAxO9tHj7wTgOlsGuSvXUpx/W0Jw0YBiVUSAGasFJn0ApCdnkJzkAMCZnAmA/4ovUTiiSJoTYCLbj5z+iM23PEaqzcnmvGoAbFY7IsJnbR8kCg+1Z21oxmqdv3qob65Di8ZmtWOz2tGi2dP0Gp09bQnDRc0TYNbnB7+u59P2xogLDrU28n5LvTl4tADzRcY3MRoR4JvwmoYvCMESKpzM1fPQwubg0SFYQnmdfQMAEUzDJW4ITNT2YHA6IiA4PW0aHhsCkwdLc9dh+oZ+48LgeY52NJmHq3mHUelOl5g+1ZYQ84VzRrqnLLb5OxAPnpHiZlPJFtIc6aGFBNASamtAmDce7gsExv20eL7AO+b9G4GWuR1YX+eUePA7b6xk97MHyEjLSvgT648rvZwb9eByZFPouINtrz9P66mvYuCiYLRn0mKbdUG8NzcL/3a4md0/vIAhMwAUucpoqNtP5dbbGfV6o+BRhShezDcWPxiBj/nGON56DJ9/bFEBH57fGYED/OTvojfYRVXFlhh4lAviJVz6CldkoeGRIfoH+hgaGVpUgD/ojRnzTQ/jTMuIgcecBQuzvfv37yKL3FRQyMNVj1BYULSogFL3pqi+zWpnfVYlZ74/vXgh0gq10Gonf/TwZdeRUKZaLGRluq+aAzWFu6jMfZxUm5P81AJeKW7kTHs37adOxLOjirjg5tq0P0WRt9DnSWLnxYde5qmNz5GTmWvqwnFp+CIfNx3kjXf3MDM9E68WDAQuTuZbAIpq0g5pxdZ/ssjEi3n0HPlkfGjq6dC9wLA2iBJZPjiI8A4Q+i7znp0eyFhnv14UpcsB15q3Lo9MvRcRAFDimjkWSLG7tZbSfx8+uSNcuGMvpzc8mnK3xaBWQzkGuaJIuka4QnFJlLSJsG9ieOok/6fnL+OdbXOP55ItAAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAACgAAAAoCAYAAACM/rhtAAAFYUlEQVR42tWYa2wUVRTHfzNtedoHtYIClSgNj5ZHgEa+FA0+gAQEi/gBoiSQSAwJBEQTjfjBBE1ISEwqigEJgjXEAJaaCG1RWnlbeZfQFmktWKDQ0gdlt93u3Hv8sN3ZXdrtY7YBnGQzZ86dzP5y7v2fc+6Fx/wywg3MykmaJpa5QCw9VjSJWgBL0Bq0ArQgCkQAS6MViAaxAPG9o7SA7Re0EHhWoBX1aF0mXp1butV9tkeAc3KTxmqLzaKMV8UPoUGUD873HOoPsf1/rjv3h9jt72gNKCkwvOaqsl3NV8ICzs5NmimWkSOK+IcJF+RvRBuZV7PvF3UA9EXO+PMRwvn9jWg1vfInzxWAaD+gb1qdwaU/+xJLp69h4sgXEBFK/v2L7UWbKL56tLdwiCJBxMgC5tgRnJWTNE28xmkncJmTl/HhrE2YhhmylrVoPv95LXtO7OgNnG2jjKnXfnGfMwHEMhc4gRsZP5p1r23sAAdgGiYfv7GJ5MTnew0nGgQWAPi+rNV4J2tu7oTFRJsxANR7ajhYvZOD1Tup99QAEB0Vw+vTFvcaDl9aGmcDastIdCKIEQnP2RGraC6hVblpVW4q7pXY/lFDU3oPp0GEpwKAGtOJWptbmmyQIf2GBuwBw2y76X5D7+F8thlQscNUcqQ8nzfTlwGQEjeZ2JhEAIYNTLYBCy/kOYHz3YMi6CjPHS3N41j5IRtm2MDkELiiknyKLuQ5gtMhgA6TsFbCBz8sZX9xdgcV7z2+izVb3nEEJ9pXswMqFu24QrhbXHy6eyU1jTdsuJqGG3yyYyXuVrdzuGBAsSIvX0opG1ApK6LIifZ1RAHAPqitD14RwbV/11ax1sF9mrPC3wEwEjjd3mfaa9Dqg35OAlEUfwSdwj0okr5omVraWmzAVk9LZHAadOgajLyf2334O0QEESG7YFtEcMERjPbnQSJsNnfmb+HwmXxECdduVUYOp4MA6ZtOmGs3K/skchJU6tpV3D1c+ugMlsxYQcrwVGKiYghRRKhGQvzBdpvVRnnlZbbv28Kpc8e6gDPsRRiY4i7glr+yhrXzP8MwDEd72xvuCo7ezsXlvUda6nT2vZjPhm/W83X2l2HgHogg3UQuErji2gI2lrxLm/YAsP/6t8x8ZhHrV37F6YvFnDp7vFO4kGZBLB12zS2ZsSIE7k7tbaquV/UIzhIvWaVrbTi7Bbu1l+K6Apa/9V6ncP5pDwBKeEGkDE+1P9zmbePAb7/y+5FDVN+s7haw2vU3TW13Ox271HCS1NFp4eE6tFth1NricdsfjY6KJj4ugf79+hMXG9st4BPRCWHHYmMScLW4O4Xr2G5ZhE0lJy4XBnZqpknm3IUsWfQ2cbHx3QImDRjOpMSMDv5+5gAyhs3nj5OF4VNNaD+IDpfnth/IorbpduiW0jR7LJJ1aZuZnDjDfo7vl8RHk7YR5RrElu+zwqca8U1ytK9/M+rQutMkXNd4h6VfzGPz6h8ZPWJMr1Wc2P9pNkzdQ53nFve9DSQPHkPFPxUsen8edXfrwidpbd4JSjO6rKsKUV51mdnr0smY8DLjnp1I/OAEkPbk3P4LtsONNTY1cqmshCMnCvF6rS7gQLSU2Ucf41cMmqoxzzjdffW8fBndl7f2u1LGFFet67wJULrVfRYlBY8LnGgOumpd5wMiAQyvuUoUjY8cTmgwRK22Bek3ynY1X0EbmaJofJRwonTmvVrPVT9XVLDi6i+2VQ1JM3NEGCPKSHnI05pniFrYXOc516ND9FHzB00RWOA7ZTKeRPk6IFFBiVQCB+YEjemgMfug3b93sYKUrYy7oqVMKWO/f839767/AJImnnSvZQbdAAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAG0klEQVR42t2aa2wUVRTH/3dfoQ/a0t1pa1sMUGoCCD5ILT6KqKECanyAGiERn8FEooiJfvABGvxgEI0BRRDjKzUiohAfCBSoYgDRFa2CBaHS2rLQ95Z2Froz5/hhX7OP2S47Ey3eZDNz59zZ+Z25/3vuuXcXOM+LGKzBtI+KXXabUsXEpaRSJgAQAVAAUgEQQEQABW+goN0fPBIFjgBUCthBAPk1bRFpCwJURcgMbmEV3zW8cbozLQeqNxVcBT8vZcb1TGxlAsIflSPnxIDWRgxWNecxNhB07DFtVQYIKhN2CFKX/LHOty8lByavgd0pFawE8QK9L/6X4LU2BvHq4Q55kXst/LoOTF4Du0uSvmLC9CEEr7VtzcuSb9E6YdE64JQKVg5Z+ED9xq6ezNcS9kD1psJKKLSXCcIIvAU23DRhLm6eNBcXFU4EABzx1GOzuwab3TVQFTU9eO0LYFzd9KlvT7QDG6RtzJhuBH6YLQvLb69BxahrEwaGfX/uwqL350I+058+fFBKzZvOzAAAKwDc8FmJU5D6BhNbjMjm+VmrMbV8pm7IK3WORlHuSNTWf5E2PAgAi9FZF2W8efrIgGwBAIvin8rENiPw5dJE3Dh+dhiWmNAqN6JVbgQxha/fdPldKC+6OG14JgAMqxXqNQBgAwBSeSTY2ICtKpsR9bZ/6qhFq3wMAFCSWYYrpOrAoBMC08bPREPTb+nChxhLw1GIwSOMRhtpeHHk7YNwwtcYrp+QG0GI9EJRXokh+ICM2BkJowqE0VDZK3cjEpstyHW4wvVchwsWTcTu6es2BB84WkTEARPi/E+N30dJaIprBspyJqIsZyKmSNHy+qHhO4Pwke+yhRIpo5PUvj934VDrAYwvuQwAkGHLxqQR18RFovrjbuw5tNMQPDMgWDsTmzDDqqqKpz+6H23eE7ph9GR3KxavmQ+K6e1zhddmsZZIDxhPD5rb/8I9r0/DnsM74+C/P1iL2cuq8HfbccPwWhlZwsm4SblNW89JvL19RZwDa7esQEdPm3nwlFBCJiVmHC8fo5pPVI+RkHlZJdREHpgLT/E9YGJKrNsD5sDHjQHShUs/n49zgM2D1zpgC87EYDZxMZJgEMTeZxSe4iYyNm8ldbq/N86B0329psEzIyzTcBg1cxnY0HwQ9X+5I7PvMTf+aPrdPPhYCRGFJGTOGlYhBfNemolbKu8EM7B593oofsU0eKZIKmELRyE2dwEuy/34eMd75spGOwY4wRhIFV6QwOiCcjizC2EV1kjvMYBQW44Aa3UblkDw6FcVtHecwtHmI4F7U4BnFjFRKPRmBoEXbMG8qQvw0PQnIOUWmbrHearDg5U1r+DdjW+BtL2mBx/lQIrwL9+7DrMmzzEF+O/+I9jS8j5a5GPIc0i4rmg2lj2+ApePuwKPLn0grje08AEVJFwP6Mtm3tQFpsHvbfsay39/BH4aCF/b5dmAOaMWYn71s3D/th/r1q/WhddPJZJo/qHpT8SBnB04G7XjkErxDnTitYOPRcGHyqfHV+GXrm+x8N4nIVjowmsfGUwlKGm0GSWNjdP84aMNqNnwIT7/ciMURUnZgf0d2+BT+3TtdZ6NuEAqxpiR5frwrJtOJw6Vw4flxT2ouaUJzIwebw+8vT0pO9Az0J7U3h2052WP0IXnhBNZkjjv6WyJe9CkCZeiX+6H5JSQP8KZsgMlmWOS2kuzxgIAWjwtSeGJdRc08ZOUp7MVh5p+jXpQoVSI22bdgasrqyCESNmBClc1inWcyLBm49YLF+DXQwfgOXkipZ2JwBhQiAebYZd/8vw5D9hExW5x4LlLPkBJZlnU9TyHhKcnrYXLUYwXX302OTwH0jeNhCxdYE6aHuyur8XSdxdjyfxXYLXaDDlRmjUWq6bU4ceO7WiVG5HncKFSmoEMSzaeWrYI3+6tSwofrHeEd6ddlY4SqHz3YNt99Ud/xg7318jOyEFedj6yhmWfk3y0xSKsGJlVjnG5Fcg660Ld7l1Y+MzD2Fb3TSrwYBVrB/r9hwUATHgwJ5/sdIoJNqM7ZukkZoNFmwR1RfjsBV6vt9sCAAff6e1iws7zBB4g1Hq93u6o38hIVZ9jAp8H8MzgF0Pc1tBJ5wGl1XmJvYBJVAxheBBjVV+77+2Ev1IOd8iLWOWtQxWeGVv62uXFWmartuJxg8Zc6V/v89nzmbmCCWKoyCbw5uX7AnsoKfzVYNTsjEpS+QWwuAEM238VbUCohcpLejt9+9P6s0fpnTn54oxSxcQXsiIKBbGNoMkIQ7l57DTPMbbg/hNp7Yi+FwSQKhRmPsWqaBZ22+7elt4u/J/LP+r01cgFXFP5AAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAH60lEQVR42u2bf0xb1xXHv9c2Tkgg5odNmvAjLAwSSksgga4sJUALGcuPJVtIpKqrpqmpNmlJo25VVqSm65Sp0aSuIk3UKhGdNqlqtvBjCcrWdEHQJkqrSIWQ3zXpNGMMbbBN+BWDDe+e/QGYwHvPPGPey6C5f11fH713P+fdc+45574HPGzf7saUCpaeNK8SGNtORCXgiCeORCIsBgeIAOKEiT6AsbGJPkA0JjMmh7Ex4pCWG7/WfXJ+GU73yeMeONqJUwdxdo4Dp6zv9VtnRQEl1eYcxnR/JE5Pj06ApgA8cPix69KUOeEzcLbf+n7/xRkpYN0xhJnN5sME9kviYHMMflyOOKd3TUbPy03HMaxYAT84mRADg7eGCIUTk5xz8PfJ8UafYNxh/7D37lRWndSTh8FbPX/gCUSsyEAjpzN2wjitAsxm82EiFM0feD9Hvke36E8BTaC0JjaXQ3dJTZt/JDIJO9fuRl5KMZZHrQAAdHTbcPF2PaouVaKju2324SfmThws117laZJUwMYaSwPx0ac/2/DgDD99Yh9+saEcYXqjpOP1jXjx7rk38ZdPK9SAH5Nh9W21npLxe+rHO8W1seng7C21nvxLhQex+6n90Ov0sluSXmfAk6lFCA9bjM+sDSrAAyCsjEnT/63HKrgn+4AR3Ta14Au+uwXPfW+P4ujsZwUvoShjsxrwIA5w6H4k4QSpWA14cIZfFb4uCdo/3IP+4R7J//ZtemPUQmcZHgRwYn4TMPjvyJGkhrdPfyQLK2JTJ8EJNIzPuz6Cc6gDAGAJT8CTllIYWJhfZuXSVVi97HHctF+ZVXgigBEliVYAcSxTY6tbvTRL9HRbey/74QHAOejA7d4WkdyjidmzDj8mEy9aAUSIUGOfX7IwSgTW43OJxnqHxWPRi2NnHX6sHyH2ASoFOb2ebhFY1AKLaMwUZhaNdfe51IAf7YtMQKUI72aneGmnLsmCZWGC/3dceCJSTWJTudZ2WR14mrjHhAmoFN7e6rgCm7MVyZa0iZuyMDy1dCsGRkZ3gAiD2Ez+840Vt9quqgJPJJULqBTbk0B459+/l9zqIgxRkvAA8Fb1AfXg5U1AncSm4foZ/PX8O4oDocqPK9DQ8i/V4EnaBNTN6t4+cwDuPif2lL4Go2GBJLh3eAiHT/8B75+tUBeeJLLBDcdjSYuUdpkpER+/fkNSAUWvPopOl119eA50fjrIpgRC2uTzHd3tsktfK3hJJ6hlMUO2aQUvuQtoWMmR5dcInrjMCtCsjCWnAK3gJU1AwxqebNMKXjYQ0qiAGWgFaAEfwAS0qd4G8gGawJNMJKhZ6VrWBLSBD5ALaFO37+r5WsR+p7tTO3gu4wS1OrQ4dfGESAH/uHBCO3i5XECrE5uKmoMgAravf9YP//bfD2oGT1K5QO6bUaT5cZWWNj+l77wyJRf4NsGDposE5zk8EZPwATOEZ8SwKWcnNq3biYykLMREWgIef4XSBC7AfdeJK63NOFV/EqcbqkGcBw/PJXzAujdMFCx8fMwKVLzwAdIT1zyQF5yutbbgxdeeQ1vHf4OCJwLcNz1s6rlA0PAnXmlETIRZVcg7g3ZU247gC1c9enwuRBnNyDGXoCx5Dx5Py8KZY59g84sFaHPYFMNLVoSyD5gomGV/cv951Z98s7sRh67uxpBwT/RfuD4C5ZmVyI4txNUvL6P05/kQBK4MngNuq4fJRoLTObwfritTHf7OoF0WHgAGhQEcurobXUMOZK7OxtZndiiGJwoQCSrx9ptzdkk7KUFA61dWtH5lhSAIISmg2nZEFv5+JVTbjgAAfrJxl3L4wFXh6be6jKQsyQl9crEBNrsNAODobMfTG4pnrIAvXPVBya1JX6sYXjIdDmafNy2KlpxMR+fEia/ja0dIK6BH4rBUUs7nBADEmGKUw8sGQgqDnJ573ZKTiV8+cd6XsDwxJAVEGS2K5KKNcQAAd49bOby0ApRHeNdszZKTKVxfhPy8DcjPK0DB9wtDUkBO7DPK5MyjZtZyvUkxfGATUBDenvm8SvolJ70eaSmrkJaSBr0+tGiwLHkvwvURAWUWGSJRlrwXAFB7tjrEilAQsf0/L9Xghq1F1W1waXgSyjMrZZWwyBCJ8sxKWBbGo+VGM+rO1s6oIuQPhDL2RfaBI1JpYpNg+Q6qf9eI2CUWVRXRNeTwR4J3fV2INsYh11yCsuS9sCyMh6vbiY3PFsDuaFMOT+jrdXhMkxWwN9JKnNKCyeoSzck4uu8DPLYy+4HkAi03mvHCr5/3h8HKs0P6srdzMH1yHCCQnYC0YFJa+x0btpXnY3PeDmxdvwuZKWthjopTNRt0urvQcr0JNR9Voe5s7Wj4G3RqzOwS6TCrB1FxsPk8EaHuQhXqzldpm8+HcB0S2DmJqjCrnTPFjFCvw0fqRAq4dazvNnE0zHt4Qn2/y9sq+b0AB/0GBD6P4YlxvDopdpn0Xl7z8DfRa8LiQOyJeQgPTjja7/L8OeAXIyaj52Vw3jDf4InYhQGn55VpP5lpOo5hn2AsI06N8wYe1KDzGbYB8InCd6n9tvead2hl3siHg0Nh0cQpFzT+Cc2cg+eccHTAOfi81+v1zOjDyZQfRzw2ohMOgWPLXPP2jOO3vS5P86x8OpuwZUGqXqfbzomVEKdEBiQQH33D/P8AfgCEdiK0E7F6Joyc6nN6b+Nhe9imbf8DWtZfpEHgmEcAAAAASUVORK5CYIKJUE5HDQoaCgAAAA1JSERSAAAAgAAAAIAIBgAAAMM+YcsAAA/6SURBVHja7Z17WFT1use/vzXMDDjAIBeViyFk0t5nB6JyqXYd0kTzVlJWW8tdbvfJtNynOt2wTruj5q6dlSdLy5Na9mjHNC+JSZej5zy2uWgoWFvdKAKCGAPIbQaGYa33/CGYgwOzFswaWIv1Pg/PM7Nmrd9i5vOu3+W9/QBNNNFEE0000WQwCpOz8fQdITcSr0sjCAkEbgwjYRQIQ4ngD0BPBKDjj6jjIiI4HUeXc6jzNHJxLbpcS91c2/W+5HSOy/ZAcP3/9uae5OpaBwHNINSBUAbQaeJRyBM7dHpd02nFKMDkXWFjGc/mE9H9IES6BOsSwqCG3+W7ktO1JKCCY2x7uyB88o8PrIUDTwEILH1n6AwwlglCKvUEVoMvCb6L++aA2GunNjRl/XKXflSAKbtCkkng3gMwwfWPqcH3IPyO4wQi5DOiJac32o72iwLM2R7l16izv0HAYgCcBt+r8DuPCURY6yDr86Wb0eo1BZi6JzSOeLadCPFdv5gG32vwr77ncR66+0s2NxbLrgDpu4enMEHIIkKIBn9AwO98fUmAMKvkk5bDUnhykuDvCrsLgnBQgz/g4ANEQ5nAsq9/yDRVlh7grp3DUwUI3xJg0uAPOPhXn9NCAqWXbBPXEzAJY34uEYI0+AMafufxOjA+tWSrvbjPQ0DaplG+JLBtGnzFwAcIwSTodkTNgV+fFcBotr5JAhI1+IqB33nPeANnWtWnIWDyjtAJjLFcADqlw+eYDglRKbj9hmmIj0pBZFA0Av0ud2qNLfWovFSKwvI8HDqVhePl+RB4XsnwO+8pMODmc5+35EtXAAJL/yIsX+kWPoPOFw8mLcLc5CUYOiRU1IS3zmrBlsNrsS33A9jbWpQK//JrhtzSz1tu6c5s3K0CTN4ZOouB7VEy/Ek3zsZTk1YiLCC8V9bOiw2VWJ31Ir45sUeZ8Duv5dm0st22r1x9R113X370A6bNIEQpET4jhoW/fQHPpr8BkzGg13Zyf99ATP7NPfDV++HI2f+D4PT/KgT+5V4gpuFk+0bRPcCdO8ISOaBAifA5cFg+679w569me9TNnV34BV7Y+gcIgqAs+B3veZ5LqNhrLRK1CuDAHlZqt7/o9pc9Dh8ApiRkYHH6MkXCJwIYEx4WvQzsCOZQ5Jj/+5v/VbYIp4UTn8Gd8XcrDn7H6/tFKUD6jpAblRjJY9D54k8Tl8sbP8cYXrj7dRj1fkqDD0a4LmqWcbRbBSBel6bEdf7vkh7H8MBI2YMoh5kjMPfWxxQFv/M4B91E9woAIUGJRp7fJS8WDVGAgOrWCpxpKsKZpiJUt1ZAIEH09fPTngDjdIqCTwBIoPiu38XHRUcXpzTz7tioVNFGnprWCyioOwSro8F5yacPwriQNIQY3dsMQgKGYWx0MgrO5igG/uXXLM59D0BCjNJs+7ffME00/O+r910DHwCaHfU4/POXqG2tEtXWxJumKww+AFCs+1UAsUClOXbio5JFdfsFdYcgEN/9OcR3nON+OBgbk6Iw+AAIgSIUAP5K8+pFDh0l6ul39eS76glq7e57gZGhMUqDDyIEiLEDGJTm0vU3BroF1tBWI3qSVy/i3AA/s9LgA4BRxBxAgf58D8e/MibyXGXBd+kP5Nx/qYEfzNFsb3TLymwIEa0AZr37c5tsDcqDL1YBlBbJU1F3zi2wUGME/PVB7rt2/VBRS8EyS4ni4Xc/BCgsjKuwPM8tMI5xGBeSBo7pejhH13GO+2j5Y2dzlQefxMYEKiyG79CpLFFde4gxHL8dNtNlTxCgH4rbhs9CsHGEqLa+K9ynOPiu5ks+SocPAo6X56POakGwKcy9EviGY1L4A6ixX0BjW92V+UGIMVzUkw8AtY3VKDx7RPHw3a8CFBK9K/A8thxeK3qSxzEOw3yjMDowHqMD4xHmGykaPgB89PUa8IKgPPiSVgEKC93emrMeF+srZPcGXrxUia0HNygTvuhVgALj9tscrVi9P/OXiB0ZhIiw8rNn0dpmUwX8btzByk3a+ObEHnx06C3ZFGDd/jfwTcFexcInyYYgBWbsvP/1CmQXfuFx+FlHdmDtnpXKhi/JEKTQdC1eEPD81gVY/81fPDIcEBE2HHgbz25YcHnipyL4Pa8CFJyrRwLh/ezX8MyW+X2aGFbVncfS9fOweufL6oBPIjwkt38YQmpK1DTofDH3tsfw9ExpAaN/3fkSPv2fy6lhquj2O15f+N8WJiYsXDVZunZHKzZ9t0by0/9R9hrVwSdxQ4BKU7SlD/7qg987d7BK8vOl81cffOnuYPUUZ+hlBVRVw3fjDlZZZQ4NvhR3sDrLskgeAlQGnyQbggYp/KufFjXDF+EOVlFBJvShF1ALfGnuYJVV49LgS3EHq68UW6+GAJXD78YdrOI6fJ4wBCkYfh/cwYMMfo/LYQXD7507WB0VOPtsCFIhfBHuYBWVX9XgS1gFqLD2bu9XASqCT6KrhKm08LLkVYC64JNkQ9BghQ+VwpfuDlZPyXWb3SqafXNLkzrhS3MHq6ve/pnKk6IVoLji5KCA34M7WH2bLezJ+Uy0Auw5/N/qhC9uEqjOnTY+O7gJJ8uL3ML/e2kRtn27UZXwJbuD1bTNSpvDjj+uvhcny4p6hL/w9XvR5rAPCviAi7Dw5L8EkZr32NH7GPBg2gLMuvUBxEX9GgBw6vxP2Ht4O7Z9u1Hd8AmwHHcOC79WAVYF0SDcYEm1Y37Xay2FbvICNPjqhS9+2zgNvjrhS/cGavDVBJ+ISfEGavDVDr8Hb6AGX5XwRVUJ60f4HNMhMTYVE+OnI/H6VESFjoJ5SBB8dHooUdrbHahvrkf5hXM48mMOsr/fh6M/5oIX+P6BLyY9fPx/mMnb8H31fngo7XH8ftKTCPYPhZql5pIF67evwcad69Da2uJ1+DU/2Xq2A4x/1UzehD91XAaey1iF4UERGExyoboCf177PPYd3OU1+ERA7d9tTObkUHHwGRiWTMvEm49uHnTwASBiWBQ+ePVTZC5aDo7jvAJf1BzAG/A5cPjro5swdVyGaoA2OeqRa/kKeZZsVFiLr2w6EWIMx0jTGKSETUFq2F3w15udytI/Me8ZjBwRjcWvPAKBBK/CdzkEjHvlqiFApm7/qVmvYmH606oA3ya0YnfZeuwsew+29qYezzX5BCIjegnuiX4MBs7X6bM1m1/Hqg9elRc+AbWn3MwBxv27meQe81cv+FgV8OvsF7Gi8BEUNx6XdF1swG/wUsLHCPONdKrM8sfMedh3cLds8EFA7Wkb83ByqLTZ/rOzV6pjNm+vwtP5d0mGDwAlTT/iuSMznPYmYoxh+dNvws84RDb4BI8nh0pb5z98x2KMGBqlim5/xfH5ojaX6kmBVhQ+gjbBfuVYeFgEFty3SD74nk0OlW7kmT/xCVU8/V+UvY+zTSf63M6ZxkLsLf/Q6diieUuhYzp54JPHkkOlm3fHxd6sCiNPk6Meu8rWeay9HaXvovmq7ezCgodhwk0pXoHfzYYR8tj2J8ZPl/zjWG1W5B7NQWXV5WqfESMikZSYDHOgud8UINey3+1sX9J3bG9EnuUAJkU8cOXY1H+egbxjf/M8/L4nh/besZMYmyoZ/q59O1Fafg4OhwMOhwNl50vx5YE9sNqs/aYAeZavPd9mTbbT+6T4VFngiwoKlcurFxU6StqTdjQH9jb7NcftbXbk/ZDbbwpQbj3t+TabndscFRXrFfgSkkP7Bh8AAvwCJf0ond2+K6m4UNFvCnDJXu3xNmvtF53emwPM8sDvXXJo3+H3Oj8ffd0DVBnicr8iOeCT5ORQz8AnAppaGiX9KBEjIrv9LDKi/2wJISK3lZMiwcbhTu8bmhq8At9Ncqjn4IMI5ZYSST9KUmIyjIZr9jqG0eiLlPGp/aYAI01jPN7mdaY4p/fnzp+VBb6EzCDyeBhXwRlpEzdzoBmzZ9yLmOhY6PUG6PUGxETHYvb0DJiGmPpNAVLCpsjeZv6xHHngi3MHyxPD992xfViQvlTSD2MaYsLE2yYNqPE6JWwqTD6BsLY3eqQ9k4/5GgXYfzCr/2oEyRXAWVCch9pGi+InbAH6IGREL/FYe3NilsLk84thy1JbjR+K8vu3RpAc0bs8z2Nj9n+qYtZ+T/QijA5M6HM7YwITMXPkQqdjaze/DYEX+q9GkJyh2x9/vQ4Xas8rXgEMnBEvJWxGqIht5ruTUN8ILEvYBAP3y0T3ws+V2LhtQ//WCJIzbt/e1opVW1+UdXdP7y0Hw7E6+SuMCUyUfG1swE14Y8KXTjuVExEyV/3blUhhb9UI0nU9MCzFmEmATq6kjeLKUzD4GJAUd6vilcDPxx93hM+Bn86EM42FcAh2txO+edc/hyd/tRoB+qFOn7314evY9NkGuZNI7PYmx4oejWr/9KeAWhCC5czY4cDh7SWbMD31PtVY85odDcizHECu5QAqbMWoaa3q6Oo7g0KnIjVsitOEr1N2ffU5Fj2/AIIgyJ1BVNNQaQvrWQGWBpSAECN3uhYDw9KMTDyZ8SIYU5txV5wQEd7d9DZWvvOKN+ADQElDpe16d3OAUm/k6pFAeGfHSix55yFU1VYMOvgVVefx6FNzsfytl70DnwASUCJm38DT3kzUPJC7G3csjceqLctQ01CtevCW2mr8+a1MpM4ci6xv93o3cZThGl/2NX3vrxf7PwaG9f2RpcvAYXxcKiYnzcD4uFREj4iF2T8Ieh+DImG3OdrQ0FiP0ooS5B/Lwf6DWThamCfrOr+naxnwLw1Vtg09KkDc4wFxHKNTWoo2vJuu5Y3/h+dvaLTYz8Cda/3GRf7nGRClwVcRfEJZ48+2UaJ8ARxj2zX4qoIPRrRdtDOItQtbNPjqgd9he/lUtAL8tMF6HIQcDb464IPw/aVqa5F4dzAAEHtNg68K+ACxFehFfCUb8wdTLoBkDb5y4RPhb00WW7eOF64nSyXHaDEIvAZfsfB5HugxIVPX04c1BY6q4LGGEBBSNPiKgw8wtsZqsfVYjIFz67Dwtz4HoECDrzD4QFGTwbrMHV+3CnDmXdh56B4EoU6Drxj4tRzjM1CBlj4rAACUbG4sZiRMEwhWDf6Ah98CRnc3VNvPimErSgEAoHhLSx4Duw8EmwZ/YMInwMYYm91U3fI95Eqzi5nrl8yIZYEQqsEfUE/+JTCaKQW+pB6gU85tbckH428h4JgGf8DA/4FjfJJU+G6Xgd3JpRN8XdAEx8dcuyGAiJJAlxVJg+/9dT4YW9Nkts21n+ct/ZJpHZ0xZBzT0XskIFWD710LHw88YbPYjmEgpNpH3ztkGoiWgXCLBl9exw6IrWi0WA9gINZaiJplimcQ5oNhDiNcp8H3TDAHY/R5O3GfWH+2noBSim1EzTDeAOjSGNFYAuIYEA1CMBH8ARg0+E7XtgFoBrFaIioDwz8Y4Ti18we7hnFpookmmmiiiSaa9FX+H0sJnKv7SFyrAAAAAElFTkSuQmCCiVBORw0KGgoAAAANSUhEUgAAAQAAAAEACAYAAABccqhmAAAit0lEQVR42u3dd2AU1b4H8O/MbjbJ7qaRHpEOCQQEEnoVCUUQFBRBvD7F9/Q+FQvIvRa8z3Jt91qu7Ynl2a4KinRRmqFIDdJLGoQEhfS+Ldky5/0Rwo3oTXazM5OZ2d/3D7NuZmeHzXx+O3NmzjkAhUKhUCgUCoVCoVAoFAqFQqFQKBQKhUKhUCgUrYTTyj/k2pWxCXoPS4EOfTiBT2ZgfcAQDU4wM8aZOCCKMZgAGAAADGCXfl7OpcfsN8+xfy3f8jXs14vgivWx33kOjP3u+3q/LS2Wb7lR7dqWlsuzNt/3d7fld9fN/Pg3Xbn9zI9/05XPMW+2xQkGGwNqANggwAoOVRxDHuOQzwksnwks9/S7tlIqAB0VBm7y2vhUCMJ1gsAmcODHMcY6eYWW8BP+dm3LFethqALDbnDYwTzYnvOe9fQV70wFQNRv+B3QB1fHTGGMn88YywAQ5zNawk/4xcH/m21hDOU88AMThC/jE+1bdz4DNxUAETJlVUKqwHnu4BjuZAwJ7UZL+Am/RPh/532rwbBKYNzn+R9Y9lABaM8h/uq4GxnHnuQYhnq/cxJ+wt/h+H/1HCewgwLPv5j3vmWDEk8RFFUAnnkG/L7+MdPBcc8ASPNt5yT8hF9Z+H/1vhxOMYG9ktTZtlxJpweKKQCT18XMgId7DUBv33dOwk/4FYz/12+WLzC2+MxH9u+oAAC4YWX0VY1B3EucwN3hzR+N8BN+FeNvuY6NvOB5MPfThqKALADp7yMoJib2T4zDUjAYCT/hDxj8/1rOBuD5ML3ttcMfwBUwBSDj26guOqd+BeMwytsdiPATfo3hv/w8Aw7xnGdu/scN5+S2yMv9hlPXx8zUuYKOEn7CT/gvfQszDGGC7mivu8xzNHsEMGclDHWG2Fc4AQ8ygCP8hJ/w/2Y9jAFvRgTb/izXKYEsBWDylngT5xBWQcBUX3Ygwk/4Awj/5XVzQCavD52V93GlRfUFYMrK8E4ICt4IhpGEn/ATfi9vIGLsJ6bnp5/9xFqh2gIwbXViVw/v3gKGZMJP+Am/t+tmzT8KOJ1nytnPGgtUVwAu4d8Dhs6En/ATfp/xN+eCIAhjCpc3nFfNVYAZ3ybFeHTuzYSf8BN+v/ADDJ15jv+h+22meFUUgBnfJhmdbtcGCEgh/ISf8PuFv/lnL45j36bOgVnRBWDOShicbtc6avAj/IRfNPzND4c26I2r0u9FkGILQJ0h9hUwTCL8hJ/wi4q/+fGUGovpZUU2Ak5eE3MDB24D3eRD+Am/+Phb/GQCh9lFK+zrFFMAMr6N6qJzBR1lYJ0IP+En/JLhb15PDeOEtKKv/O9JyItx3q9zBX1D+Ak/4ZcFPwBEcQK/Qoz2AL8LQL0udgkDG0b4CT/hlwV/888RVbWhizr0FCBjZVQXXqfPBmAi/MrEHxpkxMCrRyIlYSC6duqNrtG9EGWMQVhoJEKDmoZhcLjssDhqUWOvRFHlGRRVnkFuyXEc+3k/HI12wq88/M09h+zQsVR/TgX0/hQAnT7obcYY4VcY/hhTPCan3oIJyTOQmpQGPd/6kWKQzoDwkEhcFdUN/a8acvl5t8eFUxcPY3v2Bmw6sRpV1jLCrxz8AGCEm3sNwM2yHwFMWRM7lTFsIvzKwZ/edSz+MPxBjOxxHXhOJ+bVIgiCB3vP/IDP976NQ+f2EP6Ox/+v5TjuhvPftG+MQa6dDX+6Ol1sDmgAT0XgH9btWtw79glc03kY5Mix8wewLPMFHCz4kfB3MP5Lj/OKeEcqvoFHlgIwZXXMfAbuS8LfsfijTfFYOOFZTOs/Fx2RH3M346X1i1Fad5Hwdxx+sKZRheYVrXF87fNpvM9/dQauZ7bpS3CIJ/wdh39S39l4a+4apCaloaPSNaYXbhpyBy5UF6KgLJfwdxD+S8/1qctxvy95AZg8IO4mcHiI8HcMfoM+GEsmvYIHrn0aBn0wOjoGfTAmDZiFTuZYZJ3dBY/gIfzy4weA+Ig+hsN1ea58SHkfAOPYk4S/Y/CHGkx49eYVmD14AZSWW0f8F969ew3MIeGEX378TUOJ6dhSSdsAMlbFDuaBI4RffvxRxli8NXc1+sQPgJKTW3wC9300G9WWCsIvI/7L3+gefmDhBtsJSY4AeDTN3kP45cVvCg7DG7d+o3j8AJCSdA0+uGc9wkIjCL/M+MEAt064Q5JTgGt3QA+w2wi//Of8r9y8HCkJA6GW9E5Ixet3fAGDLpjwy4j/0tWA+Zjjfdue1wUguDpmCmNIIPzytvYvzngZ6V3GQG0Z1mscHp3xAuGXEf+lx0lXu4Inil4AGOPnE3558U9MmYVZg+6CWjNv1D2YNngO4ZcP/6WGPd18cQsAA8cYm0j45cMfY07E0uvfhNrz1M3/QGxYAuGXCT8AQGCTRS0AGd/E9wdau/GH8It9e++iiS/AFBym+gJgDgnHozNeIPxy4W96nNhthiFFtALA88IEwi/vvf0ZfWdBK5mWNgdDe40l/PLgBwB4oL9OtAIgCGwC4ZevV989Yx+H1vLwtKcJv0z4wQCOazIrSgHgwI8j/PJ16R3YebjmCsDAbsOQ3nM04ZcB/6XtvFaUAjBldUwiY6wT4ZdnMI8/DH8QWs2CCQ8TfjnwN/0npucscxz8HRHI40Ty5TJB+CXF38kYhxHdJ0gG0Ck0osReiBJHEayuWjg8VgBAqM4Mc1AkEkO7ITG0Oww6aToZjembgeiwOFTVlxN+afE3/b2d7mQA5X4VAMYhmSP8sozhN63/XOh4vejwPMyNAssJ5NUdhVtw/ub3FqEGFlcNSuyFCOL3oXf4IPQKvwY6Ttxt0fF6XD/4Znyxaxnhlxj/pXt3kgHs9usUgOP4ZMIvzwCe45Oni46/wWPD7rL1OF2T9bv4r4xLaER2bRZ+LFsHu9si+vZkDJxJ+GXAf6khMNn/RkDGehN+eUbv7Zc4WFRsDrcVO0tWo6ax3OfX1jZWYHfZOjR4bCI3Bg5FqMFI+CXGfyl9RCgAiCb80o/bP7DzSATpDKIe9mdVbobDD8B2txX7yzfBw9yibVeQzoBBPYYTfunxN9kV4TJgGOGXftKOlERxe/udrT+OmsYKv9dT66xAgeWkqNvWt/NAwi89fgAI87sAMLAwwi/9jD1dO/UWtbU/v/6YaOvLrzsKp6dRtPV1j+tD+KXHL04BABBG+KWfrqtrdC/RgJXYz3nV4OdtXEIjSv2fh/JfBSC+D+GXHj8YE6MAMJgJv/Rz9UWb48UrAI7zorfelzjEKwAxYXGEX3r8oh0BGAi/9BN1mgxm0YDVu6pFLwAWZ41o6zKFhBF+6fEDQLBY4wEQfoln6Q01mEQD1uC2i14A7G6riAXATPilx//rZfw4BSD8ckzRrfBwHCfuCgl/h+P38ioA4ZccPwMcTvFuuAnVm0QvAKE68dZpa7ASfgXg9/oIgPBLix8AbE7xDrHDgqJELwBirtPaYCH8cuBnYs4LQPglww8AlZZS0YAlhnYTvQAkGbuLtq7K+jLCrwD8PjUCEn7p8IMBP1cViFcAjN0RxIvXpTeID0ZCaFfR1ldUdobwKwC/T6cAhF86/ABQVHlGNGAGPhi9wweJtr7kiDRRC8q50nzCLwd+sU4BCL+0+BkDckrEu3UXAHqFX4NIQ6zf64kyxKFHWH9Rt+30z8cIvwLwe3cVgPBLjh8Ajp7fB5dHvNt3dZweI+Ouh1Fv9uNqghkj4qaKOjCIy+3E0YIswi8DfgbRGwEJvxT4AaDB6cDpi0dE/aYN0ZkwPmE2ogxxPr820hCLcfE3IUQn7iXFY+cOosFpJ/xy4GeiNgISfqnwNz+3I/tbiJ0QnQljE25EatQIr87jg/hg9I8aifEJs2DUiz8xybZjGwi/QvADQJu3d034LIYRfunxgwGdzHHYvCRbknEBAcDpaerVV2wvhNVVe/n2XqPejDBD1KVBQbuJ2uDXMh7BjfGPJaOqvpzwy4T/4jYH59egoIRfHvwMQJW1HPvOZGJs8hRJABp0wehiSkYXUzI6Ij+e2kb45fzmF7UvAOGXFH/z48/3vg2t5qOtbxB+BeH3vi8A4ZcFPwAcOrcHx87v1xz+n/L34FD+PsKvIPw+3wlI+KXF37yCZZkvago/YwxvrX+e8MuNn4nZGYjwy4KfAThY8CO2nFitmQKwIesr/HRmL+FXGH7f+wIQfsnxNz/36ndPwtpQr3r89fY6vLLqL4Rfgfh96wtA+GXDD9bUO/C5teqfKPSpfz6AyvpSwt8B+JlofQEIv6z4m7P1xDqsPPCRavF/vn0Zth5ZR/gVit/3EYEIv2z4m9fz6sYncLDgR9Xh35ezA39ftZTwKxh/uxoBCb98+MEAp7sRi/55G3IuHlcN/rwLp/Dwe7fD5XIS/o7Ez8S+DEj4ZcWPFmPo3f/xzci9eELx+E+fP4q7/zEDFns94Vc4fp/HBCT88uNvXk+1pQILlk3F/vztisV/IHcX7nxtGqrqKwi/CvD71B2Y8Hcc/ubn7E4bHvpkHr7a96Hi8H+x/T3c89YsWB0Wwq8U/KKPCET4Owx/83ON7ka8uOZRLPn8TkXcJ1Bvr8OD792O579aQuf8KsPv24hAhL/D8bMWL9h6fC1mvpyObw9/BeZLs6+I2XliM2Y+Oxzbjqyn1n4V4ge8GA9g3IfRjPArC/+V2zK011gsnLoUaT1GyQL/0Jm9eHPdX+n2XqXjZ0DxrtbHA2i7AHwQzQi/cvG3fC6952h8unCTpPj/8OoU6tWnEvwMQEkbBcCHMQEJv5LxA8Dhs3ul//Yn/KrBL2JnIMKvdPzyTjJK+FWBX5zuwISf8BN+LeJv9+zAhF+h+Jk8/gm/NvC3a3Zgwh/A+EH4VYVf7NmBCb/C8TPCT/glGhGI8BN+3/qIEH6l4/dtWHDCr3j8jPATfrFPAQi/ivDLcUsw4dcM/nY1AhL+AMYPwq8m/BLMDkz4FY2fEX7CD6lmByb8hJ/wawm/b8OCE/6Ax+/9vSGEXw34fR8QhPArGj9jhJ/wQ+SrAISf8Ht9eZjwqwl/uxoBCb+C8TPCT/glnh2Y8BN+wq8S/GLPDkz4Axw/CL+W8PveF4DwKxu/7I2AhF/N+H3rC0D4FY+fdcCtgIRfwfhF6wtA+NWBnxF+wu/bFwLvw/E/4Sf8hF9D+Ns1OzDhD2D8AOFXE37R+wIQfmXjZ4Sf8EvUHZjwE/7WLw8TfrXh974vAOFXBX7GCD/hh4QjAhF+wk/4NYO/XY2AhF/J+JlsRYDwqx+/730BCL+y8TPCT/il6gtA+Ak/CL+W8PvUHZjwKx9/R7QDEH7l4meijwhE+Ak/4VcPflFHBCL8hB+EX0v429UISPgVjJ8RfsIv2+zAhF+J+O2NNsnsWx0Wwq8m/NLNDkz4lfrNX15TIlkBKKspIfwawt/O2YEJv1LxMwb8XFEoWQH4pbyQ8GsIfztmByb8SsYPADuPb5asAGQe3kT41YRf3L4AhF/p+MGAzKPfwSN4RMfv8biRefh7wq8h/D40AhJ+NeAHgJLqC1iz5wvRC8DXOz5DadVFwq8h/N4PCUb4VYG/+fGba1+ArcEqauv/W6teJPwqw8/kmB2Y8CsLPwNQVl2Mh//3P0Q5FRCYgEVv343ymlLCrzH8fs8OTPiVh7/5uV0ntuLF5Y9DYIJf+P/66Z+bzv0Jv+bw+zU7MOFXLv7mBf+59V3c98a8dp0OWB0W3Pv3W/HZ5mWEX634pZodmPArH3/zj8wj32HC4lR8tuVdeDxur7711+5egYxFg7D9yCbCr2H8AMC1tcCwlyMZ4Vcn/ivXkxB1FTLSb8CEwVPRObYbEjslXbpyUIxfygux/chm/HDoO2rt1xD+imMOzv8CQPhVj59G8gnAb34GVBxvvQD41QhI+Ak/4VcufkkbAQk/4Sf86sbf7kZAwk/4Cb8K8IvdHZjwE37Crx38Ig0LTvgJP+FX5ufDST0sOOEn/IRfsfiZpMOCE37CT/jVjN+PYcEJP+En/GrH385hwQk/4Sf8qsDPRG8EJPyEn/BrBb+PjYCEn/ATfi3hBwC91zcBBDj+UIMR6b1Go9/VA9E9vje6x/dBVFgMIoyRCDUYEaQ3gCJfXG4n7A476qw1qKqtxNlf8lDwyxmcPHMUB0/sh73BRviZCL0Bh/w1ggUq/tjwBEwfMgcZg2bimm7p0OuCSJ4K4na7cCTnJ3y/ez3WZ65EeXVZwOKvPG33rzfgkOciWKDhH95nHBZMfAij+2VAx+tIlIrjETzYeXAbln31BvYd+zHgvvn9LgDpz0WwQME/InkCFk5fisE9hpMcDeank/vxysd/xZ4jOwMCP2NAVba/BeDZCKZ1/LERCVh843OYOew2UhIA2bZvE554/WEUl1/QNH6g7QLgc2cgreGfln4LNv7lCOEPoEwadT22f3YIM66drWn8gAzDgqsVf3BQCJ6e9yZeWfAJzCFhpCLAEm4Kx/vPfYEXF78Bgz5Ym/iZxMOCqxW/MdiEd/74NW4dczdJCPDcNeterHh9PcLN4QGH37s2gGcimJbwdwqLxYcPrENK52to71d4Gjw2nKo5gNO1+3Hemodi+znUuSrR4LYDAEL0RkQaYpFk7IEupmT0jxqJ1MjhCNGZfH6vU/nHcdvimaisqdAU/qocPxsB057+bSOgWvGbQ8LwycPfo9/Vg0iXQsPAcKRqB34oXoGsii1wCU6fXm/ggzEsdgoykuYhLXoCOC/6xDcnp+A0brovA/XWOm188zOgKlesAqCBc/7371+Dob3HkjKFZk/Zt/i68HUUWXNEWV/3sFTM674Yo+Kme78Nh3fi9sWz4HQ2qh4/0HYBaPMul8RrQ57RQmv/X+a+jkmDbiRlCkyx/Rz+dvJerD7/DmqdlaKtt9ZZgT1lG5BT+xP6RgxBWFBUm6/pktQNkWFR+GH/FtXjBwBHpetZcToDqRj/1LTZmDN6AUlTYPaVb8Tig1NxvHq3ZO9xrHoXHs6ahF2la7xafsEtf8TsyXNVj1+UvgBp/9OiL4AK8cdHJmHDU4foUp8Cz/VXnHsNK869Kuv73tJtIf6j19I22wbqrfUYO28QyipLVYufAajOs/s/MYiab+/98+yXCL8C8S/LfVx2/ACwqugdvJf7BFgbX4/h5nA8/eBLqsYPUUYEUvm9/VPTZpM4heWfZ1/Epgufddj7f3/hU3xZ8Pc2l5s9ZS5GpY1TL34m9ohAKuvV98D0J0mbwrK7bD1WFb3d4dvxdeE/sLN0dZvLPXn/s5rF73MjoNq69Kb1GEHioKzW/reyFytme5blPo4SR1GrywwZMBwjBo/RJH4fjwDUNZjHgokPkTiF5d3cx9DgsSlme+xuC97NeazN5R64Y5E68YvXF0Bd+KPD4jC630QSp6DsLd8o6aU++HGJcH/5960uM2HkJMR2itMcfi+PANQ3ht/MYbdBx+tJHZTT6v/VudcUu30rCl9r9aqAXqfHTZPnaA6/91cBVDaA58SBN5A6BeVI1Q7Rbu+VIoWW0zhatbPVZaZPuFF9+JkYowKrcPTeAV3TZNt5amqrkXc2D8WlF2GxWgAAYeYwJCVcheReKYiKjAr4ArDt4nLFb2Nm8ddIi56Af98YOAzGUBPsdptm8Hs/LLiKxu1P7zlKliG6PR4Psg4fQO6ZHLArhmCpqa1BTW0NsvNOo2+fvhiePhI8zwckfofHioOVWxW/nQcqNqPR40CwLvR3fx8UZMDQASOwKytTNfiZuBODqGPSjn5dBsmCf8v2zcjJz/4N/l9Pq8aQnZeNLds3QRCEgCwAp2uyfO7S2xFxCg3Irs1qdZlr+g5SF35pZwdW5ow93eN7S/9tcXg/SsqKvV6+uLQYWYcPBGYBqN2vmm09WbOv1d/37NpbU/j9mB1YudN1dY/vI/05/5lcn1+Xk5+NmtqagCsA5615qtnWn235rf6+d7dkTeFv5+zAyp6rLyYiTtKdJO9sXquH/a2dDuQX5CEQ7/5TSy7az7b6+9joOHXhF392YOVP1GkKlrbn38WSi3689kLAFYB6V5V6ttVZ3ervw0zhmsLvcyOgGmbpNQabJN1JbDZru19r9eO1UO1VAJuqrli0FrPRrCn8Pk8MooYpuiUP12EvpkAxtzaqA7+YpwBqwM8YYG+U9hvH1PJbwMeYTaaAsxKqM6loW1v/21rtVk3h921EIBXgBwBbg0XSneSqxKv8eG3ngCsA4UHRqtnWCEPr22qx1msKv+99ARSOH2CoqCuVdCdJ7pUCjvP9UJ7jOCT3Sg64ApBk7KGibe3Z6u/Lq8rUhZ9J1gioTPxgQGHZWUl3kqjIKPTt09fn1/VLTkVkROD1C+hqTlHRtrZeoM8W5asKP5OmEVC5+AGgsPSM5DvK8PSRSErw/lQgKfEqDEsbHpDtZf2jRqpmWwdEjWqjAJzRFP52NAIqGz9jwKmio5LvKDzPY8p1U9EvObXV0wGO45Ca0h9TJkwN2M5AqZHDYeCDFb+dwbpQ9I0Y1uoyx7OPqgs/E6k7sFrwA8DhM/vgcjsl7xHI8zxGDh2FlN59kV+Qh4slF2C1Nl1HNpvNuCqxM5J7JQfkYX/LhOhMGBY7BXvKNih6O4fHTv23PQEBwOly4uCxLE3h96oAqAk/ADga7ThReBjpveU59IyKjMLwdBp8tLVkJM1TfAHISJzb6u8PHc+Cw2HXFH4vGwHVg7/5uW1HNpA6BSUtegJ6hg1Q7Pb1COuPQdHjW11mY+YG9eFnIjcCqgE/AGzY/zU8gpvkKSQcONza/RHFbt/8Hn9qdaowt8eNdZtXaQ6/z52B1ICfMaCyvhy7T/5A8hSUUXHTkR59neK2a3D0tRgeO6XVZTL3bEVFVbnm8Pt0H4Ba8Dc/99HmN0mdwvLH5BfavN1Wzpj04bg/5W9tLvfOJ2+oEz8Te0AQleAHgKzc3Ticv5/UKSiJxu54qN/ritme+1JeRkJo11aX2XdoNw4c3qtJ/L4NCKIi/M2P31z7PKlTWMbEz1REe8BtPZZgfMLsNgdxefmd51WLX/Q7AdWEnwHYn70LGw+sInUKyx96PoZpne/qsPeffvUCzO+xpM3lvtn4FfYf3qNe/FLMDqwW/M3PvbjicVjs9aQOyroqcF/Ky7iz11Oyv/ct3Rbiv5NfanO5Oksdnn19qabx+zw7sNrwA0BFTQmWfvwAqVNgbum2EE9c8xFM+gjI0df/TwPe87roPPL0/SivLNM0fm+PAJxqxd+84PdZa/Bl5ockDsq8PPiP4VtanZXH36RHX4e3R2zHuPibvFr+wy/fxcZt69SPn6HR7zGq+j8cVsWATmrF37y8QR+Mj/60FiP7jSd1UOrsPJuw4txrOGc5BXHu8BuA+T2WtHmdv2V2HdiB+ffPhtPpVDt+AKisu2iP9asApD4SVgSGrmrG37ycKcSM5U9tQWq3QaQNUOxMwkerdiKz+GscqNgMp9Dg0+sNfAhGxF2PjMS5GBQ9vtU7/K5Mdv4pzLhzEuot9VrAD3AorLtg7+HvEcBJxtBf7fibf3YKj8Wnj61Hv24DSZvC0+hxILs2Cydr9uFnWz6K7QWodVZcHmk4VGdCpCEWScae6GpOxoCoUegbMazVXn1opavvvPtmobKqQhv4mx6fqCu2D/TvCODBsH3gMFIL+JsfGoPNePeR5Rh7zURSRsHurF2485G5sFgsWsIPDthbW2wf418jIIcqLeEHA+wNVtz76hx8vvV92vsDPP+3fBnm3XeT5vADgABUiXEZMF9L+Jt/Ol2NePqTxVj4xh10n0AAps5ShwWL5uOJl5ZopcHvN485sDz/CwCHPK3hb/khfn9gDTIWDcLaH1e0a84/ivqyddcmjJs1FBt/WK+FS33/1o8Azv8C4GEsT6v4m/+norYMj/7vf2L+c9fjp5y9JESj2X94D2beNQW3L7wFxWUXNY3/0qM8v+8DSL3flMB4rkSr+C9ffGrx3LB+Y/DHmYswbtAk6HV6kqPiuD1uZO7Zinc+eUPVvfp8xw8IjI+zllor/J6srt8D5koA0YGAv+X6OkXE4sbRt2LqiBsxqPdQGIKCSZQK4nQ24tCJg9iYuQFrN32DyuoKVffnbw9+MFTUl9rjRJmtst/95rXgcFMg4b/yfUMNRgxJGYn+PQejR2Iv9OycjJjIOISbImEKMUk+CjHlt6P02uw21FtqUVFdjjOFeSgoOovjOUeRdfSAOgfwFA8/GLDKUmqfA7+HBW8qEzsYw02Bih+sabTh3cczsftYpuR/PDnXqcadW9Wz9Mr0+XDADog1HgDzYHsg41fOzk34Cb93/xbG67aLOWE91/d+cwkY4gk/4Sf8iv98SurL7EkQcUQgxjFkEn7CT/hV8PkwbIWocwMCYOCXE37CT/iV//lw4L4UvQDEx9dvYUAp4Sf8hF/Rn09xXbltu+gFYOczcEPgVhB+wk/4lfv5cIx9CcAjegFomhHX8znhJ/yEX7mfDw/+C59M+7Jw9nv2o5zADhJ+wk/4Ffn5HKgpt52QrAA0HWPwLxF+wk/4Ffj5cHjB9yHafQ+XfI/5OMAGEH7CT/gVs/8ct5TbB/s2KHh7jgAAxjH2EuEn/IRfOfsPY+wFX/G3twAgt862EkA+4Sf8hF8J+w/LtVY4VrfHcrsKAL6Bh+PwEOEn/IS/4/cfDtyjAAT5CgCA3A9tWwBuHeEn/IS/Q/efVfUV9u/b67jdBQAAPILnIQA2wk/4Cb/8+w8D7Dq9sMQfwzp/XlxzzF0fnWZgjGEi4Sf8hF/e/YfjuKX1ZY7v/THs1xEAAITpbK8CyCL8hJ/wy7r/7LOU297w16/fBeDwB3AJEOageRICwk/4Cb/U+0+NTifcDsDV4QUAAAo+cfwCjt112SbhJ/yEX6r9h0HAgtrShiIx7OogUqqPufI7DTJEgmEE4Sf8hF+q/Ye9ZqlyvC2WWx4iJiLY9mcAWwg/4Sf8kuw/myyVjifFNMtB5CTdC6PRYdwGYBThp52b8Iu2/xwM4ewTKypgFdMrL3YBKP4Adj2nm8kYcgg/7dyEX4z9hzvDdPwMsfFLcgTQnO7zQ7ryPL8HDJ0JP+3chL/d67ygcwtjamsbzkvhlJeqABQubzgvCMIYDiyX8NPOTfjbtc4CnvdcKxV+SQtAcxFocAaNZhz2EX7CT5+PT+v8ien5kXXljQVSGpW0AADAhW/qq228fTKATYSf8NPn0/Y6OYYfgmGc2NbMvlDSfQCtxXYCrh4jXSsbGg1mACMYwBF+wk+fz+/c5MPY65ZKx912u90hh00OMqf7bcYZEPApgE6En/AT/svP1jGw/7JWOFbJ6VH2AgAAPeeFXi00zTEwmvATfsKPn3hemFtX1lAot0VdRxSAmlPu+p6jXZ/bG/RWMIwCYCD8hD8A8VvBcU9ZKuz3NtrcVR1hsUOOAFrm6nnGJN7FXuY43EH4CX8A4d+o0wsLa0uku8SnigLQnK43G6dxYK8zIJnwE34tD+DJgV9UX2HbrAR3iikAAIBnwHc5aZzOMfY/AIYQfsKvIfwnOXCv1pfbfJq7L7AKQIvtunq2cQYP9iQYhhN+wq/m6boYhxctZfaN7Rm3P1ALwOV0udHQD5z+VoDdCYZuhJ/wq2GKboBbxXnYZ3WV9iNK9qX4AnA5c6C72mnK4Dh2GwQ2GUAi4Sf8Cvp8SsCwhQO3oq7clqmkw3xtFIArGw1nGfrCpb+OcWwCA8aDIYbwE34ZP58KBvzIAdsFjt9hLbHmqNGRagvAlek5yxznbHSnMJ5P5hjrA6APGKIBmAGEMYbIS48NhJ/wt7JOJwArgFowWDjAKgBVHFi+AC6PMSEfTJ8jx336FAqFQqFQKBQKhUKhUCgUCoVCoVAoFAqFQqFQKL7k/wGamCgVUeC5lwAAAABJRU5ErkJggg=='

if (-not (Test-Path -LiteralPath $script:AppDir)) {
    New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
}

# Log levels: Disabled = nothing is written, Info = what the app did, Debug = Info plus detailed diagnostics
$script:LogLevels    = @('Disabled', 'Info', 'Debug')
$script:LogRank      = @{ Disabled = 0; Info = 1; Debug = 2 }
$script:LogLevelRank = 1
$script:LogOnce      = @{}

function Set-LogLevel([string]$Level) {
    if ($script:LogRank.ContainsKey($Level)) { $script:LogLevelRank = [int]$script:LogRank[$Level] }
}

function Write-Log([string]$Message, [string]$Level = 'Info') {
    try {
        $want = [int]$script:LogRank[$Level]
        if ($script:LogLevelRank -lt 1 -or $want -gt $script:LogLevelRank) { return }
        if ((Test-Path -LiteralPath $script:LogPath) -and (Get-Item -LiteralPath $script:LogPath).Length -gt 1MB) {
            Remove-Item -LiteralPath $script:LogPath -Force
        }
        $tag = if ($want -ge 2) { 'DEBUG' } else { 'INFO ' }
        Add-Content -LiteralPath $script:LogPath -Value ("{0}  [{1}]  {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $tag, $Message)
    } catch { }
}

# Debug message that is written only once per key (keeps repeating poll-loop failures out of the log)
function Write-LogOnce([string]$Key, [string]$Message) {
    if ($script:LogOnce.ContainsKey($Key)) { return }
    $script:LogOnce[$Key] = $true
    Write-Log $Message 'Debug'
}

Write-Log "RigSwitch v$($script:AppVersion) Initializing... (Source: '$($script:SourceScriptPath)')"

# ---------- Launch at Startup ----------
function Test-Startup {
    $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    return ($null -ne $task) -and (Test-Path -LiteralPath $script:LocalPs1)
}

function Set-Startup([bool]$Enable) {
    if ($Enable) {
        if (-not (Test-Path -LiteralPath $script:AppDir)) {
            New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
        }

        if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
            if ($script:SourceScriptPath -ine $script:LocalPs1) {
                Copy-Item -LiteralPath $script:SourceScriptPath -Destination $script:LocalPs1 -Force
            }
        } elseif ($script:CapturedScriptBody) {
            Set-Content -LiteralPath $script:LocalPs1 -Value $script:CapturedScriptBody -Encoding UTF8
        } elseif (-not (Test-Path -LiteralPath $script:LocalPs1)) {
            $dlg = New-Object System.Windows.Forms.OpenFileDialog
            $dlg.Filter = 'PowerShell Scripts (*.ps1)|*.ps1'
            $dlg.Title = 'Locate RigSwitch.ps1 to Copy for Startup'
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                Copy-Item -LiteralPath $dlg.FileName -Destination $script:LocalPs1 -Force
                $script:SourceScriptPath = $dlg.FileName
            }
            $dlg.Dispose()
        }

        if (-not (Test-Path -LiteralPath $script:LocalPs1)) {
            throw "Could not copy script to '$($script:LocalPs1)' because no source file was selected or resolved."
        }

        $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        if ([string]::IsNullOrWhiteSpace($user)) {
            $user = if ($env:USERDOMAIN) { "$env:USERDOMAIN\$env:USERNAME" } else { $env:USERNAME }
        }

        $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
            -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $script:LocalPs1)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
        $trigger.Delay = 'PT15S'
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -MultipleInstances IgnoreNew

        Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Write-Log "Launch at Startup enabled for '$user' -> '$($script:LocalPs1)'."
    } else {
        Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log 'Launch at Startup disabled.'
    }
}

# ---------- Install copy, Desktop shortcut, first run & updates ----------
$script:Utf8Bom = New-Object System.Text.UTF8Encoding($true)

function Get-ScriptVersionFromText([string]$Text) {
    if ($Text -and $Text -match '(?m)^\s*\$script:AppVersion\s*=\s*''([0-9]+(?:\.[0-9]+){1,3})''') {
        try { return [version]$Matches[1] } catch { }
    }
    return $null
}

function Get-ScriptVersionFromFile([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return Get-ScriptVersionFromText ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)) } catch { return $null }
}

# Makes sure %LOCALAPPDATA%\RigSwitch\RigSwitch.ps1 exists (the copy used by the shortcut, startup task and updates).
function Ensure-LocalCopy {
    if (-not (Test-Path -LiteralPath $script:AppDir)) {
        New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
    }
    try {
        if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
            if ($script:SourceScriptPath -ine $script:LocalPs1) {
                Copy-Item -LiteralPath $script:SourceScriptPath -Destination $script:LocalPs1 -Force
                Write-Log "Saved a copy of the script to '$($script:LocalPs1)'."
            }
        } elseif ($script:CapturedScriptBody) {
            [System.IO.File]::WriteAllText($script:LocalPs1, $script:CapturedScriptBody, $script:Utf8Bom)
            Write-Log "Saved a copy of the script to '$($script:LocalPs1)'."
        }
    } catch {
        Write-Log "Could not save the local copy: $($_.Exception.Message)"
    }
    return (Test-Path -LiteralPath $script:LocalPs1)
}

# Keeps the installed copy current when a same-or-newer version is launched from somewhere else (e.g. Downloads).
function Sync-LocalCopy {
    if (-not $script:SourceScriptPath -or $script:SourceScriptPath -ieq $script:LocalPs1) { return }
    if (-not (Test-Path -LiteralPath $script:LocalPs1)) { return }   # first run handles a missing copy
    $installed = Get-ScriptVersionFromFile $script:LocalPs1
    if (-not $installed -or [version]$script:AppVersion -ge $installed) {
        try {
            Copy-Item -LiteralPath $script:SourceScriptPath -Destination $script:LocalPs1 -Force
            Write-Log "Refreshed installed copy with v$($script:AppVersion) from '$($script:SourceScriptPath)'."
        } catch {
            Write-Log "Could not refresh installed copy: $($_.Exception.Message)"
        }
    }
}

# Writes the icon used by the Desktop shortcut: a custom RigSwitch.ico next to the script, else the built-in one
function Ensure-AppIcon {
    try {
        $bytes = if (Test-Path -LiteralPath $script:BaseIconIco) { [System.IO.File]::ReadAllBytes($script:BaseIconIco) } else { [Convert]::FromBase64String($script:EmbeddedIcoBase64) }
        $same = $false
        if (Test-Path -LiteralPath $script:AppIconIco) {
            $cur = [System.IO.File]::ReadAllBytes($script:AppIconIco)
            $same = ($cur.Length -eq $bytes.Length) -and ([Convert]::ToBase64String($cur) -eq [Convert]::ToBase64String($bytes))
        }
        if (-not $same) { [System.IO.File]::WriteAllBytes($script:AppIconIco, $bytes) }
    } catch { Write-Log "Could not write the app icon: $($_.Exception.Message)" }
}

# Picks the frame closest to (and not smaller than) the wanted size from .ico bytes, returned as a Bitmap
function Get-IcoFrameBitmap([byte[]]$Bytes, [int]$Want) {
    $count = [BitConverter]::ToUInt16($Bytes, 4)
    $fit = -1; $fitSize = 0; $big = -1; $bigSize = 0
    for ($i = 0; $i -lt $count; $i++) {
        $sz = [int]$Bytes[6 + 16 * $i]; if ($sz -eq 0) { $sz = 256 }
        if ($sz -ge $Want -and ($fit -lt 0 -or $sz -lt $fitSize)) { $fit = $i; $fitSize = $sz }   # smallest frame that's big enough
        if ($sz -gt $bigSize) { $big = $i; $bigSize = $sz }
    }
    $best = if ($fit -ge 0) { $fit } else { $big }
    $o = 6 + 16 * $best
    $len = [BitConverter]::ToInt32($Bytes, $o + 8); $off = [BitConverter]::ToInt32($Bytes, $o + 12)
    $ms = [System.IO.MemoryStream]::new($Bytes, $off, $len)
    $bmp = New-Object System.Drawing.Bitmap($ms)
    $copy = New-Object System.Drawing.Bitmap($bmp)   # detach from the stream
    $bmp.Dispose(); $ms.Dispose()
    return $copy
}

function New-AppShortcut([string]$Path) {
    $shell = New-Object -ComObject WScript.Shell
    try {
        $lnk = $shell.CreateShortcut($Path)
        $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $lnk.Arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $script:LocalPs1)
        $lnk.WorkingDirectory = $script:AppDir
        $lnk.WindowStyle = 7
        $lnk.Description = "$($script:AppName) v$($script:AppVersion)"
        if (Test-Path -LiteralPath $script:AppIconIco) { $lnk.IconLocation = "$($script:AppIconIco),0" }
        $lnk.Save()
    } finally {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}

function Set-DesktopShortcut {
    try {
        Ensure-AppIcon
        New-AppShortcut -Path $script:DesktopLnk
        Write-Log "Desktop shortcut created: '$($script:DesktopLnk)'."
        return $true
    } catch {
        Write-Log "Desktop shortcut failed: $($_.Exception.Message)"
        return $false
    }
}

# First-run window: three options confirmed with Continue (same as cs2tility)
function Show-FirstRunDialog {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = "$($script:AppName) - Welcome"
    $d.FormBorderStyle = 'FixedDialog'
    $d.ControlBox = $false
    $d.MinimizeBox = $false
    $d.MaximizeBox = $false
    $d.StartPosition = 'CenterScreen'
    $d.TopMost = $true
    $d.ClientSize = New-Object System.Drawing.Size(420, 298)
    try { $d.Icon = $script:WindowIcon } catch { }

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Welcome to $($script:AppName).  A tray app that switches your controllers, companion apps, audio devices and mic hotkeys per game profile.  Thank you for downloading! You can access the app any time via your systray.`n`nIt was saved to $($script:AppDir) and a shortcut was added to your Desktop.`n`nChoose your first-run settings (you can change them later in Settings):"
    $lbl.AutoSize = $false
    $lbl.Size = New-Object System.Drawing.Size(392, 132)
    $lbl.Location = New-Object System.Drawing.Point(14, 12)

    $c1 = New-Object System.Windows.Forms.CheckBox
    $c1.Text = 'Launch at Startup'
    $c1.AutoSize = $true
    $c1.Checked = $true
    $c1.Location = New-Object System.Drawing.Point(20, 152)

    $c2 = New-Object System.Windows.Forms.CheckBox
    $c2.Text = 'Check for updates at startup'
    $c2.AutoSize = $true
    $c2.Text = 'Check for new versions at startup (notify only)'
    $c2.Checked = $true
    $c2.Location = New-Object System.Drawing.Point(20, 182)

    $c3 = New-Object System.Windows.Forms.CheckBox
    $c3.Text = 'Install updates automatically'
    $c3.AutoSize = $true
    $c3.Checked = $false
    $c3.Visible = $false
    $c3.Location = New-Object System.Drawing.Point(44, 212)

    $c2.Add_CheckedChanged({
        $c3.Enabled = $c2.Checked
        if (-not $c2.Checked) { $c3.Checked = $false }
    })

    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = 'Continue'
    $btn.Size = New-Object System.Drawing.Size(110, 30)
    $btn.Location = New-Object System.Drawing.Point(296, 252)
    $btn.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $d.AcceptButton = $btn

    $d.Controls.AddRange(@($lbl, $c1, $c2, $c3, $btn))
    try { Set-ModernStyle $d } catch { }
    [void]$d.ShowDialog()
    $result = [pscustomobject]@{ Startup = $c1.Checked; CheckUpdates = $c2.Checked; AutoUpdate = ($c2.Checked -and $c3.Checked) }
    $d.Dispose()
    return $result
}

# First run: save a local copy, add the Desktop shortcut and show the Welcome window (asked only once)
function Invoke-FirstRun {
    if ([bool]$script:AppSettings.FirstRunDone) { return }
    Write-Log 'First run: setting up the local copy and the Desktop shortcut.'
    $ok = $false
    try { $ok = [bool](Ensure-LocalCopy) } catch { Write-Log "First run: could not save a local copy: $($_.Exception.Message)" }
    if (-not $ok) { return }   # the local copy could not be written: try again next start

    try {
        if (-not (Test-Path -LiteralPath $script:DesktopLnk)) { [void](Set-DesktopShortcut) }
    } catch { Write-Log "First run: Desktop shortcut failed: $($_.Exception.Message)" }

    $choice = Show-FirstRunDialog
    if ($choice.Startup -and -not (Test-Startup)) {
        try { Set-Startup $true }
        catch {
            Write-Log "First run: Launch at Startup failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Could not enable Launch at Startup:`n$($_.Exception.Message)", $script:AppName)
        }
    } elseif (-not $choice.Startup) {
        Write-Log 'First run: Launch at Startup declined.'
    }
    $script:AppSettings.AutoCheckUpdates = [bool]$choice.CheckUpdates
    $script:AppSettings.AutoUpdate = ([bool]$choice.CheckUpdates -and [bool]$choice.AutoUpdate)
    Write-Log "First run: launch at startup=$($choice.Startup), check for updates at startup=$($script:AppSettings.AutoCheckUpdates), auto-update=$($script:AppSettings.AutoUpdate)."
    $script:AppSettings.FirstRunDone = $true
    Save-Config
}


# $Silent = $true: the automatic startup check (only speaks up when an update is available; errors go to the log).
# Looks up the latest version number (a small JSON file) and, if it's newer, offers the update instructions.
# Nothing is downloaded or run: updating is done by the user with the command in the README.
function Check-ForUpdate([bool]$Silent = $false) {
    $info = $null
    try { $info = Invoke-RestMethod -Uri $script:VersionUrl -TimeoutSec 15 -Headers @{ 'Cache-Control' = 'no-cache' } }
    catch {
        Write-Log "Update check failed: $($_.Exception.Message)"
        if (-not $Silent) { [void][System.Windows.Forms.MessageBox]::Show("Couldn't check for updates:`n$($_.Exception.Message)", "$($script:AppName) - Updates") }
        return
    }
    $latest = $null
    try { $latest = [version][string]$info.version } catch { }
    if (-not $latest) { Write-Log 'Update check: version.json had no readable version.'; return }
    $mine = [version]$script:AppVersion
    Write-Log "Update check: installed $mine, latest $latest."
    if ($latest -le $mine) {
        if (-not $Silent) { [void][System.Windows.Forms.MessageBox]::Show("You're up to date ($mine).", "$($script:AppName) - Updates") }
        return
    }
    $notes = if ($info.notes) { "`n`n$([string]$info.notes)" } else { '' }
    $r = [System.Windows.Forms.MessageBox]::Show(
        "RigSwitch $latest is available (you have $mine).$notes`n`nYes: update now. A PowerShell window opens with the update command ready; press Enter to run it. Your profiles and settings are kept.`nNo: show the update instructions.`nCancel: not now.",
        "$($script:AppName) - Update available", [System.Windows.Forms.MessageBoxButtons]::YesNoCancel, [System.Windows.Forms.MessageBoxIcon]::Information)
    if ($r -eq [System.Windows.Forms.DialogResult]::Yes) { Open-UpdateConsole }
    elseif ($r -eq [System.Windows.Forms.DialogResult]::No) { try { Start-Process "$($script:ProjectPage)#updating" } catch { } }
}

# The same one-line command as the README. RigSwitch never runs it: it only puts it in front of you.
$script:UpdateCommand = '$d = "$env:LOCALAPPDATA\RigSwitch"; $f = "$d\RigSwitch.ps1"; New-Item -ItemType Directory -Path $d -Force | Out-Null; Invoke-WebRequest ''https://raw.githubusercontent.com/ranalli/RigSwitch/refs/heads/main/RigSwitch.ps1'' -OutFile $f -UseBasicParsing; Unblock-File $f; Start-Process powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$f`""'

# Copies the update command and opens a PowerShell window with it typed at the prompt (from the clipboard).
# Nothing runs until you press Enter; if the prompt stays empty, right-click pastes it.
function Open-UpdateConsole {
    $copied = $false
    try { Set-Clipboard -Value $script:UpdateCommand; $copied = $true } catch { try { [System.Windows.Forms.Clipboard]::SetText($script:UpdateCommand); $copied = $true } catch { } }
    if (-not $copied) {
        [void][System.Windows.Forms.MessageBox]::Show("Couldn't copy the update command. The instructions page will open instead.", "$($script:AppName) - Update")
        try { Start-Process "$($script:ProjectPage)#updating" } catch { }
        return
    }
    $init = 'Write-Host ''RigSwitch update: press Enter to run the command below. It is also on your clipboard (right-click pastes it).'' -ForegroundColor Green; $null = Register-EngineEvent -SourceIdentifier PowerShell.OnIdle -MaxTriggerCount 1 -Action { try { [Microsoft.PowerShell.PSConsoleReadLine]::Insert((Get-Clipboard -Raw).Trim()) } catch { } }'
    try {
        Start-Process powershell.exe -ArgumentList @('-NoExit', '-NoProfile', '-Command', $init)
        Write-Log 'Update: opened PowerShell with the update command ready.'
    } catch {
        Write-Log "Update: couldn't open PowerShell - $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show("Couldn't open PowerShell. The update command is on your clipboard: open PowerShell, paste it and press Enter.", "$($script:AppName) - Update")
    }
}

# ---------- Configuration Management ----------
$script:Profiles = [System.Collections.ArrayList]::new()

# Main default audio devices Windows returns to when no trigger exe is running and no profile is active.
# An empty Id means "don't manage that device type".
$script:DefaultAudio = [pscustomobject]@{
    OutputId      = ''
    OutputName    = ''
    InputId       = ''
    InputName     = ''
    MirrorTargets = @()   # output devices that play a copy of the default output
}

# ---------- Push-to-Talk settings model ----------
# Global:  { Enabled; Inputs=@({Id;Name}); Hotkeys=@({Vk;Mods}); DelayMs }
# Profile: { Mode = 'Global' | 'Custom' | 'Off'; Inputs; Hotkeys; DelayMs }
# Mods bit flags: 1 = Ctrl, 2 = Shift, 4 = Alt, 8 = Win. Vk = Windows virtual-key code (0x04-0x06 = mouse buttons).
$script:PttDefaultDelayMs = 150
$script:PttSuspended      = $false
$script:PttStatus         = 'Off'
$script:PttActive         = $false

# HotkeyMode: 'PushToTalk' (muted until held), 'PushToMute' (live until held), 'Toggle' (each press flips muted/live)
$script:PttHotkeyModes = @('PushToTalk', 'PushToMute', 'Toggle')

function New-PttSettings([bool]$IsProfile = $false) {
    if ($IsProfile) {
        return [pscustomobject]@{ Mode = 'Global'; HotkeyMode = 'PushToTalk'; Inputs = @(); Hotkeys = @(); DelayMs = $script:PttDefaultDelayMs }
    }
    return [pscustomobject]@{ Enabled = $false; HotkeyMode = 'PushToTalk'; Inputs = @(); Hotkeys = @(); DelayMs = $script:PttDefaultDelayMs }
}

function Get-PttHotkeyModeText([string]$HotkeyMode) {
    switch ($HotkeyMode) {
        'PushToMute' { return 'Push-to-Mute' }
        'Toggle'     { return 'Toggle' }
    }
    return 'Push-to-Talk'
}

function ConvertTo-PttSettings($Raw, [bool]$IsProfile = $false) {
    $s = New-PttSettings -IsProfile $IsProfile
    if (-not $Raw) { return $s }
    if ($IsProfile) {
        if (@('Global', 'Custom', 'Off') -contains [string]$Raw.Mode) { $s.Mode = [string]$Raw.Mode }
    } else {
        $s.Enabled = [bool]$Raw.Enabled
    }
    if ($script:PttHotkeyModes -contains [string]$Raw.HotkeyMode) { $s.HotkeyMode = [string]$Raw.HotkeyMode }
    $s.Inputs = @($Raw.Inputs | Where-Object { $_ -and $_.Id } | ForEach-Object {
        [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name }
    })
    $s.Hotkeys = @($Raw.Hotkeys | Where-Object { $_ -and ([int]$_.Vk -gt 0) } | ForEach-Object {
        [pscustomobject]@{ Vk = [int]$_.Vk; Mods = [int]$_.Mods }
    })
    $delay = $script:PttDefaultDelayMs
    if ($null -ne $Raw.DelayMs) { $delay = [int]$Raw.DelayMs }
    $s.DelayMs = [Math]::Max(0, [Math]::Min(1000, $delay))
    return $s
}

$script:GlobalPtt = New-PttSettings -IsProfile $false

# App-level settings (first-run flag, update preference)
$script:DisplayLayouts = [System.Collections.ArrayList]::new()   # saved monitor arrangements (Displays page)
$script:AppSettings = [pscustomobject]@{
    FirstRunDone      = $false
    AutoCheckUpdates  = $false
    AutoUpdate        = $false
    LogLevel          = 'Info'
    ShowNotifications = $true
    MirrorBufferMs    = 15
    MirrorPauseSec    = 30
    Theme             = 'Light'   # Light, Dark or System (follow Windows)
    HiddenDevices     = @()       # instance IDs kept out of the profile controller lists
    DefaultDisplayLayout = ''     # display layout used when no profile is active ('' = don't change)
    DisplayRevertSec  = 15        # seconds to confirm a manual display change before it goes back (5-600)   # close mirror streams after this much silence so the PC can sleep (0 = never)
    AutoFixInterfaces = $true
    CacheCompiledHelpers = $true
    SafetyCheck15s    = $true
    OtherProfilesExpanded = $true   # Profiles list: the "Not in a category" group is open
}

# ---------- Profile model ----------
# Per-profile performance options (applied while the profile is active, reverted when it ends)
$script:PriorityChoices = @('Default', 'Normal', 'AboveNormal', 'High')
$script:BackgroundPriorityChoices = @('BelowNormal', 'Idle')
# Background apps lowered by default (process names; wildcards like discord* work too)
$script:DefaultBackgroundApps = @('chrome', 'msedge', 'firefox', 'discord', 'spotify', 'onedrive')

function New-PerfSettings {
    return [pscustomobject]@{
        PowerPlan         = ''      # power plan GUID ('' = don't change)
        PowerPlanName     = ''
        UsbSuspendOff     = $false  # USB selective suspend off (stops controllers dropping out)
        MouseAccelOff     = $false  # "Enhance pointer precision" off
        FlushDns          = $false  # clear the DNS cache when the profile activates
        TriggerPriority   = 'Default'
        CloseApps         = @()     # .exe paths/names closed while the profile is active
        RestartClosedApps = $true
        PointerSpeed      = 0       # 1-20, 0 = don't change
        ScrollLines       = 0       # 1-100, -1 = one screen, 0 = don't change
        KeyDelay          = -1      # 0-3, -1 = don't change
        KeyRate           = -1      # 0-31, -1 = don't change
        BlockWinKey       = $false  # Windows keys do nothing while active
        AccessKeysOff     = $false  # Sticky/Filter/Toggle Keys shortcuts off while active
        DisabledCores     = @()     # logical cores the trigger programs must not use (CPU affinity)
        LowerBackground   = $false  # lower the priority of the background apps below while active
        BackgroundApps    = @($script:DefaultBackgroundApps)
        BackgroundPriority = 'BelowNormal'
    }
}

function ConvertTo-PerfSettings($Raw) {
    $s = New-PerfSettings
    if (-not $Raw) { return $s }
    $s.PowerPlan     = [string]$Raw.PowerPlan
    $s.PowerPlanName = [string]$Raw.PowerPlanName
    $s.UsbSuspendOff = [bool]$Raw.UsbSuspendOff
    $s.MouseAccelOff = [bool]$Raw.MouseAccelOff
    $s.FlushDns      = [bool]$Raw.FlushDns
    if ($script:PriorityChoices -contains [string]$Raw.TriggerPriority) { $s.TriggerPriority = [string]$Raw.TriggerPriority }
    $s.CloseApps = @($Raw.CloseApps | Where-Object { $_ } | ForEach-Object { [string]$_ })
    if ($null -ne $Raw.RestartClosedApps) { $s.RestartClosedApps = [bool]$Raw.RestartClosedApps }
    if ($null -ne $Raw.PointerSpeed) { $s.PointerSpeed = [Math]::Max(0, [Math]::Min(20, [int]$Raw.PointerSpeed)) }
    if ($null -ne $Raw.ScrollLines) { $s.ScrollLines = [Math]::Max(-1, [Math]::Min(100, [int]$Raw.ScrollLines)) }
    if ($null -ne $Raw.KeyDelay) { $s.KeyDelay = [Math]::Max(-1, [Math]::Min(3, [int]$Raw.KeyDelay)) }
    if ($null -ne $Raw.KeyRate) { $s.KeyRate = [Math]::Max(-1, [Math]::Min(31, [int]$Raw.KeyRate)) }
    $s.BlockWinKey = [bool]$Raw.BlockWinKey
    $s.AccessKeysOff = [bool]$Raw.AccessKeysOff
    $s.DisabledCores = [int[]]@(@($Raw.DisabledCores) | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 0 -and $_ -lt 64 } | Sort-Object -Unique)
    $s.LowerBackground = [bool]$Raw.LowerBackground
    if ($null -ne $Raw.BackgroundApps) { $s.BackgroundApps = @(@($Raw.BackgroundApps) | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
    if ($script:BackgroundPriorityChoices -contains [string]$Raw.BackgroundPriority) { $s.BackgroundPriority = [string]$Raw.BackgroundPriority }
    return $s
}

# Profile settings a category can hold for its profiles (one per editor page; trigger programs always stay per profile)
$script:InheritSections = @('Controllers', 'Apps', 'Audio', 'Displays', 'Perf')
$script:PageSections = @{ Controllers = 'Controllers'; Apps = 'Apps'; AudioMic = 'Audio'; PDisp = 'Displays'; Perf = 'Perf' }
$script:SectionPages = @{ Controllers = 'Controllers'; Apps = 'Apps'; Audio = 'AudioMic'; Displays = 'PDisp'; Perf = 'Perf' }
$script:SectionShort = @{ Controllers = 'controllers'; Apps = 'apps'; Audio = 'audio & mic'; Displays = 'displays'; Perf = 'performance' }
function New-InheritFlags { return [pscustomobject]@{ Controllers = $false; Apps = $false; Audio = $false; Displays = $false; Perf = $false } }
function New-OwnSaved { return [pscustomobject]@{ Controllers = ''; Apps = ''; Audio = ''; Displays = ''; Perf = '' } }

function New-ProfileObject([string]$Name) {
    return [pscustomobject]@{
        Name               = $Name
        DeviceIds          = @()
        TriggerExes        = @()
        SecondaryExes      = @()
        AudioOutputId      = ''
        AudioOutputName    = ''
        AudioInputId       = ''
        AudioInputName     = ''
        Ptt                = (New-PttSettings -IsProfile $true)
        MirrorMode         = 'Main'   # Main = use the main mirror list, Off, Custom = MirrorTargets
        MirrorTargets      = @()
        DisplayLayout      = ''         # '' = default layout, '(keep)' = don't change, else a saved layout name
        VibranceOn         = $false     # digital vibrance (NVIDIA; saturation on a dedicated AMD card) while active
        VibranceLevel      = 100        # 0-100 % of the driver's range
        EnforceDeviceOrder = $false   # re-enable the controllers one by one, in DeviceIds order
        IncludeRelated     = $false   # also switch the controllers' extra interfaces (same VID/PID)
        DeviceOrderDelayMs = 750
        Perf               = (New-PerfSettings)
        Category           = ''         # category name ('' = none)
        Inherit            = (New-InheritFlags)   # sections that use the category settings
        OwnSaved           = (New-OwnSaved)       # this profile's own settings for a section, kept while it uses the category's
    }
}

function ConvertTo-ProfileObject($Raw) {
    $o = New-ProfileObject ([string]$Raw.Name)
    $o.DeviceIds       = @($Raw.DeviceIds | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $o.TriggerExes     = @($Raw.TriggerExes | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $o.SecondaryExes   = @($Raw.SecondaryExes | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $o.AudioOutputId   = [string]$Raw.AudioOutputId
    $o.AudioOutputName = [string]$Raw.AudioOutputName
    $o.AudioInputId    = [string]$Raw.AudioInputId
    $o.AudioInputName  = [string]$Raw.AudioInputName
    $o.Ptt             = ConvertTo-PttSettings $Raw.Ptt $true
    if ($Raw.MirrorMode -in @('Main', 'Off', 'Custom')) { $o.MirrorMode = [string]$Raw.MirrorMode }
    $o.MirrorTargets   = @(ConvertTo-MirrorTargets $Raw.MirrorTargets)
    if ($Raw.DisplayLayout) { $o.DisplayLayout = [string]$Raw.DisplayLayout }
    # Vibrance (9.0.0 kept it with the performance options)
    $vsrc = if ($null -ne $Raw.VibranceOn) { $Raw } elseif ($Raw.Perf -and $null -ne $Raw.Perf.VibranceOn) { $Raw.Perf } else { $null }
    if ($vsrc) {
        $o.VibranceOn = [bool]$vsrc.VibranceOn
        if ($null -ne $vsrc.VibranceLevel) { $o.VibranceLevel = [Math]::Max(0, [Math]::Min(100, [int]$vsrc.VibranceLevel)) }
    }
    $o.EnforceDeviceOrder = [bool]$Raw.EnforceDeviceOrder
    $o.IncludeRelated  = [bool]$Raw.IncludeRelated
    if ($null -ne $Raw.DeviceOrderDelayMs) { $o.DeviceOrderDelayMs = [Math]::Max(100, [Math]::Min(5000, [int]$Raw.DeviceOrderDelayMs)) }
    $o.Perf = ConvertTo-PerfSettings $Raw.Perf
    $o.Category = [string]$Raw.Category
    foreach ($k in $script:InheritSections) {
        if ($Raw.Inherit) { $o.Inherit.$k = [bool]$Raw.Inherit.$k }
        if ($Raw.OwnSaved) { $o.OwnSaved.$k = [string]$Raw.OwnSaved.$k }
    }
    return $o
}

# Deep copy through JSON (used by Duplicate and Export)
function Copy-ProfileObject($ProfileObj, [string]$NewName) {
    $c = ConvertTo-ProfileObject (($ProfileObj | ConvertTo-Json -Depth 10) | ConvertFrom-Json)
    if ($NewName) { $c.Name = $NewName }
    return $c
}

# ---------- Categories ----------
# A category groups profiles (Profiles list and tray menu) and holds settings its profiles can use page by page.
# Inherited settings are copied into the profile (Sync-CategoryInheritance), so everything that reads a profile works unchanged.
$script:Categories = [System.Collections.ArrayList]::new()

function New-CategoryObject([string]$Name, [bool]$Expanded = $true, $RawSettings = $null) {
    $set = if ($RawSettings) { ConvertTo-ProfileObject $RawSettings } else { New-ProfileObject '' }
    $set.Name = "Category: $Name"; $set.TriggerExes = @(); $set.Category = ''
    $set | Add-Member -NotePropertyName IsCategory -NotePropertyValue $true -Force
    return [pscustomobject]@{ Name = $Name; Expanded = $Expanded; Settings = $set }
}

function Find-Category([string]$Name) {
    if (-not $Name) { return $null }
    return @($script:Categories | Where-Object { $_.Name -eq $Name } | Select-Object -First 1)[0]
}

function Test-ProfileInherits($P, [string]$Section) {
    return [bool]($P -and $P.Category -and $P.Inherit -and $P.Inherit.$Section -and (Find-Category $P.Category))
}

# Copies one section of settings (deep copy) from a profile or category to another
function Copy-ProfileSection($From, $To, [string]$Section) {
    switch ($Section) {
        'Controllers' {
            $To.DeviceIds = @($From.DeviceIds | Where-Object { $_ } | ForEach-Object { [string]$_ })
            $To.EnforceDeviceOrder = [bool]$From.EnforceDeviceOrder
            $To.IncludeRelated = [bool]$From.IncludeRelated
            $To.DeviceOrderDelayMs = [int]$From.DeviceOrderDelayMs
        }
        'Apps' {
            $To.SecondaryExes = @($From.SecondaryExes | Where-Object { $_ } | ForEach-Object { [string]$_ })
            $To.Perf.CloseApps = @($From.Perf.CloseApps | Where-Object { $_ } | ForEach-Object { [string]$_ })
            $To.Perf.RestartClosedApps = [bool]$From.Perf.RestartClosedApps
        }
        'Audio' {
            $To.AudioOutputId = [string]$From.AudioOutputId; $To.AudioOutputName = [string]$From.AudioOutputName
            $To.AudioInputId = [string]$From.AudioInputId; $To.AudioInputName = [string]$From.AudioInputName
            $To.MirrorMode = if ($From.MirrorMode) { [string]$From.MirrorMode } else { 'Main' }
            $To.MirrorTargets = @(ConvertTo-MirrorTargets $From.MirrorTargets)
            $To.Ptt = ConvertTo-PttSettings $From.Ptt $true
        }
        'Displays' {
            $To.DisplayLayout = [string]$From.DisplayLayout
            $To.VibranceOn = [bool]$From.VibranceOn
            $To.VibranceLevel = [int]$From.VibranceLevel
        }
        'Perf' {
            $keepClose = @($To.Perf.CloseApps); $keepRestart = [bool]$To.Perf.RestartClosedApps
            $To.Perf = ConvertTo-PerfSettings $From.Perf
            $To.Perf.CloseApps = $keepClose; $To.Perf.RestartClosedApps = $keepRestart
        }
    }
}

function Get-SectionJson($P, [string]$Section) {
    $t = New-ProfileObject 'x'
    Copy-ProfileSection $P $t $Section
    return ($t | ConvertTo-Json -Depth 10 -Compress)
}

function Restore-SectionJson($P, [string]$Section, [string]$Json) {
    $t = ConvertTo-ProfileObject ($Json | ConvertFrom-Json)
    Copy-ProfileSection $t $P $Section
}

# Copies category settings into the profiles that use them. Returns the sections that changed for the active profile.
function Sync-CategoryInheritance {
    $changed = @()
    $catJson = @{}
    foreach ($p in $script:Profiles) {
        if (-not $p.Category) { continue }
        $c = Find-Category $p.Category
        if (-not $c) { continue }
        foreach ($sec in $script:InheritSections) {
            if (-not $p.Inherit.$sec) { continue }
            $key = "$($c.Name)|$sec"
            if (-not $catJson.ContainsKey($key)) { $catJson[$key] = Get-SectionJson $c.Settings $sec }
            if ((Get-SectionJson $p $sec) -ceq $catJson[$key]) { continue }
            Copy-ProfileSection $c.Settings $p $sec
            if ($script:ActiveProfileName -and $p.Name -eq $script:ActiveProfileName) { $changed += $sec }
        }
    }
    return $changed
}

# The active profile's inherited settings changed (category edited): apply just what changed, shortly after
function Request-InheritReapply([string[]]$Sections) {
    if (-not $script:InheritPending) { $script:InheritPending = @{} }
    foreach ($x in $Sections) { $script:InheritPending[$x] = $true }
    if (-not $script:InheritTimer) {
        $script:InheritTimer = New-Object System.Windows.Forms.Timer
        $script:InheritTimer.Interval = 400
        $script:InheritTimer.Add_Tick({ $script:InheritTimer.Stop(); Invoke-InheritReapply })
    }
    $script:InheritTimer.Stop(); $script:InheritTimer.Start()
}

function Invoke-InheritReapply {
    $set = $script:InheritPending
    $script:InheritPending = @{}
    if (-not $set -or -not $set.Count) { return }
    $p = Get-ActiveProfileObject
    if (-not $p) { return }
    Write-Log "Category settings changed: applying $((@($set.Keys) | Sort-Object) -join ', ') for '$($p.Name)'."
    try {
        if ($set.ContainsKey('Controllers')) { Apply-ProfileState -TargetProfileName $p.Name -ForceReapply $true; return }
        if ($set.ContainsKey('Audio')) { Set-AudioForProfile $p; Update-AudioMirror -Force; Update-PttEngine }
        if ($set.ContainsKey('Displays')) { Set-DisplayForProfile $p; Set-ProfileVibranceNow $p }
        if ($set.ContainsKey('Perf')) { Restore-PerfState; Apply-PerfForProfile $p; Update-TriggerPriority }
    } catch { Write-Log "Applying category settings failed: $($_.Exception.Message)" }
}

# Profiles are kept in list order: by category (in category order), then the ones in no category.
# That order is also the priority order (top wins).
function Sort-ProfilesByCategory {
    if ($script:Categories.Count -eq 0) { return }
    $order = New-Object System.Collections.ArrayList
    foreach ($c in $script:Categories) { foreach ($p in @($script:Profiles | Where-Object { $_.Category -eq $c.Name })) { [void]$order.Add($p) } }
    foreach ($p in @($script:Profiles | Where-Object { -not $_.Category })) { [void]$order.Add($p) }
    $script:Profiles.Clear()
    $script:Profiles.AddRange($order)
}

# Profiles whose category is gone (deleted, or an import from another PC) go back to no category
function Repair-ProfileCategories {
    foreach ($p in $script:Profiles) {
        if ($p.Category -and -not (Find-Category $p.Category)) { $p.Category = ''; $p.Inherit = New-InheritFlags; $p.OwnSaved = New-OwnSaved }
    }
}

function Get-ProfileGroups {
    foreach ($c in $script:Categories) { @{ Category = $c; Profiles = @($script:Profiles | Where-Object { $_.Category -eq $c.Name }) } }
    $loose = @($script:Profiles | Where-Object { -not $_.Category })
    if ($loose.Count) { @{ Category = $null; Profiles = $loose } }
}

# Plain-language summary of a section, shown where a profile uses the category settings
function Get-SectionSummary($S, [string]$Section) {
    $files = { param($list) $n = @(@($list) | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFileName([string]$_) }); if ($n.Count) { $n -join ', ' } else { 'none' } }
    $txt = ''
    switch ($Section) {
        'Controllers' {
            $names = @(@($S.DeviceIds) | Where-Object { $_ } | ForEach-Object {
                $id = $_
                $d = @($script:DeviceCache) | Where-Object { $_ -and $_.InstanceId -eq $id } | Select-Object -First 1
                if ($d -and $d.ActualProductName) { [string]$d.ActualProductName } else { 'not connected' }
            })
            $txt = "$($names.Count) controller(s)$(if ($names.Count) { ': ' + ($names -join ', ') })"
            if ($S.EnforceDeviceOrder) { $txt += "`nRe-enabled one by one in this order." }
            if ($S.IncludeRelated) { $txt += "`nTheir extra interfaces are included." }
        }
        'Apps' {
            $txt = "Companion apps: $(& $files $S.SecondaryExes)`nClosed while active: $(& $files $S.Perf.CloseApps)"
            if (@($S.Perf.CloseApps).Count) { $txt += "$(if ($S.Perf.RestartClosedApps) { ' (restarted afterwards)' })" }
        }
        'Audio' {
            $o = if ($S.AudioOutputName) { [string]$S.AudioOutputName } else { 'main default' }
            $i = if ($S.AudioInputName) { [string]$S.AudioInputName } else { 'main default' }
            $mir = 'main mirror list'
            if ($S.MirrorMode -eq 'Off') { $mir = 'off' } elseif ($S.MirrorMode -eq 'Custom') { $mir = "$(@($S.MirrorTargets).Count) chosen device(s)" }
            $txt = "Output: $o`nInput: $i`nMirroring: $mir`nMic hotkeys: $(Get-PttProfileSummary $S)"
        }
        'Displays' {
            $v = [string]$S.DisplayLayout
            if (-not $v) { $txt = "The default layout ($(if ($script:AppSettings.DefaultDisplayLayout) { $script:AppSettings.DefaultDisplayLayout } else { 'none set: displays stay as they are' }))" }
            elseif ($v -eq '(keep)') { $txt = "Displays aren't changed." }
            else { $txt = "Layout: $v" }
            if ($S.VibranceOn) { $txt += "`nDigital vibrance: $($S.VibranceLevel)%" }
        }
        'Perf' {
            $f = $S.Perf; $o = @()
            if ($f.PowerPlanName) { $o += "power plan $($f.PowerPlanName)" }
            if ($f.UsbSuspendOff) { $o += 'USB selective suspend off' }
            if ($f.MouseAccelOff) { $o += 'mouse acceleration off' }
            if ($f.FlushDns) { $o += 'DNS flush' }
            if ($f.TriggerPriority -and $f.TriggerPriority -ne 'Default') { $o += "trigger priority $($f.TriggerPriority)" }
            if ([int]$f.PointerSpeed -gt 0) { $o += "pointer speed $($f.PointerSpeed)" }
            if ([int]$f.ScrollLines -ne 0) { $o += 'scroll lines' }
            if ([int]$f.KeyDelay -ge 0 -or [int]$f.KeyRate -ge 0) { $o += 'key repeat' }
            if ($f.BlockWinKey) { $o += 'Windows keys blocked' }
            if ($f.AccessKeysOff) { $o += 'Sticky Keys shortcuts off' }
            if (@($f.DisabledCores).Count) { $o += "game kept off core(s) $(Format-CoreList ([int[]]@($f.DisabledCores)))" }
            if ($f.LowerBackground) { $o += "$(@($f.BackgroundApps).Count) background app(s) at $(Get-PriorityText $f.BackgroundPriority) priority" }
            $txt = if ($o.Count) { 'While active: ' + ($o -join ', ') + '.' } else { 'Nothing is changed.' }
        }
    }
    return $txt
}

function Get-UniqueProfileName([string]$Base) {
    $name = $Base
    $n = 2
    while ($script:Profiles | Where-Object { $_.Name -ieq $name }) { $name = "$Base ($n)"; $n++ }
    return $name
}

# Usage statistics per profile (persisted) and for this session
$script:ProfileStats    = @{}          # name -> { Activations; TotalSeconds; LastActive (ISO time) }
$script:SessionStart    = Get-Date
$script:SessionSwitches = 0
$script:ActiveSince     = $null
$script:LastUpdateResult = 'Not checked this session'

function Get-ProfileStat([string]$Name) {
    if (-not $script:ProfileStats.ContainsKey($Name)) {
        $script:ProfileStats[$Name] = [pscustomobject]@{ Activations = 0; TotalSeconds = 0; LastActive = '' }
    }
    return $script:ProfileStats[$Name]
}

# Called whenever the active profile changes
function Update-ProfileStats([string]$Prev, [string]$Next) {
    $now = Get-Date
    if ($Prev -and $script:ActiveSince) {
        $st = Get-ProfileStat $Prev
        $st.TotalSeconds = [int]$st.TotalSeconds + [int]($now - $script:ActiveSince).TotalSeconds
        $st.LastActive = $now.ToString('o')
    }
    if ($Next) {
        $st = Get-ProfileStat $Next
        $st.Activations = [int]$st.Activations + 1
        $st.LastActive = $now.ToString('o')
        $script:ActiveSince = $now
    } else {
        $script:ActiveSince = $null
    }
    $script:SessionSwitches++
}

function Get-ProfileActiveSeconds([string]$Name) {
    $total = 0
    if ($script:ProfileStats.ContainsKey($Name)) { $total = [int]$script:ProfileStats[$Name].TotalSeconds }
    if ($Name -eq $script:ActiveProfileName -and $script:ActiveSince) { $total += [int]((Get-Date) - $script:ActiveSince).TotalSeconds }
    return $total
}

function Format-Duration([double]$Seconds) {
    $t = [TimeSpan]::FromSeconds([Math]::Max(0, $Seconds))
    if ($t.TotalHours -ge 1) { return ('{0}h {1:00}m' -f [int][Math]::Floor($t.TotalHours), $t.Minutes) }
    if ($t.TotalMinutes -ge 1) { return ('{0}m {1:00}s' -f $t.Minutes, $t.Seconds) }
    return ('{0}s' -f $t.Seconds)
}

function Format-Ago([string]$Iso) {
    if (-not $Iso) { return 'never' }
    try { $d = [DateTime]::Parse($Iso, $null, [System.Globalization.DateTimeStyles]::RoundtripKind) } catch { return '' }
    $span = (Get-Date) - $d
    if ($span.TotalMinutes -lt 1) { return 'just now' }
    if ($span.TotalHours -lt 1) { return "$([int]$span.TotalMinutes) min ago" }
    if ($span.TotalDays -lt 1) { return "$([int]$span.TotalHours) h ago" }
    return $d.ToString('yyyy-MM-dd HH:mm')
}

# Registry backups for the system-wide tweaks (tweak id -> list of original values)
$script:TweakBackups = @{}
# What the active profile changed (power plan, USB suspend, mouse, closed apps), so it can be put back
$script:PerfState = $null

function Save-Config {
    $chg = @()
    try { $chg = @(Sync-CategoryInheritance) } catch { Write-Log "Category settings sync failed: $($_.Exception.Message)" }
    if ($chg.Count) { Request-InheritReapply $chg }
    try {
        $payload = [pscustomobject]@{
            Settings     = $script:AppSettings
            DefaultAudio = $script:DefaultAudio
            GlobalPtt    = $script:GlobalPtt
            TweakBackups = $script:TweakBackups
            AudioFormatBackup = $script:AudioFormatBackup
            DisplayLayouts = @($script:DisplayLayouts)
            Categories   = @($script:Categories)
            ProfileStats = $script:ProfileStats
            PerfRestore  = $script:PerfState
            Profiles     = @($script:Profiles)
        }
        $payload | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
        Write-Log "Saved $($script:Profiles.Count) profile(s) to profiles_config.json." 'Debug'
    } catch {
        Write-Log "Config save failed: $($_.Exception.Message)"
    }
}

function Load-Config {
    $script:Profiles.Clear()
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $raw = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
            if ($raw -and $raw.Profiles) {
                foreach ($p in $raw.Profiles) {
                    if (-not $p.Name) { continue }
                    [void]$script:Profiles.Add((ConvertTo-ProfileObject $p))
                }
            }
            if ($raw -and $raw.Settings) {
                $script:AppSettings.FirstRunDone = [bool]$raw.Settings.FirstRunDone
                if ($null -ne $raw.Settings.AutoCheckUpdates) { $script:AppSettings.AutoCheckUpdates = [bool]$raw.Settings.AutoCheckUpdates }
                if ($null -ne $raw.Settings.AutoUpdate) { $script:AppSettings.AutoUpdate = [bool]$raw.Settings.AutoUpdate }
                if ($null -ne $raw.Settings.ShowNotifications) { $script:AppSettings.ShowNotifications = [bool]$raw.Settings.ShowNotifications }
                if ($null -ne $raw.Settings.DisplayRevertSec) { $script:AppSettings.DisplayRevertSec = [Math]::Max(5, [Math]::Min(600, [int]$raw.Settings.DisplayRevertSec)) }
                if ($raw.Settings.DefaultDisplayLayout) { $script:AppSettings.DefaultDisplayLayout = [string]$raw.Settings.DefaultDisplayLayout }
                if ($raw.Settings.HiddenDevices) { $script:AppSettings.HiddenDevices = @($raw.Settings.HiddenDevices | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
                if ($raw.Settings.Theme -in @('Light', 'Dark', 'System')) { $script:AppSettings.Theme = [string]$raw.Settings.Theme }
                if ($null -ne $raw.Settings.MirrorPauseSec) { $script:AppSettings.MirrorPauseSec = [Math]::Max(0, [Math]::Min(3600, [int]$raw.Settings.MirrorPauseSec)) }
                if ($null -ne $raw.Settings.MirrorBufferMs) { $script:AppSettings.MirrorBufferMs = [Math]::Max(5, [Math]::Min(60, [int]$raw.Settings.MirrorBufferMs)) }
                if ($null -ne $raw.Settings.AutoFixInterfaces) { $script:AppSettings.AutoFixInterfaces = [bool]$raw.Settings.AutoFixInterfaces }
                if ($null -ne $raw.Settings.CacheCompiledHelpers) { $script:AppSettings.CacheCompiledHelpers = [bool]$raw.Settings.CacheCompiledHelpers }
                if ($null -ne $raw.Settings.SafetyCheck15s) { $script:AppSettings.SafetyCheck15s = [bool]$raw.Settings.SafetyCheck15s }
                if ($raw.Settings.LogLevel) {
                    $lv = $script:LogLevels | Where-Object { $_ -ieq [string]$raw.Settings.LogLevel } | Select-Object -First 1
                    if ($lv) { $script:AppSettings.LogLevel = [string]$lv }
                }
                Set-LogLevel $script:AppSettings.LogLevel
            }
            if ($raw -and $raw.TweakBackups) {
                foreach ($prop in $raw.TweakBackups.PSObject.Properties) { $script:TweakBackups[$prop.Name] = @($prop.Value) }
            }
            if ($raw -and $raw.PerfRestore) { $script:PerfState = $raw.PerfRestore }
            if ($raw -and $raw.ProfileStats) {
                foreach ($prop in $raw.ProfileStats.PSObject.Properties) {
                    $script:ProfileStats[$prop.Name] = [pscustomobject]@{
                        Activations  = [int]$prop.Value.Activations
                        TotalSeconds = [int]$prop.Value.TotalSeconds
                        LastActive   = [string]$prop.Value.LastActive
                    }
                }
            }
            if ($raw -and $raw.GlobalPtt) {
                $script:GlobalPtt = ConvertTo-PttSettings $raw.GlobalPtt $false
            }
            if ($raw -and $raw.DefaultAudio) {
                $script:DefaultAudio = [pscustomobject]@{
                    OutputId      = [string]$raw.DefaultAudio.OutputId
                    OutputName    = [string]$raw.DefaultAudio.OutputName
                    InputId       = [string]$raw.DefaultAudio.InputId
                    InputName     = [string]$raw.DefaultAudio.InputName
                    MirrorTargets = @(ConvertTo-MirrorTargets $raw.DefaultAudio.MirrorTargets)
                }
            }
            if ($raw -and $raw.DisplayLayouts) {
                $script:DisplayLayouts.Clear()
                foreach ($l in @($raw.DisplayLayouts)) {
                    if (-not ($l.Name -and $l.Snapshot)) { continue }
                    $wl = @(@($l.Windows) | Where-Object { $_ -and $_.Exe } | ForEach-Object {
                        [pscustomobject]@{
                            Exe = [string]$_.Exe; App = [string]$_.App; Class = [string]$_.Class; Title = [string]$_.Title
                            Monitor = [string]$_.Monitor; MonitorName = [string]$_.MonitorName; State = [string]$_.State
                            RelX = [int]$_.RelX; RelY = [int]$_.RelY; W = [int]$_.W; H = [int]$_.H; WorkW = [int]$_.WorkW; WorkH = [int]$_.WorkH
                            Include = ($_.Include -ne $false)
                        }
                    })
                    [void]$script:DisplayLayouts.Add([pscustomobject]@{
                        Name = [string]$l.Name; Snapshot = [string]$l.Snapshot; Signature = [string]$l.Signature; Summary = [string]$l.Summary
                        Windows = $wl; RestoreWindows = ($l.RestoreWindows -ne $false); OpenMissing = ($l.OpenMissing -eq $true)
                    })
                }
            }
            $script:Categories.Clear()
            if ($raw -and $raw.Categories) {
                foreach ($c in @($raw.Categories)) {
                    if ($c -and $c.Name -and -not (Find-Category ([string]$c.Name))) { [void]$script:Categories.Add((New-CategoryObject ([string]$c.Name) ($c.Expanded -ne $false) $c.Settings)) }
                }
            }
            if ($raw -and $raw.Settings -and $null -ne $raw.Settings.OtherProfilesExpanded) { $script:AppSettings.OtherProfilesExpanded = [bool]$raw.Settings.OtherProfilesExpanded }
            Repair-ProfileCategories
            Sort-ProfilesByCategory
            [void](Sync-CategoryInheritance)
            if ($raw -and $raw.AudioFormatBackup) {
                foreach ($prop in $raw.AudioFormatBackup.PSObject.Properties) { $script:AudioFormatBackup[$prop.Name] = [string]$prop.Value }
            }
            Write-Log "Loaded $($script:Profiles.Count) profile(s) from profiles_config.json."
        } catch {
            Write-Log "Config load failed: $($_.Exception.Message)"
        }
    }
}

# ---------- Controller Discovery & UI Dialog Helpers ----------
function Get-DeviceDisplayStatus($DeviceObj) {
    if (-not $DeviceObj) { return 'Unknown' }
    if ($DeviceObj.Status -eq 'OK') { return 'Enabled' }

    # Check Windows ConfigManagerErrorCode (22 = CM_PROB_DISABLED)
    $errCode = $DeviceObj.ConfigManagerErrorCode
    if ($null -eq $errCode -and $DeviceObj.InstanceId) {
        $probProp = Get-PnpDeviceProperty -InstanceId $DeviceObj.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue
        if ($probProp) { $errCode = $probProp.Data }
    }

    if ($errCode -eq 22) { return 'Disabled' }
    return [string]$DeviceObj.Status
}

# VID/PID of a device in the usual "VID_xxxx&PID_yyyy" form, from USB and Bluetooth instance IDs alike.
# Bluetooth:    HID\{00001124-...}_VID&0002054C_PID&0CE6\...      Bluetooth LE: ...Dev_VID&02045e_PID&0b13...
function ConvertTo-VidPid([string]$Id) {
    if (-not $Id) { return $null }
    if ($Id -match 'VID_([0-9A-F]{4})&PID_([0-9A-F]{4})') { return ('VID_{0}&PID_{1}' -f $Matches[1], $Matches[2]).ToUpperInvariant() }
    if ($Id -match 'VID&(?:[0-9A-F]{4}|[0-9A-F]{2})?([0-9A-F]{4})_PID&([0-9A-F]{4})') { return ('VID_{0}&PID_{1}' -f $Matches[1], $Matches[2]).ToUpperInvariant() }
    return $null
}

# Connection type from an instance ID
function Get-DeviceConnection([string]$Id) {
    $u = ([string]$Id).ToUpperInvariant()
    if ($u.Contains('{00001124-')) { return 'Bluetooth' }
    if ($u.Contains('{00001812-')) { return 'Bluetooth LE' }
    if ($u -match '^(HID|USB)\\VID_') { return 'USB' }
    return ''
}

# Friendly model names for common controllers whose drivers report a generic name
function Get-KnownControllerName([string]$VidPid) {
    $t = @{
        'VID_054C&PID_05C4' = 'DualShock 4'; 'VID_054C&PID_09CC' = 'DualShock 4'; 'VID_054C&PID_0BA0' = 'DualShock 4 (USB wireless adapter)'
        'VID_054C&PID_0CE6' = 'DualSense'; 'VID_054C&PID_0DF2' = 'DualSense Edge'; 'VID_054C&PID_0268' = 'DualShock 3'
        'VID_057E&PID_2009' = 'Switch Pro Controller'; 'VID_057E&PID_2006' = 'Joy-Con (L)'; 'VID_057E&PID_2007' = 'Joy-Con (R)'
        'VID_045E&PID_02E0' = 'Xbox One S controller'; 'VID_045E&PID_02FD' = 'Xbox One S controller'; 'VID_045E&PID_02EA' = 'Xbox One S controller'
        'VID_045E&PID_0B12' = 'Xbox Series X|S controller'; 'VID_045E&PID_0B13' = 'Xbox Series X|S controller'; 'VID_045E&PID_0B20' = 'Xbox Series X|S controller'
        'VID_045E&PID_0B00' = 'Xbox Elite Series 2 controller'; 'VID_045E&PID_0B05' = 'Xbox Elite Series 2 controller'; 'VID_045E&PID_0B22' = 'Xbox Elite Series 2 controller'
        'VID_045E&PID_028E' = 'Xbox 360 controller'; 'VID_045E&PID_02D1' = 'Xbox One controller'; 'VID_045E&PID_02DD' = 'Xbox One controller'; 'VID_045E&PID_0B21' = 'Xbox Adaptive Controller'
        'VID_28DE&PID_1102' = 'Steam Controller'; 'VID_28DE&PID_1142' = 'Steam Controller'; 'VID_28DE&PID_1205' = 'Steam Deck controls'
        'VID_046D&PID_C216' = 'Logitech F310 (DirectInput)'; 'VID_046D&PID_C21D' = 'Logitech F310 (XInput)'; 'VID_046D&PID_C219' = 'Logitech F710 (DirectInput)'; 'VID_046D&PID_C21F' = 'Logitech F710 (XInput)'
    }
    return $t[$VidPid]
}

function Get-AvailableGameControllers([switch]$All) {
    $oemNames = @{}
    $oemPaths = @(
        'HKCU:\System\CurrentControlSet\Control\MediaProperties\PrivateProperties\Joystick\OEM\*',
        'HKLM:\SYSTEM\CurrentControlSet\Control\MediaProperties\PrivateProperties\Joystick\OEM\*'
    )
    Get-ItemProperty -Path $oemPaths -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.PSChildName -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}' -and $_.OEMName) {
            $oemNames[$Matches[0]] = $_.OEMName
        }
    }

    $hidAll = @(Get-PnpDevice -PresentOnly -Class HIDClass -ErrorAction SilentlyContinue)
    $isGame = { param($d) $d.FriendlyName -like '*game controller*' -or $d.HardwareID -match 'HID_DEVICE_SYSTEM_GAME' }
    # VID/PIDs of game controllers: other HID interfaces of the same device (e.g. a dash's LED/display interface) are listed too
    $gameVps = @{}
    foreach ($h in $hidAll) { if (& $isGame $h) { $v = ConvertTo-VidPid $h.InstanceId; if ($v) { $gameVps[$v] = $true } } }
    $devices = @($hidAll | Where-Object {
        $v = ConvertTo-VidPid $_.InstanceId
        (& $isGame $_) -or
        ($All -and $_.InstanceId -like 'HID\*' -and $v) -or
        ($_.InstanceId -like 'HID\*' -and $v -and $gameVps.ContainsKey($v))
    })
    # Xbox-style (XInput) controllers on Microsoft's xusb/gip drivers are not HID devices: add them by class or name.
    # Over Bluetooth, Xbox, PlayStation and Switch pads appear as HID game controllers and are found above.
    $xinput = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        ($_.Class -in @('XnaComposite', 'XboxComposite', 'XInput') -or $_.FriendlyName -match '(?i)xbox.*(controller|gamepad|gaming device)|controller \(xbox|xinput') -and
        $_.FriendlyName -notmatch '(?i)adapter|receiver|headset|audio|chat|bluetooth' -and $_.InstanceId -notmatch '^(HID|SWD|BTH|BTHLE|BTHENUM|BTHLEDEVICE|BTHHFENUM)\\'
    })
    if ($xinput.Count) { $devices = @($devices) + $xinput }
    if ($All) {
        $devices = @($devices) + @(Get-PnpDevice -PresentOnly -Class Keyboard, Mouse -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^HID\\' })
    }
    $devices = $devices | ForEach-Object {
        $busDesc = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_BusReportedDeviceDesc' -ErrorAction SilentlyContinue).Data
        $parentId = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction SilentlyContinue).Data
        $parentBusDesc = if ($parentId) {
            (Get-PnpDeviceProperty -InstanceId $parentId -KeyName 'DEVPKEY_Device_BusReportedDeviceDesc' -ErrorAction SilentlyContinue).Data
        }
        $parentName = if ($parentId) {
            (Get-PnpDevice -InstanceId $parentId -ErrorAction SilentlyContinue).FriendlyName
        }

        $vidPid = ConvertTo-VidPid $_.InstanceId
        $oemName = if ($vidPid) { $oemNames[$vidPid] } else { $null }
        $isXi = ($_.InstanceId -notlike 'HID\*' -and $_.Class -ne 'Keyboard' -and $_.Class -ne 'Mouse')
        $conn = Get-DeviceConnection $_.InstanceId
        if ($isXi) { $conn = if ($_.InstanceId -like 'USB\*') { 'USB (XInput)' } else { 'Wireless (XInput)' } }

        $actualProductName = ($busDesc, $parentBusDesc, $parentName, $oemName, $_.FriendlyName | Where-Object { $_ } | Select-Object -First 1)
        # Generic names ("Wireless Controller", "HID-compliant game controller") -> the model name when we know it
        $known = if ($vidPid) { Get-KnownControllerName $vidPid } else { $null }
        if ($known -and ([string]$actualProductName -match '(?i)^(wireless controller|hid-compliant game controller|bluetooth.*|xbox.*controller|controller|pro controller|usb input device)$' -or -not $actualProductName)) { $actualProductName = $known }

        [PSCustomObject]@{
            DeviceManagerName = $_.FriendlyName
            ActualProductName = [string]$actualProductName
            InstanceId        = [string]$_.InstanceId
            Status            = (Get-DeviceDisplayStatus $_)
            VidPid            = [string]$vidPid
            IsGameController  = [bool]($isXi -or $_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME')
            Connection        = [string]$conn
            IsRelated         = [bool]($_.Class -eq 'HIDClass' -and -not ($_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME') -and $vidPid -and $gameVps.ContainsKey(([string]$vidPid).ToUpperInvariant()))
            Kind              = $(if ($_.Class -eq 'Keyboard') { 'Keyboard' } elseif ($_.Class -eq 'Mouse') { 'Mouse' } elseif ($isXi) { 'Game controller' } elseif ($_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME') { 'Game controller' } elseif ($vidPid -and $gameVps.ContainsKey(([string]$vidPid).ToUpperInvariant())) { 'Extra interface' } else { 'HID device' })
            Interface         = $(if ($_.InstanceId -match '&(MI_[0-9A-F]{2})') { $Matches[1] } else { '' })
        }
    }

    return @($devices | Sort-Object ActualProductName, InstanceId)
}

function Show-ControllerPickerDialog([string]$ProfileName, [string[]]$PreselectedIds = @()) {
    $controllers = @(Get-AvailableGameControllers | Where-Object { -not (Test-DeviceHidden $_.InstanceId) -or $PreselectedIds -contains $_.InstanceId })

    # Preserve any previously saved InstanceIds that might currently be unplugged/offline
    $knownMap = @{}
    foreach ($c in $controllers) { $knownMap[$c.InstanceId] = $c }

    $displayList = [System.Collections.ArrayList]::new()
    foreach ($c in $controllers) {
        [void]$displayList.Add($c)
    }
    foreach ($savedId in $PreselectedIds) {
        if ($savedId -and -not $knownMap.ContainsKey($savedId)) {
            $dev = Get-PnpDevice -InstanceId $savedId -ErrorAction SilentlyContinue
            $fallbackName = if ($dev -and $dev.FriendlyName) { $dev.FriendlyName } else { 'Offline / Disconnected Device' }
            [void]$displayList.Add([PSCustomObject]@{
                DeviceManagerName = $fallbackName
                ActualProductName = "$fallbackName (Offline)"
                InstanceId        = [string]$savedId
                Status            = (Get-DeviceDisplayStatus $dev)
            })
        }
    }

    if ($displayList.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show(
            "No HID-compliant game controllers were detected on this system.`n`nMake sure your controllers are plugged in and try again.",
            "Select Controllers - $ProfileName",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        return $null
    }

    $preselectedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $PreselectedIds) {
        if ($id) { [void]$preselectedSet.Add($id) }
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "Select Controllers for '$ProfileName'"
    $form.Size = New-Object System.Drawing.Size(660, 410)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Check all game controllers that should be ENABLED when '$ProfileName' is active (unchecked devices in other profiles will be disabled):"
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(620, 32)
    $form.Controls.Add($lbl)

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = New-Object System.Drawing.Point(12, 48)
    $clb.Size = New-Object System.Drawing.Size(620, 265)
    $clb.CheckOnClick = $true
    $clb.HorizontalScrollbar = $true

    $indexToId = @{}
    for ($i = 0; $i -lt $displayList.Count; $i++) {
        $item = $displayList[$i]
        $stateTag = if ($item.Status) { " [$($item.Status)]" } else { '' }
        $label = "$($item.ActualProductName)$stateTag  -  ($($item.InstanceId))"
        $idx = $clb.Items.Add($label)
        $indexToId[$idx] = $item.InstanceId
        if ($preselectedSet.Contains($item.InstanceId)) {
            $clb.SetItemChecked($idx, $true)
        }
    }
    $form.Controls.Add($clb)

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save Selection'
    $btnSave.Location = New-Object System.Drawing.Point(416, 326)
    $btnSave.Size = New-Object System.Drawing.Size(120, 30)
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(544, 326)
    $btnCancel.Size = New-Object System.Drawing.Size(88, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel

    try { Set-ModernStyle $form } catch { }

    $result = $form.ShowDialog()
    $selectedIds = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $picked = @()
        foreach ($checkedIdx in $clb.CheckedIndices) {
            $picked += $indexToId[$checkedIdx]
        }
        $selectedIds = @($picked)
    }
    $form.Dispose()
    return ,$selectedIds
}

function Select-MultipleExes([string]$DialogTitle) {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Executables (*.exe)|*.exe'
    $dlg.Title = $DialogTitle
    $dlg.Multiselect = $true

    $selected = @()
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $selected = @($dlg.FileNames)
    }
    $dlg.Dispose()
    return $selected
}

function Show-RemoveItemsDialog([string]$Title, [string]$PromptText, [string[]]$Items) {
    if (-not $Items -or $Items.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show(
            'There are no items configured to remove.',
            $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
        return $null
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(540, 360)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $PromptText
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(500, 24)
    $form.Controls.Add($lbl)

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = New-Object System.Drawing.Point(12, 40)
    $clb.Size = New-Object System.Drawing.Size(500, 225)
    $clb.CheckOnClick = $true
    $clb.HorizontalScrollbar = $true
    foreach ($item in $Items) {
        [void]$clb.Items.Add($item)
    }
    $form.Controls.Add($clb)

    $btnRemove = New-Object System.Windows.Forms.Button
    $btnRemove.Text = 'Remove Selected'
    $btnRemove.Location = New-Object System.Drawing.Point(296, 278)
    $btnRemove.Size = New-Object System.Drawing.Size(120, 30)
    $btnRemove.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnRemove)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(424, 278)
    $btnCancel.Size = New-Object System.Drawing.Size(88, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnRemove
    $form.CancelButton = $btnCancel

    try { Set-ModernStyle $form } catch { }

    $result = $form.ShowDialog()
    $remaining = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $toRemove = @($clb.CheckedItems)
        $remaining = @($Items | Where-Object { $toRemove -notcontains $_ })
    }
    $form.Dispose()
    return ,$remaining
}

# ---------- Audio Device Picker ----------
# Audio names without Windows' "2- ", "3- " numbering, which changes when a USB audio device moves port or is reinstalled
function Get-AudioNameKey([string]$Name) {
    if (-not $Name) { return '' }
    return (($Name -replace '\(\d+-\s*', '(' -replace '^\d+-\s*', '') -replace '\s+', ' ').Trim().ToLowerInvariant()
}

# Finds the connected endpoint for a saved device: same ID, or else the one device with the same name
function Find-AudioEndpoint($Endpoints, [string]$Id, [string]$Name) {
    $byId = @($Endpoints | Where-Object { $_.Id -eq $Id })
    if ($byId.Count) { return $byId[0] }
    $key = Get-AudioNameKey $Name
    if (-not $key) { return $null }
    $byName = @($Endpoints | Where-Object { (Get-AudioNameKey ([string]$_.Name)) -eq $key })
    if ($byName.Count -eq 1) { return $byName[0] }
    return $null
}

function Initialize-AudioCombo($Combo, $Endpoints, [string]$NoneLabel, [string]$CurrentId, [string]$CurrentName) {
    $ids = [System.Collections.ArrayList]::new()
    [void]$Combo.Items.Add($NoneLabel)
    [void]$ids.Add('')
    foreach ($ep in $Endpoints) {
        [void]$Combo.Items.Add([string]$ep.Name)
        [void]$ids.Add([string]$ep.Id)
    }

    $selected = 0
    if ($CurrentId) {
        $found = $ids.IndexOf($CurrentId)
        if ($found -lt 0) {
            # Same device under a new ID (moved port / reinstalled): select it by name
            $match = Find-AudioEndpoint $Endpoints $CurrentId $CurrentName
            if ($match) { $found = $ids.IndexOf([string]$match.Id) }
        }
        if ($found -lt 0) {
            # Previously saved device that is currently unplugged / disabled: keep it selectable
            $label = if ($CurrentName) { $CurrentName } else { $CurrentId }
            [void]$Combo.Items.Add("$label (Not connected)")
            [void]$ids.Add($CurrentId)
            $found = $ids.Count - 1
        }
        $selected = $found
    }
    $Combo.SelectedIndex = $selected
    return ,$ids
}

function Show-AudioPickerDialog {
    param(
        [string]$Title,
        [string]$PromptText,
        [string]$NoneLabel,
        [string]$CurrentOutputId = '',
        [string]$CurrentOutputName = '',
        [string]$CurrentInputId = '',
        [string]$CurrentInputName = ''
    )

    $outs = @([AudioSwitcher]::GetEndpoints($false))
    $ins  = @([AudioSwitcher]::GetEndpoints($true))

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(620, 300)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $PromptText
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(580, 52)
    $form.Controls.Add($lbl)

    $lblOut = New-Object System.Windows.Forms.Label
    $lblOut.Text = 'Output (playback) device:'
    $lblOut.Location = New-Object System.Drawing.Point(12, 72)
    $lblOut.Size = New-Object System.Drawing.Size(580, 18)
    $form.Controls.Add($lblOut)

    $cboOut = New-Object System.Windows.Forms.ComboBox
    $cboOut.Location = New-Object System.Drawing.Point(12, 94)
    $cboOut.Size = New-Object System.Drawing.Size(580, 24)
    $cboOut.DropDownStyle = 'DropDownList'
    $form.Controls.Add($cboOut)
    $outIds = Initialize-AudioCombo $cboOut $outs $NoneLabel $CurrentOutputId $CurrentOutputName

    $lblIn = New-Object System.Windows.Forms.Label
    $lblIn.Text = 'Input (recording) device:'
    $lblIn.Location = New-Object System.Drawing.Point(12, 130)
    $lblIn.Size = New-Object System.Drawing.Size(580, 18)
    $form.Controls.Add($lblIn)

    $cboIn = New-Object System.Windows.Forms.ComboBox
    $cboIn.Location = New-Object System.Drawing.Point(12, 152)
    $cboIn.Size = New-Object System.Drawing.Size(580, 24)
    $cboIn.DropDownStyle = 'DropDownList'
    $form.Controls.Add($cboIn)
    $inIds = Initialize-AudioCombo $cboIn $ins $NoneLabel $CurrentInputId $CurrentInputName

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save Selection'
    $btnSave.Location = New-Object System.Drawing.Point(372, 200)
    $btnSave.Size = New-Object System.Drawing.Size(120, 30)
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(500, 200)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel

    try { Set-ModernStyle $form } catch { }

    $result = $form.ShowDialog()
    $picked = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $oi = $cboOut.SelectedIndex
        $ii = $cboIn.SelectedIndex
        $outId = if ($oi -ge 0) { [string]$outIds[$oi] } else { '' }
        $inId  = if ($ii -ge 0) { [string]$inIds[$ii] } else { '' }
        $outName = if ($outId) { ([string]$cboOut.Items[$oi]) -replace '\s\(Not connected\)$', '' } else { '' }
        $inName  = if ($inId)  { ([string]$cboIn.Items[$ii])  -replace '\s\(Not connected\)$', '' } else { '' }
        $picked = [pscustomobject]@{
            OutputId   = $outId
            OutputName = $outName
            InputId    = $inId
            InputName  = $inName
        }
    }
    $form.Dispose()
    return $picked
}

# ---------- Push-to-Talk Dialogs ----------
function Get-PttKeyName([int]$Vk) {
    switch ($Vk) {
        0x04 { return 'Middle Mouse Button' }
        0x05 { return 'Mouse Button 4 (Back)' }
        0x06 { return 'Mouse Button 5 (Forward)' }
        0xA0 { return 'Left Shift' }
        0xA1 { return 'Right Shift' }
        0xA2 { return 'Left Ctrl' }
        0xA3 { return 'Right Ctrl' }
        0xA4 { return 'Left Alt' }
        0xA5 { return 'Right Alt' }
        0x5B { return 'Left Win' }
        0x5C { return 'Right Win' }
    }
    $name = $null
    try { $name = [PushToTalk]::GetKeyName($Vk) } catch { }
    if (-not [string]::IsNullOrWhiteSpace($name)) { return $name }
    try { return ([System.Windows.Forms.Keys]$Vk).ToString() } catch { return ('VK 0x{0:X2}' -f $Vk) }
}

function Get-PttHotkeyText($Hotkey) {
    $parts = @()
    $m = [int]$Hotkey.Mods
    if ($m -band 1) { $parts += 'Ctrl' }
    if ($m -band 2) { $parts += 'Shift' }
    if ($m -band 4) { $parts += 'Alt' }
    if ($m -band 8) { $parts += 'Win' }
    $parts += (Get-PttKeyName ([int]$Hotkey.Vk))
    return ($parts -join ' + ')
}

function Get-PttProfileSummary($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.Ptt) { return 'Global' }
    switch ($ProfileObj.Ptt.Mode) {
        'Off'    { return 'Off' }
        'Custom' { return "Custom - $(Get-PttHotkeyModeText $ProfileObj.Ptt.HotkeyMode), $(@($ProfileObj.Ptt.Hotkeys).Count) key(s)" }
    }
    return 'Global'
}

# Records one hotkey through the global hook. Returns [pscustomobject]@{Vk;Mods} or $null.
function Show-HotkeyCaptureDialog {
    if (-not [PushToTalk]::HookInstalled) {
        [void][System.Windows.Forms.MessageBox]::Show(
            'The keyboard hook is not running, so hotkeys cannot be recorded. Check service_log.txt for details.',
            'Record Mic Hotkey',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        )
        return $null
    }

    $form = New-Object PttCaptureForm
    $form.Text = 'Record Mic Hotkey'
    $form.Size = New-Object System.Drawing.Size(470, 230)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Press the key or key combination to use as a mic hotkey.`n`n" +
        "- Hold Ctrl / Shift / Alt / Win, then press another key for a combination.`n" +
        "- Press and release a modifier on its own to use just that key (e.g. Left Ctrl).`n" +
        "- Middle and side mouse buttons (4 / 5) work too."
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(430, 76)
    $form.Controls.Add($lbl)

    $lblResult = New-Object System.Windows.Forms.Label
    $lblResult.Text = 'Waiting for a key...'
    $lblResult.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $lblResult.Location = New-Object System.Drawing.Point(12, 94)
    $lblResult.Size = New-Object System.Drawing.Size(430, 28)
    $form.Controls.Add($lblResult)

    $btnAgain = New-Object System.Windows.Forms.Button
    $btnAgain.Text = 'Record Again'
    $btnAgain.Location = New-Object System.Drawing.Point(12, 140)
    $btnAgain.Size = New-Object System.Drawing.Size(110, 30)
    $form.Controls.Add($btnAgain)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Use This Hotkey'
    $btnOk.Location = New-Object System.Drawing.Point(222, 140)
    $btnOk.Size = New-Object System.Drawing.Size(120, 30)
    $btnOk.Enabled = $false
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(350, 140)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $captured = @{ Vk = 0; Mods = 0 }

    $btnAgain.Add_Click({
        $captured.Vk = 0; $captured.Mods = 0
        $btnOk.Enabled = $false
        $lblResult.Text = 'Waiting for a key...'
        [PushToTalk]::BeginCapture()
    })

    $pollTimer = New-Object System.Windows.Forms.Timer
    $pollTimer.Interval = 30
    $pollTimer.Add_Tick({
        $vk = 0; $mods = 0
        if ([PushToTalk]::TryGetCapture([ref]$vk, [ref]$mods)) {
            $captured.Vk = $vk; $captured.Mods = $mods
            $lblResult.Text = Get-PttHotkeyText ([pscustomobject]@{ Vk = $vk; Mods = $mods })
            $btnOk.Enabled = $true
        }
    })

    [PushToTalk]::BeginCapture()
    $pollTimer.Start()
    try { Set-ModernStyle $form } catch { }
    $result = $form.ShowDialog()
    $pollTimer.Stop()
    $pollTimer.Dispose()
    [PushToTalk]::CancelCapture()
    $form.Dispose()

    if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $captured.Vk -gt 0) {
        return [pscustomobject]@{ Vk = [int]$captured.Vk; Mods = [int]$captured.Mods }
    }
    return $null
}

# Edits global (IsProfile = $false) or per-profile mic hotkey settings. Returns a new settings object, or $null on cancel.
function Show-PttSettingsDialog {
    param(
        [string]$Title,
        $Current,
        [bool]$IsProfile = $false,
        [string]$ProfileName = ''
    )
    if (-not $Current) { $Current = New-PttSettings -IsProfile $IsProfile }
    $endpoints = @([AudioSwitcher]::GetEndpoints($true))

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(660, 600)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $editControls = [System.Collections.ArrayList]::new()

    # --- Top: profile mode or global enable ---
    $cboMode = $null
    $chkEnable = $null
    if ($IsProfile) {
        $lblMode = New-Object System.Windows.Forms.Label
        $lblMode.Text = "Mic hotkeys while '$ProfileName' is active:"
        $lblMode.Location = New-Object System.Drawing.Point(12, 14)
        $lblMode.Size = New-Object System.Drawing.Size(250, 20)
        $form.Controls.Add($lblMode)

        $cboMode = New-Object System.Windows.Forms.ComboBox
        $cboMode.DropDownStyle = 'DropDownList'
        $cboMode.Location = New-Object System.Drawing.Point(266, 11)
        $cboMode.Size = New-Object System.Drawing.Size(366, 24)
        [void]$cboMode.Items.Add('Use the global mic hotkey settings')
        [void]$cboMode.Items.Add('Custom mic hotkey settings for this profile')
        [void]$cboMode.Items.Add('Mic hotkeys OFF while this profile is active')
        $cboMode.SelectedIndex = switch ($Current.Mode) { 'Custom' { 1 } 'Off' { 2 } default { 0 } }
        $form.Controls.Add($cboMode)
    } else {
        $chkEnable = New-Object System.Windows.Forms.CheckBox
        $chkEnable.Text = "Enable global mic hotkeys (used when no profile is active, and by profiles set to 'Use global')"
        $chkEnable.Location = New-Object System.Drawing.Point(12, 12)
        $chkEnable.Size = New-Object System.Drawing.Size(620, 24)
        $chkEnable.Checked = [bool]$Current.Enabled
        $form.Controls.Add($chkEnable)
    }

    # --- Hotkey mode ---
    $lblHkMode = New-Object System.Windows.Forms.Label
    $lblHkMode.Text = 'Hotkey mode:'
    $lblHkMode.Location = New-Object System.Drawing.Point(12, 52)
    $lblHkMode.Size = New-Object System.Drawing.Size(100, 20)
    $form.Controls.Add($lblHkMode)

    $cboHkMode = New-Object System.Windows.Forms.ComboBox
    $cboHkMode.DropDownStyle = 'DropDownList'
    $cboHkMode.Location = New-Object System.Drawing.Point(116, 49)
    $cboHkMode.Size = New-Object System.Drawing.Size(516, 24)
    [void]$cboHkMode.Items.Add('Push-to-Talk  -  inputs stay MUTED, and are live only while a hotkey is held')
    [void]$cboHkMode.Items.Add('Push-to-Mute  -  inputs stay LIVE, and are muted only while a hotkey is held')
    [void]$cboHkMode.Items.Add('Toggle  -  each hotkey press switches muted / live (starts muted)')
    $cboHkMode.SelectedIndex = [Math]::Max(0, [array]::IndexOf($script:PttHotkeyModes, [string]$Current.HotkeyMode))
    $form.Controls.Add($cboHkMode)
    [void]$editControls.Add($lblHkMode)
    [void]$editControls.Add($cboHkMode)

    # --- Inputs ---
    $lblIn = New-Object System.Windows.Forms.Label
    $lblIn.Text = 'Inputs controlled by the hotkeys (microphones, line-in, etc.):'
    $lblIn.Location = New-Object System.Drawing.Point(12, 88)
    $lblIn.Size = New-Object System.Drawing.Size(620, 18)
    $form.Controls.Add($lblIn)

    $clbIn = New-Object System.Windows.Forms.CheckedListBox
    $clbIn.Location = New-Object System.Drawing.Point(12, 110)
    $clbIn.Size = New-Object System.Drawing.Size(620, 124)
    $clbIn.CheckOnClick = $true
    $clbIn.HorizontalScrollbar = $true
    $form.Controls.Add($clbIn)

    $inIds = [System.Collections.ArrayList]::new()
    $inNames = [System.Collections.ArrayList]::new()
    $savedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($inp in @($Current.Inputs)) { if ($inp -and $inp.Id) { [void]$savedIds.Add([string]$inp.Id) } }
    foreach ($ep in $endpoints) {
        $idx = $clbIn.Items.Add([string]$ep.Name)
        [void]$inIds.Add([string]$ep.Id)
        [void]$inNames.Add([string]$ep.Name)
        if ($savedIds.Contains([string]$ep.Id)) { $clbIn.SetItemChecked($idx, $true) }
    }
    foreach ($inp in @($Current.Inputs)) {
        if ($inp -and $inp.Id -and -not ($inIds -contains [string]$inp.Id)) {
            # Saved input that is currently unplugged / disabled: keep it selectable
            $label = if ($inp.Name) { [string]$inp.Name } else { [string]$inp.Id }
            $idx = $clbIn.Items.Add("$label (Not connected)")
            [void]$inIds.Add([string]$inp.Id)
            [void]$inNames.Add($label)
            $clbIn.SetItemChecked($idx, $true)
        }
    }
    [void]$editControls.Add($lblIn)
    [void]$editControls.Add($clbIn)

    # --- Hotkeys ---
    $lblHk = New-Object System.Windows.Forms.Label
    $lblHk.Text = 'Hotkeys - any one of them works:'
    $lblHk.Location = New-Object System.Drawing.Point(12, 246)
    $lblHk.Size = New-Object System.Drawing.Size(620, 18)
    $form.Controls.Add($lblHk)

    $lstHk = New-Object System.Windows.Forms.ListBox
    $lstHk.Location = New-Object System.Drawing.Point(12, 268)
    $lstHk.Size = New-Object System.Drawing.Size(470, 134)
    $form.Controls.Add($lstHk)

    $hotkeys = [System.Collections.ArrayList]::new()
    foreach ($hk in @($Current.Hotkeys)) {
        if ($hk -and [int]$hk.Vk -gt 0) {
            [void]$hotkeys.Add([pscustomobject]@{ Vk = [int]$hk.Vk; Mods = [int]$hk.Mods })
            [void]$lstHk.Items.Add((Get-PttHotkeyText $hk))
        }
    }

    $btnAddHk = New-Object System.Windows.Forms.Button
    $btnAddHk.Text = 'Add Hotkey...'
    $btnAddHk.Location = New-Object System.Drawing.Point(492, 268)
    $btnAddHk.Size = New-Object System.Drawing.Size(140, 30)
    $form.Controls.Add($btnAddHk)

    $btnRemHk = New-Object System.Windows.Forms.Button
    $btnRemHk.Text = 'Remove Selected'
    $btnRemHk.Location = New-Object System.Drawing.Point(492, 304)
    $btnRemHk.Size = New-Object System.Drawing.Size(140, 30)
    $form.Controls.Add($btnRemHk)

    $btnAddHk.Add_Click({
        $form.TopMost = $false
        $newHk = Show-HotkeyCaptureDialog
        $form.TopMost = $true
        if ($newHk) {
            $dup = $hotkeys | Where-Object { $_.Vk -eq $newHk.Vk -and $_.Mods -eq $newHk.Mods }
            if ($dup) {
                [void][System.Windows.Forms.MessageBox]::Show(
                    "'$(Get-PttHotkeyText $newHk)' is already in the list.",
                    'Duplicate Hotkey',
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                )
            } else {
                [void]$hotkeys.Add($newHk)
                [void]$lstHk.Items.Add((Get-PttHotkeyText $newHk))
            }
        }
    })

    $btnRemHk.Add_Click({
        $sel = $lstHk.SelectedIndex
        if ($sel -ge 0) {
            $hotkeys.RemoveAt($sel)
            $lstHk.Items.RemoveAt($sel)
        }
    })

    [void]$editControls.Add($lblHk)
    [void]$editControls.Add($lstHk)
    [void]$editControls.Add($btnAddHk)
    [void]$editControls.Add($btnRemHk)

    # --- Release delay (Push-to-Talk / Push-to-Mute only) ---
    $lblDelay = New-Object System.Windows.Forms.Label
    $lblDelay.Text = 'Release delay (ms) - the held state lasts this long after the hotkey is released (0 - 1000):'
    $lblDelay.Location = New-Object System.Drawing.Point(12, 418)
    $lblDelay.Size = New-Object System.Drawing.Size(520, 20)
    $form.Controls.Add($lblDelay)

    $numDelay = New-Object System.Windows.Forms.NumericUpDown
    $numDelay.Location = New-Object System.Drawing.Point(540, 415)
    $numDelay.Size = New-Object System.Drawing.Size(92, 24)
    $numDelay.Minimum = 0
    $numDelay.Maximum = 1000
    $numDelay.Increment = 10
    $numDelay.Value = [Math]::Max(0, [Math]::Min(1000, [int]$Current.DelayMs))
    $form.Controls.Add($numDelay)

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text = 'Hotkeys are not blocked: the key still reaches your game/app. Inputs are unmuted again when mic hotkeys are turned off, suspended or the app exits.'
    $lblNote.Location = New-Object System.Drawing.Point(12, 452)
    $lblNote.Size = New-Object System.Drawing.Size(620, 34)
    $lblNote.ForeColor = [System.Drawing.SystemColors]::GrayText
    $form.Controls.Add($lblNote)

    # --- Buttons ---
    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save'
    $btnSave.Location = New-Object System.Drawing.Point(432, 506)
    $btnSave.Size = New-Object System.Drawing.Size(100, 30)
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(540, 506)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel

    # Enable/disable controls: profile mode must be Custom; the delay doesn't apply to Toggle.
    $applyUiState = {
        $editable = if ($IsProfile) { $cboMode.SelectedIndex -eq 1 } else { $true }
        foreach ($c in $editControls) { Set-UiEnabled $c $editable }
        $delayOn = $editable -and ($cboHkMode.SelectedIndex -ne 2)
        $lblDelay.Enabled = $delayOn
        Set-UiEnabled $numDelay $delayOn
    }
    & $applyUiState
    $cboHkMode.Add_SelectedIndexChanged({ & $applyUiState })
    if ($IsProfile) { $cboMode.Add_SelectedIndexChanged({ & $applyUiState }) }

    try { Set-ModernStyle $form } catch { }

    $result = $form.ShowDialog()
    $picked = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $picked = New-PttSettings -IsProfile $IsProfile
        if ($IsProfile) {
            $picked.Mode = switch ($cboMode.SelectedIndex) { 1 { 'Custom' } 2 { 'Off' } default { 'Global' } }
        } else {
            $picked.Enabled = $chkEnable.Checked
        }
        $picked.HotkeyMode = $script:PttHotkeyModes[[Math]::Max(0, $cboHkMode.SelectedIndex)]
        $selInputs = @()
        foreach ($ci in $clbIn.CheckedIndices) {
            $selInputs += [pscustomobject]@{ Id = [string]$inIds[$ci]; Name = [string]$inNames[$ci] }
        }
        $picked.Inputs  = @($selInputs)
        $picked.Hotkeys = @($hotkeys | ForEach-Object { [pscustomobject]@{ Vk = [int]$_.Vk; Mods = [int]$_.Mods } })
        $picked.DelayMs = [int]$numDelay.Value

        $isOn = if ($IsProfile) { $picked.Mode -eq 'Custom' } else { $picked.Enabled }
        if ($isOn -and ($picked.Inputs.Count -eq 0 -or $picked.Hotkeys.Count -eq 0)) {
            [void][System.Windows.Forms.MessageBox]::Show(
                "Saved, but mic hotkeys won't do anything here until at least one input AND one hotkey are selected.",
                $Title,
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            )
        }
    }
    $form.Dispose()
    return $picked
}

function New-CustomProfileWizard {
    $rawName = [Microsoft.VisualBasic.Interaction]::InputBox(
        "Enter a name for the new profile (e.g., Space, Racing, Flight):",
        "Create New Controller Profile",
        ""
    )
    $profileName = $rawName.Trim()
    if ([string]::IsNullOrWhiteSpace($profileName)) { return }

    if ($script:Profiles | Where-Object { $_.Name -ieq $profileName }) {
        [void][System.Windows.Forms.MessageBox]::Show(
            "A profile named '$profileName' already exists. Please choose a unique name.",
            'Duplicate Profile Name',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        return
    }

    # Step 1: Pick game controllers from the interactive device list
    $pickedIds = Show-ControllerPickerDialog -ProfileName $profileName
    if ($null -eq $pickedIds) {
        $continueWithoutDevs = [System.Windows.Forms.MessageBox]::Show(
            "No controllers were selected for '$profileName'. Do you still want to continue creating this profile?",
            "Continue Without Controllers?",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($continueWithoutDevs -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $deviceIds = @()
    } else {
        $deviceIds = @($pickedIds)
    }

    # Step 2: Select trigger executables
    $triggerExes = @()
    $trigPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Would you like to select trigger game/launcher executables (.exe) that automatically activate '$profileName'?",
        "Trigger Executables for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($trigPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $triggerExes = Select-MultipleExes "Select Trigger Executables for '$profileName' (Hold Ctrl for multiple)"
    }

    # Step 3: Ask if there are secondary applications to launch
    $secondaryExes = @()
    $secPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Are there any secondary applications (e.g., JoyToKey, SimHub, CrewChief, VoiceAttack) to launch automatically when '$profileName' activates?",
        "Secondary Applications for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($secPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $secondaryExes = Select-MultipleExes "Select Secondary Applications to Launch for '$profileName'"
    }

    # Step 4: Optional Windows default audio devices while this profile is active
    $audioOutId = ''; $audioOutName = ''; $audioInId = ''; $audioInName = ''
    $audioPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Would you like Windows' default audio output/input devices to change while '$profileName' is active?",
        "Audio Devices for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($audioPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $audioRes = Show-AudioPickerDialog -Title "Audio Devices - $profileName" `
            -PromptText "Choose the audio devices Windows should use while '$profileName' is active. '(Use main default)' falls back to the main default audio setting." `
            -NoneLabel '(Use main default)'
        if ($null -ne $audioRes) {
            $audioOutId = $audioRes.OutputId; $audioOutName = $audioRes.OutputName
            $audioInId  = $audioRes.InputId;  $audioInName  = $audioRes.InputName
        }
    }
    $audioSummary = if ($audioOutId -or $audioInId) { 'Yes' } else { 'No (uses main default)' }

    # Step 5: Optional profile-specific mic hotkeys (push-to-talk / push-to-mute / toggle)
    $ptt = New-PttSettings -IsProfile $true
    $pttPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Would you like '$profileName' to use its own mic hotkeys (Push-to-Talk, Push-to-Mute or Toggle)?`n`nChoose No to use the global mic hotkey settings (you can change this later from Manage Profiles).",
        "Mic Hotkeys for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($pttPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $seed = New-PttSettings -IsProfile $true
        $seed.Mode = 'Custom'
        $pttRes = Show-PttSettingsDialog -Title "Mic Hotkeys - $profileName" -Current $seed -IsProfile $true -ProfileName $profileName
        if ($null -ne $pttRes) { $ptt = $pttRes }
    }

    $newProfile = New-ProfileObject $profileName
    $newProfile.DeviceIds       = @($deviceIds)
    $newProfile.TriggerExes     = @($triggerExes)
    $newProfile.SecondaryExes   = @($secondaryExes)
    $newProfile.AudioOutputId   = [string]$audioOutId
    $newProfile.AudioOutputName = [string]$audioOutName
    $newProfile.AudioInputId    = [string]$audioInId
    $newProfile.AudioInputName  = [string]$audioInName
    $newProfile.Ptt             = $ptt

    [void]$script:Profiles.Add($newProfile)
    Save-Config
    Rebuild-ContextMenu
    Write-Log "Created profile '$profileName' (Devices: $($deviceIds.Count), Triggers: $($triggerExes.Count), Secondary Apps: $($secondaryExes.Count))."

    if ($script:ActiveProfileName -eq $profileName) {
        Apply-ProfileState -TargetProfileName $profileName -ForceReapply $true
    }
    Update-PttEngine

    [void][System.Windows.Forms.MessageBox]::Show(
        "Profile '$profileName' created!`n`n- Controllers associated: $($deviceIds.Count)`n- Trigger executables: $($triggerExes.Count)`n- Secondary apps to launch: $($secondaryExes.Count)`n- Custom audio devices: $audioSummary`n- Mic hotkeys: $(Get-PttProfileSummary $newProfile)",
        'Profile Created',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    )
}

# ---------- Audio mirroring (PowerShell side) ----------
$script:MirrorSig = ''
$script:MirrorLastStart = [DateTime]::MinValue
$script:MirrorTargetsNow = @()
$script:AudioFormatBackup = @{}

function ConvertTo-MirrorTargets($Raw) {
    return @(@($Raw) | Where-Object { $_ -and $_.Id } | ForEach-Object {
        [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name; DelayMs = [Math]::Max(0, [Math]::Min(500, [int]$_.DelayMs)) }
    })
}

# Mirror targets that apply right now: the active profile's own list, none, or the main list
function Get-EffectiveMirror {
    $prof = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    if ($prof) {
        if ($prof.MirrorMode -eq 'Off') { return [pscustomobject]@{ Targets = @(); Source = "profile '$($prof.Name)' (off)" } }
        if ($prof.MirrorMode -eq 'Custom') { return [pscustomobject]@{ Targets = @($prof.MirrorTargets); Source = "profile '$($prof.Name)'"; Owner = $prof } }
    }
    return [pscustomobject]@{ Targets = @($script:DefaultAudio.MirrorTargets); Source = 'main'; Owner = $null }
}

# Starts, restarts or stops the mirror engine to match the current settings and default output
function Update-AudioMirror([switch]$Force) {
    if (-not $script:AudioMirrorOk) { return }
    try {
        [AudioMirrorNs.AudioMirror]::PauseAfterSec = [int]$script:AppSettings.MirrorPauseSec
        $eff = Get-EffectiveMirror
        $eps = @([AudioSwitcher]::GetEndpoints($false))
        $defId = [AudioMirrorNs.AudioMirror]::DefaultRenderId()
        $resolved = @()
        $healed = $false
        foreach ($t in @($eff.Targets)) {
            $m = Find-AudioEndpoint $eps ([string]$t.Id) ([string]$t.Name)
            if (-not $m) { continue }
            if ($m.Id -ne $t.Id) { $t.Id = [string]$m.Id; $t.Name = [string]$m.Name; $healed = $true }
            if ($m.Id -eq $defId) { continue }   # never mirror a device into itself
            $resolved += [pscustomobject]@{ Id = [string]$m.Id; Name = [string]$m.Name; DelayMs = [int]$t.DelayMs }
        }
        if ($healed) { try { Save-Config } catch { } }
        $buffer = [int]$script:AppSettings.MirrorBufferMs
        $sig = "$defId|$buffer|" + ((@($resolved | ForEach-Object { "$($_.Id)@$($_.DelayMs)" })) -join ',')
        if ($resolved.Count -eq 0) {
            if ([AudioMirrorNs.AudioMirror]::Running) { [AudioMirrorNs.AudioMirror]::Stop(); Write-Log 'Audio mirroring stopped.' }
            $script:MirrorSig = ''; $script:MirrorTargetsNow = @()
            return
        }
        if (-not $Force -and $sig -eq $script:MirrorSig -and [AudioMirrorNs.AudioMirror]::Running) { return }
        [AudioMirrorNs.AudioMirror]::Start('', [string[]]@($resolved | ForEach-Object { $_.Id }), [int[]]@($resolved | ForEach-Object { $_.DelayMs }), $buffer)
        $script:MirrorSig = $sig
        $script:MirrorTargetsNow = $resolved
        $script:MirrorLastStart = [DateTime]::UtcNow
        Write-Log "Audio mirroring ($($eff.Source)): default output -> $((@($resolved | ForEach-Object { "$($_.Name)$(if ($_.DelayMs) { " +$($_.DelayMs) ms" })" })) -join ', ') (buffer $buffer ms)."
    } catch { Write-Log "Audio mirroring error: $($_.Exception.Message)" }
}

# Every few seconds: restart if the default output changed, the engine died, or a target dropped out
function Test-AudioMirrorHealth {
    if (-not $script:AudioMirrorOk -or -not $script:MirrorSig) { return }
    $p = [AudioMirrorNs.AudioMirror]::Paused
    if ($p -ne [bool]$script:MirrorWasPaused) {
        $script:MirrorWasPaused = $p
        Write-Log $(if ($p) { "Audio mirroring paused after $($script:AppSettings.MirrorPauseSec) s of silence (streams closed; the PC can sleep)." } else { 'Audio mirroring resumed (sound detected).' }) 'Debug'
    }
    $since = ([DateTime]::UtcNow - $script:MirrorLastStart).TotalSeconds
    $running = [AudioMirrorNs.AudioMirror]::Running
    $src = [AudioMirrorNs.AudioMirror]::SourceId
    $def = [AudioMirrorNs.AudioMirror]::DefaultRenderId()
    $dead = @([AudioMirrorNs.AudioMirror]::Status() | Where-Object { $_ -like 'TGT|*' -and ($_ -split '\|')[2] -eq '0' })
    if ((-not $running -or ($def -and $src -and $def -ne $src)) -and $since -gt 3) {
        if (-not $running -and [AudioMirrorNs.AudioMirror]::LastError) { Write-Log "Audio mirroring stopped: $([AudioMirrorNs.AudioMirror]::LastError). Restarting." }
        Update-AudioMirror -Force
    } elseif ($dead.Count -and $since -gt 30) {
        Write-Log "Audio mirroring: $($dead.Count) device(s) dropped out ($((@($dead | ForEach-Object { ($_ -split '\|', 7)[6] })) -join '; ')). Restarting."
        Update-AudioMirror -Force
    }
}

# Live per-device status text: id -> "~ 18 ms" / error
function Get-AudioMirrorStatusMap {
    $map = @{}
    if (-not $script:AudioMirrorOk) { return $map }
    $isPaused = [AudioMirrorNs.AudioMirror]::Paused
    foreach ($l in @([AudioMirrorNs.AudioMirror]::Status())) {
        $x = $l -split '\|', 7
        if ($x[0] -ne 'TGT') { continue }
        $map[$x[1]] = if ($isPaused -and $x[2] -eq '1') { 'Paused (silent) - PC can sleep' } elseif ($x[2] -eq '1') { "Mirroring, ~$([Math]::Round([double]::Parse($x[3], [Globalization.CultureInfo]::InvariantCulture))) ms$(if ([int]$x[4] -gt 0) { ", $($x[4]) dropout(s)" })" } else { "Error: $($x[6])" }
    }
    return $map
}

# Fills a ticked list of output devices for choosing mirror targets
function Fill-MirrorList($Lv, $Targets) {
    $Lv.Tag = 'filling'
    $Lv.BeginUpdate()
    try {
        $Lv.Items.Clear()
        $eps = @()
        try { $eps = @([AudioSwitcher]::GetEndpoints($false)) } catch { }
        $status = Get-AudioMirrorStatusMap
        $used = @{}
        foreach ($ep in $eps) {
            $t = @($Targets | Where-Object { $_ -and ($_.Id -eq $ep.Id -or ((Get-AudioNameKey $_.Name) -and (Get-AudioNameKey $_.Name) -eq (Get-AudioNameKey $ep.Name))) } | Select-Object -First 1)
            $it = New-Object System.Windows.Forms.ListViewItem([string]$ep.Name)
            [void]$it.SubItems.Add($(if ($t.Count) { [string]$t[0].DelayMs } else { '0' }))
            [void]$it.SubItems.Add([string]$status[[string]$ep.Id])
            $it.Tag = [pscustomobject]@{ Id = [string]$ep.Id; Name = [string]$ep.Name }
            $it.Checked = [bool]$t.Count
            if ($t.Count) { $used[[string]$t[0].Id] = $true }
            [void]$Lv.Items.Add($it)
        }
        foreach ($t in @($Targets | Where-Object { $_ -and -not $used.ContainsKey([string]$_.Id) })) {
            $it = New-Object System.Windows.Forms.ListViewItem("$($t.Name) (Not connected)")
            [void]$it.SubItems.Add([string]$t.DelayMs)
            [void]$it.SubItems.Add('')
            $it.Tag = [pscustomobject]@{ Id = [string]$t.Id; Name = [string]$t.Name }
            $it.Checked = $true
            $it.ForeColor = $script:Theme.Muted
            [void]$Lv.Items.Add($it)
        }
    } finally { $Lv.EndUpdate(); $Lv.Tag = $null }
}

function Get-MirrorListTargets($Lv) {
    return @($Lv.Items | Where-Object { $_.Checked } | ForEach-Object {
        $d = 0; [void][int]::TryParse([string]$_.SubItems[1].Text, [ref]$d)
        [pscustomobject]@{ Id = [string]$_.Tag.Id; Name = [string]$_.Tag.Name; DelayMs = [Math]::Max(0, [Math]::Min(500, $d)) }
    })
}

# Refreshes the Status column of a mirror list without rebuilding it
function Update-MirrorListStatus($Lv) {
    if (-not $Lv -or $Lv.Items.Count -eq 0) { return }
    $status = Get-AudioMirrorStatusMap
    foreach ($it in $Lv.Items) { $it.SubItems[2].Text = [string]$status[[string]$it.Tag.Id] }
}

# Sets every connected audio device (outputs and inputs) to 48 kHz at its best supported bit depth, with undo
function Test-IsRenderId([string]$Id) { return $Id -like '{0.0.0.*' }   # capture endpoints start with {0.0.1.

# Preferred sample rates, best first: 48 kHz is what Windows, games and most hardware run natively;
# higher rates only add CPU and buffer cost for mirroring with no audible gain.
$script:FormatRatePref = @(48000, 44100, 96000, 88200, 192000, 176400)

function ConvertFrom-FormatProbe([string]$Text) {
    $map = @{}
    foreach ($part in @($Text -split ',' | Where-Object { $_ })) {
        $kv = $part -split ':'
        if ($kv.Count -eq 2) { $map[[int]$kv[0]] = [int]$kv[1] }
    }
    return $map
}

# Works out one common rate for a group of devices of the same kind. Outputs and inputs are
# never compared with each other: call this once per kind.
function Get-FormatPlan([object[]]$Devs) {
    $probed = @($Devs | Where-Object { $_.Supported.Count -gt 0 })
    $rate = 0
    foreach ($r in $script:FormatRatePref) {
        if ($probed.Count -and @($probed | Where-Object { $_.Supported.ContainsKey($r) }).Count -eq $probed.Count) { $rate = $r; break }
    }
    $allCommon = ($rate -ne 0)
    if (-not $allCommon) {
        # No rate every device supports: use the one most of them share (preferred order breaks ties)
        $best = -1
        foreach ($r in $script:FormatRatePref) {
            $n = @($probed | Where-Object { $_.Supported.ContainsKey($r) }).Count
            if ($n -gt $best) { $best = $n; $rate = $r }
        }
    }
    foreach ($d in $Devs) {
        $d | Add-Member -NotePropertyName TargetRate -NotePropertyValue 0 -Force
        $d | Add-Member -NotePropertyName Plan -NotePropertyValue '' -Force
        if ($d.Supported.Count -eq 0) { $d.Plan = "leave as is (couldn't check - in use by another app in exclusive mode?)" }
        elseif (-not $d.Supported.ContainsKey($rate)) { $d.Plan = "leave as is ($rate Hz not supported; it will be resampled)" }
        else {
            $d.TargetRate = $rate
            $bits = $d.Supported[$rate]
            $c = $d.Current -split '\|'
            if ($d.Current -and [int]$c[0] -eq $rate -and [int]$c[1] -eq $bits) { $d.Plan = 'already matched' }
            else { $d.Plan = "-> $rate Hz, $bits-bit" }
        }
    }
    return [pscustomobject]@{ Rate = $rate; AllCommon = $allCommon; Devices = $Devs }
}

function Invoke-MatchAudioFormats([ValidateSet('Output', 'Input')][string]$Kind = 'Output') {
    if (-not $script:AudioMirrorOk) { [void][System.Windows.Forms.MessageBox]::Show("The audio tools couldn't be loaded: $($script:AudioMirrorError)", $script:AppName); return }
    $isCap = ($Kind -eq 'Input')
    $devs = @()
    Set-Busy "Checking what each $($Kind.ToLower()) device supports..."
    try {
        foreach ($ep in @([AudioSwitcher]::GetEndpoints($isCap))) {
            $id = [string]$ep.Id
            $devs += [pscustomobject]@{
                Id        = $id
                Name      = [string]$ep.Name
                Current   = [AudioMirrorNs.AudioFormatTool]::Describe($id)
                Supported = (ConvertFrom-FormatProbe ([AudioMirrorNs.AudioFormatTool]::Probe($id)))
            }
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { Clear-Busy }
    if ($devs.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show("No connected $($Kind.ToLower()) devices were found.", $script:AppName); return }
    $plan = Get-FormatPlan $devs
    $lines = @($devs | ForEach-Object {
        $c = $_.Current -split '\|'
        $now = if ($_.Current) { "$($c[0]) Hz, $($c[1])-bit" } else { 'unknown' }
        "$($_.Name): now $now  $($_.Plan)"
    })
    $head = if ($plan.AllCommon) { "Every $($Kind.ToLower()) device supports $($plan.Rate) Hz natively, so they'll all be set to it (each at the best bit depth it supports)." }
            else { "No sample rate is supported by every $($Kind.ToLower()) device. $($plan.Rate) Hz is shared by the most, so those devices will use it; the rest stay as they are." }
    $why = if ($isCap) { 'Inputs are only compared with other inputs. Matching them helps when several microphones or capture devices are recorded or monitored together.' }
           else { 'Outputs are only compared with other outputs. Matching them lets mirroring copy audio without resampling, which keeps delay and CPU use down and avoids crackles.' }
    $todo = @($plan.Devices | Where-Object { $_.TargetRate -and $_.Plan -ne 'already matched' })
    if ($todo.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show("$head`n`n$($lines -join "`n")`n`nNothing to change.", "$($script:AppName) - $Kind formats")
        return
    }
    $msg = "$head`n`n$why`n`n$($lines -join "`n")`n`nCurrent settings are saved first; 'Undo format changes' puts them back. Audio may cut out for a moment on each changed device. Continue?"
    if (-not (Confirm-Action "Match $($Kind.ToLower()) formats" $msg)) { return }
    $wasMirror = [AudioMirrorNs.AudioMirror]::Running
    if (-not $isCap) { [AudioMirrorNs.AudioMirror]::Stop() }
    $done = @(); $failed = @()
    Set-Busy "Matching $($Kind.ToLower()) formats..."
    try {
        foreach ($d in $todo) {
            if (-not $script:AudioFormatBackup.ContainsKey($d.Id)) {
                $b = [AudioMirrorNs.AudioFormatTool]::Backup($d.Id)
                if ($b) { $script:AudioFormatBackup[$d.Id] = $b }
            }
            $r = [AudioMirrorNs.AudioFormatTool]::SetFormat($d.Id, [int]$d.TargetRate)
            if ($r) { $done += "$($d.Name): $r" } else { $failed += $d.Name }
            [System.Windows.Forms.Application]::DoEvents()
        }
        Save-Config
    } finally { Clear-Busy "$Kind formats updated." }
    Write-Log "Matched $($Kind.ToLower()) formats at $($plan.Rate) Hz: $($done -join '; ')$(if ($failed.Count) { " | refused: $($failed -join ', ')" })"
    if (-not $isCap -and ($wasMirror -or $script:MirrorSig)) { Update-AudioMirror -Force }
    $text = "Changed:`n- $($done -join "`n- ")"
    if ($done.Count -eq 0) { $text = 'No device accepted the change.' }
    if ($failed.Count) { $text += "`n`nThe device refused the change:`n- $($failed -join "`n- ")" }
    [void][System.Windows.Forms.MessageBox]::Show($text, "$($script:AppName) - $Kind formats")
}

function Undo-AudioFormats {
    if ($script:AudioFormatBackup.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('There are no saved audio formats to restore.', $script:AppName); return }
    $keys = @($script:AudioFormatBackup.Keys)
    $outKeys = @($keys | Where-Object { Test-IsRenderId $_ })
    $inKeys = @($keys | Where-Object { -not (Test-IsRenderId $_) })

    $f = New-Object System.Windows.Forms.Form
    $f.Text = "$($script:AppName) - Undo format changes"; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.StartPosition = 'CenterParent'; $f.ClientSize = New-Object System.Drawing.Size(360, 150); $f.Font = $script:UI.Form.Font
    $lb = New-Object System.Windows.Forms.Label; $lb.Text = 'Put back the formats saved before matching for:'; $lb.Location = New-Object System.Drawing.Point(14, 14); $lb.AutoSize = $true
    $co = New-Object System.Windows.Forms.CheckBox; $co.Text = "Output devices ($($outKeys.Count))"; $co.Location = New-Object System.Drawing.Point(18, 44); $co.AutoSize = $true; $co.Enabled = ($outKeys.Count -gt 0); $co.Checked = $co.Enabled
    $ci = New-Object System.Windows.Forms.CheckBox; $ci.Text = "Input devices ($($inKeys.Count))"; $ci.Location = New-Object System.Drawing.Point(18, 72); $ci.AutoSize = $true; $ci.Enabled = ($inKeys.Count -gt 0); $ci.Checked = $ci.Enabled
    $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Restore'; $ok.DialogResult = 'OK'; $ok.Location = New-Object System.Drawing.Point(176, 108); $ok.Size = New-Object System.Drawing.Size(80, 28)
    $cn = New-Object System.Windows.Forms.Button; $cn.Text = 'Cancel'; $cn.DialogResult = 'Cancel'; $cn.Location = New-Object System.Drawing.Point(264, 108); $cn.Size = New-Object System.Drawing.Size(80, 28)
    $f.Controls.AddRange(@($lb, $co, $ci, $ok, $cn)); $f.AcceptButton = $ok; $f.CancelButton = $cn
    try { Set-ModernStyle $f } catch { }
    $res = $f.ShowDialog($script:UI.Form)
    $doOut = $co.Checked; $doIn = $ci.Checked
    $f.Dispose()
    if ($res -ne 'OK' -or -not ($doOut -or $doIn)) { return }

    $wasMirror = [bool]$script:MirrorSig
    if ($doOut) { [AudioMirrorNs.AudioMirror]::Stop() }
    $okN = 0; $todo = @()
    if ($doOut) { $todo += $outKeys }
    if ($doIn) { $todo += $inKeys }
    foreach ($id in $todo) {
        if ([AudioMirrorNs.AudioFormatTool]::Restore($id, [string]$script:AudioFormatBackup[$id])) { $okN++; $script:AudioFormatBackup.Remove($id) }
    }
    Save-Config
    $which = if ($doOut -and $doIn) { 'outputs and inputs' } elseif ($doOut) { 'outputs' } else { 'inputs' }
    Write-Log "Restored the saved audio format of $okN device(s) ($which)."
    if ($doOut -and $wasMirror) { Update-AudioMirror -Force }
    $left = $todo.Count - $okN
    $msg = "Restored $okN device(s)."
    if ($left -gt 0) { $msg += " $left couldn't be restored (not connected?) and are kept for next time." }
    [void][System.Windows.Forms.MessageBox]::Show($msg, $script:AppName)
}

Load-Config

# ---------- Hardware & Secondary App Execution Engine ----------
$script:ActiveProfileName   = ''
$script:ManualOverrideName  = ''
$script:IsPaused            = $false

$script:AudioStartupApplied = $false

function Get-AllManagedDeviceIds {
    $allIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($prof in $script:Profiles) {
        foreach ($id in $prof.DeviceIds) {
            if ($id) { [void]$allIds.Add($id) }
        }
    }
    return @($allIds)
}

# ---------- Extra interfaces that follow their controller (per profile, opt-in) ----------
# A controller often has other HID interfaces under the same VID/PID (a dash's lights, a stick's vendor channel).
# Profiles with IncludeRelated switch those on and off together with their controllers.
function Test-IsGameControllerPnp($Dev) {
    if ($Dev.PSObject.Properties['IsGameController']) { return [bool]$Dev.IsGameController }   # device-scan entry
    if ($Dev.PSObject.Properties['Kind'] -and $Dev.Kind -in @('Keyboard', 'Mouse')) { return $true }
    return ($Dev.FriendlyName -like '*game controller*' -or (@($Dev.HardwareID) -match 'HID_DEVICE_SYSTEM_GAME').Count -gt 0)
}

# Profile name -> extra interface instance IDs, for every profile that has the option on.
# One PnP query covers all profiles. $Pnp can be passed in to reuse a query.
function Get-ProfileRelatedMap($Pnp = $null) {
    $map = @{}
    $want = @($script:Profiles | Where-Object { $_.IncludeRelated -and @($_.DeviceIds).Count })
    if ($want.Count -eq 0) { return $map }
    $managed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in (Get-AllManagedDeviceIds)) { [void]$managed.Add($id) }
    if ($null -eq $Pnp) { $Pnp = @(Get-PnpDevice -PresentOnly -Class HIDClass -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'HID\*' }) }
    foreach ($p in $want) {
        $ids = [System.Collections.Generic.List[string]]::new()
        foreach ($cid in @($p.DeviceIds)) {
            $vp = ConvertTo-VidPid ([string]$cid)
            if (-not $vp) { continue }
            foreach ($d in $Pnp) {
                $iid = [string]$d.InstanceId
                if ((ConvertTo-VidPid $iid) -ne $vp) { continue }
                if ($managed.Contains($iid) -or $ids.Contains($iid)) { continue }   # controllers themselves stay with their own profiles
                if (Test-IsGameControllerPnp $d) { continue }                       # another joystick, not an extra interface
                $ids.Add($iid)
            }
        }
        $map[$p.Name] = @($ids)
    }
    return $map
}

# How many extra interfaces this profile would switch with its ticked controllers
function Get-RelatedSummary($ProfileObj, [string[]]$DeviceIds) {
    $saved = $ProfileObj.IncludeRelated; $savedIds = $ProfileObj.DeviceIds
    try {
        $ProfileObj.IncludeRelated = $true; $ProfileObj.DeviceIds = @($DeviceIds)
        $m = if ($null -ne $script:DeviceCache) { Get-ProfileRelatedMap @($script:DeviceCache | Where-Object { $_ -and $_.InstanceId -like 'HID\*' }) } else { Get-ProfileRelatedMap }
        $ids = @($m[$ProfileObj.Name])
    } finally { $ProfileObj.IncludeRelated = $saved; $ProfileObj.DeviceIds = $savedIds }
    return $ids.Count
}

# ---------- Hidden devices (kept out of every profile's controller list) ----------
function Test-DeviceHidden([string]$InstanceId) {
    return (@($script:AppSettings.HiddenDevices) -contains $InstanceId)
}

function Set-DevicesHidden([string[]]$InstanceIds, [bool]$Hide) {
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @($script:AppSettings.HiddenDevices)) { if ($x) { $list.Add([string]$x) } }
    $n = 0
    foreach ($id in @($InstanceIds | Where-Object { $_ })) {
        $has = $list.Contains($id)
        if ($Hide -and -not $has) { $list.Add($id); $n++ }
        elseif (-not $Hide -and $has) { [void]$list.Remove($id); $n++ }
    }
    if ($n -eq 0) { return }
    $script:AppSettings.HiddenDevices = @($list)
    Save-Config
    Write-Log "$(if ($Hide) { 'Hid' } else { 'Unhid' }) $n device(s) $(if ($Hide) { 'from' } else { 'in' }) profile lists."
    Fill-ControllerList
    Fill-DeviceList
    Update-DevHideButton
}

# The Devices tab button reads Unhide when every selected device is hidden
function Update-DevHideButton {
    $ui = $script:UI
    if (-not $ui -or -not $ui.BtnDevHide) { return }
    $ids = @($ui.DevList.SelectedItems | ForEach-Object { [string]$_.Tag })
    $allHidden = ($ids.Count -gt 0 -and @($ids | Where-Object { -not (Test-DeviceHidden $_) }).Count -eq 0)
    $ui.BtnDevHide.Text = if ($allHidden) { 'Unhide' } else { 'Hide from profiles' }
    $ui.BtnDevHide.Enabled = ($ids.Count -gt 0)
}

function Set-DeviceStateById([string]$InstanceId, [bool]$Enable) {
    $dev = Get-PnpDevice -InstanceId $InstanceId -ErrorAction SilentlyContinue
    if (-not $dev -or $dev.Status -eq 'Unknown') { return }

    if ($Enable -and $dev.Status -ne 'OK') {
        Enable-PnpDevice -InstanceId $InstanceId -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log "Enabled device: $InstanceId"
    } elseif ($Enable) {
        Write-Log "Device already enabled: $InstanceId" 'Debug'
    } elseif (-not $Enable -and $dev.Status -eq 'OK') {
        Disable-PnpDevice -InstanceId $InstanceId -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log "Disabled device: $InstanceId"
    }
}

# Names of running processes, lower-case; one snapshot is shared by every check made within ~1 s
$script:ProcSnap = $null
$script:ProcSnapTime = [DateTime]::MinValue
function Get-RunningProcessNames {
    if ($null -eq $script:ProcSnap -or ([DateTime]::UtcNow - $script:ProcSnapTime).TotalMilliseconds -gt 1000) {
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
            try { [void]$set.Add($p.ProcessName) } catch { } finally { $p.Dispose() }
        }
        $script:ProcSnap = $set
        $script:ProcSnapTime = [DateTime]::UtcNow
    }
    return ,$script:ProcSnap
}

function Test-AnyProcessRunning([string[]]$ProcessNames) {
    if (-not $ProcessNames -or $ProcessNames.Count -eq 0) { return $false }
    $set = Get-RunningProcessNames
    foreach ($n in $ProcessNames) { if ($n -and $set.Contains($n)) { return $true } }
    return $false
}

function Get-ProcessNamesFromPaths([string[]]$ExePaths) {
    if (-not $ExePaths) { return @() }
    return @($ExePaths | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) })
}

function Stop-SecondaryAppsForProfile($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.SecondaryExes) { return }
    foreach ($exePath in $ProfileObj.SecondaryExes) {
        if (-not $exePath) { continue }
        $procName = [System.IO.Path]::GetFileNameWithoutExtension($exePath)
        if (Test-AnyProcessRunning @($procName)) {
            Stop-Process -Name $procName -Force -ErrorAction SilentlyContinue
            Write-Log "Closed secondary app '$procName' for profile '$($ProfileObj.Name)'."
        }
    }
}

function Start-SecondaryAppsForProfile($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.SecondaryExes) { return }
    foreach ($exePath in $ProfileObj.SecondaryExes) {
        if (-not $exePath -or -not (Test-Path -LiteralPath $exePath)) { continue }
        $procName = [System.IO.Path]::GetFileNameWithoutExtension($exePath)
        if (-not (Test-AnyProcessRunning @($procName))) {
            try {
                Start-Process -FilePath $exePath
                Write-Log "Launched secondary app '$procName' for profile '$($ProfileObj.Name)'."
            } catch {
                Write-Log "Failed to launch '$exePath': $($_.Exception.Message)"
            }
        }
    }
}

# Picks the audio device to use for one direction: the profile's choice first, then the main default.
# A choice is skipped if that device is not currently connected/active.
function Resolve-AudioTarget([bool]$Capture, $ProfileObj) {
    $candidates = @()
    if ($ProfileObj) {
        if ($Capture) {
            $candidates += [pscustomobject]@{ Id = [string]$ProfileObj.AudioInputId; Name = [string]$ProfileObj.AudioInputName; Source = "profile '$($ProfileObj.Name)'" }
        } else {
            $candidates += [pscustomobject]@{ Id = [string]$ProfileObj.AudioOutputId; Name = [string]$ProfileObj.AudioOutputName; Source = "profile '$($ProfileObj.Name)'" }
        }
    }
    if ($Capture) {
        $candidates += [pscustomobject]@{ Id = [string]$script:DefaultAudio.InputId; Name = [string]$script:DefaultAudio.InputName; Source = 'main default' }
    } else {
        $candidates += [pscustomobject]@{ Id = [string]$script:DefaultAudio.OutputId; Name = [string]$script:DefaultAudio.OutputName; Source = 'main default' }
    }

    $active = @([AudioSwitcher]::GetEndpoints($Capture))
    $kind = if ($Capture) { 'input' } else { 'output' }
    foreach ($c in $candidates) {
        if (-not $c.Id) { continue }
        if ($active | Where-Object { $_.Id -eq $c.Id }) { return $c }
        # Windows gives a USB audio device a new ID (and a "2- " name) when it moves port or is reinstalled
        $match = Find-AudioEndpoint $active $c.Id $c.Name
        if ($match) {
            Write-Log "Audio $kind '$($c.Name)' ($($c.Source)) has a new Windows ID; using '$($match.Name)' and updating the saved setting."
            if ($c.Source -like 'profile*' -and $ProfileObj) {
                if ($Capture) { $ProfileObj.AudioInputId = [string]$match.Id; $ProfileObj.AudioInputName = [string]$match.Name }
                else { $ProfileObj.AudioOutputId = [string]$match.Id; $ProfileObj.AudioOutputName = [string]$match.Name }
            } else {
                if ($Capture) { $script:DefaultAudio.InputId = [string]$match.Id; $script:DefaultAudio.InputName = [string]$match.Name }
                else { $script:DefaultAudio.OutputId = [string]$match.Id; $script:DefaultAudio.OutputName = [string]$match.Name }
            }
            try { Save-Config } catch { }
            return [pscustomobject]@{ Id = [string]$match.Id; Name = [string]$match.Name; Source = $c.Source }
        }
        Write-Log "Audio $kind '$($c.Name)' ($($c.Source)) isn't connected; trying the next option."
    }
    Write-Log "Audio $kind left unchanged: none of the chosen devices is connected." 'Debug'
    return $null
}

# Sets Windows default audio output + input for the given profile (or the main default when $ProfileObj is $null).
function Set-AudioForProfile($ProfileObj) {
    foreach ($capture in @($false, $true)) {
        $kind = if ($capture) { 'input' } else { 'output' }
        try {
            $target = Resolve-AudioTarget -Capture $capture -ProfileObj $ProfileObj
            if (-not $target) { continue }
            if ([AudioSwitcher]::SetDefault($target.Id, $script:AudioSetCommunicationsDevice)) {
                Write-Log "Default audio $kind set to '$($target.Name)' ($($target.Source))."
            } else {
                Write-Log "Failed to set default audio $kind to '$($target.Name)' ($($target.Source))."
            }
        } catch {
            Write-Log "Audio $kind switch error: $($_.Exception.Message)"
        }
    }
    # The mirror follows the default output and the profile's mirror list
    Update-AudioMirror
}

# ---------- Performance tweaks: power plans, USB selective suspend, mouse acceleration ----------
$script:UsbSubGroup   = '2a737441-1930-4402-8d77-b2bebba308a3'
$script:UsbSuspendSet = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
$script:UltimatePlanTemplate = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
$script:GuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'

function Get-PowerPlans {
    $plans = @()
    try {
        foreach ($line in @(& powercfg.exe /list 2>$null)) {
            if ($line -match "($($script:GuidPattern))\s+\((.+?)\)(\s*\*)?") {
                $plans += [pscustomobject]@{ Guid = $Matches[1].ToLowerInvariant(); Name = $Matches[2]; Active = [bool]$Matches[3] }
            }
        }
    } catch { Write-Log "Power plan list failed: $($_.Exception.Message)" }
    return $plans
}

function Get-ActivePowerPlan {
    try {
        $out = (& powercfg.exe /getactivescheme 2>$null) -join ' '
        if ($out -match $script:GuidPattern) { return $Matches[0].ToLowerInvariant() }
    } catch { }
    return $null
}

function Set-ActivePowerPlan([string]$Guid) {
    if (-not $Guid) { return }
    & powercfg.exe /setactive $Guid 2>$null | Out-Null
    Write-Log "Power plan set to $Guid."
}

# Returns @(ac, dc) for USB selective suspend on a plan (1 = enabled, 0 = disabled), or $null
function Get-UsbSuspendValues([string]$Scheme) {
    try {
        $out = (& powercfg.exe /q $Scheme $script:UsbSubGroup $script:UsbSuspendSet 2>$null) -join "`n"
        $hex = @([regex]::Matches($out, ':\s*0x([0-9a-fA-F]{8})') | ForEach-Object { [Convert]::ToInt32($_.Groups[1].Value, 16) })
        if ($hex.Count -ge 2) { return @($hex[$hex.Count - 2], $hex[$hex.Count - 1]) }
    } catch { }
    return $null
}

function Set-UsbSuspendValues([string]$Scheme, [int]$Ac, [int]$Dc) {
    & powercfg.exe /setacvalueindex $Scheme $script:UsbSubGroup $script:UsbSuspendSet $Ac 2>$null | Out-Null
    & powercfg.exe /setdcvalueindex $Scheme $script:UsbSubGroup $script:UsbSuspendSet $Dc 2>$null | Out-Null
    if ($Scheme -eq (Get-ActivePowerPlan)) { & powercfg.exe /setactive $Scheme 2>$null | Out-Null }   # re-apply so it takes effect now
}

function Get-MouseAccel {
    try { return @([Win32Tweaks]::GetMouse()) } catch { return $null }
}

function Set-MouseAccel([int[]]$Values) {
    try {
        if ([Win32Tweaks]::SetMouse($Values[0], $Values[1], $Values[2])) { return $true }
    } catch { Write-Log "Mouse setting failed: $($_.Exception.Message)" }
    return $false
}

# Puts back everything the previous profile changed (also used at startup after a crash)
function Restore-PerfState {
    Restore-ProcessTweaks
    $st = $script:PerfState
    if (-not $st) { return }
    try {
        if ($st.UsbScheme -and $null -ne $st.UsbAc) {
            Set-UsbSuspendValues ([string]$st.UsbScheme) ([int]$st.UsbAc) ([int]$st.UsbDc)
            Write-Log "USB selective suspend restored on plan $($st.UsbScheme)."
        }
        if ($st.PowerPrev -and ((Get-ActivePowerPlan) -ne [string]$st.PowerPrev)) {
            Set-ActivePowerPlan ([string]$st.PowerPrev)
        }
        if ($st.MousePrev -and @($st.MousePrev).Count -eq 3) {
            if (Set-MouseAccel ([int[]]@($st.MousePrev))) { Write-Log 'Mouse acceleration restored.' }
        }
        if (Test-KbmApi) {
            if ($st.PSObject.Properties['PointerPrev'] -and $null -ne $st.PointerPrev) { [void][RigSwitchUi.InputSettings]::SetPointerSpeed([int]$st.PointerPrev) }
            if ($st.PSObject.Properties['ScrollPrev'] -and $null -ne $st.ScrollPrev) { [void][RigSwitchUi.InputSettings]::SetScrollLines([int]$st.ScrollPrev) }
            if ($st.PSObject.Properties['KeyDelayPrev'] -and $null -ne $st.KeyDelayPrev) { [void][RigSwitchUi.InputSettings]::SetKeyDelay([int]$st.KeyDelayPrev) }
            if ($st.PSObject.Properties['KeyRatePrev'] -and $null -ne $st.KeyRatePrev) { [void][RigSwitchUi.InputSettings]::SetKeyRate([int]$st.KeyRatePrev) }
            if ($st.PSObject.Properties['AccessPrev'] -and $st.AccessPrev -and @($st.AccessPrev).Count -eq 3) { $a = @($st.AccessPrev); [RigSwitchUi.InputSettings]::SetAccessFlags([int]$a[0], [int]$a[1], [int]$a[2]) }
            if (@('PointerPrev', 'ScrollPrev', 'KeyDelayPrev', 'KeyRatePrev', 'AccessPrev') | Where-Object { $st.PSObject.Properties[$_] -and $null -ne $st.$_ }) { Write-Log 'Keyboard and mouse settings restored.' }
        }
        if ($st.PSObject.Properties['WinKey'] -and $st.WinKey) { try { [RigSwitchUi.WinKeyBlocker]::Stop(); Write-Log 'Windows key unblocked.' } catch { } }
        if ($st.PSObject.Properties['Vibrance'] -and $st.Vibrance) { [void](Set-GpuVibrance 0 -Stock) }
        if ($st.RestartClosed) {
            foreach ($path in @($st.Closed)) {
                if (-not $path -or -not (Test-Path -LiteralPath $path)) { continue }
                $pn = [System.IO.Path]::GetFileNameWithoutExtension($path)
                if (-not (Test-AnyProcessRunning @($pn))) {
                    try { Start-Process -FilePath $path; Write-Log "Restarted '$pn' (closed while the profile was active)." }
                    catch { Write-Log "Couldn't restart '$path': $($_.Exception.Message)" }
                }
            }
        }
    } catch {
        Write-Log "Restoring performance settings failed: $($_.Exception.Message)"
    }
    $script:PerfState = $null
    $script:PrioritySet = @{}
    Save-Config
}

function Apply-PerfForProfile($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.Perf) { return }
    $perf = $ProfileObj.Perf
    $st = [pscustomobject]@{ PowerPrev = $null; UsbScheme = $null; UsbAc = $null; UsbDc = $null; MousePrev = $null; Closed = @(); RestartClosed = [bool]$perf.RestartClosedApps
        PointerPrev = $null; ScrollPrev = $null; KeyDelayPrev = $null; KeyRatePrev = $null; AccessPrev = $null; WinKey = $false; Vibrance = $false }
    $changed = $false

    if ($perf.PowerPlan) {
        $cur = Get-ActivePowerPlan
        if ($cur -and $cur -ne $perf.PowerPlan) {
            $st.PowerPrev = $cur
            Set-ActivePowerPlan $perf.PowerPlan
            $changed = $true
        }
    }
    if ($perf.UsbSuspendOff) {
        $scheme = Get-ActivePowerPlan
        $vals = if ($scheme) { Get-UsbSuspendValues $scheme } else { $null }
        if ($vals -and ($vals[0] -ne 0 -or $vals[1] -ne 0)) {
            $st.UsbScheme = $scheme; $st.UsbAc = $vals[0]; $st.UsbDc = $vals[1]
            Set-UsbSuspendValues $scheme 0 0
            Write-Log "USB selective suspend turned off for '$($ProfileObj.Name)'."
            $changed = $true
        }
    }
    if ($perf.MouseAccelOff) {
        $m = Get-MouseAccel
        if ($m -and ($m[0] -ne 0 -or $m[1] -ne 0 -or $m[2] -ne 0)) {
            $st.MousePrev = $m
            if (Set-MouseAccel @(0, 0, 0)) { Write-Log "Mouse acceleration turned off for '$($ProfileObj.Name)'."; $changed = $true }
        }
    }
    # Keyboard and mouse (previous values kept so they can be put back)
    $kb = Get-KbmSettings
    $kbBefore = $changed; $changed = $false
    if ($kb) {
        if ($perf.PointerSpeed -gt 0 -and $kb.PointerSpeed -ne $perf.PointerSpeed) { $st.PointerPrev = $kb.PointerSpeed; [void][RigSwitchUi.InputSettings]::SetPointerSpeed([int]$perf.PointerSpeed); $changed = $true }
        if ($perf.ScrollLines -ne 0 -and $kb.ScrollLines -ne $perf.ScrollLines) { $st.ScrollPrev = $kb.ScrollLines; [void][RigSwitchUi.InputSettings]::SetScrollLines([int]$perf.ScrollLines); $changed = $true }
        if ($perf.KeyDelay -ge 0 -and $kb.KeyDelay -ne $perf.KeyDelay) { $st.KeyDelayPrev = $kb.KeyDelay; [void][RigSwitchUi.InputSettings]::SetKeyDelay([int]$perf.KeyDelay); $changed = $true }
        if ($perf.KeyRate -ge 0 -and $kb.KeyRate -ne $perf.KeyRate) { $st.KeyRatePrev = $kb.KeyRate; [void][RigSwitchUi.InputSettings]::SetKeyRate([int]$perf.KeyRate); $changed = $true }
        if ($perf.AccessKeysOff -and $kb.AccessOn) { $st.AccessPrev = @($kb.AccessFlags); [RigSwitchUi.InputSettings]::SetAccessShortcuts($false); $changed = $true }
        if ($changed) { Write-Log "Keyboard/mouse settings applied for '$($ProfileObj.Name)'." }
    }
    $changed = $changed -or $kbBefore
    if ($perf.BlockWinKey -and $script:DarkUiOk) {
        try { [RigSwitchUi.WinKeyBlocker]::Start(); $st.WinKey = $true; $changed = $true; Write-Log "Windows key blocked while '$($ProfileObj.Name)' is active." } catch { Write-Log "Couldn't block the Windows key: $($_.Exception.Message)" }
    }
    if ($ProfileObj.VibranceOn) {
        if (Set-GpuVibrance ([int]$ProfileObj.VibranceLevel)) { $st.Vibrance = $true; $changed = $true }
    }
    if ($perf.FlushDns) {
        try { Clear-DnsClientCache -ErrorAction Stop; Write-Log 'DNS cache flushed.' }
        catch { & ipconfig.exe /flushdns | Out-Null; Write-Log 'DNS cache flushed (ipconfig).' }
    }
    $closed = @()
    foreach ($app in @($perf.CloseApps)) {
        if (-not $app) { continue }
        $pn = [System.IO.Path]::GetFileNameWithoutExtension($app)
        foreach ($proc in @(Get-Process -Name $pn -ErrorAction SilentlyContinue)) {
            $path = $null
            try { $path = $proc.MainModule.FileName } catch { }
            if (-not $path -and (Test-Path -LiteralPath $app)) { $path = $app }
            try {
                $proc | Stop-Process -Force -ErrorAction Stop
                if ($path -and ($closed -notcontains $path)) { $closed += $path }
            } catch { Write-Log "Couldn't close '$pn': $($_.Exception.Message)" }
        }
        if (@(Get-Process -Name $pn -ErrorAction SilentlyContinue).Count -eq 0) { Write-Log "Closed '$pn' while '$($ProfileObj.Name)' is active." 'Debug' }
    }
    if ($closed.Count -gt 0) { $st.Closed = $closed; $changed = $true; Write-Log "Closed $($closed.Count) app(s) for '$($ProfileObj.Name)'." }

    if ($changed) {
        $script:PerfState = $st
        Save-Config   # persisted so a crash can still be undone at the next start
    }
}

# Raises / lowers the priority of the active profile's trigger processes (each process once),
# keeps them off the chosen cores, and lowers the priority of background apps
$script:PrioritySet = @{}
$script:AffinityOrig = @{}   # PID -> original affinity mask (trigger programs)
$script:BgPrioOrig = @{}     # PID -> original priority ($null = left alone) (background apps)
function Update-TriggerPriority {
    $prof = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    if (-not $prof -or -not $prof.Perf) { return }
    try { Update-TriggerAffinity $prof } catch { Write-Log "Core affinity failed: $($_.Exception.Message)" }
    try { Update-BackgroundPriority $prof } catch { Write-Log "Lowering background apps failed: $($_.Exception.Message)" }
    if ($prof.Perf.TriggerPriority -eq 'Default') { return }
    $names = Get-ProcessNamesFromPaths $prof.TriggerExes
    foreach ($n in $names) {
        foreach ($proc in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
            if ($script:PrioritySet.ContainsKey($proc.Id)) { continue }
            try {
                $proc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]$prof.Perf.TriggerPriority
                Write-Log "Priority of $($proc.ProcessName) (PID $($proc.Id)) set to $($prof.Perf.TriggerPriority)."
            } catch {
                Write-LogOnce "prio-$($proc.Id)" "Couldn't set priority of $($proc.ProcessName) (PID $($proc.Id)): $($_.Exception.Message)"
            }
            $script:PrioritySet[$proc.Id] = $true
        }
    }
}

# "0, 2-3" for a list of cores ('-' when empty)
function Format-CoreList([int[]]$Cores) {
    $c = @($Cores | Where-Object { $null -ne $_ } | Sort-Object -Unique)
    if ($c.Count -eq 0) { return '-' }
    $parts = @(); $start = $c[0]; $prev = $c[0]
    for ($i = 1; $i -le $c.Count; $i++) {
        if ($i -lt $c.Count -and $c[$i] -eq ($prev + 1)) { $prev = $c[$i]; continue }
        $parts += $(if ($start -eq $prev) { "$start" } else { "$start-$prev" })
        if ($i -lt $c.Count) { $start = $c[$i]; $prev = $c[$i] }
    }
    return ($parts -join ', ')
}

function Get-PriorityText([string]$Priority) {
    switch ($Priority) { 'BelowNormal' { 'below normal' } 'AboveNormal' { 'above normal' } default { $Priority.ToLower() } }
}

# Affinity mask with every logical core except the ones listed (0 = nothing left, don't apply)
function Get-AffinityMask([int[]]$DisabledCores) {
    $n = [Math]::Min([Environment]::ProcessorCount, 64)
    $all = if ($n -ge 64) { -1L } else { (1L -shl $n) - 1L }
    $off = 0L
    foreach ($c in @($DisabledCores)) { if ($null -ne $c -and $c -ge 0 -and $c -lt $n) { $off = $off -bor (1L -shl $c) } }
    return ($all -band (-bnot $off))
}

# Keeps the trigger programs off the profile's chosen cores (each process once; put back when the profile ends)
function Update-TriggerAffinity($Prof) {
    $cores = @($Prof.Perf.DisabledCores)
    if (-not $cores.Count -or [Environment]::ProcessorCount -le 1) { return }
    $mask = Get-AffinityMask ([int[]]$cores)
    if ($mask -eq 0L) { return }
    foreach ($n in (Get-ProcessNamesFromPaths $Prof.TriggerExes)) {
        foreach ($proc in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
            if ($script:AffinityOrig.ContainsKey($proc.Id)) { continue }
            try {
                $orig = $proc.ProcessorAffinity.ToInt64()
                $script:AffinityOrig[$proc.Id] = $orig
                if ($orig -ne $mask) {
                    $proc.ProcessorAffinity = [IntPtr]$mask
                    Write-Log "Kept $($proc.ProcessName) (PID $($proc.Id)) off core(s) $(Format-CoreList ([int[]]$cores))."
                }
            } catch {
                $script:AffinityOrig[$proc.Id] = $null
                Write-LogOnce "aff-$($proc.Id)" "Couldn't change the cores of $($proc.ProcessName) (PID $($proc.Id)): $($_.Exception.Message)"
            }
        }
    }
}

# Lowers the priority of background apps (browsers, chat, sync...) while the profile is active.
# Only ever lowers: something already at that level or lower is left alone. The trigger programs are never touched.
$script:PriorityRank = @{ Idle = 0; BelowNormal = 1; Normal = 2; AboveNormal = 3; High = 4; RealTime = 5 }
function Update-BackgroundPriority($Prof) {
    if (-not $Prof.Perf.LowerBackground) { return }
    $patterns = @(@($Prof.Perf.BackgroundApps) | ForEach-Object { ([string]$_).Trim() -replace '\.exe$', '' } | Where-Object { $_ })
    if (-not $patterns.Count) { return }
    $target = [string]$Prof.Perf.BackgroundPriority
    $games = @(Get-ProcessNamesFromPaths $Prof.TriggerExes)
    $lowered = @{}
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($script:BgPrioOrig.ContainsKey($proc.Id)) { continue }
        $name = $proc.ProcessName
        $hit = $false
        foreach ($pt in $patterns) { if ($name -like $pt) { $hit = $true; break } }
        if (-not $hit -or $games -contains $name) { continue }
        try {
            $cur = [string]$proc.PriorityClass
            if ($script:PriorityRank[$cur] -gt $script:PriorityRank[$target]) {
                $proc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]$target
                $script:BgPrioOrig[$proc.Id] = $cur
                $lowered[$name] = 1 + [int]$lowered[$name]
            } else { $script:BgPrioOrig[$proc.Id] = $null }
        } catch {
            $script:BgPrioOrig[$proc.Id] = $null
            Write-LogOnce "bgprio-$($proc.Id)" "Couldn't lower $name (PID $($proc.Id)): $($_.Exception.Message)"
        }
    }
    if ($lowered.Count) {
        Write-Log "Lowered to $(Get-PriorityText $target) priority: $((@($lowered.Keys | Sort-Object | ForEach-Object { "$_ ($($lowered[$_]))" })) -join ', ')."
    }
}

# Puts background apps' priority and the trigger programs' cores back
function Restore-ProcessTweaks {
    $n = 0
    foreach ($id in @($script:BgPrioOrig.Keys)) {
        $orig = $script:BgPrioOrig[$id]
        if (-not $orig) { continue }
        try { $p = Get-Process -Id $id -ErrorAction Stop; $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]$orig; $n++ } catch { }
    }
    if ($n) { Write-Log "Background apps back to their normal priority ($n process(es))." }
    $m = 0
    foreach ($id in @($script:AffinityOrig.Keys)) {
        $orig = $script:AffinityOrig[$id]
        if ($null -eq $orig) { continue }
        try { $p = Get-Process -Id $id -ErrorAction Stop; $p.ProcessorAffinity = [IntPtr][long]$orig; $m++ } catch { }
    }
    if ($m) { Write-Log "All cores given back to $m process(es)." }
    $script:BgPrioOrig = @{}
    $script:AffinityOrig = @{}
}

# Ticked cores = the game may use them. Returns the cores to keep it off, or $null when cancelled.
function Show-CoresDialog([int[]]$DisabledCores) {
    $count = [Math]::Min([Environment]::ProcessorCount, 64)
    $perRow = if ($count -gt 16) { 8 } else { 4 }
    $cellW = 92
    $rows = [int][Math]::Ceiling($count / $perRow)
    $w = [Math]::Max(420, 32 + $perRow * $cellW)
    $yb = 64 + $rows * 28 + 10
    $f = New-Object System.Windows.Forms.Form
    $f.Text = "$($script:AppName) - Cores for the game"
    $f.FormBorderStyle = 'FixedDialog'; $f.MinimizeBox = $false; $f.MaximizeBox = $false; $f.ShowInTaskbar = $false
    $f.StartPosition = 'CenterParent'; $f.ClientSize = UiSz $w ($yb + 48)
    try { $f.Icon = $script:WindowIcon } catch { }
    $lbl = New-UiLabel "Ticked cores can be used by this profile's trigger programs; unticked ones are kept free for everything else (CPU affinity). With SMT/Hyper-Threading, cores 0 and 1 share the first physical core." 16 10 ($w - 32) 48
    $f.Controls.Add($lbl)
    $boxes = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $count; $i++) {
        $cb = New-Object System.Windows.Forms.CheckBox
        $cb.Text = "Core $i"; $cb.Size = UiSz ($cellW - 6) 22
        $cb.Location = UiPt (16 + ($i % $perRow) * $cellW) (64 + [int][Math]::Floor($i / $perRow) * 28)
        $cb.Checked = (@($DisabledCores) -notcontains $i)
        $f.Controls.Add($cb); [void]$boxes.Add($cb)
    }
    $btnAll = New-UiButton 'Use all cores' 16 $yb 130 30
    $btnAll.Tag = $boxes
    $btnAll.Add_Click({ param($s, $e) foreach ($b in $s.Tag) { $b.Checked = $true } })
    $ok = New-UiButton 'OK' ($w - 196) $yb 86 30 'Top,Left' $true; $ok.DialogResult = 'OK'
    $cancel = New-UiButton 'Cancel' ($w - 102) $yb 86 30; $cancel.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($btnAll, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    try { Set-ModernStyle $f } catch { }
    $result = $null
    while ($f.ShowDialog($script:UI.Form) -eq 'OK') {
        $off = @(for ($i = 0; $i -lt $boxes.Count; $i++) { if (-not $boxes[$i].Checked) { $i } })
        if ($off.Count -ge $boxes.Count) {
            [void][System.Windows.Forms.MessageBox]::Show('Leave at least one core ticked.', $script:AppName)
            continue
        }
        $result = [int[]]$off
        break
    }
    $f.Dispose()
    if ($null -eq $result) { return $null }
    return ,$result
}

# Disables the profile's controllers, then re-enables them one at a time in the profile's order.
# Windows and most games number controllers in the order they appear, so this sets that order.
function Invoke-DeviceOrder($ProfileObj) {
    $ids = @($ProfileObj.DeviceIds | Where-Object { $_ })
    if ($ids.Count -lt 2) { return }
    $delay = [Math]::Max(100, [int]$ProfileObj.DeviceOrderDelayMs)
    Write-Log "Re-enabling $($ids.Count) controller(s) in order for '$($ProfileObj.Name)' ($delay ms apart)."
    Set-Busy "Re-ordering controllers for '$($ProfileObj.Name)'..."
    try {
        foreach ($id in $ids) {
            $dev = Get-PnpDevice -InstanceId $id -ErrorAction SilentlyContinue
            if ($dev -and $dev.Status -eq 'OK') {
                Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue
            }
            [System.Windows.Forms.Application]::DoEvents()
        }
        $n = 0
        foreach ($id in $ids) {
            $n++
            $dev = Get-PnpDevice -InstanceId $id -ErrorAction SilentlyContinue
            if (-not $dev -or $dev.Status -eq 'Unknown') { Write-Log "Order #${n}: $id not connected, skipped." 'Debug'; continue }
            Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log "Order #${n}: enabled $id" 'Debug'
            $until = [DateTime]::UtcNow.AddMilliseconds($delay)
            while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        }
    } finally {
        Clear-Busy
    }
}

# ---------- System-wide tweaks (Tweaks tab) ----------
# Registry items: Hive (HKCU/HKLM), Key, Name, Kind (DWord/String), Value (tweaked), Default (Windows default, $null = value absent)
function Get-NagleItems {
    $items = @()
    $base = 'SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    try {
        $root = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($base)
        if ($root) {
            foreach ($sub in $root.GetSubKeyNames()) {
                $k = $root.OpenSubKey($sub)
                if (-not $k) { continue }
                $ip = [string](@($k.GetValue('DhcpIPAddress')) -join '')
                $static = [string](@($k.GetValue('IPAddress')) -join '')
                $k.Close()
                if (($ip -and $ip -ne '0.0.0.0') -or ($static -and $static -ne '0.0.0.0')) {
                    $items += @{ Hive = 'HKLM'; Key = "$base\$sub"; Name = 'TcpAckFrequency'; Kind = 'DWord'; Value = 1; Default = $null }
                    $items += @{ Hive = 'HKLM'; Key = "$base\$sub"; Name = 'TCPNoDelay'; Kind = 'DWord'; Value = 1; Default = $null }
                }
            }
            $root.Close()
        }
    } catch { Write-Log "Network interface scan failed: $($_.Exception.Message)" }
    return $items
}

$script:TweakDefs = @(
    @{ Id = 'GameMode'; Name = 'Windows Game Mode on'; Category = 'Gaming'; Restart = ''
       Description = 'Lets Windows prioritise the game you are playing and pause Windows Update installs and driver installs while it runs.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\GameBar'; Name = 'AutoGameModeEnabled'; Kind = 'DWord'; Value = 1; Default = 1 },
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\GameBar'; Name = 'AllowAutoGameMode'; Kind = 'DWord'; Value = 1; Default = 1 }) } },
    @{ Id = 'GameDvrOff'; Name = 'Xbox Game Bar background recording off'; Category = 'Gaming'; Restart = 'Sign out'
       Description = 'Turns off Game DVR / background capture, which records gameplay in the background and can cost frames.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKCU'; Key = 'System\GameConfigStore'; Name = 'GameDVR_Enabled'; Kind = 'DWord'; Value = 0; Default = 1 },
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\GameDVR'; Name = 'AppCaptureEnabled'; Kind = 'DWord'; Value = 0; Default = $null }) } },
    @{ Id = 'GamesTaskPriority'; Name = 'Higher multimedia scheduling priority for games'; Category = 'Gaming'; Restart = 'Restart'
       Description = 'Raises the MMCSS "Games" task (CPU priority 6, High scheduling and I/O category), which games registered with MMCSS use.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'; Name = 'Priority'; Kind = 'DWord'; Value = 6; Default = 2 },
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'; Name = 'Scheduling Category'; Kind = 'String'; Value = 'High'; Default = 'Medium' },
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'; Name = 'SFIO Priority'; Kind = 'String'; Value = 'High'; Default = 'Normal' }) } },
    @{ Id = 'NetThrottling'; Name = 'Network throttling off'; Category = 'Network'; Restart = 'Restart'
       Description = 'Stops Windows limiting network packet processing while multimedia is playing, and reserves less CPU for background tasks (SystemResponsiveness 10).'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'NetworkThrottlingIndex'; Kind = 'DWord'; Value = -1; Default = 10 },
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'SystemResponsiveness'; Kind = 'DWord'; Value = 10; Default = 20 }) } },
    @{ Id = 'NagleOff'; Name = "Nagle's algorithm off (all connected adapters)"; Category = 'Network'; Restart = 'Restart'
       Description = 'Sends small TCP packets immediately instead of batching them (TcpAckFrequency=1, TCPNoDelay=1). Can lower latency in games that use TCP; most modern games use UDP and are unaffected.'
       Kind = 'Registry'; Items = { Get-NagleItems } },
    @{ Id = 'UsbSuspendOff'; Name = 'USB selective suspend off (current power plan)'; Category = 'Input'; Restart = ''
       Description = 'Stops Windows powering down idle USB ports, a common cause of controllers and wheels disconnecting or lagging on wake.'
       Kind = 'UsbSuspend' },
    @{ Id = 'MouseAccelOff'; Name = 'Mouse acceleration off (Enhance pointer precision)'; Category = 'Input'; Restart = ''
       Description = 'Makes mouse movement 1:1 with your hand speed, which helps aim consistency. Applies immediately.'
       Kind = 'Mouse' },
    @{ Id = 'GuideButtonGameBarOff'; Name = 'Xbox button does not open Game Bar'; Category = 'Controllers'; Restart = ''
       Description = 'Stops the Xbox / guide button on a controller from opening Xbox Game Bar, so the button can be used in games and Steam. Game Bar still opens with Win+G.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\GameBar'; Name = 'UseNexusForGameBarEnabled'; Kind = 'DWord'; Value = 0; Default = 1 }) } },
    @{ Id = 'WirelessPowerSaveOff'; Name = 'Keep Bluetooth and Xbox wireless adapters powered'; Category = 'Controllers'; Restart = ''
       Description = 'Untick "Allow the computer to turn off this device to save power" for every Bluetooth radio and Xbox Wireless Adapter. A common fix for wireless controllers that disconnect, lag or need re-pairing after idle or sleep.'
       Kind = 'WirelessPower' },
    @{ Id = 'VrPowerSaveOff'; Name = 'Keep VR headset USB devices powered'; Category = 'VR'; Restart = ''
       Description = 'Untick "Allow the computer to turn off this device to save power" for the headset''s USB devices (Valve Index / Vive / Lighthouse hardware, VID 28DE). Helps with "headset not detected" errors and USB drop-outs after idle.'
       Kind = 'VrPower' },
    @{ Id = 'UltimatePlan'; Name = 'Add the Ultimate Performance power plan'; Category = 'Power'; Restart = ''
       Description = "Adds Windows' hidden Ultimate Performance plan, which you can then pick for a profile on its Performance page. Uses more power."
       Kind = 'UltimatePlan' }
)

function Get-RegValueInfo($Item) {
    $hive = if ($Item.Hive -eq 'HKCU') { [Microsoft.Win32.Registry]::CurrentUser } else { [Microsoft.Win32.Registry]::LocalMachine }
    $k = $hive.OpenSubKey($Item.Key)
    if (-not $k) { return @{ Exists = $false; Value = $null } }
    try {
        $names = $k.GetValueNames()
        if ($names -notcontains $Item.Name) { return @{ Exists = $false; Value = $null } }
        return @{ Exists = $true; Value = $k.GetValue($Item.Name) }
    } finally { $k.Close() }
}

function Set-RegValueInfo($Item, $Value, [bool]$Delete = $false) {
    $hive = if ($Item.Hive -eq 'HKCU') { [Microsoft.Win32.Registry]::CurrentUser } else { [Microsoft.Win32.Registry]::LocalMachine }
    if ($Delete) {
        $k = $hive.OpenSubKey($Item.Key, $true)
        if ($k) { try { $k.DeleteValue($Item.Name, $false) } finally { $k.Close() } }
        return
    }
    $k = $hive.CreateSubKey($Item.Key)
    try {
        if ($Item.Kind -eq 'String') { $k.SetValue($Item.Name, [string]$Value, [Microsoft.Win32.RegistryValueKind]::String) }
        else { $k.SetValue($Item.Name, [int]$Value, [Microsoft.Win32.RegistryValueKind]::DWord) }
    } finally { $k.Close() }
}

function Test-RegItemApplied($Item) {
    $info = Get-RegValueInfo $Item
    if (-not $info.Exists) { return $false }
    if ($Item.Kind -eq 'String') { return ([string]$info.Value -eq [string]$Item.Value) }
    return ([int]$info.Value -eq [int]$Item.Value)
}

# ---------- Wireless controller adapters: device power saving ----------
# Bluetooth radios and Xbox Wireless Adapters, with their "allow the computer to turn off this device" WMI entries
function Get-WirelessAdapterPower([switch]$Vr) {
    $devs = if ($Vr) {
        @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match 'VID_28DE' -and $_.InstanceId -notmatch 'PID_(11FF|1102|1142|1205)' })
    } else { @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        ($_.Class -eq 'Bluetooth' -and $_.InstanceId -match '^(USB|PCI)\\') -or
        ($_.FriendlyName -match '(?i)xbox wireless (adapter|receiver)|xbox 360 wireless receiver')
    }) }
    if ($devs.Count -eq 0) { return @() }
    $pw = @(Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue)
    $out = @()
    foreach ($d in $devs) {
        $w = @($pw | Where-Object { $_.InstanceName -like "$($d.InstanceId)*" } | Select-Object -First 1)
        if ($w.Count) { $out += [pscustomobject]@{ Name = $d.FriendlyName; InstanceId = $d.InstanceId; Wmi = $w[0]; Enabled = [bool]$w[0].Enable } }
    }
    return $out
}

function Set-WirelessAdapterPower($Entry, [bool]$AllowPowerOff) {
    Set-CimInstance -InputObject $Entry.Wmi -Property @{ Enable = $AllowPowerOff } -ErrorAction Stop
}

function Get-TweakStatus($Def) {
    try {
        switch ($Def.Kind) {
            'Registry' {
                $items = @(& $Def.Items)
                if ($items.Count -eq 0) { return 'Not available' }
                $hits = @($items | Where-Object { Test-RegItemApplied $_ }).Count
                if ($hits -eq $items.Count) { return 'Applied' }
                if ($hits -gt 0) { return 'Partly applied' }
                return 'Not applied'
            }
            'UsbSuspend' {
                $v = Get-UsbSuspendValues (Get-ActivePowerPlan)
                if (-not $v) { return 'Not available' }
                if ($v[0] -eq 0 -and $v[1] -eq 0) { return 'Applied' }
                if ($v[0] -eq 0 -or $v[1] -eq 0) { return 'Partly applied' }
                return 'Not applied'
            }
            'Mouse' {
                $m = Get-MouseAccel
                if (-not $m) { return 'Not available' }
                if ($m[2] -eq 0) { return 'Applied' }
                return 'Not applied'
            }
            'UltimatePlan' {
                if (Get-PowerPlans | Where-Object { $_.Name -match 'Ultimate' }) { return 'Applied' }
                return 'Not applied'
            }
            { $_ -in @('WirelessPower', 'VrPower') } {
                $e = @(Get-WirelessAdapterPower -Vr:($Def.Kind -eq 'VrPower'))
                if ($e.Count -eq 0) { return 'Not available' }
                $off = @($e | Where-Object { -not $_.Enabled }).Count
                if ($off -eq $e.Count) { return 'Applied' }
                if ($off -gt 0) { return 'Partly applied' }
                return 'Not applied'
            }
        }
    } catch { Write-Log "Tweak status '$($Def.Id)' failed: $($_.Exception.Message)" 'Debug' }
    return 'Unknown'
}

function Invoke-TweakApply($Def) {
    $backup = @()
    switch ($Def.Kind) {
        'Registry' {
            foreach ($item in @(& $Def.Items)) {
                $info = Get-RegValueInfo $item
                $backup += [pscustomobject]@{ Hive = $item.Hive; Key = $item.Key; Name = $item.Name; Kind = $item.Kind; Existed = [bool]$info.Exists; Value = $info.Value }
                Set-RegValueInfo $item $item.Value
                Write-Log "  $($item.Hive)\$($item.Key)\$($item.Name): $(if ($info.Exists) { $info.Value } else { '(not set)' }) -> $($item.Value)" 'Debug'
                if (-not (Test-RegItemApplied $item)) { throw "Windows did not keep $($item.Hive)\$($item.Key)\$($item.Name)." }
            }
        }
        'UsbSuspend' {
            $scheme = Get-ActivePowerPlan
            $v = Get-UsbSuspendValues $scheme
            if (-not $v) { throw 'USB selective suspend is not available on this power plan.' }
            $backup += [pscustomobject]@{ Scheme = $scheme; Ac = $v[0]; Dc = $v[1] }
            Set-UsbSuspendValues $scheme 0 0
            $after = Get-UsbSuspendValues $scheme
            Write-Log "  USB selective suspend on plan ${scheme}: AC $($v[0])/DC $($v[1]) -> AC $($after[0])/DC $($after[1])" 'Debug'
        }
        'Mouse' {
            $m = Get-MouseAccel
            if ($m) { $backup += [pscustomobject]@{ Mouse = @($m) } }
            if (-not (Set-MouseAccel @(0, 0, 0))) { throw 'Windows did not accept the mouse setting.' }
        }
        { $_ -in @('WirelessPower', 'VrPower') } {
            $e = @(Get-WirelessAdapterPower -Vr:($Def.Kind -eq 'VrPower'))
            if ($e.Count -eq 0) { throw $(if ($Def.Kind -eq 'VrPower') { 'No VR headset USB device with power management was found (is the headset plugged in?).' } else { 'No Bluetooth radio or Xbox Wireless Adapter with power management was found.' }) }
            foreach ($x in $e) {
                $backup += [pscustomobject]@{ InstanceId = $x.InstanceId; Enabled = $x.Enabled }
                Set-WirelessAdapterPower $x $false
                Write-Log "  $($x.Name): power saving $(if ($x.Enabled) { 'on' } else { 'already off' }) -> off" 'Debug'
            }
        }
        'UltimatePlan' {
            $out = (& powercfg.exe -duplicatescheme $script:UltimatePlanTemplate 2>&1) -join ' '
            if ($out -match $script:GuidPattern) { $backup += [pscustomobject]@{ Plan = $Matches[0].ToLowerInvariant() } }
            else { throw "powercfg could not add the plan: $out" }
        }
    }
    # Keep the oldest backup: re-applying must not overwrite the true original values
    if (-not $script:TweakBackups.ContainsKey($Def.Id)) { $script:TweakBackups[$Def.Id] = @($backup) }
    Save-Config
    Write-Log "Tweak applied: $($Def.Name)."
}

function Invoke-TweakRevert($Def) {
    $backup = @(if ($script:TweakBackups.ContainsKey($Def.Id)) { @($script:TweakBackups[$Def.Id]) } else { @() })
    switch ($Def.Kind) {
        'Registry' {
            if ($backup.Count -gt 0) {
                foreach ($b in $backup) {
                    $item = @{ Hive = $b.Hive; Key = $b.Key; Name = $b.Name; Kind = $b.Kind }
                    if ($b.Existed) { Set-RegValueInfo $item $b.Value } else { Set-RegValueInfo $item $null $true }
                    Write-Log "  $($b.Hive)\$($b.Key)\$($b.Name) restored to $(if ($b.Existed) { $b.Value } else { '(not set)' })" 'Debug'
                }
            } else {
                # Applied outside this app: go back to Windows defaults
                foreach ($item in @(& $Def.Items)) {
                    if ($null -eq $item.Default) { Set-RegValueInfo $item $null $true } else { Set-RegValueInfo $item $item.Default }
                }
            }
        }
        'UsbSuspend' {
            if ($backup.Count -gt 0) { Set-UsbSuspendValues ([string]$backup[0].Scheme) ([int]$backup[0].Ac) ([int]$backup[0].Dc) }
            else { $s = Get-ActivePowerPlan; Set-UsbSuspendValues $s 1 1 }
        }
        'Mouse' {
            $vals = if ($backup.Count -gt 0 -and $backup[0].Mouse) { [int[]]@($backup[0].Mouse) } else { @(6, 10, 1) }
            [void](Set-MouseAccel $vals)
        }
        { $_ -in @('WirelessPower', 'VrPower') } {
            $e = @(Get-WirelessAdapterPower -Vr:($Def.Kind -eq 'VrPower'))
            foreach ($x in $e) {
                $b = @($backup | Where-Object { $_.InstanceId -eq $x.InstanceId } | Select-Object -First 1)
                $allow = if ($b.Count) { [bool]$b[0].Enabled } else { $true }   # Windows default: allowed
                try { Set-WirelessAdapterPower $x $allow } catch { Write-Log "  $($x.Name): $($_.Exception.Message)" }
            }
        }
        'UltimatePlan' {
            $plans = @()
            if ($backup.Count -gt 0 -and $backup[0].Plan) { $plans = @([string]$backup[0].Plan) }
            else { $plans = @(Get-PowerPlans | Where-Object { $_.Name -match 'Ultimate' } | ForEach-Object { $_.Guid }) }
            foreach ($g in $plans) {
                if ($g -eq (Get-ActivePowerPlan)) { throw 'The Ultimate Performance plan is active. Switch to another plan first.' }
                & powercfg.exe /delete $g 2>$null | Out-Null
            }
        }
    }
    $script:TweakBackups.Remove($Def.Id)
    Save-Config
    Write-Log "Tweak reverted: $($Def.Name)."
}

# ---------- Busy indicator (status bar in the manager window) ----------
$script:BusyCount = 0
function Set-Busy([string]$Text) {
    $script:BusyCount++
    if ($script:UI -and $script:UI.Form -and -not $script:UI.Form.IsDisposed) {
        $script:UI.StatusText.Text = $Text
        $script:UI.StatusProgress.Visible = $true
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Clear-Busy([string]$Text = 'Ready') {
    $script:BusyCount = [Math]::Max(0, $script:BusyCount - 1)
    if ($script:UI -and $script:UI.Form -and -not $script:UI.Form.IsDisposed) {
        if ($script:BusyCount -eq 0) { $script:UI.StatusProgress.Visible = $false }
        $script:UI.StatusText.Text = $Text
    }
}

# ---------- Joystick IDs: Windows' 16-slot table (joy.cpl "ID", DirectInput order, winmm IDs) ----------
# Slot N in the registry = joy.cpl ID N = winmm ID N-1. Each slot is keyed by VID&PID only.
$script:JoyTableKey  = 'System\CurrentControlSet\Control\MediaResources\Joystick\DINPUT.DLL\CurrentJoystickSettings'
$script:JoyPropsBase = 'System\CurrentControlSet\Control\MediaProperties\PrivateProperties'
$script:JoyBackupDir = Join-Path $script:AppDir 'Backups'

function Get-RegHive([string]$Root) {
    if ($Root -eq 'HKLM') { return [Microsoft.Win32.Registry]::LocalMachine }
    return [Microsoft.Win32.Registry]::CurrentUser
}

# Registry roots that hold a joystick table (Windows 10/11 use HKCU; older setups may also have HKLM)
function Get-JoyTableRoots {
    $roots = @()
    foreach ($r in @('HKCU', 'HKLM')) {
        $k = (Get-RegHive $r).OpenSubKey($script:JoyTableKey)
        if ($k) { $roots += $r; $k.Close() }
    }
    if ($roots.Count -eq 0) { $roots = @('HKCU') }
    return $roots
}

# slot -> @{ OEMName; Values = @{ suffix -> @{ Kind; Data } } }
function Read-JoyTable([string]$Root) {
    $t = @{}
    $k = (Get-RegHive $Root).OpenSubKey($script:JoyTableKey)
    if (-not $k) { return $t }
    try {
        foreach ($n in $k.GetValueNames()) {
            if ($n -notmatch '^Joystick(\d+)(\D.*)$') { continue }
            $slot = [int]$Matches[1]; $suffix = $Matches[2]
            if ($slot -lt 1 -or $slot -gt 16) { continue }
            if (-not $t.ContainsKey($slot)) { $t[$slot] = @{ OEMName = ''; Values = @{} } }
            $t[$slot].Values[$suffix] = @{ Kind = $k.GetValueKind($n); Data = $k.GetValue($n) }
            if ($suffix -eq 'OEMName') { $t[$slot].OEMName = ([string]$k.GetValue($n)).ToUpperInvariant() }
        }
    } finally { $k.Close() }
    return $t
}

function Clear-JoySlot([string]$Root, [int]$Slot) {
    $k = (Get-RegHive $Root).OpenSubKey($script:JoyTableKey, $true)
    if (-not $k) { return }
    try {
        foreach ($n in $k.GetValueNames()) {
            if ($n -match '^Joystick(\d+)\D' -and [int]$Matches[1] -eq $Slot) { $k.DeleteValue($n, $false) }
        }
    } finally { $k.Close() }
}

function Write-JoySlot([string]$Root, [int]$Slot, $Entry) {
    if (-not $Entry) { return }
    $k = (Get-RegHive $Root).CreateSubKey($script:JoyTableKey)
    try {
        foreach ($suffix in $Entry.Values.Keys) {
            $v = $Entry.Values[$suffix]
            $k.SetValue("Joystick$Slot$suffix", $v.Data, $v.Kind)
        }
    } finally { $k.Close() }
}

# Exports the joystick table (and optionally DirectInput's per-device entries) to .reg files before any change
function Backup-JoyRegistry([string]$Reason, [string[]]$VidPids = @()) {
    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $files = @()
    $keys = @()
    foreach ($r in @('HKCU', 'HKLM')) { $keys += @{ Root = $r; Path = $script:JoyTableKey; Tag = "$($r)_JoystickIDs" } }
    foreach ($vp in $VidPids) {
        $keys += @{ Root = 'HKCU'; Path = "$($script:JoyPropsBase)\DirectInput\$vp"; Tag = "HKCU_DirectInput_$vp" }
        $keys += @{ Root = 'HKCU'; Path = "$($script:JoyPropsBase)\Joystick\OEM\$vp"; Tag = "HKCU_OEM_$vp" }
        $keys += @{ Root = 'HKLM'; Path = "$($script:JoyPropsBase)\Joystick\OEM\$vp"; Tag = "HKLM_OEM_$vp" }
    }
    foreach ($key in $keys) {
        $k = (Get-RegHive $key.Root).OpenSubKey($key.Path)
        if (-not $k) { continue }
        $k.Close()
        $file = Join-Path $script:JoyBackupDir ("{0}_{1}_{2}.reg" -f $stamp, ($Reason -replace '[^A-Za-z0-9]', ''), ($key.Tag -replace '[^A-Za-z0-9_]', '_'))
        & reg.exe export "$($key.Root)\$($key.Path)" $file /y 2>&1 | Out-Null
        if (Test-Path -LiteralPath $file) { $files += $file }
    }
    Write-Log "Joystick IDs: backed up $($files.Count) registry key(s) before '$Reason' to $($script:JoyBackupDir)."
    return $files
}

function Get-OemDisplayName([string]$VidPid) {
    foreach ($r in @('HKCU', 'HKLM')) {
        $k = (Get-RegHive $r).OpenSubKey("$($script:JoyPropsBase)\Joystick\OEM\$VidPid")
        if ($k) {
            try { $n = [string]$k.GetValue('OEMName'); if ($n) { return $n } } finally { $k.Close() }
        }
    }
    return ''
}

# Other HID interfaces of the same USB device that are still active (e.g. a dash's second interface)
$script:PnpIfaceCache = $null
function Get-OtherActiveInterfaces([string]$VidPid, [string[]]$ExcludeIds) {
    if ($null -eq $script:PnpIfaceCache -or ([DateTime]::UtcNow - $script:PnpIfaceCache.Time).TotalSeconds -gt 10) {
        $script:PnpIfaceCache = @{ Time = [DateTime]::UtcNow; List = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'HID\*' -and $_.Status -eq 'OK' }) }
    }
    $ex = @($ExcludeIds | ForEach-Object { $_.ToUpperInvariant() })
    return @($script:PnpIfaceCache.List | Where-Object { $_.InstanceId.ToUpperInvariant().Contains($VidPid) -and $ex -notcontains $_.InstanceId.ToUpperInvariant() })
}

# One row per ID slot (1-16) plus rows for connected controllers that have no ID
# ---------- Saved joystick IDs (DirectInput's per-model record) ----------
# DirectInput remembers the joystick ID it gave each controller under
#   HKCU\...\MediaProperties\PrivateProperties\DirectInput\VID_xxxx&PID_xxxx\Calibration\<n>   value "Joystick Id"
# (one <n> per connected controller of that model, 0-based IDs: 0 = joy.cpl ID 1). If two connected controllers have
# the same saved ID, DirectInput lists only one of them, so the other disappears from games and joy.cpl.
# Older setups may keep it under the device's own "Device Parameters" key instead; both are read.
$script:EnumBase = 'SYSTEM\CurrentControlSet\Enum'

function Read-RegJoyIdValue($Key) {
    if (-not $Key) { return $null }
    $v = $Key.GetValue('Joystick Id')
    if ($v -is [byte[]] -and $v.Length -ge 4) { return [BitConverter]::ToInt32($v, 0) }
    if ($v -is [int]) { return $v }
    return $null
}

# Every Calibration entry for every model: @{ Root; VidPid; Index; Id; Path }
function Get-DiCalibEntries([string]$OnlyVidPid = '') {
    $out = @()
    foreach ($root in @('HKCU', 'HKLM')) {
        $base = (Get-RegHive $root).OpenSubKey("$($script:JoyPropsBase)\DirectInput")
        if (-not $base) { continue }
        try {
            foreach ($model in $base.GetSubKeyNames()) {
                if ($model -notmatch '^VID_[0-9A-F]{4}&PID_[0-9A-F]{4}$') { continue }
                if ($OnlyVidPid -and $model -ne $OnlyVidPid) { continue }
                $cal = $base.OpenSubKey("$model\Calibration")
                if (-not $cal) { continue }
                try {
                    foreach ($n in @($cal.GetSubKeyNames() | Sort-Object { [int]($_ -replace '\D', '0') })) {
                        $ck = $cal.OpenSubKey($n)
                        try {
                            $out += [pscustomobject]@{ Root = $root; VidPid = $model.ToUpperInvariant(); Index = $n; Id = (Read-RegJoyIdValue $ck); Path = "$($script:JoyPropsBase)\DirectInput\$model\Calibration\$n" }
                        } finally { if ($ck) { $ck.Close() } }
                    }
                } finally { $cal.Close() }
            }
        } finally { $base.Close() }
    }
    return $out
}

# The Calibration entry that belongs to a device: the k-th entry of its model for the k-th connected device of that model
function Get-DeviceCalibEntry([string]$InstanceId) {
    $vp = ConvertTo-VidPid $InstanceId
    if (-not $vp) { return $null }
    $same = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and ([string]$_.VidPid).ToUpperInvariant() -eq $vp } | Sort-Object InstanceId)
    $k = 0
    for ($i = 0; $i -lt $same.Count; $i++) { if ($same[$i].InstanceId -eq $InstanceId) { $k = $i } }
    $entries = @(Get-DiCalibEntries $vp | Where-Object { $_.Root -eq 'HKCU' })
    if ($entries.Count -eq 0) { $entries = @(Get-DiCalibEntries $vp | Where-Object { $_.Root -eq 'HKLM' }) }
    if ($entries.Count -eq 0) { return $null }
    if ($k -ge $entries.Count) { $k = $entries.Count - 1 }
    return $entries[$k]
}

function Get-DeviceJoyId([string]$InstanceId) {
    if (-not $InstanceId) { return $null }
    $e = Get-DeviceCalibEntry $InstanceId
    if ($e -and $null -ne $e.Id) { return [int]$e.Id }
    $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$($script:EnumBase)\$InstanceId\Device Parameters")
    if (-not $k) { return $null }
    try { return (Read-RegJoyIdValue $k) } finally { $k.Close() }
}

function Write-RegJoyIdValue($Key, $Id) {
    if ($null -eq $Id) { $Key.DeleteValue('Joystick Id', $false); return }
    $isDword = $false
    try { $isDword = ($Key.GetValueKind('Joystick Id') -eq [Microsoft.Win32.RegistryValueKind]::DWord) } catch { }
    if ($isDword) { $Key.SetValue('Joystick Id', [int]$Id, [Microsoft.Win32.RegistryValueKind]::DWord) }
    else { $Key.SetValue('Joystick Id', [BitConverter]::GetBytes([int]$Id), [Microsoft.Win32.RegistryValueKind]::Binary) }
}

function Set-DeviceJoyId([string]$InstanceId, $Id) {
    $done = $false
    $e = Get-DeviceCalibEntry $InstanceId
    if ($e) {
        $k = (Get-RegHive $e.Root).OpenSubKey($e.Path, $true)
        if ($k) { try { Write-RegJoyIdValue $k $Id; $done = $true } finally { $k.Close() } }
    }
    # Also keep a device-level value in step if Windows created one
    $dk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$($script:EnumBase)\$InstanceId\Device Parameters", $true)
    if ($dk) {
        try { if ($null -ne (Read-RegJoyIdValue $dk)) { Write-RegJoyIdValue $dk $Id; $done = $true } } finally { $dk.Close() }
    }
    if (-not $done) { Write-Log "Joystick IDs: no saved ID entry exists yet for $InstanceId." 'Debug' }
}

# ---------- ID table vs saved IDs: Windows' 16-slot table and DirectInput's saved IDs must agree ----------
# Each enabled controller: saved ID (DirectInput), which model the table holds at that ID, and whether games see it
function Get-JoyTableAlignment($DiSees) {
    $table = Read-JoyTable (@(Get-JoyTableRoots)[0])
    $out = @()
    $enabled = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and $_.Status -eq 'Enabled' })
    foreach ($d in $enabled) {
        $vp = ([string]$d.VidPid).ToUpperInvariant()
        if (-not $vp) { continue }
        $saved = Get-DeviceJoyId ([string]$d.InstanceId)
        $slot = if ($null -ne $saved) { [int]$saved + 1 } else { 0 }
        $owner = if ($slot -ge 1 -and $slot -le 16 -and $table[$slot]) { [string]$table[$slot].OEMName } else { '' }
        $homeSlots = @($table.Keys | Where-Object { $table[$_].OEMName -eq $vp } | Sort-Object)
        $visible = ($null -ne $DiSees -and @($DiSees | Where-Object { $_ -eq $vp }).Count -gt 0)
        $out += [pscustomobject]@{ Device = $d; VidPid = $vp; Saved = $saved; Slot = $slot; SlotOwner = $owner; HomeSlots = $homeSlots; Visible = $visible; Aligned = ($owner -eq $vp) }
    }
    return $out
}

# Rewrites the table so every enabled controller sits at the slot of its saved ID (other entries are kept where free)
function Sync-JoyTableToSavedIds([object[]]$Alignment) {
    foreach ($root in @(Get-JoyTableRoots)) {
        $t = Read-JoyTable $root
        $template = $null
        foreach ($k in @($t.Keys | Sort-Object)) { if ($t[$k].Values.ContainsKey('Configuration')) { $template = $t[$k]; break } }
        $new = @{}
        foreach ($a in @($Alignment | Where-Object { $_.Slot -ge 1 -and $_.Slot -le 16 })) {
            $src = $null
            foreach ($h in @($a.HomeSlots)) { if ($t[$h]) { $src = $t[$h]; break } }
            if (-not $src -and $template) {
                $vals = @{}
                foreach ($sfx in $template.Values.Keys) { $vals[$sfx] = @{ Kind = $template.Values[$sfx].Kind; Data = $template.Values[$sfx].Data } }
                $vals['OEMName'] = @{ Kind = [Microsoft.Win32.RegistryValueKind]::String; Data = $a.VidPid }
                $src = @{ OEMName = $a.VidPid; Values = $vals }
                Write-Log "Joystick IDs: created a table entry for $($a.VidPid) from a template." 'Debug'
            }
            if ($src -and -not $new.ContainsKey($a.Slot)) { $new[$a.Slot] = $src }
        }
        $placed = @($new.Values | ForEach-Object { $_.OEMName })
        foreach ($k in @($t.Keys | Sort-Object)) {
            if ($new.ContainsKey($k)) { continue }
            if ($placed -contains $t[$k].OEMName) { continue }
            $new[$k] = $t[$k]
        }
        for ($s = 1; $s -le 16; $s++) { Clear-JoySlot $root $s }
        foreach ($k in $new.Keys) { Write-JoySlot $root $k $new[$k] }
    }
    Write-Log "Joystick IDs: lined up the ID table with the saved IDs ($(@($Alignment | ForEach-Object { "$($_.VidPid)=ID $($_.Slot)" }) -join ', '))."
}

# Removes saved IDs that only reserve numbers: models that aren't connected, and extra entries of connected models
function Clear-StaleSavedJoyIds {
    $present = @{}
    foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })) {
        $vp = ([string]$g.VidPid).ToUpperInvariant()
        if ($vp) { $present[$vp] = 1 + [int]$present[$vp] }
    }
    $cleared = 0
    foreach ($grp in @(Get-DiCalibEntries | Where-Object { $null -ne $_.Id } | Group-Object Root, VidPid)) {
        $entries = @($grp.Group)
        $keep = if ($present.ContainsKey($entries[0].VidPid)) { $present[$entries[0].VidPid] } else { 0 }
        for ($i = $keep; $i -lt $entries.Count; $i++) {
            $e = $entries[$i]
            $k = (Get-RegHive $e.Root).OpenSubKey($e.Path, $true)
            if ($k) { try { $k.DeleteValue('Joystick Id', $false); $cleared++ } finally { $k.Close() } }
        }
    }
    Write-Log "Joystick IDs: cleared $cleared saved ID(s) held by controllers that aren't connected or by duplicate entries."
    return $cleared
}

function Backup-DirectInputKey([string]$Reason) {
    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
    $file = Join-Path $script:JoyBackupDir ("{0}_{1}_HKCU_DirectInput_all.reg" -f (Get-Date -Format 'yyyyMMdd_HHmmss'), ($Reason -replace '[^A-Za-z0-9]', ''))
    & reg.exe export "HKCU\$($script:JoyPropsBase)\DirectInput" $file /y 2>&1 | Out-Null
}

function Format-RegValue($v) {
    if ($v -is [byte[]]) {
        if ($v.Length -eq 16) { return ([Guid]::new($v)).ToString() }
        return (($v | ForEach-Object { $_.ToString('X2') }) -join ' ')
    }
    return [string]$v
}

# Every value under a model's Calibration\<n> and DeviceInstances keys, flattened: @{ VidPid; Where; Name; Value }
function Get-DiModelRecords([string]$VidPid) {
    $out = @()
    $base = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$($script:JoyPropsBase)\DirectInput\$VidPid")
    if (-not $base) { return $out }
    try {
        foreach ($sub in @('Calibration', 'DeviceInstances')) {
            $k = $base.OpenSubKey($sub)
            if (-not $k) { continue }
            try {
                foreach ($n in $k.GetValueNames()) { $out += [pscustomobject]@{ VidPid = $VidPid; Where = $sub; Name = $n; Value = (Format-RegValue $k.GetValue($n)) } }
                foreach ($child in $k.GetSubKeyNames()) {
                    $ck = $k.OpenSubKey($child)
                    if (-not $ck) { continue }
                    try {
                        foreach ($n in $ck.GetValueNames()) {
                            if ($n -eq 'Joystick Id') { continue }
                            $out += [pscustomobject]@{ VidPid = $VidPid; Where = "$sub\$child"; Name = $n; Value = (Format-RegValue $ck.GetValue($n)) }
                        }
                    } finally { $ck.Close() }
                }
            } finally { $k.Close() }
        }
    } finally { $base.Close() }
    return $out
}

# GUID-looking values shared between two different connected models (DirectInput lists only one device per GUID)
function Get-DiGuidClashes {
    $models = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController } | ForEach-Object { ([string]$_.VidPid).ToUpperInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    $recs = @()
    foreach ($m in $models) { $recs += @(Get-DiModelRecords $m | Where-Object { $_.Value -match '^[0-9a-f]{8}-[0-9a-f]{4}-' }) }
    $out = @()
    foreach ($g in @($recs | Group-Object Value | Where-Object { @($_.Group | ForEach-Object { $_.VidPid } | Select-Object -Unique).Count -gt 1 })) {
        $out += [pscustomobject]@{ Guid = $g.Name; Records = @($g.Group) }
    }
    return $out
}

# Deletes every saved value holding the given GUID in one model's DirectInput records (Windows makes a new one)
function Remove-DiGuidRecords([string]$VidPid, [string]$Guid) {
    $base = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$($script:JoyPropsBase)\DirectInput\$VidPid", $true)
    if (-not $base) { return 0 }
    $n = 0
    try {
        foreach ($sub in @('Calibration', 'DeviceInstances')) {
            $k = $base.OpenSubKey($sub, $true)
            if (-not $k) { continue }
            try {
                $keys = @(@($k) + @($k.GetSubKeyNames() | ForEach-Object { $k.OpenSubKey($_, $true) } | Where-Object { $_ }))
                foreach ($kk in $keys) {
                    foreach ($vn in $kk.GetValueNames()) {
                        if ((Format-RegValue $kk.GetValue($vn)) -eq $Guid) { $kk.DeleteValue($vn, $false); $n++ }
                    }
                    if ($kk -ne $k) { $kk.Close() }
                }
            } finally { $k.Close() }
        }
        try { $base.DeleteSubKeyTree('DeviceInstances', $false) } catch { }
    } finally { $base.Close() }
    Write-Log "Joystick IDs: removed $n saved record(s) with GUID $Guid from $VidPid."
    return $n
}

# ---------- Multi-interface controllers: make DirectInput register the joystick interface, not a sibling ----------
# Some devices (dashes, button boxes) expose a joystick interface (MI_00) plus a vendor interface (MI_01) under the same
# VID/PID. DirectInput keeps one record per model; if it registers the vendor interface, games never see the joystick.

# Other present HID interfaces that share this joystick's VID/PID (the joystick itself excluded)
function Get-SiblingInterfaces([string]$JoyId) {
    $vp = ConvertTo-VidPid $JoyId
    if (-not $vp) { return @() }
    return @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        $_.InstanceId -like 'HID\*' -and (ConvertTo-VidPid $_.InstanceId) -eq $vp -and $_.InstanceId -ne $JoyId
    })
}

# True when DirectInput's record for this model lists another interface but not this joystick
function Test-WrongDiInterface([string]$JoyId) {
    $vp = ConvertTo-VidPid $JoyId
    if (-not $vp) { return $false }
    $regTails = @(Get-DiModelRecords $vp | Where-Object { $_.Where -eq 'DeviceInstances' } | ForEach-Object { ([string]$_.Name).ToUpperInvariant() })
    if ($regTails.Count -eq 0) { return $false }
    $myTail = ($JoyId -split '\\')[-1].ToUpperInvariant()
    if ($regTails -contains $myTail) { return $false }
    $sib = @(Get-SiblingInterfaces $JoyId | Where-Object { $regTails -contains (($_.InstanceId -split '\\')[-1].ToUpperInvariant()) })
    return ($sib.Count -gt 0)
}

# Switches the sibling interfaces off, re-registers the joystick, then switches them back on. Returns $true if games see it.
function Invoke-JoystickReRegister([string]$JoyId, [string]$Name = '') {
    $vp = ConvertTo-VidPid $JoyId
    if (-not $vp) { return $false }
    if (-not $Name) { $Name = $vp }
    $sibs = @(Get-SiblingInterfaces $JoyId | Where-Object { $_.Status -eq 'OK' })
    if ($sibs.Count -eq 0) { Write-Log "Re-register $($Name): no other active interface found." 'Debug'; return $false }
    [void](Backup-JoyRegistry 'reregister' @($vp))
    $myTail = ($JoyId -split '\\')[-1].ToUpperInvariant()
    # Forget the sibling interfaces in DirectInput's record for this model
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$($script:JoyPropsBase)\DirectInput\$vp\DeviceInstances", $true)
    if ($k) {
        try { foreach ($n in $k.GetValueNames()) { if ($n.ToUpperInvariant() -ne $myTail) { $k.DeleteValue($n, $false) } } } finally { $k.Close() }
    }
    Write-Log "Re-registering $Name's joystick: switching off $($sibs.Count) other interface(s) briefly ($(@($sibs | ForEach-Object { $_.InstanceId }) -join ', '))."
    $seen = $false
    try {
        foreach ($s in $sibs) { Disable-PnpDevice -InstanceId $s.InstanceId -Confirm:$false -ErrorAction SilentlyContinue }
        Disable-PnpDevice -InstanceId $JoyId -Confirm:$false -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 600
        Enable-PnpDevice -InstanceId $JoyId -Confirm:$false -ErrorAction SilentlyContinue
        $until = [DateTime]::UtcNow.AddMilliseconds(2000)
        while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        [void](Invoke-DiHelper 'notify')
        $di = Get-DirectInputVidPids -Fresh
        $seen = ($null -ne $di -and @($di | Where-Object { $_ -eq $vp }).Count -gt 0)
    } finally {
        foreach ($s in $sibs) { Enable-PnpDevice -InstanceId $s.InstanceId -Confirm:$false -ErrorAction SilentlyContinue }
    }
    Start-Sleep -Milliseconds 1500
    $di2 = Get-DirectInputVidPids -Fresh
    $after = ($null -ne $di2 -and @($di2 | Where-Object { $_ -eq $vp }).Count -gt 0)
    Write-Log "Re-register $($Name): games see it $(if ($after) { 'YES' } else { 'NO' }) (with other interfaces off: $(if ($seen) { 'yes' } else { 'no' }))."
    return $after
}

# Called when a profile activates: re-registers any of its controllers whose sibling interface took DirectInput's record
function Repair-ProfileJoystickInterfaces($Prof) {
    if (-not $Prof -or -not $script:AppSettings.AutoFixInterfaces) { return }
    foreach ($id in @($Prof.DeviceIds | Where-Object { $_ })) {
        try {
            if (Test-WrongDiInterface $id) {
                Write-Log "Profile '$($Prof.Name)': $id is hidden by another interface of the same device; re-registering it."
                [void](Invoke-JoystickReRegister $id)
            }
        } catch { Write-Log "Interface check for $id failed: $($_.Exception.Message)" 'Debug' }
    }
}

function Backup-DeviceJoyIds([string]$Reason, [string[]]$InstanceIds) {
    $vps = @($InstanceIds | ForEach-Object { ConvertTo-VidPid $_ } | Where-Object { $_ } | Select-Object -Unique)
    if ($vps.Count) { [void](Backup-JoyRegistry $Reason $vps) }
}

# Saved IDs for the present game controllers: list of @{ Device; Id }
function Get-SavedJoyIds {
    $list = @()
    foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })) {
        $list += [pscustomobject]@{ Device = $g; Id = (Get-DeviceJoyId ([string]$g.InstanceId)) }
    }
    return $list
}

# Enabled controllers whose saved ID is shared with another connected controller and that games can't see
function Get-JoyIdClashes($DiSees) {
    $saved = @(Get-SavedJoyIds | Where-Object { $null -ne $_.Id })
    $out = @()
    foreach ($grp in @($saved | Group-Object Id | Where-Object { $_.Count -gt 1 })) {
        $members = @($grp.Group | Where-Object { $_.Device.Status -eq 'Enabled' })
        if ($members.Count -lt 2) { continue }
        # The controller(s) games can already see keep the ID; if that can't be checked, the first one keeps it
        $keepers = @($members | Where-Object { $m = $_; $null -ne $DiSees -and @($DiSees | Where-Object { $_ -eq ([string]$m.Device.VidPid).ToUpperInvariant() }).Count -gt 0 })
        if ($keepers.Count -eq 0) { $keepers = @($members[0]) }
        if ($keepers.Count -ge $members.Count) { continue }
        foreach ($m in $members) {
            if (@($keepers | Where-Object { $_.Device.InstanceId -eq $m.Device.InstanceId }).Count) { continue }
            $others = @($grp.Group | Where-Object { $_.Device.InstanceId -ne $m.Device.InstanceId } | ForEach-Object { $_.Device.ActualProductName })
            $out += [pscustomobject]@{ Device = $m.Device; Id = [int]$m.Id; With = ($others -join ', ') }
        }
    }
    return $out
}

function Get-FreeJoyId([int[]]$Used) {
    for ($i = 0; $i -lt 16; $i++) { if ($Used -notcontains $i) { return $i } }
    return $null
}

# ---------- Keyboard and mouse ----------
$script:KbmOk = $false
function Test-KbmApi { if (-not $script:DarkUiOk) { return $false }; try { [void][RigSwitchUi.InputSettings]::PointerSpeed; return $true } catch { return $false } }

# Current Windows keyboard/mouse settings
function Get-KbmSettings {
    if (-not (Test-KbmApi)) { return $null }
    $m = Get-MouseAccel
    return [pscustomobject]@{
        PointerSpeed = [RigSwitchUi.InputSettings]::PointerSpeed
        ScrollLines  = [RigSwitchUi.InputSettings]::ScrollLines
        KeyDelay     = [RigSwitchUi.InputSettings]::KeyDelay
        KeyRate      = [RigSwitchUi.InputSettings]::KeyRate
        AccessFlags  = @([RigSwitchUi.InputSettings]::GetAccessFlags())
        AccessOn     = [RigSwitchUi.InputSettings]::AccessShortcutsOn()
        Accel        = [bool]($m -and $m[2] -ne 0)
    }
}

# Vendor software for keyboards and mice (Wooting, Logitech and a few common others)
function Get-PeripheralApps {
    $apps = @()
    $find = {
        param([string[]]$Paths)
        foreach ($p in $Paths) { foreach ($f in @(Get-ChildItem -Path $p -ErrorAction SilentlyContinue)) { return $f.FullName } }
        return $null
    }
    $defs = @(
        @{ Name = 'Wootility'; For = 'Wooting'; Paths = @("$env:LOCALAPPDATA\Programs\wootility*\Wootility*.exe", "$env:LOCALAPPDATA\Programs\wootility*\wootility*.exe", "$env:ProgramFiles\Wootility*\Wootility*.exe"); Procs = 'wootility' },
        @{ Name = 'Logitech G HUB'; For = 'Logitech'; Paths = @("$env:ProgramFiles\LGHUB\lghub.exe"); Procs = '^lghub' },
        @{ Name = 'Razer Synapse'; For = 'Razer'; Paths = @("${env:ProgramFiles(x86)}\Razer\Synapse3\WPFUI\Framework\Razer Synapse 3 Host\Razer Synapse 3.exe", "$env:ProgramFiles\Razer\RazerAppEngine\RazerAppEngine.exe"); Procs = 'razer' },
        @{ Name = 'SteelSeries GG'; For = 'SteelSeries'; Paths = @("$env:ProgramFiles\SteelSeries\GG\SteelSeriesGG.exe"); Procs = '^steelseries' },
        @{ Name = 'Corsair iCUE'; For = 'Corsair'; Paths = @("$env:ProgramFiles\Corsair\Corsair iCUE5 Software\iCUE.exe", "$env:ProgramFiles\Corsair\CORSAIR iCUE 4 Software\iCUE.exe"); Procs = '^icue' }
    )
    $procs = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName })
    foreach ($d in $defs) {
        $path = & $find $d.Paths
        $run = [bool](@($procs | Where-Object { $_ -match $d.Procs }).Count)
        $apps += [pscustomobject]@{ Name = $d.Name; For = $d.For; Path = $path; Installed = [bool]$path; Running = $run }
    }
    return $apps
}

function Get-KbmVendor([string]$VidPid) {
    switch -Wildcard ($VidPid) {
        'VID_31E3&*' { 'Wooting' } 'VID_046D&*' { 'Logitech' } 'VID_1532&*' { 'Razer' } 'VID_1038&*' { 'SteelSeries' }
        'VID_1B1C&*' { 'Corsair' } 'VID_3434&*' { 'Keychron' } 'VID_0951&*' { 'HyperX' } 'VID_1E7D&*' { 'ROCCAT' }
        'VID_3367&*' { 'Endgame Gear' } 'VID_373B&*' { 'Pulsar' } 'VID_3554&*' { 'Generic' } default { '' }
    }
}

function Fill-KbmPage {
    $ui = $script:UI
    if (-not $ui -or -not $ui.KbmApps) { return }
    $s = Get-KbmSettings
    $ui.KbmSuppress = $true
    try {
        if ($s) {
            $ui.KbmSpeed.Value = [Math]::Max(1, [Math]::Min(20, $s.PointerSpeed))
            $ui.KbmAccel.Checked = $s.Accel
            if ($s.ScrollLines -lt 0) { $ui.KbmScrollPage.Checked = $true; $ui.KbmScroll.Value = 3 } else { $ui.KbmScrollPage.Checked = $false; $ui.KbmScroll.Value = [Math]::Max(1, [Math]::Min(100, $s.ScrollLines)) }
            Set-UiEnabled $ui.KbmScroll (-not $ui.KbmScrollPage.Checked)
            $ui.KbmDelay.Value = [Math]::Max(0, [Math]::Min(3, $s.KeyDelay))
            $ui.KbmRate.Value = [Math]::Max(0, [Math]::Min(31, $s.KeyRate))
            $ui.KbmAccess.Checked = -not $s.AccessOn
        } else {
            $ui.KbmNote.Text = 'The keyboard and mouse settings helper could not be loaded.'
        }
        Update-KbmLabels
    } finally { $ui.KbmSuppress = $false }
    $apps = @(Get-PeripheralApps)
    $ui.KbmAppList = $apps
    $lv = $ui.KbmApps
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($a in $apps) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$a.Name)
            [void]$it.SubItems.Add([string]$a.For)
            [void]$it.SubItems.Add($(if ($a.Running) { 'running' } elseif ($a.Installed) { 'installed' } else { 'not found' }))
            [void]$it.SubItems.Add([string]$a.Path)
            $it.UseItemStyleForSubItems = $false
            $it.SubItems[2].ForeColor = if ($a.Running) { $script:Theme.Ok } elseif ($a.Installed) { $script:Theme.Text } else { $script:Theme.Muted }
            if (-not $a.Installed) { $it.ForeColor = $script:Theme.Muted }
            $it.Tag = $a
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }
}

function Update-KbmLabels {
    $ui = $script:UI
    $ui.KbmSpeedVal.Text = "$($ui.KbmSpeed.Value) / 20$(if ($ui.KbmSpeed.Value -eq 10) { ' (Windows default)' })"
    $ui.KbmDelayVal.Text = @('Shortest', 'Short', 'Long', 'Longest')[$ui.KbmDelay.Value]
    $ui.KbmRateVal.Text = "$($ui.KbmRate.Value) / 31$(if ($ui.KbmRate.Value -eq 31) { ' (fastest)' })"
}

function Save-KbmSettings {
    $ui = $script:UI
    if (-not (Test-KbmApi)) { return }
    [void][RigSwitchUi.InputSettings]::SetPointerSpeed([int]$ui.KbmSpeed.Value)
    [void][RigSwitchUi.InputSettings]::SetScrollLines($(if ($ui.KbmScrollPage.Checked) { -1 } else { [int]$ui.KbmScroll.Value }))
    [void][RigSwitchUi.InputSettings]::SetKeyDelay([int]$ui.KbmDelay.Value)
    [void][RigSwitchUi.InputSettings]::SetKeyRate([int]$ui.KbmRate.Value)
    [RigSwitchUi.InputSettings]::SetAccessShortcuts(-not $ui.KbmAccess.Checked)
    $cur = Get-MouseAccel
    if ($cur) {
        $want = [bool]$ui.KbmAccel.Checked
        if ($want -ne [bool]($cur[2] -ne 0)) { [void](Set-MouseAccel $(if ($want) { @(6, 10, 1) } else { @(0, 0, 0) })) }
    }
    Write-Log "Keyboard and mouse settings changed: pointer speed $($ui.KbmSpeed.Value), acceleration $($ui.KbmAccel.Checked), scroll $(if ($ui.KbmScrollPage.Checked) { 'one screen' } else { $ui.KbmScroll.Value }), key delay $($ui.KbmDelay.Value), key rate $($ui.KbmRate.Value), accessibility shortcuts off $($ui.KbmAccess.Checked)."
    $ui.StatusText.Text = 'Keyboard and mouse settings applied.'
}

# ---------- VR (SteamVR / Valve Index) ----------
function Get-SteamPath {
    try { return ((Get-ItemProperty 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction Stop).SteamPath -replace '/', '\') } catch { return $null }
}

function Get-SteamVrPath {
    $steam = Get-SteamPath
    if (-not $steam) { return $null }
    $libs = @($steam)
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"')) { $libs += ($m.Groups[1].Value -replace '\\\\', '\') }
    }
    foreach ($l in ($libs | Select-Object -Unique)) {
        $p = Join-Path $l 'steamapps\common\SteamVR'
        if (Test-Path -LiteralPath (Join-Path $p 'bin\win64\vrserver.exe')) { return $p }
    }
    return $null
}

# Valve VR hardware (VID 28DE) other than Steam controllers / Steam Deck / Steam Input's virtual pad
function Get-VrHardware {
    $skip = 'PID_(11FF|1102|1142|1205)'
    return @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        ($_.InstanceId -match 'VID_28DE' -and $_.InstanceId -notmatch $skip) -or $_.FriendlyName -match '(?i)valve index|index hmd|watchman|lighthouse'
    })
}

function Get-VrInfo {
    $hw = @(Get-VrHardware)
    $names = @($hw | ForEach-Object { [string]$_.FriendlyName } | Where-Object { $_ })
    $vrPath = Get-SteamVrPath
    $audioOut = @(); $audioIn = @()
    try {
        $audioOut = @([AudioSwitcher]::GetEndpoints($false) | Where-Object { $_.Name -match '(?i)index|valve' })
        $audioIn = @([AudioSwitcher]::GetEndpoints($true) | Where-Object { $_.Name -match '(?i)index|valve' })
    } catch { }
    return [pscustomobject]@{
        SteamVrPath   = $vrPath
        Running       = [bool](Get-Process -Name vrserver, vrmonitor -ErrorAction SilentlyContinue)
        Hardware      = $hw
        Headset       = [bool](@($names | Where-Object { $_ -match '(?i)index|hmd|hub|camera' }).Count -or @($hw | Where-Object { $_.InstanceId -match 'VID_28DE&PID_2(000|300|613)' }).Count)
        Dongles       = @($names | Where-Object { $_ -match '(?i)watchman' }).Count
        AudioOut      = $audioOut
        AudioIn       = $audioIn
    }
}

function Fill-VrPage {
    $ui = $script:UI
    if (-not $ui -or -not $ui.VrStatus) { return }
    Set-Busy 'Checking SteamVR and VR hardware...'
    try { $v = Get-VrInfo } finally { Clear-Busy }
    $ui.VrInfo = $v
    $lines = @()
    $lines += "SteamVR:            $(if ($v.SteamVrPath) { "installed ($($v.SteamVrPath))" } else { 'not found in your Steam libraries' })"
    $lines += "Running:            $(if ($v.Running) { 'yes' } else { 'no' })"
    $lines += "Headset:            $(if ($v.Headset) { 'Valve VR hardware connected' } else { 'not detected (is the headset powered and plugged in?)' })"
    $lines += "Controller dongles: $($v.Dongles) (Index Knuckles and trackers pair to these; the headset has two built in)"
    $lines += "Headset audio:      $(if ($v.AudioOut.Count) { ($v.AudioOut | ForEach-Object { $_.Name }) -join ', ' } else { 'not found' })"
    $lines += "Headset mic:        $(if ($v.AudioIn.Count) { ($v.AudioIn | ForEach-Object { $_.Name }) -join ', ' } else { 'not found' })"
    if ($v.Hardware.Count) {
        $lines += ''
        $lines += 'Valve devices Windows sees:'
        foreach ($h in ($v.Hardware | Sort-Object FriendlyName)) { $lines += "  $($h.FriendlyName)  [$($h.Status)]" }
    }
    $ui.VrStatus.Text = $lines -join "`r`n"
    $ui.BtnVrStart.Enabled = [bool]$v.SteamVrPath
    $ui.BtnVrRestart.Enabled = [bool]$v.SteamVrPath
    foreach ($pair in @(@($ui.VrPowerState, 'VrPowerSaveOff'), @($ui.VrUsbState, 'UsbSuspendOff'))) {
        $def = @($script:TweakDefs | Where-Object { $_.Id -eq $pair[1] } | Select-Object -First 1)
        if ($def.Count) { $pair[0].Text = Get-TweakStatus $def[0] }
    }
}

function Invoke-VrTweak([string]$Id) {
    $def = @($script:TweakDefs | Where-Object { $_.Id -eq $Id } | Select-Object -First 1)
    if (-not $def.Count) { return }
    $st = Get-TweakStatus $def[0]
    try {
        if ($st -eq 'Applied') { Invoke-TweakRevert $def[0] } else { Invoke-TweakApply $def[0] }
    } catch { [void][System.Windows.Forms.MessageBox]::Show("$($def[0].Name): $($_.Exception.Message)", $script:AppName) }
    if ($script:UI.TweaksLoaded) { try { Refresh-TweakList } catch { } }
    Fill-VrPage
}

function Restart-SteamVr {
    $names = @('vrmonitor', 'vrserver', 'vrcompositor', 'vrdashboard', 'vrwebhelper', 'vrstartup', 'vrprismhost')
    $running = @(Get-Process -Name $names -ErrorAction SilentlyContinue)
    if ($running.Count) {
        if (-not (Confirm-Action 'Restart SteamVR' 'Close SteamVR (and anything running in it) and start it again?')) { return }
        $running | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }
    Start-Process 'steam://rungameid/250820'
    Write-Log 'SteamVR (re)started.'
}

# One-click VR profile: SteamVR as the trigger, the headset's audio, and USB suspend off
function New-VrProfile {
    $v = $script:UI.VrInfo
    if (-not $v) { $v = Get-VrInfo }
    $name = 'VR'; $n = 2
    while ($script:Profiles | Where-Object { $_.Name -eq $name }) { $name = "VR $n"; $n++ }
    $p = New-ProfileObject $name
    if ($v.SteamVrPath) { $p.TriggerExes = @((Join-Path $v.SteamVrPath 'bin\win64\vrmonitor.exe')) }
    else { $p.TriggerExes = @('vrmonitor.exe') }
    if ($v.AudioOut.Count) { $p.AudioOutputId = [string]$v.AudioOut[0].Id; $p.AudioOutputName = [string]$v.AudioOut[0].Name }
    if ($v.AudioIn.Count) { $p.AudioInputId = [string]$v.AudioIn[0].Id; $p.AudioInputName = [string]$v.AudioIn[0].Name }
    $p.Perf.UsbSuspendOff = $true
    [void]$script:Profiles.Add($p)
    Save-Config
    Write-Log "Created profile '$name' (trigger SteamVR, headset audio $(if ($v.AudioOut.Count) { 'set' } else { 'not found' }))."
    Refresh-ProfileList $p
    $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Profiles']
    [void][System.Windows.Forms.MessageBox]::Show("Profile '$name' created. It turns on while SteamVR runs, switches to the headset's speakers and mic$(if (-not $v.AudioOut.Count) { ' (once you pick them on its Audio & Mic page)' }), and keeps USB ports awake.`n`nTick any controllers or apps it should use, then save.", $script:AppName)
}

# ---------- Displays ----------
# Compiled separately from the other UI helpers, so a problem here can't affect anything else
$script:DisplaySource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
namespace RigSwitchDisplay
{
    // ---------- Displays: Windows display configuration (CCD) and display modes ----------
    [StructLayout(LayoutKind.Sequential)] public struct DLuid { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] public struct DRational { public uint Num; public uint Den; }
    [StructLayout(LayoutKind.Sequential)] public struct DPathSource { public DLuid Adapter; public uint Id; public uint ModeIdx; public uint Status; }
    [StructLayout(LayoutKind.Sequential)] public struct DPathTarget { public DLuid Adapter; public uint Id; public uint ModeIdx; public uint Tech; public uint Rotation; public uint Scaling; public DRational Refresh; public uint ScanLine; public int Available; public uint Status; }
    [StructLayout(LayoutKind.Sequential)] public struct DPath { public DPathSource Source; public DPathTarget Target; public uint Flags; }
    [StructLayout(LayoutKind.Explicit, Size = 64)] public struct DMode
    {
        [FieldOffset(0)] public uint Type;          // 1 source, 2 target, 3 desktop image
        [FieldOffset(4)] public uint Id;
        [FieldOffset(8)] public DLuid Adapter;
        [FieldOffset(16)] public uint Width;        // source mode
        [FieldOffset(20)] public uint Height;
        [FieldOffset(24)] public uint PixelFormat;
        [FieldOffset(28)] public int X;
        [FieldOffset(32)] public int Y;
    }
    [StructLayout(LayoutKind.Sequential)] struct DHeader { public uint Type; public uint Size; public DLuid Adapter; public uint Id; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct DTargetName
    {
        public DHeader H; public uint Flags; public uint Tech; public ushort Mfg; public ushort Product; public uint Connector;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Friendly;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Path;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct DSourceName { public DHeader H; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Gdi; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct DAdapterName { public DHeader H; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Path; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct DevMode
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        public short SpecVersion, DriverVersion, Size, DriverExtra; public int Fields;
        public int PositionX, PositionY, Orientation, FixedOutput;
        public short Color, Duplex, YResolution, TTOption, Collate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string FormName;
        public short LogPixels; public int BitsPerPel, PelsWidth, PelsHeight, DisplayFlags, Frequency;
        public int ICMMethod, ICMIntent, MediaType, DitherType, Reserved1, Reserved2, PanningWidth, PanningHeight;
    }

    public class MonitorInfo
    {
        public uint AdapterLow; public int AdapterHigh; public uint TargetId; public uint SourceId;
        public string Name = ""; public string DevicePath = ""; public string Connection = ""; public string Gdi = "";
        public bool Active; public bool Primary; public int Width; public int Height; public double Hz; public int X; public int Y;
        public string Key { get { return AdapterLow.ToString("X") + ":" + AdapterHigh.ToString("X") + ":" + TargetId; } }
    }

    public static class Displays
    {
        [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPaths, out uint numModes);
        [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] DPath[] paths, ref uint numModes, [Out] DMode[] modes, IntPtr topology);
        [DllImport("user32.dll")] static extern int SetDisplayConfig(uint numPaths, [In] DPath[] paths, uint numModes, [In] DMode[] modes, uint flags);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DTargetName r);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DSourceName r);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DAdapterName r);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string device, int mode, ref DevMode dm);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string device, ref DevMode dm, IntPtr hwnd, uint flags, IntPtr param);

        const uint QDC_ALL_PATHS = 1, QDC_ONLY_ACTIVE_PATHS = 2;
        const uint SDC_TOPOLOGY_SUPPLIED = 0x10, SDC_USE_SUPPLIED = 0x20, SDC_APPLY = 0x80, SDC_SAVE = 0x200, SDC_ALLOW_CHANGES = 0x400;
        const uint INVALID = 0xFFFFFFFF;
        public static string LastError = "";

        static void Query(uint flags, out DPath[] paths, out DMode[] modes)
        {
            for (int attempt = 0; ; attempt++)
            {
                uint np, nm;
                int r = GetDisplayConfigBufferSizes(flags, out np, out nm);
                if (r != 0) throw new Exception("GetDisplayConfigBufferSizes failed (" + r + ")");
                paths = new DPath[np]; modes = new DMode[nm];
                r = QueryDisplayConfig(flags, ref np, paths, ref nm, modes, IntPtr.Zero);
                if (r == 122 && attempt < 3) continue;   // changed in between: try again
                if (r != 0) throw new Exception("QueryDisplayConfig failed (" + r + ")");
                Array.Resize(ref paths, (int)np); Array.Resize(ref modes, (int)nm);
                return;
            }
        }

        static string TargetName(DLuid a, uint id, out string path, out uint tech)
        {
            DTargetName t = new DTargetName();
            t.H.Type = 2; t.H.Size = (uint)Marshal.SizeOf(typeof(DTargetName)); t.H.Adapter = a; t.H.Id = id;
            path = ""; tech = 0;
            if (DisplayConfigGetDeviceInfo(ref t) != 0) return "";
            path = t.Path ?? ""; tech = t.Tech;
            return t.Friendly ?? "";
        }
        static string SourceGdi(DLuid a, uint id)
        {
            DSourceName s = new DSourceName();
            s.H.Type = 1; s.H.Size = (uint)Marshal.SizeOf(typeof(DSourceName)); s.H.Adapter = a; s.H.Id = id;
            return DisplayConfigGetDeviceInfo(ref s) == 0 ? (s.Gdi ?? "") : "";
        }
        static string AdapterPath(DLuid a)
        {
            DAdapterName n = new DAdapterName();
            n.H.Type = 4; n.H.Size = (uint)Marshal.SizeOf(typeof(DAdapterName)); n.H.Adapter = a;
            return DisplayConfigGetDeviceInfo(ref n) == 0 ? (n.Path ?? "") : "";
        }
        static string TechName(uint t)
        {
            switch (t)
            {
                case 0: return "VGA"; case 4: return "DVI"; case 5: return "HDMI"; case 6: return "LVDS"; case 10: return "DisplayPort";
                case 11: return "DisplayPort (embedded)"; case 12: return "USB-C / DisplayPort"; case 13: return "Laptop panel"; case 15: return "Miracast";
                case 0x80000000: return "Internal";
                default: return "Other";
            }
        }
        static bool Same(DLuid a, DLuid b) { return a.Low == b.Low && a.High == b.High; }

        // Every connected monitor, on or off
        public static MonitorInfo[] GetMonitors()
        {
            DPath[] paths; DMode[] modes;
            Query(QDC_ALL_PATHS, out paths, out modes);
            System.Collections.Generic.List<MonitorInfo> list = new System.Collections.Generic.List<MonitorInfo>();
            System.Collections.Generic.Dictionary<string, MonitorInfo> byKey = new System.Collections.Generic.Dictionary<string, MonitorInfo>();
            foreach (DPath p in paths)
            {
                if (p.Target.Available == 0) continue;
                string key = p.Target.Adapter.Low.ToString("X") + ":" + p.Target.Adapter.High.ToString("X") + ":" + p.Target.Id;
                MonitorInfo m;
                if (!byKey.TryGetValue(key, out m))
                {
                    m = new MonitorInfo();
                    m.AdapterLow = p.Target.Adapter.Low; m.AdapterHigh = p.Target.Adapter.High; m.TargetId = p.Target.Id;
                    string dp; uint tech;
                    m.Name = TargetName(p.Target.Adapter, p.Target.Id, out dp, out tech);
                    m.DevicePath = dp; m.Connection = TechName(tech);
                    if (m.Name.Length == 0) m.Name = "Display " + p.Target.Id;
                    byKey[key] = m; list.Add(m);
                }
                if ((p.Flags & 1) != 0 && !m.Active)
                {
                    m.Active = true; m.SourceId = p.Source.Id;
                    m.Gdi = SourceGdi(p.Source.Adapter, p.Source.Id);
                    if (p.Target.Refresh.Den != 0) m.Hz = Math.Round((double)p.Target.Refresh.Num / p.Target.Refresh.Den, 2);
                    if (p.Source.ModeIdx != INVALID && p.Source.ModeIdx < modes.Length)
                    {
                        DMode sm = modes[p.Source.ModeIdx];
                        m.Width = (int)sm.Width; m.Height = (int)sm.Height; m.X = sm.X; m.Y = sm.Y;
                        m.Primary = (sm.X == 0 && sm.Y == 0);
                    }
                }
            }
            return list.ToArray();
        }

        static byte[] ToBytes<T>(T[] arr) where T : struct
        {
            int sz = Marshal.SizeOf(typeof(T));
            byte[] b = new byte[sz * arr.Length];
            IntPtr p = Marshal.AllocHGlobal(sz);
            try
            {
                for (int i = 0; i < arr.Length; i++) { Marshal.StructureToPtr(arr[i], p, false); Marshal.Copy(p, b, i * sz, sz); }
            }
            finally { Marshal.FreeHGlobal(p); }
            return b;
        }
        static T[] FromBytes<T>(byte[] b) where T : struct
        {
            int sz = Marshal.SizeOf(typeof(T));
            T[] arr = new T[b.Length / sz];
            IntPtr p = Marshal.AllocHGlobal(sz);
            try
            {
                for (int i = 0; i < arr.Length; i++) { Marshal.Copy(b, i * sz, p, sz); arr[i] = (T)Marshal.PtrToStructure(p, typeof(T)); }
            }
            finally { Marshal.FreeHGlobal(p); }
            return arr;
        }

        // The current arrangement (which monitors are on, positions, resolution, refresh) as text that can be saved
        public static string Capture()
        {
            DPath[] paths; DMode[] modes;
            Query(QDC_ONLY_ACTIVE_PATHS, out paths, out modes);
            System.Text.StringBuilder map = new System.Text.StringBuilder();
            System.Collections.Generic.HashSet<string> seen = new System.Collections.Generic.HashSet<string>();
            foreach (DPath p in paths)
            {
                string k = p.Source.Adapter.Low + "," + p.Source.Adapter.High;
                if (seen.Add(k)) map.Append(k).Append('=').Append(AdapterPath(p.Source.Adapter)).Append(';');
            }
            return "v1|" + Convert.ToBase64String(ToBytes(paths)) + "|" + Convert.ToBase64String(ToBytes(modes)) + "|" + map.ToString();
        }

        // Graphics-adapter IDs change between restarts: map the saved ones to today's by adapter device path
        static DLuid Remap(DLuid old, System.Collections.Generic.Dictionary<string, string> oldPaths, System.Collections.Generic.Dictionary<string, DLuid> nowByPath, DLuid[] nowAll)
        {
            string k = old.Low + "," + old.High;
            string path;
            DLuid now;
            if (oldPaths.TryGetValue(k, out path) && nowByPath.TryGetValue(path, out now)) return now;
            if (nowAll.Length == 1) return nowAll[0];
            return old;
        }

        public static int Apply(string snapshot)
        {
            LastError = "";
            string[] parts = snapshot.Split('|');
            if (parts.Length < 4 || parts[0] != "v1") { LastError = "Saved layout is not readable."; return -1; }
            DPath[] paths = FromBytes<DPath>(Convert.FromBase64String(parts[1]));
            DMode[] modes = FromBytes<DMode>(Convert.FromBase64String(parts[2]));
            System.Collections.Generic.Dictionary<string, string> oldPaths = new System.Collections.Generic.Dictionary<string, string>();
            foreach (string e in parts[3].Split(new char[] { ';' }, StringSplitOptions.RemoveEmptyEntries))
            {
                int i = e.IndexOf('=');
                if (i > 0) oldPaths[e.Substring(0, i)] = e.Substring(i + 1);
            }
            DPath[] all; DMode[] allModes;
            Query(QDC_ALL_PATHS, out all, out allModes);
            System.Collections.Generic.Dictionary<string, DLuid> nowByPath = new System.Collections.Generic.Dictionary<string, DLuid>(StringComparer.OrdinalIgnoreCase);
            System.Collections.Generic.List<DLuid> nowList = new System.Collections.Generic.List<DLuid>();
            foreach (DPath p in all)
            {
                bool dup = false;
                foreach (DLuid l in nowList) if (Same(l, p.Source.Adapter)) { dup = true; break; }
                if (dup) continue;
                nowList.Add(p.Source.Adapter);
                string ap = AdapterPath(p.Source.Adapter);
                if (ap.Length > 0) nowByPath[ap] = p.Source.Adapter;
            }
            DLuid[] nowAll = nowList.ToArray();
            for (int i = 0; i < paths.Length; i++)
            {
                paths[i].Source.Adapter = Remap(paths[i].Source.Adapter, oldPaths, nowByPath, nowAll);
                paths[i].Target.Adapter = Remap(paths[i].Target.Adapter, oldPaths, nowByPath, nowAll);
            }
            for (int i = 0; i < modes.Length; i++) modes[i].Adapter = Remap(modes[i].Adapter, oldPaths, nowByPath, nowAll);
            int r = SetDisplayConfig((uint)paths.Length, paths, (uint)modes.Length, modes, SDC_APPLY | SDC_USE_SUPPLIED | SDC_SAVE | SDC_ALLOW_CHANGES);
            if (r == 0) return 0;
            // Fallback: the same monitors, letting Windows pick their modes
            for (int i = 0; i < paths.Length; i++) { paths[i].Source.ModeIdx = INVALID; paths[i].Target.ModeIdx = INVALID; }
            int r2 = SetDisplayConfig((uint)paths.Length, paths, 0, null, SDC_APPLY | SDC_USE_SUPPLIED | SDC_SAVE | SDC_ALLOW_CHANGES);
            if (r2 != 0) LastError = "Windows refused the layout (" + r + ", " + r2 + "). A monitor in it may be unplugged or switched off.";
            else LastError = "Applied with Windows-chosen resolutions (the exact modes were refused: " + r + ").";
            return r2;
        }

        static bool IsTarget(DPath p, uint aLow, int aHigh, uint targetId) { return p.Target.Adapter.Low == aLow && p.Target.Adapter.High == aHigh && p.Target.Id == targetId; }

        // Keeps only the modes the paths use, renumbered
        static void Compact(DPath[] paths, DMode[] modes, out DMode[] outModes)
        {
            System.Collections.Generic.List<DMode> list = new System.Collections.Generic.List<DMode>();
            for (int i = 0; i < paths.Length; i++)
            {
                if (paths[i].Source.ModeIdx != INVALID && paths[i].Source.ModeIdx < modes.Length) { list.Add(modes[paths[i].Source.ModeIdx]); paths[i].Source.ModeIdx = (uint)(list.Count - 1); }
                if (paths[i].Target.ModeIdx != INVALID && paths[i].Target.ModeIdx < modes.Length) { list.Add(modes[paths[i].Target.ModeIdx]); paths[i].Target.ModeIdx = (uint)(list.Count - 1); }
            }
            outModes = list.ToArray();
        }

        public static int SetActive(uint aLow, int aHigh, uint targetId, bool on)
        {
            LastError = "";
            DPath[] act; DMode[] am;
            Query(QDC_ONLY_ACTIVE_PATHS, out act, out am);
            System.Collections.Generic.List<DPath> keep = new System.Collections.Generic.List<DPath>();
            bool already = false;
            foreach (DPath p in act) { if (IsTarget(p, aLow, aHigh, targetId)) { already = true; if (!on) continue; } keep.Add(p); }
            if (on && already) return 0;
            if (!on && !already) return 0;
            if (!on && keep.Count == 0) { LastError = "At least one monitor has to stay on."; return -1; }
            if (on)
            {
                DPath[] all; DMode[] allModes;
                Query(QDC_ALL_PATHS, out all, out allModes);
                bool found = false;
                foreach (DPath p in all)
                {
                    if (!IsTarget(p, aLow, aHigh, targetId) || p.Target.Available == 0) continue;
                    bool used = false;
                    foreach (DPath k in keep) if (Same(k.Source.Adapter, p.Source.Adapter) && k.Source.Id == p.Source.Id) { used = true; break; }
                    if (used) continue;
                    DPath n = p;
                    n.Flags |= 1; n.Source.ModeIdx = INVALID; n.Target.ModeIdx = INVALID;
                    keep.Add(n); found = true; break;
                }
                if (!found) { LastError = "No free output for that monitor on its graphics card."; return -1; }
            }
            DPath[] np = keep.ToArray();
            DMode[] nm;
            Compact(np, am, out nm);
            int r = SetDisplayConfig((uint)np.Length, np, (uint)nm.Length, nm, SDC_APPLY | SDC_USE_SUPPLIED | SDC_SAVE | SDC_ALLOW_CHANGES);
            if (r != 0)
            {
                for (int i = 0; i < np.Length; i++) { np[i].Source.ModeIdx = INVALID; np[i].Target.ModeIdx = INVALID; }
                r = SetDisplayConfig((uint)np.Length, np, 0, null, SDC_APPLY | SDC_USE_SUPPLIED | SDC_SAVE | SDC_ALLOW_CHANGES);
                if (r != 0) LastError = "Windows refused the change (" + r + ").";
            }
            return r;
        }

        // Primary = the monitor at desktop position 0,0: move every monitor so the chosen one lands there
        public static int SetPrimary(uint aLow, int aHigh, uint targetId)
        {
            LastError = "";
            DPath[] act; DMode[] am;
            Query(QDC_ONLY_ACTIVE_PATHS, out act, out am);
            int dx = 0, dy = 0; bool found = false;
            foreach (DPath p in act)
            {
                if (!IsTarget(p, aLow, aHigh, targetId) || p.Source.ModeIdx == INVALID) continue;
                dx = am[p.Source.ModeIdx].X; dy = am[p.Source.ModeIdx].Y; found = true; break;
            }
            if (!found) { LastError = "That monitor is off; turn it on first."; return -1; }
            if (dx == 0 && dy == 0) return 0;
            for (int i = 0; i < am.Length; i++) { if (am[i].Type == 1) { am[i].X -= dx; am[i].Y -= dy; } }
            int r = SetDisplayConfig((uint)act.Length, act, (uint)am.Length, am, SDC_APPLY | SDC_USE_SUPPLIED | SDC_SAVE | SDC_ALLOW_CHANGES);
            if (r != 0) LastError = "Windows refused the change (" + r + ").";
            return r;
        }

        // Resolutions and refresh rates a monitor supports: "width x height @ hz" (32-bit modes only)
        public static string[] GetModes(string gdi)
        {
            System.Collections.Generic.List<string> list = new System.Collections.Generic.List<string>();
            DevMode dm = new DevMode(); dm.Size = (short)Marshal.SizeOf(typeof(DevMode));
            for (int i = 0; EnumDisplaySettings(gdi, i, ref dm); i++)
            {
                if (dm.BitsPerPel != 32) continue;
                string s = dm.PelsWidth + "x" + dm.PelsHeight + "@" + dm.Frequency;
                if (!list.Contains(s)) list.Add(s);
            }
            return list.ToArray();
        }

        public static int SetMode(string gdi, int width, int height, int hz)
        {
            LastError = "";
            DevMode dm = new DevMode(); dm.Size = (short)Marshal.SizeOf(typeof(DevMode));
            if (!EnumDisplaySettings(gdi, -1, ref dm)) { LastError = "Could not read the current mode."; return -1; }
            dm.PelsWidth = width; dm.PelsHeight = height; dm.Frequency = hz;
            dm.Fields = 0x80000 | 0x100000 | 0x400000;   // width, height, frequency
            int r = ChangeDisplaySettingsEx(gdi, ref dm, IntPtr.Zero, 1, IntPtr.Zero);   // CDS_UPDATEREGISTRY
            if (r != 0) LastError = "Windows refused the mode (" + r + ").";
            return r;
        }
    }

    // ---------- Window positions: which app windows are open, and on which monitor ----------
    public class WinInfo
    {
        public long Handle; public int Pid; public string Exe = ""; public string Class = ""; public string Title = "";
        public int State;                                   // 0 normal, 1 maximized, 2 minimized
        public string Gdi = "";                             // monitor it's on (\\.\DISPLAYn)
        public int X, Y, W, H;                              // normal (not maximized) rectangle, screen pixels
        public int WorkX, WorkY, WorkW, WorkH;              // that monitor's work area (without the taskbar)
    }
    public class ScreenInfo { public string Gdi = ""; public bool Primary; public int X, Y, W, H, WorkX, WorkY, WorkW, WorkH; }

    public static class WindowPlacer
    {
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
        [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] struct WINDOWPLACEMENT { public int Length; public int Flags; public int ShowCmd; public POINT MinPos; public POINT MaxPos; public RECT Normal; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct MONITORINFOEX
        {
            public int Size; public RECT Monitor; public RECT Work; public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Device;
        }
        delegate bool EnumProc(IntPtr h, IntPtr l);
        delegate bool MonEnumProc(IntPtr mon, IntPtr dc, ref RECT r, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc fn, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc fn, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr dc, IntPtr clip, MonEnumProc fn, IntPtr l);
        [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
        [DllImport("user32.dll", EntryPoint = "GetWindowLongW")] static extern int GetWindowLong(IntPtr h, int index);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder sb, int max);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] static extern bool GetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT wp);
        [DllImport("user32.dll")] static extern bool SetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT wp);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr h, int cmd);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromRect(ref RECT r, uint flags);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(POINT pt, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfoW(IntPtr mon, ref MONITORINFOEX mi);
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
        [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int value, int size);
        [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageNameW(IntPtr h, int flags, StringBuilder sb, ref int size);

        public static string LastError = "";

        // Real pixel positions on every monitor, whatever the scaling (Windows 10 1607 and later)
        static IntPtr EnterDpi() { try { return SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch { return IntPtr.Zero; } }
        static void LeaveDpi(IntPtr old) { if (old == IntPtr.Zero) return; try { SetThreadDpiAwarenessContext(old); } catch { } }

        static bool MonInfo(IntPtr mon, out MONITORINFOEX mi)
        {
            mi = new MONITORINFOEX(); mi.Size = Marshal.SizeOf(typeof(MONITORINFOEX));
            return mon != IntPtr.Zero && GetMonitorInfoW(mon, ref mi);
        }

        // Window placement uses "workspace" coordinates, which are offset when the taskbar is at the top or left of the primary monitor
        static void WorkspaceOffset(out int dx, out int dy)
        {
            dx = 0; dy = 0;
            MONITORINFOEX pm;
            if (MonInfo(MonitorFromPoint(new POINT(), 1), out pm)) { dx = pm.Work.L - pm.Monitor.L; dy = pm.Work.T - pm.Monitor.T; }
        }

        static string ExePath(uint pid)
        {
            IntPtr h = OpenProcess(0x1000, false, pid);   // PROCESS_QUERY_LIMITED_INFORMATION
            if (h == IntPtr.Zero) return "";
            try { StringBuilder sb = new StringBuilder(1024); int n = sb.Capacity; return QueryFullProcessImageNameW(h, 0, sb, ref n) ? sb.ToString() : ""; }
            finally { CloseHandle(h); }
        }

        // Store apps live inside ApplicationFrameHost: the real app is the child window from another process
        static uint InnerPid(IntPtr frame, uint framePid)
        {
            uint found = 0;
            EnumChildWindows(frame, delegate(IntPtr c, IntPtr l) { uint p; GetWindowThreadProcessId(c, out p); if (p != framePid) { found = p; return false; } return true; }, IntPtr.Zero);
            return found;
        }

        // App windows you'd see on the taskbar (no tool windows, popups, hidden or cloaked windows)
        public static WinInfo[] List()
        {
            List<WinInfo> list = new List<WinInfo>();
            IntPtr old = EnterDpi();
            try
            {
                uint self = (uint)System.Diagnostics.Process.GetCurrentProcess().Id;
                int dx, dy; WorkspaceOffset(out dx, out dy);
                EnumWindows(delegate(IntPtr h, IntPtr l)
                {
                    try
                    {
                        if (!IsWindowVisible(h)) return true;
                        int ex = GetWindowLong(h, -20);
                        // Owned windows are dialogs, unless the owner is hidden (HWiNFO, older apps) or the window asks for a taskbar button
                        IntPtr owner = GetWindow(h, 4);   // GW_OWNER
                        if (owner != IntPtr.Zero && (ex & 0x40000) == 0 && IsWindowVisible(owner)) return true;
                        if ((ex & 0x80) != 0 && (ex & 0x40000) == 0) return true;               // tool window
                        if ((ex & 0x08000000) != 0) return true;                                // no-activate (overlays)
                        int cloaked = 0;
                        try { if (DwmGetWindowAttribute(h, 14, out cloaked, 4) == 0 && cloaked != 0) return true; } catch { }
                        StringBuilder tb = new StringBuilder(512); GetWindowTextW(h, tb, tb.Capacity);
                        string title = tb.ToString();
                        if (title.Length == 0) return true;
                        StringBuilder cb = new StringBuilder(256); GetClassNameW(h, cb, cb.Capacity);
                        string cls = cb.ToString();
                        if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd" || cls == "Windows.UI.Core.CoreWindow") return true;
                        uint pid; GetWindowThreadProcessId(h, out pid);
                        if (pid == self) return true;
                        if (cls == "ApplicationFrameWindow") { uint inner = InnerPid(h, pid); if (inner != 0) pid = inner; }
                        WinInfo w = new WinInfo();
                        w.Handle = h.ToInt64(); w.Pid = (int)pid; w.Exe = ExePath(pid); w.Class = cls; w.Title = title;
                        WINDOWPLACEMENT wp = new WINDOWPLACEMENT(); wp.Length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
                        GetWindowPlacement(h, ref wp);
                        RECT r;
                        if (IsIconic(h) || IsZoomed(h))
                        {
                            w.State = IsIconic(h) ? 2 : 1;
                            r = wp.Normal; r.L += dx; r.R += dx; r.T += dy; r.B += dy;
                        }
                        else { w.State = 0; GetWindowRect(h, out r); }
                        w.X = r.L; w.Y = r.T; w.W = r.R - r.L; w.H = r.B - r.T;
                        if (w.W < 40 || w.H < 30) return true;
                        IntPtr mon = (w.State == 2) ? MonitorFromRect(ref r, 2) : MonitorFromWindow(h, 2);   // MONITOR_DEFAULTTONEAREST
                        MONITORINFOEX mi;
                        if (MonInfo(mon, out mi))
                        {
                            w.Gdi = mi.Device;
                            w.WorkX = mi.Work.L; w.WorkY = mi.Work.T; w.WorkW = mi.Work.R - mi.Work.L; w.WorkH = mi.Work.B - mi.Work.T;
                        }
                        list.Add(w);
                    }
                    catch { }
                    return true;
                }, IntPtr.Zero);
            }
            finally { LeaveDpi(old); }
            return list.ToArray();
        }

        public static ScreenInfo[] Screens()
        {
            List<ScreenInfo> list = new List<ScreenInfo>();
            IntPtr old = EnterDpi();
            try
            {
                EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate(IntPtr mon, IntPtr dc, ref RECT rc, IntPtr l)
                {
                    MONITORINFOEX mi;
                    if (MonInfo(mon, out mi))
                    {
                        ScreenInfo s = new ScreenInfo();
                        s.Gdi = mi.Device; s.Primary = (mi.Flags & 1) != 0;
                        s.X = mi.Monitor.L; s.Y = mi.Monitor.T; s.W = mi.Monitor.R - mi.Monitor.L; s.H = mi.Monitor.B - mi.Monitor.T;
                        s.WorkX = mi.Work.L; s.WorkY = mi.Work.T; s.WorkW = mi.Work.R - mi.Work.L; s.WorkH = mi.Work.B - mi.Work.T;
                        list.Add(s);
                    }
                    return true;
                }, IntPtr.Zero);
            }
            finally { LeaveDpi(old); }
            return list.ToArray();
        }

        // Moves one window: x/y/w/h is its normal rectangle in screen pixels; state 0 normal, 1 maximized, 2 minimized.
        // Asynchronous calls, so a frozen app can't hold RigSwitch up.
        public static bool Place(long handle, int x, int y, int w, int h, int state)
        {
            LastError = "";
            IntPtr hw = new IntPtr(handle);
            if (!IsWindow(hw)) { LastError = "The window has closed."; return false; }
            if (IsHungAppWindow(hw)) { LastError = "The app isn't responding."; return false; }
            IntPtr old = EnterDpi();
            try
            {
                int dx, dy; WorkspaceOffset(out dx, out dy);
                WINDOWPLACEMENT wp = new WINDOWPLACEMENT(); wp.Length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
                GetWindowPlacement(hw, ref wp);
                wp.Flags = 0;
                wp.Normal.L = x - dx; wp.Normal.T = y - dy; wp.Normal.R = x + w - dx; wp.Normal.B = y + h - dy;
                if (state == 2) { wp.ShowCmd = 7; return SetWindowPlacement(hw, ref wp); }   // stays minimized, restores to the new spot
                if (IsIconic(hw) || IsZoomed(hw)) { wp.ShowCmd = 4; SetWindowPlacement(hw, ref wp); }   // back to normal without taking focus
                SetWindowPos(hw, IntPtr.Zero, x, y, w, h, 0x0004 | 0x0010 | 0x0200 | 0x4000);   // no z-order, no activate, async
                if (state == 1) ShowWindowAsync(hw, 3);
                return true;
            }
            catch (Exception ex) { LastError = ex.Message; return false; }
            finally { LeaveDpi(old); }
        }
    }

}
'@
$script:DisplayOk = $false
try { [void](Import-CachedType 'Displays' $script:DisplaySource @() 'RigSwitchDisplay.Displays'); $script:DisplayOk = $true }
catch { $script:DisplayError = $_.Exception.Message; Write-Log "Display control unavailable: $($script:DisplayError)" }

# ---------- Digital vibrance: NVIDIA (NvAPI) and dedicated AMD cards (ADL saturation) ----------
# Compiled on its own, so a problem here can't affect anything else. Integrated graphics are left alone.
$script:GpuSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
namespace RigSwitchGpu
{
    public static class NvVibrance
    {
        [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)]
        static extern IntPtr QueryInterface(uint id);

        [StructLayout(LayoutKind.Sequential)] public struct DvcInfoEx { public uint version; public int currentLevel; public int minLevel; public int maxLevel; public int defaultLevel; }
        [StructLayout(LayoutKind.Sequential)] public struct DvcInfo { public uint version; public int currentLevel; public int minLevel; public int maxLevel; }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int InitializeD();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetErrorMessageD(int nr, StringBuilder desc);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int EnumPhysicalGpusD([In, Out] IntPtr[] gpus, ref uint count);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GpuFullNameD(IntPtr gpu, StringBuilder name);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int EnumDisplayD(uint index, ref IntPtr handle);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GpusFromDisplayD(IntPtr display, [In, Out] IntPtr[] gpus, ref uint count);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetOutputIdD(IntPtr handle, ref uint outputId);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetDvcExD(IntPtr handle, uint outputId, ref DvcInfoEx info);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int SetDvcExD(IntPtr handle, uint outputId, ref DvcInfoEx info);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetDvcD(IntPtr handle, uint outputId, ref DvcInfo info);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int SetDvcD(IntPtr handle, uint outputId, int level);

        static InitializeD _init; static GetErrorMessageD _errMsg; static EnumPhysicalGpusD _enumGpus; static GpuFullNameD _gpuName;
        static EnumDisplayD _enumDisp; static GpusFromDisplayD _gpusFromDisp; static GetOutputIdD _outId;
        static GetDvcExD _getEx; static SetDvcExD _setEx; static GetDvcD _getLegacy; static SetDvcD _setLegacy;
        static bool _ready;

        static T Load<T>(uint id) where T : class
        {
            IntPtr p = QueryInterface(id);
            if (p == IntPtr.Zero) return null;
            return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }

        static string ErrStr(int code)
        {
            if (_errMsg != null) { StringBuilder sb = new StringBuilder(64); if (_errMsg(code, sb) == 0 && sb.Length > 0) return code + " - " + sb.ToString(); }
            return code.ToString();
        }

        static string EnsureInit()
        {
            if (_ready) return null;
            try
            {
                _init = Load<InitializeD>(0x0150E828); _errMsg = Load<GetErrorMessageD>(0x6C2D048C);
                _enumGpus = Load<EnumPhysicalGpusD>(0xE5AC921F); _gpuName = Load<GpuFullNameD>(0xCEEE8E9F);
                _enumDisp = Load<EnumDisplayD>(0x9ABDD40D); _gpusFromDisp = Load<GpusFromDisplayD>(0x34EF9506);
                _outId = Load<GetOutputIdD>(0xD995937E);
                _getEx = Load<GetDvcExD>(0x0E45002D); _setEx = Load<SetDvcExD>(0x4A82C2B1);
                _getLegacy = Load<GetDvcD>(0x4085DE45); _setLegacy = Load<SetDvcD>(0x172409B4);
                if (_init == null || _enumGpus == null || _gpuName == null || _enumDisp == null || _gpusFromDisp == null || _outId == null || (_getEx == null && _getLegacy == null))
                    return "NvAPI functions not found";
                int r = _init();
                if (r != 0) return "NvAPI_Initialize failed (" + ErrStr(r) + ")";
                _ready = true;
                return null;
            }
            catch (DllNotFoundException) { return "No NVIDIA driver (nvapi64.dll)"; }
            catch (Exception ex) { return "NvAPI unavailable: " + ex.Message; }
        }

        public static bool Available { get { return EnsureInit() == null; } }

        // 0-100 % mapped onto the driver's own range (Ex API 0-100, legacy 0-63)
        static int Scale(int percent, int min, int max)
        {
            int p = Math.Max(0, Math.Min(100, percent));
            return min + (int)Math.Round((max - min) * (p / 100.0));
        }

        static string GpuName(IntPtr gpu) { StringBuilder sb = new StringBuilder(64); return _gpuName(gpu, sb) == 0 ? sb.ToString() : "NVIDIA GPU"; }

        // stock = the driver's default level. Only displays driven by an NVIDIA GPU are touched.
        public static string Apply(int percent, bool stock)
        {
            string err = EnsureInit();
            if (err != null) return err;
            IntPtr[] gpus = new IntPtr[64]; uint gpuCount = 0;
            int r = _enumGpus(gpus, ref gpuCount);
            if (r != 0 || gpuCount == 0) return "No NVIDIA GPU found (" + ErrStr(r) + ")";
            StringBuilder sb = new StringBuilder();
            int applied = 0;
            for (uint i = 0; i < 16; i++)
            {
                IntPtr h = IntPtr.Zero;
                r = _enumDisp(i, ref h);
                if (r != 0) break;
                IntPtr[] owners = new IntPtr[64]; uint ownerCount = 0;
                r = _gpusFromDisp(h, owners, ref ownerCount);
                if (r != 0 || ownerCount == 0) continue;
                uint outId = 0;
                r = _outId(h, ref outId);
                if (r != 0) { sb.Append("display " + i + ": no output id; "); continue; }
                if (_getEx != null && _setEx != null)
                {
                    DvcInfoEx info = new DvcInfoEx();
                    info.version = (uint)(Marshal.SizeOf(typeof(DvcInfoEx)) | (1 << 16));
                    if (_getEx(h, outId, ref info) == 0)
                    {
                        int level = stock ? info.defaultLevel : Scale(percent, info.minLevel, info.maxLevel);
                        info.currentLevel = level;
                        if (_setEx(h, outId, ref info) == 0) { sb.Append("display " + i + " -> " + level + "; "); applied++; continue; }
                    }
                }
                if (_getLegacy != null && _setLegacy != null)
                {
                    DvcInfo info = new DvcInfo();
                    info.version = (uint)(Marshal.SizeOf(typeof(DvcInfo)) | (1 << 16));
                    int rl = _getLegacy(h, outId, ref info);
                    if (rl == 0)
                    {
                        int level = stock ? (info.minLevel + info.maxLevel) / 2 : Scale(percent, info.minLevel, info.maxLevel);
                        rl = _setLegacy(h, outId, level);
                        if (rl == 0) { sb.Append("display " + i + " -> " + level + " (legacy); "); applied++; continue; }
                    }
                    sb.Append("display " + i + ": failed (" + ErrStr(rl) + "); ");
                }
            }
            if (applied == 0) sb.Append("no NVIDIA display was changed");
            return GpuName(gpus[0]) + ": " + sb.ToString().Trim();
        }
    }

    public class AmdDisplayInfo { public int Adapter; public int Display; public int Min; public int Max; public int Def; public int Orig; public bool Boosted; }

    public static class AmdVibrance
    {
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr AdlAlloc(int size);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Main_Control_Create(AdlAlloc cb, int enumConnected);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Adapter_NumberOfAdapters_Get(out int count);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Adapter_AdapterInfo_Get(IntPtr info, int size);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Adapter_ASICFamilyType_Get(int adapter, out int types, out int valids);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Display_DisplayInfo_Get(int adapter, ref int count, out IntPtr info, int forceDetect);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Display_Color_Get(int adapter, int display, int colorType, out int cur, out int def, out int min, out int max, out int step);
        [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Display_Color_Set(int adapter, int display, int colorType, int value);

        const int SATURATION = 4;
        const int ADAPTERINFO_SIZE = 1572;
        const int DISPLAYINFO_SIZE = 552;
        static AdlAlloc _alloc = new AdlAlloc(Alloc);
        static IntPtr Alloc(int size) { return Marshal.AllocCoTaskMem(size); }
        static List<AmdDisplayInfo> _displays = new List<AmdDisplayInfo>();
        static bool _detected;
        public static string GpuName = "";
        public static string Status = "";
        public static bool Available { get { return _displays.Count > 0; } }

        static bool NameLooksDiscrete(string name)
        {
            if (string.IsNullOrEmpty(name)) return false;
            string n = name.ToLowerInvariant();
            if (Regex.IsMatch(n, @"\brx\s?\d")) return true;
            if (n.Contains("radeon pro") || n.Contains("radeon vii") || n.Contains("frontier")) return true;
            return Regex.IsMatch(n, @"\br[579]\s?\d{3}");
        }

        static bool IsDiscrete(int adapter, string name)
        {
            try
            {
                int types, valids;
                if (ADL_Adapter_ASICFamilyType_Get(adapter, out types, out valids) == 0 && (valids & 3) != 0)
                {
                    if ((types & 2) != 0) return false;
                    if ((types & 1) != 0) return true;
                }
            }
            catch (Exception) { }
            return NameLooksDiscrete(name);
        }

        // Displays driven by a DEDICATED Radeon card (integrated Radeon graphics are ignored). Runs once.
        public static string Detect()
        {
            if (_detected) return Status;
            _detected = true;
            try
            {
                if (ADL_Main_Control_Create(_alloc, 1) != 0) { Status = "ADL could not start"; return Status; }
                int n;
                if (ADL_Adapter_NumberOfAdapters_Get(out n) != 0 || n < 1) { Status = "No AMD adapters"; return Status; }
                int total = ADAPTERINFO_SIZE * n;
                IntPtr buf = Marshal.AllocCoTaskMem(total);
                try
                {
                    Marshal.Copy(new byte[total], 0, buf, total);
                    if (ADL_Adapter_AdapterInfo_Get(buf, total) != 0) { Status = "ADL adapter list failed"; return Status; }
                    Dictionary<int, bool> seen = new Dictionary<int, bool>();
                    for (int i = 0; i < n; i++)
                    {
                        IntPtr p = IntPtr.Add(buf, i * ADAPTERINFO_SIZE);
                        int idx = Marshal.ReadInt32(p, 4);
                        int vendor = Marshal.ReadInt32(p, 276);
                        int present = Marshal.ReadInt32(p, 792);
                        if ((vendor != 1002 && vendor != 0x1002) || present != 1) continue;
                        string name = Marshal.PtrToStringAnsi(IntPtr.Add(p, 280));
                        if (!IsDiscrete(idx, name)) continue;
                        int num = 0; IntPtr di;
                        if (ADL_Display_DisplayInfo_Get(idx, ref num, out di, 0) != 0 || di == IntPtr.Zero) continue;
                        try
                        {
                            for (int d = 0; d < num; d++)
                            {
                                IntPtr q = IntPtr.Add(di, d * DISPLAYINFO_SIZE);
                                int logical = Marshal.ReadInt32(q, 0);
                                int value = Marshal.ReadInt32(q, 548);
                                if ((value & 3) != 3 || seen.ContainsKey(logical)) continue;
                                int cur, def, min, max, step;
                                if (ADL_Display_Color_Get(idx, logical, SATURATION, out cur, out def, out min, out max, out step) != 0 || max <= min) continue;
                                AmdDisplayInfo ad = new AmdDisplayInfo();
                                ad.Adapter = idx; ad.Display = logical; ad.Min = min; ad.Max = max; ad.Def = def; ad.Orig = cur;
                                _displays.Add(ad); seen[logical] = true;
                                if (GpuName.Length == 0) GpuName = name;
                            }
                        }
                        finally { Marshal.FreeCoTaskMem(di); }
                    }
                }
                finally { Marshal.FreeCoTaskMem(buf); }
            }
            catch (DllNotFoundException) { Status = "No AMD driver"; return Status; }
            catch (Exception ex) { Status = "AMD detection failed: " + ex.Message; return Status; }
            Status = _displays.Count == 0 ? "No display on a dedicated AMD card" : GpuName + ": " + _displays.Count + " display(s)";
            return Status;
        }

        // Saturation from 0-100 %; stock puts back what was there before
        public static string Apply(int percent, bool stock)
        {
            if (_displays.Count == 0) return "";
            StringBuilder sb = new StringBuilder();
            foreach (AmdDisplayInfo d in _displays)
            {
                try
                {
                    int target;
                    if (stock) { if (!d.Boosted) continue; target = d.Orig; }
                    else
                    {
                        if (!d.Boosted)
                        {
                            int cur, def, min, max, step;
                            d.Orig = ADL_Display_Color_Get(d.Adapter, d.Display, SATURATION, out cur, out def, out min, out max, out step) == 0 ? cur : d.Def;
                        }
                        target = d.Min + (int)Math.Round((d.Max - d.Min) * (Math.Max(0, Math.Min(100, percent)) / 100.0));
                    }
                    int r = ADL_Display_Color_Set(d.Adapter, d.Display, SATURATION, target);
                    if (r == 0) { d.Boosted = !stock; sb.Append("display " + d.Display + " saturation -> " + target + "; "); }
                    else sb.Append("display " + d.Display + " failed (" + r + "); ");
                }
                catch (Exception ex) { sb.Append("display " + d.Display + ": " + ex.Message + "; "); }
            }
            return GpuName + ": " + sb.ToString().Trim();
        }
    }
}
'@
$script:GpuOk = $false
try { [void](Import-CachedType 'Gpu' $script:GpuSource @() 'RigSwitchGpu.NvVibrance'); $script:GpuOk = $true }
catch { Write-Log "Digital vibrance unavailable: $($_.Exception.Message)" }
$script:VibranceActive = $null   # level applied now ($null = stock)

# Sets digital vibrance on NVIDIA displays (and saturation on a dedicated AMD card). -Stock puts the driver default back.
function Set-GpuVibrance([int]$Level, [switch]$Stock) {
    if (-not $script:GpuOk) { return $false }
    $ok = $false
    try {
        $nv = [RigSwitchGpu.NvVibrance]::Apply($Level, [bool]$Stock)
        Write-Log "Digital vibrance $(if ($Stock) { 'back to default' } else { "$Level%" }): $nv"
        if ($nv -match '->') { $ok = $true }
    } catch { Write-Log "Digital vibrance failed: $($_.Exception.Message)" }
    try {
        if (Test-Path (Join-Path $env:SystemRoot 'System32\atiadlxx.dll')) {
            [void][RigSwitchGpu.AmdVibrance]::Detect()
            if ([RigSwitchGpu.AmdVibrance]::Available) {
                $amd = [RigSwitchGpu.AmdVibrance]::Apply($Level, [bool]$Stock)
                if ($amd) { Write-Log "Saturation $(if ($Stock) { 'restored' } else { "$Level%" }): $amd"; $ok = $true }
            }
        }
    } catch { Write-Log "AMD saturation failed: $($_.Exception.Message)" }
    $script:VibranceActive = if ($Stock) { $null } else { $Level }
    return $ok
}

# Applies a profile's vibrance setting right away (profile active and its Displays page saved, or category changed)
function Set-ProfileVibranceNow($P) {
    if ($P.VibranceOn) {
        if (Set-GpuVibrance ([int]$P.VibranceLevel)) {
            if (-not $script:PerfState) { $script:PerfState = [pscustomobject]@{ PowerPrev = $null; UsbScheme = $null; UsbAc = $null; UsbDc = $null; MousePrev = $null; Closed = @(); RestartClosed = $false } }
            $script:PerfState | Add-Member -NotePropertyName Vibrance -NotePropertyValue $true -Force
            Save-Config
        }
    } elseif ($null -ne $script:VibranceActive) {
        [void](Set-GpuVibrance 0 -Stock)
        if ($script:PerfState) { $script:PerfState | Add-Member -NotePropertyName Vibrance -NotePropertyValue $false -Force }
        Save-Config
    }
}

# Monitors switching on/off can reset vibrance in the driver: put the profile's level back
function Update-GpuVibrance {
    if ($null -ne $script:VibranceActive) { [void](Set-GpuVibrance ([int]$script:VibranceActive)) }
}

# $script:DisplayLayouts (saved arrangements: Name, Snapshot, Signature, Summary, Windows, RestoreWindows, OpenMissing) is created next to the other settings

function Get-Monitors {
    if (-not $script:DisplayOk) { return @() }
    try { return @([RigSwitchDisplay.Displays]::GetMonitors()) } catch { Write-Log "Reading monitors failed: $($_.Exception.Message)"; return @() }
}

# Which monitors are on, where, and at what mode: used to skip re-applying a layout that's already in place
function Get-DisplaySignature($Monitors = $null) {
    if ($null -eq $Monitors) { $Monitors = Get-Monitors }
    return ((@($Monitors | Where-Object { $_.Active } | ForEach-Object { "$($_.DevicePath)|$($_.Width)x$($_.Height)@$([Math]::Round($_.Hz))|$($_.X),$($_.Y)" }) | Sort-Object) -join ';')
}

function Get-DisplaySummary($Monitors) {
    $on = @($Monitors | Where-Object { $_.Active } | Sort-Object X, Y)
    $off = @($Monitors | Where-Object { -not $_.Active })
    $txt = (@($on | ForEach-Object { "$($_.Name)$(if ($_.Primary) { ' (primary)' }) $($_.Width)x$($_.Height) $([Math]::Round($_.Hz)) Hz" })) -join ', '
    if ($off.Count) { $txt += "  |  off: $((@($off | ForEach-Object { $_.Name })) -join ', ')" }
    return $txt
}

function Find-DisplayLayout([string]$Name) {
    return @($script:DisplayLayouts | Where-Object { $_.Name -eq $Name } | Select-Object -First 1)[0]
}

function Save-CurrentDisplayLayout([string]$Name) {
    $snap = [RigSwitchDisplay.Displays]::Capture()
    $mons = Get-Monitors
    $old = Find-DisplayLayout $Name
    $wins = @(Get-LayoutWindows)
    if ($old) { Copy-WindowChoices @($old.Windows) $wins }
    $obj = [pscustomobject]@{
        Name = $Name; Snapshot = $snap; Signature = (Get-DisplaySignature $mons); Summary = (Get-DisplaySummary $mons)
        Windows = $wins
        RestoreWindows = $(if ($old) { [bool]$old.RestoreWindows } else { $true })
        OpenMissing = $(if ($old) { [bool]$old.OpenMissing } else { $false })
    }
    if ($old) {
        $i = $script:DisplayLayouts.IndexOf($old)
        $script:DisplayLayouts[$i] = $obj
    } else { [void]$script:DisplayLayouts.Add($obj) }
    Save-Config
    Write-Log "Display layout '$Name' saved: $($obj.Summary). $($wins.Count) window(s) remembered."
    return $obj
}

# ---------- Window positions saved with a layout ----------
# Background and system windows that are never worth remembering
$script:WinSkipExe = @('textinputhost.exe', 'searchhost.exe', 'searchapp.exe', 'startmenuexperiencehost.exe', 'shellexperiencehost.exe',
    'lockapp.exe', 'applicationframehost.exe', 'systemsettingsbroker.exe', 'widgets.exe', 'gamebar.exe', 'nvidia overlay.exe')
$script:WinStates = @('Normal', 'Maximized', 'Minimized')

# Active monitors by Windows name (\\.\DISPLAYn), which changes as monitors go on and off
function Get-GdiMonitorMap {
    $map = @{}
    foreach ($m in @(Get-Monitors | Where-Object { $_.Active -and $_.Gdi })) { $map[[string]$m.Gdi] = $m }
    return $map
}

# Monitor identity that stays the same whichever monitors are on
function Get-MonitorId($Monitor) {
    if ($Monitor.DevicePath) { return [string]$Monitor.DevicePath }
    return [string]$Monitor.Name
}

# Open app windows and where they sit, relative to the work area of the monitor they're on
function Get-LayoutWindows {
    if (-not $script:DisplayOk) { return }
    $map = Get-GdiMonitorMap
    $wins = @()
    try { $wins = @([RigSwitchDisplay.WindowPlacer]::List()) } catch { Write-Log "Reading open windows failed: $($_.Exception.Message)"; return }
    foreach ($w in $wins) {
        if (-not $w.Exe) { continue }
        $app = [System.IO.Path]::GetFileName([string]$w.Exe)
        if ($script:WinSkipExe -contains $app.ToLower()) { continue }
        $m = $map[[string]$w.Gdi]
        if (-not $m) { continue }
        [pscustomobject]@{
            Exe = [string]$w.Exe; App = $app; Class = [string]$w.Class; Title = [string]$w.Title
            Monitor = (Get-MonitorId $m); MonitorName = [string]$m.Name; State = $script:WinStates[$w.State]
            RelX = $w.X - $w.WorkX; RelY = $w.Y - $w.WorkY; W = $w.W; H = $w.H; WorkW = $w.WorkW; WorkH = $w.WorkH
            Include = $true
        }
    }
}

# Keeps apps you unticked unticked when the windows are captured again
function Copy-WindowChoices($From, $To) {
    $off = @{}
    foreach ($e in @($From)) { if ($e -and -not $e.Include) { $off["$([System.IO.Path]::GetFileName([string]$e.Exe))|$($e.Class)".ToLower()] = $true } }
    foreach ($e in @($To)) { if ($off.ContainsKey("$([System.IO.Path]::GetFileName([string]$e.Exe))|$($e.Class)".ToLower())) { $e.Include = $false } }
}

# Same spot on the same monitor; scaled if that monitor's work area is a different size now
function Get-WindowTarget($Entry, $Screen) {
    $sx = if ($Entry.WorkW -gt 0) { $Screen.WorkW / [double]$Entry.WorkW } else { 1.0 }
    $sy = if ($Entry.WorkH -gt 0) { $Screen.WorkH / [double]$Entry.WorkH } else { 1.0 }
    $w = [int][Math]::Round($Entry.W * $sx); $h = [int][Math]::Round($Entry.H * $sy)
    $slack = 16   # windows have invisible borders a few pixels outside what you see
    $w = [Math]::Max(120, [Math]::Min($w, $Screen.WorkW + $slack)); $h = [Math]::Max(80, [Math]::Min($h, $Screen.WorkH + $slack))
    $x = $Screen.WorkX + [int][Math]::Round($Entry.RelX * $sx); $y = $Screen.WorkY + [int][Math]::Round($Entry.RelY * $sy)
    $x = [Math]::Max($Screen.WorkX - $slack, [Math]::Min($x, $Screen.WorkX + $Screen.WorkW + $slack - $w))
    $y = [Math]::Max($Screen.WorkY - $slack, [Math]::Min($y, $Screen.WorkY + $Screen.WorkH + $slack - $h))
    return @{ X = $x; Y = $y; W = $w; H = $h }
}

# One pass: match saved windows to open ones and move what isn't in place. Returns how many moved.
# $Done (entry index -> $true) collects the ones handled; -PendingOnly skips those.
# "Friends - Discord" -> "Discord": the part of a title that stays the same while the rest changes
function Get-TitleTail([string]$Title) {
    $i = $Title.LastIndexOf(' - ')
    if ($i -lt 0) { return '' }
    return $Title.Substring($i + 3).Trim()
}

# $Why (entry index -> reason) collects why saved windows weren't placed
function Invoke-WindowPlacement($Layout, [hashtable]$Done, [switch]$PendingOnly, [hashtable]$Why = $null) {
    $entries = @($Layout.Windows | Where-Object { $_ -and $_.Include })
    if (-not $entries.Count) { return 0 }
    $screens = @{}
    foreach ($sc in @([RigSwitchDisplay.WindowPlacer]::Screens())) { $screens[[string]$sc.Gdi] = $sc }
    $byMon = @{}
    foreach ($m in @(Get-Monitors | Where-Object { $_.Active -and $_.Gdi })) { if ($screens.ContainsKey([string]$m.Gdi)) { $byMon[(Get-MonitorId $m)] = $screens[[string]$m.Gdi] } }
    $wins = @([RigSwitchDisplay.WindowPlacer]::List())
    # Matched by program name, not full path: apps like Discord install every update in a new folder (app-1.0.1424).
    # Best match first: same path, kind and title; same program, kind and title; same program, kind and title ending
    # ("... - Discord"); same program and kind; same program.
    $used = @{}; $match = @{}
    foreach ($rule in 1..5) {
        for ($i = 0; $i -lt $entries.Count; $i++) {
            if ($match.ContainsKey($i)) { continue }
            $e = $entries[$i]
            $eName = [System.IO.Path]::GetFileName([string]$e.Exe)
            foreach ($w in $wins) {
                if ($used.ContainsKey($w.Handle) -or -not $w.Exe) { continue }
                if ([System.IO.Path]::GetFileName([string]$w.Exe) -ne $eName) { continue }
                $ok = switch ($rule) {
                    1 { $w.Exe -eq $e.Exe -and $w.Class -eq $e.Class -and $w.Title -eq $e.Title }
                    2 { $w.Class -eq $e.Class -and $w.Title -eq $e.Title }
                    3 { $tail = Get-TitleTail $e.Title; $w.Class -eq $e.Class -and $tail -and (Get-TitleTail $w.Title) -eq $tail }
                    4 { $w.Class -eq $e.Class }
                    5 { $true }
                }
                if (-not $ok) { continue }
                $match[$i] = $w; $used[$w.Handle] = $true
                # Remember where the program lives now, so "open apps that aren't running" uses the current copy
                if ($w.Exe -ne $e.Exe) { $e.Exe = [string]$w.Exe; $script:WinPathsChanged = $true }
                break
            }
        }
    }
    if ($Why) {
        for ($i = 0; $i -lt $entries.Count; $i++) { if (-not $match.ContainsKey($i) -and -not $Done.ContainsKey($i)) { $Why[$i] = 'not open' } }
    }
    $moved = 0
    for ($i = 0; $i -lt $entries.Count; $i++) {
        if (-not $match.ContainsKey($i)) { continue }
        if ($PendingOnly -and $Done.ContainsKey($i)) { continue }
        $e = $entries[$i]; $w = $match[$i]
        $sc = $byMon[[string]$e.Monitor]
        if (-not $sc) { if ($Why) { $Why[$i] = 'its monitor is off' }; continue }
        $t = Get-WindowTarget $e $sc
        $st = [Math]::Max(0, [Array]::IndexOf($script:WinStates, [string]$e.State))
        $near = ([Math]::Abs($w.X - $t.X) -le 3) -and ([Math]::Abs($w.Y - $t.Y) -le 3) -and ([Math]::Abs($w.W - $t.W) -le 3) -and ([Math]::Abs($w.H - $t.H) -le 3)
        if ($w.State -eq $st -and $w.Gdi -eq $sc.Gdi -and ($st -ne 0 -or $near)) { $Done[$i] = $true; if ($Why) { $Why.Remove($i) }; continue }
        if ([RigSwitchDisplay.WindowPlacer]::Place([long]$w.Handle, $t.X, $t.Y, $t.W, $t.H, $st)) { $moved++; $Done[$i] = $true; if ($Why) { $Why.Remove($i) } }
        else {
            $err = [RigSwitchDisplay.WindowPlacer]::LastError
            if ($Why) { $Why[$i] = "couldn't be moved ($err)" }
            Write-Log "Couldn't move '$($e.Title)' ($($e.App)): $err" 'Debug'
        }
    }
    return $moved
}

# Opens ticked apps that aren't running at all (one copy each). Started through Explorer,
# so they run as you rather than with RigSwitch's admin rights.
# The saved program path, or the newest copy for apps that keep each version in its own folder (Discord: app-1.0.1424)
function Resolve-AppPath([string]$Exe) {
    if (-not $Exe) { return '' }
    if (Test-Path -LiteralPath $Exe) { return $Exe }
    try {
        $name = Split-Path $Exe -Leaf
        $root = Split-Path (Split-Path $Exe -Parent) -Parent
        if ($root -and (Test-Path -LiteralPath $root)) {
            $c = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-Item -LiteralPath (Join-Path $_.FullName $name) -ErrorAction SilentlyContinue } | Where-Object { $_ } | Sort-Object LastWriteTime -Descending)
            if ($c.Count) { return $c[0].FullName }
        }
    } catch { }
    return ''
}

function Start-MissingLayoutApps($Layout) {
    $running = @{}
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { $running[($p.ProcessName + '.exe').ToLower()] = $true }
    $seen = @{}
    $n = 0
    foreach ($saved in @($Layout.Windows | Where-Object { $_ -and $_.Include } | ForEach-Object { [string]$_.Exe })) {
        $app = [System.IO.Path]::GetFileName($saved)
        if (-not $app -or $seen.ContainsKey($app.ToLower()) -or $running.ContainsKey($app.ToLower())) { continue }
        $seen[$app.ToLower()] = $true
        if ($app -eq 'explorer.exe' -or $saved -match '\\WindowsApps\\') { continue }
        $exe = Resolve-AppPath $saved
        if (-not $exe) { Write-Log "Layout '$($Layout.Name)': can't open $app - it's no longer at $saved."; continue }
        try {
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $exe)
            $n++
            Write-Log "Layout '$($Layout.Name)': opened $app."
        } catch { Write-Log "Layout '$($Layout.Name)': couldn't open $app - $($_.Exception.Message)" }
    }
    return $n
}

# Windows rearranges windows by itself for a few seconds after monitors change, so placing runs in passes:
# 2 s and 5 s after the switch, then (only for apps that were just opened) at 10, 20 and 35 s
function Start-WindowRestore($Layout) {
    if (-not $Layout -or -not $Layout.RestoreWindows) { return }
    $total = @($Layout.Windows | Where-Object { $_ -and $_.Include }).Count
    if (-not $total) { return }
    Stop-WindowRestore
    $launched = 0
    if ($Layout.OpenMissing) { $launched = Start-MissingLayoutApps $Layout }
    $script:WinRestore = @{ Layout = $Layout; Pass = 0; Done = @{}; Why = @{}; Total = $total; Launched = $launched; Delays = @(2000, 3000, 5000, 10000, 15000) }
    $script:WinPathsChanged = $false
    if ($script:WinDlg -and $script:WinDlg.Hint) { $script:WinDlg.Hint.Text = 'Moving windows...' }
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 2000
    $t.Add_Tick({ param($s, $e) Step-WindowRestore })
    $script:WinRestoreTimer = $t
    $t.Start()
}

function Step-WindowRestore {
    $r = $script:WinRestore; $t = $script:WinRestoreTimer
    if (-not $r -or -not $t) { return }
    $t.Stop()
    $r.Pass++
    $n = 0
    try { $n = Invoke-WindowPlacement $r.Layout $r.Done -PendingOnly:($r.Pass -gt 2) -Why $r.Why } catch { Write-Log "Placing windows failed: $($_.Exception.Message)" }
    if ($n) { Write-Log "Layout '$($r.Layout.Name)': moved $n window(s) (pass $($r.Pass))." 'Debug' }
    $more = ($r.Pass -lt 2) -or ($r.Launched -and $r.Pass -lt $r.Delays.Count -and $r.Done.Count -lt $r.Total)
    if ($more) { $t.Interval = $r.Delays[$r.Pass]; $t.Start(); return }
    $entries = @($r.Layout.Windows | Where-Object { $_ -and $_.Include })
    $missing = @($r.Why.Keys | Sort-Object | ForEach-Object { "$($entries[$_].App) '$($entries[$_].Title)': $($r.Why[$_])" })
    $msg = "$($r.Done.Count) of $($r.Total) saved window(s) in place."
    Write-Log "Layout '$($r.Layout.Name)': $msg$(if ($missing.Count) { ' Not placed: ' + ($missing -join '; ') + '.' })"
    if ($script:WinDlg -and $script:WinDlg.Hint) {
        $script:WinDlg.Hint.Text = $msg + $(if ($missing.Count) { ' Not placed: ' + (@($r.Why.Keys | ForEach-Object { "$($entries[$_].App) ($($r.Why[$_]))" }) -join ', ') } else { '' })
    }
    # Saved program paths that moved (app updates) are kept up to date for real layouts
    if ($script:WinPathsChanged -and @($script:DisplayLayouts) -contains $r.Layout) { Save-Config }
    $script:WinPathsChanged = $false
    Stop-WindowRestore
}

function Stop-WindowRestore {
    if ($script:WinRestoreTimer) { try { $script:WinRestoreTimer.Stop(); $script:WinRestoreTimer.Dispose() } catch { } }
    $script:WinRestoreTimer = $null
    $script:WinRestore = $null
}

# Applies a saved layout; returns $true when Windows accepted it
# -Manual (tray or Displays page): put the windows back even when the monitors are already right
function Invoke-DisplayLayout($Layout, [switch]$Quiet, [switch]$Manual) {
    if (-not $script:DisplayOk -or -not $Layout) { return $false }
    if ((Get-DisplaySignature) -eq $Layout.Signature) {
        if (-not $Quiet) { Write-Log "Display layout '$($Layout.Name)' is already in place." 'Debug' }
        if ($Manual) { Start-WindowRestore $Layout }
        return $true
    }
    $r = -1
    try { $r = [RigSwitchDisplay.Displays]::Apply([string]$Layout.Snapshot) } catch { Write-Log "Display layout '$($Layout.Name)' failed: $($_.Exception.Message)"; return $false }
    $msg = [RigSwitchDisplay.Displays]::LastError
    if ($r -eq 0) { Write-Log "Display layout '$($Layout.Name)' applied.$(if ($msg) { " $msg" })"; Update-GpuVibrance; Start-WindowRestore $Layout; return $true }
    Write-Log "Display layout '$($Layout.Name)' not applied: $msg"
    return $false
}

# Profile -> layout. '' = the default layout, '(keep)' = leave the displays alone
function Set-DisplayForProfile($ProfileObj) {
    if (-not $script:DisplayOk) { return }
    $name = if ($ProfileObj) { [string]$ProfileObj.DisplayLayout } else { '' }
    if ($name -eq '(keep)') { return }
    if (-not $name) { $name = [string]$script:AppSettings.DefaultDisplayLayout }
    if (-not $name) { return }
    $l = Find-DisplayLayout $name
    if (-not $l) { Write-Log "Display layout '$name' was not found (deleted?)."; return }
    [void](Invoke-DisplayLayout $l)
}

# After a manual change: keep it, or go back automatically after the revert time (in case the screen went black
# or the monitors you need are at another desk or rig)
function Format-Countdown([int]$Sec) {
    if ($Sec -lt 60) { return "$Sec s" }
    return ('{0}:{1:00}' -f [Math]::Floor($Sec / 60), ($Sec % 60))
}

function Confirm-DisplayChange([string]$Previous, [string]$What) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = "$($script:AppName) - Keep display settings?"; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.StartPosition = 'CenterScreen'; $f.TopMost = $true; $f.ClientSize = New-Object System.Drawing.Size(420, 130)
    $lbl = New-Object System.Windows.Forms.Label; $lbl.UseMnemonic = $false; $lbl.Location = New-Object System.Drawing.Point(14, 14); $lbl.Size = New-Object System.Drawing.Size(392, 60)
    $keep = New-Object System.Windows.Forms.Button; $keep.Text = 'Keep'; $keep.DialogResult = 'OK'; $keep.Location = New-Object System.Drawing.Point(222, 86); $keep.Size = New-Object System.Drawing.Size(90, 30)
    $rev = New-Object System.Windows.Forms.Button; $rev.Text = 'Revert'; $rev.DialogResult = 'Cancel'; $rev.Location = New-Object System.Drawing.Point(318, 86); $rev.Size = New-Object System.Drawing.Size(90, 30)
    $f.Controls.AddRange(@($lbl, $keep, $rev)); $f.AcceptButton = $keep; $f.CancelButton = $rev
    $script:DispCountdown = [Math]::Max(5, [int]$script:AppSettings.DisplayRevertSec)
    $lbl.Text = "$What`nKeep these display settings? Going back in $(Format-Countdown $script:DispCountdown)."
    $t = New-Object System.Windows.Forms.Timer; $t.Interval = 1000
    $script:DispConfirm = @{ Form = $f; Label = $lbl; What = $What }
    $t.Add_Tick({
        $script:DispCountdown--
        $c = $script:DispConfirm
        if ($script:DispCountdown -le 0) { $c.Form.DialogResult = 'Cancel'; $c.Form.Close() }
        else { $c.Label.Text = "$($c.What)`nKeep these display settings? Going back in $(Format-Countdown $script:DispCountdown)." }
    })
    try { Set-ModernStyle $f } catch { }
    $t.Start()
    $res = $f.ShowDialog()
    $t.Stop(); $t.Dispose(); $f.Dispose()
    if ($res -ne 'OK' -and $Previous) {
        Stop-WindowRestore
        try { [void][RigSwitchDisplay.Displays]::Apply($Previous); Write-Log 'Display change reverted.' } catch { }
        return $false
    }
    return $true
}

# Runs one manual display change with the keep/revert safety net
function Invoke-DisplayChange([scriptblock]$Change, [string]$What) {
    if (-not $script:DisplayOk) { return }
    $prev = $null
    try { $prev = [RigSwitchDisplay.Displays]::Capture() } catch { }
    $r = & $Change
    if ($r -ne 0) {
        [void][System.Windows.Forms.MessageBox]::Show("$What`n`n$([RigSwitchDisplay.Displays]::LastError)", "$($script:AppName) - Displays")
        Fill-DisplayPage
        return
    }
    Start-Sleep -Milliseconds 800
    [void](Confirm-DisplayChange $prev $What)
    Write-Log "Display change: $What"
    Fill-DisplayPage
}

function Get-SelectedMonitor {
    $ui = $script:UI
    if (-not $ui -or $ui.DispList.SelectedItems.Count -eq 0) { return $null }
    return $ui.DispList.SelectedItems[0].Tag
}

function Fill-DisplayPage {
    $ui = $script:UI
    if (-not $ui -or -not $ui.DispList) { return }
    if (-not $script:DisplayOk) { $ui.DispNote.Text = "Display control couldn't be loaded: $($script:DisplayError)"; return }
    $keep = $null
    $sel = Get-SelectedMonitor
    if ($sel) { $keep = $sel.Key }
    $mons = @(Get-Monitors | Sort-Object @{ Expression = { -not $_.Active } }, X, Y, Name)
    $lv = $ui.DispList
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($m in $mons) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$m.Name)
            [void]$it.SubItems.Add([string]$m.Connection)
            [void]$it.SubItems.Add($(if ($m.Active) { 'On' } else { 'Off' }))
            [void]$it.SubItems.Add($(if ($m.Primary) { 'Primary' } else { '' }))
            [void]$it.SubItems.Add($(if ($m.Active) { "$($m.Width) x $($m.Height)" } else { '' }))
            [void]$it.SubItems.Add($(if ($m.Active) { "$($m.Hz) Hz" } else { '' }))
            [void]$it.SubItems.Add($(if ($m.Active) { "$($m.X), $($m.Y)" } else { '' }))
            [void]$it.SubItems.Add([string]$m.Gdi)
            $it.Tag = $m
            $it.UseItemStyleForSubItems = $false
            $it.SubItems[2].ForeColor = if ($m.Active) { $script:Theme.Ok } else { $script:Theme.Muted }
            if ($m.Primary) { $it.SubItems[3].ForeColor = $script:Theme.Accent2Text }
            [void]$lv.Items.Add($it)
            if ($keep -and $m.Key -eq $keep) { $it.Selected = $true }
        }
    } finally { $lv.EndUpdate() }
    $ui.DispOnCount = @($mons | Where-Object { $_.Active }).Count; $ui.DispTotal = $mons.Count
    Update-DisplayNote
    Update-DisplayButtons
    Fill-DisplayLayouts
}

function Update-DisplayNote {
    $ui = $script:UI
    if (-not $ui -or -not $ui.DispNote) { return }
    $ui.DispNote.Text = "$($ui.DispOnCount) of $($ui.DispTotal) connected monitor(s) on. Every change asks you to keep it and goes back by itself after $(Format-Countdown ([int]$script:AppSettings.DisplayRevertSec)) if you don't answer."
}

function Update-DisplayButtons {
    $ui = $script:UI
    $m = Get-SelectedMonitor
    $ui.BtnDispOn.Enabled = [bool]($m -and -not $m.Active)
    $ui.BtnDispOff.Enabled = [bool]($m -and $m.Active)
    $ui.BtnDispPrimary.Enabled = [bool]($m -and $m.Active -and -not $m.Primary)
    $ui.DispMode.Items.Clear()
    if ($m -and $m.Active -and $m.Gdi) {
        $modes = @()
        try { $modes = @([RigSwitchDisplay.Displays]::GetModes($m.Gdi)) } catch { }
        $parsed = @($modes | ForEach-Object { $p = $_ -split '[x@]'; [pscustomobject]@{ W = [int]$p[0]; H = [int]$p[1]; Hz = [int]$p[2]; Text = "$($p[0]) x $($p[1])  @ $($p[2]) Hz" } } | Sort-Object @{ Expression = { $_.W * $_.H }; Descending = $true }, @{ Expression = { $_.Hz }; Descending = $true })
        $ui.DispModes = $parsed
        foreach ($x in $parsed) { [void]$ui.DispMode.Items.Add($x.Text) }
        $cur = [Array]::FindIndex([object[]]$parsed, [Predicate[object]]{ param($x) $x.W -eq $m.Width -and $x.H -eq $m.Height -and $x.Hz -eq [int][Math]::Round($m.Hz) })
        if ($cur -ge 0) { $ui.DispMode.SelectedIndex = $cur }
    }
    Set-UiEnabled $ui.DispMode ([bool]($m -and $m.Active))
    $ui.BtnDispMode.Enabled = [bool]($m -and $m.Active)
}

function Fill-DisplayLayouts {
    $ui = $script:UI
    if (-not $ui -or -not $ui.DispLayouts) { return }
    $sig = Get-DisplaySignature
    $lv = $ui.DispLayouts
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($l in $script:DisplayLayouts) {
            $users = @($script:Profiles | Where-Object { $_.DisplayLayout -eq $l.Name } | ForEach-Object { $_.Name })
            if ($script:AppSettings.DefaultDisplayLayout -eq $l.Name) { $users = @('(default)') + $users }
            $it = New-Object System.Windows.Forms.ListViewItem([string]$l.Name)
            [void]$it.SubItems.Add($(if ($l.Signature -eq $sig) { 'current' } else { '' }))
            [void]$it.SubItems.Add((Get-LayoutWindowsText $l))
            [void]$it.SubItems.Add(($users -join ', '))
            [void]$it.SubItems.Add([string]$l.Summary)
            $it.Tag = $l
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }
    $ui.DispDefault.Items.Clear()
    [void]$ui.DispDefault.Items.Add("Don't change")
    foreach ($l in $script:DisplayLayouts) { [void]$ui.DispDefault.Items.Add([string]$l.Name) }
    $i = $ui.DispDefault.Items.IndexOf([string]$script:AppSettings.DefaultDisplayLayout)
    $ui.DispSuppress = $true
    $ui.DispDefault.SelectedIndex = [Math]::Max(0, $i)
    $ui.DispSuppress = $false
}

function Get-LayoutWindowsText($Layout) {
    $n = @($Layout.Windows | Where-Object { $_ -and $_.Include }).Count
    if (-not $n) { return 'none' }
    if (-not $Layout.RestoreWindows) { return "$n (off)" }
    return "$n$(if ($Layout.OpenMissing) { ' + open apps' })"
}

function Get-LayoutInfoText($Layout) {
    $n = @($Layout.Windows | Where-Object { $_ -and $_.Include }).Count
    $t = "Monitors: $($Layout.Summary)"
    if ($n -and $Layout.RestoreWindows) { $t += "`nWindows: $n put back$(if ($Layout.OpenMissing) { ', opening apps that aren''t running' })" }
    return $t
}

# Windows saved with a layout: review, untick, capture again, try it
function Show-LayoutWindowsDialog($Layout) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = "$($script:AppName) - Windows for '$($Layout.Name)'"
    $f.StartPosition = 'CenterParent'; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $f.ClientSize = UiSz 880 520; $f.MinimumSize = UiSz 680 400
    try { $f.Icon = $script:WindowIcon } catch { }
    $note = New-UiLabel 'Ticked windows go back to these spots when the layout is applied (by a profile, the tray or the Apply button). Windows that aren''t open are skipped, unless RigSwitch opens their app.' 12 10 856 36 'Top,Left,Right'
    $note.ForeColor = $script:Theme.Muted
    $lv = New-UiListView 12 50 856 340 @('App', 150, 'Window', 330, 'Monitor', 170, 'Placement', 180) $true
    $cbMove = New-Object System.Windows.Forms.CheckBox
    $cbMove.Text = 'Move these windows back when this layout is applied'; $cbMove.Location = UiPt 12 400; $cbMove.Size = UiSz 520 22; $cbMove.Anchor = 'Bottom,Left'
    $cbOpen = New-Object System.Windows.Forms.CheckBox
    $cbOpen.Text = 'Also open ticked apps that aren''t running, then place them'; $cbOpen.Location = UiPt 12 424; $cbOpen.Size = UiSz 520 22; $cbOpen.Anchor = 'Bottom,Left'
    $cbMove.Checked = [bool]$Layout.RestoreWindows; $cbOpen.Checked = [bool]$Layout.OpenMissing
    $current = ((Get-DisplaySignature) -eq $Layout.Signature)
    $btnCap = New-UiButton 'Capture open windows again' 12 470 210 30 'Bottom,Left'
    $btnTest = New-UiButton 'Move windows now' 228 470 150 30 'Bottom,Left'
    $hint = New-UiLabel $(if ($current) { '' } else { 'Switch to this layout to capture or test windows.' }) 386 466 290 40 'Bottom,Left'
    $hint.ForeColor = $script:Theme.Muted; $hint.AutoEllipsis = $true
    $btnCap.Enabled = $current; $btnTest.Enabled = $current
    $ok = New-UiButton 'Save' 682 470 90 30 'Bottom,Right' $true; $ok.DialogResult = 'OK'
    $cancel = New-UiButton 'Cancel' 778 470 90 30 'Bottom,Right'; $cancel.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($note, $lv, $cbMove, $cbOpen, $btnCap, $btnTest, $hint, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $script:WinDlg = @{ List = $lv; Open = $cbOpen; Hint = $hint; Layout = $Layout; Items = @($Layout.Windows | Where-Object { $_ } | ForEach-Object { $_.PSObject.Copy() }) }
    Fill-LayoutWindowList
    $btnCap.Add_Click({
        $d = $script:WinDlg
        Sync-LayoutWindowChecks
        $new = @(Get-LayoutWindows)
        Copy-WindowChoices $d.Items $new
        $d.Items = $new
        Fill-LayoutWindowList
    })
    $btnTest.Add_Click({
        $d = $script:WinDlg
        Sync-LayoutWindowChecks
        $tmp = [pscustomobject]@{ Name = $d.Layout.Name; Windows = $d.Items; RestoreWindows = $true; OpenMissing = $d.Open.Checked }
        Start-WindowRestore $tmp
    })
    try { Set-ModernStyle $f } catch { }
    $res = $f.ShowDialog($script:UI.Form)
    if ($res -eq 'OK') {
        Sync-LayoutWindowChecks
        $Layout | Add-Member -NotePropertyName Windows -NotePropertyValue @($script:WinDlg.Items) -Force
        $Layout | Add-Member -NotePropertyName RestoreWindows -NotePropertyValue $cbMove.Checked -Force
        $Layout | Add-Member -NotePropertyName OpenMissing -NotePropertyValue $cbOpen.Checked -Force
        Save-Config
        Write-Log "Layout '$($Layout.Name)': $(Get-LayoutWindowsText $Layout) window(s) set to go back."
    }
    $f.Dispose()
    $script:WinDlg = $null
    return ($res -eq 'OK')
}

function Sync-LayoutWindowChecks {
    foreach ($it in $script:WinDlg.List.Items) { $it.Tag.Include = $it.Checked }
}

function Fill-LayoutWindowList {
    $d = $script:WinDlg
    $lv = $d.List
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($e in $d.Items) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$e.App)
            [void]$it.SubItems.Add([string]$e.Title)
            [void]$it.SubItems.Add([string]$e.MonitorName)
            [void]$it.SubItems.Add($(if ($e.State -eq 'Normal') { "$($e.W) x $($e.H) at $($e.RelX), $($e.RelY)" } else { [string]$e.State }))
            $it.Checked = [bool]$e.Include
            $it.Tag = $e
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }
}

function Get-SelectedDisplayLayout {
    $ui = $script:UI
    if ($ui.DispLayouts.SelectedItems.Count -eq 0) { return $null }
    return $ui.DispLayouts.SelectedItems[0].Tag
}

# Profile editor: layout choice list
function Fill-ProfileDisplay($p) {
    $ui = $script:UI
    if (-not $ui.PDispLayout) { return }
    $ui.PDispLayout.Items.Clear()
    [void]$ui.PDispLayout.Items.Add('Use the default layout (Displays page)')
    [void]$ui.PDispLayout.Items.Add("Don't change displays")
    foreach ($l in $script:DisplayLayouts) { [void]$ui.PDispLayout.Items.Add([string]$l.Name) }
    $v = if ($p) { [string]$p.DisplayLayout } else { '' }
    $ui.PDispLayout.SelectedIndex = if (-not $v) { 0 } elseif ($v -eq '(keep)') { 1 } else { [Math]::Max(0, $ui.PDispLayout.Items.IndexOf($v)) }
    $l = if ($v -and $v -ne '(keep)') { Find-DisplayLayout $v } else { $null }
    $ui.PDispInfo.Text = if ($l) { Get-LayoutInfoText $l } elseif (-not $script:DisplayLayouts.Count) { 'No layouts saved yet. Arrange your monitors, then save the layout on the Displays page.' } else { '' }
}

# ---------- XInput and Steam Input awareness ----------
# Xbox-style pads are read by most games through XInput, not DirectInput: check XInput before calling one "not seen"
function Get-XInputSlots {
    if (-not $script:DarkUiOk) { return $null }
    try { return @([RigSwitchUi.XInputProbe]::ConnectedSlots()) } catch { return $null }
}

# Controllers that games normally reach through XInput (Microsoft's Xbox driver, or an Xbox pad over Bluetooth)
function Test-IsXInputController($Dev) {
    if (-not $Dev) { return $false }
    if ([string]$Dev.Connection -like '*XInput*') { return $true }
    return ([string]$Dev.VidPid -like 'VID_045E&*' -and $Dev.IsGameController)
}

# Steam's virtual controller (present while Steam Input is feeding a game)
$script:SteamVirtualVidPid = 'VID_28DE&PID_11FF'

# Steam Input state: running, virtual pad present, and which controller families have Steam Input turned on.
# None of this proves Steam is using a particular pad right now; the virtual pad is the strongest sign.
$script:SteamInfoCache = $null
$script:SteamInfoAt = [DateTime]::MinValue
function Get-SteamInputInfo([switch]$Fresh) {
    if (-not $Fresh -and $script:SteamInfoCache -and ([DateTime]::UtcNow - $script:SteamInfoAt).TotalSeconds -lt 10) { return $script:SteamInfoCache }
    $info = [ordered]@{ Running = $false; VirtualPad = $false; Xbox = $null; PlayStation = $null; Switch = $null; Generic = $null; ConfigFound = $false }
    $info.Running = [bool](Get-Process -Name steam -ErrorAction SilentlyContinue)
    try {
        $info.VirtualPad = [bool](@(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { (ConvertTo-VidPid $_.InstanceId) -eq $script:SteamVirtualVidPid }).Count)
    } catch { }
    try {
        $steamPath = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction Stop).SteamPath
        $cfg = Join-Path ($steamPath -replace '/', '\') 'config\config.vdf'
        if (Test-Path -LiteralPath $cfg) {
            $text = [System.IO.File]::ReadAllText($cfg)
            $info.ConfigFound = $true
            foreach ($pair in @(@('Xbox', 'SteamController_XBoxSupport'), @('PlayStation', 'SteamController_PSSupport'), @('Switch', 'SteamController_SwitchSupport'), @('Generic', 'SteamController_GenericGamepadSupport'))) {
                if ($text -match ('"' + $pair[1] + '"\s+"(\d+)"')) { $info[$pair[0]] = [int]$Matches[1] }
            }
        }
    } catch { }
    $script:SteamInfoCache = [pscustomobject]$info
    $script:SteamInfoAt = [DateTime]::UtcNow
    return $script:SteamInfoCache
}

function Get-SteamInputText {
    $s = Get-SteamInputInfo
    if (-not $s.Running) { return 'Steam Input: Steam is not running.' }
    $on = @()
    foreach ($k in @('Xbox', 'PlayStation', 'Switch', 'Generic')) { if ($s.$k -gt 0) { $on += $(if ($k -eq 'Generic') { 'generic pads' } else { $k }) } }
    $fam = if ($on.Count) { "turned on for $($on -join ', ')" } elseif ($s.ConfigFound) { 'not turned on for any controller type' } else { 'settings not found' }
    $live = if ($s.VirtualPad) { 'virtual pad ACTIVE (Steam is feeding a game, which sees the virtual pad instead of the real one)' } else { 'no virtual pad right now' }
    return "Steam Input: $live; $fam."
}

function Update-SteamInputNote {
    $ui = $script:UI
    if (-not $ui -or -not $ui.JoyHint) { return }
    $ui.JoyHint.Text = "$($ui.JoyHintBase)   $(Get-SteamInputText)"
}

function Get-JoyIdRows {
    $roots = @(Get-JoyTableRoots)
    $table = Read-JoyTable $roots[0]
    $games = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })
    $rows = [System.Collections.Generic.List[object]]::new()
    $diSees = Get-DirectInputVidPids
    $xSlots = Get-XInputSlots
    # Bluetooth pairings of a controller that is plugged in by USB right now: idle, not a problem
    # (matched by model: the same pad has a different PID over USB and Bluetooth, e.g. Elite Series 2 0B00 / 0B22)
    $modelOf = { param($g) $k = Get-KnownControllerName ([string]$g.VidPid); if ($k) { $k } else { [string]$g.ActualProductName } }
    $usbModels = @{}
    foreach ($g in @($games | Where-Object { $_.Status -eq 'Enabled' -and [string]$_.Connection -like 'USB*' })) { $usbModels[(& $modelOf $g)] = $true }
    $isIdleBt = { param($g) ([string]$g.Connection -like 'Bluetooth*') -and $usbModels.ContainsKey((& $modelOf $g)) }
    $slotsByVp = @{}

    for ($slot = 1; $slot -le 16; $slot++) {
        $e = $table[$slot]
        $oem = if ($e) { [string]$e.OEMName } else { '' }
        $vid = 0; $pv = 0; $axes = 0; $btns = 0
        $sc = $script:SlotCache[$slot]
        $r = if ($sc) { $axes = $sc.Axes; $btns = $sc.Buttons; $sc.Result } else { -1 }
        $found = @($games | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $oem })
        $enabled = @($found | Where-Object { $_.Status -eq 'Enabled' })
        if (-not $oem) {
            $status = if ($r -eq 0) { 'In use (not in table)' } else { 'Empty' }
            $kind = if ($r -eq 0) { 'Other' } else { 'Empty' }
        } elseif ($r -eq 0 -and $found.Count -gt 0 -and $enabled.Count -eq 0) {
            # The controller is disabled, yet Windows still finds something at this ID: another interface of the same device
            $other = @(Get-OtherActiveInterfaces $oem @($found | ForEach-Object { [string]$_.InstanceId }))
            $what = if ($other.Count) { (@($other | ForEach-Object { $_.FriendlyName }) | Select-Object -Unique) -join ', ' } else { 'another part of the device' }
            $status = "Disabled - but Windows still sees $what"; $kind = 'Partial'
        } elseif ($r -eq 0) {
            $status = 'OK'; $kind = 'OK'
        } elseif ($enabled.Count -gt 0) {
            if ($null -ne $diSees -and @($diSees | Where-Object { $_ -eq $oem }).Count -gt 0) {
                # Games (DirectInput) see it; only the old winmm joystick API can't open this slot
                $status = 'OK - games see it (old joystick API can''t use this ID)'; $kind = 'OK'
            } else {
                $status = "BROKEN - connected, but Windows can't use this ID"; $kind = 'Broken'
            }
        } elseif ($found.Count -gt 0) {
            $status = 'Reserved - controller disabled by a profile'; $kind = 'Reserved'
        } else {
            $status = 'Stale - controller not connected'; $kind = 'Stale'
        }
        $name = ''
        if ($found.Count -gt 0) { $name = [string]$found[0].ActualProductName }
        if (-not $name -and $oem) { $name = Get-OemDisplayName $oem }
        if (-not $name -and $oem) { $name = '(unknown device)' }
        $sees = if ($r -eq 0) { "$axes axes, $btns buttons" } elseif ($r -eq 167) { 'unplugged' } elseif ($r -eq 165) { 'nothing usable' } elseif ($r -lt 0) { '(not checked)' } else { "error $r" }
        $users = (@($found | ForEach-Object { Get-DeviceUsers ([string]$_.InstanceId) } | Where-Object { $_ }) | Select-Object -Unique) -join ', '
        if ($oem) {
            if (-not $slotsByVp.ContainsKey($oem)) { $slotsByVp[$oem] = [System.Collections.Generic.List[int]]::new() }
            $slotsByVp[$oem].Add($slot)
        }
        $rows.Add([pscustomobject]@{ Slot = $slot; VidPid = $oem; Kind = $kind; Status = $status; Name = $name; Sees = $sees; Users = $users; Devices = $found })
    }

    # Duplicates: more slots for a VID&PID than controllers of that type that are present
    foreach ($vp in $slotsByVp.Keys) {
        $present = @($games | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $vp }).Count
        $slots = @($slotsByVp[$vp])
        if ($slots.Count -le [Math]::Max(1, $present)) { continue }
        $keep = [Math]::Max(1, $present)
        # keep the working ones first, then the lowest numbers
        $ordered = @($slots | Sort-Object @{ Expression = { if ($rows[$_ - 1].Kind -eq 'OK') { 0 } else { 1 } } }, @{ Expression = { $_ } })
        foreach ($s in @($ordered | Select-Object -Skip $keep)) {
            $row = $rows[$s - 1]
            if ($row.Kind -ne 'OK') { $row.Kind = 'Duplicate'; $row.Status = 'Duplicate - extra ID for the same controller type' }
        }
    }

    # Enabled controllers that have no ID at all
    $clashes = @(Get-JoyIdClashes $diSees)
    $counted = @{}
    foreach ($g in @($games | Where-Object { $_.Status -eq 'Enabled' })) {
        $vp = ([string]$g.VidPid).ToUpperInvariant()
        if (-not $vp) { continue }
        $counted[$vp] = 1 + [int]$counted[$vp]
        $have = if ($slotsByVp.ContainsKey($vp)) { $slotsByVp[$vp].Count } else { 0 }
        if ($counted[$vp] -gt $have) {
            if ($null -ne $diSees -and @($diSees | Where-Object { $_ -eq $vp }).Count -gt 0) {
                $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'NoIdOk'; Status = 'No ID yet - games can see it'; Name = [string]$g.ActualProductName; Sees = 'DirectInput: yes'; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
            } elseif ($vp -eq $script:SteamVirtualVidPid) {
                $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Virtual'; Status = 'Steam Input virtual pad (made by Steam while it feeds a game)'; Name = 'Steam Virtual Gamepad'; Sees = ''; Users = ''; Devices = @($g) })
            } elseif (& $isIdleBt $g) {
                $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Idle'; Status = 'Bluetooth pairing - idle while connected by USB'; Name = [string]$g.ActualProductName; Sees = 'in use over USB'; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
            } elseif ((Test-IsXInputController $g) -and $null -ne $xSlots -and $xSlots.Count -gt 0) {
                $slotTxt = if ($xSlots.Count -eq 1) { "slot $($xSlots[0])" } else { "slots $($xSlots -join ', ')" }
                $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'XInputOk'; Status = "OK - games see it through XInput ($slotTxt)"; Name = [string]$g.ActualProductName; Sees = "XInput: yes ($slotTxt)"; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
            } elseif ((Test-IsXInputController $g) -and $null -ne $xSlots) {
                $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Missing'; Status = 'NOT SEEN BY GAMES (no XInput controller connected) - click Diagnose'; Name = [string]$g.ActualProductName; Sees = 'XInput: NO'; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
            } else {
                $diText = if ($null -eq $diSees) { '' } else { 'DirectInput: NO' }
                $cl = @($clashes | Where-Object { $_.Device.InstanceId -eq $g.InstanceId } | Select-Object -First 1)
                if ($cl.Count) {
                    $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Clash'; Status = "ID CLASH - shares saved ID $($cl[0].Id + 1) with $($cl[0].With) - click Fix problems"; Name = [string]$g.ActualProductName; Sees = $diText; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
                } else {
                    $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Missing'; Status = 'NOT SEEN BY GAMES - click Diagnose'; Name = [string]$g.ActualProductName; Sees = $diText; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
                }
            }
        }
    }
    # Disabled controllers with no slot: listed too, so every connected game controller appears
    $listed = @{}
    foreach ($row in $rows) { foreach ($d in @($row.Devices)) { if ($d) { $listed[[string]$d.InstanceId] = $true } } }
    foreach ($g in @($games | Where-Object { $_.Status -ne 'Enabled' -and -not $listed.ContainsKey([string]$_.InstanceId) } | Sort-Object ActualProductName)) {
        $sv = Get-DeviceJoyId ([string]$g.InstanceId)
        $svText = if ($null -ne $sv) { "saved ID $($sv + 1)" } else { 'no saved ID yet' }
        $rows.Add([pscustomobject]@{ Slot = 0; VidPid = ([string]$g.VidPid).ToUpperInvariant(); Kind = 'Reserved'; Status = "Reserved - disabled by a profile, not in the ID table ($svText)"; Name = [string]$g.ActualProductName; Sees = ''; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
    }
    return $rows
}

# Turns the given (enabled) controllers off and back on one at a time, so Windows re-registers them
function Invoke-ControllerReconnect([object[]]$Devices, [int]$DelayMs = 1500, [string]$Why = 'Reconnecting controllers') {
    $list = @($Devices | Where-Object { $_ -and $_.InstanceId })
    if ($list.Count -eq 0) { return }
    Set-Busy "$Why..."
    try {
        foreach ($d in $list) {
            Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }
        Start-Sleep -Milliseconds 500
        $n = 0
        foreach ($d in $list) {
            $n++
            if ($script:UI) { $script:UI.StatusText.Text = "$Why ($n of $($list.Count)): $($d.ActualProductName)" }
            Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log "Joystick IDs: reconnected $($d.ActualProductName) ($($d.InstanceId))." 'Debug'
            $until = [DateTime]::UtcNow.AddMilliseconds($DelayMs)
            while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        }
        [void](Invoke-DiHelper 'notify')
        [void](Get-DirectInputVidPids -Fresh)
    } finally { Clear-Busy "$Why finished." }
}

# Runs a change with the poller held off (so it can't switch profiles mid-way)
function Invoke-WithPollerHeld([scriptblock]$Work) {
    $was = $script:InPoll
    $script:InPoll = $true
    try { & $Work } finally { $script:InPoll = $was }
}

# ---------- Joystick ID repair actions ----------
function Get-PresentGameControllers([switch]$EnabledOnly) {
    $g = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })
    if ($EnabledOnly) { $g = @($g | Where-Object { $_.Status -eq 'Enabled' }) }
    return $g
}

function Confirm-Action([string]$Title, [string]$Text) {
    $ans = [System.Windows.Forms.MessageBox]::Show($Text, "$($script:AppName) - $Title",
        [System.Windows.Forms.MessageBoxButtons]::OKCancel, [System.Windows.Forms.MessageBoxIcon]::Warning)
    return ($ans -eq [System.Windows.Forms.DialogResult]::OK)
}

# Puts the active profile's device / app state back after a repair touched controllers
function Restore-ProfileDeviceState {
    Apply-ProfileState -TargetProfileName $script:ActiveProfileName -ForceReapply $true
}

# Move a slot's entry to another ID (or swap the two)
function Move-JoySlot([int]$From, [int]$To) {
    if ($From -eq $To -or $From -lt 1 -or $To -lt 1 -or $From -gt 16 -or $To -gt 16) { return }
    $roots = @(Get-JoyTableRoots)
    $rows = @(Get-JoyIdRows)
    $a = $rows | Where-Object { $_.Slot -eq $From } | Select-Object -First 1
    $b = $rows | Where-Object { $_.Slot -eq $To } | Select-Object -First 1
    $what = if ($b -and $b.VidPid) { "Swap ID $From ($($a.Name)) with ID $To ($($b.Name))" } else { "Move $($a.Name) from ID $From to ID $To" }
    if (-not (Confirm-Action 'Joystick IDs' "$what?`n`nThe affected controllers reconnect briefly so Windows picks up the change. Games that saved bindings by ID may need those bindings checked.`n`nA backup is saved first.")) { return }
    [void](Backup-JoyRegistry "move$From-$To")
    Invoke-WithPollerHeld {
        foreach ($root in $roots) {
            $t = Read-JoyTable $root
            $ea = $t[$From]; $eb = $t[$To]
            Clear-JoySlot $root $From
            Clear-JoySlot $root $To
            if ($ea) { Write-JoySlot $root $To $ea }
            if ($eb) { Write-JoySlot $root $From $eb }
        }
        $moveIds = @()
        if ($a) { foreach ($d in @($a.Devices)) { $moveIds += [string]$d.InstanceId } }
        if ($b) { foreach ($d in @($b.Devices)) { $moveIds += [string]$d.InstanceId } }
        Backup-DeviceJoyIds "move$From-$To" $moveIds
        if ($a) { foreach ($d in @($a.Devices)) { try { Set-DeviceJoyId ([string]$d.InstanceId) ($To - 1) } catch { } } }
        if ($b) { foreach ($d in @($b.Devices)) { try { Set-DeviceJoyId ([string]$d.InstanceId) ($From - 1) } catch { } } }
        Write-Log "Joystick IDs: $what."
        $devs = @()
        foreach ($row in @($a, $b)) { if ($row) { $devs += @($row.Devices | Where-Object { $_.Status -eq 'Enabled' }) } }
        Invoke-ControllerReconnect $devs 1000 'Applying the new IDs'
    }
}

# Gives one connected controller a specific joystick ID (1-16). Whoever holds that ID gets the controller's old ID
# (or the first free one). Updates DirectInput's saved IDs and the ID table, then reconnects both.
function Move-ControllerToId($Row, [int]$To) {
    $dev = @($Row.Devices | Sort-Object @{ Expression = { if ($_.Status -eq 'Enabled') { 0 } else { 1 } } } | Select-Object -First 1)
    if ($dev.Count -eq 0) { return }
    $dev = $dev[0]
    $saved = @(Get-SavedJoyIds)
    $fromId = Get-DeviceJoyId ([string]$dev.InstanceId)
    if ($null -eq (Get-DeviceCalibEntry ([string]$dev.InstanceId))) {
        [void][System.Windows.Forms.MessageBox]::Show("Windows hasn't created a saved ID for $($dev.ActualProductName) yet, so it can't be moved. Open Game Controllers once with it connected, then try again.", $script:AppName)
        return
    }
    $occ = @($saved | Where-Object { $null -ne $_.Id -and [int]$_.Id -eq ($To - 1) -and $_.Device.InstanceId -ne $dev.InstanceId } | Select-Object -First 1)
    $occNew = $null
    if ($occ.Count) {
        if ($null -ne $fromId -and [int]$fromId -ne ($To - 1)) { $occNew = [int]$fromId }
        else {
            $used = @($saved | Where-Object { $null -ne $_.Id -and $_.Device.InstanceId -ne $dev.InstanceId -and $_.Device.InstanceId -ne $occ[0].Device.InstanceId } | ForEach-Object { [int]$_.Id }) + @($To - 1)
            $occNew = Get-FreeJoyId $used
        }
    }
    $what = "Give $($dev.ActualProductName) joystick ID $To"
    if ($occ.Count) { $what += "; $($occ[0].Device.ActualProductName) moves from ID $To to ID $($occNew + 1)" }
    if (-not (Confirm-Action 'Joystick IDs' "$what?`n`nBoth controllers reconnect briefly. Games that bind by joystick number may need bindings checked. A backup is saved first.")) { return }
    $vps = @(@($dev.VidPid) + @($occ | ForEach-Object { $_.Device.VidPid }) | Where-Object { $_ } | ForEach-Object { ([string]$_).ToUpperInvariant() } | Select-Object -Unique)
    [void](Backup-JoyRegistry "setid$To" $vps)
    Invoke-WithPollerHeld {
        $devs = @($dev) + @($occ | ForEach-Object { $_.Device })
        $on = @($devs | Where-Object { $_.Status -eq 'Enabled' })
        foreach ($d in $on) { Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue }
        Set-DeviceJoyId ([string]$dev.InstanceId) ($To - 1)
        if ($occ.Count -and $null -ne $occNew) { Set-DeviceJoyId ([string]$occ[0].Device.InstanceId) $occNew }
        Write-Log "Joystick IDs: $what."
        # Line the table up with the new saved IDs (as if every listed controller were enabled)
        $align = @(Get-JoyTableAlignment $null)
        $table = Read-JoyTable (@(Get-JoyTableRoots)[0])
        $extra = @()
        foreach ($d in $devs) {
            if (@($align | Where-Object { $_.Device.InstanceId -eq $d.InstanceId }).Count) { continue }
            $sv = Get-DeviceJoyId ([string]$d.InstanceId)
            $vp = ([string]$d.VidPid).ToUpperInvariant()
            $extra += [pscustomobject]@{ Device = $d; VidPid = $vp; Saved = $sv; Slot = $(if ($null -ne $sv) { [int]$sv + 1 } else { 0 }); SlotOwner = ''; HomeSlots = @($table.Keys | Where-Object { $table[$_].OEMName -eq $vp }); Visible = $false; Aligned = $false }
        }
        Sync-JoyTableToSavedIds (@($align) + @($extra))
        [void](Invoke-DiHelper 'notify')
        Start-Sleep -Milliseconds 500
        foreach ($d in ($on | Sort-Object @{ Expression = { if ($_.InstanceId -eq $dev.InstanceId) { 0 } else { 1 } } })) {
            Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            $until = [DateTime]::UtcNow.AddMilliseconds(2000)
            while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        }
    }
    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    foreach ($d in @(@($dev) + @($occ | ForEach-Object { $_.Device }))) {
        $now = Get-DeviceJoyId ([string]$d.InstanceId)
        $seen = ($null -ne $di -and @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0)
        $lines += "$($d.ActualProductName): saved ID $(if ($null -ne $now) { $now + 1 } else { 'none' }), $(if ($seen) { 'games see it' } else { 'games do NOT see it' })"
    }
    [void][System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), "$($script:AppName) - ID changed")
}

function Clear-JoySlotFromUi([int]$Slot) {
    $row = @(Get-JoyIdRows) | Where-Object { $_.Slot -eq $Slot } | Select-Object -First 1
    if (-not $row -or -not $row.VidPid) { return }
    if (-not (Confirm-Action 'Joystick IDs' "Clear ID $Slot ($($row.Name))?`n`nIf that controller is connected, it is reconnected and Windows gives it a fresh ID.`n`nA backup is saved first.")) { return }
    [void](Backup-JoyRegistry "clear$Slot")
    Invoke-WithPollerHeld {
        foreach ($root in @(Get-JoyTableRoots)) { Clear-JoySlot $root $Slot }
        Write-Log "Joystick IDs: cleared ID $Slot ($($row.Name))."
        Invoke-ControllerReconnect @($row.Devices | Where-Object { $_.Status -eq 'Enabled' }) 1500 'Re-registering the controller'
    }
}

# ---------- Programs that hold or hide controllers (closed during repairs, profile apps relaunched after) ----------
# Process names (regex, case-insensitive) of tools that commonly open controllers exclusively or remap them
$script:ControllerGrabberPattern = '^(JoyToKey.*|VPC.*|Virpil.*|.*Joystick.?Gremlin.*|vJoyConf.*|vJoyList|x360ce.*|DS4Windows|UCR|FreePIE.*|HidHideClient|TARGETGUI|TARGET Script Editor|ThrustmasterTARGET.*|SimHub.*|AntiMicroX|JoystickCurves|Opentrack)$'

function Get-ActiveProfileObject {
    if (-not $script:ActiveProfileName) { return $null }
    return ($script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1)
}

# Running programs that may hold controllers: known tools plus the active profile's companion apps
function Get-ControllerGrabberProcesses {
    $names = @{}
    $prof = Get-ActiveProfileObject
    if ($prof) {
        foreach ($exe in @($prof.SecondaryExes | Where-Object { $_ })) { $names[[System.IO.Path]::GetFileNameWithoutExtension($exe).ToLowerInvariant()] = $true }
    }
    $self = $PID
    $list = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Id -ne $self -and ($_.ProcessName -match $script:ControllerGrabberPattern -or $names.ContainsKey($_.ProcessName.ToLowerInvariant()))
    })
    $out = @()
    foreach ($g in @($list | Group-Object ProcessName)) {
        $p = $g.Group[0]
        $path = ''
        try { $path = [string]$p.Path } catch { }
        $isProfileApp = $names.ContainsKey($p.ProcessName.ToLowerInvariant())
        $title = $p.ProcessName
        try { if ($p.MainModule.FileVersionInfo.FileDescription) { $title = "$($p.MainModule.FileVersionInfo.FileDescription) ($($p.ProcessName))" } } catch { }
        $out += [pscustomobject]@{ Name = $p.ProcessName; Title = $title; Path = $path; ProfileApp = $isProfileApp; Ids = @($g.Group | ForEach-Object { $_.Id }) }
    }
    return $out
}

# Closes them politely (window close), then forcefully after a short wait
function Close-ControllerGrabbers([object[]]$Apps) {
    foreach ($a in @($Apps)) {
        foreach ($procId in $a.Ids) {
            try { $p = Get-Process -Id $procId -ErrorAction Stop; if ($p.MainWindowHandle -ne [IntPtr]::Zero) { [void]$p.CloseMainWindow() } } catch { }
        }
    }
    $until = [DateTime]::UtcNow.AddSeconds(3)
    while ([DateTime]::UtcNow -lt $until) {
        $left = @($Apps | ForEach-Object { $_.Ids } | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($left.Count -eq 0) { break }
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100
    }
    foreach ($a in @($Apps)) {
        foreach ($procId in $a.Ids) { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue }
        Write-Log "Joystick IDs: closed '$($a.Name)' before the repair."
    }
    $script:ProcSnap = $null
    Start-Sleep -Milliseconds 500
}

# Relaunches the active profile's companion apps (only those that were closed and aren't running again)
function Restore-ControllerGrabbers([object[]]$Apps) {
    $prof = Get-ActiveProfileObject
    $reopened = @()
    if ($prof) {
        $closedProfileApps = @($Apps | Where-Object { $_.ProfileApp })
        if ($closedProfileApps.Count) {
            Start-SecondaryAppsForProfile $prof
            $reopened = @($closedProfileApps | ForEach-Object { $_.Name })
        }
    }
    return $reopened
}

# Automatic repair: clear broken / stale / duplicate IDs, then reconnect controllers that need an ID
function Invoke-JoyIdFix {
    $rows = @(Get-JoyIdRows)
    $clear = @($rows | Where-Object { $_.Slot -gt 0 -and $_.Kind -in @('Broken', 'Stale', 'Duplicate') })
    $missing = @($rows | Where-Object { $_.Kind -in @('Missing', 'Clash') })
    $clashes = @(Get-JoyIdClashes (Get-DirectInputVidPids -Fresh))
    $missingVps = @($missing | ForEach-Object { $_.VidPid })
    $guidFixes = @()
    foreach ($g in @(Get-DiGuidClashes)) {
        foreach ($rc in @($g.Records | Where-Object { $missingVps -contains $_.VidPid })) { $guidFixes += [pscustomobject]@{ VidPid = $rc.VidPid; Guid = $g.Guid } }
    }
    $guidFixes = @($guidFixes | Sort-Object VidPid, Guid -Unique)
    $alignment = @(Get-JoyTableAlignment (Get-DirectInputVidPids))
    $needSync = (@($alignment | Where-Object { -not $_.Aligned -and $_.Slot -ge 1 }).Count -gt 0)
    $ifaceFix = @()
    foreach ($r in $missing) { foreach ($d in @($r.Devices | Where-Object { $_.Status -eq 'Enabled' })) { if (Test-WrongDiInterface ([string]$d.InstanceId)) { $ifaceFix += $d } } }
    $apps = @(Get-ControllerGrabberProcesses)
    if ($clear.Count -eq 0 -and $missing.Count -eq 0 -and $clashes.Count -eq 0 -and -not $needSync) {
        $msg = 'No problems found.'
        if (@($rows | Where-Object { $_.Kind -eq 'Reserved' }).Count -gt 0) {
            $msg += "`n`nSome IDs belong to controllers that a profile has disabled, so they can't be checked right now. Activate the profile that uses them, then check again."
        }
        [void][System.Windows.Forms.MessageBox]::Show($msg, "$($script:AppName) - Joystick IDs")
        return
    }
    $plan = @()
    foreach ($a in $apps) { $plan += "Close $($a.Title)$(if ($a.ProfileApp) { ' (reopened afterwards)' })" }
    foreach ($r in $clear) { $plan += "Clear ID $($r.Slot): $($r.Name) - $($r.Kind.ToLower())" }
    if ($needSync) {
        foreach ($al in @($alignment | Where-Object { -not $_.Aligned -and $_.Slot -ge 1 })) { $plan += "Put $($al.Device.ActualProductName) in ID table slot $($al.Slot) to match its saved ID (now: $(if ($al.SlotOwner) { $al.SlotOwner } else { 'empty' }))" }
    }
    foreach ($d in $ifaceFix) { $plan += "Re-register $($d.ActualProductName)'s joystick: its other interface is switched off briefly so Windows registers the joystick, then back on" }
    foreach ($gf in $guidFixes) { $plan += "Remove the GUID $($gf.Guid) that $($gf.VidPid) shares with another controller (Windows creates a new one)" }
    # Free saved IDs: not used by any other connected controller (enabled or disabled) or by another model's table slot
    $newIds = @{}
    if ($clashes.Count) {
        $clashIds = @($clashes | ForEach-Object { [string]$_.Device.InstanceId })
        $used = @(Get-SavedJoyIds | Where-Object { $null -ne $_.Id -and $clashIds -notcontains [string]$_.Device.InstanceId } | ForEach-Object { [int]$_.Id })
        $clashVps = @($clashes | ForEach-Object { ([string]$_.Device.VidPid).ToUpperInvariant() })
        $tbl = Read-JoyTable (@(Get-JoyTableRoots)[0])
        foreach ($slot in @($tbl.Keys)) { if ($clashVps -notcontains $tbl[$slot].OEMName -and @($clear | Where-Object { $_.Slot -eq $slot }).Count -eq 0) { $used += ($slot - 1) } }
        foreach ($c in $clashes) {
            $free = Get-FreeJoyId $used
            if ($null -eq $free) { continue }
            $used += $free
            $newIds[[string]$c.Device.InstanceId] = $free
            $plan += "Give $($c.Device.ActualProductName) joystick ID $($free + 1) (it shares ID $($c.Id + 1) with $($c.With))"
        }
    }
    $reconnect = @()
    foreach ($r in @($clear | Where-Object { $_.Kind -eq 'Broken' }) + $missing) { $reconnect += @($r.Devices | Where-Object { $_.Status -eq 'Enabled' }) }
    $reconnect += @($alignment | Where-Object { -not $_.Visible } | ForEach-Object { $_.Device })
    $reconnect = @($reconnect | Sort-Object InstanceId -Unique)
    foreach ($d in $reconnect) { $plan += "Reconnect $($d.ActualProductName) so Windows registers it again" }
    $plan += 'Check again whether games can see every controller'
    if (-not (Confirm-Action 'Fix joystick IDs' "These steps will run:`n`n- $($plan -join "`n- ")`n`nClose any game first. Working IDs are left alone. A backup is saved first.")) { return }
    [void](Backup-JoyRegistry 'fix' @(@($clear | ForEach-Object { $_.VidPid }) + @($guidFixes | ForEach-Object { $_.VidPid }) | Select-Object -Unique))
    if ($newIds.Count) { Backup-DeviceJoyIds 'fix' @($newIds.Keys) }
    $state = @{ Reopened = @() }
    Invoke-WithPollerHeld {
        try {
            if ($apps.Count) {
                Set-Busy "Closing $($apps.Count) program(s) that can hold controllers..."
                try { Close-ControllerGrabbers $apps } finally { Clear-Busy }
            }
            foreach ($root in @(Get-JoyTableRoots)) { foreach ($r in $clear) { Clear-JoySlot $root $r.Slot } }
            foreach ($gf in $guidFixes) { try { [void](Remove-DiGuidRecords $gf.VidPid $gf.Guid) } catch { Write-Log "Joystick IDs: couldn't remove GUID records: $($_.Exception.Message)" } }
            foreach ($inst in @($newIds.Keys)) {
                try {
                    Set-DeviceJoyId $inst $newIds[$inst]
                    Write-Log "Joystick IDs: set the saved joystick ID of $inst to $($newIds[$inst] + 1) (was clashing)."
                } catch { Write-Log "Joystick IDs: couldn't set the saved ID of $($inst): $($_.Exception.Message)" }
            }
            # Line the table up with the saved IDs as they are now (after any new IDs above)
            $alignNow = @(Get-JoyTableAlignment $null)
            if (@($alignNow | Where-Object { -not $_.Aligned -and $_.Slot -ge 1 }).Count) {
                try { Sync-JoyTableToSavedIds $alignNow } catch { Write-Log "Joystick IDs: couldn't line up the table: $($_.Exception.Message)" }
            }
            Write-Log "Joystick IDs: fix closed $($apps.Count) program(s), cleared $($clear.Count) ID(s) and reconnects $($reconnect.Count) controller(s)."
            Invoke-ControllerReconnect @($reconnect | Where-Object { $ifaceFix.InstanceId -notcontains $_.InstanceId }) 1500 'Re-registering controllers'
            foreach ($d in $ifaceFix) {
                Set-Busy "Re-registering $($d.ActualProductName)..."
                try { [void](Invoke-JoystickReRegister ([string]$d.InstanceId) ([string]$d.ActualProductName)) } finally { Clear-Busy }
            }
        } finally {
            # Relaunch the profile's companion apps even if the repair failed part-way
            if ($apps.Count) { $state.Reopened = @(Restore-ControllerGrabbers $apps) }
        }
    }

    # Report: does DirectInput see the controllers now?
    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    if ($null -ne $di) {
        foreach ($d in $reconnect) {
            $ok = @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0
            $lines += "$($d.ActualProductName): $(if ($ok) { 'games can see it now' } else { 'games still can''t see it' })"
        }
    }
    $closedOnly = @($apps | Where-Object { -not $_.ProfileApp } | ForEach-Object { $_.Title })
    $reopened = @($state.Reopened)
    if ($reopened.Count) { $lines += "Reopened: $($reopened -join ', ')" }
    if ($closedOnly.Count) { $lines += "Left closed (open again if you need it): $($closedOnly -join ', ')" }
    if (@($lines | Where-Object { $_ -match "still can't" }).Count) { $lines += "`nSelect the controller and click Diagnose to find what is still blocking it." }
    if ($lines.Count) { [void][System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), "$($script:AppName) - Fix finished") }
}

# Full rebuild: empty the table, then bring every controller back one by one in the current ID order
function Invoke-JoyIdRebuild {
    $rows = @(Get-JoyIdRows)
    $all = @(Get-PresentGameControllers)
    if ($all.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No game controllers found. Rescan devices first.', $script:AppName); return }
    # Order: controllers that already have a working ID keep their relative order, then everything else by name
    $ordered = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($rows | Where-Object { $_.Slot -gt 0 -and $_.VidPid } | Sort-Object Slot)) {
        foreach ($d in @($r.Devices)) { if (-not ($ordered | Where-Object { $_.InstanceId -eq $d.InstanceId })) { $ordered.Add($d) } }
    }
    foreach ($d in @($all | Sort-Object @{ Expression = { if ($_.Status -eq 'Enabled') { 0 } else { 1 } } }, ActualProductName)) { if (-not ($ordered | Where-Object { $_.InstanceId -eq $d.InstanceId })) { $ordered.Add($d) } }
    $names = @($ordered | ForEach-Object { $_.ActualProductName })
    $text = "Rebuild all joystick IDs?`n`nSaved IDs held by controllers that aren't connected (and duplicate entries) are cleared, so the numbers run 1, 2, 3... without gaps.`n`nThe ID table is emptied, then every game controller is switched off and brought back one at a time, which takes about 2 seconds each. They get new IDs in this order:`n`n"
    for ($i = 0; $i -lt $names.Count; $i++) { $text += "  ID $($i + 1): $($names[$i])`n" }
    $text += "`nControllers that a profile keeps disabled are switched on briefly so they get an ID too, then your current profile state is put back. Games that saved bindings by ID may need those bindings checked. A backup is saved first."
    if (-not (Confirm-Action 'Rebuild joystick IDs' $text)) { return }
    [void](Backup-JoyRegistry 'rebuild')
    Invoke-WithPollerHeld {
        Set-Busy 'Rebuilding joystick IDs...'
        try {
            foreach ($d in $ordered) {
                Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                [System.Windows.Forms.Application]::DoEvents()
            }
            foreach ($root in @(Get-JoyTableRoots)) { for ($s = 1; $s -le 16; $s++) { Clear-JoySlot $root $s } }
            Backup-DeviceJoyIds 'rebuild' @($ordered | ForEach-Object { [string]$_.InstanceId })
            Backup-DirectInputKey 'rebuild'
            [void](Clear-StaleSavedJoyIds)
            $i = 0
            foreach ($d in $ordered) {
                # Assign IDs in the new order up front, so no two controllers can end up sharing one
                try { Set-DeviceJoyId ([string]$d.InstanceId) $i } catch { }
                $i++
            }
            [void](Invoke-DiHelper 'notify')
            Start-Sleep -Milliseconds 800
            $n = 0
            foreach ($d in $ordered) {
                $n++
                $script:UI.StatusText.Text = "Rebuilding joystick IDs ($n of $($ordered.Count)): $($d.ActualProductName)"
                Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                $until = [DateTime]::UtcNow.AddMilliseconds(2000)
                while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
            }
            Write-Log "Joystick IDs: rebuilt the table for $($ordered.Count) controller(s): $($names -join ', ')."
            Restore-ProfileDeviceState
        } finally { Clear-Busy 'Joystick IDs rebuilt.' }
    }
}

# Removes DirectInput's cached per-device data (calibration, OEM entries) so Windows recreates it
function Reset-DirectInputCache([string[]]$VidPids) {
    $vps = @($VidPids | Where-Object { $_ } | ForEach-Object { $_.ToUpperInvariant() } | Select-Object -Unique)
    if ($vps.Count -eq 0) { return }
    $names = @($vps | ForEach-Object { $vp = $_; $n = (@(Get-PresentGameControllers) | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $vp } | Select-Object -First 1).ActualProductName; if ($n) { "$n ($vp)" } else { $vp } })
    if (-not (Confirm-Action 'Reset DirectInput cache' "Reset Windows' cached game-controller data for:`n`n- $($names -join "`n- ")`n`nThis removes any calibration made in Game Controllers (joy.cpl); calibration done in the maker's own software is not affected. The controllers then reconnect so Windows rebuilds the data. A backup is saved first.")) { return }
    [void](Backup-JoyRegistry 'dinputreset' $vps)
    Invoke-WithPollerHeld {
        foreach ($vp in $vps) {
            foreach ($loc in @(@('HKCU', "$($script:JoyPropsBase)\DirectInput\$vp"), @('HKCU', "$($script:JoyPropsBase)\Joystick\OEM\$vp"), @('HKLM', "$($script:JoyPropsBase)\Joystick\OEM\$vp"))) {
                try { (Get-RegHive $loc[0]).DeleteSubKeyTree($loc[1], $false) } catch { Write-Log "DirectInput reset: couldn't remove $($loc[0])\$($loc[1]): $($_.Exception.Message)" }
            }
        }
        Write-Log "Joystick IDs: reset DirectInput cache for $($vps -join ', ')."
        $devs = @(Get-PresentGameControllers -EnabledOnly | Where-Object { $vps -contains ([string]$_.VidPid).ToUpperInvariant() })
        Invoke-ControllerReconnect $devs 1500 'Reconnecting controllers'
    }
}

# ---------- Reset all DirectInput data: Windows rebuilds every joystick record from the connected controllers ----------
function Reset-AllDirectInputData {
    $all = @(Get-PresentGameControllers)
    $enabled = @($all | Where-Object { $_.Status -eq 'Enabled' })
    if ($enabled.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No enabled game controllers found. Click Enable all controllers (Controller Test tab) or activate a profile first.', $script:AppName); return }
    $apps = @(Get-ControllerGrabberProcesses)
    # Bring them back in their current working-ID order, then the rest by name
    $order = @($enabled | Sort-Object @{ Expression = { $x = Get-DeviceJoyId ([string]$_.InstanceId); if ($null -eq $x) { 99 } else { $x } } }, ActualProductName)
    $text = "Reset ALL of Windows' game controller data for your account?`n`nThis deletes the joystick ID table, DirectInput's saved records (IDs, GUIDs, joy.cpl calibration) and the per-model entries for every controller Windows has ever seen, then reconnects your enabled controllers one at a time so Windows rebuilds everything from scratch:`n`n"
    for ($i = 0; $i -lt $order.Count; $i++) { $text += "  $($i + 1). $($order[$i].ActualProductName)`n" }
    if ($apps.Count) { $text += "`nThese programs are closed first: $((@($apps | ForEach-Object { $_.Name })) -join ', ') (your profile's apps are reopened)." }
    $text += "`n`nCalibration made in Game Controllers (joy.cpl) is lost; calibration in VPC, Heusinkveld, Simucube or other makers' software is NOT affected. Games that bind by joystick number may need bindings checked. Everything is backed up first and can be restored. Close all games first."
    if (-not (Confirm-Action 'Reset all DirectInput data' $text)) { return }

    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $keys = @(
        @{ Path = "HKCU\System\CurrentControlSet\Control\MediaProperties"; Tag = 'HKCU_MediaProperties' },
        @{ Path = "HKCU\System\CurrentControlSet\Control\MediaResources\Joystick"; Tag = 'HKCU_MediaResources_Joystick' }
    )
    foreach ($k in $keys) {
        $file = Join-Path $script:JoyBackupDir ("{0}_resetall_{1}.reg" -f $stamp, $k.Tag)
        & reg.exe export $k.Path $file /y 2>&1 | Out-Null
    }
    Write-Log "Reset all DirectInput data: backed up to $($script:JoyBackupDir) ($stamp)."

    $state = @{ Reopened = @() }
    Invoke-WithPollerHeld {
        try {
            if ($apps.Count) { Set-Busy 'Closing controller tools...'; try { Close-ControllerGrabbers $apps } finally { Clear-Busy } }
            Set-Busy 'Resetting all game controller data...'
            try {
                foreach ($d in $order) { Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue; [System.Windows.Forms.Application]::DoEvents() }
                Start-Sleep -Milliseconds 800
                $hk = [Microsoft.Win32.Registry]::CurrentUser
                foreach ($p in @("$($script:JoyPropsBase)\DirectInput", "$($script:JoyPropsBase)\Joystick", 'System\CurrentControlSet\Control\MediaResources\Joystick')) {
                    try { $hk.DeleteSubKeyTree($p, $false); Write-Log "Reset all DirectInput data: deleted HKCU\$p." } catch { Write-Log "Reset all DirectInput data: couldn't delete HKCU\$($p): $($_.Exception.Message)" }
                }
                [void](Invoke-DiHelper 'notify')
                $n = 0
                foreach ($d in $order) {
                    $n++
                    $script:UI.StatusText.Text = "Rebuilding ($n of $($order.Count)): $($d.ActualProductName)"
                    Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                    $until = [DateTime]::UtcNow.AddMilliseconds(2500)
                    while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
                    # Let DirectInput register this one before the next arrives
                    [void](Get-DirectInputVidPids -Fresh)
                }
            } finally { Clear-Busy 'Game controller data reset.' }
        } finally {
            if ($apps.Count) { $state.Reopened = @(Restore-ControllerGrabbers $apps) }
        }
    }
    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    foreach ($d in $order) {
        $ok = ($null -ne $di -and @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0)
        $lines += "$($d.ActualProductName): $(if ($ok) { 'games see it' } else { 'still NOT seen by games' })"
    }
    if (@($state.Reopened).Count) { $lines += "`nReopened: $(@($state.Reopened) -join ', ')" }
    if (@($lines | Where-Object { $_ -match 'NOT seen' }).Count) { $lines += "`nRestart Windows once and check again: some of this data is only reloaded at sign-in." }
    Write-Log "Reset all DirectInput data finished. $($lines -join ' | ')"
    [void][System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), "$($script:AppName) - Reset finished")
}

# ---------- Repair & reboot: everything that fixed hidden controllers, in one go ----------
# For each enabled controller games can't see: close controller tools, remove its leftover (ghost) device entries,
# reset Windows' cached data for the model (DirectInput record, OEM entry incl. OEMData flags, ID-table slots),
# reconnect it, then offer a restart (some of this data is only reloaded at sign-in).
function Invoke-FullControllerRepair {
    $rows = @(Get-JoyIdRows)
    $targets = @()
    foreach ($r in @($rows | Where-Object { $_.Kind -in @('Broken', 'Missing', 'Clash') })) {
        foreach ($d in @($r.Devices | Where-Object { $_.Status -eq 'Enabled' })) { $targets += $d }
    }
    $targets = @($targets | Sort-Object InstanceId -Unique)
    if ($targets.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show("Games can already see every enabled controller.`n`nIf a controller is missing, activate the profile that uses it (or click Enable all controllers on the Controller Test tab) so it can be checked, then try again.", "$($script:AppName) - Repair")
        return
    }
    $vps = @($targets | ForEach-Object { ([string]$_.VidPid).ToUpperInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    $ghosts = @()
    Set-Busy 'Looking for leftover device entries...'
    try {
        $ghosts = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            -not $_.Present -and $_.InstanceId -match '^(USB|HID)\\' -and $(foreach ($vp in $vps) { if ($_.InstanceId.ToUpperInvariant().Contains($vp)) { $true; break } })
        })
    } finally { Clear-Busy }
    $apps = @(Get-ControllerGrabberProcesses)

    $plan = @()
    if ($apps.Count) { $plan += "Close: $((@($apps | ForEach-Object { $_.Name })) -join ', ') (reopened afterwards if you don't restart)" }
    foreach ($d in $targets) {
        $vp = ([string]$d.VidPid).ToUpperInvariant()
        $g = @($ghosts | Where-Object { $_.InstanceId.ToUpperInvariant().Contains($vp) }).Count
        $plan += "$($d.ActualProductName): $(if ($g) { "remove $g leftover entr$(if ($g -eq 1) { 'y' } else { 'ies' }) from old ports, " })reset Windows' saved data for it (DirectInput record, OEM settings, joystick ID slots), then reconnect it"
    }
    $text = "Repair the controllers games can't see?`n`n- $($plan -join "`n- ")`n`nCalibration made in Game Controllers (joy.cpl) for these controllers is reset; calibration in the makers' own software is not. Everything is backed up first. Close any game before continuing.`n`nYou'll be asked whether to restart Windows at the end."
    if (-not (Confirm-Action 'Repair controllers' $text)) { return }

    [void](Backup-JoyRegistry 'repair' $vps)
    Write-Log "Repair: starting for $((@($targets | ForEach-Object { $_.ActualProductName })) -join ', ')."
    $state = @{ Removed = 0 }
    Invoke-WithPollerHeld {
        if ($apps.Count) { Set-Busy 'Closing controller tools...'; try { Close-ControllerGrabbers $apps } finally { Clear-Busy } }
        Set-Busy 'Repairing controllers...'
        try {
            # 1. Leftover device entries from old ports
            foreach ($gh in $ghosts) {
                $script:UI.StatusText.Text = "Removing leftover entry: $($gh.FriendlyName)"
                & pnputil.exe /remove-device "$($gh.InstanceId)" 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { $state.Removed++ }
                [System.Windows.Forms.Application]::DoEvents()
            }
            # 2. Windows' saved data for each model (OEMData flags included), and its ID-table slots
            foreach ($d in $targets) { Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue }
            foreach ($vp in $vps) {
                foreach ($loc in @(@('HKCU', "$($script:JoyPropsBase)\DirectInput\$vp"), @('HKCU', "$($script:JoyPropsBase)\Joystick\OEM\$vp"), @('HKLM', "$($script:JoyPropsBase)\Joystick\OEM\$vp"))) {
                    try { (Get-RegHive $loc[0]).DeleteSubKeyTree($loc[1], $false) } catch { Write-Log "Repair: couldn't remove $($loc[0])\$($loc[1]): $($_.Exception.Message)" }
                }
                foreach ($root in @(Get-JoyTableRoots)) {
                    $t = Read-JoyTable $root
                    foreach ($slot in @($t.Keys)) { if ($t[$slot].OEMName -eq $vp) { Clear-JoySlot $root $slot } }
                }
            }
            Write-Log "Repair: removed $($state.Removed) leftover entr$(if ($state.Removed -eq 1) { 'y' } else { 'ies' }) and reset saved data for $($vps -join ', ')."
            & pnputil.exe /scan-devices 2>&1 | Out-Null
            Start-Sleep -Milliseconds 800
            # 3. Bring them back one at a time
            $n = 0
            foreach ($d in $targets) {
                $n++
                $script:UI.StatusText.Text = "Reconnecting ($n of $($targets.Count)): $($d.ActualProductName)"
                Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                $until = [DateTime]::UtcNow.AddMilliseconds(2500)
                while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
                # A second interface of the same device (e.g. a dash's LED interface) must not take the joystick's place
                try { if (Test-WrongDiInterface ([string]$d.InstanceId)) { [void](Invoke-JoystickReRegister ([string]$d.InstanceId) ([string]$d.ActualProductName)) } } catch { }
            }
            [void](Invoke-DiHelper 'notify')
        } finally { Clear-Busy 'Repair finished.' }
    }

    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    foreach ($d in $targets) {
        $ok = ($null -ne $di -and @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0)
        $lines += "$($d.ActualProductName): $(if ($ok) { 'games see it now' } else { 'not seen yet (a restart usually finishes the job)' })"
    }
    Write-Log "Repair finished: $($lines -join ' | ')"

    $ask = "Repair finished.`n`n$($lines -join "`n")`n`nSome of Windows' controller data is only reloaded at startup. Restart Windows now?`n`nSave your work in other programs before choosing Yes."
    $ans = [System.Windows.Forms.MessageBox]::Show($ask, "$($script:AppName) - Restart Windows?", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question, [System.Windows.Forms.MessageBoxDefaultButton]::Button1)
    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
        Write-Log 'Repair: restarting Windows at the user''s request.'
        try { Save-Config } catch { }
        & shutdown.exe /r /t 5 /c "$($script:AppName): restarting to finish the controller repair." 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { try { Restart-Computer -Force -ErrorAction Stop } catch { [void][System.Windows.Forms.MessageBox]::Show("Couldn't restart automatically: $($_.Exception.Message)`nPlease restart Windows yourself.", $script:AppName) } }
        return
    }
    # Not restarting: put the profile's apps back
    if ($apps.Count) { [void](Restore-ControllerGrabbers $apps) }
    Write-Log 'Repair: restart postponed by the user.'
}

# Lists USB / HID devices Windows remembers but that aren't connected, and removes the ones you tick
# ---------- Unplug & clean up: remove every remembered entry of one controller, then plug it back in ----------
function Get-DeviceNodesFor([string]$VidPid, [bool]$AnyPid, [bool]$PresentOnly) {
    $vid = ($VidPid -split '&')[0]
    $pat = if ($AnyPid) { [regex]::Escape($vid) + '&PID_[0-9A-F]{4}' } else { [regex]::Escape($VidPid) }
    $all = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match "^(USB|HID)\\$pat" })
    if ($PresentOnly) { return @($all | Where-Object { $_.Present }) }
    return $all
}

function Show-UnplugCleanup($Row) {
    $vp = if ($Row -and $Row.VidPid) { [string]$Row.VidPid } else { '' }
    if (-not $vp) { [void][System.Windows.Forms.MessageBox]::Show('Select a controller in the list first.', $script:AppName); return }
    $name = if ($Row.Name) { [string]$Row.Name } else { $vp }
    $C = @{ VidPid = $vp; Name = $name; Step = 'unplug'; Removed = 0; Failed = @(); Ghosts = @() }
    $script:Cln = $C

    $f = New-Object System.Windows.Forms.Form
    $f.Text = "Unplug & clean up - $name"; $f.Size = UiSz 820 600; $f.StartPosition = 'CenterParent'; $f.Font = $script:UI.Font
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $C.Form = $f
    $C.Info = New-UiLabel '' 12 10 780 70 'Top,Left,Right'
    $C.State = New-UiLabel '' 12 84 780 24 'Top,Left,Right'
    $C.State.Font = New-Object System.Drawing.Font($script:UI.Font, [System.Drawing.FontStyle]::Bold)
    $C.AnyPid = New-Object System.Windows.Forms.CheckBox
    $C.AnyPid.Text = "Also remove old entries for other models from this maker ($(($vp -split '&')[0]), e.g. an older PID after a firmware or config change). Connected devices are never removed."
    $C.AnyPid.Location = UiPt 12 112; $C.AnyPid.Size = UiSz 780 36; $C.AnyPid.Anchor = 'Top,Left,Right'; $C.AnyPid.Checked = $true
    $C.ResetDi = New-Object System.Windows.Forms.CheckBox
    $C.ResetDi.Text = 'Also clear its joystick IDs and DirectInput cache (backed up first)'
    $C.ResetDi.Location = UiPt 12 148; $C.ResetDi.Size = UiSz 780 24; $C.ResetDi.Anchor = 'Top,Left,Right'; $C.ResetDi.Checked = $true
    $C.List = New-Object System.Windows.Forms.CheckedListBox
    $C.List.Location = UiPt 12 178; $C.List.Size = UiSz 780 320; $C.List.Anchor = 'Top,Bottom,Left,Right'; $C.List.CheckOnClick = $true; $C.List.HorizontalScrollbar = $true
    $C.Go = New-UiButton 'Clean up' 576 512 110 32 'Bottom,Right' $true
    $C.Close = New-UiButton 'Close' 692 512 100 32 'Bottom,Right'
    $C.Close.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $f.CancelButton = $C.Close
    $f.Controls.AddRange(@($C.Info, $C.State, $C.AnyPid, $C.ResetDi, $C.List, $C.Go, $C.Close))

    $C.Info.Text = "1. Close any game, then UNPLUG $name from USB now.`n2. When it shows as unplugged, check the list and click Clean up. This removes every greyed-out entry Windows remembers for it (HID-compliant game controller, USB Input Device, $name, ...).`n3. Plug it back into the SAME USB port. Windows sets it up from scratch."
    $C.Go.Enabled = $false

    $C.Refresh = {
        $c = $script:Cln
        if ($c.Step -eq 'unplug') {
            $present = @(Get-DeviceNodesFor $c.VidPid $false $true)
            $ghosts = @(Get-DeviceNodesFor $c.VidPid $c.AnyPid.Checked $false | Where-Object { -not $_.Present } | Sort-Object InstanceId)
            $keep = @{}
            for ($i = 0; $i -lt $c.List.Items.Count; $i++) { if (-not $c.List.GetItemChecked($i)) { $keep[[string]$c.Ghosts[$i].InstanceId] = $true } }
            $sig = ($ghosts | ForEach-Object { $_.InstanceId }) -join '|'
            if ($sig -ne $c.Sig) {
                $c.Sig = $sig
                $c.Ghosts = $ghosts
                $c.List.BeginUpdate(); $c.List.Items.Clear()
                foreach ($g in $ghosts) {
                    $i = $c.List.Items.Add("$($g.FriendlyName)   [$($g.Class)]   $($g.InstanceId)")
                    $c.List.SetItemChecked($i, -not $keep.ContainsKey([string]$g.InstanceId))
                }
                $c.List.EndUpdate()
            }
            if ($present.Count -gt 0) {
                $c.State.Text = "Still connected ($($present.Count) entr$(if ($present.Count -eq 1) { 'y' } else { 'ies' })). Unplug $($c.Name) to continue..."
                $c.State.ForeColor = $script:Theme.Warn
                $c.Go.Enabled = $false
            } else {
                $c.State.Text = "Unplugged. $($ghosts.Count) remembered entr$(if ($ghosts.Count -eq 1) { 'y' } else { 'ies' }) found. Click Clean up."
                $c.State.ForeColor = $script:Theme.Ok
                $c.Go.Enabled = $ghosts.Count -gt 0 -or $c.ResetDi.Checked
            }
        } elseif ($c.Step -eq 'plugin') {
            $present = @(Get-DeviceNodesFor $c.VidPid $false $true)
            $hid = @($present | Where-Object { $_.InstanceId -like 'HID\*' -and $_.Status -eq 'OK' })
            if ($hid.Count -gt 0) {
                $c.Step = 'done'
                $c.Timer.Stop()
                $c.State.Text = "$($c.Name) is back and set up again."
                $c.State.ForeColor = $script:Theme.Ok
                $c.Close.Text = 'Done'
                & $c.Finish $hid
            } else {
                $c.State.Text = "Waiting for $($c.Name) to be plugged back in..."
                $c.State.ForeColor = $script:Theme.Accent2Text
            }
        }
    }

    $C.Finish = {
        param($hid)
        $c = $script:Cln
        $ids = @($hid | ForEach-Object { [string]$_.InstanceId })
        Write-Log "Unplug & clean up: $($c.Name) is back ($($ids -join ', ')). Re-applying the active profile..."
        $lost = @()
        foreach ($p in @($script:Profiles | Where-Object { @($_.DeviceIds | Where-Object { $_ -match [regex]::Escape($c.VidPid) }).Count -gt 0 })) {
            $old = @($p.DeviceIds | Where-Object { $_ -match [regex]::Escape($c.VidPid) })
            if (@($old | Where-Object { $ids -contains $_ }).Count -eq 0) { $lost += $p.Name }
        }
        $msg = "Removed $($c.Removed) remembered entries."
        if ($c.Failed.Count) { $msg += " $($c.Failed.Count) couldn't be removed." }
        if ($lost.Count) {
            $msg += "`n`nWindows gave it a new device ID, so these profiles no longer include it: $($lost -join ', '). Open the profile's Controllers page, tick $($c.Name) again and save. (Plugging into the original USB port usually keeps the old ID.)"
        } else {
            $msg += "`n`nYour profiles still recognise it."
        }
        $msg += "`n`nOpen Game Controllers to check that it's listed."
        Write-Log "Unplug & clean up for $($c.Name) finished: $($c.Removed) removed, $($c.Failed.Count) failed, new IDs $($ids -join ', ')."
        $c.Info.Text = $msg
        Restore-ProfileDeviceState
        Write-Log 'Unplug & clean up: profile re-applied, rescanning devices.' 'Debug'
        Request-DeviceScan $false
    }

    $C.Timer = New-Object System.Windows.Forms.Timer
    $C.Timer.Interval = 2000
    $C.Timer.Add_Tick({ try { & $script:Cln.Refresh } catch { Write-Log "Clean up refresh: $($_.Exception.Message)" 'Debug' } })
    $C.AnyPid.Add_CheckedChanged({ $script:Cln.Sig = $null; & $script:Cln.Refresh })

    $C.Go.Add_Click({
        $c = $script:Cln
        $picked = @()
        foreach ($i in $c.List.CheckedIndices) { $picked += $c.Ghosts[$i] }
        $c.Go.Enabled = $false
        $c.Timer.Stop()
        Set-Busy "Removing $($picked.Count) remembered entr$(if ($picked.Count -eq 1) { 'y' } else { 'ies' })..."
        $was = $script:InPoll
        $script:InPoll = $true
        try {
            if ($c.ResetDi.Checked) {
                $vps = @($c.VidPid) + @($picked | ForEach-Object { ConvertTo-VidPid $_.InstanceId }) | Where-Object { $_ } | Select-Object -Unique
                [void](Backup-JoyRegistry 'cleanup' @($vps))
                foreach ($root in @(Get-JoyTableRoots)) {
                    $t = Read-JoyTable $root
                    foreach ($slot in @($t.Keys)) { if ($vps -contains $t[$slot].OEMName) { Clear-JoySlot $root $slot } }
                }
                foreach ($v in $vps) {
                    foreach ($loc in @(@('HKCU', "$($script:JoyPropsBase)\DirectInput\$v"), @('HKCU', "$($script:JoyPropsBase)\Joystick\OEM\$v"), @('HKLM', "$($script:JoyPropsBase)\Joystick\OEM\$v"))) {
                        try { (Get-RegHive $loc[0]).DeleteSubKeyTree($loc[1], $false) } catch { }
                    }
                }
                Write-Log "Unplug & clean up: cleared joystick IDs and DirectInput cache for $($vps -join ', ')."
            }
            # Children first (HID before USB interface before USB parent) so nothing is re-created mid-way
            $ordered = @($picked | Sort-Object @{ Expression = { if ($_.InstanceId -like 'HID\*') { 0 } elseif ($_.InstanceId -match '&MI_') { 1 } else { 2 } } })
            $n = 0
            foreach ($g in $ordered) {
                $n++
                $script:UI.StatusText.Text = "Removing $n of $($ordered.Count): $($g.FriendlyName)"
                $out = (& pnputil.exe /remove-device "$($g.InstanceId)" 2>&1) -join ' '
                if ($LASTEXITCODE -eq 0) { $c.Removed++; Write-Log "Removed remembered device $($g.FriendlyName) ($($g.InstanceId))." 'Debug' }
                else { $c.Failed += "$($g.FriendlyName): $out" }
                [System.Windows.Forms.Application]::DoEvents()
            }
            [void](Invoke-DiHelper 'notify')
        } finally {
            $script:InPoll = $was
            Clear-Busy "Removed $($c.Removed) remembered entr$(if ($c.Removed -eq 1) { 'y' } else { 'ies' })."
        }
        $c.List.Items.Clear()
        $c.AnyPid.Enabled = $false; $c.ResetDi.Enabled = $false
        $txt = "Cleaned up: removed $($c.Removed) entr$(if ($c.Removed -eq 1) { 'y' } else { 'ies' })."
        if ($c.Failed.Count) { $txt += " Couldn't remove $($c.Failed.Count): $(($c.Failed | Select-Object -First 3) -join '; ')" }
        $c.Info.Text = "$txt`n`nNow plug $($c.Name) back into the same USB port. Windows will install it fresh; this window notices when it's ready."
        $c.Step = 'plugin'
        $c.Timer.Start()
        & $c.Refresh
    })

    $f.Add_FormClosed({ try { $script:Cln.Timer.Stop(); $script:Cln.Timer.Dispose() } catch { } })
    & $C.Refresh
    $C.Timer.Start()
    try { Set-ModernStyle $f } catch { }
    [void]$f.ShowDialog($script:UI.Form)
    $f.Dispose()
    $script:Cln = $null
}

function Remove-GhostDevices {
    Set-Busy 'Looking for ghost devices...'
    $ghosts = @()
    try {
        $ghosts = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            -not $_.Present -and ($_.InstanceId -match '^(HID|USB)\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}' -or
                ($_.InstanceId -like 'HID\{000011*' -and (ConvertTo-VidPid $_.InstanceId)))   # Bluetooth controllers that were removed
        } | Sort-Object FriendlyName)
    } finally { Clear-Busy }
    if ($ghosts.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('No ghost USB or HID devices found.', "$($script:AppName) - Ghost devices")
        return
    }
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Remove ghost devices'; $f.Size = UiSz 760 520; $f.StartPosition = 'CenterParent'; $f.Font = $script:UI.Font
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $lbl = New-UiLabel "These USB and HID devices are remembered by Windows but not connected. Removing them is safe: anything you plug in again is set up fresh. Untick any you want to keep." 12 10 720 36
    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = UiPt 12 50; $clb.Size = UiSz 720 380; $clb.Anchor = 'Top,Bottom,Left,Right'; $clb.CheckOnClick = $true; $clb.HorizontalScrollbar = $true
    foreach ($g in $ghosts) { $i = $clb.Items.Add("$($g.FriendlyName)   [$($g.Class)]   $($g.InstanceId)"); $clb.SetItemChecked($i, $true) }
    $ok = New-UiButton 'Remove ticked' 520 440 120 30 'Bottom,Right' $true
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-UiButton 'Cancel' 646 440 86 30 'Bottom,Right'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $f.Controls.AddRange(@($lbl, $clb, $ok, $cancel))
    $picked = @()
    try { Set-ModernStyle $f } catch { }
    if ($f.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        foreach ($ci in $clb.CheckedIndices) { $picked += $ghosts[$ci] }
    }
    $f.Dispose()
    if ($picked.Count -eq 0) { return }
    $removed = 0; $failed = @()
    Set-Busy "Removing $($picked.Count) ghost device(s)..."
    try {
        foreach ($g in $picked) {
            $out = (& pnputil.exe /remove-device "$($g.InstanceId)" 2>&1) -join ' '
            if ($LASTEXITCODE -eq 0) { $removed++ } else { $failed += "$($g.FriendlyName): $out" }
            [System.Windows.Forms.Application]::DoEvents()
        }
        & pnputil.exe /scan-devices 2>&1 | Out-Null
    } finally { Clear-Busy "Removed $removed ghost device(s)." }
    Write-Log "Removed $removed ghost device(s); $($failed.Count) failed."
    $msg = "Removed $removed of $($picked.Count) ghost device(s)."
    if ($failed.Count -gt 0) { $msg += "`n`nCouldn't remove:`n- $(($failed | Select-Object -First 8) -join "`n- ")" }
    [void][System.Windows.Forms.MessageBox]::Show($msg, "$($script:AppName) - Ghost devices")
}

function Restore-JoyBackup {
    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) {
        [void][System.Windows.Forms.MessageBox]::Show('No backups have been made yet.', $script:AppName)
        return
    }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.InitialDirectory = $script:JoyBackupDir
    $dlg.Filter = 'Registry backups (*.reg)|*.reg'
    $dlg.Multiselect = $true
    $dlg.Title = 'Pick the backup file(s) to restore (files from the same time belong together)'
    $files = @()
    if ($dlg.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) { $files = @($dlg.FileNames) }
    $dlg.Dispose()
    if ($files.Count -eq 0) { return }
    if (-not (Confirm-Action 'Restore backup' "Restore $($files.Count) backup file(s)?`n`n$(($files | ForEach-Object { Split-Path $_ -Leaf }) -join "`n")`n`nRestoring an ID table backup first clears the current table so no extra IDs are left over. Enabled controllers reconnect afterwards.")) { return }
    Invoke-WithPollerHeld {
        if ($files | Where-Object { $_ -match '_JoystickIDs\.reg$' }) {
            foreach ($root in @(Get-JoyTableRoots)) { for ($s = 1; $s -le 16; $s++) { Clear-JoySlot $root $s } }
        }
        foreach ($file in $files) {
            & reg.exe import $file 2>&1 | Out-Null
            Write-Log "Joystick IDs: restored backup $(Split-Path $file -Leaf)."
        }
        Invoke-ControllerReconnect @(Get-PresentGameControllers -EnabledOnly) 1500 'Reconnecting controllers'
    }
}

# ---------- Background tasks (slow scans run in a separate runspace so the window stays responsive) ----------
$script:BgTasks = [System.Collections.ArrayList]::new()
$script:BgTimer = New-Object System.Windows.Forms.Timer
$script:BgTimer.Interval = 120
$script:BgTimer.Add_Tick({
    foreach ($t in @($script:BgTasks)) {
        if (-not $t.Handle.IsCompleted) { continue }
        [void]$script:BgTasks.Remove($t)
        $result = $null; $err = $null
        try {
            $result = @($t.PS.EndInvoke($t.Handle))
            if ($t.PS.Streams.Error.Count -gt 0) { $err = [string]$t.PS.Streams.Error[0] }
        } catch { $err = $_.Exception.Message }
        try { $t.PS.Runspace.Dispose(); $t.PS.Dispose() } catch { }
        Clear-Busy $(if ($err) { "$($t.Name) finished with an error." } else { "$($t.Name) finished." })
        if ($err) { Write-Log "$($t.Name): $err" 'Debug' }
        try { & $t.OnDone $result $err } catch { Write-Log "$($t.Name) result handling failed: $($_.Exception.Message)" }
    }
    if ($script:BgTasks.Count -eq 0) { $script:BgTimer.Stop() }
})

function Start-BgTask([string]$Name, [string]$Script, [hashtable]$Parameters, [scriptblock]$OnDone) {
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Script)
    if ($Parameters) { foreach ($k in $Parameters.Keys) { [void]$ps.AddParameter($k, $Parameters[$k]) } }
    $handle = $ps.BeginInvoke()
    [void]$script:BgTasks.Add(@{ Name = $Name; PS = $ps; Handle = $handle; OnDone = $OnDone })
    Set-Busy "$Name..."
    if (-not $script:BgTimer.Enabled) { $script:BgTimer.Start() }
}

# Device scan in the background: the scan functions are passed in as text and defined inside the runspace
$script:DeviceScanScript = @'
param([string]$Defs, [bool]$All)
. ([scriptblock]::Create($Defs))
Get-AvailableGameControllers -All:$All
'@

function Start-DeviceScan([bool]$All, [scriptblock]$OnDone) {
    $defs = ''
    foreach ($fn in @('Get-DeviceDisplayStatus', 'ConvertTo-VidPid', 'Get-DeviceConnection', 'Get-KnownControllerName', 'Get-AvailableGameControllers')) {
        $defs += "function $fn {`n$((Get-Item "function:$fn").ScriptBlock)`n}`n"
    }
    Start-BgTask -Name 'Scanning USB controllers' -Script $script:DeviceScanScript -Parameters @{ Defs = $defs; All = $All } -OnDone $OnDone
}

# ---------- Push-to-Talk engine glue ----------
# Which push-to-talk settings apply right now: the active profile's custom settings, OFF, or the global settings.
function Get-EffectivePtt {
    if ($script:PttSuspended) { return $null }
    $prof = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    if ($prof -and $prof.Ptt) {
        if ($prof.Ptt.Mode -eq 'Off')    { return $null }
        if ($prof.Ptt.Mode -eq 'Custom') { return [pscustomobject]@{ Settings = $prof.Ptt; Source = "profile '$($prof.Name)'" } }
    }
    if ($script:GlobalPtt.Enabled) { return [pscustomobject]@{ Settings = $script:GlobalPtt; Source = 'global' } }
    return $null
}

function Get-AllPttInputIds {
    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($inp in @($script:GlobalPtt.Inputs)) { if ($inp -and $inp.Id) { [void]$ids.Add([string]$inp.Id) } }
    foreach ($prof in $script:Profiles) {
        if ($prof.Ptt) { foreach ($inp in @($prof.Ptt.Inputs)) { if ($inp -and $inp.Id) { [void]$ids.Add([string]$inp.Id) } } }
    }
    return @($ids)
}

# Mic hotkey inputs are saved by Windows ID; when Windows gives a microphone a new ID (port change, reinstall,
# "2- " in its name) find it again by name, and update every saved copy (global and per-profile)
function Repair-PttInputIds {
    $eps = @()
    try { $eps = @([AudioSwitcher]::GetEndpoints($true)) } catch { return }
    if ($eps.Count -eq 0) { return }
    $changed = $false
    foreach ($inp in @($script:GlobalPtt.Inputs) + @($script:Profiles | Where-Object { $_.Ptt } | ForEach-Object { @($_.Ptt.Inputs) })) {
        if (-not $inp -or -not $inp.Id) { continue }
        if (@($eps | Where-Object { $_.Id -eq [string]$inp.Id }).Count) { continue }
        $m = Find-AudioEndpoint $eps ([string]$inp.Id) ([string]$inp.Name)
        if ($m) {
            Write-Log "Mic hotkeys: '$($inp.Name)' has a new Windows ID; now controlling '$($m.Name)'."
            $inp.Id = [string]$m.Id
            $inp.Name = [string]$m.Name
            $changed = $true
        }
    }
    if ($changed) { try { Save-Config } catch { } }
}

# Pushes the effective push-to-talk settings into the native engine (no-op if nothing changed).
function Update-PttEngine {
    try {
        Repair-PttInputIds
        $eff = Get-EffectivePtt
        $inputs  = @(if ($eff) { @($eff.Settings.Inputs | Where-Object { $_ -and $_.Id }) } else { @() })
        $hotkeys = @(if ($eff) { @($eff.Settings.Hotkeys | Where-Object { $_ -and [int]$_.Vk -gt 0 }) } else { @() })

        if ($eff -and $inputs.Count -gt 0 -and $hotkeys.Count -gt 0) {
            $ids  = [string[]]@($inputs | ForEach-Object { [string]$_.Id })
            $vks  = [int[]]@($hotkeys | ForEach-Object { [int]$_.Vk })
            $mods = [int[]]@($hotkeys | ForEach-Object { [int]$_.Mods })
            $modeIdx = [Math]::Max(0, [array]::IndexOf($script:PttHotkeyModes, [string]$eff.Settings.HotkeyMode))
            [PushToTalk]::Configure($true, $ids, $vks, $mods, [int]$eff.Settings.DelayMs, [int]$modeIdx)
            $status = "$(Get-PttHotkeyModeText $eff.Settings.HotkeyMode) ($($eff.Source))"
            $script:PttActive = $true
        } else {
            [PushToTalk]::Configure($false, [string[]]@(), [int[]]@(), [int[]]@(), 0, 0)
            $status = if ($script:PttSuspended) { 'Suspended' } else { 'Off' }
            $script:PttActive = $false
        }

        if ($status -ne $script:PttStatus) {
            if ($script:PttActive) {
                $names = ($inputs | ForEach-Object { $_.Name }) -join ', '
                $keys  = ($hotkeys | ForEach-Object { Get-PttHotkeyText $_ }) -join ', '
                Write-Log "Mic hotkeys: $status - inputs: [$names], hotkeys: [$keys], release delay: $($eff.Settings.DelayMs) ms."
            } else {
                Write-Log "Mic hotkeys: $status (managed inputs unmuted)."
            }
        }
        $script:PttStatus = $status
    } catch {
        Write-Log "Push-to-talk update error: $($_.Exception.Message)"
    }
}

function Apply-ProfileState([string]$TargetProfileName, [bool]$ForceReapply = $false) {
    if (-not $ForceReapply -and ($script:ActiveProfileName -eq $TargetProfileName)) { return }

    $prevProfile = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    $nextProfile = $script:Profiles | Where-Object { $_.Name -eq $TargetProfileName } | Select-Object -First 1

    Write-Log "Switching active profile from '$($script:ActiveProfileName)' to '$TargetProfileName'."
    if ($nextProfile) {
        Write-Log ("Profile '{0}': devices [{1}], secondary apps [{2}], audio out '{3}', audio in '{4}', mic hotkeys {5}" -f $nextProfile.Name, (@($nextProfile.DeviceIds) -join ', '), (@($nextProfile.SecondaryExes) -join ', '), $nextProfile.AudioOutputName, $nextProfile.AudioInputName, (Get-PttProfileSummary $nextProfile)) 'Debug'
    }

    # Close secondary apps from previous profile that aren't shared with the new profile
    if ($prevProfile) {
        $nextSecSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        if ($nextProfile) {
            foreach ($s in $nextProfile.SecondaryExes) { if ($s) { [void]$nextSecSet.Add($s) } }
        }
        foreach ($oldExe in $prevProfile.SecondaryExes) {
            if ($oldExe -and -not $nextSecSet.Contains($oldExe)) {
                $procName = [System.IO.Path]::GetFileNameWithoutExtension($oldExe)
                if (Test-AnyProcessRunning @($procName)) {
                    Stop-Process -Name $procName -Force -ErrorAction SilentlyContinue
                    $script:ProcSnap = $null
                    Write-Log "Closed secondary app '$procName'."
                }
            }
        }
    }

    # Put back what the previous profile's performance options changed
    Restore-PerfState

    $prevName = $script:ActiveProfileName
    $script:ActiveProfileName = if ($nextProfile) { $nextProfile.Name } else { '' }
    if ($prevName -ne $script:ActiveProfileName) {
        Update-ProfileStats $prevName $script:ActiveProfileName
        Save-Config
    }

    $targetDeviceSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($nextProfile) {
        foreach ($id in $nextProfile.DeviceIds) { if ($id) { [void]$targetDeviceSet.Add($id) } }
    }

    # Disable all managed devices NOT in the target profile first, then enable target profile devices
    $allManagedIds = Get-AllManagedDeviceIds
    foreach ($id in $allManagedIds) {
        if (-not $targetDeviceSet.Contains($id)) {
            Set-DeviceStateById -InstanceId $id -Enable $false
        }
    }
    # Extra interfaces of controllers in profiles that include them: off unless the new profile includes them
    $relMap = Get-ProfileRelatedMap
    $relTarget = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($nextProfile -and $relMap.ContainsKey($nextProfile.Name)) { foreach ($id in @($relMap[$nextProfile.Name])) { [void]$relTarget.Add($id) } }
    foreach ($k in $relMap.Keys) {
        foreach ($id in @($relMap[$k])) { if (-not $relTarget.Contains($id)) { Set-DeviceStateById -InstanceId $id -Enable $false } }
    }
    if ($nextProfile -and $nextProfile.EnforceDeviceOrder -and @($nextProfile.DeviceIds).Count -gt 1) {
        Invoke-DeviceOrder $nextProfile
    } else {
        foreach ($id in $targetDeviceSet) {
            Set-DeviceStateById -InstanceId $id -Enable $true
        }
    }
    foreach ($id in $relTarget) { Set-DeviceStateById -InstanceId $id -Enable $true }

    # Switch Windows default audio devices (profile devices, or the main default when no profile is active)
    Set-AudioForProfile $nextProfile

    # Switch monitors to the profile's display layout (or the default layout)
    try { Set-DisplayForProfile $nextProfile } catch { Write-Log "Display switch error: $($_.Exception.Message)" }

    # Switch push-to-talk to this profile's settings (custom / off / global)
    Update-PttEngine

    # Performance options (power plan, USB suspend, mouse, DNS, closing apps)
    if ($nextProfile) { Apply-PerfForProfile $nextProfile }

    # Controllers hidden by a second interface of the same device (e.g. a dash's LED interface): re-register the joystick
    if ($nextProfile) { Repair-ProfileJoystickInterfaces $nextProfile }

    # Launch secondary apps for the newly activated profile
    if ($nextProfile) {
        Start-SecondaryAppsForProfile $nextProfile
    }

    if ($script:AppSettings.ShowNotifications -and ($prevName -ne $script:ActiveProfileName) -and $script:StartupDone) {
        try {
            $msg = if ($nextProfile) { "Profile '$($nextProfile.Name)' is now active." } else { "No profile active (idle)." }
            $script:Tray.ShowBalloonTip(3000, $script:AppName, $msg, [System.Windows.Forms.ToolTipIcon]::Info)
        } catch { }
    }

    Update-Tooltip
    Rebuild-ContextMenu
}

# ---------- Settings window (same layout as cs2tility) ----------
$script:SettingsDialog = $null
function Show-SettingsDialog {
    if ($script:SettingsDialog -and -not $script:SettingsDialog.IsDisposed) {
        $script:SettingsDialog.Activate()
        return
    }
    Write-Log 'Settings opened.' 'Debug'

    $dlg = New-Object System.Windows.Forms.Form
    $script:SettingsDialog = $dlg
    $dlg.Text = "$($script:AppName) - Settings"
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    try { $dlg.Icon = $script:WindowIcon } catch { }
    $dlg.ClientSize = New-Object System.Drawing.Size(390, 462)

    $chkStartup = New-Object System.Windows.Forms.CheckBox
    $chkStartup.Text = 'Launch at Startup'
    $chkStartup.AutoSize = $true
    $chkStartup.Location = New-Object System.Drawing.Point(16, 16)
    $chkStartup.Checked = (Test-Startup)

    $chkAuto = New-Object System.Windows.Forms.CheckBox
    $chkAuto.Text = 'Check for updates at startup'
    $chkAuto.AutoSize = $true
    $chkAuto.Location = New-Object System.Drawing.Point(16, 46)
    $chkAuto.Text = 'Check for new versions at startup (notify only)'
    $chkAuto.Checked = [bool]$script:AppSettings.AutoCheckUpdates

    $chkAutoInst = New-Object System.Windows.Forms.CheckBox
    $chkAutoInst.Text = 'Install updates automatically'
    $chkAutoInst.AutoSize = $true
    $chkAutoInst.Location = New-Object System.Drawing.Point(40, 70)
    $chkAutoInst.Visible = $false
    $chkAutoInst.Checked = [bool]$script:AppSettings.AutoUpdate -and [bool]$script:AppSettings.AutoCheckUpdates
    $chkAutoInst.Enabled = $chkAuto.Checked

    $btnUpdate = New-Object System.Windows.Forms.Button
    $btnUpdate.Text = 'Check for updates...'
    $btnUpdate.Size = New-Object System.Drawing.Size(160, 28)
    $btnUpdate.Location = New-Object System.Drawing.Point(16, 104)

    $lblVer = New-Object System.Windows.Forms.Label
    $lblVer.Text = "Installed version: $($script:AppVersion)"
    $lblVer.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblVer.AutoSize = $false
    $lblVer.TextAlign = 'MiddleLeft'
    $lblVer.Size = New-Object System.Drawing.Size(190, 28)
    $lblVer.Location = New-Object System.Drawing.Point(188, 104)

    $chkNotify = New-Object System.Windows.Forms.CheckBox
    $chkNotify.Text = 'Show a notification when the active profile changes'
    $chkNotify.AutoSize = $true
    $chkNotify.Location = New-Object System.Drawing.Point(16, 144)
    $chkNotify.Checked = [bool]$script:AppSettings.ShowNotifications

    $chkIface = New-Object System.Windows.Forms.CheckBox
    $chkIface.Text = 'Fix joysticks hidden by a second interface on activation'
    $chkIface.AutoSize = $true
    $chkIface.Location = New-Object System.Drawing.Point(16, 170)
    $chkIface.Checked = [bool]$script:AppSettings.AutoFixInterfaces

    $chkCache = New-Object System.Windows.Forms.CheckBox
    $chkCache.Text = 'Cache compiled helpers for faster startup (hash-checked)'
    $chkCache.AutoSize = $true
    $chkCache.Location = New-Object System.Drawing.Point(16, 196)
    $chkCache.Checked = [bool]$script:AppSettings.CacheCompiledHelpers

    $chkSafety = New-Object System.Windows.Forms.CheckBox
    $chkSafety.Text = 'Extra profile check every 15 s while process events are active'
    $chkSafety.AutoSize = $true
    $chkSafety.Location = New-Object System.Drawing.Point(16, 222)
    $chkSafety.Checked = [bool]$script:AppSettings.SafetyCheck15s

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text = 'Logging:'
    $lblLog.AutoSize = $false
    $lblLog.TextAlign = 'MiddleLeft'
    $lblLog.Size = New-Object System.Drawing.Size(60, 24)
    $lblLog.Location = New-Object System.Drawing.Point(16, 294)

    $cmbLog = New-Object System.Windows.Forms.ComboBox
    $cmbLog.DropDownStyle = 'DropDownList'
    [void]$cmbLog.Items.AddRange(@('Disabled', 'Info', 'Debug'))
    $cmbLog.Size = New-Object System.Drawing.Size(120, 24)
    $cmbLog.Location = New-Object System.Drawing.Point(80, 294)

    $lblTheme = New-Object System.Windows.Forms.Label
    $lblTheme.Text = 'Theme:'
    $lblTheme.Size = New-Object System.Drawing.Size(60, 24)
    $lblTheme.Location = New-Object System.Drawing.Point(16, 260)
    $cmbTheme = New-Object System.Windows.Forms.ComboBox
    $cmbTheme.DropDownStyle = 'DropDownList'
    [void]$cmbTheme.Items.AddRange(@('Light', 'Dark', 'Match Windows'))
    $cmbTheme.Size = New-Object System.Drawing.Size(140, 24)
    $cmbTheme.Location = New-Object System.Drawing.Point(80, 257)
    $cmbTheme.SelectedIndex = switch ([string]$script:AppSettings.Theme) { 'Dark' { 1 } 'System' { 2 } default { 0 } }
    $script:ThemeAtOpen = [string]$script:AppSettings.Theme
    $idx = $cmbLog.Items.IndexOf([string]$script:AppSettings.LogLevel)
    $cmbLog.SelectedIndex = $(if ($idx -ge 0) { $idx } else { 1 })

    $lblLogHelp = New-Object System.Windows.Forms.Label
    $lblLogHelp.Text = "Disabled: no log is written.`nInfo: what the app does (profiles, devices, audio, mic hotkeys, updates).`nDebug: Info plus detailed diagnostics.`nLog file: $($script:LogPath)"
    $lblLogHelp.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblLogHelp.AutoSize = $false
    $lblLogHelp.Size = New-Object System.Drawing.Size(358, 76)
    $lblLogHelp.Location = New-Object System.Drawing.Point(16, 326)

    $btnFolder = New-Object System.Windows.Forms.Button
    $btnFolder.Text = 'Open config and logs folder'
    $btnFolder.Size = New-Object System.Drawing.Size(200, 28)
    $btnFolder.Location = New-Object System.Drawing.Point(16, 418)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Size = New-Object System.Drawing.Size(90, 28)
    $btnClose.Location = New-Object System.Drawing.Point(284, 418)
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnClose

    $dlg.Controls.AddRange(@($chkStartup, $chkAuto, $chkAutoInst, $btnUpdate, $lblVer, $chkNotify, $chkIface, $chkCache, $chkSafety, $lblTheme, $cmbTheme, $lblLog, $cmbLog, $lblLogHelp, $btnFolder, $btnClose))
    $tip = New-Object System.Windows.Forms.ToolTip
    $tip.AutoPopDelay = 20000; $tip.InitialDelay = 500; $tip.ShowAlways = $true
    $tip.SetToolTip($chkStartup, 'Starts the app (with admin rights) when you sign in to Windows, via a scheduled task.')
    $tip.SetToolTip($chkAuto, 'Looks up the latest version number on GitHub 15 seconds after the app starts and tells you if there is a newer one. Nothing is downloaded or installed.')
    $tip.SetToolTip($chkAutoInst, 'Installs a newer version automatically when one is found, then restarts the app.')
    $tip.SetToolTip($btnUpdate, 'Checks GitHub for a newer version now.')
    $tip.SetToolTip($chkNotify, 'Shows a tray notification whenever the active profile changes.')
    $tip.SetToolTip($chkIface, 'When a profile activates, re-registers controllers whose second interface (e.g. a dash''s lights) hides them from games.')
    $tip.SetToolTip($chkCache, 'Keeps the compiled C# helpers in the app folder (checked against SHA-256 hashes) so the app starts faster. Untick to compile in memory every start.')
    $tip.SetToolTip($chkSafety, 'With process events active, also re-checks profiles every 15 s in case Windows missed a program starting or stopping.')
    $tip.SetToolTip($cmbTheme, 'Light, dark, or follow the Windows app colour setting. The manager window redraws in the new theme when this window closes.')
    $cmbTheme.Add_SelectedIndexChanged({
        param($s, $e)
        $script:AppSettings.Theme = @('Light', 'Dark', 'System')[[Math]::Max(0, $s.SelectedIndex)]
        Save-Config
    })
    $tip.SetToolTip($cmbLog, 'Disabled: nothing is logged. Info: normal activity. Debug: everything, for troubleshooting.')
    $tip.SetToolTip($btnFolder, 'Opens the folder with the settings, log, backups and cache.')
    $tip.SetToolTip($btnClose, 'Closes this window. Changes are saved as you make them.')

    $chkStartup.Add_Click({
        try { Set-Startup $chkStartup.Checked }
        catch {
            $chkStartup.Checked = (Test-Startup)
            Write-Log "Startup toggle failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Failed to update the startup setting:`n$($_.Exception.Message)", $script:AppName)
        }
    })
    $chkAuto.Add_Click({
        $script:AppSettings.AutoCheckUpdates = $chkAuto.Checked
        # Automatic installation only makes sense while the startup check is on
        $chkAutoInst.Enabled = $chkAuto.Checked
        if (-not $chkAuto.Checked) { $chkAutoInst.Checked = $false; $script:AppSettings.AutoUpdate = $false }
        Save-Config
        Write-Log "Setting changed: check for updates at startup = $($chkAuto.Checked)"
    })
    $chkAutoInst.Add_Click({
        $script:AppSettings.AutoUpdate = $chkAutoInst.Checked
        Save-Config
        Write-Log "Setting changed: install updates automatically = $($chkAutoInst.Checked)"
    })
    $chkSafety.Add_Click({
        $script:AppSettings.SafetyCheck15s = $chkSafety.Checked
        Save-Config
        Write-Log "Setting changed: extra 15 s profile check = $($chkSafety.Checked)"
        if ($script:UI -and $script:UI.Ready) { Update-ManagerHeader }
    })
    $chkCache.Add_Click({
        $script:AppSettings.CacheCompiledHelpers = $chkCache.Checked
        Save-Config
        if (-not $chkCache.Checked) {
            try { Get-ChildItem -LiteralPath $script:TypeCacheDir -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue } catch { }
        }
        Write-Log "Setting changed: cache compiled helpers = $($chkCache.Checked) (takes effect at next start)"
    })
    $chkIface.Add_Click({
        $script:AppSettings.AutoFixInterfaces = $chkIface.Checked
        Save-Config
        Write-Log "Setting changed: fix joysticks hidden by a second interface = $($chkIface.Checked)"
    })
    $chkNotify.Add_Click({
        $script:AppSettings.ShowNotifications = $chkNotify.Checked
        Save-Config
        Write-Log "Setting changed: profile change notifications = $($chkNotify.Checked)"
    })
    $btnUpdate.Add_Click({ Check-ForUpdate $false })
    $btnFolder.Add_Click({
        try {
            if (-not (Test-Path -LiteralPath $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }
            Save-Config   # make sure profiles_config.json exists before the folder opens
            Write-Log "Opening $($script:AppDir) in Explorer." 'Debug'
            if (Test-Path -LiteralPath $script:ConfigPath) {
                Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $script:ConfigPath)
            } else {
                Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:AppDir)
            }
        } catch {
            Write-Log "Could not open the folder: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Could not open the folder:`n$($_.Exception.Message)", $script:AppName)
        }
    })
    $cmbLog.Add_SelectedIndexChanged({
        $new = [string]$cmbLog.SelectedItem
        if (-not $new -or $new -eq [string]$script:AppSettings.LogLevel) { return }
        Write-Log "Log level changing from $($script:AppSettings.LogLevel) to $new."
        $script:AppSettings.LogLevel = $new
        Set-LogLevel $new
        Save-Config
        Write-Log "Log level is now $new."
        if ($script:UI -and $script:UI.LogLevel) { $script:UI.LogLevel.SelectedItem = $new }
    })

    try { Set-ModernStyle $dlg } catch { }
    [void]$dlg.ShowDialog()
    $dlg.Dispose()
    if ([string]$script:AppSettings.Theme -ne $script:ThemeAtOpen) { Invoke-ThemeChange ([string]$script:AppSettings.Theme) }
    $script:SettingsDialog = $null
}

# ---------- System Tray Icon & Menu ----------
function Convert-BitmapToIcon([System.Drawing.Bitmap]$SourceBmp, [int]$Size = 32) {
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.SmoothingMode = 'HighQuality'
    $g.PixelOffsetMode = 'HighQuality'
    $g.DrawImage($SourceBmp, 0, 0, $Size, $Size)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Information

# Tray icon: a custom RigSwitch.png / RigSwitch.ico next to the script, else the built-in icon
$iconLoaded = $false
$traySize = [Math]::Max(16, [System.Windows.Forms.SystemInformation]::SmallIconSize.Width)
if (Test-Path -LiteralPath $script:BaseIconPng) {
    try {
        $src = New-Object System.Drawing.Bitmap($script:BaseIconPng)
        $script:Tray.Icon = Convert-BitmapToIcon $src $traySize
        $src.Dispose()
        $iconLoaded = $true
    } catch { }
}
if (-not $iconLoaded) {
    try {
        $icoBytes = if (Test-Path -LiteralPath $script:BaseIconIco) { [System.IO.File]::ReadAllBytes($script:BaseIconIco) } else { [Convert]::FromBase64String($script:EmbeddedIcoBase64) }
        $src = Get-IcoFrameBitmap $icoBytes $traySize
        $script:Tray.Icon = Convert-BitmapToIcon $src $traySize
        $src.Dispose()
        $iconLoaded = $true
    } catch { }
}

function Update-Tooltip {
    $status = if ($script:IsPaused) {
        'Paused'
    } elseif ($script:ManualOverrideName) {
        "Manual: $($script:ManualOverrideName)"
    } elseif ($script:ActiveProfileName) {
        "Active: $($script:ActiveProfileName)"
    } else {
        'Idle'
    }
    $text = "Controller Monitor - $status"
    if ($script:PttActive) {
        $micState = '?'
        try { $micState = if ([PushToTalk]::IsMicOpen) { 'LIVE' } else { 'MUTED' } } catch { }
        $text += " | Mic: $micState"
    }
    if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
    $script:Tray.Text = $text
    if ($script:UI -and $script:UI.Ready -and -not $script:UI.Form.IsDisposed -and $script:UI.Form.Visible) { Update-ManagerHeader }
}

$script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:Tray.ContextMenuStrip = $script:Menu

# Tray > Displays: apply a saved layout, switch single monitors on/off, set the primary
# The saved layout that matches the monitors right now and has windows saved
function Get-CurrentWindowLayout([string]$Signature = '') {
    if (-not $script:DisplayOk) { return $null }
    $sig = if ($Signature) { $Signature } else { Get-DisplaySignature }
    return @($script:DisplayLayouts | Where-Object { $_.Signature -eq $sig -and @($_.Windows | Where-Object { $_ -and $_.Include }).Count } | Select-Object -First 1)[0]
}

# Tray > Move windows now: puts the saved windows of the current layout in place (and opens ticked apps if the layout says so)
function Invoke-MoveWindowsNow {
    $l = Get-CurrentWindowLayout
    if (-not $l) {
        try { $script:Tray.ShowBalloonTip(4000, $script:AppName, 'No saved windows for the monitors as they are now. Save windows with a layout on the Displays page.', [System.Windows.Forms.ToolTipIcon]::Info) } catch { }
        return
    }
    Write-Log "Move windows now: layout '$($l.Name)'."
    Start-WindowRestore ([pscustomobject]@{ Name = $l.Name; Windows = $l.Windows; RestoreWindows = $true; OpenMissing = $l.OpenMissing })
}

function Fill-DisplayTrayMenu($Parent) {
    $Parent.DropDownItems.Clear()
    $mons = @(Get-Monitors | Sort-Object @{ Expression = { -not $_.Active } }, X, Y, Name)
    $sig = Get-DisplaySignature $mons

    $hdr = New-Object System.Windows.Forms.ToolStripMenuItem('Layouts'); $hdr.Enabled = $false
    [void]$Parent.DropDownItems.Add($hdr)
    if ($script:DisplayLayouts.Count -eq 0) {
        $none = New-Object System.Windows.Forms.ToolStripMenuItem('   (none saved yet)'); $none.Enabled = $false
        [void]$Parent.DropDownItems.Add($none)
    }
    foreach ($l in $script:DisplayLayouts) {
        $tags = @()
        if ($script:AppSettings.DefaultDisplayLayout -eq $l.Name) { $tags += 'default' }
        $users = @($script:Profiles | Where-Object { $_.DisplayLayout -eq $l.Name } | ForEach-Object { $_.Name })
        if ($users.Count) { $tags += ($users -join ', ') }
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem("$($l.Name)$(if ($tags.Count) { "   ($($tags -join '; '))" })")
        $mi.Checked = ($l.Signature -eq $sig)
        $mi.ToolTipText = [string]$l.Summary
        $mi.Tag = $l
        $mi.Add_Click({
            param($s, $e)
            $script:DispApplyLayout = $s.Tag
            Invoke-DisplayChange { if (Invoke-DisplayLayout $script:DispApplyLayout -Manual) { 0 } else { -1 } } "Layout '$($s.Tag.Name)' applied."
        })
        [void]$Parent.DropDownItems.Add($mi)
    }
    $curL = Get-CurrentWindowLayout $sig
    if ($curL) {
        $miW = New-Object System.Windows.Forms.ToolStripMenuItem("Move windows now ('$($curL.Name)')")
        $miW.ToolTipText = 'Moves open windows back to where they were saved for this layout.'
        $miW.Add_Click({ Invoke-MoveWindowsNow })
        [void]$Parent.DropDownItems.Add($miW)
    }
    [void]$Parent.DropDownItems.Add('-')

    # Monitors: tick = on; click to switch
    $miMon = New-Object System.Windows.Forms.ToolStripMenuItem('Monitors on / off')
    foreach ($m in $mons) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem("$($m.Name)$(if ($m.Active) { "   $($m.Width)x$($m.Height) $([Math]::Round($m.Hz)) Hz" })$(if ($m.Primary) { '   (primary)' })")
        $mi.Checked = $m.Active
        $mi.Enabled = -not ($m.Active -and @($mons | Where-Object { $_.Active }).Count -le 1)   # the last monitor can't be turned off
        $mi.Tag = $m
        $mi.Add_Click({
            param($s, $e)
            $m = $s.Tag
            Invoke-DisplayChange { [RigSwitchDisplay.Displays]::SetActive($m.AdapterLow, $m.AdapterHigh, $m.TargetId, (-not $m.Active)) } "$(if ($m.Active) { 'Turned off' } else { 'Turned on' }) $($m.Name)."
        })
        [void]$miMon.DropDownItems.Add($mi)
    }
    if ($mons.Count -eq 0) { $miMon.Enabled = $false }
    [void]$Parent.DropDownItems.Add($miMon)

    $miPri = New-Object System.Windows.Forms.ToolStripMenuItem('Primary monitor')
    foreach ($m in @($mons | Where-Object { $_.Active })) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem([string]$m.Name)
        $mi.Checked = $m.Primary
        $mi.Tag = $m
        $mi.Add_Click({
            param($s, $e)
            $m = $s.Tag
            if ($m.Primary) { return }
            Invoke-DisplayChange { [RigSwitchDisplay.Displays]::SetPrimary($m.AdapterLow, $m.AdapterHigh, $m.TargetId) } "$($m.Name) is now the primary monitor."
        })
        [void]$miPri.DropDownItems.Add($mi)
    }
    if ($miPri.DropDownItems.Count -lt 2) { $miPri.Enabled = $false }
    [void]$Parent.DropDownItems.Add($miPri)

    # Default layout when no profile is active
    $miDef = New-Object System.Windows.Forms.ToolStripMenuItem('When no profile is active')
    foreach ($n in @('') + @($script:DisplayLayouts | ForEach-Object { [string]$_.Name })) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem($(if ($n) { $n } else { "Don't change" }))
        $mi.Checked = ([string]$script:AppSettings.DefaultDisplayLayout -eq $n)
        $mi.Tag = $n
        $mi.Add_Click({
            param($s, $e)
            $script:AppSettings.DefaultDisplayLayout = [string]$s.Tag
            Save-Config
            Write-Log "Default display layout: $(if ($s.Tag) { $s.Tag } else { 'none' }) (tray)."
            if (-not $script:ActiveProfileName) { try { Set-DisplayForProfile $null } catch { } }
            if ($script:UI -and $script:UI.Ready) { Fill-DisplayLayouts }
        })
        [void]$miDef.DropDownItems.Add($mi)
    }
    [void]$Parent.DropDownItems.Add($miDef)
    [void]$Parent.DropDownItems.Add('-')

    # Time to confirm a change before it's undone (longer when the other screens are at another rig)
    $cur = [int]$script:AppSettings.DisplayRevertSec
    $miRev = New-Object System.Windows.Forms.ToolStripMenuItem("Undo a change after: $(Format-Countdown $cur)")
    foreach ($sec in @(15, 30, 60, 120, 300)) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem((Format-Countdown $sec))
        $mi.Checked = ($cur -eq $sec)
        $mi.Tag = $sec
        $mi.Add_Click({
            param($s, $e)
            $script:AppSettings.DisplayRevertSec = [int]$s.Tag
            Save-Config
            if ($script:UI -and $script:UI.Ready -and $script:UI.DispRevert) { $script:UI.DispRevert.Value = [int]$s.Tag; Update-DisplayNote }
        })
        [void]$miRev.DropDownItems.Add($mi)
    }
    [void]$Parent.DropDownItems.Add($miRev)
    $miSave = New-Object System.Windows.Forms.ToolStripMenuItem('Save current layout as...')
    $miSave.Add_Click({
        $name = ([string][Microsoft.VisualBasic.Interaction]::InputBox('Name for this display layout (e.g. Desk, Racing rig, VR):', $script:AppName, '')).Trim()
        if (-not $name -or $name -eq '(keep)') { return }
        if ((Find-DisplayLayout $name) -and -not (Confirm-Action 'Replace layout' "Replace the saved layout '$name' with the current one?")) { return }
        [void](Save-CurrentDisplayLayout $name)
        if ($script:UI -and $script:UI.Ready) { Fill-DisplayLayouts }
    })
    [void]$Parent.DropDownItems.Add($miSave)
    $miPage = New-Object System.Windows.Forms.ToolStripMenuItem('Display settings in RigSwitch...')
    $miPage.Add_Click({ Show-Manager 'Disp' })
    [void]$Parent.DropDownItems.Add($miPage)
    $miWin = New-Object System.Windows.Forms.ToolStripMenuItem('Windows display settings...')
    $miWin.Add_Click({ try { Start-Process 'ms-settings:display' } catch { } })
    [void]$Parent.DropDownItems.Add($miWin)
}

function Exit-RigSwitch([string]$Reason = 'Exiting Tray Application...') {
        Write-Log $Reason
        $script:Exiting = $true
        $script:Timer.Stop()
        try { $script:BgTimer.Stop() } catch { }
        try { if ($script:UI) { Stop-JoyTest; $script:UI.LogTimer.Stop(); $script:UI.Form.Close() } } catch { }
        Save-Config
        try { $script:MicStateTimer.Stop() } catch { }
        try { if ($script:UpdateTimer) { $script:UpdateTimer.Stop() } } catch { }
        Apply-ProfileState -TargetProfileName ''
        try { [PushToTalk]::Shutdown() } catch { }
        $script:Tray.Visible = $false
        $script:Tray.Dispose()
        [System.Windows.Forms.Application]::Exit()
}

function New-ManualProfileItem($Prof) {
    $pName = $Prof.Name
    $miManual = New-Object System.Windows.Forms.ToolStripMenuItem("Enable '$pName' Profile (Manual)")
    $miManual.Checked = ($script:ManualOverrideName -eq $pName)
    $miManual.Tag = $pName
    $miManual.Add_Click({
        param($sender, $e)
        $clickedName = [string]$sender.Tag
        if ($script:ManualOverrideName -eq $clickedName) {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$clickedName'."
            Check-Pollers
            Rebuild-ContextMenu
        } else {
            $script:ManualOverrideName = $clickedName
            Write-Log "Manual override enabled for '$clickedName'."
            Apply-ProfileState -TargetProfileName $clickedName -ForceReapply $true
        }
        Update-Tooltip
    })
    return $miManual
}

# Tray > Manage Profiles > <profile>: just the name; the actions are in its flyout
function New-ManageProfileItem($pObj) {
    $pSub = New-Object System.Windows.Forms.ToolStripMenuItem([string]$pObj.Name)

    # Select / Modify Controllers via Picker
    $miPickDevs = New-Object System.Windows.Forms.ToolStripMenuItem('Select Controllers for This Profile...')
    $miPickDevs.Tag = $pObj
    $miPickDevs.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $picked = Show-ControllerPickerDialog -ProfileName $target.Name -PreselectedIds $target.DeviceIds
        if ($null -ne $picked) {
            $target.DeviceIds = @($picked)
            Save-Config
            Rebuild-ContextMenu
            Write-Log "Updated '$($target.Name)' with $($picked.Count) controller(s)."
            if ($script:ActiveProfileName -eq $target.Name) {
                Apply-ProfileState -TargetProfileName $target.Name -ForceReapply $true
            }
        }
    })

    # Set Audio Devices for this profile
    $miAudio = New-Object System.Windows.Forms.ToolStripMenuItem('Set Audio Devices for This Profile...')
    $miAudio.Tag = $pObj
    $miAudio.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $res = Show-AudioPickerDialog -Title "Audio Devices - $($target.Name)" `
            -PromptText "Choose the audio devices Windows should use while '$($target.Name)' is active. '(Use main default)' falls back to the main default audio setting." `
            -NoneLabel '(Use main default)' `
            -CurrentOutputId $target.AudioOutputId -CurrentOutputName $target.AudioOutputName `
            -CurrentInputId $target.AudioInputId -CurrentInputName $target.AudioInputName
        if ($null -ne $res) {
            $target.AudioOutputId   = $res.OutputId
            $target.AudioOutputName = $res.OutputName
            $target.AudioInputId    = $res.InputId
            $target.AudioInputName  = $res.InputName
            Save-Config
            Rebuild-ContextMenu
            Write-Log "Updated audio devices for '$($target.Name)' (Output: '$($res.OutputName)', Input: '$($res.InputName)')."
            if ($script:ActiveProfileName -eq $target.Name) {
                Apply-ProfileState -TargetProfileName $target.Name -ForceReapply $true
            }
        }
    })

    # Push-to-talk for this profile
    $miPttProf = New-Object System.Windows.Forms.ToolStripMenuItem('Set Mic Hotkeys (PTT / PTM / Toggle) for This Profile...')
    $miPttProf.Tag = $pObj
    $miPttProf.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $res = Show-PttSettingsDialog -Title "Mic Hotkeys - $($target.Name)" -Current $target.Ptt -IsProfile $true -ProfileName $target.Name
        if ($null -ne $res) {
            if ($target.PSObject.Properties['Ptt']) { $target.Ptt = $res }
            else { $target | Add-Member -NotePropertyName Ptt -NotePropertyValue $res }
            Save-Config
            Write-Log "Updated mic hotkeys for '$($target.Name)' (Mode: $($res.Mode), HotkeyMode: $($res.HotkeyMode), Inputs: $(@($res.Inputs).Count), Hotkeys: $(@($res.Hotkeys).Count), Delay: $($res.DelayMs) ms)."
            Update-PttEngine
            Update-Tooltip
            Rebuild-ContextMenu
        }
    })

    # Add Trigger Exes
    $miAddTrig = New-Object System.Windows.Forms.ToolStripMenuItem('Add Trigger Executables (.exe)...')
    $miAddTrig.Tag = $pObj
    $miAddTrig.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $files = Select-MultipleExes "Add Trigger Executables for '$($target.Name)'"
        if ($files.Count -gt 0) {
            $merged = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($existing in $target.TriggerExes) { if ($existing) { [void]$merged.Add($existing) } }
            foreach ($f in $files) { [void]$merged.Add($f) }
            $target.TriggerExes = @($merged)
            Save-Config
            Rebuild-ContextMenu
            Write-Log "Added trigger executable(s) to '$($target.Name)'."
        }
    })

    # Remove Trigger Exes
    $miRemTrig = New-Object System.Windows.Forms.ToolStripMenuItem('Remove Trigger Executables...')
    $miRemTrig.Tag = $pObj
    $miRemTrig.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $remaining = Show-RemoveItemsDialog -Title "Remove Trigger Executables - $($target.Name)" -PromptText "Check the trigger executables you want to remove:" -Items $target.TriggerExes
        if ($null -ne $remaining) {
            $target.TriggerExes = @($remaining)
            Save-Config
            Rebuild-ContextMenu
            Write-Log "Updated trigger executables for '$($target.Name)'."
        }
    })

    # Add Secondary Apps
    $miAddSec = New-Object System.Windows.Forms.ToolStripMenuItem('Add Secondary Apps to Launch (.exe)...')
    $miAddSec.Tag = $pObj
    $miAddSec.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $files = Select-MultipleExes "Add Secondary Applications to Launch for '$($target.Name)'"
        if ($files.Count -gt 0) {
            $merged = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($existing in $target.SecondaryExes) { if ($existing) { [void]$merged.Add($existing) } }
            foreach ($f in $files) { [void]$merged.Add($f) }
            $target.SecondaryExes = @($merged)
            Save-Config
            Rebuild-ContextMenu
            Write-Log "Added secondary app(s) to '$($target.Name)'."
        }
    })

    # Remove Secondary Apps
    $miRemSec = New-Object System.Windows.Forms.ToolStripMenuItem('Remove Secondary Apps...')
    $miRemSec.Tag = $pObj
    $miRemSec.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $remaining = Show-RemoveItemsDialog -Title "Remove Secondary Apps - $($target.Name)" -PromptText "Check the secondary applications you want to remove:" -Items $target.SecondaryExes
        if ($null -ne $remaining) {
            $target.SecondaryExes = @($remaining)
            Save-Config
            Rebuild-ContextMenu
            Write-Log "Updated secondary apps for '$($target.Name)'."
        }
    })

    # Delete Profile
    $miDelProf = New-Object System.Windows.Forms.ToolStripMenuItem("Delete '$($pObj.Name)' Profile")
    $miDelProf.Tag = $pObj
    $miDelProf.Add_Click({
        param($sender, $e)
        $target = $sender.Tag
        $confirm = [System.Windows.Forms.MessageBox]::Show(
            "Are you sure you want to delete the '$($target.Name)' profile?",
            'Delete Profile',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        if ($confirm -eq [System.Windows.Forms.DialogResult]::Yes) {
            if ($script:ManualOverrideName -eq $target.Name) { $script:ManualOverrideName = '' }
            if ($script:ActiveProfileName -eq $target.Name) {
                Apply-ProfileState -TargetProfileName ''
            }
            [void]$script:Profiles.Remove($target)
            Save-Config
            Rebuild-ContextMenu
            Update-Tooltip
            Write-Log "Deleted profile '$($target.Name)'."
        }
    })

    [void]$pSub.DropDownItems.Add($miPickDevs)
    [void]$pSub.DropDownItems.Add($miAudio)
    [void]$pSub.DropDownItems.Add($miPttProf)
    [void]$pSub.DropDownItems.Add('-')
    [void]$pSub.DropDownItems.Add($miAddTrig)
    [void]$pSub.DropDownItems.Add($miRemTrig)
    [void]$pSub.DropDownItems.Add('-')
    [void]$pSub.DropDownItems.Add($miAddSec)
    [void]$pSub.DropDownItems.Add($miRemSec)
    [void]$pSub.DropDownItems.Add('-')
    [void]$pSub.DropDownItems.Add($miDelProf)

    # Settings that come from the profile's category are changed on the category
    $fromCat = '  (set by category)'
    if (Test-ProfileInherits $pObj 'Controllers') { $miPickDevs.Enabled = $false; $miPickDevs.Text += $fromCat }
    if (Test-ProfileInherits $pObj 'Audio') { foreach ($x in @($miAudio, $miPttProf)) { $x.Enabled = $false; $x.Text += $fromCat } }
    if (Test-ProfileInherits $pObj 'Apps') { foreach ($x in @($miAddSec, $miRemSec)) { $x.Enabled = $false; $x.Text += $fromCat } }
    return $pSub
}

function Rebuild-ContextMenu {
    $script:Menu.Items.Clear()

    $miOpen = New-Object System.Windows.Forms.ToolStripMenuItem('Open RigSwitch...')
    $miOpen.Font = New-Object System.Drawing.Font($miOpen.Font, [System.Drawing.FontStyle]::Bold)
    $miOpen.Add_Click({ Show-Manager })
    [void]$script:Menu.Items.Add($miOpen)
    [void]$script:Menu.Items.Add('-')

    # 1. Standalone On-Demand Manual Profile Toggles
    if ($script:Profiles.Count -eq 0) {
        $miEmpty = New-Object System.Windows.Forms.ToolStripMenuItem('(No Profiles Created Yet)')
        $miEmpty.Enabled = $false
        [void]$script:Menu.Items.Add($miEmpty)
    } else {
        foreach ($grp in @(Get-ProfileGroups)) {
            if ($grp.Category) {
                $miCat = New-Object System.Windows.Forms.ToolStripMenuItem([string]$grp.Category.Name)
                $miCat.Checked = [bool](@($grp.Profiles | Where-Object { $script:ManualOverrideName -and $_.Name -eq $script:ManualOverrideName }).Count)
                foreach ($prof in $grp.Profiles) { [void]$miCat.DropDownItems.Add((New-ManualProfileItem $prof)) }
                if (@($grp.Profiles).Count -eq 0) { $none = New-Object System.Windows.Forms.ToolStripMenuItem('(no profiles yet)'); $none.Enabled = $false; [void]$miCat.DropDownItems.Add($none) }
                [void]$script:Menu.Items.Add($miCat)
            } else {
                foreach ($prof in $grp.Profiles) { [void]$script:Menu.Items.Add((New-ManualProfileItem $prof)) }
            }
        }
    }

    [void]$script:Menu.Items.Add('-')

    # Displays flyout: saved layouts, monitors on/off, primary (filled each time it opens, so it's always current)
    if ($script:DisplayOk) {
        $miDisp = New-Object System.Windows.Forms.ToolStripMenuItem('Displays')
        [void]$miDisp.DropDownItems.Add('(loading)')
        $miDisp.Add_DropDownOpening({ param($s, $e) Fill-DisplayTrayMenu $s })
        [void]$script:Menu.Items.Add($miDisp)
        # Shown only while the current layout has saved windows (checked each time the menu opens)
        $miMoveWin = New-Object System.Windows.Forms.ToolStripMenuItem('Move windows now')
        $miMoveWin.ToolTipText = 'Moves open windows to where they were saved for the current display layout.'
        $miMoveWin.Visible = $false
        $miMoveWin.Add_Click({ Invoke-MoveWindowsNow })
        $script:MoveWindowsItem = $miMoveWin
        [void]$script:Menu.Items.Add($miMoveWin)
        if (-not $script:MoveWindowsHooked) {
            $script:MoveWindowsHooked = $true
            $script:Menu.Add_Opening({
                $mi = $script:MoveWindowsItem
                if (-not $mi) { return }
                $l = $null
                try { $l = Get-CurrentWindowLayout } catch { }
                $mi.Visible = [bool]$l
                if ($l) { $mi.Text = "Move windows now ('$($l.Name)')" }
            })
        }
        [void]$script:Menu.Items.Add('-')
    }

    # 2. Create New Profile Action
    $miNewProfile = New-Object System.Windows.Forms.ToolStripMenuItem('+ Create New Profile...')
    $miNewProfile.Add_Click({ New-CustomProfileWizard })
    [void]$script:Menu.Items.Add($miNewProfile)

    # 3. Manage Existing Profiles Submenu
    $miManage = New-Object System.Windows.Forms.ToolStripMenuItem('Manage Profiles')
    if ($script:Profiles.Count -eq 0 -and $script:Categories.Count -eq 0) {
        $miManage.Enabled = $false
    } else {
        foreach ($grp in @(Get-ProfileGroups)) {
            if ($grp.Category) {
                $miCat = New-Object System.Windows.Forms.ToolStripMenuItem([string]$grp.Category.Name)
                $miCs = New-Object System.Windows.Forms.ToolStripMenuItem('Category settings...')
                $miCs.Tag = $grp.Category
                $miCs.Add_Click({ param($sender, $e) Show-CategoryInManager $sender.Tag })
                [void]$miCat.DropDownItems.Add($miCs)
                [void]$miCat.DropDownItems.Add('-')
                foreach ($prof in $grp.Profiles) { [void]$miCat.DropDownItems.Add((New-ManageProfileItem $prof)) }
                if (@($grp.Profiles).Count -eq 0) { $none = New-Object System.Windows.Forms.ToolStripMenuItem('(no profiles yet)'); $none.Enabled = $false; [void]$miCat.DropDownItems.Add($none) }
                [void]$miManage.DropDownItems.Add($miCat)
            } else {
                foreach ($prof in $grp.Profiles) { [void]$miManage.DropDownItems.Add((New-ManageProfileItem $prof)) }
            }
        }
    }
    [void]$script:Menu.Items.Add($miManage)

    # Main default audio devices (used when no trigger exe is running and no profile is active)
    $miMainAudio = New-Object System.Windows.Forms.ToolStripMenuItem('Main Default Audio Devices...')
    $miMainAudio.Add_Click({
        param($sender, $e)
        $res = Show-AudioPickerDialog -Title 'Main Default Audio Devices' `
            -PromptText "Windows returns to these default devices whenever no trigger executable is running and no profile is active. Choose '(Don't change)' to leave that device type alone." `
            -NoneLabel "(Don't change)" `
            -CurrentOutputId $script:DefaultAudio.OutputId -CurrentOutputName $script:DefaultAudio.OutputName `
            -CurrentInputId $script:DefaultAudio.InputId -CurrentInputName $script:DefaultAudio.InputName
        if ($null -ne $res) {
            $script:DefaultAudio.OutputId   = $res.OutputId
            $script:DefaultAudio.OutputName = $res.OutputName
            $script:DefaultAudio.InputId    = $res.InputId
            $script:DefaultAudio.InputName  = $res.InputName
            Save-Config
            Write-Log "Updated main default audio (Output: '$($res.OutputName)', Input: '$($res.InputName)')."
            $activeObj = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
            Set-AudioForProfile $activeObj
        }
    })
    [void]$script:Menu.Items.Add($miMainAudio)

    # Push-to-talk submenu
    $miPtt = New-Object System.Windows.Forms.ToolStripMenuItem('Mic Hotkeys')

    $miPttStatus = New-Object System.Windows.Forms.ToolStripMenuItem("Status: $($script:PttStatus)")
    $miPttStatus.Enabled = $false

    $miPttGlobal = New-Object System.Windows.Forms.ToolStripMenuItem('Global Mic Hotkey Settings...')
    $miPttGlobal.Add_Click({
        param($sender, $e)
        $res = Show-PttSettingsDialog -Title 'Global Mic Hotkey Settings' -Current $script:GlobalPtt -IsProfile $false
        if ($null -ne $res) {
            $script:GlobalPtt = $res
            Save-Config
            Write-Log "Updated global mic hotkeys (Enabled: $($res.Enabled), HotkeyMode: $($res.HotkeyMode), Inputs: $(@($res.Inputs).Count), Hotkeys: $(@($res.Hotkeys).Count), Delay: $($res.DelayMs) ms)."
            Update-PttEngine
            Update-Tooltip
            Rebuild-ContextMenu
        }
    })

    $miPttSuspend = New-Object System.Windows.Forms.ToolStripMenuItem('Suspend Mic Hotkeys (unmute inputs)')
    $miPttSuspend.CheckOnClick = $true
    $miPttSuspend.Checked = $script:PttSuspended
    $miPttSuspend.Add_Click({
        param($sender, $e)
        $script:PttSuspended = $sender.Checked
        Write-Log $(if ($script:PttSuspended) { 'Mic hotkeys suspended by user.' } else { 'Mic hotkeys resumed by user.' })
        Update-PttEngine
        Update-Tooltip
        Rebuild-ContextMenu
    })

    [void]$miPtt.DropDownItems.Add($miPttStatus)
    [void]$miPtt.DropDownItems.Add('-')
    [void]$miPtt.DropDownItems.Add($miPttGlobal)
    [void]$miPtt.DropDownItems.Add($miPttSuspend)
    [void]$script:Menu.Items.Add($miPtt)

    [void]$script:Menu.Items.Add('-')

    # 4. Standard System Tray Controls
    $miPause = New-Object System.Windows.Forms.ToolStripMenuItem('Pause Poller')
    $miPause.CheckOnClick = $true
    $miPause.Checked = $script:IsPaused
    $miPause.Add_Click({
        param($sender, $e)
        $script:IsPaused = $sender.Checked
        Update-Tooltip
        Write-Log $(if ($script:IsPaused) { 'Polling paused by user.' } else { 'Polling resumed by user.' })
    })

    $miSettings = New-Object System.Windows.Forms.ToolStripMenuItem('Settings...')
    $miSettings.Add_Click({ try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } })

    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
    $miExit.Add_Click({ Exit-RigSwitch })

    [void]$script:Menu.Items.Add($miPause)
    [void]$script:Menu.Items.Add($miSettings)
    [void]$script:Menu.Items.Add('-')
    [void]$script:Menu.Items.Add($miExit)

    if ($script:UI -and $script:UI.Ready -and -not $script:UI.Form.IsDisposed -and $script:UI.Form.Visible) { Refresh-ProfileList }
}

# =====================================================================================================
#  MANAGER WINDOW
#  Every control lives in $script:UI, because WinForms event handlers run after the building function
#  has returned and can only reach script-scope variables.
# =====================================================================================================
$script:UI = $null
$script:DeviceCache = $null       # last controller scan (array of device objects)
$script:Exiting = $false

# RigSwitch palette, taken from the icon: kelly green (#4CBB17) into black
$script:Theme = @{
    Grad1       = [System.Drawing.Color]::FromArgb(76, 187, 23)    # header gradient, left (kelly green)
    Grad2       = [System.Drawing.Color]::FromArgb(12, 12, 12)     # header gradient, right (black)
    Header      = [System.Drawing.Color]::FromArgb(17, 24, 17)      # dark text
    HeaderSub   = [System.Drawing.Color]::FromArgb(214, 236, 204)
    Text        = [System.Drawing.Color]::FromArgb(26, 32, 26)
    Accent      = [System.Drawing.Color]::FromArgb(46, 125, 14)     # primary buttons, highlights
    AccentHover = [System.Drawing.Color]::FromArgb(40, 112, 12)
    AccentDown  = [System.Drawing.Color]::FromArgb(33, 94, 10)
    Accent2     = [System.Drawing.Color]::FromArgb(76, 187, 23)    # kelly green: selection bars
    Accent2Text = [System.Drawing.Color]::FromArgb(40, 112, 12)
    AccentBg    = [System.Drawing.Color]::FromArgb(232, 246, 225)   # selected rows / nav item
    Hover       = [System.Drawing.Color]::FromArgb(241, 247, 238)
    Border      = [System.Drawing.Color]::FromArgb(214, 220, 211)
    Side        = [System.Drawing.Color]::FromArgb(246, 248, 245)   # sidebar
    Ok          = [System.Drawing.Color]::FromArgb(21, 128, 61)
    Warn        = [System.Drawing.Color]::FromArgb(180, 83, 9)
    Bad         = [System.Drawing.Color]::FromArgb(220, 38, 38)
    Muted       = [System.Drawing.Color]::FromArgb(100, 110, 100)
    Page        = [System.Drawing.Color]::FromArgb(255, 255, 255)
}

# Dark palette: the same green identity on near-black backgrounds
$script:ThemeLight = $script:Theme.Clone()
$script:ThemeLight.Surface = [System.Drawing.Color]::White
$script:ThemeLight.HeaderBtn = [System.Drawing.Color]::White
$script:ThemeLight.HeaderBtnText = [System.Drawing.Color]::FromArgb(33, 94, 10)
$script:ThemeLight.HeaderBtnHover = [System.Drawing.Color]::FromArgb(232, 246, 225)
$script:ThemeDark = @{
    Grad1          = [System.Drawing.Color]::FromArgb(52, 140, 18)
    Grad2          = [System.Drawing.Color]::FromArgb(0, 0, 0)
    Header         = [System.Drawing.Color]::FromArgb(232, 236, 232)
    HeaderSub      = [System.Drawing.Color]::FromArgb(190, 222, 176)
    Text           = [System.Drawing.Color]::FromArgb(232, 236, 232)
    Accent         = [System.Drawing.Color]::FromArgb(46, 125, 14)
    AccentHover    = [System.Drawing.Color]::FromArgb(61, 153, 18)
    AccentDown     = [System.Drawing.Color]::FromArgb(33, 94, 10)
    Accent2        = [System.Drawing.Color]::FromArgb(76, 187, 23)
    Accent2Text    = [System.Drawing.Color]::FromArgb(134, 239, 90)
    AccentBg       = [System.Drawing.Color]::FromArgb(27, 56, 18)
    Hover          = [System.Drawing.Color]::FromArgb(38, 40, 38)
    Border         = [System.Drawing.Color]::FromArgb(52, 56, 52)
    Side           = [System.Drawing.Color]::FromArgb(12, 12, 12)
    Ok             = [System.Drawing.Color]::FromArgb(22, 163, 74)
    Warn           = [System.Drawing.Color]::FromArgb(217, 119, 6)
    Bad            = [System.Drawing.Color]::FromArgb(220, 38, 38)
    Muted          = [System.Drawing.Color]::FromArgb(160, 166, 160)
    Page           = [System.Drawing.Color]::FromArgb(20, 20, 20)
    Surface        = [System.Drawing.Color]::FromArgb(30, 31, 30)
    HeaderBtn      = [System.Drawing.Color]::FromArgb(30, 31, 30)
    HeaderBtnText  = [System.Drawing.Color]::FromArgb(232, 236, 232)
    HeaderBtnHover = [System.Drawing.Color]::FromArgb(48, 52, 48)
}
$script:IsDark = $false

# Small native helpers for a dark title bar and dark scrollbars (Windows 10 1809+ / Windows 11)
$script:DarkUiSource = @'
using System;
using System.Runtime.InteropServices;
namespace RigSwitchUi
{
    public static class DarkUi
    {
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] static extern int SetWindowTheme(IntPtr hwnd, string app, string idList);
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr w, IntPtr l);

        public static void TitleBar(IntPtr hwnd, bool dark)
        {
            int v = dark ? 1 : 0;
            if (DwmSetWindowAttribute(hwnd, 20, ref v, 4) != 0) DwmSetWindowAttribute(hwnd, 19, ref v, 4);
        }
        public static void Theme(IntPtr hwnd, string name) { SetWindowTheme(hwnd, name, null); }
        public static void ListViewHeader(IntPtr listView, string name)
        {
            IntPtr h = SendMessage(listView, 0x101F, IntPtr.Zero, IntPtr.Zero);   // LVM_GETHEADER
            if (h != IntPtr.Zero) SetWindowTheme(h, name, null);
        }
    }

    // Windows keyboard and mouse settings (SystemParametersInfo)
    public static class InputSettings
    {
        [DllImport("user32.dll", SetLastError = true)] static extern bool SystemParametersInfo(uint action, uint uiParam, ref int pv, uint winIni);
        [DllImport("user32.dll", SetLastError = true)] static extern bool SystemParametersInfo(uint action, uint uiParam, IntPtr pv, uint winIni);
        [DllImport("user32.dll", SetLastError = true)] static extern bool SystemParametersInfo(uint action, uint uiParam, ref AccessPair pv, uint winIni);
        [DllImport("user32.dll", SetLastError = true)] static extern bool SystemParametersInfo(uint action, uint uiParam, ref FilterKeys pv, uint winIni);
        [StructLayout(LayoutKind.Sequential)] struct AccessPair { public uint Size; public uint Flags; }
        [StructLayout(LayoutKind.Sequential)] struct FilterKeys { public uint Size; public uint Flags; public uint Wait; public uint Delay; public uint Repeat; public uint Bounce; }
        const uint Save = 3;   // SPIF_UPDATEINIFILE | SPIF_SENDCHANGE

        static int Get(uint action) { int v = 0; SystemParametersInfo(action, 0, ref v, 0); return v; }
        public static int PointerSpeed { get { return Get(0x0070); } }               // 1-20, Windows default 10
        public static int ScrollLines { get { return Get(0x0068); } }                // -1 = one screen
        public static int KeyDelay { get { return Get(0x0016); } }                   // 0 (short) - 3 (long)
        public static int KeyRate { get { return Get(0x000A); } }                    // 0 (slow) - 31 (fast)
        public static bool SetPointerSpeed(int v) { return SystemParametersInfo(0x0071, 0, new IntPtr(Math.Max(1, Math.Min(20, v))), Save); }
        public static bool SetScrollLines(int v) { return SystemParametersInfo(0x0069, unchecked((uint)v), IntPtr.Zero, Save); }
        public static bool SetKeyDelay(int v) { return SystemParametersInfo(0x0017, (uint)Math.Max(0, Math.Min(3, v)), IntPtr.Zero, Save); }
        public static bool SetKeyRate(int v) { return SystemParametersInfo(0x000B, (uint)Math.Max(0, Math.Min(31, v)), IntPtr.Zero, Save); }

        // Sticky, Filter and Toggle Keys: the "hotkey active" flag (0x4) is what makes Shift x5 etc. pop up a dialog
        public static int[] GetAccessFlags()
        {
            AccessPair sk = new AccessPair(); sk.Size = 8;
            AccessPair tk = new AccessPair(); tk.Size = 8;
            FilterKeys fk = new FilterKeys(); fk.Size = 24;
            SystemParametersInfo(0x003A, 8, ref sk, 0);
            SystemParametersInfo(0x0034, 8, ref tk, 0);
            SystemParametersInfo(0x0032, 24, ref fk, 0);
            return new int[] { (int)sk.Flags, (int)fk.Flags, (int)tk.Flags };
        }
        public static void SetAccessFlags(int sticky, int filter, int toggle)
        {
            AccessPair sk = new AccessPair(); sk.Size = 8;
            AccessPair tk = new AccessPair(); tk.Size = 8;
            FilterKeys fk = new FilterKeys(); fk.Size = 24;
            SystemParametersInfo(0x003A, 8, ref sk, 0);
            SystemParametersInfo(0x0034, 8, ref tk, 0);
            SystemParametersInfo(0x0032, 24, ref fk, 0);
            sk.Flags = (uint)sticky; tk.Flags = (uint)toggle; fk.Flags = (uint)filter;
            SystemParametersInfo(0x003B, 8, ref sk, Save);
            SystemParametersInfo(0x0035, 8, ref tk, Save);
            SystemParametersInfo(0x0033, 24, ref fk, Save);
        }
        public static bool AccessShortcutsOn()
        {
            int[] f = GetAccessFlags();
            return ((f[0] | f[1] | f[2]) & 0x4) != 0;
        }
        public static void SetAccessShortcuts(bool on)
        {
            int[] f = GetAccessFlags();
            // also drop the "confirm" flag (0x8) when turning shortcuts off
            int s = on ? (f[0] | 0x4) : (f[0] & ~0xC), fl = on ? (f[1] | 0x4) : (f[1] & ~0xC), t = on ? (f[2] | 0x4) : (f[2] & ~0xC);
            SetAccessFlags(s, fl, t);
        }
    }

    // Blocks the Windows keys while a profile asks for it (its own hook thread; independent of mic hotkeys)
    public static class WinKeyBlocker
    {
        delegate IntPtr LowLevelProc(int code, IntPtr w, IntPtr l);
        [StructLayout(LayoutKind.Sequential)] struct Msg { public IntPtr Hwnd; public uint Message; public IntPtr W; public IntPtr L; public uint Time; public int X; public int Y; }
        [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookEx(int id, LowLevelProc proc, IntPtr mod, uint thread);
        [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hook);
        [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr w, IntPtr l);
        [DllImport("user32.dll")] static extern int GetMessage(out Msg m, IntPtr h, uint min, uint max);
        [DllImport("user32.dll")] static extern bool PeekMessage(out Msg m, IntPtr h, uint min, uint max, uint remove);
        [DllImport("user32.dll")] static extern bool PostThreadMessage(uint thread, uint msg, IntPtr w, IntPtr l);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
        static readonly LowLevelProc proc = Proc;
        static IntPtr hook = IntPtr.Zero;
        static uint threadId;
        static System.Threading.Thread thread;
        public static int Blocked;
        public static bool Running { get { return thread != null && thread.IsAlive; } }

        public static void Start()
        {
            if (Running) return;
            System.Threading.ManualResetEvent ready = new System.Threading.ManualResetEvent(false);
            thread = new System.Threading.Thread(delegate()
            {
                Msg m;
                PeekMessage(out m, IntPtr.Zero, 0, 0, 0);
                threadId = GetCurrentThreadId();
                hook = SetWindowsHookEx(13, proc, GetModuleHandle("user32.dll"), 0);
                ready.Set();
                while (GetMessage(out m, IntPtr.Zero, 0, 0) > 0) { }
                if (hook != IntPtr.Zero) { UnhookWindowsHookEx(hook); hook = IntPtr.Zero; }
            });
            thread.IsBackground = true;
            thread.Start();
            ready.WaitOne(2000);
        }

        public static void Stop()
        {
            if (!Running) return;
            PostThreadMessage(threadId, 0x0012, IntPtr.Zero, IntPtr.Zero);   // WM_QUIT
            thread.Join(1000);
            thread = null;
        }

        static IntPtr Proc(int code, IntPtr w, IntPtr l)
        {
            if (code >= 0)
            {
                int vk = Marshal.ReadInt32(l);
                if (vk == 0x5B || vk == 0x5C) { Blocked++; return new IntPtr(1); }
            }
            return CallNextHookEx(hook, code, w, l);
        }
    }

    // XInput slots in use (Xbox-style controllers that games can read)
    public static class XInputProbe
    {
        [StructLayout(LayoutKind.Sequential)]
        struct XState { public uint Packet; public ushort Buttons; public byte LT; public byte RT; public short LX; public short LY; public short RX; public short RY; }
        [DllImport("xinput1_4.dll")] static extern int XInputGetState(int index, out XState state);

        public static int[] ConnectedSlots()
        {
            System.Collections.Generic.List<int> r = new System.Collections.Generic.List<int>();
            for (int i = 0; i < 4; i++)
            {
                XState s;
                try { if (XInputGetState(i, out s) == 0) r.Add(i + 1); } catch { break; }
            }
            return r.ToArray();
        }
    }

    // Taskbar identity: without this Windows groups the window under powershell.exe and shows its icon
    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStoreW
    {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int GetAt(uint index, out PropKey key);
        [PreserveSig] int GetValue(ref PropKey key, out PropVar value);
        [PreserveSig] int SetValue(ref PropKey key, ref PropVar value);
        [PreserveSig] int Commit();
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct PropKey { public Guid Fmtid; public uint Pid; }

    [StructLayout(LayoutKind.Sequential)]
    struct PropVar { public ushort Vt; public ushort R1, R2, R3; public IntPtr P; public IntPtr P2; }

    public static class AppIdentity
    {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
        [DllImport("shell32.dll")] static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStoreW store);
        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PropVar pv);
        static readonly Guid AppModel = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");

        public static bool SetProcess(string appId) { return SetCurrentProcessExplicitAppUserModelID(appId) == 0; }

        static void Put(IPropertyStoreW store, uint pid, string value)
        {
            PropKey k = new PropKey(); k.Fmtid = AppModel; k.Pid = pid;
            PropVar v = new PropVar(); v.Vt = 31; v.P = Marshal.StringToCoTaskMemUni(value);   // VT_LPWSTR
            try { store.SetValue(ref k, ref v); } finally { PropVariantClear(ref v); }
        }

        // Sets the window's AppUserModel ID plus what a pinned taskbar button should start and show
        public static bool SetWindow(IntPtr hwnd, string appId, string relaunchCommand, string iconResource, string displayName)
        {
            Guid iid = typeof(IPropertyStoreW).GUID;
            IPropertyStoreW store;
            if (SHGetPropertyStoreForWindow(hwnd, ref iid, out store) != 0 || store == null) return false;
            try
            {
                if (!string.IsNullOrEmpty(relaunchCommand))
                {
                    Put(store, 2, relaunchCommand);   // RelaunchCommand
                    Put(store, 3, iconResource);      // RelaunchIconResource
                    Put(store, 4, displayName);       // RelaunchDisplayNameResource
                }
                Put(store, 5, appId);                 // ID (set last)
                store.Commit();
                return true;
            }
            finally { Marshal.ReleaseComObject(store); }
        }
    }
}
'@
$script:DarkUiOk = $false
try { [void](Import-CachedType 'DarkUi' $script:DarkUiSource @() 'RigSwitchUi.DarkUi'); $script:DarkUiOk = $true } catch { Write-Log "Dark mode helpers unavailable: $($_.Exception.Message)" 'Debug' }

# Give the app its own taskbar identity (otherwise its windows show as PowerShell)
$script:AppUserModelId = 'Ranalli.RigSwitch'
if ($script:DarkUiOk) { try { [void][RigSwitchUi.AppIdentity]::SetProcess($script:AppUserModelId) } catch { } }

# Window icon from the 32 px frame (the 16 px tray icon looks blurry when Windows scales it up for the taskbar)
$script:WindowIcon = $script:Tray.Icon
try {
    $wb = if (Test-Path -LiteralPath $script:BaseIconIco) { [System.IO.File]::ReadAllBytes($script:BaseIconIco) } else { [Convert]::FromBase64String($script:EmbeddedIcoBase64) }
    $wbmp = Get-IcoFrameBitmap $wb 32
    $script:WindowIcon = Convert-BitmapToIcon $wbmp 32
    $wbmp.Dispose()
} catch { }

# Pinned-button details for the manager window: start the installed copy, show the RigSwitch icon and name
function Set-WindowAppIdentity($Form) {
    if (-not $script:DarkUiOk) { return }
    try {
        Ensure-AppIcon
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $cmd = '"{0}" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{1}"' -f $ps, $script:LocalPs1
        [void][RigSwitchUi.AppIdentity]::SetWindow($Form.Handle, $script:AppUserModelId, $cmd, "$($script:AppIconIco),0", $script:AppName)
    } catch { Write-Log "Taskbar identity error: $($_.Exception.Message)" 'Debug' }
}

function Test-WindowsDarkMode {
    try { return ((Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) } catch { return $false }
}

# Mode: Light, Dark or System (follow Windows' app mode)
function Set-ThemeMode([string]$Mode) {
    $dark = switch ($Mode) { 'Dark' { $true } 'System' { Test-WindowsDarkMode } default { $false } }
    $script:IsDark = [bool]$dark
    $script:Theme = if ($dark) { $script:ThemeDark.Clone() } else { $script:ThemeLight.Clone() }
    try { if ('JoystickView' -as [type]) { [JoystickView]::SetDark($script:IsDark) } } catch { }
}

$script:LvHeaderPaint = {
    param($s, $e)
    try {
        $g = $e.Graphics
        $br = New-Object System.Drawing.SolidBrush($script:Theme.Side); $g.FillRectangle($br, $e.Bounds); $br.Dispose()
        $pen = New-Object System.Drawing.Pen($script:Theme.Border)
        $g.DrawLine($pen, $e.Bounds.Left, ($e.Bounds.Bottom - 1), $e.Bounds.Right, ($e.Bounds.Bottom - 1))
        $g.DrawLine($pen, ($e.Bounds.Right - 1), ($e.Bounds.Top + 4), ($e.Bounds.Right - 1), ($e.Bounds.Bottom - 5))
        $pen.Dispose()
        $r = New-Object System.Drawing.Rectangle(($e.Bounds.X + 6), $e.Bounds.Y, [Math]::Max(0, $e.Bounds.Width - 10), $e.Bounds.Height)
        [System.Windows.Forms.TextRenderer]::DrawText($g, $e.Header.Text, $s.Font, $r, $script:Theme.Text, [System.Windows.Forms.TextFormatFlags]'Left,VerticalCenter,EndEllipsis,SingleLine')
    } catch { $e.DrawDefault = $true }
}
$script:LvDefaultDraw = { param($s, $e) $e.DrawDefault = $true }

function Get-ColorLuminance([System.Drawing.Color]$C) {
    $f = { param($v) $v = $v / 255.0; if ($v -le 0.03928) { $v / 12.92 } else { [Math]::Pow(($v + 0.055) / 1.055, 2.4) } }
    return 0.2126 * (& $f $C.R) + 0.7152 * (& $f $C.G) + 0.0722 * (& $f $C.B)
}

function Get-ContrastRatio([System.Drawing.Color]$A, [System.Drawing.Color]$B) {
    $la = Get-ColorLuminance $A; $lb = Get-ColorLuminance $B
    return ([Math]::Max($la, $lb) + 0.05) / ([Math]::Min($la, $lb) + 0.05)
}

# The colour actually behind a control (walks up through transparent parents)
function Get-EffectiveBackColor($Control) {
    $c = $Control
    while ($c) {
        if ($c.BackColor.A -eq 255) { return $c.BackColor }
        $c = $c.Parent
    }
    return $script:Theme.Page
}

function Test-ExplicitColor($Control, [string]$Which) {
    try { return [bool]$Control.GetType().GetMethod("ShouldSerialize$Which", [System.Reflection.BindingFlags]'Instance,NonPublic,Public').Invoke($Control, @()) } catch { return $false }
}

# Native dark theming needs window handles, so it runs once the window is shown
$script:DarkShown = {
    param($s, $e)
    try { Set-NativeDark $s } catch { }
}

function Set-NativeDark($Root) {
    if (-not $script:DarkUiOk) { return }
    try { [RigSwitchUi.DarkUi]::TitleBar($Root.Handle, $script:IsDark) } catch { }
    if (-not $script:IsDark) { return }
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $c = $stack.Pop()
        try {
            if ($c -is [System.Windows.Forms.UpDownBase]) {
                $c.BackColor = $script:Theme.Surface; $c.ForeColor = $script:Theme.Text
                foreach ($ch in $c.Controls) { $ch.BackColor = $script:Theme.Surface; $ch.ForeColor = $script:Theme.Text }
                [RigSwitchUi.DarkUi]::Theme($c.Handle, 'DarkMode_Explorer')
            }
            if ($c -is [System.Windows.Forms.ComboBox]) { [RigSwitchUi.DarkUi]::Theme($c.Handle, 'DarkMode_CFD') }
            elseif ($c -is [System.Windows.Forms.ListView]) { [RigSwitchUi.DarkUi]::Theme($c.Handle, 'DarkMode_Explorer'); [RigSwitchUi.DarkUi]::ListViewHeader($c.Handle, 'DarkMode_ItemsView') }
            elseif ($c -is [System.Windows.Forms.TreeView] -or $c -is [System.Windows.Forms.TextBoxBase] -or $c -is [System.Windows.Forms.ListBox] -or
                    ($c -is [System.Windows.Forms.ScrollableControl] -and $c.AutoScroll)) { [RigSwitchUi.DarkUi]::Theme($c.Handle, 'DarkMode_Explorer') }
        } catch { }
        foreach ($ch in $c.Controls) { $stack.Push($ch) }
    }
}

Set-ThemeMode ([string]$script:AppSettings.Theme)

function UiPt([int]$X, [int]$Y) { return New-Object System.Drawing.Point($X, $Y) }
function UiSz([int]$W, [int]$H) { return New-Object System.Drawing.Size($W, $H) }

function New-UiCanvas([int]$W, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Size = UiSz $W $H
    $p.Location = UiPt 0 0
    return $p
}

function Attach-UiCanvas($Page, $Canvas) {
    # If the window (or a page inside it) ends up smaller than the design size, show scrollbars rather than cut controls off
    $Canvas.AutoScrollMinSize = $Canvas.Size
    $Canvas.AutoScroll = $true
    $Canvas.Dock = 'Fill'
    $Page.Controls.Add($Canvas)
    $Canvas.BringToFront()
}

# ---------- Modern look (RigSwitch theme) ----------
function New-RoundedPath([System.Drawing.RectangleF]$R, [float]$Radius) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Min($Radius * 2, [Math]::Min($R.Width, $R.Height))
    if ($d -le 0) { $p.AddRectangle($R); return $p }
    $p.AddArc($R.X, $R.Y, $d, $d, 180, 90)
    $p.AddArc($R.Right - $d, $R.Y, $d, $d, 270, 90)
    $p.AddArc($R.Right - $d, $R.Bottom - $d, $d, $d, 0, 90)
    $p.AddArc($R.X, $R.Bottom - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Set-DoubleBuffered($Control) {
    try { $Control.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($Control, $true, $null) } catch { }
}

function Set-PrimaryButton($B) {
    $B.FlatStyle = 'Flat'; $B.UseVisualStyleBackColor = $false
    $B.FlatAppearance.BorderSize = 0
    $B.BackColor = $script:Theme.Accent; $B.ForeColor = [System.Drawing.Color]::White
    $B.FlatAppearance.MouseOverBackColor = $script:Theme.AccentHover
    $B.FlatAppearance.MouseDownBackColor = $script:Theme.AccentDown
    $B.Cursor = [System.Windows.Forms.Cursors]::Hand
}

function Set-SecondaryButton($B) {
    $B.FlatStyle = 'Flat'; $B.UseVisualStyleBackColor = $false
    $B.BackColor = $script:Theme.Surface; $B.ForeColor = $script:Theme.Text
    $B.FlatAppearance.BorderSize = 1
    $B.FlatAppearance.BorderColor = $script:Theme.Border
    $B.FlatAppearance.MouseOverBackColor = $script:Theme.Hover
    $B.FlatAppearance.MouseDownBackColor = $script:Theme.AccentBg
    $B.Cursor = [System.Windows.Forms.Cursors]::Hand
}

# Restyles a window and everything in it: flat buttons, single-line borders, theme colours (light or dark).
# Controls without their own colour inherit the window's, so only explicitly coloured ones are remapped.
# Meant for freshly built windows; switching theme rebuilds the manager window.
function Set-ModernStyle($Root) {
    if (-not $Root) { return }
    $T = $script:Theme
    $dark = $script:IsDark
    $white = [System.Drawing.Color]::White
    $lightBacks = @([System.Drawing.SystemColors]::Control, [System.Drawing.SystemColors]::Window, $white, [System.Drawing.SystemColors]::ButtonFace)
    $darkTexts = @([System.Drawing.SystemColors]::ControlText, [System.Drawing.SystemColors]::WindowText, [System.Drawing.Color]::Black, [System.Drawing.Color]::FromArgb(25, 30, 40), [System.Drawing.Color]::FromArgb(30, 34, 42))
    if ($Root -is [System.Windows.Forms.Form]) {
        if ($script:WindowIcon) { try { $Root.Icon = $script:WindowIcon } catch { } }
        $Root.BackColor = $(if ($dark) { $T.Page } else { $white })
        $Root.ForeColor = $T.Text
        $Root.Remove_Shown($script:DarkShown); $Root.Add_Shown($script:DarkShown)
    }
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $c = $stack.Pop()
        if ($c -ne $Root) {
            # Remap explicit light backgrounds / dark text (dark mode only; light keeps them)
            if ($dark -and (Test-ExplicitColor $c 'BackColor')) {
                $bc = $c.BackColor
                if ($bc.ToArgb() -eq $white.ToArgb() -or $bc -eq [System.Drawing.SystemColors]::Window) { $c.BackColor = $T.Surface }
                elseif ($bc -eq [System.Drawing.SystemColors]::Control -or $bc -eq [System.Drawing.SystemColors]::ButtonFace) { $c.BackColor = $T.Page }
            }
            if (Test-ExplicitColor $c 'ForeColor') {
                $fc = $c.ForeColor
                if ($fc -eq [System.Drawing.SystemColors]::GrayText) { $c.ForeColor = $T.Muted }
                elseif ($dark -and @($darkTexts | Where-Object { $_.ToArgb() -eq $fc.ToArgb() }).Count) { $c.ForeColor = $T.Text }
            }
        }
        if ($c -is [System.Windows.Forms.Button]) {
            if ($c.AccessibleDescription -eq 'primary') { Set-PrimaryButton $c }
            elseif ($c.FlatStyle -eq 'Standard' -or $c.FlatStyle -eq 'System') { Set-SecondaryButton $c }
        } elseif ($c -is [System.Windows.Forms.TabPage]) {
            $c.UseVisualStyleBackColor = $false; $c.BackColor = $(if ($dark) { $T.Page } else { $white })
        } elseif ($c -is [System.Windows.Forms.TextBoxBase] -or $c -is [System.Windows.Forms.ListBox] -or $c -is [System.Windows.Forms.ListView] -or $c -is [System.Windows.Forms.TreeView]) {
            if ($c.BorderStyle -eq 'Fixed3D') { $c.BorderStyle = 'FixedSingle' }
            if ($dark) {
                $c.BackColor = $T.Surface
                if (-not (Test-ExplicitColor $c 'ForeColor') -or @($darkTexts | Where-Object { $_.ToArgb() -eq $c.ForeColor.ToArgb() }).Count) { $c.ForeColor = $T.Text }
            }
            if ($dark -and $c -is [System.Windows.Forms.ListView] -and $c.View -eq 'Details' -and -not $c.OwnerDraw) {
                $c.OwnerDraw = $true
                $c.Add_DrawColumnHeader($script:LvHeaderPaint)
                $c.Add_DrawItem($script:LvDefaultDraw)
                $c.Add_DrawSubItem($script:LvDefaultDraw)
            }
        } elseif ($c -is [System.Windows.Forms.TrackBar]) {
            $c.BackColor = $(if ($dark) { $T.Page } else { $white })
        } elseif ($c -is [System.Windows.Forms.ComboBox] -or $c -is [System.Windows.Forms.UpDownBase]) {
            if ($dark) {
                $c.BackColor = $T.Surface; $c.ForeColor = $T.Text
                if ($c -is [System.Windows.Forms.ComboBox]) { $c.FlatStyle = 'Flat' }
            }
        } elseif ($c -is [System.Windows.Forms.GroupBox]) {
            # With visual styles a GroupBox caption ignores an inherited colour and uses the (dark) theme text
            $c.ForeColor = $T.Text
        } elseif ($c -is [System.Windows.Forms.LinkLabel]) {
            if ($dark) { $c.LinkColor = $T.Accent2Text; $c.ActiveLinkColor = $T.Accent2; $c.VisitedLinkColor = $T.Accent2Text }
        } elseif ($c -is [System.Windows.Forms.ToolStrip]) {
            $c.ForeColor = $T.Text
            foreach ($it in $c.Items) { if ($it.ForeColor -eq [System.Drawing.SystemColors]::ControlText -or $it.ForeColor -eq [System.Drawing.SystemColors]::ControlDarkDark) { $it.ForeColor = $T.Text } }
        } elseif ($c -is [System.Windows.Forms.Panel] -and $c.BorderStyle -eq 'Fixed3D') {
            $c.BorderStyle = 'FixedSingle'
        }
        foreach ($ch in $c.Controls) { $stack.Push($ch) }
    }
    if ($dark) { Repair-DarkContrast $Root }
}

# Dark mode safety net: any text that ends up too dark to read on its background is switched to the theme text colour
function Repair-DarkContrast($Root) {
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $c = $stack.Pop()
        try {
            $isText = ($c -is [System.Windows.Forms.Label] -or $c -is [System.Windows.Forms.CheckBox] -or $c -is [System.Windows.Forms.RadioButton] -or $c -is [System.Windows.Forms.GroupBox])
            if ($isText -and -not ($c.Parent -and $c.Parent.Tag -eq 'header') -and $c.Text) {
                $bg = Get-EffectiveBackColor $c
                if ((Get-ContrastRatio $c.ForeColor $bg) -lt 3.5) { $c.ForeColor = $script:Theme.Text }
            }
            if ($c -is [System.Windows.Forms.ListView]) {
                foreach ($it in $c.Items) { if ((Get-ContrastRatio $it.ForeColor $c.BackColor) -lt 3.5) { $it.ForeColor = $script:Theme.Text } }
            }
        } catch { }
        foreach ($ch in $c.Controls) { $stack.Push($ch) }
    }
}

# ---------- Readable "disabled" inputs in dark mode ----------
# Windows ignores app colours on disabled list views, text, number and drop-down boxes and paints them light grey,
# which leaves light text on a light box in dark mode. In dark mode these stay enabled but locked instead:
# dimmed text, and clicks, typing and scrolling are ignored.
$script:SoftLocks = @{}
function Test-SoftLocked($Control) { return [bool]$script:SoftLocks[$Control.GetHashCode()] }

function Set-UiEnabled($Control, [bool]$On) {
    if (-not $Control) { return }
    $lockable = ($Control -is [System.Windows.Forms.ListView] -or $Control -is [System.Windows.Forms.TextBoxBase] -or
                 $Control -is [System.Windows.Forms.UpDownBase] -or $Control -is [System.Windows.Forms.ComboBox])
    if (-not $script:IsDark -or -not $lockable) {
        if ($script:SoftLocks.ContainsKey($Control.GetHashCode())) { Set-SoftLock $Control $false }
        $Control.Enabled = $On
        return
    }
    $Control.Enabled = $true
    Set-SoftLock $Control (-not $On)
}

function Set-SoftLock($Control, [bool]$Locked) {
    $key = $Control.GetHashCode()
    if ($Control.AccessibleName -ne 'softlock') {
        if ($true) {
            $Control.AccessibleName = 'softlock'
            if ($Control -is [System.Windows.Forms.ListView]) {
                $Control.Add_ItemCheck({ param($s, $e) if (Test-SoftLocked $s) { $e.NewValue = $e.CurrentValue } })
            } elseif ($Control -is [System.Windows.Forms.ComboBox]) {
                $Control.Add_DropDown({ param($s, $e) if (Test-SoftLocked $s) { $script:SoftCombo = $s; [void]$s.BeginInvoke([Action]{ try { $script:SoftCombo.DroppedDown = $false } catch { } }) } })
                $Control.Add_KeyDown({ param($s, $e) if (Test-SoftLocked $s) { $e.SuppressKeyPress = $true; $e.Handled = $true } })
                $Control.Add_MouseWheel({ param($s, $e) if (Test-SoftLocked $s) { try { $e.Handled = $true } catch { } } })
            } elseif ($Control -is [System.Windows.Forms.UpDownBase]) {
                $Control.Add_MouseWheel({ param($s, $e) if (Test-SoftLocked $s) { try { $e.Handled = $true } catch { } } })
            }
        }
    }
    $was = Test-SoftLocked $Control
    if ($Locked -eq $was) { return }
    $script:SoftLocks[$key] = $Locked
    $Control.ForeColor = if ($Locked) { [System.Drawing.Color]::FromArgb(110, 116, 110) } else { $script:Theme.Text }
    if ($Control -is [System.Windows.Forms.TextBoxBase]) {
        if ($Locked) { $script:SoftLocks["ro$key"] = $Control.ReadOnly; $Control.ReadOnly = $true }
        else { $Control.ReadOnly = [bool]$script:SoftLocks["ro$key"] }
        $Control.BackColor = $script:Theme.Surface
    } elseif ($Control -is [System.Windows.Forms.NumericUpDown]) {
        if ($Locked) { $script:SoftLocks["inc$key"] = $Control.Increment; $Control.Increment = 0; $Control.ReadOnly = $true }
        else { if ($script:SoftLocks.ContainsKey("inc$key")) { $Control.Increment = $script:SoftLocks["inc$key"] }; $Control.ReadOnly = $false }
        $Control.BackColor = $script:Theme.Surface
    } elseif ($Control -is [System.Windows.Forms.ListView]) {
        foreach ($it in $Control.Items) { if ($it.UseItemStyleForSubItems) { $it.ForeColor = $Control.ForeColor } else { $it.SubItems[0].ForeColor = $Control.ForeColor } }
    }
}

# Header status pills are painted as rounded badges; the colour lives in Tag
function Set-Pill($Pill, [System.Drawing.Color]$Color) {
    if (-not ($Pill.Tag -is [System.Drawing.Color]) -or $Pill.Tag -ne $Color) { $Pill.Tag = $Color; $Pill.Invalidate() }
}

$script:PillPaint = {
    param($s, $e)
    try {
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $col = if ($s.Tag -is [System.Drawing.Color]) { $s.Tag } else { $script:Theme.Muted }
        # Repaint the header gradient under the badge (covers the label's own text), then the badge itself
        $hdr = $s.Parent
        $rc = New-Object System.Drawing.Rectangle(0, 0, $s.Width, $s.Height)
        $gb = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.Rectangle((-$s.Left), (-$s.Top), [Math]::Max(1, $hdr.Width), [Math]::Max(1, $hdr.Height))), $script:Theme.Grad1, $script:Theme.Grad2, [single]0)
        $g.FillRectangle($gb, $rc); $gb.Dispose()
        $path = New-RoundedPath (New-Object System.Drawing.RectangleF(0.5, 0.5, ($s.Width - 1), ($s.Height - 1))) (($s.Height - 1) / 2)
        $br = New-Object System.Drawing.SolidBrush($col); $g.FillPath($br, $path); $br.Dispose()
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(90, 255, 255, 255)); $g.DrawPath($pen, $path); $pen.Dispose(); $path.Dispose()
        [System.Windows.Forms.TextRenderer]::DrawText($g, $s.Text, $s.Font, $rc, [System.Drawing.Color]::White, [System.Windows.Forms.TextFormatFlags]'HorizontalCenter,VerticalCenter,EndEllipsis,SingleLine')
    } catch { }
}

$script:HeaderPaint = {
    param($s, $e)
    try {
        if ($s.Width -lt 1 -or $s.Height -lt 1) { return }
        $rc = New-Object System.Drawing.Rectangle(0, 0, $s.Width, $s.Height)
        $gb = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rc, $script:Theme.Grad1, $script:Theme.Grad2, [single]0)
        $e.Graphics.FillRectangle($gb, $rc); $gb.Dispose()
    } catch { }
}

# Left navigation that replaces the tab strip. Pages stay in the (now header-less) TabControl,
# so everything that selects a tab by code keeps working.
function New-NavSidebar($Ui, $Tabs, [int]$Height) {
    $nav = New-Object System.Windows.Forms.Panel
    $nav.Size = UiSz 212 $Height; $nav.BackColor = $script:Theme.Side
    $edge = New-Object System.Windows.Forms.Panel
    $edge.Location = UiPt 211 0; $edge.Size = UiSz 1 $Height; $edge.Anchor = 'Top,Bottom,Right'; $edge.BackColor = $script:Theme.Border
    $nav.Controls.Add($edge)

    $hasMdl = $false
    try { $hasMdl = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name }) -contains 'Segoe MDL2 Assets' } catch { }
    $glyphFont = if ($hasMdl) { New-Object System.Drawing.Font('Segoe MDL2 Assets', 11) } else { $Ui.Font }
    $navFont = New-Object System.Drawing.Font('Segoe UI', 9.75)
    $navFontSel = New-Object System.Drawing.Font('Segoe UI Semibold', 9.75)
    $Ui.NavFont = $navFont; $Ui.NavFontSel = $navFontSel

    $entries = @(
        @{ H = 'OVERVIEW' }, @{ N = 'Dashboard'; G = 0xE80F },
        @{ H = 'SET UP' }, @{ N = 'Profiles'; G = 0xE716 }, @{ N = 'Devices'; G = 0xE772 }, @{ N = 'Audio'; G = 0xE767 }, @{ N = 'Mic'; G = 0xE720 }, @{ N = 'Disp'; G = 0xE7F4 }, @{ N = 'Input'; G = 0xE765 }, @{ N = 'VR'; G = 0xE7F6 },
        @{ H = 'TROUBLESHOOT' }, @{ N = 'Test'; G = 0xE7FC }, @{ N = 'Ids'; G = 0xE8EC }, @{ N = 'Usb'; G = 0xE88E },
        @{ H = 'SYSTEM' }, @{ N = 'Tweaks'; G = 0xE945 }, @{ N = 'Log'; G = 0xE8A5 }
    )
    $Ui.NavItems = @{}
    $y = 14
    foreach ($en in $entries) {
        if ($en.H) {
            $h = New-UiLabel $en.H 22 ($y + 6) 180 18
            $h.Font = $Ui.FontSmall; $h.ForeColor = $script:Theme.Muted
            $nav.Controls.Add($h)
            $y += 26
            continue
        }
        $pg = $Tabs.TabPages[$en.N]
        if (-not $pg) { continue }
        $item = New-Object System.Windows.Forms.Panel
        $item.Location = UiPt 10 $y; $item.Size = UiSz 192 32; $item.Cursor = [System.Windows.Forms.Cursors]::Hand; $item.Tag = $en.N
        $bar = New-Object System.Windows.Forms.Panel
        $bar.Location = UiPt 0 6; $bar.Size = UiSz 3 20; $bar.BackColor = $script:Theme.Side; $bar.Tag = $en.N
        $gl = New-UiLabel $(if ($hasMdl) { [string][char]$en.G } else { [string][char]0x2022 }) 10 0 26 32
        $gl.Font = $glyphFont; $gl.TextAlign = 'MiddleCenter'; $gl.ForeColor = $script:Theme.Muted; $gl.Tag = $en.N; $gl.Cursor = $item.Cursor
        $tx = New-UiLabel $pg.Text 42 0 146 32
        $tx.Font = $navFont; $tx.TextAlign = 'MiddleLeft'; $tx.ForeColor = $script:Theme.Text; $tx.Tag = $en.N; $tx.Cursor = $item.Cursor
        $item.Controls.AddRange(@($bar, $gl, $tx))
        foreach ($c in @($item, $bar, $gl, $tx)) {
            $c.Add_Click({ param($s, $e) $t = $script:UI.Tabs.TabPages[[string]$s.Tag]; if ($t) { $script:UI.Tabs.SelectedTab = $t } })
            $c.Add_MouseEnter({ param($s, $e) Set-NavHover ([string]$s.Tag) $true })
            $c.Add_MouseLeave({ param($s, $e) Set-NavHover ([string]$s.Tag) $false })
            if ($script:UiTabTips -and $script:UiTabTips.ContainsKey($en.N)) { $Ui.Tip.SetToolTip($c, $script:UiTabTips[$en.N]) }
        }
        $nav.Controls.Add($item)
        $Ui.NavItems[$en.N] = @{ Panel = $item; Bar = $bar; Glyph = $gl; Text = $tx }
        $y += 34
    }
    $ver = New-UiLabel "RigSwitch v$($script:AppVersion)" 22 ($Height - 30) 180 18 'Bottom,Left'
    $ver.Font = $Ui.FontSmall; $ver.ForeColor = $script:Theme.Muted
    $nav.Controls.Add($ver)
    $Tabs.Add_SelectedIndexChanged({ Update-NavSelection })
    return $nav
}

# Segmented header for a tab control whose own tab row is hidden (used for the profile editor's pages)
function New-SegmentBar($Ui, $Tabs, [int]$X, [int]$Y, [int]$W) {
    $bar = New-Object System.Windows.Forms.Panel
    $bar.Location = UiPt $X $Y; $bar.Size = UiSz $W 30; $bar.Anchor = 'Top,Left,Right'
    $line = New-Object System.Windows.Forms.Panel
    $line.Location = UiPt 0 29; $line.Size = UiSz $W 1; $line.Anchor = 'Top,Left,Right'; $line.BackColor = $script:Theme.Border
    $bar.Controls.Add($line)
    $Ui.SegItems = @{}
    $x = 0
    foreach ($pg in $Tabs.TabPages) {
        $w = [System.Windows.Forms.TextRenderer]::MeasureText($pg.Text, $Ui.FontBold).Width + 28
        $lbl = New-UiLabel $pg.Text $x 0 $w 27
        $lbl.UseMnemonic = $false; $lbl.TextAlign = 'MiddleCenter'; $lbl.Cursor = [System.Windows.Forms.Cursors]::Hand; $lbl.Tag = $pg.Name
        $und = New-Object System.Windows.Forms.Panel
        $und.Location = UiPt ($x + 8) 27; $und.Size = UiSz ($w - 16) 3; $und.Tag = $pg.Name
        $lbl.Add_Click({ param($s, $e) $t = $script:UI.ProfileTabs; if ($t.Enabled) { $p = $t.TabPages[[string]$s.Tag]; if ($p) { $t.SelectedTab = $p } } })
        $lbl.Add_MouseEnter({ param($s, $e) if ($script:UI.ProfileTabs.SelectedTab.Name -ne [string]$s.Tag -and $script:UI.ProfileTabs.Enabled) { $s.ForeColor = $script:Theme.Text } })
        $lbl.Add_MouseLeave({ param($s, $e) Update-SegmentBar })
        if ($script:UiTabTips -and $script:UiTabTips.ContainsKey($pg.Name)) { $Ui.Tip.SetToolTip($lbl, $script:UiTabTips[$pg.Name]) }
        $bar.Controls.Add($lbl); $bar.Controls.Add($und); $und.BringToFront()
        $Ui.SegItems[$pg.Name] = @{ Label = $lbl; Under = $und }
        $x += $w + 4
    }
    $Tabs.Add_SelectedIndexChanged({ Update-SegmentBar })
    $Tabs.Add_EnabledChanged({ Update-SegmentBar })
    return $bar
}

function Update-SegmentBar {
    $ui = $script:UI
    if (-not $ui -or -not $ui.SegItems) { return }
    $t = $ui.ProfileTabs
    $cur = if ($t.SelectedTab) { $t.SelectedTab.Name } else { '' }
    foreach ($k in $ui.SegItems.Keys) {
        $it = $ui.SegItems[$k]; $sel = ($k -eq $cur)
        $it.Label.Font = if ($sel) { $ui.FontBold } else { $ui.Font }
        $it.Label.ForeColor = if (-not $t.Enabled) { $(if ($script:IsDark) { [System.Drawing.Color]::FromArgb(100, 106, 100) } else { [System.Drawing.Color]::FromArgb(160, 168, 160) }) } elseif ($sel) { $script:Theme.Accent2Text } else { $script:Theme.Muted }
        $pageBg = if ($script:IsDark) { $script:Theme.Page } else { [System.Drawing.Color]::White }
        $it.Under.BackColor = if ($sel -and $t.Enabled) { $script:Theme.Accent2 } else { $pageBg }
    }
}

function Update-NavSelection {
    $ui = $script:UI
    if (-not $ui -or -not $ui.NavItems) { return }
    $cur = if ($ui.Tabs.SelectedTab) { $ui.Tabs.SelectedTab.Name } else { '' }
    foreach ($k in $ui.NavItems.Keys) {
        $n = $ui.NavItems[$k]; $sel = ($k -eq $cur)
        $n.Panel.BackColor = if ($sel) { $script:Theme.AccentBg } else { $script:Theme.Side }
        $n.Bar.BackColor = if ($sel) { $script:Theme.Accent2 } else { $n.Panel.BackColor }
        $n.Glyph.ForeColor = if ($sel) { $script:Theme.Accent2Text } else { $script:Theme.Muted }
        $n.Text.ForeColor = if ($sel) { $script:Theme.Accent2Text } else { $script:Theme.Text }
        $n.Text.Font = if ($sel) { $ui.NavFontSel } else { $ui.NavFont }
    }
}

function Set-NavHover([string]$Name, [bool]$On) {
    $ui = $script:UI
    if (-not $ui -or -not $ui.NavItems -or -not $ui.NavItems.ContainsKey($Name)) { return }
    if ($ui.Tabs.SelectedTab -and $ui.Tabs.SelectedTab.Name -eq $Name) { return }
    $n = $ui.NavItems[$Name]
    if (-not $On) {
        # Moving between the item's own child labels fires Leave/Enter pairs: stay highlighted while inside
        $pt = $n.Panel.PointToClient([System.Windows.Forms.Cursor]::Position)
        if ($n.Panel.ClientRectangle.Contains($pt)) { return }
    }
    $col = if ($On) { $script:Theme.Hover } else { $script:Theme.Side }
    $n.Panel.BackColor = $col; $n.Bar.BackColor = $col
}

function New-UiLabel([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 20, [string]$Anchor = 'Top,Left') {
    $l = New-Object System.Windows.Forms.Label
    $l.UseMnemonic = $false   # show '&' as typed
    $l.Text = $Text; $l.Location = UiPt $X $Y; $l.Size = UiSz $W $H; $l.Anchor = $Anchor; $l.AutoSize = $false
    return $l
}

function New-UiButton([string]$Text, [int]$X, [int]$Y, [int]$W = 110, [int]$H = 30, [string]$Anchor = 'Top,Left', [bool]$Primary = $false) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text; $b.Location = UiPt $X $Y; $b.Size = UiSz $W $H; $b.Anchor = $Anchor
    if ($Primary) { $b.AccessibleDescription = 'primary'; Set-PrimaryButton $b }
    return $b
}

function New-UiListView([int]$X, [int]$Y, [int]$W, [int]$H, [object[]]$Columns, [bool]$CheckBoxes = $false, [string]$Anchor = 'Top,Bottom,Left,Right') {
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.HideSelection = $false; $lv.GridLines = $false
    $lv.CheckBoxes = $CheckBoxes; $lv.Location = UiPt $X $Y; $lv.Size = UiSz $W $H; $lv.Anchor = $Anchor
    for ($i = 0; $i -lt $Columns.Count; $i += 2) { [void]$lv.Columns.Add([string]$Columns[$i], [int]$Columns[$i + 1]) }
    try { $lv.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($lv, $true, $null) } catch { }
    return $lv
}

# Inline "working" indicator: a marquee bar + text placed inside a page (in addition to the window status bar)
function New-UiScanIndicator([System.Windows.Forms.Control]$Parent, [int]$X, [int]$Y, [string]$Anchor = 'Bottom,Left') {
    $bar = New-Object System.Windows.Forms.ProgressBar
    $bar.Style = 'Marquee'; $bar.MarqueeAnimationSpeed = 25
    $bar.Location = UiPt $X ($Y + 3); $bar.Size = UiSz 160 14; $bar.Anchor = $Anchor; $bar.Visible = $false
    $lbl = New-UiLabel '' ($X + 168) $Y 420 20 $Anchor
    $lbl.ForeColor = $script:Theme.Muted
    $Parent.Controls.Add($bar); $Parent.Controls.Add($lbl)
    return @{ Bar = $bar; Label = $lbl }
}

function Set-ScanIndicators([bool]$On, [string]$Text = '') {
    if (-not $script:UI) { return }
    foreach ($ind in @($script:UI.CtlScan, $script:UI.DevScan)) {
        if (-not $ind) { continue }
        $ind.Bar.Visible = $On
        $ind.Label.Text = $Text
    }
}

# ---------- Data helpers ----------
# Rows of the Profiles list: category headers, profiles, and the "Not in a category" header
function Get-ProfileRows {
    $rows = New-Object System.Collections.ArrayList
    if ($script:Categories.Count -eq 0) {
        foreach ($p in $script:Profiles) { [void]$rows.Add(@{ Kind = 'Profile'; Profile = $p; Indent = $false }) }
        return ,$rows
    }
    foreach ($c in $script:Categories) {
        $members = @($script:Profiles | Where-Object { $_.Category -eq $c.Name })
        [void]$rows.Add(@{ Kind = 'Category'; Category = $c; Members = $members })
        if ($c.Expanded) { foreach ($p in $members) { [void]$rows.Add(@{ Kind = 'Profile'; Profile = $p; Indent = $true }) } }
    }
    $loose = @($script:Profiles | Where-Object { -not $_.Category })
    if ($loose.Count) {
        [void]$rows.Add(@{ Kind = 'Other'; Members = $loose })
        if ($script:AppSettings.OtherProfilesExpanded) { foreach ($p in $loose) { [void]$rows.Add(@{ Kind = 'Profile'; Profile = $p; Indent = $true }) } }
    }
    return ,$rows
}

function Get-SelectedRow {
    $ui = $script:UI
    if (-not $ui -or -not $ui.ProfileRows) { return $null }
    $i = $ui.ProfileList.SelectedIndex
    if ($i -lt 0 -or $i -ge $ui.ProfileRows.Count) { return $null }
    return $ui.ProfileRows[$i]
}

function Get-SelectedProfile {
    $r = Get-SelectedRow
    if ($r -and $r.Kind -eq 'Profile') { return $r.Profile }
    return $null
}

function Get-SelectedCategory {
    $r = Get-SelectedRow
    if ($r -and $r.Kind -eq 'Category') { return $r.Category }
    return $null
}

# What the editor shows for the selected row: a profile, or a category's settings
function Get-EditorTarget {
    $c = Get-SelectedCategory
    if ($c) { return $c.Settings }
    return (Get-SelectedProfile)
}

function Get-DeviceUsers([string]$InstanceId) {
    $users = @($script:Profiles | Where-Object { @($_.DeviceIds) -contains $InstanceId } | ForEach-Object { $_.Name })
    # Extra interfaces: profiles that include them (matched by VID/PID, the same way they are switched)
    $vp = ConvertTo-VidPid $InstanceId
    if ($users.Count -eq 0 -and $vp) {
        $users = @($script:Profiles | Where-Object { $_.IncludeRelated -and @($_.DeviceIds | Where-Object { (ConvertTo-VidPid $_) -eq $vp }).Count } | ForEach-Object { "$($_.Name) (extra)" })
    }
    return $users -join ', '
}

function Get-ProfileSubtitle($ProfileObj) {
    if ($ProfileObj.PSObject.Properties['IsCategory']) {
        $cn = ([string]$ProfileObj.Name) -replace '^Category: ', ''
        $members = @($script:Profiles | Where-Object { $_.Category -eq $cn })
        $using = @($members | Where-Object { $m = $_; @($script:InheritSections | Where-Object { $m.Inherit.$_ }).Count -gt 0 })
        return "Category  |  $($members.Count) profile(s), $($using.Count) using these settings"
    }
    $parts = @("$(@($ProfileObj.DeviceIds).Count) controller(s)", "$(@($ProfileObj.TriggerExes).Count) trigger(s)")
    $mic = Get-PttProfileSummary $ProfileObj
    if ($mic -ne 'Global') { $parts += "Mic: $mic" }
    if ($ProfileObj.EnforceDeviceOrder) { $parts += 'ordered' }
    if ($ProfileObj.IncludeRelated) { $parts += '+ extra interfaces' }
    $inh = @($script:InheritSections | Where-Object { Test-ProfileInherits $ProfileObj $_ })
    if ($inh.Count) { $parts += "from $($ProfileObj.Category): $((@($inh | ForEach-Object { $script:SectionShort[$_] })) -join ', ')" }
    return ($parts -join '  |  ')
}

# Starts a controller scan; results go to the Controllers page and the Devices tab
function Request-DeviceScan([bool]$All = $false) {
    if ($script:UI.ScanRunning) { return }
    $script:UI.ScanRunning = $true
    $script:UI.ScanWasAll = $All
    Set-ScanIndicators $true 'Looking for USB game controllers... this can take a few seconds.'
    Start-DeviceScan -All $All -OnDone {
        param($result, $err)
        $script:UI.ScanRunning = $false
        $script:DeviceCache = @($result | Where-Object { $_ -and $_.InstanceId })
        $script:UI.LastScanTime = Get-Date -Format 'HH:mm:ss'
        $msg = "Found $($script:DeviceCache.Count) device(s) at $(Get-Date -Format 'HH:mm:ss')."
        if ($err) { $msg += " (Some details could not be read: $err)" }
        Set-ScanIndicators $false $msg
        Fill-ControllerList
        Fill-DeviceList
        if ($script:UI.Tabs.SelectedTab -and $script:UI.Tabs.SelectedTab.Name -eq 'Ids') { Fill-JoyIdList }
        if ($script:UI.Tabs.SelectedTab -and $script:UI.Tabs.SelectedTab.Name -eq 'Usb') { Fill-UsbTree }
    }
}

# ---------- Header ----------
function Update-ManagerHeader {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready -or $ui.Form.IsDisposed) { return }
    if ($script:IsPaused) {
        $ui.ProfilePill.Text = 'POLLER PAUSED'; Set-Pill $ui.ProfilePill $script:Theme.Warn
    } elseif ($script:ManualOverrideName) {
        $ui.ProfilePill.Text = "MANUAL: $($script:ManualOverrideName)"; Set-Pill $ui.ProfilePill $script:Theme.Accent
    } elseif ($script:ActiveProfileName) {
        $ui.ProfilePill.Text = "ACTIVE: $($script:ActiveProfileName)"; Set-Pill $ui.ProfilePill $script:Theme.Ok
    } else {
        $ui.ProfilePill.Text = 'IDLE'; Set-Pill $ui.ProfilePill $script:Theme.Muted
    }
    if (-not $script:PttActive) {
        $ui.MicPill.Text = 'MIC HOTKEYS OFF'; Set-Pill $ui.MicPill $script:Theme.Muted
    } elseif ([PushToTalk]::IsMicOpen) {
        $ui.MicPill.Text = 'MIC LIVE'; Set-Pill $ui.MicPill $script:Theme.Bad
    } else {
        $ui.MicPill.Text = 'MIC MUTED'; Set-Pill $ui.MicPill $script:Theme.Ok
    }
    $ui.BtnPause.Text = if ($script:IsPaused) { 'Resume poller' } else { 'Pause poller' }
    $pollText = if ($script:IsPaused) { 'Poller paused' } elseif ($script:ProcWatchOk) { if ($script:AppSettings.SafetyCheck15s) { "Event-driven (check every $($script:PollHeartbeatSec) s)" } else { 'Event-driven only' } } else { "Polling every $([int]($script:PollMs / 1000)) s" }
    $ui.StatusRight.Text = "$pollText  |  v$($script:AppVersion)"
    $ui.ProfileList.Invalidate()
    if ($ui.ProfileManual) {
        $p = Get-SelectedProfile
        $ui.ProfileManual.Text = if ($p -and $script:ManualOverrideName -eq $p.Name) { 'Release manual override' } else { 'Activate now (manual)' }
    }
    Update-MicTab
}

# ---------- Profiles list ----------
# $SelectProfile: a profile, a category, a category's settings object, or 'Other' (the "Not in a category" header)
function Refresh-ProfileList($SelectProfile = $null) {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return }
    $wantOther = $false
    $current = $SelectProfile
    if ($current -is [string]) { $wantOther = ($current -eq 'Other'); $current = $null }
    if (-not $current -and -not $wantOther) {
        $r = Get-SelectedRow
        if ($r) { if ($r.Kind -eq 'Profile') { $current = $r.Profile } elseif ($r.Kind -eq 'Category') { $current = $r.Category } else { $wantOther = $true } }
    }
    if ($current -and $current.PSObject.Properties['IsCategory']) { $current = @($script:Categories | Where-Object { $_.Settings -eq $current } | Select-Object -First 1)[0] }
    # A profile picked from elsewhere: open its group so it can be shown
    if ($SelectProfile -and $SelectProfile -isnot [string] -and $SelectProfile.PSObject.Properties['DeviceIds'] -and -not $SelectProfile.PSObject.Properties['IsCategory']) {
        if ($SelectProfile.Category) { $c = Find-Category $SelectProfile.Category; if ($c) { $c.Expanded = $true } }
        else { $script:AppSettings.OtherProfilesExpanded = $true }
    }
    $ui.ProfileRows = Get-ProfileRows
    $ui.SuppressSelect = $true
    try {
        $ui.ProfileList.BeginUpdate()
        $ui.ProfileList.Items.Clear()
        foreach ($r in $ui.ProfileRows) {
            $label = if ($r.Kind -eq 'Profile') { [string]$r.Profile.Name } elseif ($r.Kind -eq 'Category') { [string]$r.Category.Name } else { 'Not in a category' }
            [void]$ui.ProfileList.Items.Add($label)
        }
        $ui.ProfileList.EndUpdate()
        $idx = -1
        for ($i = 0; $i -lt $ui.ProfileRows.Count; $i++) {
            $r = $ui.ProfileRows[$i]
            if (($r.Kind -eq 'Profile' -and $current -and $r.Profile -eq $current) -or ($r.Kind -eq 'Category' -and $current -and $r.Category -eq $current) -or ($r.Kind -eq 'Other' -and $wantOther)) { $idx = $i; break }
        }
        # The selected profile is in a group that was just collapsed: select the group's header
        if ($idx -lt 0 -and $current -and $current.PSObject.Properties['DeviceIds']) {
            for ($i = 0; $i -lt $ui.ProfileRows.Count; $i++) {
                $r = $ui.ProfileRows[$i]
                if (($r.Kind -eq 'Category' -and $current.Category -and $r.Category.Name -eq $current.Category) -or ($r.Kind -eq 'Other' -and -not $current.Category)) { $idx = $i; break }
            }
        }
        if ($idx -lt 0) {
            for ($i = 0; $i -lt $ui.ProfileRows.Count; $i++) { if ($ui.ProfileRows[$i].Kind -eq 'Profile') { $idx = $i; break } }
            if ($idx -lt 0 -and $ui.ProfileRows.Count -gt 0) { $idx = 0 }
        }
        $ui.ProfileList.SelectedIndex = $idx
    } finally { $ui.SuppressSelect = $false }
    if ((Get-EditorTarget) -ne $ui.EditorProfile -or -not $ui.EditorProfile) { Load-ProfileEditor }
    Fill-MicProfileList
    if ($ui.DashProfile -and $ui.DashProfile.Items.Count -ne $script:Profiles.Count) { Fill-DashProfileCombo }
}

function Load-ProfileEditor {
    $ui = $script:UI
    $cat = Get-SelectedCategory
    $p = Get-EditorTarget
    $ui.EditorProfile = $p
    $ui.EditorCategory = $cat
    $has = [bool]$p
    $ui.ProfileTabs.Enabled = $has
    $ui.ProfileTabs.Visible = $has   # hidden rather than greyed out (disabled lists can't be themed)
    foreach ($b in @($ui.BtnRename, $ui.BtnDelete, $ui.BtnUp, $ui.BtnDown)) { $b.Enabled = $has }
    foreach ($b in @($ui.BtnDup, $ui.ProfileManual)) { $b.Enabled = ($has -and -not $cat) }
    if (-not $has) {
        $row = Get-SelectedRow
        if ($row -and $row.Kind -eq 'Other') {
            $ui.ProfileTitle.Text = 'Not in a category'
            $ui.ProfileSub.Text = "$(@($row.Members).Count) profile(s). Pick a category in a profile's Category box, or right-click it."
        } else {
            $ui.ProfileTitle.Text = 'No profiles yet - click New to create one'
            $ui.ProfileSub.Text = 'A profile is a set of controllers, programs, audio devices and options that switch on together when a game starts.'
        }
        $ui.CtlList.Items.Clear()
        foreach ($lb in @($ui.TrigList, $ui.SecList, $ui.CloseList)) { $lb.Items.Clear() }
        Update-CategoryControls
        return
    }
    $ui.ProfileTitle.Text = if ($cat) { "$($cat.Name)  (category settings)" } else { $p.Name }
    $ui.ProfileSub.Text = Get-ProfileSubtitle $p
    $ui.ProfileManual.Text = if ($script:ManualOverrideName -eq $p.Name) { 'Release manual override' } else { 'Activate now (manual)' }

    # Controllers
    $ui.CtlEnforce.Checked = [bool]$p.EnforceDeviceOrder
    $ui.CtlRelated.Checked = [bool]$p.IncludeRelated
    $ui.CtlDelay.Value = [Math]::Max(100, [Math]::Min(5000, [int]$p.DeviceOrderDelayMs))
    $ui.CtlDirty = $false
    Fill-ControllerList -FromProfile
    Update-RelatedInfo

    # Triggers & apps
    Fill-PathList $ui.TrigList $p.TriggerExes
    Fill-PathList $ui.SecList $p.SecondaryExes
    Fill-PathList $ui.CloseList $p.Perf.CloseApps
    $ui.CloseRestart.Checked = [bool]$p.Perf.RestartClosedApps

    # Audio & mic
    Fill-ProfileAudio
    Fill-ProfileDisplay $p
    $ui.MicSummary.Text = "Mic hotkeys for this profile: $(Get-PttProfileSummary $p)"

    # Performance
    Fill-PowerPlanCombo $ui.PerfPlan $p.Perf.PowerPlan $p.Perf.PowerPlanName
    $ui.PerfUsb.Checked   = [bool]$p.Perf.UsbSuspendOff
    $ui.PerfMouse.Checked = [bool]$p.Perf.MouseAccelOff
    $ui.PerfDns.Checked   = [bool]$p.Perf.FlushDns
    $ui.PerfPrio.SelectedIndex = [Math]::Max(0, [array]::IndexOf($script:PriorityChoices, [string]$p.Perf.TriggerPriority))
    $ui.PerfPointer.SelectedIndex = [Math]::Max(0, [Math]::Min(20, [int]$p.Perf.PointerSpeed))
    $ui.PerfScroll.SelectedIndex = if ([int]$p.Perf.ScrollLines -lt 0) { 21 } else { [Math]::Min(20, [int]$p.Perf.ScrollLines) }
    $ui.PerfKeyDelay.SelectedIndex = [int]$p.Perf.KeyDelay + 1
    $ui.PerfKeyRate.SelectedIndex = [int]$p.Perf.KeyRate + 1
    $ui.PerfWinKey.Checked = [bool]$p.Perf.BlockWinKey
    $ui.PerfAccess.Checked = [bool]$p.Perf.AccessKeysOff
    $ui.PDispVib.Checked = [bool]$p.VibranceOn
    $ui.PDispVibLevel.Value = [Math]::Max(0, [Math]::Min(100, [int]$p.VibranceLevel))
    $ui.PDispVib.Enabled = $script:GpuOk; $ui.PDispVibLevel.Enabled = $script:GpuOk
    $ui.PerfCoresWork = [int[]]@($p.Perf.DisabledCores)
    Update-PerfCoresText
    $ui.PerfBg.Checked = [bool]$p.Perf.LowerBackground
    $ui.PerfBgPrio.SelectedIndex = [Math]::Max(0, [array]::IndexOf($script:BackgroundPriorityChoices, [string]$p.Perf.BackgroundPriority))
    $ui.PerfBgApps.Text = (@($p.Perf.BackgroundApps) -join ', ')
    Update-CategoryControls
}

function Update-PerfCoresText {
    $c = @($script:UI.PerfCoresWork)
    $script:UI.PerfCoresText.Text = if ($c.Count) { "Kept off core(s) $(Format-CoreList ([int[]]$c))" } else { "All $([Environment]::ProcessorCount) cores (no change)" }
}

# Category box, "use the category settings" tick and the covers over inherited pages
function Update-CategoryControls {
    $ui = $script:UI
    if (-not $ui -or -not $ui.PCat) { return }
    $p = $ui.EditorProfile; $cat = $ui.EditorCategory
    $isProfile = [bool]($p -and -not $cat)
    $ui.PCat.Visible = $isProfile; $ui.PCatLabel.Visible = $isProfile
    if ($isProfile) {
        $ui.CatSuppress = $true
        try {
            $ui.PCat.Items.Clear()
            [void]$ui.PCat.Items.Add('(No category)')
            foreach ($c in $script:Categories) { [void]$ui.PCat.Items.Add([string]$c.Name) }
            [void]$ui.PCat.Items.Add('New category...')
            $c = Find-Category $p.Category
            $ui.PCat.SelectedIndex = if ($c) { [Math]::Max(0, $ui.PCat.Items.IndexOf([string]$c.Name)) } else { 0 }
        } finally { $ui.CatSuppress = $false }
    }
    # Categories have no trigger programs, and "Apply order now" needs an active profile
    $ui.TrigGroup.Visible = -not $cat
    $ui.AppsTable.ColumnStyles[0].Width = if ($cat) { 0 } else { 33.33 }
    $ui.BtnOrderNow.Visible = -not $cat
    Update-InheritControls
}

function Update-InheritControls {
    $ui = $script:UI
    if (-not $ui -or -not $ui.PInherit) { return }
    $p = $ui.EditorProfile
    $pc = if ($p -and -not $ui.EditorCategory -and $p.Category) { Find-Category $p.Category } else { $null }
    $page = if ($ui.ProfileTabs.SelectedTab) { $ui.ProfileTabs.SelectedTab.Name } else { '' }
    $sec = $script:PageSections[$page]
    $ui.PInherit.Visible = [bool]($pc -and $sec)
    if ($pc -and $sec) {
        $ui.InheritSuppress = $true
        $ui.PInherit.Text = if ($sec -eq 'Apps') { "Use the '$($pc.Name)' apps (triggers stay)" } else { "Use the '$($pc.Name)' category settings" }
        $ui.PInherit.Checked = [bool]$p.Inherit.$sec
        $ui.InheritSuppress = $false
    }
    if (-not $ui.InheritCovers) { return }
    foreach ($k in @($ui.InheritCovers.Keys)) {
        $cv = $ui.InheritCovers[$k]
        $on = [bool]($pc -and $p.Inherit.$k)
        if ($on) {
            $cv.Title.Text = "Using the '$($pc.Name)' category settings"
            $cv.Info.Text = (Get-SectionSummary $pc.Settings $k) + "`n`nChanges to the category apply to every profile that uses it."
        }
        $cv.Panel.Visible = $on
        if ($on) { $cv.Panel.BringToFront() }
    }
}

# Turns "use the category settings" on or off for one section of a profile
function Set-ProfileInherit($P, [string]$Section, [bool]$On) {
    $c = Find-Category $P.Category
    if (-not $c -or ([bool]$P.Inherit.$Section -eq $On)) { Update-InheritControls; return }
    if ($Section -eq 'Controllers') { Confirm-ControllerChanges }
    $before = Get-SectionJson $P $Section
    if ($On) {
        $P.OwnSaved.$Section = $before       # kept, so unticking brings this profile's own settings back
        $P.Inherit.$Section = $true
        Copy-ProfileSection $c.Settings $P $Section
    } else {
        $P.Inherit.$Section = $false
        if ($P.OwnSaved.$Section) { try { Restore-SectionJson $P $Section $P.OwnSaved.$Section } catch { Write-Log "Couldn't restore the own settings of '$($P.Name)': $($_.Exception.Message)" } }
        $P.OwnSaved.$Section = ''
    }
    Save-Config
    if ($script:ActiveProfileName -and $P.Name -eq $script:ActiveProfileName -and $before -cne (Get-SectionJson $P $Section)) { Request-InheritReapply @($Section) }
    Write-Log "Profile '$($P.Name)': $($script:SectionShort[$Section]) $(if ($On) { "now come from category '$($c.Name)'" } else { 'are its own again' })."
    Rebuild-ContextMenu
    Load-ProfileEditor
    $script:UI.ProfileList.Invalidate()
    $script:UI.StatusText.Text = if ($On) { "'$($P.Name)' now uses the '$($c.Name)' $($script:SectionShort[$Section])." } else { "'$($P.Name)' uses its own $($script:SectionShort[$Section]) again." }
}

# Cover shown over a page whose settings come from the category
function New-InheritCover($Parent, [string]$Section, [int]$Width) {
    $pn = New-Object System.Windows.Forms.Panel
    $pn.Dock = 'Fill'; $pn.Visible = $false; $pn.AutoScroll = $true
    $t = New-UiLabel '' 16 18 $Width 28
    $t.Font = $script:UI.FontH2
    $i = New-UiLabel '' 18 56 $Width 150
    $i.ForeColor = $script:Theme.Muted
    $b1 = New-UiButton 'Edit category settings' 18 214 190 30 'Top,Left' $true
    $b2 = New-UiButton "Use this profile's own settings" 216 214 230 30
    $b1.Tag = $Section; $b2.Tag = $Section
    $b1.Add_Click({ param($s, $e) Open-CategoryEditor ([string]$s.Tag) })
    $b2.Add_Click({ param($s, $e) $pp = Get-SelectedProfile; if ($pp) { Set-ProfileInherit $pp ([string]$s.Tag) $false } })
    $pn.Controls.AddRange(@($t, $i, $b1, $b2))
    $Parent.Controls.Add($pn)
    $pn.BringToFront()
    return @{ Panel = $pn; Title = $t; Info = $i }
}

# From a profile's covered page to the same page of its category
function Open-CategoryEditor([string]$Section) {
    $p = $script:UI.EditorProfile
    $c = if ($p) { Find-Category $p.Category } else { $null }
    if (-not $c) { return }
    Confirm-ControllerChanges
    Refresh-ProfileList $c
    $pg = $script:SectionPages[$Section]
    if ($pg) { $script:UI.ProfileTabs.SelectedTab = $script:UI.ProfileTabs.TabPages[$pg] }
}

# Tray > Manage Profiles > category > Category settings...
function Show-CategoryInManager($Category) {
    Show-Manager 'Profiles'
    if ($script:UI -and $script:UI.Ready) { Refresh-ProfileList $Category }
}

function Switch-ProfileGroup($Row) {
    if (-not $Row) { return }
    if ($Row.Kind -eq 'Category') { $Row.Category.Expanded = -not $Row.Category.Expanded; $sel = $Row.Category }
    elseif ($Row.Kind -eq 'Other') { $script:AppSettings.OtherProfilesExpanded = -not $script:AppSettings.OtherProfilesExpanded; $sel = 'Other' }
    else { return }
    Save-Config
    Refresh-ProfileList $sel
}

function Set-AllProfileGroups([bool]$Expanded) {
    foreach ($c in $script:Categories) { $c.Expanded = $Expanded }
    $script:AppSettings.OtherProfilesExpanded = $Expanded
    Save-Config
    Refresh-ProfileList
}

# ---------- Category actions ----------
function New-CategoryFromUi([switch]$NoSelect) {
    $name = ([string][Microsoft.VisualBasic.Interaction]::InputBox('Name for the new category (e.g. Racing, Flight, Space):', $script:AppName, '')).Trim()
    if (-not $name) { return $null }
    if (Find-Category $name) {
        [void][System.Windows.Forms.MessageBox]::Show("A category named '$name' already exists.", $script:AppName)
        return $null
    }
    $c = New-CategoryObject $name $true
    $src = Get-SelectedProfile
    if ($src) {
        $ans = [System.Windows.Forms.MessageBox]::Show("Start the '$name' category with the settings of '$($src.Name)' (controllers, apps, audio and mic, displays, performance)?`n`nNo starts it empty. Trigger programs always stay with each profile.",
            $script:AppName, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { foreach ($sec in $script:InheritSections) { Copy-ProfileSection $src $c.Settings $sec } }
    }
    [void]$script:Categories.Add($c)
    Sort-ProfilesByCategory
    Save-Config
    Rebuild-ContextMenu | Out-Null
    Write-Log "Created category '$name'."
    if (-not $NoSelect) { Refresh-ProfileList $c | Out-Null }
    $script:UI.StatusText.Text = "Category '$name' created. Put profiles in it with the Category box (top right of a profile) or by right-clicking them."
    return $c
}

function Rename-CategoryFromUi($Category) {
    if (-not $Category) { return }
    $name = ([string][Microsoft.VisualBasic.Interaction]::InputBox('New name for the category:', $script:AppName, $Category.Name)).Trim()
    if (-not $name -or $name -ceq $Category.Name) { return }
    $other = Find-Category $name
    if ($other -and $other -ne $Category) {
        [void][System.Windows.Forms.MessageBox]::Show("A category named '$name' already exists.", $script:AppName)
        return
    }
    foreach ($p in $script:Profiles) { if ($p.Category -eq $Category.Name) { $p.Category = $name } }
    Write-Log "Renamed category '$($Category.Name)' to '$name'."
    $Category.Name = $name
    $Category.Settings.Name = "Category: $name"
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $Category
    Load-ProfileEditor
}

function Remove-CategoryFromUi($Category) {
    if (-not $Category) { return }
    $members = @($script:Profiles | Where-Object { $_.Category -eq $Category.Name })
    $ans = [System.Windows.Forms.MessageBox]::Show("Delete the category '$($Category.Name)'?`n`n$($members.Count) profile(s) in it leave the category and keep the settings they use now. No profiles are deleted.",
        $script:AppName, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    foreach ($p in $members) { $p.Category = ''; $p.Inherit = New-InheritFlags; $p.OwnSaved = New-OwnSaved }
    [void]$script:Categories.Remove($Category)
    Sort-ProfilesByCategory
    Save-Config
    Write-Log "Deleted category '$($Category.Name)'."
    Rebuild-ContextMenu
    Refresh-ProfileList $(if ($members.Count) { $members[0] } else { $null })
}

function Move-CategoryFromUi($Category, [int]$Delta) {
    $i = $script:Categories.IndexOf($Category)
    $j = $i + $Delta
    if ($i -lt 0 -or $j -lt 0 -or $j -ge $script:Categories.Count) { return }
    $script:Categories.RemoveAt($i)
    $script:Categories.Insert($j, $Category)
    Sort-ProfilesByCategory
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $Category
}

# Moves a profile into a category ('' = none). Settings it was using from the old category stay as its own.
function Set-ProfileCategory($P, [string]$Name) {
    if (-not $P) { return }
    if ([string]$P.Category -eq $Name) { return }
    Confirm-ControllerChanges
    foreach ($sec in $script:InheritSections) { $P.Inherit.$sec = $false; $P.OwnSaved.$sec = '' }
    $P.Category = $Name
    Sort-ProfilesByCategory
    Save-Config
    Write-Log "Profile '$($P.Name)' moved to $(if ($Name) { "category '$Name'" } else { 'no category' })."
    Rebuild-ContextMenu
    Refresh-ProfileList $P
    Load-ProfileEditor
    $script:UI.StatusText.Text = if ($Name) { "'$($P.Name)' is in '$Name'. On any page, tick 'Use the '$Name' category settings' to share that page with the category." } else { "'$($P.Name)' is no longer in a category." }
}

# Right-click menu of the Profiles list
function Fill-ProfileListMenu($Menu) {
    $Menu.Items.Clear()
    $r = Get-SelectedRow
    if ($r -and $r.Kind -eq 'Profile') {
        $p = $r.Profile
        $mv = New-Object System.Windows.Forms.ToolStripMenuItem('Move to category')
        foreach ($c in $script:Categories) {
            $mi = New-Object System.Windows.Forms.ToolStripMenuItem([string]$c.Name)
            $mi.Checked = ($p.Category -eq $c.Name)
            $mi.Tag = @{ P = $p; C = [string]$c.Name }
            $mi.Add_Click({ param($s, $e) Set-ProfileCategory $s.Tag.P $s.Tag.C })
            [void]$mv.DropDownItems.Add($mi)
        }
        if ($script:Categories.Count) { [void]$mv.DropDownItems.Add('-') }
        $mn = New-Object System.Windows.Forms.ToolStripMenuItem('No category')
        $mn.Checked = -not $p.Category; $mn.Tag = @{ P = $p; C = '' }
        $mn.Add_Click({ param($s, $e) Set-ProfileCategory $s.Tag.P $s.Tag.C })
        [void]$mv.DropDownItems.Add($mn)
        $mc = New-Object System.Windows.Forms.ToolStripMenuItem('New category...')
        $mc.Tag = $p
        $mc.Add_Click({ param($s, $e) $pp = $s.Tag; $c = New-CategoryFromUi -NoSelect; if ($c) { Set-ProfileCategory $pp $c.Name } })
        [void]$mv.DropDownItems.Add($mc)
        [void]$Menu.Items.Add($mv)
        [void]$Menu.Items.Add('-')
    }
    if ($r -and $r.Kind -eq 'Category') {
        $c = $r.Category
        $m1 = New-Object System.Windows.Forms.ToolStripMenuItem($(if ($c.Expanded) { 'Collapse' } else { 'Expand' }))
        $m1.Tag = $r; $m1.Add_Click({ param($s, $e) Switch-ProfileGroup $s.Tag })
        $m2 = New-Object System.Windows.Forms.ToolStripMenuItem('Rename category...')
        $m2.Tag = $c; $m2.Add_Click({ param($s, $e) Rename-CategoryFromUi $s.Tag })
        $m3 = New-Object System.Windows.Forms.ToolStripMenuItem('Delete category')
        $m3.Tag = $c; $m3.Add_Click({ param($s, $e) Remove-CategoryFromUi $s.Tag })
        [void]$Menu.Items.AddRange(@($m1, $m2, $m3))
        [void]$Menu.Items.Add('-')
    }
    $n1 = New-Object System.Windows.Forms.ToolStripMenuItem('New profile...')
    $n1.Add_Click({ Confirm-ControllerChanges; New-ProfileFromUi })
    $n2 = New-Object System.Windows.Forms.ToolStripMenuItem('New category...')
    $n2.Add_Click({ Confirm-ControllerChanges; [void](New-CategoryFromUi) })
    [void]$Menu.Items.AddRange(@($n1, $n2))
    if ($script:Categories.Count) {
        [void]$Menu.Items.Add('-')
        $e1 = New-Object System.Windows.Forms.ToolStripMenuItem('Expand all'); $e1.Add_Click({ Set-AllProfileGroups $true })
        $e2 = New-Object System.Windows.Forms.ToolStripMenuItem('Collapse all'); $e2.Add_Click({ Set-AllProfileGroups $false })
        [void]$Menu.Items.AddRange(@($e1, $e2))
    }
}

function Fill-PathList($ListBox, $Paths) {
    $ListBox.Items.Clear()
    foreach ($x in @($Paths)) { if ($x) { [void]$ListBox.Items.Add([string]$x) } }
}

# ---------- Controllers page ----------
# Shows which extra interfaces the "Include their extra interfaces" option covers for the ticked controllers
function Update-RelatedInfo {
    $ui = $script:UI
    if (-not $ui -or -not $ui.CtlRelatedInfo) { return }
    $p = $ui.EditorProfile
    if (-not $p) { $ui.CtlRelatedInfo.Text = ''; return }
    $n = try { [int](Get-RelatedSummary $p @(Get-CheckedControllerOrder)) } catch { 0 }
    $word = if ($n -eq 1) { 'extra device' } else { 'extra devices' }
    $ui.CtlRelatedInfo.Text = if ($n -eq 0) { 'No extra devices found' } elseif ($ui.CtlRelated.Checked) { "$n $word included" } else { "$n $word available" }
}

function Get-CheckedControllerOrder {
    $ids = @()
    $lv = $script:UI.CtlList
    for ($i = 0; $i -lt $lv.Items.Count; $i++) {
        $it = $lv.Items[$i]
        if ($it -and $it.Checked -and $it.Tag) { $ids += [string]$it.Tag }
    }
    return $ids
}

# True only when the Controllers page really differs from what is saved for the profile.
# (A flag set by tick events isn't reliable: Windows re-sends ticks when it creates or rebuilds the list.)
function Test-ControllerPageDirty {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return $false }
    $p = $ui.EditorProfile
    if (-not $p) { return $false }
    if ([bool]$ui.CtlEnforce.Checked -ne [bool]$p.EnforceDeviceOrder) { return $true }
    if ([bool]$ui.CtlRelated.Checked -ne [bool]$p.IncludeRelated) { return $true }
    if ([int]$ui.CtlDelay.Value -ne [Math]::Max(100, [Math]::Min(5000, [int]$p.DeviceOrderDelayMs))) { return $true }
    $now = @(Get-CheckedControllerOrder)
    $saved = @($p.DeviceIds | Where-Object { $_ })
    if ($now.Count -ne $saved.Count) { return $true }
    for ($i = 0; $i -lt $now.Count; $i++) { if ([string]$now[$i] -ine [string]$saved[$i]) { return $true } }
    return $false
}

function Update-ControllerOrderNumbers {
    $n = 0
    $lv = $script:UI.CtlList
    for ($i = 0; $i -lt $lv.Items.Count; $i++) {
        $it = $lv.Items[$i]
        if (-not $it -or -not $it.SubItems -or $it.SubItems.Count -eq 0) { continue }
        if ($it.Checked) { $n++; $it.SubItems[0].Text = [string]$n } else { $it.SubItems[0].Text = '' }
    }
}

function Fill-ControllerList([switch]$FromProfile) {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return }
    $p = $ui.EditorProfile
    $lv = $ui.CtlList
    # Keep unsaved ticks/order when the list is only being refreshed by a new scan
    $order = @(if (-not $FromProfile -and (Test-ControllerPageDirty)) { @(Get-CheckedControllerOrder) } elseif ($p) { @($p.DeviceIds) } else { @() })
    $ui.SuppressCheck = $true
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        if (-not $p) { return }
        $byId = @{}
        foreach ($d in @($script:DeviceCache)) { if ($d) { $byId[[string]$d.InstanceId] = $d } }
        $added = @{}
        $rows = @()
        foreach ($id in $order) { if ($id -and -not $added.ContainsKey($id)) { $rows += ,@($id, $true); $added[$id] = $true } }
        foreach ($d in @($script:DeviceCache)) {
            if (-not $d) { continue }
            $id = [string]$d.InstanceId
            if ($added.ContainsKey($id)) { continue }
            if (-not $ui.CtlAllHid.Checked -and -not $d.IsGameController) { continue }
            if ($d.Kind -in @('Keyboard', 'Mouse')) { continue }   # never let a profile disable a keyboard or mouse
            if (Test-DeviceHidden $id) { continue }                 # hidden with Hide from profiles
            if ([string]$d.VidPid -eq 'VID_28DE&PID_11FF') { continue }   # Steam Input's virtual pad: disabling it would break Steam Input
            $rows += ,@($id, $false); $added[$id] = $true
        }
        foreach ($r in $rows) {
            $id = $r[0]
            $d = $byId[$id]
            $name = if ($d) { [string]$d.ActualProductName } else { '(not connected)' }
            $status = if ($d) { [string]$d.Status } elseif ($null -eq $script:DeviceCache) { '(scanning...)' } else { 'Not connected' }
            $vp = if ($d -and $d.VidPid) { ([string]$d.VidPid) -replace '&', ' ' } elseif (ConvertTo-VidPid $id) { (ConvertTo-VidPid $id) -replace '&', ' ' } else { '' }
            $it = New-Object System.Windows.Forms.ListViewItem('')
            [void]$it.SubItems.Add($name)
            [void]$it.SubItems.Add($status)
            [void]$it.SubItems.Add($vp)
            [void]$it.SubItems.Add($id)
            $it.Tag = $id
            $it.UseItemStyleForSubItems = $false
            if ($status -eq 'Enabled') { $it.SubItems[2].ForeColor = $script:Theme.Ok }
            elseif ($status -eq 'Disabled') { $it.SubItems[2].ForeColor = $script:Theme.Muted }
            else { $it.SubItems[2].ForeColor = $script:Theme.Warn }
            [void]$lv.Items.Add($it)
            $it.Checked = [bool]$r[1]
        }
        Update-ControllerOrderNumbers
    } finally {
        $lv.EndUpdate()
        $ui.SuppressCheck = $false
    }
}

function Move-ControllerItem([int]$Delta) {
    $lv = $script:UI.CtlList
    if ($lv.SelectedIndices.Count -eq 0) { return }
    $i = $lv.SelectedIndices[0]
    $j = $i + $Delta
    if ($j -lt 0 -or $j -ge $lv.Items.Count) { return }
    $script:UI.SuppressCheck = $true
    try {
        $it = $lv.Items[$i]
        $chk = $it.Checked
        $lv.Items.RemoveAt($i)
        $lv.Items.Insert($j, $it)
        $it.Checked = $chk
        $it.Selected = $true
        $it.Focused = $true
        $it.EnsureVisible()
    } finally { $script:UI.SuppressCheck = $false }
    $script:UI.CtlDirty = $true
    Update-ControllerOrderNumbers
}

function Save-ControllerPage {
    $ui = $script:UI
    $p = $ui.EditorProfile
    if (-not $p) { return }
    $wasRelated = [bool]$p.IncludeRelated
    $oldRelated = @()
    if ($wasRelated) { try { $oldRelated = @((Get-ProfileRelatedMap)[$p.Name]) } catch { } }
    $p.DeviceIds = @(Get-CheckedControllerOrder)
    $p.EnforceDeviceOrder = $ui.CtlEnforce.Checked
    $p.IncludeRelated = $ui.CtlRelated.Checked
    $p.DeviceOrderDelayMs = [int]$ui.CtlDelay.Value
    $ui.CtlDirty = $false
    Save-Config
    Write-Log "Updated '$($p.Name)': $(@($p.DeviceIds).Count) controller(s), ordered: $($p.EnforceDeviceOrder), extra interfaces: $($p.IncludeRelated)."
    # Turning the option off hands the extra interfaces back to Windows: switch them on again
    if ($wasRelated -and -not $p.IncludeRelated) {
        $stillUsed = @{}
        foreach ($v in (Get-ProfileRelatedMap).Values) { foreach ($id in @($v)) { $stillUsed[$id] = $true } }
        foreach ($id in $oldRelated) { if (-not $stillUsed.ContainsKey($id)) { Set-DeviceStateById -InstanceId $id -Enable $true } }
    }
    if ($script:ActiveProfileName -eq $p.Name) {
        Set-Busy "Applying controllers for '$($p.Name)'..."
        try { Apply-ProfileState -TargetProfileName $p.Name -ForceReapply $true } finally { Clear-Busy 'Controllers saved and applied.' }
    } elseif ($p.IncludeRelated -ne $wasRelated -and $p.IncludeRelated) {
        # Not active: its extra interfaces are switched off now, like its controllers
        Set-Busy "Applying extra interfaces for '$($p.Name)'..."
        try { Apply-ProfileState -TargetProfileName $script:ActiveProfileName -ForceReapply $true } finally { Clear-Busy 'Controllers saved and applied.' }
    } else {
        Rebuild-ContextMenu
        Clear-Busy 'Controllers saved.'
    }
    $ui.ProfileSub.Text = Get-ProfileSubtitle $p
    Fill-DeviceList
}

# ---------- Devices tab ----------
# ---------- What keeps the PC awake (Devices tab) ----------
$script:AwakeInfo = @{}      # instance id (upper) -> text for the "Keeps PC awake" column
$script:AwakeWatch = $null

# Raw input device path -> PnP instance id:  \\?\HID#VID_x&PID_y&MI_00#8&abc&0&0000#{guid}  ->  HID\VID_x&PID_y&MI_00\8&ABC&0&0000
function ConvertFrom-RawInputPath([string]$Path) {
    $p = $Path -replace '^\\\\\?\\', ''
    $p = $p -replace '#\{[0-9A-Fa-f-]+\}.*$', ''
    return ($p -replace '#', '\').ToUpperInvariant()
}

# powercfg /requests -> @{ Section; Kind (DRIVER/PROCESS/SERVICE); Name; Reason }
function Get-PowerRequests {
    $out = @()
    try {
        $lines = @(& powercfg.exe /requests 2>&1 | ForEach-Object { [string]$_ })
        $section = ''
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $l = $lines[$i].Trim()
            if ($l -match '^([A-Z]+):$') { $section = $Matches[1]; continue }
            if ($l -match '^\[(DRIVER|PROCESS|SERVICE)\]\s*(.+)$') {
                $reason = if ($i + 1 -lt $lines.Count -and $lines[$i + 1].Trim() -and $lines[$i + 1].Trim() -notmatch '^\[|^[A-Z]+:$') { $lines[$i + 1].Trim() } else { '' }
                $out += [pscustomobject]@{ Section = $section; Kind = $Matches[1]; Name = $Matches[2].Trim(); Reason = $reason }
            }
        }
    } catch { Write-Log "powercfg /requests failed: $($_.Exception.Message)" 'Debug' }
    return $out
}

# Instance ids (upper) of devices allowed to wake the PC from sleep
function Get-WakeEnabledIds {
    $set = @{}
    try {
        foreach ($w in @(Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceWakeEnable -ErrorAction Stop)) {
            if ($w.Enable) { $set[(([string]$w.InstanceName) -replace '_\d+$', '').ToUpperInvariant()] = $true }
        }
    } catch { Write-Log "Wake settings couldn't be read: $($_.Exception.Message)" 'Debug' }
    return $set
}

# HID\VID_x&PID_y&MI_01&COL02\... -> VID_X&PID_Y&MI_01 (collection and instance dropped)
function Get-HidInterfaceKey([string]$Id) {
    $parts = $Id.ToUpperInvariant() -split '\\'
    if ($parts.Count -lt 2) { return '' }
    return ($parts[1] -replace '&COL[0-9A-F]{2}', '')
}

function Start-AwakeCheck {
    $ui = $script:UI
    if ($script:AwakeWatch) { return }
    if (-not $script:InputActivityOk) { [void][System.Windows.Forms.MessageBox]::Show("The input watcher couldn't be loaded: $($script:InputActivityError)", $script:AppName); return }
    if (-not $ui.DevAllHid.Checked) { $ui.DevAllHid.Checked = $true }   # keyboards and mice are the usual suspects
    # The controller reader uses the same raw-input channels; it restarts next time the Controller Test tab opens
    try { Stop-JoyTest } catch { }
    $w = New-Object InputActivity
    if (-not $w.Start()) { [void][System.Windows.Forms.MessageBox]::Show("Couldn't start watching input: $($w.LastError)", $script:AppName); return }
    $script:AwakeWatch = @{ Watcher = $w; Until = [DateTime]::UtcNow.AddSeconds(10) }
    $ui.BtnDevAwake.Enabled = $false
    $ui.DevAwakeNote.Text = 'Watching input for 10 s. Leave the keyboard, mouse and controllers alone...'
    $ui.DevAwakeNote.ForeColor = $script:Theme.Accent2Text
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 500
    $t.Add_Tick({
        $aw = $script:AwakeWatch
        if (-not $aw) { return }
        $left = [Math]::Ceiling(($aw.Until - [DateTime]::UtcNow).TotalSeconds)
        if ($left -gt 0) { $script:UI.BtnDevAwake.Text = "Watching... $left s"; return }
        $aw.Timer.Stop(); $aw.Timer.Dispose()
        try { Complete-AwakeCheck } catch { Write-Log "Keeps-awake check failed: $($_.Exception.Message)"; $script:UI.DevAwakeNote.Text = "Check failed: $($_.Exception.Message)" }
    })
    $script:AwakeWatch.Timer = $t
    $t.Start()
}

function Complete-AwakeCheck {
    $ui = $script:UI
    $aw = $script:AwakeWatch
    $results = @($aw.Watcher.Results())
    try { $aw.Watcher.Stop() } catch { }
    $script:AwakeWatch = $null
    $idleMs = [InputActivity]::IdleMs()
    $ui.BtnDevAwake.Text = 'What keeps the PC awake? (10 s)'
    $ui.BtnDevAwake.Enabled = $true

    Set-Busy 'Reading power requests and wake settings...'
    try {
        $requests = @(Get-PowerRequests)
        $wake = Get-WakeEnabledIds
    } finally { Clear-Busy }

    $info = @{}
    $add = { param($id, $text) if (-not $info.ContainsKey($id)) { $info[$id] = [System.Collections.Generic.List[string]]::new() }; $info[$id].Add($text) }
    $byId = @{}
    foreach ($d in @($script:DeviceCache | Where-Object { $_ })) { $byId[([string]$d.InstanceId).ToUpperInvariant()] = $d }

    # 1. Input seen during the watch
    $injected = 0; $unlisted = @()
    foreach ($r in $results) {
        $x = $r -split '\|', 4
        $type = [int]$x[0]; $count = [int]$x[1]; $path = $x[3]
        if (-not $path) { $injected += $count; continue }
        $id = ConvertFrom-RawInputPath $path
        $dev = $byId[$id]
        if (-not $dev) {
            # Another collection (&COLnn) of the same interface: match on VID/PID + interface
            $ik = Get-HidInterfaceKey $id
            $dev = @($byId.Values | Where-Object { (Get-HidInterfaceKey ([string]$_.InstanceId)) -eq $ik -and $ik }) | Select-Object -First 1
        }
        $resets = ($type -eq 0 -or $type -eq 1)
        $text = if ($resets) { "INPUT: $count event(s) in 10 s - keeps the PC awake" } else { "Input: $count report(s) in 10 s$(if ($dev -and $dev.IsGameController) { ' (controller input alone doesn''t keep the PC awake)' })" }
        if ($dev) { & $add ([string]$dev.InstanceId).ToUpperInvariant() $text }
        else { $unlisted += "$id ($count)" }
    }

    # 2. Power requests from drivers (matched by VID/PID)
    $procReq = @()
    foreach ($q in $requests) {
        if ($q.Kind -eq 'DRIVER' -and $q.Name -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') {
            $vp = $Matches[0].ToUpperInvariant()
            foreach ($d in @($byId.Values | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $vp })) {
                & $add ([string]$d.InstanceId).ToUpperInvariant() "Power request ($($q.Section)$(if ($q.Reason) { ": $($q.Reason)" }))"
            }
        } else {
            $procReq += "$($q.Section): [$($q.Kind)] $($q.Name)$(if ($q.Reason) { " - $($q.Reason)" })"
        }
    }

    # 3. Allowed to wake the PC from sleep
    foreach ($d in @($byId.Values)) {
        $uid = ([string]$d.InstanceId).ToUpperInvariant()
        if ($wake.ContainsKey($uid)) { & $add $uid 'Can wake the PC from sleep' }
    }

    $script:AwakeInfo = @{}
    foreach ($k in $info.Keys) { $script:AwakeInfo[$k] = (@($info[$k]) -join '; ') }
    Fill-DeviceList

    # Summary under the list
    $notes = @()
    $notes += "Windows last counted user input $([Math]::Round($idleMs / 1000.0, 1)) s ago."
    if ($injected -gt 0) { $notes += "Programs sent $injected keyboard/mouse event(s) (e.g. JoyToKey, Steam Input, macro tools) - this keeps the PC awake." }
    if ($procReq.Count) { $notes += "Other stay-awake requests: $($procReq -join ' | ')" }
    if ($unlisted.Count) { $notes += "Input from devices not in the list: $(($unlisted | Select-Object -First 4) -join ', ')" }
    if (-not $info.Count -and $injected -eq 0 -and -not $procReq.Count) { $notes += 'Nothing found keeping the PC awake.' }
    $ui.DevAwakeNote.Text = $notes -join '  '
    $ui.DevAwakeNote.ForeColor = if ($injected -gt 0 -or @($script:AwakeInfo.Values | Where-Object { $_ -match 'INPUT:|Power request' }).Count) { $script:Theme.Warn } else { $script:Theme.Ok }
    Write-Log "Keeps-awake check: $($notes -join ' ') Devices: $((@($script:AwakeInfo.Keys | ForEach-Object { "$_ = $($script:AwakeInfo[$_])" })) -join ' | ')"
}

function Fill-DeviceList {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return }
    $lv = $ui.DevList
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($d in @($script:DeviceCache)) {
            if (-not $d) { continue }
            if (-not $ui.DevAllHid.Checked -and -not $d.IsGameController -and -not $d.IsRelated) { continue }
            $label = [string]$d.ActualProductName
            if ($d.IsRelated) { $label = "    $label ($(if ($d.Interface) { "$($d.Interface), " })$($d.DeviceManagerName))" }
            $it = New-Object System.Windows.Forms.ListViewItem($label)
            [void]$it.SubItems.Add([string]$d.Status)
            [void]$it.SubItems.Add((([string]$d.VidPid) -replace '&', ' '))
            $kindText = if ($d.Kind) { [string]$d.Kind } elseif ($d.IsGameController) { 'Game controller' } else { 'HID device' }
            if ($d.Connection -and $d.Kind -ne 'Extra interface') { $kindText += " ($($d.Connection))" }
            $hidden = Test-DeviceHidden ([string]$d.InstanceId)
            if ($hidden) { $kindText += ', hidden' }
            [void]$it.SubItems.Add($kindText)
            $awake = [string]$script:AwakeInfo[([string]$d.InstanceId).ToUpperInvariant()]
            [void]$it.SubItems.Add($awake)
            [void]$it.SubItems.Add((Get-DeviceUsers ([string]$d.InstanceId)))
            [void]$it.SubItems.Add([string]$d.InstanceId)
            $it.Tag = [string]$d.InstanceId
            $it.UseItemStyleForSubItems = $false
            $it.SubItems[1].ForeColor = if ($d.Status -eq 'Enabled') { $script:Theme.Ok } elseif ($d.Status -eq 'Disabled') { $script:Theme.Muted } else { $script:Theme.Warn }
            if ($awake -match 'INPUT:|Power request') { $it.SubItems[4].ForeColor = $script:Theme.Bad } elseif ($awake) { $it.SubItems[4].ForeColor = $script:Theme.Muted }
            if ($hidden) { foreach ($k in @(0, 2, 3, 5, 6)) { $it.SubItems[$k].ForeColor = $script:Theme.Muted } }
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }
    $ui.DevCount.Text = if ($null -eq $script:DeviceCache) { 'Not scanned yet' } else { "$($lv.Items.Count) device(s) shown" }
    Update-DevHideButton
}

function Set-SelectedDevicesState([bool]$Enable) {
    $lv = $script:UI.DevList
    $ids = @($lv.SelectedItems | ForEach-Object { [string]$_.Tag })
    if ($ids.Count -eq 0) { return }
    $protected = @($script:DeviceCache | Where-Object { $_ -and $_.Kind -in @('Keyboard', 'Mouse') } | ForEach-Object { [string]$_.InstanceId })
    if (-not $Enable -and @($ids | Where-Object { $protected -contains $_ }).Count) {
        [void][System.Windows.Forms.MessageBox]::Show('Keyboards and mice are shown for information only and are never disabled by this app (you could lock yourself out). Use Device Manager if you really need to.', $script:AppName)
        $ids = @($ids | Where-Object { $protected -notcontains $_ })
        if ($ids.Count -eq 0) { return }
    }
    Set-Busy "$(if ($Enable) { 'Enabling' } else { 'Disabling' }) $($ids.Count) device(s)..."
    try {
        foreach ($id in $ids) {
            if ($Enable) { Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
            else { Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
            Write-Log "Manually $(if ($Enable) { 'enabled' } else { 'disabled' }) $id."
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { Clear-Busy 'Done. Rescanning...' }
    Request-DeviceScan $script:UI.DevAllHid.Checked
}

# ---------- Audio ----------
function Fill-ProfileAudio {
    $ui = $script:UI
    $p = $ui.EditorProfile
    $outs = @([AudioSwitcher]::GetEndpoints($false))
    $ins  = @([AudioSwitcher]::GetEndpoints($true))
    $ui.PAudOut.Items.Clear(); $ui.PAudIn.Items.Clear()
    $ui.PAudOutIds = Initialize-AudioCombo $ui.PAudOut $outs '(Use main default)' $p.AudioOutputId $p.AudioOutputName
    $ui.PAudInIds  = Initialize-AudioCombo $ui.PAudIn $ins '(Use main default)' $p.AudioInputId $p.AudioInputName
    if ($ui.MirProfList) {
        Fill-MirrorList $ui.MirProfList @($p.MirrorTargets)
        $ui.MirProfMode.SelectedIndex = switch ([string]$p.MirrorMode) { 'Off' { 1 } 'Custom' { 2 } default { 0 } }
        $on = ($ui.MirProfMode.SelectedIndex -eq 2)
        Set-UiEnabled $ui.MirProfList $on; Set-UiEnabled $ui.MirProfDelay $on
    }
}

function Fill-MainAudio {
    $ui = $script:UI
    $outs = @([AudioSwitcher]::GetEndpoints($false))
    $ins  = @([AudioSwitcher]::GetEndpoints($true))
    $ui.MAudOut.Items.Clear(); $ui.MAudIn.Items.Clear()
    $ui.MAudOutIds = Initialize-AudioCombo $ui.MAudOut $outs "(Don't change)" $script:DefaultAudio.OutputId $script:DefaultAudio.OutputName
    $ui.MAudInIds  = Initialize-AudioCombo $ui.MAudIn $ins "(Don't change)" $script:DefaultAudio.InputId $script:DefaultAudio.InputName
    if ($ui.MirMainList) {
        Fill-MirrorList $ui.MirMainList @($script:DefaultAudio.MirrorTargets)
        $bufs = @(5, 10, 15, 25, 40)
        $bi = [array]::IndexOf($bufs, [int]$script:AppSettings.MirrorBufferMs)
        $ui.MirBuffer.SelectedIndex = if ($bi -ge 0) { $bi } else { 2 }
        $ps = [int]$script:AppSettings.MirrorPauseSec
        $ui.MirPauseChk.Checked = ($ps -gt 0)
        $ui.MirPauseSec.Value = [Math]::Max(5, [Math]::Min(3600, $(if ($ps -gt 0) { $ps } else { 30 })))
        Set-UiEnabled $ui.MirPauseSec $ui.MirPauseChk.Checked
        $ui.MirNote.Text = if (-not $script:AudioMirrorOk) { "Mirroring unavailable: $($script:AudioMirrorError)" }
            elseif ($script:AudioFormatBackup.Count) { $bk = @($script:AudioFormatBackup.Keys); $no = @($bk | Where-Object { Test-IsRenderId $_ }).Count; "Formats changed by this app: $no output(s), $($bk.Count - $no) input(s). Undo restores them." }
            else { 'Tip: matching every device to 48 kHz avoids resampling, which lowers delay and crackle risk.' }
    }
    $lv = $ui.AudList
    $lv.BeginUpdate()
    $lv.Items.Clear()
    foreach ($pair in @(@('Output', $outs), @('Input', $ins))) {
        foreach ($ep in @($pair[1])) {
            $users = @($script:Profiles | Where-Object { $_.AudioOutputId -eq $ep.Id -or $_.AudioInputId -eq $ep.Id } | ForEach-Object { $_.Name })
            if ($script:DefaultAudio.OutputId -eq $ep.Id -or $script:DefaultAudio.InputId -eq $ep.Id) { $users = @('(main default)') + $users }
            $mic = @($script:GlobalPtt.Inputs | Where-Object { $_.Id -eq $ep.Id }).Count -gt 0
            $it = New-Object System.Windows.Forms.ListViewItem([string]$pair[0])
            [void]$it.SubItems.Add([string]$ep.Name)
            [void]$it.SubItems.Add(($users -join ', '))
            [void]$it.SubItems.Add($(if ($mic) { 'Global mic hotkeys' } else { '' }))
            [void]$lv.Items.Add($it)
        }
    }
    $lv.EndUpdate()
}

function Get-ComboAudioChoice($Combo, $Ids) {
    $i = $Combo.SelectedIndex
    $id = if ($i -ge 0) { [string]$Ids[$i] } else { '' }
    $name = if ($id) { ([string]$Combo.Items[$i]) -replace '\s\(Not connected\)$', '' } else { '' }
    return @{ Id = $id; Name = $name }
}

# ---------- Performance ----------
function Fill-PowerPlanCombo($Combo, [string]$CurrentGuid, [string]$CurrentName) {
    $Combo.Items.Clear()
    $ids = [System.Collections.ArrayList]::new()
    [void]$Combo.Items.Add("(Don't change)"); [void]$ids.Add('')
    $plans = $script:UI.PlanCache
    if ($null -eq $plans) { $plans = @(Get-PowerPlans); $script:UI.PlanCache = $plans }
    foreach ($pl in $plans) {
        [void]$Combo.Items.Add("$($pl.Name)$(if ($pl.Active) { '  (current)' })"); [void]$ids.Add($pl.Guid)
    }
    $sel = 0
    if ($CurrentGuid) {
        $sel = $ids.IndexOf($CurrentGuid.ToLowerInvariant())
        if ($sel -lt 0) { [void]$Combo.Items.Add("$CurrentName (missing)"); [void]$ids.Add($CurrentGuid); $sel = $ids.Count - 1 }
    }
    $Combo.SelectedIndex = $sel
    $script:UI.PlanIds = $ids
}

# ---------- Mic tab ----------
function Fill-MicProfileList {
    $ui = $script:UI
    if (-not $ui -or -not $ui.MicList) { return }
    $ui.MicList.BeginUpdate()
    $ui.MicList.Items.Clear()
    foreach ($p in $script:Profiles) {
        $it = New-Object System.Windows.Forms.ListViewItem([string]$p.Name)
        [void]$it.SubItems.Add((Get-PttProfileSummary $p))
        $it.Tag = $p
        [void]$ui.MicList.Items.Add($it)
    }
    $ui.MicList.EndUpdate()
}

function Update-MicTab {
    $ui = $script:UI
    if (-not $ui -or -not $ui.MicBig) { return }
    if (-not $script:PttActive) {
        $ui.MicBig.Text = 'OFF'; $ui.MicBig.ForeColor = $script:Theme.Muted
    } elseif ([PushToTalk]::IsMicOpen) {
        $ui.MicBig.Text = 'LIVE'; $ui.MicBig.ForeColor = $script:Theme.Bad
    } else {
        $ui.MicBig.Text = 'MUTED'; $ui.MicBig.ForeColor = $script:Theme.Ok
    }
    $g = $script:GlobalPtt
    $ui.MicStatus.Text = "Now: $($script:PttStatus)`nGlobal: $(if ($g.Enabled) { 'on' } else { 'off' }) - $(Get-PttHotkeyModeText $g.HotkeyMode), $(@($g.Inputs).Count) input(s), $(@($g.Hotkeys).Count) hotkey(s): $((@($g.Hotkeys) | ForEach-Object { Get-PttHotkeyText $_ }) -join ', ')"
    $ui.MicSuspend.Checked = $script:PttSuspended
}

# ---------- Tweaks tab ----------
function Set-TweakRow($Item, $Def) {
    # Fills one row: the checkbox shows whether the tweak is currently on
    $status = Get-TweakStatus $Def
    $Item.SubItems[2].Text = $status
    $Item.SubItems[4].Text = if ($script:TweakBackups.ContainsKey($Def.Id)) { 'Yes' } else { '' }
    $Item.SubItems[2].ForeColor = switch ($status) { 'Applied' { $script:Theme.Ok } 'Partly applied' { $script:Theme.Warn } 'Not applied' { $script:Theme.Muted } default { $script:Theme.Bad } }
    $script:UI.SuppressTweak = $true
    try { $Item.Checked = ($status -eq 'Applied') } finally { $script:UI.SuppressTweak = $false }
    Write-Log "Tweak status: $($Def.Name) = $status" 'Debug'
    return $status
}

function Refresh-TweakList {
    $ui = $script:UI
    Set-Busy 'Reading tweak status...'
    try {
        $ui.SuppressTweak = $true
        $ui.TweakList.BeginUpdate()
        $ui.TweakList.Items.Clear()
        foreach ($def in $script:TweakDefs) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$def.Name)
            [void]$it.SubItems.Add([string]$def.Category)
            [void]$it.SubItems.Add('...')
            [void]$it.SubItems.Add($(if ($def.Restart) { $def.Restart } else { 'Immediately' }))
            [void]$it.SubItems.Add('')
            $it.Tag = $def
            $it.UseItemStyleForSubItems = $false
            [void]$ui.TweakList.Items.Add($it)
        }
        $ui.TweakList.EndUpdate()
        foreach ($it in @($ui.TweakList.Items)) {
            [void](Set-TweakRow $it $it.Tag)
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally {
        $ui.SuppressTweak = $false
        Clear-Busy 'Tweak status updated. Tick a tweak to turn it on, untick it to turn it off.'
    }
}

# Called when the user ticks or unticks a tweak: ticked = apply, unticked = revert
function Set-TweakFromItem($Item) {
    $ui = $script:UI
    $def = $Item.Tag
    $on = [bool]$Item.Checked
    $verb = if ($on) { 'Applying' } else { 'Reverting' }
    Write-Log "Tweak '$($def.Name)': $($verb.ToLower()) (requested in the Tweaks tab)."
    $ui.TweakBusy = $true
    Set-Busy "$verb '$($def.Name)'..."
    $failed = $null
    try {
        if ($on) { Invoke-TweakApply $def } else { Invoke-TweakRevert $def }
    } catch {
        $failed = $_.Exception.Message
        Write-Log "Tweak '$($def.Name)' $($verb.ToLower()) failed: $failed"
    } finally {
        $ui.TweakBusy = $false
    }
    $status = Set-TweakRow $Item $def
    if ($failed) {
        Clear-Busy "Couldn't change '$($def.Name)'."
        [void][System.Windows.Forms.MessageBox]::Show("Couldn't change '$($def.Name)':`n$failed", "$($script:AppName) - Tweaks",
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $expected = if ($on) { 'Applied' } else { 'Not applied' }
    if ($status -ne $expected -and $status -ne 'Partly applied') {
        Write-Log "Tweak '$($def.Name)': Windows reports '$status' after the change (expected '$expected')."
    }
    $when = if ($def.Restart) { " Takes full effect after: $($def.Restart.ToLower())." } else { '' }
    Clear-Busy "'$($def.Name)' is now: $status.$when"
    if ($def.Id -eq 'UltimatePlan') {
        $ui.PlanCache = $null
        if ($ui.EditorProfile) { Fill-PowerPlanCombo $ui.PerfPlan $ui.EditorProfile.Perf.PowerPlan $ui.EditorProfile.Perf.PowerPlanName }
    }
}

function Undo-AllTweaks {
    $ids = @($script:TweakBackups.Keys)
    if ($ids.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('This app has no saved tweak backups, so there is nothing to undo.', "$($script:AppName) - Tweaks")
        return
    }
    $defs = @($script:TweakDefs | Where-Object { $ids -contains $_.Id })
    $ans = [System.Windows.Forms.MessageBox]::Show(
        "Put back the original values for:`n`n- $((($defs | ForEach-Object { $_.Name }) -join "`n- "))",
        "$($script:AppName) - Tweaks", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Write-Log "Undoing all $($defs.Count) tweak(s) made by this app."
    foreach ($def in $defs) {
        try { Invoke-TweakRevert $def } catch { Write-Log "Tweak '$($def.Name)' revert failed: $($_.Exception.Message)" }
    }
    Refresh-TweakList
}

# Elevated with a different (admin) account? Then per-user tweaks land in that account, not yours.
function Get-InteractiveUserWarning {
    try {
        $ex = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop | Select-Object -First 1
        if (-not $ex) { return '' }
        $owner = Invoke-CimMethod -InputObject $ex -MethodName GetOwner -ErrorAction Stop
        if ($owner.User -and $owner.User -ine [Environment]::UserName) {
            Write-Log "Running as '$([Environment]::UserName)' but signed in as '$($owner.User)': per-user tweaks apply to '$([Environment]::UserName)'."
            return "Note: this app runs as '$([Environment]::UserName)' but you're signed in as '$($owner.User)'. Per-user tweaks (Game Mode, Game Bar recording, mouse acceleration) would change the '$([Environment]::UserName)' account, not yours."
        }
    } catch { Write-Log "Couldn't check the signed-in user: $($_.Exception.Message)" 'Debug' }
    return ''
}

# ---------- "Why can't games see this controller?" ----------
# Controllers DirectInput (games, joy.cpl) can see, as VID_xxxx&PID_xxxx strings
$script:DiApiOk = $true
$script:DiApiError = ''
$script:DiCache = $null
$script:SlotCache = @{}
$script:DiCacheTime = [DateTime]::MinValue

# Runs the DirectInput helper in its own PowerShell process and returns its output lines (or $null on failure)
function Invoke-DiHelper([string]$Mode, [string]$DevicePath = '') {
    $file = Join-Path $script:AppDir 'diprobe.ps1'
    # The helper loads the cached, hash-checked DLLs when available (fast); otherwise it compiles the source itself
    $dllDi = ''; $dllJoy = ''
    if ($script:UseTypeCache) {
        try { $dllDi = [string](Import-CachedType 'DiProbe' $script:DiProbeSource @() '' -NoLoad) } catch { }
        try { $dllJoy = [string](Import-CachedType 'JoyIdProbe' $script:JoyIdProbeSource @() '' -NoLoad) } catch { }
    }
    $text = "param([string]`$Mode, [string]`$DevicePath, [string]`$DllDi, [string]`$DllJoy)`r`n`$src = @'`r`n$($script:DiProbeSource)`r`n'@`r`n`$src2 = @'`r`n$($script:JoyIdProbeSource)`r`n'@`r`n" + @'
try {
    if ($DllDi -and (Test-Path -LiteralPath $DllDi)) { Add-Type -LiteralPath $DllDi -ErrorAction Stop } else { Add-Type -Language CSharp -IgnoreWarnings -ErrorAction Stop -TypeDefinition $src }
    if ($DllJoy -and (Test-Path -LiteralPath $DllJoy)) { Add-Type -LiteralPath $DllJoy -ErrorAction Stop } else { Add-Type -Language CSharp -IgnoreWarnings -ErrorAction Stop -TypeDefinition $src2 }
} catch { "ERR|compile: $($_.Exception.Message)"; exit 2 }
if ($Mode -eq 'notify') {
    [JoyIdProbe]::NotifyChanged()
    'DONE'
} elseif ($Mode -eq 'open') {
    "OPEN|$([DiProbe]::TryOpen($DevicePath, $false))|$([DiProbe]::TryOpen($DevicePath, $true))"
    "CAPS|$([DiProbe]::ReadCaps($DevicePath))"
} else {
    for ($id = 0; $id -lt 16; $id++) {
        $v = 0; $p = 0; $a = 0; $b = 0
        $r = [JoyIdProbe]::Probe($id, [ref]$v, [ref]$p, [ref]$a, [ref]$b)
        'SLOT|{0}|{1}|{2}|{3}' -f ($id + 1), $r, $a, $b
    }
    foreach ($d in @([DiProbe]::Enumerate())) { 'DEV|{0:X4}|{1:X4}|{2}|{3}' -f $d.Vid, $d.Pid, $d.Instance, $d.Product }
    if ([DiProbe]::LastError) { "ERR|$([DiProbe]::LastError)" }
    foreach ($d in @([DiProbe]::Enumerate(0))) { 'ALL|{0:X4}|{1:X4}|{2}|{3}' -f $d.Vid, $d.Pid, $d.Instance, $d.Product }
    'DONE'
}
'@
    try {
        $old = if (Test-Path -LiteralPath $file) { [System.IO.File]::ReadAllText($file) } else { '' }
        if ($old -ne $text) { [System.IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding($true))) }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = Join-Path $PSHOME 'powershell.exe'
        $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`" -Mode $Mode" + $(if ($DevicePath) { " -DevicePath `"$DevicePath`"" } else { '' }) + $(if ($dllDi) { " -DllDi `"$dllDi`"" } else { '' }) + $(if ($dllJoy) { " -DllJoy `"$dllJoy`"" } else { '' })
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $read = $proc.StandardOutput.ReadToEndAsync()
        $until = [DateTime]::UtcNow.AddSeconds(15)
        while (-not $proc.HasExited -and [DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        if (-not $proc.HasExited) {
            try { $proc.Kill() } catch { }
            $script:DiApiError = 'the DirectInput check timed out'
            Write-Log "DirectInput check: helper timed out."
            return $null
        }
        $lines = @(($read.Result -split "`r?`n") | Where-Object { $_ })
        $code = $proc.ExitCode
        $proc.Dispose()
        $err = @($lines | Where-Object { $_ -like 'ERR|*' } | ForEach-Object { $_.Substring(4) })
        if ($Mode -ne 'open' -and -not ($lines -contains 'DONE')) {
            if ($Mode -eq 'notify') { return $null }
            $script:DiApiError = if ($err.Count) { $err -join '; ' } else { "the DirectInput check helper crashed (exit code 0x{0:X8})" -f $code }
            Write-Log "DirectInput check failed: $($script:DiApiError)"
            return $null
        }
        if ($err.Count) { Write-Log "DirectInput check: $($err -join '; ')" 'Debug' }
        $script:DiApiError = ''
        return ,$lines
    } catch {
        $script:DiApiError = $_.Exception.Message
        Write-Log "DirectInput check couldn't run: $($_.Exception.Message)"
        return $null
    }
}

# Controllers DirectInput (games, joy.cpl) can see, as VID_xxxx&PID_xxxx strings. $null = check failed.
function Get-DirectInputVidPids([switch]$Fresh) {
    if (-not $Fresh -and $null -ne $script:DiCache -and ([DateTime]::UtcNow - $script:DiCacheTime).TotalSeconds -lt 5) { return ,$script:DiCache }
    $lines = Invoke-DiHelper 'enum'
    if ($null -eq $lines) { $script:DiCache = $null; $script:SlotCache = @{}; return $null }
    $list = @($lines | Where-Object { $_ -like 'DEV|*' } | ForEach-Object { $x = $_ -split '\|'; "VID_$($x[1])&PID_$($x[2])" })
    $slots = @{}
    foreach ($l in @($lines | Where-Object { $_ -like 'SLOT|*' })) {
        $x = $l -split '\|'
        $slots[[int]$x[1]] = @{ Result = [int]$x[2]; Axes = [int]$x[3]; Buttons = [int]$x[4] }
    }
    $script:SlotCache = $slots
    $script:DiKnownAll = @($lines | Where-Object { $_ -like 'ALL|*' } | ForEach-Object { $x = $_ -split '\|', 5; [pscustomobject]@{ VidPid = "VID_$($x[1])&PID_$($x[2])"; Guid = $x[3]; Name = $x[4] } })
    $script:DiInstances = @($lines | Where-Object { $_ -like 'DEV|*' } | ForEach-Object { $x = $_ -split '\|', 5; [pscustomobject]@{ VidPid = "VID_$($x[1])&PID_$($x[2])"; Guid = $x[3]; Name = $x[4] } })
    $script:DiCache = $list
    $script:DiCacheTime = [DateTime]::UtcNow
    return ,$list
}

function Get-HidInterfacePath([string]$InstanceId) {
    # HID\VID_x&PID_y&MI_00\C&123&0&0000 -> \\?\HID#VID_x&PID_y&MI_00#C&123&0&0000#{4d1e55b2-...}
    return '\\?\' + ($InstanceId -replace '\\', '#') + '#{4d1e55b2-f16f-11cf-88cb-001111000030}'
}

function Get-RegMultiString([string]$Path, [string]$Name) {
    try { return @((Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name) } catch { return @() }
}

# Turns "01:04|0|01:32/16,01:36/16" into readable lines, and adds likely causes DirectInput is known for
function Get-HidCapsReport([string]$Caps, $Causes) {
    $lines = @()
    if ($Caps -like 'ERR*') { return @("[?] Couldn't read how the controller describes itself ($Caps).") }
    $parts = $Caps -split '\|', 3
    $top = $parts[0]; $buttons = [int]$parts[1]
    $axes = @($parts[2] -split ',' | Where-Object { $_ })
    $usageNames = @{
        '01:30' = 'X'; '01:31' = 'Y'; '01:32' = 'Z'; '01:33' = 'Rx'; '01:34' = 'Ry'; '01:35' = 'Rz'
        '01:36' = 'Slider'; '01:37' = 'Dial'; '01:38' = 'Wheel'; '01:39' = 'Hat switch'
        '02:BA' = 'Rudder'; '02:BB' = 'Throttle'; '02:C4' = 'Accelerator'; '02:C5' = 'Brake'; '02:C8' = 'Steering'
    }
    $topName = switch ($top) { '01:04' { 'Joystick' } '01:05' { 'Gamepad' } '01:08' { 'Multi-axis controller' } default { "page/usage $top" } }
    $axisNames = @($axes | ForEach-Object { $u = ($_ -split '/')[0]; $n = $usageNames[$u]; if ($n) { "$n ($($_ -split '/' | Select-Object -Last 1)-bit)" } else { "unknown $u" } })
    $lines += "Device type: $topName ($top)"
    $lines += "Reports: $($axes.Count) value(s): $(if ($axisNames.Count) { $axisNames -join ', ' } else { 'none' }); $buttons button(s)"
    if ($top -notin @('01:04', '01:05', '01:08')) {
        $lines += '[PROBLEM] It does not identify as a joystick or gamepad, so DirectInput skips it.'
        $Causes.Add("The controller describes itself as $topName, not a joystick. Check the device type in the VPC Configuration tool.")
    }
    $unknown = @($axes | Where-Object { -not $usageNames[(($_ -split '/')[0])] })
    if ($unknown.Count) {
        $lines += "[!] $($unknown.Count) value(s) use usages DirectInput may not map: $($unknown -join ', ')"
        $Causes.Add('Some axes use usages DirectInput may not understand. In the VPC Configuration tool, assign the pedal axes to standard axes such as Z, Rx, Ry, Rz or Slider.')
    }
    $sim = @($axes | Where-Object { $_ -like '02:*' })
    if ($sim.Count -and $sim.Count -eq $axes.Count) {
        $lines += '[!] Every axis uses Simulation usages (Rudder/Brake/etc.). DirectInput can be picky with these.'
        $Causes.Add('All pedal axes use Simulation usages. Try switching them to standard axes (for example Rz for rudder, X/Y for toe brakes) in the VPC Configuration tool.')
    }
    if ($buttons -eq 0) {
        $lines += '[!] The controller reports no buttons. On some PCs DirectInput leaves such devices out of Game Controllers.'
        $Causes.Add('The pedals report no buttons. Adding one button (even unused) in the VPC Configuration tool is a known workaround, as is Reset cache for this controller afterwards.')
    }
    return $lines
}

function Invoke-ControllerDiagnosis($Row) {
    $dev = @($Row.Devices | Where-Object { $_.Status -eq 'Enabled' } | Select-Object -First 1)
    if ($dev.Count -eq 0) { $dev = @($Row.Devices | Select-Object -First 1) }
    $d = if ($dev.Count) { $dev[0] } else { $null }
    $out = [System.Collections.Generic.List[string]]::new()
    $causes = [System.Collections.Generic.List[string]]::new()
    $vp = [string]$Row.VidPid
    Set-Busy "Checking $($Row.Name)..."
    try {
        $out.Add("Controller: $($Row.Name)  ($vp)")
        if ($d) { $out.Add("Device: $($d.InstanceId)  [$($d.Status)]") } else { $out.Add('Device: not connected') }
        $out.Add("Joystick ID: $(if ($Row.Slot -gt 0) { $Row.Slot } else { 'none' })  -  $($Row.Status)")
        $out.Add('')

        # 1. DirectInput: the real "can games see it" test
        $di = Get-DirectInputVidPids -Fresh
        if ($null -eq $di) {
            $out.Add("[PROBLEM] DirectInput check failed: $($script:DiApiError)")
            if ($script:DiApiError -match 'crashed') { $causes.Add("The DirectInput check couldn't finish, so this report can't say whether games see the controller. If Game Controllers (joy.cpl) opens without crashing, DirectInput itself is working; please share this report.") }
        } else {
            $seen = @($di | Where-Object { $_ -eq $vp }).Count
            $out.Add("DirectInput (games, joy.cpl) sees $(@($di).Count) controller(s): $((@($di | Select-Object -Unique)) -join ', ')")
            if ($seen -gt 0) { $out.Add("[OK] DirectInput sees this controller.") }
            else {
                $out.Add("[PROBLEM] DirectInput does NOT see this controller.")
                $known = @($script:DiKnownAll | Where-Object { $_.VidPid -eq $vp })
                if ($known.Count) {
                    $out.Add("[!] DirectInput does know it ($($known[0].Guid) $($known[0].Name)) but reports it as NOT ATTACHED.")
                    $causes.Add("DirectInput has the controller on record but treats it as unplugged. Its saved records point at a device instance or ID that no longer matches; Reset all DirectInput data (with the controller's extra interfaces disabled) usually clears this.")
                } else {
                    $out.Add('[!] DirectInput has no record of it at all (not even as unplugged).')
                    $causes.Add('DirectInput cannot use the controller (see the checks below).')
                }
            }
        }
        $out.Add('')

        if ($d -and $d.Status -eq 'Enabled' -and $d.InstanceId -match '^HID\\') {
            # 2. Can the HID device be opened the way DirectInput opens it?
            $path = Get-HidInterfacePath $d.InstanceId
            $open = Invoke-DiHelper 'open' $path
            $parts = @(@($open) | Where-Object { $_ -like 'OPEN|*' } | Select-Object -First 1 | ForEach-Object { $_ -split '\|' })
            $q = if ($parts.Count -ge 3) { [int]$parts[1] } else { -1 }
            $rw = if ($parts.Count -ge 3) { [int]$parts[2] } else { -1 }
            $out.Add("Open test: query=$q, read/write=$rw  (0 = fine)")
            if ($q -ne 0) { $out.Add("[?] Couldn't open the device path at all (error $q).") }
            elseif ($rw -eq 32) { $out.Add('[PROBLEM] Another program has the controller open exclusively (sharing violation).'); $causes.Add('Another program holds the controller exclusively. Close the VPC Configuration tool, JoyToKey, Steam, Joystick Gremlin and similar tools, then click Reconnect controllers.') }
            elseif ($rw -eq 5) { $out.Add('[PROBLEM] Access denied when opening the controller. Something hides or blocks it (HidHide, HidGuardian or a filter driver).'); $causes.Add('The controller is blocked from normal programs (access denied).') }
            elseif ($rw -ne 0) { $out.Add("[?] Read/write open failed with error $rw.") }
            else { $out.Add('[OK] The controller can be opened normally.') }
            $capsLine = @(@($open) | Where-Object { $_ -like 'CAPS|*' } | Select-Object -First 1)
            if ($capsLine.Count) { foreach ($l in @(Get-HidCapsReport ($capsLine[0].Substring(5)) $causes)) { $out.Add($l) } }
            $out.Add('')
        }

        # 3. HidHide / HidGuardian
        $hh = 'HKLM:\SYSTEM\CurrentControlSet\Services\HidHide'
        if (Test-Path -LiteralPath $hh) {
            $active = $null
            try { $active = (Get-ItemProperty -LiteralPath "$hh\Parameters" -Name 'Active' -ErrorAction Stop).Active } catch { }
            $black = @(Get-RegMultiString "$hh\Parameters" 'BlacklistedDeviceInstancePaths')
            $hit = @($black | Where-Object { $_ -and $_ -match [regex]::Escape($vp) })
            $out.Add("HidHide is installed (hiding $(if ($active -eq 1) { 'ON' } elseif ($active -eq 0) { 'OFF' } else { 'state unknown' }), $($black.Count) device(s) on its hide list).")
            if ($hit.Count -gt 0) {
                $out.Add("[PROBLEM] This controller is on HidHide's hide list: $($hit -join '; ')")
                if ($active -ne 0) { $causes.Add('HidHide is hiding this controller. Open HidHide Configuration Client and untick it on the Devices tab, or untick "Enable device hiding".') }
            } else { $out.Add('[OK] Not on the HidHide hide list.') }
            $out.Add('')
        }
        if (Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\HidGuardian') {
            $out.Add('[!] HidGuardian (old ViGEm hider) is installed. It can hide controllers from games; uninstall it if you no longer use it.')
            $causes.Add('HidGuardian is installed and may be hiding the controller.')
            $out.Add('')
        }

        # 4. Filter drivers on the device, its parent and the HID class
        if ($d) {
            $ids = @([string]$d.InstanceId)
            try { $par = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data; if ($par) { $ids += [string]$par } } catch { }
            foreach ($id in $ids) {
                foreach ($k in @('DEVPKEY_Device_UpperFilters', 'DEVPKEY_Device_LowerFilters', 'DEVPKEY_Device_Service')) {
                    try {
                        $v = @((Get-PnpDeviceProperty -InstanceId $id -KeyName $k -ErrorAction Stop).Data | Where-Object { $_ })
                        if ($v.Count) { $out.Add("$($k -replace 'DEVPKEY_Device_', '') on $id : $($v -join ', ')") }
                    } catch { }
                }
            }
        }
        $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{745a17a0-74d3-11d0-b6fe-00a0c90f57da}'
        foreach ($n in @('UpperFilters', 'LowerFilters')) {
            $v = @(Get-RegMultiString $cls $n | Where-Object { $_ })
            if ($v.Count) {
                $out.Add("HID class $n : $($v -join ', ')")
                if ($v -match 'HidHide|HidGuardian|vjoy') { $causes.Add("A HID class filter ($($v -join ', ')) is installed and can hide controllers.") }
            }
        }
        $out.Add('')

        # 5. Programs known to grab or hide controllers
        $known = 'JoyToKey|VPC|VirpilConfigurator|joystick.?gremlin|Gremlin|steam|HidHide|DS4Windows|x360ce|vJoy|UCR|FreePIE|SimHub|TARGET|LGHUB|vpcSoftware'
        $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $known } | ForEach-Object { $_.ProcessName } | Select-Object -Unique)
        if ($procs.Count) { $out.Add("Running programs that can hold or hide controllers: $($procs -join ', ')") }
        $out.Add('')

        # 6. Saved joystick IDs of every connected controller
        $saved = @(Get-SavedJoyIds)
        if ($saved.Count) {
            $out.Add('Saved joystick IDs (DirectInput):')
            foreach ($sv in $saved) {
                $mine = if ($d -and $sv.Device.InstanceId -eq $d.InstanceId) { '  <- this controller' } else { '' }
                $out.Add("  $(if ($null -ne $sv.Id) { "ID $($sv.Id + 1)" } else { 'none' })  $($sv.Device.ActualProductName) [$($sv.Device.Status)]$mine")
            }
            if ($d) {
                $myId = Get-DeviceJoyId ([string]$d.InstanceId)
                $enabledCount = @($saved | Where-Object { $_.Device.Status -eq 'Enabled' }).Count
                if ($null -ne $myId -and $myId -ge $enabledCount) {
                    $out.Add("[!] This controller has saved ID $($myId + 1) although only $enabledCount controller(s) are enabled. Lower IDs are reserved by other or unplugged devices.")
                    $causes.Insert(0, "Its saved joystick ID ($($myId + 1)) sits behind IDs reserved by unplugged or disabled devices. Click Rebuild all IDs: it clears saved IDs of devices that aren't connected and numbers the connected ones 1, 2, 3... with enabled controllers first.")
                }
                $dupe = @($saved | Where-Object { $null -ne $myId -and $_.Id -eq $myId -and $_.Device.InstanceId -ne $d.InstanceId -and $_.Device.Status -eq 'Enabled' })
                if ($dupe.Count) {
                    $out.Add("[PROBLEM] Saved ID $($myId + 1) is also used by $((@($dupe | ForEach-Object { $_.Device.ActualProductName })) -join ', '). Only one of them is shown to games.")
                    $causes.Insert(0, 'Joystick ID clash: this controller has the same saved ID as another connected controller, so DirectInput shows only one of them. Click Fix problems to give it a free ID.')
                }
            }
            $out.Add('')
        }
        $allCal = @(Get-DiCalibEntries)
        if ($allCal.Count) {
            $out.Add('All saved DirectInput IDs (every model Windows remembers):')
            foreach ($ce in $allCal) {
                $nm = Get-OemDisplayName $ce.VidPid
                $present = @($script:DeviceCache | Where-Object { $_ -and ([string]$_.VidPid).ToUpperInvariant() -eq $ce.VidPid } | Select-Object -First 1)
                $st = if ($present.Count) { "[$($present[0].Status)]" } else { '[not connected]' }
                $out.Add("  $($ce.Root) $($ce.VidPid) #$($ce.Index): $(if ($null -ne $ce.Id) { "ID $($ce.Id + 1)" } else { 'no ID' })  $nm $st")
            }
            $out.Add('')
        } else {
            $out.Add('No saved DirectInput IDs found at all.')
            $out.Add('')
        }

        # 6b. Does the ID table agree with the saved IDs?
        $align = @(Get-JoyTableAlignment $di)
        if ($align.Count) {
            $out.Add('Saved ID vs ID table vs games (enabled controllers):')
            foreach ($al in @($align | Sort-Object Slot)) {
                $ownerName = if (-not $al.SlotOwner) { 'empty' } elseif ($al.Aligned) { 'this controller' } else { "$($al.SlotOwner) $(Get-OemDisplayName $al.SlotOwner)" }
                $out.Add(("  ID {0,-3} {1,-36} table slot: {2,-40} games see it: {3}" -f $(if ($al.Slot) { $al.Slot } else { '-' }), $al.Device.ActualProductName, $ownerName, $(if ($al.Visible) { 'yes' } else { 'NO' })))
            }
            $hidden = @($align | Where-Object { -not $_.Visible })
            $visibleOk = @($align | Where-Object { $_.Visible })
            if ($hidden.Count -and @($hidden | Where-Object { $_.Aligned }).Count -eq 0) {
                $out.Add('[PROBLEM] Every controller games can''t see has an ID-table slot that is empty or holds a different controller.')
                $causes.Insert(0, "The ID table is out of step with the saved IDs: the slot for this controller's saved ID is empty or holds another controller. Click Fix problems to line the table up with the saved IDs.")
            }
            $out.Add('')
        }

        # 7. Instance GUIDs: DirectInput lists only one controller per GUID
        if ($script:DiInstances) {
            $out.Add('DirectInput instance GUIDs (controllers games see):')
            foreach ($inst in $script:DiInstances) { $out.Add("  $($inst.Guid)  $($inst.VidPid)  $($inst.Name)") }
        }
        $vpcModels = @(@($vp) + @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and $_.Status -eq 'Enabled' } | ForEach-Object { ([string]$_.VidPid).ToUpperInvariant() }) | Where-Object { $_ } | Select-Object -Unique)
        $out.Add('Saved DirectInput records for the enabled controllers:')
        foreach ($m in $vpcModels) {
            $recs = @(Get-DiModelRecords $m)
            if ($recs.Count -eq 0) { $out.Add("  $m : (none)"); continue }
            foreach ($rc in $recs) { $out.Add("  $m  $($rc.Where)  $($rc.Name) = $($rc.Value)") }
        }
        # Is THIS interface the one DirectInput registered for the model, or another interface of the same device?
        if ($d) {
            $myTail = ([string]$d.InstanceId -split '\\')[-1].ToUpperInvariant()
            $regTails = @(Get-DiModelRecords $vp | Where-Object { $_.Where -eq 'DeviceInstances' } | ForEach-Object { ([string]$_.Name).ToUpperInvariant() })
            $script:PnpIfaceCache = $null
            $others = @(Get-OtherActiveInterfaces $vp @([string]$d.InstanceId))
            $allIf = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.Present -and $_.InstanceId -like 'HID\*' -and $_.InstanceId.ToUpperInvariant().Contains($vp) -and $_.InstanceId -ne $d.InstanceId })
            if ($allIf.Count) {
                $out.Add("Other HID interfaces of this device:")
                foreach ($o in $allIf) {
                    $tail = ($o.InstanceId -split '\\')[-1].ToUpperInvariant()
                    $mark = if ($regTails -contains $tail) { '  <- registered with DirectInput for this model' } else { '' }
                    $out.Add("  $($o.FriendlyName) [$($o.Status)]  $($o.InstanceId)$mark")
                }
            }
            if ($regTails.Count -and $regTails -notcontains $myTail) {
                $wrong = @($allIf | Where-Object { $regTails -contains (($_.InstanceId -split '\\')[-1].ToUpperInvariant()) })
                if ($wrong.Count) {
                    $out.Add("[PROBLEM] DirectInput registered another interface of this device ($($wrong[0].InstanceId)) instead of its joystick interface.")
                    $causes.Insert(0, "Two HID interfaces of this device share its VID/PID, and DirectInput registered the other one ($($wrong[0].FriendlyName)) instead of the joystick. Disable that interface (Devices tab: tick Show all USB HID devices, select it, click Disable), then click Reconnect controllers. If the device loses a feature (lights, display), re-enable it.")
                } else {
                    $out.Add("[!] DirectInput's record for this model lists instance(s) $($regTails -join ', '), not this one ($myTail).")
                }
            }
            $out.Add('')
        }
        $gc = @(Get-DiGuidClashes)
        foreach ($g in $gc) {
            $who = (@($g.Records | ForEach-Object { "$($_.VidPid) $($_.Where)\$($_.Name)" }) -join '; ')
            $out.Add("[PROBLEM] The same GUID $($g.Guid) is saved for different controllers: $who")
            if (@($g.Records | Where-Object { $_.VidPid -eq $vp }).Count) {
                $causes.Insert(0, "GUID clash: this controller's saved DirectInput GUID is also saved for another connected controller, so DirectInput shows only one of them. Click Fix problems to give it a new one.")
            }
        }
        $out.Add('')

        # 8. DirectInput's per-model settings
        foreach ($loc in @("HKCU:\$($script:JoyPropsBase)\Joystick\OEM\$vp", "HKLM:\$($script:JoyPropsBase)\Joystick\OEM\$vp", "HKCU:\$($script:JoyPropsBase)\DirectInput\$vp")) {
            if (-not (Test-Path -LiteralPath $loc)) { continue }
            $p = Get-ItemProperty -LiteralPath $loc
            $vals = @($p.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object {
                $val = if ($_.Value -is [byte[]]) { ($_.Value | ForEach-Object { $_.ToString('X2') }) -join ' ' } else { [string]$_.Value }
                "$($_.Name)=$val"
            })
            $subs = @(Get-ChildItem -LiteralPath $loc -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName })
            $out.Add("$($loc -replace 'System\\CurrentControlSet\\Control\\MediaProperties\\PrivateProperties', '...'): $($vals -join '; ')$(if ($subs.Count) { "  [subkeys: $($subs -join ', ')]" })")
        }
    } finally { Clear-Busy 'Check finished.' }

    $diVisible = ($null -ne $di -and @($di | Where-Object { $_ -eq $vp }).Count -gt 0)
    if ($diVisible -and $causes.Count) {
        $out.Insert(0, '(The [!] / [PROBLEM] notes below are informational: games can already see this controller.)')
        $causes.Clear()
    }
    $summary = if ($causes.Count) { "Likely cause:`n- $($causes -join "`n- ")" }
               elseif ($diVisible) { 'No problem: games can see this controller through DirectInput, and it should be listed in Game Controllers (joy.cpl).' }
               else { "No known blocker was found. Try Reset cache for this controller, then Rebuild all IDs. If it still fails, copy this report and share it." }
    Write-Log "Diagnosis for $($Row.Name): $($summary -replace "`n", ' ')"
    $out.Insert(0, '')
    $out.Insert(0, $summary)
    Show-DiagnosisWindow "Why can't games see $($Row.Name)?" ($out -join "`r`n")
}

function Show-DiagnosisWindow([string]$Title, [string]$Text) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = $Title; $f.Size = UiSz 860 560; $f.StartPosition = 'CenterParent'; $f.Font = $script:UI.Font
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Multiline = $true; $tb.ReadOnly = $true; $tb.ScrollBars = 'Both'; $tb.WordWrap = $true
    $tb.Font = New-Object System.Drawing.Font('Consolas', 9); $tb.BackColor = $script:Theme.Surface; $tb.ForeColor = $script:Theme.Text
    $tb.Location = UiPt 12 12; $tb.Size = UiSz 820 450; $tb.Anchor = 'Top,Bottom,Left,Right'; $tb.Text = $Text
    $copy = New-UiButton 'Copy report' 616 472 110 30 'Bottom,Right'
    $copy.Add_Click({ [System.Windows.Forms.Clipboard]::SetText($this.FindForm().Controls[0].Text) })
    $close = New-UiButton 'Close' 732 472 100 30 'Bottom,Right' $true
    $close.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $f.AcceptButton = $close; $f.CancelButton = $close
    $f.Controls.AddRange(@($tb, $copy, $close))
    try { Set-ModernStyle $f } catch { }
    [void]$f.ShowDialog($script:UI.Form)
    $f.Dispose()
}

# ---------- Joystick IDs tab ----------
function Fill-JoyIdList {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready -or -not $ui.IdList) { return }
    if ($null -eq $script:DeviceCache) {
        $ui.IdProblems.Text = 'Looking for controllers...'
        return
    }
    $rows = @(Get-JoyIdRows)
    $ui.IdRows = $rows
    $keep = -1
    if ($ui.IdList.SelectedIndices.Count -gt 0) { $keep = $ui.IdList.SelectedIndices[0] }
    $lv = $ui.IdList
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($r in $rows) {
            if ($r.Kind -eq 'Empty' -and -not $ui.IdShowEmpty.Checked) { continue }
            $idText = if ($r.Slot -gt 0) { [string]$r.Slot } else { '-' }
            $it = New-Object System.Windows.Forms.ListViewItem($idText)
            [void]$it.SubItems.Add($r.Status)
            [void]$it.SubItems.Add([string]$r.Name)
            [void]$it.SubItems.Add(($r.VidPid -replace '^VID_', '' -replace '&PID_', ':'))
            [void]$it.SubItems.Add([string]$r.Sees)
            [void]$it.SubItems.Add([string]$r.Users)
            $it.UseItemStyleForSubItems = $false
            $it.Tag = $r
            switch ($r.Kind) {
                'OK'        { $it.SubItems[1].ForeColor = $script:Theme.Ok }
                'Broken'    { $it.SubItems[1].ForeColor = $script:Theme.Bad }
                'Missing'   { $it.SubItems[1].ForeColor = $script:Theme.Bad }
                'Clash'     { $it.SubItems[1].ForeColor = $script:Theme.Bad }
                'NoIdOk'    { $it.SubItems[1].ForeColor = $script:Theme.Ok }
                'XInputOk'  { $it.SubItems[1].ForeColor = $script:Theme.Ok }
                'Duplicate' { $it.SubItems[1].ForeColor = $script:Theme.Warn }
                'Stale'     { $it.SubItems[1].ForeColor = $script:Theme.Warn }
                'Partial'   { $it.SubItems[1].ForeColor = $script:Theme.Warn }
                default     { $it.SubItems[1].ForeColor = $script:Theme.Muted }
            }
            [void]$lv.Items.Add($it)
        }
        if ($keep -ge 0 -and $keep -lt $lv.Items.Count) { $lv.Items[$keep].Selected = $true }
    } finally { $lv.EndUpdate() }

    $bad = @($rows | Where-Object { $_.Kind -in @('Broken', 'Missing', 'Clash') })
    $warn = @($rows | Where-Object { $_.Kind -in @('Stale', 'Duplicate') })
    $res = @($rows | Where-Object { $_.Kind -eq 'Reserved' })
    $lines = @()
    if ($script:SlotCache.Count -eq 0) { $lines += "Windows' joystick check couldn't run, so IDs are listed without testing them." }
    if ($script:DiApiError) { $lines += "DirectInput check failed: $($script:DiApiError)." }
    $badNames = (@($bad | ForEach-Object { $_.Name }) | Select-Object -Unique) -join ', '
    $clashRows = @($bad | Where-Object { $_.Kind -eq 'Clash' })
    if ($clashRows.Count -gt 0) { $lines += "$((@($clashRows | ForEach-Object { $_.Name })) -join ', ') can't be seen by games because another connected controller has the same saved joystick ID. Click Fix problems to give it a free ID." }
    elseif (@($bad | Where-Object { $_.Kind -eq 'Broken' }).Count -gt 0) { $lines += "Controller(s) with a broken ID: $badNames. Click Fix problems." }
    elseif ($bad.Count -gt 0) { $lines += "Games can't see: $badNames. Click Fix problems (it closes tools such as JoyToKey and the VPC software, reconnects the controller, then reopens your profile's apps). If that doesn't help, click Diagnose." }
    $noid = @($rows | Where-Object { $_.Kind -eq 'NoIdOk' })
    if ($noid.Count -gt 0) { $lines += "$((@($noid | ForEach-Object { $_.Name })) -join ', ') can be seen by games but has no joy.cpl ID yet. Opening Game Controllers usually assigns one." }
    if ($warn.Count -gt 0) { $lines += "$($warn.Count) leftover ID(s) for controllers that aren't connected or are listed twice. Fix problems clears them." }
    if ($res.Count -gt 0) { $lines += "$($res.Count) ID(s) belong to controllers a profile has disabled, so they can't be tested now. Activate the profile that uses them to check them." }
    $xok = @($rows | Where-Object { $_.Kind -eq 'XInputOk' })
    if ($lines.Count -eq 0) { $lines += 'No problems found. Every connected controller has a working ID.' }
    if ($xok.Count -gt 0) { $lines += "$((@($xok | ForEach-Object { $_.Name }) | Select-Object -Unique) -join ', '): Xbox-style, read by games through XInput, so it needs no joy.cpl ID." }
    $consolePads = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and ((Test-IsXInputController $_) -or [string]$_.VidPid -like 'VID_054C&*' -or [string]$_.VidPid -like 'VID_057E&*' -or [string]$_.VidPid -like 'VID_28DE&*') })
    if ($consolePads.Count -gt 0) { $lines += (Get-SteamInputText) }
    $ui.IdProblems.Text = $lines -join "`n"
    $ui.IdProblems.ForeColor = if ($bad.Count -gt 0) { $script:Theme.Bad } elseif ($warn.Count -gt 0) { $script:Theme.Warn } else { $script:Theme.Ok }
    $ui.BtnIdFix.Enabled = ($bad.Count + $warn.Count) -gt 0
    Update-JoyIdButtons
}

function Get-SelectedJoyIdRow {
    $ui = $script:UI
    if (-not $ui -or $ui.IdList.SelectedItems.Count -eq 0) { return $null }
    return $ui.IdList.SelectedItems[0].Tag
}

function Update-JoyIdButtons {
    $ui = $script:UI
    $r = Get-SelectedJoyIdRow
    $hasEntry = ($r -and $r.Slot -gt 0 -and $r.VidPid)
    $canMove = ($hasEntry -or ($r -and @($r.Devices).Count -gt 0))
    $ui.BtnIdMove.Enabled = [bool]$canMove
    Set-UiEnabled $ui.IdMoveTo ([bool]$canMove)
    $ui.BtnIdClear.Enabled = [bool]$hasEntry
    $ui.BtnIdReset.Enabled = [bool]($r -and $r.VidPid)
    $ui.BtnIdDiag.Enabled = [bool]($r -and $r.VidPid)
}

# Re-reads devices, then the table (the table alone is cheap; a full rescan catches plug/unplug changes)
function Refresh-JoyIds([bool]$Rescan = $true) {
    if ($Rescan) { Request-DeviceScan $false } else { Fill-JoyIdList }
}

# Runs a repair, then rescans so the list shows the result
function Invoke-JoyIdAction([scriptblock]$Action) {
    if ($script:UI.ScanRunning) {
        [void][System.Windows.Forms.MessageBox]::Show('A device scan is still running. Try again in a moment.', $script:AppName)
        return
    }
    try { & $Action } catch {
        Write-Log "Joystick IDs action failed: $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show("That didn't work: $($_.Exception.Message)", "$($script:AppName) - Joystick IDs")
    }
    Refresh-JoyIds $true
}

# ---------- USB Ports tab ----------
function Get-UsbNodeName($N) {
    $name = if ($N.Friendly) { $N.Friendly } elseif ($N.Desc) { $N.Desc } else { $N.Id }
    return ($name -replace '^@[^;]+;', '')
}

function Test-UsbHub($N) {
    return ($N.Id -match '^USB\\ROOT_HUB' -or $N.Service -match '^(usbhub|usbhub3|USBHUB3)$' -or (Get-UsbNodeName $N) -match '(?i)\bhub\b')
}

function Get-UsbPortText($N) {
    if ($N.Location -match 'Port_#0*(\d+)\.Hub_#0*(\d+)') { return "port $($Matches[1])" }
    return ''
}

# Builds the USB part of the device tree: @{ Nodes = id -> node; Kids = id -> [ids]; Roots = [host controller ids] }
function Get-UsbTree {
    $all = @([DevTree]::Walk())
    $byId = @{}
    $kids = @{}
    foreach ($n in $all) {
        $byId[$n.Id] = $n
        if ($n.ParentId) {
            if (-not $kids.ContainsKey($n.ParentId)) { $kids[$n.ParentId] = [System.Collections.Generic.List[string]]::new() }
            $kids[$n.ParentId].Add($n.Id)
        }
    }
    $roots = @($all | Where-Object { $_.Id -match '^USB\\ROOT_HUB' } | ForEach-Object { $_.ParentId } | Where-Object { $_ } | Select-Object -Unique)
    return @{ Nodes = $byId; Kids = $kids; Roots = $roots }
}

function Get-GameControllerIdSet {
    $set = @{}
    foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })) { $set[([string]$g.InstanceId).ToUpperInvariant()] = $g }
    return $set
}

# True if the node or anything below it is a game controller
function Test-UsbBranchHasGame([hashtable]$Tree, [string]$Id, [hashtable]$Games, [hashtable]$Memo) {
    if ($Memo.ContainsKey($Id)) { return $Memo[$Id] }
    $hit = $Games.ContainsKey($Id.ToUpperInvariant())
    if (-not $hit -and $Tree.Kids.ContainsKey($Id)) {
        foreach ($k in $Tree.Kids[$Id]) { if (Test-UsbBranchHasGame $Tree $k $Games $Memo) { $hit = $true; break } }
    }
    $Memo[$Id] = $hit
    return $hit
}

# Counts USB devices (not hubs, not interfaces) below a node
function Get-UsbDeviceCount([hashtable]$Tree, [string]$Id) {
    $count = 0
    if (-not $Tree.Kids.ContainsKey($Id)) { return 0 }
    foreach ($k in $Tree.Kids[$Id]) {
        $n = $Tree.Nodes[$k]
        if ($n.Id -like 'USB\*' -and $n.Id -notmatch '&MI_[0-9A-F]{2}\\' -and -not (Test-UsbHub $n)) { $count++ }
        if ($n.Id -like 'USB\*') { $count += Get-UsbDeviceCount $Tree $k }
    }
    return $count
}

function Fill-UsbTree {
    $ui = $script:UI
    if (-not $ui -or -not $ui.UsbTree) { return }
    if (-not $script:UsbTreeOk) { $ui.UsbSummary.Text = "The USB tree couldn't be loaded: $($script:UsbTreeError)"; return }
    Set-Busy 'Reading the USB tree...'
    try {
        $tree = Get-UsbTree
        $games = Get-GameControllerIdSet
        $memo = @{}
        $onlyGames = $ui.UsbOnlyGames.Checked
        $details = $ui.UsbDetails.Checked
        $tv = $ui.UsbTree
        $tv.BeginUpdate()
        $tv.Nodes.Clear()
        $lines = [System.Collections.Generic.List[string]]::new()
        $script:UsbTreeText = [System.Collections.Generic.List[string]]::new()
        $script:UsbPaths = @{}

        $addNode = $null
        $addNode = {
            param($ParentNodes, [string]$Id, [string[]]$Path, [int]$Indent)
            $n = $tree.Nodes[$Id]
            $isGame = $games.ContainsKey($Id.ToUpperInvariant())
            $isHub = Test-UsbHub $n
            $isUsb = $Id -like 'USB\*'
            $isHid = $Id -like 'HID\*'
            $isIface = ($Id -match '&MI_[0-9A-F]{2}\\')
            $hasGame = Test-UsbBranchHasGame $tree $Id $games $memo
            if ($onlyGames -and -not $hasGame) { return }
            $show = $isGame -or $isHub -or ($isUsb -and (-not $isIface -or $details -or $hasGame)) -or ($details -and ($isHid -or $isUsb))
            $name = Get-UsbNodeName $n
            $port = Get-UsbPortText $n
            $label = $name
            if ($isHub -and $Id -notmatch '^USB\\ROOT_HUB') {
                $c = Get-UsbDeviceCount $tree $Id
                $label = "[HUB] $name  ($c device(s) below)"
            } elseif ($Id -match '^USB\\ROOT_HUB') {
                $label = "[ROOT HUB] $name"
            } elseif ($isGame) {
                $g = $games[$Id.ToUpperInvariant()]
                $label = "[GAME CONTROLLER] $($g.ActualProductName)$(if ($g.Status -ne 'Enabled') { '  (disabled)' })"
            }
            if ($port) { $label += "   - $port" }
            if ($n.Problem -gt 0 -and $n.Problem -ne 22) { $label += "   ! problem code $($n.Problem)" }
            $here = $ParentNodes
            $newPath = $Path
            if ($show) {
                $tn = New-Object System.Windows.Forms.TreeNode($label)
                $tn.Tag = $Id
                $tn.ToolTipText = "$Id`n$($n.Location)"
                if ($isGame) { $tn.ForeColor = $script:Theme.Accent2Text; $tn.BackColor = $script:Theme.AccentBg }
                elseif ($isHub) { $tn.ForeColor = $(if ($script:IsDark) { [System.Drawing.Color]::FromArgb(230, 170, 80) } else { [System.Drawing.Color]::FromArgb(120, 80, 0) }) }
                elseif ($n.Problem -eq 22) { $tn.ForeColor = $script:Theme.Muted }
                [void]$ParentNodes.Add($tn)
                if ($hasGame) { $tn.Expand() }
                $here = $tn.Nodes
                $script:UsbTreeText.Add((' ' * ($Indent * 2)) + $label)
                $step = if ($isGame) { $null } elseif ($isHub -or ($isUsb -and -not $isIface)) { "$name$(if ($port) { " ($port)" })" } else { $null }
                if ($step) { $newPath = @($Path) + @($step) }
                if ($isGame) { $script:UsbPaths[$Id.ToUpperInvariant()] = @($Path) }
                $Indent++
            } elseif ($isGame) {
                $script:UsbPaths[$Id.ToUpperInvariant()] = @($Path)
            }
            if ($tree.Kids.ContainsKey($Id)) {
                foreach ($k in $tree.Kids[$Id]) { & $addNode $here $k $newPath $Indent }
            }
        }

        $ctlNo = 0
        foreach ($r in $tree.Roots) {
            $ctlNo++
            $rn = $tree.Nodes[$r]
            $hasGame = Test-UsbBranchHasGame $tree $r $games $memo
            if ($onlyGames -and -not $hasGame) { continue }
            $devCount = Get-UsbDeviceCount $tree $r
            $label = "[USB CONTROLLER $ctlNo] $(Get-UsbNodeName $rn)  ($devCount USB device(s))"
            $tn = New-Object System.Windows.Forms.TreeNode($label)
            $tn.Tag = $r; $tn.ForeColor = $script:Theme.Header
            [void]$tv.Nodes.Add($tn)
            $tn.Expand()
            $script:UsbTreeText.Add($label)
            foreach ($k in @($tree.Kids[$r])) { & $addNode $tn.Nodes $k @("USB controller $ctlNo") 1 }
        }
        $tv.EndUpdate()

        # Summary: where each game controller is plugged in
        foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController } | Sort-Object ActualProductName)) {
            $p = $script:UsbPaths[([string]$g.InstanceId).ToUpperInvariant()]
            if ($null -eq $p) { $lines.Add("$($g.ActualProductName): not found in the USB tree (not connected?)"); continue }
            $hubs = @($p | Where-Object { $_ -match '(?i)hub' -and $_ -notmatch '(?i)root hub' })
            $note = if ($hubs.Count) { "  [through $($hubs.Count) hub(s)]" } else { '  [direct]' }
            $lines.Add("$($g.ActualProductName)$(if ($g.Status -ne 'Enabled') { ' (disabled)' }): $($p -join ' > ')$note")
        }
        $total = 0; foreach ($r in $tree.Roots) { $total += Get-UsbDeviceCount $tree $r }
        $lines.Insert(0, "$($tree.Roots.Count) USB controller(s), $total USB device(s) connected in total.")
        # Per controller: how busy it is and which game controllers sit on it (pick a quiet one for problem devices)
        $ctl = 0
        $perCtl = @()
        foreach ($r in $tree.Roots) {
            $ctl++
            $cnt = Get-UsbDeviceCount $tree $r
            $onIt = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and $script:UsbPaths[([string]$_.InstanceId).ToUpperInvariant()] -and $script:UsbPaths[([string]$_.InstanceId).ToUpperInvariant()][0] -eq "USB controller $ctl" } | ForEach-Object { $_.ActualProductName })
            $busy = if ($cnt -ge 12) { '  << busy' } elseif ($cnt -le 2) { '  << quiet: good for a problem device' } else { '' }
            $perCtl += "  USB controller $($ctl): $cnt device(s)$(if ($onIt.Count) { "; game controllers: $($onIt -join ', ')" })$busy"
        }
        $lines.Insert(1, ($perCtl -join "`r`n"))
        $lines.Insert(2, '')
        $ui.UsbSummary.Text = $lines -join "`r`n"
        Write-Log "USB tree read: $($tree.Roots.Count) controller(s), $total device(s)." 'Debug'
    } catch {
        $ui.UsbSummary.Text = "Couldn't read the USB tree: $($_.Exception.Message)"
        Write-Log "USB tree error: $($_.Exception.Message)"
    } finally {
        try { $ui.UsbTree.EndUpdate() } catch { }
        Clear-Busy 'USB tree updated.'
    }
}

# ---------- Log tab ----------
function Refresh-LogView {
    $ui = $script:UI
    if (-not $ui -or -not $ui.LogBox) { return }
    $text = ''
    if (Test-Path -LiteralPath $script:LogPath) {
        try { $text = (Get-Content -LiteralPath $script:LogPath -Tail 500 -ErrorAction Stop) -join "`r`n" } catch { $text = "Couldn't read the log: $($_.Exception.Message)" }
    } else { $text = '(The log is empty.)' }
    if ($ui.LogBox.Text -ne $text) {
        $ui.LogBox.Text = $text
        $ui.LogBox.SelectionStart = $ui.LogBox.TextLength
        $ui.LogBox.ScrollToCaret()
    }
}

# ---------- Running-process picker (for triggers and apps to close) ----------
function Show-ProcessPicker([string]$Title) {
    Set-Busy 'Listing running programs...'
    $rows = @()
    try {
        $seen = @{}
        foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
            try {
                if ($proc.Id -le 4 -or $seen.ContainsKey($proc.ProcessName)) { continue }
                $path = $null
                try { $path = $proc.MainModule.FileName } catch { }
                if (-not $path -or $path -like "$env:SystemRoot\*") { continue }
                $seen[$proc.ProcessName] = $true
                $rows += [pscustomobject]@{ Name = $proc.ProcessName; Title = [string]$proc.MainWindowTitle; Path = $path }
            } catch { } finally { $proc.Dispose() }
        }
    } finally { Clear-Busy }
    $rows = @($rows | Sort-Object @{ Expression = { if ($_.Title) { 0 } else { 1 } } }, Name)

    $f = New-Object System.Windows.Forms.Form
    $f.Text = $Title
    $f.Size = UiSz 760 520
    $f.StartPosition = 'CenterParent'
    $f.MinimizeBox = $false
    $f.ShowInTaskbar = $false
    $f.Font = $script:UI.Font
    $lbl = New-UiLabel 'Programs with a window are listed first. Tick one or more, then click Add.' 12 12 720
    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = UiPt 12 36; $txt.Size = UiSz 720 24; $txt.Anchor = 'Top,Left,Right'
    $lv = New-UiListView 12 66 720 360 @('Program', 160, 'Window title', 220, 'Path', 320) $true
    $ok = New-UiButton 'Add' 532 438 100 30 'Bottom,Right' $true
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-UiButton 'Cancel' 640 438 92 30 'Bottom,Right'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $f.Controls.AddRange(@($lbl, $txt, $lv, $ok, $cancel))

    $fill = {
        $lv.BeginUpdate(); $lv.Items.Clear()
        foreach ($r in $rows) {
            if ($txt.Text -and ("$($r.Name) $($r.Title) $($r.Path)" -notlike "*$($txt.Text)*")) { continue }
            $it = New-Object System.Windows.Forms.ListViewItem([string]$r.Name)
            [void]$it.SubItems.Add([string]$r.Title); [void]$it.SubItems.Add([string]$r.Path)
            $it.Tag = $r.Path
            [void]$lv.Items.Add($it)
        }
        $lv.EndUpdate()
    }
    & $fill
    $txt.Add_TextChanged({ & $fill })
    $picked = @()
    try { Set-ModernStyle $f } catch { }
    if ($f.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $picked = @($lv.CheckedItems | ForEach-Object { [string]$_.Tag })
        if ($picked.Count -eq 0 -and $lv.SelectedItems.Count -gt 0) { $picked = @([string]$lv.SelectedItems[0].Tag) }
    }
    $f.Dispose()
    return $picked
}

# Adds paths to one of a profile's lists (TriggerExes / SecondaryExes / Perf.CloseApps) and saves
function Add-ProfilePaths([string]$Which, [string[]]$Paths) {
    $p = $script:UI.EditorProfile
    if (-not $p -or -not $Paths -or $Paths.Count -eq 0) { return }
    $current = switch ($Which) { 'Trig' { @($p.TriggerExes) } 'Sec' { @($p.SecondaryExes) } 'Close' { @($p.Perf.CloseApps) } }
    $set = [System.Collections.Generic.List[string]]::new()
    foreach ($x in $current) { if ($x -and -not ($set -contains $x)) { $set.Add([string]$x) } }
    foreach ($x in $Paths) { if ($x -and -not ($set -contains $x)) { $set.Add([string]$x) } }
    switch ($Which) {
        'Trig'  { $p.TriggerExes = @($set); Fill-PathList $script:UI.TrigList $p.TriggerExes }
        'Sec'   { $p.SecondaryExes = @($set); Fill-PathList $script:UI.SecList $p.SecondaryExes }
        'Close' { $p.Perf.CloseApps = @($set); Fill-PathList $script:UI.CloseList $p.Perf.CloseApps }
    }
    Save-Config
    Rebuild-ContextMenu
    $script:UI.ProfileSub.Text = Get-ProfileSubtitle $p
    Write-Log "Updated '$($p.Name)' ($Which): $($Paths -join ', ')."
}

function Remove-ProfilePaths([string]$Which, $ListBox) {
    $p = $script:UI.EditorProfile
    if (-not $p -or $ListBox.SelectedItems.Count -eq 0) { return }
    $remove = @($ListBox.SelectedItems | ForEach-Object { [string]$_ })
    switch ($Which) {
        'Trig'  { $p.TriggerExes = @($p.TriggerExes | Where-Object { $remove -notcontains $_ }); Fill-PathList $ListBox $p.TriggerExes }
        'Sec'   { $p.SecondaryExes = @($p.SecondaryExes | Where-Object { $remove -notcontains $_ }); Fill-PathList $ListBox $p.SecondaryExes }
        'Close' { $p.Perf.CloseApps = @($p.Perf.CloseApps | Where-Object { $remove -notcontains $_ }); Fill-PathList $ListBox $p.Perf.CloseApps }
    }
    Save-Config
    Rebuild-ContextMenu
    $script:UI.ProfileSub.Text = Get-ProfileSubtitle $p
}

# One column of the Triggers & Apps page: group box, list, and buttons
function New-PathGroup([string]$Title, [string]$Hint, [string]$Which) {
    $gb = New-Object System.Windows.Forms.GroupBox
    $gb.Text = $Title; $gb.Dock = 'Fill'; $gb.Padding = New-Object System.Windows.Forms.Padding(8)
    $hintLabel = New-Object System.Windows.Forms.Label
    $hintLabel.Text = $Hint; $hintLabel.Dock = 'Top'; $hintLabel.Height = 36; $hintLabel.ForeColor = $script:Theme.Muted
    $lb = New-Object System.Windows.Forms.ListBox
    $lb.Dock = 'Fill'; $lb.SelectionMode = 'MultiExtended'; $lb.HorizontalScrollbar = $true; $lb.IntegralHeight = $false
    $flow = New-Object System.Windows.Forms.FlowLayoutPanel
    $flow.Dock = 'Bottom'; $flow.Height = 76; $flow.Padding = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $bFile = New-UiButton 'Add .exe...' 0 0 96 28
    $bRun = New-UiButton 'Add running...' 0 0 104 28
    $bRem = New-UiButton 'Remove' 0 0 76 28
    $bFile.Tag = $Which; $bRun.Tag = $Which; $bRem.Tag = $Which
    if ($script:UI.Tip) {
        $what = switch ($Which) { 'Trig' { 'trigger program' } 'Sec' { 'companion app' } default { 'program to close' } }
        $script:UI.Tip.SetToolTip($bFile, "Pick a $what from its .exe file.")
        $script:UI.Tip.SetToolTip($bRun, "Pick a $what from the programs running right now.")
        $script:UI.Tip.SetToolTip($bRem, 'Removes the selected entries from this list.')
        $script:UI.Tip.SetToolTip($lb, $Hint)
    }
    $flow.Controls.AddRange(@($bFile, $bRun, $bRem))
    $gb.Controls.Add($lb); $gb.Controls.Add($flow); $gb.Controls.Add($hintLabel)
    $lb.BringToFront()

    $bFile.Add_Click({
        param($s, $e)
        $files = Select-MultipleExes 'Select program(s)'
        if ($files.Count -gt 0) { Add-ProfilePaths ([string]$s.Tag) $files }
    })
    $bRun.Add_Click({
        param($s, $e)
        $files = Show-ProcessPicker 'Add a running program'
        if ($files.Count -gt 0) { Add-ProfilePaths ([string]$s.Tag) $files }
    })
    $bRem.Add_Click({
        param($s, $e)
        $lb = switch ([string]$s.Tag) { 'Trig' { $script:UI.TrigList } 'Sec' { $script:UI.SecList } 'Close' { $script:UI.CloseList } }
        Remove-ProfilePaths ([string]$s.Tag) $lb
    })
    return @{ Group = $gb; List = $lb; Flow = $flow }
}

# ---------- Dashboard tab ----------
function New-DashCard([System.Windows.Forms.Control]$Parent, [string]$Title, [int]$X, [int]$Y, [int]$W, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = UiPt $X $Y; $p.Size = UiSz $W $H; $p.BackColor = $script:Theme.Surface
    $p.Add_Paint({ param($s, $e) $pen = New-Object System.Drawing.Pen($script:Theme.Border); $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1)); $pen.Dispose() })
    $bar = New-Object System.Windows.Forms.Panel
    $bar.Location = UiPt 0 0; $bar.Size = UiSz 4 $H; $bar.BackColor = $script:Theme.Muted
    $t = New-UiLabel $Title.ToUpper() 14 8 ($W - 20) 16
    $t.ForeColor = $script:Theme.Muted; $t.Font = $script:UI.FontSmall
    $v = New-UiLabel '' 13 24 ($W - 20) 28
    $v.Font = $script:UI.FontH2; $v.AutoEllipsis = $true
    $sb = New-UiLabel '' 14 54 ($W - 20) ($H - 58)
    $sb.ForeColor = $script:Theme.Muted; $sb.Font = $script:UI.FontSmall
    $p.Controls.AddRange(@($bar, $t, $v, $sb))
    $Parent.Controls.Add($p)
    return @{ Panel = $p; Bar = $bar; Value = $v; Sub = $sb }
}

function Set-DashCard($Card, [string]$Value, [string]$Sub, [System.Drawing.Color]$Color) {
    if ($Card.Value.Text -ne $Value) { $Card.Value.Text = $Value }
    if ($Card.Sub.Text -ne $Sub) { $Card.Sub.Text = $Sub }
    $Card.Bar.BackColor = $Color
    $Card.Value.ForeColor = if ($Color -eq $script:Theme.Muted) { $script:Theme.Text } else { $Color }
}

# Names of every running process (lower case), for "trigger running" checks
function Get-RunningProcessSet {
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
        try { [void]$set.Add($p.ProcessName) } catch { } finally { $p.Dispose() }
    }
    return ,$set
}

function Fill-DashProfileCombo {
    $ui = $script:UI
    $prev = [string]$ui.DashProfile.SelectedItem
    $ui.DashProfile.Items.Clear()
    foreach ($p in $script:Profiles) { [void]$ui.DashProfile.Items.Add([string]$p.Name) }
    $want = if ($script:ManualOverrideName) { $script:ManualOverrideName } elseif ($script:ActiveProfileName) { $script:ActiveProfileName } else { $prev }
    $idx = if ($want) { $ui.DashProfile.Items.IndexOf($want) } else { -1 }
    if ($idx -lt 0 -and $ui.DashProfile.Items.Count -gt 0) { $idx = 0 }
    $ui.DashProfile.SelectedIndex = $idx
}

function Update-DashActivateButton {
    $ui = $script:UI
    $name = [string]$ui.DashProfile.SelectedItem
    $ui.BtnDashActivate.Enabled = [bool]$name
    $ui.BtnDashActivate.Text = if ($name -and $script:ManualOverrideName -eq $name) { 'Release manual override' } else { 'Activate (manual)' }
    $ui.BtnDashPause.Text = if ($script:IsPaused) { 'Resume poller' } else { 'Pause poller' }
}

function Update-Dashboard {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready -or -not $ui.DashProfiles) { return }
    $now = Get-Date
    $running = Get-RunningProcessSet
    $T = $script:Theme

    # ----- Profile card -----
    if ($script:IsPaused) {
        $val = if ($script:ActiveProfileName) { $script:ActiveProfileName } else { 'Idle' }
        Set-DashCard $ui.CardProfile $val "Poller paused - profiles won't switch automatically.`nSession: $($script:SessionSwitches) switch(es) since $($script:SessionStart.ToString('HH:mm'))" $T.Warn
    } elseif ($script:ActiveProfileName) {
        $how = if ($script:ManualOverrideName) { 'Manual override' } else {
            $p = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
            $hit = @(Get-ProcessNamesFromPaths $p.TriggerExes | Where-Object { $running.Contains($_) })
            if ($hit.Count -gt 0) { "Triggered by $($hit[0]).exe" } else { 'Automatic' }
        }
        $since = if ($script:ActiveSince) { Format-Duration ($now - $script:ActiveSince).TotalSeconds } else { '' }
        Set-DashCard $ui.CardProfile $script:ActiveProfileName "$how - active for $since`nSession: $($script:SessionSwitches) switch(es) since $($script:SessionStart.ToString('HH:mm'))" $(if ($script:ManualOverrideName) { $T.Accent } else { $T.Ok })
    } else {
        Set-DashCard $ui.CardProfile 'Idle' "No trigger program is running.`nSession: $($script:SessionSwitches) switch(es) since $($script:SessionStart.ToString('HH:mm'))" $T.Muted
    }

    # ----- Controllers card -----
    $managed = @(Get-AllManagedDeviceIds)
    if ($null -eq $script:DeviceCache) {
        Set-DashCard $ui.CardCtl "$($managed.Count) managed" "Not scanned yet. Click Rescan devices." $T.Muted
    } else {
        $games = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })
        $enabled = @($games | Where-Object { $_.Status -eq 'Enabled' }).Count
        $connectedManaged = @($managed | Where-Object { $id = $_; $script:DeviceCache | Where-Object { $_ -and ([string]$_.InstanceId) -ieq $id } }).Count
        $missing = $managed.Count - $connectedManaged
        $sub = "$($games.Count) connected, $($managed.Count) used by profiles"
        if ($missing -gt 0) { $sub += "`n$missing profile controller(s) not connected" } else { $sub += "`nLast scan $($ui.LastScanTime)" }
        Set-DashCard $ui.CardCtl "$enabled of $($games.Count) enabled" $sub $(if ($missing -gt 0) { $T.Warn } else { $T.Ok })
    }

    # ----- Mic card -----
    if (-not $script:PttActive) {
        $why = if ($script:PttSuspended) { 'Suspended from the Mic Hotkeys tab' } else { 'Not set up for the current profile' }
        Set-DashCard $ui.CardMic 'Off' $why $T.Muted
    } else {
        $open = [PushToTalk]::IsMicOpen
        Set-DashCard $ui.CardMic $(if ($open) { 'LIVE' } else { 'MUTED' }) "$($script:PttStatus)" $(if ($open) { $T.Bad } else { $T.Ok })
    }

    # ----- System card (refreshed less often: powercfg is slower) -----
    if (-not $ui.DashPlanTime -or ($now - $ui.DashPlanTime).TotalSeconds -ge 10) {
        $ui.DashPlanTime = $now
        $active = Get-PowerPlans | Where-Object { $_.Active } | Select-Object -First 1
        $ui.DashPlanName = if ($active) { $active.Name } else { 'Unknown plan' }
    }
    $changes = @()
    if ($script:PerfState) {
        if ($script:PerfState.PowerPrev) { $changes += 'power plan' }
        if ($script:PerfState.UsbScheme) { $changes += 'USB suspend off' }
        if ($script:PerfState.MousePrev) { $changes += 'mouse accel off' }
        $closedApps = @($script:PerfState.Closed | Where-Object { $_ })
        if ($closedApps.Count -gt 0) { $changes += "$($closedApps.Count) app(s) closed" }
    }
    $perfLine = if ($changes.Count -gt 0) { "Profile changes: $($changes -join ', ')" } else { 'No profile performance changes active' }
    Set-DashCard $ui.CardSys $ui.DashPlanName "$perfLine`n$($script:TweakBackups.Count) tweak(s) applied here  |  $($script:LastUpdateResult)" $(if ($changes.Count -gt 0) { $T.Accent } else { $T.Muted })

    # ----- Audio line -----
    $ap = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    $outN = if ($ap -and $ap.AudioOutputName) { $ap.AudioOutputName } elseif ($script:DefaultAudio.OutputName) { "$($script:DefaultAudio.OutputName) (main default)" } else { "(not managed)" }
    $inN  = if ($ap -and $ap.AudioInputName) { $ap.AudioInputName } elseif ($script:DefaultAudio.InputName) { "$($script:DefaultAudio.InputName) (main default)" } else { "(not managed)" }
    $ui.DashAudio.Text = "Audio:  output $outN    |    input $inN"

    # ----- Profiles table -----
    $lv = $ui.DashProfiles
    $lv.BeginUpdate()
    try {
        while ($lv.Items.Count -gt $script:Profiles.Count) { $lv.Items.RemoveAt($lv.Items.Count - 1) }
        for ($i = 0; $i -lt $script:Profiles.Count; $i++) {
            $p = $script:Profiles[$i]
            if ($i -ge $lv.Items.Count) {
                $it = New-Object System.Windows.Forms.ListViewItem('')
                for ($c = 0; $c -lt 6; $c++) { [void]$it.SubItems.Add('') }
                $it.UseItemStyleForSubItems = $false
                [void]$lv.Items.Add($it)
            }
            $it = $lv.Items[$i]
            $trig = @(Get-ProcessNamesFromPaths $p.TriggerExes | Where-Object { $running.Contains($_) })
            if ($script:ActiveProfileName -eq $p.Name) {
                $status = if ($script:ManualOverrideName -eq $p.Name) { 'Active (manual)' } else { 'Active' }
                $color = if ($script:ManualOverrideName -eq $p.Name) { $T.Accent } else { $T.Ok }
            } elseif ($trig.Count -gt 0) { $status = 'Trigger running'; $color = $T.Warn }
            else { $status = 'Idle'; $color = $T.Muted }
            $ids = @($p.DeviceIds)
            $ctl = if ($null -eq $script:DeviceCache) { "?/$($ids.Count)" } else {
                $conn = @($ids | Where-Object { $id = $_; $script:DeviceCache | Where-Object { $_ -and ([string]$_.InstanceId) -ieq $id } }).Count
                "$conn/$($ids.Count)"
            }
            $st = if ($script:ProfileStats.ContainsKey($p.Name)) { $script:ProfileStats[$p.Name] } else { $null }
            $vals = @(
                [string]$p.Name,
                $status,
                $ctl,
                $(if ($trig.Count -gt 0) { ($trig | ForEach-Object { "$_.exe" }) -join ', ' } else { '-' }),
                [string]$(if ($st) { $st.Activations } else { 0 }),
                (Format-Duration (Get-ProfileActiveSeconds $p.Name)),
                $(if ($script:ActiveProfileName -eq $p.Name) { 'now' } elseif ($st) { Format-Ago $st.LastActive } else { 'never' })
            )
            for ($c = 0; $c -lt $vals.Count; $c++) { if ($it.SubItems[$c].Text -ne $vals[$c]) { $it.SubItems[$c].Text = $vals[$c] } }
            $it.SubItems[1].ForeColor = $color
        }
    } finally { $lv.EndUpdate() }

    # ----- Recent activity (from the log) -----
    if (-not $ui.DashLogTime -or ($now - $ui.DashLogTime).TotalSeconds -ge 3) {
        $ui.DashLogTime = $now
        $lines = @()
        if (Test-Path -LiteralPath $script:LogPath) {
            try { $lines = @(Get-Content -LiteralPath $script:LogPath -Tail 80 -ErrorAction Stop | Where-Object { $_ -notmatch '\[DEBUG\]' }) } catch { }
        }
        [array]::Reverse($lines)
        $lines = @($lines | Select-Object -First 40 | ForEach-Object { $_ -replace '^\d{4}-\d{2}-\d{2} (\d{2}:\d{2}:\d{2})\s+\[INFO \]\s+', '$1   ' })
        $key = $lines -join "`n"
        if ($key -ne $ui.DashLogKey) {
            $ui.DashLogKey = $key
            $ui.DashActivity.BeginUpdate()
            $ui.DashActivity.Items.Clear()
            foreach ($l in $lines) { [void]$ui.DashActivity.Items.Add($l) }
            if ($lines.Count -eq 0) { [void]$ui.DashActivity.Items.Add('(Nothing logged yet, or logging is set to Disabled.)') }
            $ui.DashActivity.EndUpdate()
        }
    }
    Update-DashActivateButton
}

# ---------- Controller Test tab ----------
function Get-JoyLabel($Dev) {
    $name = [string]$Dev.Name
    $extra = ''
    if (-not $Dev.IsXInput) {
        if ($Dev.InstanceId) {
            $cached = @($script:DeviceCache) | Where-Object { $_ -and ([string]$_.InstanceId) -ieq [string]$Dev.InstanceId } | Select-Object -First 1
            if ($cached -and $cached.ActualProductName) { $name = [string]$cached.ActualProductName }
            $users = Get-DeviceUsers ([string]$Dev.InstanceId)
            if ($users) { $extra = "   - used by: $users" }
        }
        $name += '   [{0:X4}:{1:X4}]' -f [int]$Dev.Vid, [int]$Dev.Pid
    }
    return "$name$extra"
}

# The profile picked next to "Display all joystick axes enabled for this profile" (item 0 = whichever is active)
function Get-JoyTargetProfile {
    $ui = $script:UI
    $i = $ui.JoyProfile.SelectedIndex
    if ($i -le 0) { return $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1 }
    if ($i - 1 -lt $script:Profiles.Count) { return $script:Profiles[$i - 1] }
    return $null
}

function Fill-JoyProfileCombo {
    $ui = $script:UI
    $prev = [string]$ui.JoyProfile.SelectedItem
    $ui.JoySuppress = $true
    try {
        $ui.JoyProfile.Items.Clear()
        [void]$ui.JoyProfile.Items.Add('(Active profile)')
        foreach ($p in $script:Profiles) { [void]$ui.JoyProfile.Items.Add([string]$p.Name) }
        $idx = if ($prev) { $ui.JoyProfile.Items.IndexOf($prev) } else { -1 }
        $ui.JoyProfile.SelectedIndex = if ($idx -ge 0) { $idx } else { 0 }
    } finally { $ui.JoySuppress = $false }
}

# Shows "Activate 'X'" when the chosen profile isn't active (its controllers are disabled), or "Release" when it's on manually
# ---------- Test mode: every game controller switched on, poller paused, profile state put back afterwards ----------
$script:AllOnTest = $null

function Update-AllOnButton {
    $ui = $script:UI
    if (-not $ui -or -not $ui.BtnJoyAllOn) { return }
    if ($script:AllOnTest) {
        $ui.BtnJoyAllOn.Text = 'Restore profile state'
        $ui.BtnJoyAllOn.FlatStyle = 'Flat'; $ui.BtnJoyAllOn.BackColor = $script:Theme.Warn; $ui.BtnJoyAllOn.ForeColor = [System.Drawing.Color]::White
        $ui.BtnJoyAllOn.FlatAppearance.MouseOverBackColor = $script:Theme.Warn; $ui.BtnJoyAllOn.FlatAppearance.BorderSize = 0
    } else {
        $ui.BtnJoyAllOn.Text = 'Enable all controllers'
        Set-SecondaryButton $ui.BtnJoyAllOn
    }
}

function Enable-AllControllersForTest {
    if ($script:AllOnTest) { return }
    if ($null -eq $script:DeviceCache) {
        [void][System.Windows.Forms.MessageBox]::Show('The controller list is still loading. Try again in a few seconds.', $script:AppName)
        Request-DeviceScan $false
        return
    }
    $off = @(Get-PresentGameControllers | Where-Object { $_.Status -ne 'Enabled' })
    $script:AllOnTest = @{ WasPaused = $script:IsPaused; Enabled = @($off | ForEach-Object { [string]$_.InstanceId }) }
    $script:IsPaused = $true
    Write-Log "Test mode: enabling all game controllers ($($off.Count) were disabled); poller paused."
    Set-Busy 'Enabling all controllers...'
    try {
        $n = 0
        foreach ($d in $off) {
            $n++
            $script:UI.StatusText.Text = "Enabling $n of $($off.Count): $($d.ActualProductName)"
            Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { Clear-Busy "All controllers enabled ($($off.Count) switched on). The poller is paused until you click Restore profile state." }
    Update-AllOnButton
    Update-ManagerHeader
    Request-DeviceScan $false
}

function Restore-AfterAllControllersTest {
    $t = $script:AllOnTest
    if (-not $t) { return }
    $script:AllOnTest = $null
    $script:IsPaused = [bool]$t.WasPaused
    Set-Busy 'Putting the profile state back...'
    try {
        Restore-ProfileDeviceState
        # Anything we switched on that no profile state covers (e.g. no profile active) goes back off
        if (-not $script:ActiveProfileName) {
            foreach ($id in @($t.Enabled)) { Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
        }
    } finally { Clear-Busy 'Profile state restored.' }
    Write-Log 'Test mode ended: profile state restored.'
    Update-AllOnButton
    Update-ManagerHeader
    Request-DeviceScan $false
}

function Update-JoyActivateButton($Prof) {
    $ui = $script:UI
    $b = $ui.BtnJoyActivate
    if (-not $ui.JoyAll.Checked -or -not $ui.JoyRunning -or -not $Prof) { $b.Visible = $false; return }
    if ($script:ManualOverrideName -eq $Prof.Name) {
        $b.Text = "Release '$($Prof.Name)'"; $b.Tag = 'release'; $b.Visible = $true
        Set-SecondaryButton $b
    } elseif ($script:ActiveProfileName -ne $Prof.Name) {
        $b.Text = "Activate '$($Prof.Name)'"; $b.Tag = 'activate'; $b.Visible = $true
        Set-PrimaryButton $b
    } else {
        $b.Visible = $false   # already active automatically (a trigger program is running)
    }
}

function Set-JoySelection {
    $ui = $script:UI
    $ui.JoyLastActive = $script:ActiveProfileName
    $ui.JoyLastManual = $script:ManualOverrideName
    $ui.BtnJoyActivate.Visible = $false
    if ($ui.JoyAll.Checked) {
        # Every controller of the chosen profile, in the profile's order
        Set-UiEnabled $ui.JoyCombo $false
        Set-UiEnabled $ui.JoyProfile $true
        $prof = Get-JoyTargetProfile
        $devs = @([JoyMonitor]::GetDevices())
        $keys = @(); $missing = @()
        if ($prof) {
            foreach ($id in @($prof.DeviceIds)) {
                $m = $devs | Where-Object { $_.InstanceId -and ([string]$_.InstanceId) -ieq [string]$id } | Select-Object -First 1
                if ($m) { $keys += [string]$m.Key }
                else {
                    $c = @($script:DeviceCache) | Where-Object { $_ -and ([string]$_.InstanceId) -ieq [string]$id } | Select-Object -First 1
                    $missing += $(if ($c) { [string]$c.ActualProductName } else { [string]$id })
                }
            }
            $note = "Profile '$($prof.Name)': showing $($keys.Count) of $(@($prof.DeviceIds).Count) controller(s)."
            if ($missing.Count -gt 0) {
                if ($script:ActiveProfileName -ne $prof.Name) {
                    $note += "  '$($prof.Name)' isn't active, so its controllers are disabled. Click Activate '$($prof.Name)' above to switch it on."
                } else {
                    $note += "  Not sending input (unplugged or disabled): $($missing -join ', ')."
                }
            }
            Update-JoyActivateButton $prof
        } else {
            $note = if ($ui.JoyProfile.SelectedIndex -le 0) { 'No profile is active right now. Pick a profile from the list, or activate one.' } else { 'Pick a profile.' }
        }
        $ui.JoyShownKeys = $keys
        $ui.JoyView.Note = $note
        $ui.JoyView.DeviceKeys = [string[]]$keys
        $ui.BtnJoyRumble.Enabled = $false
        $ui.BtnJoyReset.Enabled = ($keys.Count -gt 0)
    } else {
        Set-UiEnabled $ui.JoyCombo $true
        Set-UiEnabled $ui.JoyProfile $false
        $ui.JoyView.DeviceKeys = $null
        $ui.JoyView.Note = $null
        $i = $ui.JoyCombo.SelectedIndex
        $key = if ($i -ge 0 -and $i -lt $ui.JoyComboKeys.Count) { [string]$ui.JoyComboKeys[$i] } else { '' }
        $ui.JoyView.DeviceKey = $key
        $ui.JoyShownKeys = @()
        $dev = [JoyMonitor]::GetDevice($key)
        $ui.BtnJoyRumble.Enabled = [bool]($dev -and $dev.IsXInput)
        $ui.BtnJoyReset.Enabled = [bool]$dev
    }
    $ui.JoyView.Invalidate()
}

function Fill-JoyCombo {
    if (-not $script:JoyAvailable) { return }
    $ui = $script:UI
    $devs = @([JoyMonitor]::GetDevices())
    $current = $ui.JoyView.DeviceKey
    if ($ui.JoyWantInstance) {
        $match = $devs | Where-Object { $_.InstanceId -and ([string]$_.InstanceId) -ieq [string]$ui.JoyWantInstance } | Select-Object -First 1
        if ($match) { $current = $match.Key }
        $ui.JoyWantInstance = $null
    }
    $ui.JoySuppress = $true
    try {
        $ui.JoyCombo.Items.Clear()
        $ui.JoyComboKeys = [System.Collections.ArrayList]::new()
        $seen = @{}
        foreach ($d in $devs) {
            $label = Get-JoyLabel $d
            if ($seen.ContainsKey($label)) { $seen[$label]++; $label = "$label   #$($seen[$label])" } else { $seen[$label] = 1 }
            [void]$ui.JoyCombo.Items.Add($label)
            [void]$ui.JoyComboKeys.Add([string]$d.Key)
        }
        if ($devs.Count -eq 0) {
            [void]$ui.JoyCombo.Items.Add('(No controllers found yet - move a stick or press a button)')
            [void]$ui.JoyComboKeys.Add('')
        }
        $idx = $ui.JoyComboKeys.IndexOf([string]$current)
        $ui.JoyCombo.SelectedIndex = if ($idx -ge 0) { $idx } else { 0 }
    } finally { $ui.JoySuppress = $false }
    $ui.JoyVersion = [JoyMonitor]::Version
    Set-JoySelection
}

# Shows whether the reader is running and enables the controls that need it
function Update-JoyReaderUi {
    $ui = $script:UI
    if (-not $script:JoyAvailable -or -not $ui -or -not $ui.BtnJoyReader) { return }
    $on = [bool]$ui.JoyRunning
    $ui.BtnJoyReader.Text = if ($on) { 'Stop reader' } else { 'Start reader' }
    if ($on) {
        $ui.JoyReaderState.Text = 'Reader: running'
        $ui.JoyReaderState.ForeColor = $script:Theme.Ok
        $ui.JoyView.EmptyText = "Pick a controller above. If yours isn't listed, move a stick or press a button."
        $ui.BtnJoyRefresh.Enabled = $true
        $ui.JoyAll.Enabled = $true
    } else {
        $ui.JoyReaderState.Text = if ($ui.JoyUserStopped) { 'Reader: stopped' } else { 'Reader: not started' }
        $ui.JoyReaderState.ForeColor = $script:Theme.Muted
        $ui.JoyView.DeviceKeys = $null
        $ui.JoyView.DeviceKey = ''
        $ui.JoyView.EmptyText = 'The reader is stopped, so controllers are not being read. Click Start reader to begin again.'
        foreach ($c in @($ui.JoyCombo, $ui.BtnJoyRefresh, $ui.BtnJoyReset, $ui.BtnJoyRumble, $ui.JoyAll, $ui.JoyProfile)) { $c.Enabled = $false }
        $ui.BtnJoyActivate.Visible = $false
        $ui.JoyView.Invalidate()
    }
}

function Start-JoyTest([switch]$Force) {
    try { Update-SteamInputNote } catch { }
    $ui = $script:UI
    if (-not $script:JoyAvailable) { return }
    if ($ui.JoyUserStopped -and -not $Force) { Update-JoyReaderUi; return }   # stopped by the user: stay stopped
    if ($ui.JoyRunning) {
        # Coming back to the tab: the reader kept running, just resume the view
        if (-not $ui.JoyViewing) {
            $ui.JoyViewing = $true
            [void][PushToTalk]::DrainKeyEvents()
            [PushToTalk]::KeyEventsEnabled = $ui.JoyKeys.Checked
            $ui.JoyView.StartView()
            $ui.JoyTimer.Start()
            Update-JoyReaderUi
            Fill-JoyProfileCombo
            Fill-JoyCombo
        }
        return
    }
    if (-not [JoyMonitor]::Start()) {
        $ui.StatusText.Text = "Controller test couldn't start: $([JoyMonitor]::LastError)"
        Write-Log "Controller test couldn't start: $([JoyMonitor]::LastError)"
        return
    }
    if ([JoyMonitor]::LastError) { Write-Log "Controller test: $([JoyMonitor]::LastError)" }
    $ui.JoyRunning = $true
    $ui.JoyViewing = $true
    [void][PushToTalk]::DrainKeyEvents()
    [PushToTalk]::KeyEventsEnabled = $ui.JoyKeys.Checked
    $ui.JoyView.StartView()
    $ui.JoyTimer.Start()
    Update-JoyReaderUi
    Fill-JoyProfileCombo
    Fill-JoyCombo
    Write-Log 'Controller test started.' 'Debug'
}

# Leaving the tab: stop drawing and stop listing keys, but keep reading controllers (no re-detection on return)
function Suspend-JoyTest {
    $ui = $script:UI
    if (-not $script:JoyAvailable -or -not $ui -or -not $ui.JoyViewing) { return }
    $ui.JoyViewing = $false
    try { $ui.JoyView.StopView(); $ui.JoyTimer.Stop() } catch { }
    [PushToTalk]::KeyEventsEnabled = $false
}

function Stop-JoyTest {
    $ui = $script:UI
    if (-not $script:JoyAvailable -or -not $ui -or -not $ui.JoyRunning) { return }
    $ui.JoyRunning = $false
    $ui.JoyViewing = $false
    try { $ui.JoyView.StopView(); $ui.JoyTimer.Stop() } catch { }
    [PushToTalk]::KeyEventsEnabled = $false
    [JoyMonitor]::Stop()
    Update-JoyReaderUi
    Write-Log 'Controller test stopped.' 'Debug'
}

function Update-JoyEvents {
    $ui = $script:UI
    if (-not $ui.JoyRunning) { return }
    if ([JoyMonitor]::Version -ne $ui.JoyVersion) { Fill-JoyCombo }
    elseif ($ui.JoyAll.Checked -and ($ui.JoyLastActive -ne $script:ActiveProfileName -or $ui.JoyLastManual -ne $script:ManualOverrideName)) { Set-JoySelection }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in [JoyMonitor]::DrainEvents()) {
        $tab = ([string]$raw).IndexOf("`t")
        $key = if ($tab -gt 0) { ([string]$raw).Substring(0, $tab) } else { '' }
        $text = if ($tab -gt 0) { ([string]$raw).Substring($tab + 1) } else { [string]$raw }
        if ($ui.JoyAll.Checked -and $key -and ($ui.JoyShownKeys -notcontains $key)) { continue }
        $lines.Add($text)
    }
    $keys = [PushToTalk]::DrainKeyEvents()
    if ($ui.JoyKeys.Checked) {
        $stamp = Get-Date -Format 'HH:mm:ss.fff'
        foreach ($c in $keys) {
            $vk = [Math]::Abs([int]$c)
            $lines.Add("$stamp   Keyboard/mouse:  $(Get-PttKeyName $vk) $(if ($c -gt 0) { 'pressed' } else { 'released' })")
        }
    }
    if ($lines.Count -eq 0) { return }
    $lb = $ui.JoyEvents
    $lb.BeginUpdate()
    foreach ($l in $lines) { $lb.Items.Insert(0, $l) }
    while ($lb.Items.Count -gt 400) { $lb.Items.RemoveAt($lb.Items.Count - 1) }
    $lb.EndUpdate()
}

# ---------- Window construction ----------
# ---------- Tooltips: what every tab, button and option does ----------
$script:UiTipText = [ordered]@{
    # Header
    BtnPause        = 'Stops (or restarts) the automatic profile switching. While paused, nothing is enabled or disabled automatically.'
    BtnSettings     = 'Startup, updates, notifications, logging and performance options.'
    ProfilePill     = 'The profile that is active right now. MANUAL means you activated it yourself; IDLE means no profile is active.'
    MicPill         = 'Microphone state from the mic hotkeys: MUTED, LIVE, or OFF when no hotkey mode is active.'
    # Dashboard
    DashProfile     = 'Pick a profile to activate by hand with the button next to it.'
    BtnDashActivate = 'Turns the chosen profile on now, whatever is running. It stays on until you release it.'
    BtnDashPause    = 'Stops (or restarts) the automatic profile switching.'
    BtnDashScan     = 'Looks for connected controllers again (useful after plugging something in).'
    BtnDashTest     = 'Opens the Controller Test tab to see live axes and buttons.'
    BtnDashUpdate   = 'Checks GitHub for a newer version of this app.'
    DashProfiles    = 'Every profile with its status, controllers, trigger programs and usage stats.'
    # Profiles
    PDispVib        = 'Sets NVIDIA digital vibrance (or saturation on a dedicated AMD card) while this profile is active; the driver default comes back afterwards.'
    BtnPerfCores    = 'Choose which CPU cores the trigger programs may use. Many CS2 players keep the game off core 0.'
    PerfBg          = 'While this profile is active, the apps listed below run at a lower priority so the game gets the CPU first. Their priority is put back afterwards.'
    ProfileList     = 'Your profiles, grouped by category. Click the arrow on a category to open or close it, right-click for more. When several trigger programs run at once, the profile nearest the top wins.'
    PCat            = 'Puts this profile in a category. Categories group profiles here and in the tray menu, and hold settings their profiles can share.'
    PInherit        = 'Ticked: this page uses the category settings, and changes to the category apply here too. Unticked: the profile uses its own settings again (what it had before comes back).'
    BtnNew          = 'Create a profile (in the selected category) or a new category.'
    BtnDup          = 'Copies the selected profile (controllers, apps, audio, mic and performance settings).'
    BtnDelete       = 'Deletes the selected profile.'
    BtnUp           = 'Moves the selected profile up (higher priority when several trigger programs run).'
    BtnDown         = 'Moves the selected profile down (lower priority).'
    BtnRename       = 'Renames the selected profile.'
    BtnImport       = 'Loads profiles from a file exported earlier (or on another PC).'
    BtnExport       = 'Saves the selected profile(s) to a file you can back up or share.'
    ProfileManual   = 'Activates the selected profile now, or releases it if it is already active by hand.'
    CtlList         = 'Tick the controllers this profile uses. Ticked ones are enabled while it is active; the order of ticked rows is the order used below.'
    BtnCtlUp        = 'Moves the selected controller earlier in the order.'
    BtnCtlDown      = 'Moves the selected controller later in the order.'
    BtnCtlRefresh   = 'Looks for connected controllers again.'
    CtlAllHid       = 'Also lists other HID devices (not just game controllers), so they can be added to this profile. Keyboards and mice are never offered.'
    CtlRelated      = 'Off (default): only the ticked controllers are switched. On: their other interfaces under the same VID/PID (a dash''s lights, a stick''s vendor channel) are also turned off when the profile is off and on when it''s active.'
    CtlEnforce      = 'When the profile activates, re-enables its controllers one at a time in the order above, so games number them the same way every time.'
    CtlDelay        = 'Pause between controllers when re-enabling them in order (milliseconds).'
    BtnOrderNow     = 'Re-enables this profile''s controllers in order right now.'
    BtnJoy          = 'Opens Windows'' Game Controllers (joy.cpl) to check what games see.'
    BtnCtlSave      = 'Saves this profile''s controller selection and order.'
    CloseRestart    = 'Reopens the programs closed by this profile once it ends.'
    PAudOut         = 'Default speakers/headphones while this profile is active (leave empty to keep the main default).'
    PAudIn          = 'Default microphone while this profile is active (leave empty to keep the main default).'
    BtnPAudRefresh  = 'Reloads the list of audio devices.'
    BtnPAudSave     = 'Saves this profile''s audio choices.'
    BtnMicProfile   = 'Edits the mic hotkeys of the profile selected in the list below.'
    MicList         = 'Mic hotkeys of each profile. Double-click a profile to edit them.'
    PerfPlan        = 'Windows power plan to use while this profile is active.'
    PerfUsb         = 'Turns off USB selective suspend while active, so controllers aren''t put to sleep mid-game.'
    PerfMouse       = 'Turns off mouse acceleration (Enhance pointer precision) while active.'
    PerfDns         = 'Flushes the DNS cache when the profile activates.'
    PerfPrio        = 'CPU priority given to the trigger program while it runs.'
    BtnPerfSave     = 'Saves this profile''s performance settings.'
    # Devices
    BtnDevRefresh   = 'Looks for connected controllers and devices again.'
    DevAllHid       = 'Also lists every other USB HID device, keyboards and mice included (those are shown for information only).'
    BtnDevEnable    = 'Enables the selected device(s) in Windows.'
    BtnDevDisable   = 'Disables the selected device(s) in Windows. Keyboards and mice are never disabled.'
    BtnDevCopy      = 'Copies the selected device''s instance ID to the clipboard.'
    BtnDevHide      = 'Hides the selected devices from every profile''s controller list (for things like Bluetooth LE entries you never want to pick). Hidden devices stay listed here, greyed out; select them and click Unhide to bring them back. Right-click for more, including Copy instance ID.'
    BtnDevJoy       = 'Opens Windows'' Game Controllers (joy.cpl).'
    BtnDevMgr       = 'Opens Windows Device Manager.'
    BtnDevTest      = 'Opens the selected controller in the Controller Test tab.'
    DevList         = 'Connected devices. Extra interfaces of a controller are listed indented under it. Keeps PC awake fills in after the 10-second check.'
    BtnDevAwake     = 'Watches all input for 10 seconds (don''t touch anything), then shows which devices send input, hold stay-awake requests, or can wake the PC.'
    # Controller Test
    JoyCombo        = 'The controller to show. Move a stick or press a button if yours isn''t listed.'
    BtnJoyAllOn     = 'Switches every game controller on and pauses the poller, for testing. Click again to put the profile state back.'
    BtnJoyRefresh   = 'Reloads the list of controllers.'
    BtnJoyReset     = 'Forgets the lowest/highest values seen on each axis.'
    BtnJoyRumble    = 'Sends a short vibration to the controller (if it supports it).'
    JoyKeys         = 'Also lists keyboard keys and mouse buttons in the event list (handy with JoyToKey).'
    JoyAll          = 'Shows every controller enabled for the chosen profile at once, with their input events combined.'
    JoyProfile      = 'Profile whose controllers are shown together.'
    BtnJoyActivate  = 'Activates the chosen profile so its controllers are enabled and can be tested.'
    BtnJoyReader    = 'Stops or starts reading controller input.'
    JoyEvents       = 'Live list of button, axis and hat changes.'
    BtnJoyClear     = 'Clears the event list.'
    BtnJoyCopy      = 'Copies the event list to the clipboard.'
    # Joystick IDs
    IdList          = 'Windows'' joystick ID list (1-16) plus every connected controller. Right-click for more actions; double-click to diagnose.'
    BtnIdRepair     = 'One click fix for controllers games can''t see: closes controller tools, removes leftovers, resets Windows'' saved data for them, reconnects them, then offers a restart.'
    IdShowEmpty     = 'Also lists unused IDs.'
    BtnIdRefresh    = 'Rescans controllers and re-checks every ID.'
    IdMoveTo        = 'ID to give the selected controller.'
    BtnIdMove       = 'Gives the selected controller the chosen ID. Whoever had it gets the old one (or a free one).'
    BtnIdClear      = 'Removes the selected ID entry; the controller gets a fresh ID when it reconnects.'
    BtnIdReset      = 'Deletes Windows'' cached data for the selected controller model (joy.cpl calibration, OEM settings) so it''s rebuilt.'
    BtnIdDiag       = 'Explains why games can or can''t see the selected controller, with a copyable report.'
    BtnIdResetAll   = 'Deletes ALL of Windows'' saved game controller data for your account and rebuilds it from the connected controllers.'
    BtnIdFix        = 'Fixes broken, stale, duplicate or clashing IDs and reconnects affected controllers. Lists every step first.'
    BtnIdReconnect  = 'Switches every enabled controller off and on again, one at a time.'
    BtnIdRebuild    = 'Clears leftover IDs and renumbers every connected controller 1, 2, 3... (enabled ones first).'
    BtnIdGhosts     = 'Lists USB/HID devices Windows remembers but that aren''t connected, and removes the ones you tick.'
    BtnIdUnplug     = 'Guided clean reinstall: unplug the controller, remove everything Windows remembers about it, plug it back in.'
    BtnIdRestore    = 'Restores registry backups made before earlier changes.'
    BtnIdBackups    = 'Opens the folder with the .reg backups.'
    BtnIdJoyCpl     = 'Opens Windows'' Game Controllers (joy.cpl).'
    # USB Ports
    BtnUsbRefresh   = 'Reads the USB tree again (do this after moving a cable).'
    UsbOnlyGames    = 'Hides everything that isn''t on the way to a game controller.'
    UsbDetails      = 'Also shows each device''s interfaces and HID entries.'
    BtnUsbExpand    = 'Expands every branch.'
    BtnUsbCollapse  = 'Collapses every branch.'
    BtnUsbCopy      = 'Copies the tree and summary as text.'
    UsbTree         = 'USB controllers, hubs and ports. Hover over an entry for its device ID and location.'
    UsbSummary      = 'Load on each USB controller, and where each game controller is plugged in.'
    # Audio, Mic, Tweaks, Log
    MAudOut         = 'Default speakers/headphones when no profile sets its own.'
    MAudIn          = 'Default microphone when no profile sets its own.'
    BtnMAudRefresh  = 'Reloads the list of audio devices.'
    BtnMAudSave     = 'Saves the main default audio devices.'
    MirMainList     = 'Tick output devices that should also play whatever the default output plays. Used when no profile sets its own mirror list. The default output itself is skipped automatically.'
    MirMainDelay    = 'Extra delay for the selected mirror device, to line it up with another device (for example when one has its own processing delay).'
    MirBuffer       = 'How much audio is queued for each mirror device. Lower = less delay but more risk of crackles on a busy PC. 15 ms suits most systems.'
    BtnTheme        = 'Switches between light and dark mode. (Settings also has Match Windows.)'
    KbmSpeed        = 'Windows pointer speed (1-20; 10 is the default and maps mouse movement 1:1 when acceleration is off).'
    KbmAccel        = 'Windows mouse acceleration. Most players turn it off for consistent aim.'
    KbmScroll       = 'Lines scrolled per wheel notch.'
    KbmDelay        = 'How long a key must be held before it starts repeating.'
    KbmRate         = 'How fast a held key repeats.'
    KbmAccess       = 'Stops Windows asking to turn on Sticky Keys (Shift x5), Filter Keys (hold right Shift) or Toggle Keys (hold Num Lock).'
    BtnKbmApply     = 'Applies these settings to Windows now.'
    BtnVrProfile    = 'Creates a profile that turns on while SteamVR runs, switches to the headset''s speakers and mic and keeps USB ports awake.'
    BtnVrRestart    = 'Closes SteamVR (vrmonitor, vrserver, compositor...) and starts it again: the usual fix when tracking or the headset gets stuck.'
    PerfWinKey      = 'Swallows the left and right Windows keys while the profile is active.'
    PerfPointer     = 'Pointer speed while this profile is active; put back when it ends.'
    BtnDispSave     = 'Saves the monitors exactly as they are now (on/off, primary, positions, resolution, refresh rate) under a name, for profiles to use. Open app windows and their spots are saved too.'
    BtnDispWindows  = 'The app windows saved with the selected layout: untick ones to leave alone, capture them again, and choose whether RigSwitch opens apps that aren''t running.'
    BtnDispApply    = 'Switches the monitors to the selected layout. You get the revert time (bottom right of the monitor list) to keep it, otherwise it goes back.'
    DispRevert      = 'How long you have to click Keep after a manual display change before it goes back by itself. Raise it if you need time to walk to another desk or rig to check the screens (profile switches never ask).'
    DispDefault     = 'The layout used when no profile is active (e.g. your desk monitors), and after a profile ends.'
    BtnDispOff      = 'Turns the selected monitor off (removes it from the desktop; most monitors then go to standby).'
    BtnMirSave      = 'Saves the main mirror list, buffer and pause setting, and starts or updates mirroring.'
    MirPauseChk     = 'While mirroring is running its audio streams stop Windows from sleeping. With this on, once there has been no sound AND no keyboard, mouse or controller input for the set time, every stream is closed so the PC can sleep normally; the first sound brings mirroring back within about a tenth of a second. The display timeout is never affected either way.'
    MirPauseSec     = 'How many seconds of silence before mirroring pauses. Applies to every profile.'
    BtnFmtMatch     = 'Output devices only: finds the sample rate every output supports natively (48 kHz preferred) and sets them all to it, each at its best bit depth, so mirroring never has to resample. Shows the plan first; current formats are saved for undo.'
    BtnFmtMatchIn   = 'Input devices only (microphones, capture devices): compared only with each other and matched to their own common sample rate (48 kHz preferred). Shows the plan first; current formats are saved for undo.'
    BtnFmtUndo      = 'Puts back the formats saved before matching. Asks whether to restore outputs, inputs or both.'
    MirProfMode     = 'Use the main mirror list, turn mirroring off, or use this profile''s own list below while it is active.'
    MirProfList     = 'Output devices that mirror the default output while this profile is active (when "Mirror to the devices ticked below" is chosen). Saved with Save audio.'
    MirProfDelay    = 'Extra delay for the selected mirror device in this profile.'
    BtnMicGlobal    = 'Hotkeys and mode used when no profile has its own mic settings.'
    BtnMicEdit      = 'Sets push-to-talk / push-to-mute / toggle hotkeys and the inputs they control, just for this profile.'
    MicSuspend      = 'Turns every mic hotkey off and unmutes all the inputs they control, until you untick it.'
    TweakList       = 'Tick a tweak to apply it, untick to undo it. Status shows what Windows currently has.'
    BtnTweakRefresh = 'Re-reads the current state of every tweak.'
    BtnTweakRevert  = 'Undoes every tweak this app applied, restoring the saved original values.'
    BtnRestorePoint = 'Creates a Windows System Restore point before you change tweaks.'
    LogLevel        = 'How much is written to the log: Disabled, Info or Debug.'
    LogAuto         = 'Keeps the log view updating as new lines arrive.'
    LogBox          = 'The app''s log, newest lines at the bottom.'
    BtnLogRefresh   = 'Reloads the log.'
    BtnLogClear     = 'Empties the log file.'
    BtnLogFolder    = 'Opens the folder with the log, settings and backups.'
}

$script:UiTabTips = @{
    Dashboard   = 'Overview: active profile, controllers, mic, power and recent activity.'
    Profiles    = 'Create and edit profiles: controllers, trigger programs, companion apps, audio, mic and performance.'
    Devices     = 'All detected controllers (and other HID devices), enable/disable them, and see what keeps the PC awake.'
    Test        = 'Live view of a controller''s axes, buttons and hats.'
    Ids         = 'Windows'' joystick IDs: find and fix controllers that games or joy.cpl can''t see.'
    Usb         = 'Which USB controller, hub and port each device is plugged into.'
    Audio       = 'Default speakers and microphone when no profile sets its own.'
    Mic         = 'Push-to-talk, push-to-mute and toggle hotkeys for your microphones.'
    Tweaks      = 'Optional Windows gaming and network tweaks, each reversible.'
    Log         = 'What the app has been doing, for troubleshooting.'
    Disp        = 'Turn monitors on or off, set the primary monitor, resolution and refresh rate, and save layouts for profiles.'
    PDisp       = 'Which display layout (monitors on/off, primary, refresh rate) this profile uses while active.'
    Input       = 'Windows keyboard and mouse settings, connected keyboards and mice, and their vendor software (Wootility, G HUB...).'
    VR          = 'SteamVR and headset status, start or restart SteamVR, a one-click VR profile and VR stability tweaks.'
    Controllers = 'Which controllers this profile enables, and in what order.'
    Apps        = 'Programs that trigger this profile, apps it starts, and apps it closes.'
    AudioMic    = 'Audio devices and mic hotkeys used while this profile is active.'
    Perf        = 'Power plan, USB suspend, priority and keyboard/mouse settings (pointer speed, Windows key...) while this profile is active.'
}

function Set-UiTips {
    $ui = $script:UI
    if (-not $ui.Tip) { return }
    foreach ($k in $script:UiTipText.Keys) {
        $c = $ui[$k]
        if ($c -is [System.Windows.Forms.Control]) { $ui.Tip.SetToolTip($c, $script:UiTipText[$k]) }
    }
    foreach ($tc in @($ui.Tabs, $ui.ProfileTabs)) {
        if (-not $tc) { continue }
        $tc.ShowToolTips = $true
        foreach ($pg in $tc.TabPages) { if ($script:UiTabTips.ContainsKey($pg.Name)) { $pg.ToolTipText = $script:UiTabTips[$pg.Name] } }
    }
}

function Initialize-ManagerWindow {
    try { if ('JoystickView' -as [type]) { [JoystickView]::SetDark($script:IsDark) } } catch { }
    $ui = @{}
    $script:UI = $ui
    $ui.Tip = New-Object System.Windows.Forms.ToolTip
    $ui.Tip.AutoPopDelay = 20000; $ui.Tip.InitialDelay = 500; $ui.Tip.ReshowDelay = 150; $ui.Tip.ShowAlways = $true
    $ui.Font      = New-Object System.Drawing.Font('Segoe UI', 9)
    $ui.FontBold  = New-Object System.Drawing.Font('Segoe UI Semibold', 9.75)
    $ui.FontSmall = New-Object System.Drawing.Font('Segoe UI', 8.25)
    $ui.FontTitle = New-Object System.Drawing.Font('Segoe UI Semibold', 15)
    $ui.FontH2    = New-Object System.Drawing.Font('Segoe UI Semibold', 13)
    $ui.SuppressSelect = $false; $ui.SuppressCheck = $false; $ui.CtlDirty = $false
    $ui.ScanRunning = $false; $ui.ScanWasAll = $false; $ui.EditorProfile = $null
    $ui.PlanCache = $null; $ui.TweaksLoaded = $false
    $ui.JoyRunning = $false; $ui.JoyViewing = $false; $ui.JoyUserStopped = $false; $ui.JoySuppress = $false; $ui.JoyVersion = -1; $ui.JoyWantInstance = $null
    $ui.JoyComboKeys = [System.Collections.ArrayList]::new()
    $ui.JoyShownKeys = @(); $ui.JoyLastActive = $null; $ui.JoyLastManual = $null
    $ui.SuppressTweak = $false; $ui.TweakBusy = $false; $ui.TweakDblClick = $false

    $W = 1104; $H = 616   # usable tab-page size at the default window size; anchors handle resizing

    $f = New-Object System.Windows.Forms.Form
    $ui.Form = $f
    $f.Text = "$($script:AppName) v$($script:AppVersion)"
    $f.ClientSize = UiSz 1316 712   # 212 px sidebar + the 1104 x 616 page design size
    $f.MinimumSize = $f.Size   # never smaller than the size the pages are laid out for
    $f.StartPosition = 'CenterScreen'
    $f.Font = $ui.Font
    $f.ShowInTaskbar = $true
    try { $f.Icon = $script:WindowIcon } catch { }

    # ----- Header -----
    $hdr = New-Object System.Windows.Forms.Panel
    $hdr.Size = UiSz 1316 68; $hdr.BackColor = $script:Theme.Grad1; $hdr.Tag = 'header'
    Set-DoubleBuffered $hdr
    $hdr.Add_Paint($script:HeaderPaint)
    $hdr.Add_Resize({ param($s, $e) $s.Invalidate($true) })
    $logo = New-Object System.Windows.Forms.PictureBox
    $logo.Location = UiPt 18 14; $logo.Size = UiSz 40 40; $logo.SizeMode = 'Zoom'; $logo.BackColor = [System.Drawing.Color]::Transparent
    try { $logo.Image = Get-IcoFrameBitmap ([Convert]::FromBase64String($script:EmbeddedIcoBase64)) 48 } catch { }
    $title = New-UiLabel $script:AppName 66 8 300 32
    $title.Font = $ui.FontTitle; $title.ForeColor = [System.Drawing.Color]::White; $title.BackColor = [System.Drawing.Color]::Transparent
    $sub = New-UiLabel "Controllers, audio, mic and performance per game" 68 40 330 18
    $sub.ForeColor = $script:Theme.HeaderSub; $sub.BackColor = [System.Drawing.Color]::Transparent
    $ui.ProfilePill = New-UiLabel 'IDLE' 658 20 220 28 'Top,Right'
    $ui.MicPill = New-UiLabel 'MIC HOTKEYS OFF' 886 20 150 28 'Top,Right'
    foreach ($pill in @($ui.ProfilePill, $ui.MicPill)) {
        $pill.TextAlign = 'MiddleCenter'; $pill.ForeColor = [System.Drawing.Color]::White; $pill.Font = $ui.FontBold
        $pill.BackColor = [System.Drawing.Color]::Transparent; $pill.Tag = $script:Theme.Muted
        Set-DoubleBuffered $pill
        $pill.Add_Paint($script:PillPaint)
        $pill.Add_TextChanged({ param($s, $e) $s.Invalidate() })
    }
    $ui.BtnPause = New-UiButton 'Pause poller' 1088 19 112 30 'Top,Right'
    $ui.BtnSettings = New-UiButton 'Settings' 1208 19 92 30 'Top,Right'
    $ui.BtnTheme = New-UiButton '' 1046 19 36 30 'Top,Right'
    $mdl = $false
    try { $mdl = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name }) -contains 'Segoe MDL2 Assets' } catch { }
    if ($mdl) { $ui.BtnTheme.Text = if ($script:IsDark) { [string][char]0xE706 } else { [string][char]0xE708 } }   # sun / moon
    else { $ui.BtnTheme.Text = if ($script:IsDark) { 'L' } else { 'D' } }
    foreach ($hb in @($ui.BtnPause, $ui.BtnSettings, $ui.BtnTheme)) {
        $hb.FlatStyle = 'Flat'; $hb.UseVisualStyleBackColor = $false
        $hb.ForeColor = $script:Theme.HeaderBtnText; $hb.BackColor = $script:Theme.HeaderBtn
        $hb.FlatAppearance.BorderSize = 0
        $hb.FlatAppearance.MouseOverBackColor = $script:Theme.HeaderBtnHover
        $hb.FlatAppearance.MouseDownBackColor = $script:Theme.HeaderBtnHover
        $hb.Font = $ui.FontBold; $hb.Cursor = [System.Windows.Forms.Cursors]::Hand
    }
    if ($mdl) { $ui.BtnTheme.Font = New-Object System.Drawing.Font('Segoe MDL2 Assets', 11) }
    $hdr.Controls.AddRange(@($logo, $title, $sub, $ui.ProfilePill, $ui.MicPill, $ui.BtnTheme, $ui.BtnPause, $ui.BtnSettings))
    $hdr.Dock = 'Top'   # docked only after its children are placed, so their anchors measure from the real width

    # ----- Status bar -----
    $strip = New-Object System.Windows.Forms.StatusStrip
    $ui.StatusText = New-Object System.Windows.Forms.ToolStripStatusLabel('Ready')
    $ui.StatusText.Spring = $true; $ui.StatusText.TextAlign = 'MiddleLeft'
    $ui.StatusProgress = New-Object System.Windows.Forms.ToolStripProgressBar
    $ui.StatusProgress.Style = 'Marquee'; $ui.StatusProgress.MarqueeAnimationSpeed = 30
    $ui.StatusProgress.Size = UiSz 170 16; $ui.StatusProgress.Visible = $false
    $ui.StatusRight = New-Object System.Windows.Forms.ToolStripStatusLabel('')
    $ui.StatusRight.ForeColor = $script:Theme.Muted
    [void]$strip.Items.Add($ui.StatusText); [void]$strip.Items.Add($ui.StatusProgress); [void]$strip.Items.Add($ui.StatusRight)
    $strip.RenderMode = 'System'; $strip.BackColor = $script:Theme.Side; $strip.SizingGrip = $false; $strip.ForeColor = $script:Theme.Text

    # ----- Main tabs -----
    $tabs = New-Object System.Windows.Forms.TabControl
    $ui.Tabs = $tabs
    # Tab headers are hidden (the sidebar replaces them); the control sits in a host panel that trims its border
    $tabs.Appearance = 'FlatButtons'; $tabs.ItemSize = UiSz 0 1; $tabs.SizeMode = 'Fixed'
    $pgDash = New-Object System.Windows.Forms.TabPage('Dashboard');       $pgDash.Name = 'Dashboard'
    $pgProf = New-Object System.Windows.Forms.TabPage('Profiles');        $pgProf.Name = 'Profiles'
    $pgDev  = New-Object System.Windows.Forms.TabPage('Devices');         $pgDev.Name = 'Devices'
    $pgTest = New-Object System.Windows.Forms.TabPage('Controller Test'); $pgTest.Name = 'Test'
    $pgIds  = New-Object System.Windows.Forms.TabPage('Joystick IDs');    $pgIds.Name = 'Ids'
    $pgUsb  = New-Object System.Windows.Forms.TabPage('USB Ports');       $pgUsb.Name = 'Usb'
    $pgAud  = New-Object System.Windows.Forms.TabPage('Audio');           $pgAud.Name = 'Audio'
    $pgMic  = New-Object System.Windows.Forms.TabPage('Mic Hotkeys');     $pgMic.Name = 'Mic'
    $pgTw   = New-Object System.Windows.Forms.TabPage('Tweaks');          $pgTw.Name = 'Tweaks'
    $pgLog  = New-Object System.Windows.Forms.TabPage('Log');             $pgLog.Name = 'Log'
    $pgKbm  = New-Object System.Windows.Forms.TabPage('Keyboard & Mouse'); $pgKbm.Name = 'Input'
    $pgVr   = New-Object System.Windows.Forms.TabPage('VR');              $pgVr.Name = 'VR'
    $pgDisp = New-Object System.Windows.Forms.TabPage('Displays');        $pgDisp.Name = 'Disp'
    foreach ($pg in @($pgDash, $pgProf, $pgDev, $pgTest, $pgIds, $pgUsb, $pgAud, $pgMic, $pgDisp, $pgKbm, $pgVr, $pgTw, $pgLog)) { $pg.UseVisualStyleBackColor = $true; [void]$tabs.TabPages.Add($pg) }

    $tabHost = New-Object System.Windows.Forms.Panel
    $tabHost.BackColor = $script:Theme.Page
    $tabHost.Controls.Add($tabs)
    $tabHost.Add_Resize({
        param($s, $e)
        try { $script:UI.Tabs.Bounds = New-Object System.Drawing.Rectangle(-4, -6, ($s.ClientSize.Width + 8), ($s.ClientSize.Height + 10)) } catch { }
    })
    $nav = New-NavSidebar $ui $tabs 644
    $tabHost.Dock = 'Fill'
    $f.Controls.Add($tabHost); $f.Controls.Add($nav); $f.Controls.Add($strip); $f.Controls.Add($hdr)
    $nav.Dock = 'Left'   # docked after its children are placed (see the header note)
    $tabHost.BringToFront()

    # Controls anchored Right/Bottom remember their distance to the parent's edges when they are added.
    # Tab pages are still tiny at that moment, so everything is placed on a panel of the intended size first
    # and the panel is docked into its page afterwards (Attach-UiCanvas at the end).
    $cProf = New-UiCanvas $W $H; $cDev = New-UiCanvas $W $H; $cAud = New-UiCanvas $W $H
    $cMic = New-UiCanvas $W $H;  $cTw = New-UiCanvas $W $H;  $cLog = New-UiCanvas $W $H
    $cTest = New-UiCanvas $W $H
    $cIds = New-UiCanvas $W $H
    $cUsb = New-UiCanvas $W $H
    $cDash = New-UiCanvas $W $H
    $cKbm = New-UiCanvas $W $H; $cVr = New-UiCanvas $W $H; $cDisp = New-UiCanvas $W $H

    # ================= Dashboard tab =================
    $cw = [int](($W - 24 - 36) / 4)
    $ui.CardProfile = New-DashCard $cDash 'Active profile' 12 12 $cw 104
    $ui.CardCtl     = New-DashCard $cDash 'Controllers' (24 + $cw) 12 $cw 104
    $ui.CardMic     = New-DashCard $cDash 'Mic hotkeys' (36 + 2 * $cw) 12 $cw 104
    $ui.CardSys     = New-DashCard $cDash 'Power and tweaks' (48 + 3 * $cw) 12 $cw 104
    $ui.DashAudio = New-UiLabel '' 12 124 ($W - 24) 20 'Top,Left,Right'
    $ui.DashAudio.ForeColor = $script:Theme.Muted
    $lqa = New-UiLabel 'Profile:' 12 156 52 20
    $ui.DashProfile = New-Object System.Windows.Forms.ComboBox
    $ui.DashProfile.DropDownStyle = 'DropDownList'; $ui.DashProfile.Location = UiPt 66 153; $ui.DashProfile.Size = UiSz 200 24
    $ui.BtnDashActivate = New-UiButton 'Activate (manual)' 272 150 170 30 'Top,Left' $true
    $ui.BtnDashPause = New-UiButton 'Pause poller' 450 150 116 30
    $ui.BtnDashScan = New-UiButton 'Rescan devices' 572 150 126 30
    $ui.BtnDashTest = New-UiButton 'Controller test' 704 150 126 30
    $ui.BtnDashUpdate = New-UiButton 'Check for updates' 836 150 140 30
    $lpt = New-UiLabel 'Profiles' 12 192 300 20
    $lpt.Font = $ui.FontBold
    $ui.DashProfiles = New-UiListView 12 214 680 ($H - 226) @('Profile', 120, 'Status', 110, 'Controllers', 80, 'Trigger running', 130, 'Activations', 80, 'Time active', 80, 'Last active', 110) $false 'Top,Bottom,Left,Right'
    $ui.DashProfiles.MultiSelect = $false
    $lra = New-UiLabel 'Recent activity' 704 192 300 20 'Top,Right'
    $lra.Font = $ui.FontBold
    $ui.DashActivity = New-Object System.Windows.Forms.ListBox
    $ui.DashActivity.Location = UiPt 704 214; $ui.DashActivity.Size = UiSz ($W - 716) ($H - 226); $ui.DashActivity.Anchor = 'Top,Bottom,Right'
    $ui.DashActivity.IntegralHeight = $false; $ui.DashActivity.HorizontalScrollbar = $true; $ui.DashActivity.Font = $ui.FontSmall
    $cDash.Controls.AddRange(@($ui.DashAudio, $lqa, $ui.DashProfile, $ui.BtnDashActivate, $ui.BtnDashPause, $ui.BtnDashScan, $ui.BtnDashTest, $ui.BtnDashUpdate, $lpt, $ui.DashProfiles, $lra, $ui.DashActivity))
    $ui.DashTimer = New-Object System.Windows.Forms.Timer
    $ui.DashTimer.Interval = 1500

    # ================= Profiles tab =================
    $l1 = New-UiLabel 'PROFILES' 12 12 262 18
    $l1.Font = $ui.FontBold; $l1.ForeColor = $script:Theme.Muted
    $l2 = New-UiLabel 'When several games run, the profile nearest the top wins.' 12 30 262 30
    $l2.ForeColor = $script:Theme.Muted; $l2.Font = $ui.FontSmall
    $lb = New-Object System.Windows.Forms.ListBox
    $ui.ProfileList = $lb
    $lb.Location = UiPt 12 62; $lb.Size = UiSz 262 398; $lb.Anchor = 'Top,Bottom,Left'
    $lb.DrawMode = 'OwnerDrawVariable'; $lb.ItemHeight = 44; $lb.IntegralHeight = $false; $lb.BorderStyle = 'FixedSingle'
    $y0 = 468
    $ui.BtnNew    = New-UiButton 'New' 12 $y0 84 30 'Bottom,Left' $true
    $ui.BtnDup    = New-UiButton 'Duplicate' 100 $y0 84 30 'Bottom,Left'
    $ui.BtnDelete = New-UiButton 'Delete' 188 $y0 86 30 'Bottom,Left'
    $ui.BtnUp     = New-UiButton ([string][char]0x25B2 + ' Move up') 12 ($y0 + 36) 129 30 'Bottom,Left'
    $ui.BtnDown   = New-UiButton ([string][char]0x25BC + ' Move down') 145 ($y0 + 36) 129 30 'Bottom,Left'
    $ui.BtnRename = New-UiButton 'Rename' 12 ($y0 + 72) 84 30 'Bottom,Left'
    $ui.BtnImport = New-UiButton 'Import...' 100 ($y0 + 72) 84 30 'Bottom,Left'
    $ui.BtnExport = New-UiButton 'Export...' 188 ($y0 + 72) 86 30 'Bottom,Left'
    $ui.ProfileManual = New-UiButton 'Activate now (manual)' 12 ($y0 + 108) 262 30 'Bottom,Left'
    $cProf.Controls.AddRange(@($l1, $l2, $lb, $ui.BtnNew, $ui.BtnDup, $ui.BtnDelete, $ui.BtnUp, $ui.BtnDown, $ui.BtnRename, $ui.BtnImport, $ui.BtnExport, $ui.ProfileManual))

    $ui.ProfileTitle = New-UiLabel '' 290 8 500 30 'Top,Left,Right'
    $ui.ProfileTitle.Font = $ui.FontH2; $ui.ProfileTitle.AutoEllipsis = $true
    $ui.ProfileSub = New-UiLabel '' 292 38 470 20 'Top,Left,Right'
    $ui.ProfileSub.ForeColor = $script:Theme.Muted; $ui.ProfileSub.AutoEllipsis = $true
    $ui.PCatLabel = New-UiLabel 'Category:' 796 13 70 20 'Top,Right'
    $ui.PCatLabel.TextAlign = 'MiddleRight'
    $ui.PCat = New-Object System.Windows.Forms.ComboBox
    $ui.PCat.DropDownStyle = 'DropDownList'; $ui.PCat.Location = UiPt 870 10; $ui.PCat.Size = UiSz 222 24; $ui.PCat.Anchor = 'Top,Right'
    $ui.PInherit = New-Object System.Windows.Forms.CheckBox
    $ui.PInherit.Location = UiPt 770 36; $ui.PInherit.Size = UiSz 322 22; $ui.PInherit.Anchor = 'Top,Right'; $ui.PInherit.Visible = $false
    $pt = New-Object System.Windows.Forms.TabControl
    $ui.ProfileTabs = $pt
    $pt.Appearance = 'FlatButtons'; $pt.ItemSize = UiSz 0 1; $pt.SizeMode = 'Fixed'
    $pc  = New-Object System.Windows.Forms.TabPage('Controllers');      $pc.Name = 'Controllers'
    $pa  = New-Object System.Windows.Forms.TabPage('Triggers & Apps');  $pa.Name = 'Apps'
    $pau = New-Object System.Windows.Forms.TabPage('Audio & Mic');      $pau.Name = 'AudioMic'
    $pp  = New-Object System.Windows.Forms.TabPage('Performance & input'); $pp.Name = 'Perf'
    $pdsp = New-Object System.Windows.Forms.TabPage('Displays');           $pdsp.Name = 'PDisp'
    foreach ($pg in @($pc, $pa, $pau, $pdsp, $pp)) { $pg.UseVisualStyleBackColor = $true; [void]$pt.TabPages.Add($pg) }
    # Page row replaced by a segmented bar; the tab control sits in a host that trims its border
    $ptHost = New-Object System.Windows.Forms.Panel
    $ptHost.Location = UiPt 290 92; $ptHost.Size = UiSz 802 516; $ptHost.Anchor = 'Top,Bottom,Left,Right'
    $ptHost.Controls.Add($pt)
    $pt.Bounds = New-Object System.Drawing.Rectangle(-4, -6, 810, 526)
    $ptHost.Add_Resize({ param($s, $e) try { $script:UI.ProfileTabs.Bounds = New-Object System.Drawing.Rectangle(-4, -6, ($s.ClientSize.Width + 8), ($s.ClientSize.Height + 10)) } catch { } })
    $segBar = New-SegmentBar $ui $pt 290 60 802
    $cProf.Controls.AddRange(@($ui.ProfileTitle, $ui.ProfileSub, $ui.PCatLabel, $ui.PCat, $ui.PInherit, $segBar, $ptHost))
    $PW = 794; $PH = 516
    $cPc = New-UiCanvas $PW $PH; $cPau = New-UiCanvas $PW $PH; $cPp = New-UiCanvas $PW 690; $cPd = New-UiCanvas $PW $PH

    # ----- Controllers page -----
    $ctlHint = New-UiLabel 'Tick the controllers this profile uses. They are enabled while it is active; controllers that only other profiles use are disabled. The order of the ticked rows is the order used below.' 10 6 ($PW - 20) 36 'Top,Left,Right'
    $ctlHint.ForeColor = $script:Theme.Muted
    $ui.CtlList = New-UiListView 10 44 ($PW - 140) 314 @('#', 36, 'Controller', 230, 'Status', 90, 'VID / PID', 110, 'Instance ID', 330) $true
    $ui.BtnCtlUp = New-UiButton ([string][char]0x25B2 + ' Up') ($PW - 120) 44 110 30 'Top,Right'
    $ui.BtnCtlDown = New-UiButton ([string][char]0x25BC + ' Down') ($PW - 120) 80 110 30 'Top,Right'
    $ui.BtnCtlRefresh = New-UiButton 'Rescan' ($PW - 120) 128 110 30 'Top,Right'
    $ui.CtlAllHid = New-Object System.Windows.Forms.CheckBox
    $ui.CtlAllHid.Text = 'Show all USB HID devices'; $ui.CtlAllHid.Location = UiPt ($PW - 120) 166; $ui.CtlAllHid.Size = UiSz 112 40; $ui.CtlAllHid.Anchor = 'Top,Right'
    $ui.CtlRelated = New-Object System.Windows.Forms.CheckBox
    $ui.CtlRelated.Text = 'Include their extra interfaces'
    $ui.CtlRelated.Location = UiPt 10 364; $ui.CtlRelated.Size = UiSz 210 22; $ui.CtlRelated.Anchor = 'Bottom,Left'
    $ui.CtlRelatedInfo = New-UiLabel '' 224 366 ($PW - 374) 20 'Bottom,Left,Right'
    $ui.CtlRelatedInfo.ForeColor = $script:Theme.Muted; $ui.CtlRelatedInfo.AutoEllipsis = $true
    $cPc.Controls.AddRange(@($ctlHint, $ui.CtlList, $ui.BtnCtlUp, $ui.BtnCtlDown, $ui.BtnCtlRefresh, $ui.CtlAllHid, $ui.CtlRelated, $ui.CtlRelatedInfo))
    $ui.CtlScan = New-UiScanIndicator $cPc 10 392
    $ui.CtlEnforce = New-Object System.Windows.Forms.CheckBox
    $ui.CtlEnforce.Text = 'Re-enable the ticked controllers one by one, in this order, whenever the profile activates (fixes the order games and joy.cpl see)'
    $ui.CtlEnforce.Location = UiPt 10 418; $ui.CtlEnforce.Size = UiSz ($PW - 20) 22; $ui.CtlEnforce.Anchor = 'Bottom,Left,Right'
    $ld = New-UiLabel 'Delay between controllers (ms):' 28 450 190 20 'Bottom,Left'
    $ui.CtlDelay = New-Object System.Windows.Forms.NumericUpDown
    $ui.CtlDelay.Location = UiPt 220 447; $ui.CtlDelay.Size = UiSz 80 24; $ui.CtlDelay.Anchor = 'Bottom,Left'
    $ui.CtlDelay.Minimum = 100; $ui.CtlDelay.Maximum = 5000; $ui.CtlDelay.Increment = 50; $ui.CtlDelay.Value = 750
    $ui.BtnOrderNow = New-UiButton 'Apply order now' 312 444 140 30 'Bottom,Left'
    $ui.BtnJoy = New-UiButton 'Game Controllers...' 460 444 150 30 'Bottom,Left'
    $ui.BtnCtlSave = New-UiButton 'Save controllers' ($PW - 150) 478 140 30 'Bottom,Right' $true
    $cPc.Controls.AddRange(@($ui.CtlEnforce, $ld, $ui.CtlDelay, $ui.BtnOrderNow, $ui.BtnJoy, $ui.BtnCtlSave))

    # ----- Triggers & Apps page -----
    $tbl = New-Object System.Windows.Forms.TableLayoutPanel
    $tbl.Dock = 'Fill'; $tbl.ColumnCount = 3; $tbl.RowCount = 1; $tbl.Padding = New-Object System.Windows.Forms.Padding(4)
    $pa.AutoScroll = $true; $tbl.MinimumSize = UiSz 760 300
    for ($i = 0; $i -lt 3; $i++) { [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.33))) }
    [void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $g1 = New-PathGroup 'Trigger programs' 'The profile turns on while any of these programs is running.' 'Trig'
    $g2 = New-PathGroup 'Companion apps' 'Started when the profile turns on and closed when it ends (JoyToKey, SimHub, VoiceAttack...).' 'Sec'
    $g3 = New-PathGroup 'Close while active' 'Closed when the profile turns on (browsers, launchers, RGB or sync apps...).' 'Close'
    $ui.TrigList = $g1.List; $ui.SecList = $g2.List; $ui.CloseList = $g3.List
    $ui.CloseRestart = New-Object System.Windows.Forms.CheckBox
    $ui.CloseRestart.Text = 'Restart them when the profile ends'; $ui.CloseRestart.AutoSize = $true
    $g3.Flow.Controls.Add($ui.CloseRestart)
    # Companion apps and apps to close sit together, so a category cover can replace both while triggers stay
    $appsRight = New-Object System.Windows.Forms.Panel
    $appsRight.Dock = 'Fill'; $appsRight.Margin = New-Object System.Windows.Forms.Padding(0)
    $tbl2 = New-Object System.Windows.Forms.TableLayoutPanel
    $tbl2.Dock = 'Fill'; $tbl2.ColumnCount = 2; $tbl2.RowCount = 1; $tbl2.Margin = New-Object System.Windows.Forms.Padding(0)
    for ($i = 0; $i -lt 2; $i++) { [void]$tbl2.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50))) }
    [void]$tbl2.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $tbl2.Controls.Add($g2.Group, 0, 0); $tbl2.Controls.Add($g3.Group, 1, 0)
    $appsRight.Controls.Add($tbl2)
    $tbl.Controls.Add($g1.Group, 0, 0); $tbl.Controls.Add($appsRight, 1, 0); $tbl.SetColumnSpan($appsRight, 2)
    $pa.Controls.Add($tbl)
    $ui.AppsTable = $tbl; $ui.TrigGroup = $g1.Group
    $ui.InheritCovers = @{}
    $ui.InheritCovers['Apps'] = New-InheritCover $appsRight 'Apps' 470

    # ----- Audio & Mic page -----
    $gbA = New-Object System.Windows.Forms.GroupBox
    $gbA.Text = 'Windows default audio while this profile is active'; $gbA.Location = UiPt 10 10; $gbA.Size = UiSz ($PW - 20) 172; $gbA.Anchor = 'Top,Left,Right'
    $la1 = New-UiLabel 'Output (playback):' 16 30 140
    $ui.PAudOut = New-Object System.Windows.Forms.ComboBox
    $ui.PAudOut.DropDownStyle = 'DropDownList'; $ui.PAudOut.Location = UiPt 160 27; $ui.PAudOut.Size = UiSz ($PW - 220) 24; $ui.PAudOut.Anchor = 'Top,Left,Right'
    $la2 = New-UiLabel 'Input (recording):' 16 64 140
    $ui.PAudIn = New-Object System.Windows.Forms.ComboBox
    $ui.PAudIn.DropDownStyle = 'DropDownList'; $ui.PAudIn.Location = UiPt 160 61; $ui.PAudIn.Size = UiSz ($PW - 220) 24; $ui.PAudIn.Anchor = 'Top,Left,Right'
    $ui.BtnPAudRefresh = New-UiButton 'Refresh devices' 160 100 130 30
    $ui.BtnPAudSave = New-UiButton 'Save audio' 300 100 130 30 'Top,Left' $true
    $la3 = New-UiLabel "'(Use main default)' falls back to the main default set on the Audio tab." 16 140 ($PW - 60) 20
    $la3.ForeColor = $script:Theme.Muted
    $gbA.Controls.AddRange(@($la1, $ui.PAudOut, $la2, $ui.PAudIn, $ui.BtnPAudRefresh, $ui.BtnPAudSave, $la3))
    $gbM = New-Object System.Windows.Forms.GroupBox
    $gbM.Text = 'Mic hotkeys (push-to-talk, push-to-mute or toggle)'; $gbM.Location = UiPt 10 194; $gbM.Size = UiSz ($PW - 20) 110; $gbM.Anchor = 'Top,Left,Right'
    $ui.MicSummary = New-UiLabel '' 16 28 ($PW - 60) 20
    $ui.BtnMicEdit = New-UiButton 'Edit mic hotkeys...' 16 58 170 30 'Top,Left' $true
    $gbM.Controls.AddRange(@($ui.MicSummary, $ui.BtnMicEdit))
    $gbP = New-Object System.Windows.Forms.GroupBox
    $gbP.Text = 'Mirror output while this profile is active'; $gbP.Location = UiPt 10 312; $gbP.Size = UiSz ($PW - 20) 196; $gbP.Anchor = 'Top,Left,Right'
    $ui.MirProfMode = New-Object System.Windows.Forms.ComboBox
    $ui.MirProfMode.DropDownStyle = 'DropDownList'; $ui.MirProfMode.Location = UiPt 16 24; $ui.MirProfMode.Size = UiSz 320 24
    foreach ($m in @('Use the main mirror list (Audio tab)', 'No mirroring', 'Mirror to the devices ticked below')) { [void]$ui.MirProfMode.Items.Add($m) }
    $lpd = New-UiLabel 'Extra delay for selected (ms):' 350 27 190 20
    $ui.MirProfDelay = New-Object System.Windows.Forms.NumericUpDown
    $ui.MirProfDelay.Minimum = 0; $ui.MirProfDelay.Maximum = 500; $ui.MirProfDelay.Location = UiPt 540 24; $ui.MirProfDelay.Size = UiSz 80 24
    $ui.MirProfList = New-UiListView 16 56 ($PW - 52) 126 @('Output device (tick to mirror)', 330, 'Extra delay (ms)', 110, 'Status', 230) $true
    $ui.MirProfList.Anchor = 'Top,Left,Right'
    $gbP.Controls.AddRange(@($ui.MirProfMode, $lpd, $ui.MirProfDelay, $ui.MirProfList))
    $cPau.Controls.AddRange(@($gbA, $gbM, $gbP))

    # ----- Profile: Displays page -----
    $lpd0 = New-UiLabel 'Display layout while this profile is active:' 10 10 400 20
    $lpd0.Font = $ui.FontBold
    $ui.PDispLayout = New-Object System.Windows.Forms.ComboBox
    $ui.PDispLayout.DropDownStyle = 'DropDownList'; $ui.PDispLayout.Location = UiPt 16 40; $ui.PDispLayout.Size = UiSz 360 24
    $ui.BtnPDispSave = New-UiButton 'Save displays' ($PW - 150) 478 140 30 'Bottom,Right' $true
    $ui.BtnPDispOpen = New-UiButton 'Manage layouts...' 388 37 150 30
    $ui.PDispInfo = New-UiLabel '' 16 76 ($PW - 40) 40 'Top,Left,Right'
    $lpd1 = New-UiLabel ("When the profile turns on, the monitors switch to this layout: monitors not in it are turned off, the ones in it are turned on with their saved primary, position, resolution and refresh rate. " +
        "When it ends, the default layout from the Displays page is used again.`n`nUse the default: whatever the Displays page sets for 'no profile active'.`nDon't change: leave the monitors as they are.") 16 124 ($PW - 40) 120 'Top,Left,Right'
    $lpd1.ForeColor = $script:Theme.Muted
    $lpd2 = New-UiLabel 'Colour while this profile is active:' 10 262 400 20
    $lpd2.Font = $ui.FontBold
    $ui.PDispVib = New-Object System.Windows.Forms.CheckBox
    $ui.PDispVib.Text = 'Digital vibrance:'; $ui.PDispVib.Location = UiPt 16 292; $ui.PDispVib.Size = UiSz 140 24
    $ui.PDispVibLevel = New-Object System.Windows.Forms.NumericUpDown
    $ui.PDispVibLevel.Minimum = 0; $ui.PDispVibLevel.Maximum = 100; $ui.PDispVibLevel.Location = UiPt 160 292; $ui.PDispVibLevel.Size = UiSz 64 24
    $lpd3 = New-UiLabel '%' 228 295 20 20
    $lpd4 = New-UiLabel ("NVIDIA digital vibrance (on a dedicated AMD card: saturation). 50% is the driver default, 100% the most colourful. " +
        "The default comes back when the profile ends, and the level is set again after the monitors switch.") 16 324 ($PW - 40) 40 'Top,Left,Right'
    $lpd4.ForeColor = $script:Theme.Muted
    $cPd.Controls.AddRange(@($lpd0, $ui.PDispLayout, $ui.BtnPDispOpen, $ui.PDispInfo, $lpd1, $lpd2, $ui.PDispVib, $ui.PDispVibLevel, $lpd3, $lpd4, $ui.BtnPDispSave))

    # ----- Performance page -----
    $lp0 = New-UiLabel 'While this profile is active:' 10 10 400 20
    $lp0.Font = $ui.FontBold
    $lp1 = New-UiLabel 'Power plan:' 16 46 120
    $ui.PerfPlan = New-Object System.Windows.Forms.ComboBox
    $ui.PerfPlan.DropDownStyle = 'DropDownList'; $ui.PerfPlan.Location = UiPt 140 43; $ui.PerfPlan.Size = UiSz 340 24
    $lp2 = New-UiLabel "Tip: the Tweaks tab can add Windows' Ultimate Performance plan." 492 46 290 34
    $lp2.ForeColor = $script:Theme.Muted
    $ui.PerfUsb = New-Object System.Windows.Forms.CheckBox
    $ui.PerfUsb.Text = 'Turn off USB selective suspend (stops controllers and wheels dropping out or lagging)'; $ui.PerfUsb.Location = UiPt 16 84; $ui.PerfUsb.Size = UiSz 740 24
    $ui.PerfMouse = New-Object System.Windows.Forms.CheckBox
    $ui.PerfMouse.Text = 'Turn off mouse acceleration (Enhance pointer precision)'; $ui.PerfMouse.Location = UiPt 16 112; $ui.PerfMouse.Size = UiSz 740 24
    $ui.PerfDns = New-Object System.Windows.Forms.CheckBox
    $ui.PerfDns.Text = 'Flush the DNS cache when the profile turns on'; $ui.PerfDns.Location = UiPt 16 140; $ui.PerfDns.Size = UiSz 740 24
    $lp3 = New-UiLabel 'Priority of the trigger programs:' 16 180 210
    $ui.PerfPrio = New-Object System.Windows.Forms.ComboBox
    $ui.PerfPrio.DropDownStyle = 'DropDownList'; $ui.PerfPrio.Location = UiPt 230 177; $ui.PerfPrio.Size = UiSz 200 24
    [void]$ui.PerfPrio.Items.AddRange(@("Default (don't change)", 'Normal', 'Above normal', 'High'))
    $gbI = New-Object System.Windows.Forms.GroupBox
    $gbI.Text = 'Keyboard and mouse'; $gbI.Location = UiPt 10 212; $gbI.Size = UiSz ($PW - 20) 186; $gbI.Anchor = 'Top,Left,Right'
    $li1 = New-UiLabel 'Pointer speed:' 12 28 110
    $ui.PerfPointer = New-Object System.Windows.Forms.ComboBox
    $ui.PerfPointer.DropDownStyle = 'DropDownList'; $ui.PerfPointer.Location = UiPt 126 25; $ui.PerfPointer.Size = UiSz 140 24
    [void]$ui.PerfPointer.Items.Add("Don't change"); foreach ($i in 1..20) { [void]$ui.PerfPointer.Items.Add("$i$(if ($i -eq 10) { ' (default)' })") }
    $li2 = New-UiLabel 'Scroll lines:' 300 28 100
    $ui.PerfScroll = New-Object System.Windows.Forms.ComboBox
    $ui.PerfScroll.DropDownStyle = 'DropDownList'; $ui.PerfScroll.Location = UiPt 404 25; $ui.PerfScroll.Size = UiSz 140 24
    [void]$ui.PerfScroll.Items.Add("Don't change"); foreach ($i in 1..20) { [void]$ui.PerfScroll.Items.Add("$i$(if ($i -eq 3) { ' (default)' })") }; [void]$ui.PerfScroll.Items.Add('One screen')
    $li3 = New-UiLabel 'Key repeat delay:' 12 62 110
    $ui.PerfKeyDelay = New-Object System.Windows.Forms.ComboBox
    $ui.PerfKeyDelay.DropDownStyle = 'DropDownList'; $ui.PerfKeyDelay.Location = UiPt 126 59; $ui.PerfKeyDelay.Size = UiSz 140 24
    [void]$ui.PerfKeyDelay.Items.AddRange(@("Don't change", 'Shortest', 'Short', 'Long', 'Longest'))
    $li4 = New-UiLabel 'Key repeat rate:' 300 62 100
    $ui.PerfKeyRate = New-Object System.Windows.Forms.ComboBox
    $ui.PerfKeyRate.DropDownStyle = 'DropDownList'; $ui.PerfKeyRate.Location = UiPt 404 59; $ui.PerfKeyRate.Size = UiSz 140 24
    [void]$ui.PerfKeyRate.Items.Add("Don't change"); foreach ($i in 0..31) { [void]$ui.PerfKeyRate.Items.Add("$i$(if ($i -eq 31) { ' (fastest)' } elseif ($i -eq 0) { ' (slowest)' })") }
    $ui.PerfWinKey = New-Object System.Windows.Forms.CheckBox
    $ui.PerfWinKey.Text = 'Block the Windows keys (no accidental Start menu mid-game; Ctrl+Esc and Win+L still work)'; $ui.PerfWinKey.Location = UiPt 12 96; $ui.PerfWinKey.Size = UiSz ($PW - 50) 24
    $ui.PerfAccess = New-Object System.Windows.Forms.CheckBox
    $ui.PerfAccess.Text = 'Turn off the Sticky / Filter / Toggle Keys shortcuts (no pop-up from holding or tapping Shift)'; $ui.PerfAccess.Location = UiPt 12 122; $ui.PerfAccess.Size = UiSz ($PW - 50) 24
    $li5 = New-UiLabel 'Mouse acceleration is above. Wooting / Logitech on-device profiles: see the Keyboard & Mouse page.' 12 152 ($PW - 50) 20
    $li5.ForeColor = $script:Theme.Muted
    $gbI.Controls.AddRange(@($li1, $ui.PerfPointer, $li2, $ui.PerfScroll, $li3, $ui.PerfKeyDelay, $li4, $ui.PerfKeyRate, $ui.PerfWinKey, $ui.PerfAccess, $li5))
    $gbG = New-Object System.Windows.Forms.GroupBox
    $gbG.Text = 'CPU cores and background apps'; $gbG.Location = UiPt 10 406; $gbG.Size = UiSz ($PW - 20) 160; $gbG.Anchor = 'Top,Left,Right'
    $lg2 = New-UiLabel 'Game CPU cores:' 12 30 120
    $ui.PerfCoresText = New-UiLabel 'All cores' 136 30 280 20
    $ui.BtnPerfCores = New-UiButton 'Choose cores...' 420 24 140 30
    $lg3 = New-UiLabel 'Keeps the trigger programs off the unticked cores (CPU affinity).' 566 30 ($PW - 610) 20
    $lg3.ForeColor = $script:Theme.Muted
    $ui.PerfBg = New-Object System.Windows.Forms.CheckBox
    $ui.PerfBg.Text = 'Lower the priority of background apps to'; $ui.PerfBg.Location = UiPt 12 64; $ui.PerfBg.Size = UiSz 272 24
    $ui.PerfBgPrio = New-Object System.Windows.Forms.ComboBox
    $ui.PerfBgPrio.DropDownStyle = 'DropDownList'; $ui.PerfBgPrio.Location = UiPt 288 63; $ui.PerfBgPrio.Size = UiSz 140 24
    [void]$ui.PerfBgPrio.Items.AddRange(@('Below normal', 'Idle (lowest)'))
    $lg4 = New-UiLabel 'Apps (process names, comma-separated; wildcards like discord* work):' 12 98 ($PW - 50) 20
    $ui.PerfBgApps = New-Object System.Windows.Forms.TextBox
    $ui.PerfBgApps.Location = UiPt 12 120; $ui.PerfBgApps.Size = UiSz ($PW - 150) 24; $ui.PerfBgApps.Anchor = 'Top,Left,Right'
    $ui.BtnPerfBgReset = New-UiButton 'Defaults' ($PW - 132) 117 92 30 'Top,Right'
    $gbG.Controls.AddRange(@($lg2, $ui.PerfCoresText, $ui.BtnPerfCores, $lg3, $ui.PerfBg, $ui.PerfBgPrio, $lg4, $ui.PerfBgApps, $ui.BtnPerfBgReset))
    $lp4 = New-UiLabel "Everything on this page is put back when the profile ends (or at the next start after a crash). Apps to close are on the Triggers & Apps page." 16 578 ($PW - 200) 40 'Top,Left,Right'
    $lp4.ForeColor = $script:Theme.Muted
    $ui.BtnPerfSave = New-UiButton 'Save' ($PW - 150) 646 140 30 'Bottom,Right' $true
    $cPp.Controls.AddRange(@($lp0, $lp1, $ui.PerfPlan, $lp2, $ui.PerfUsb, $ui.PerfMouse, $ui.PerfDns, $lp3, $ui.PerfPrio, $gbI, $gbG, $lp4, $ui.BtnPerfSave))

    # ================= Devices tab =================
    $ui.BtnDevRefresh = New-UiButton 'Rescan' 12 12 100 30 'Top,Left' $true
    $ui.DevAllHid = New-Object System.Windows.Forms.CheckBox
    $ui.DevAllHid.Text = 'Show all USB HID devices'; $ui.DevAllHid.Location = UiPt 122 17; $ui.DevAllHid.Size = UiSz 180 22
    $ui.BtnDevEnable = New-UiButton 'Enable' 306 12 80 30
    $ui.BtnDevDisable = New-UiButton 'Disable' 392 12 80 30
    $ui.BtnDevCopy = New-UiButton 'Copy instance ID' 478 12 124 30
    $ui.BtnDevHide = New-UiButton 'Hide from profiles' 478 12 124 30
    $ui.BtnDevJoy = New-UiButton 'Game Controllers...' 608 12 136 30
    $ui.BtnDevMgr = New-UiButton 'Device Manager' 750 12 120 30
    $ui.BtnDevTest = New-UiButton 'Test input' 876 12 100 30
    $ui.DevCount = New-UiLabel 'Not scanned yet' ($W - 116) 18 104 20 'Top,Right'
    $ui.DevCount.TextAlign = 'MiddleRight'; $ui.DevCount.ForeColor = $script:Theme.Muted
    $ui.DevList = New-UiListView 12 50 ($W - 24) ($H - 86) @('Device', 230, 'Status', 80, 'VID / PID', 100, 'Type', 170, 'Keeps PC awake', 234, 'Used by profiles', 130, 'Instance ID', 320)
    $ui.BtnDevAwake = New-UiButton 'What keeps the PC awake? (10 s)' ($W - 252) ($H - 34) 240 30 'Bottom,Right'
    $ui.DevAwakeNote = New-UiLabel 'Click the button to see which devices send input, hold stay-awake requests or can wake the PC.' 300 ($H - 34) ($W - 564) 32 'Bottom,Left,Right'
    $ui.DevAwakeNote.ForeColor = $script:Theme.Muted
    $ui.DevList.MultiSelect = $true
    $cDev.Controls.AddRange(@($ui.BtnDevRefresh, $ui.DevAllHid, $ui.BtnDevEnable, $ui.BtnDevDisable, $ui.BtnDevHide, $ui.BtnDevJoy, $ui.BtnDevMgr, $ui.BtnDevTest, $ui.DevCount, $ui.DevList, $ui.BtnDevAwake, $ui.DevAwakeNote))
    $ui.DevScan = New-UiScanIndicator $cDev 12 ($H - 28)

    # ================= Displays tab =================
    $ui.DispList = New-UiListView 12 12 ($W - 24) 230 @('Monitor', 240, 'Connection', 120, 'State', 60, 'Primary', 70, 'Resolution', 110, 'Refresh', 80, 'Position', 100, 'Windows name', 140)
    $ui.DispList.Anchor = 'Top,Left,Right'
    $ui.BtnDispOn = New-UiButton 'Turn on' 12 252 90 30
    $ui.BtnDispOff = New-UiButton 'Turn off' 108 252 90 30
    $ui.BtnDispPrimary = New-UiButton 'Make primary' 204 252 120 30
    $ui.DispMode = New-Object System.Windows.Forms.ComboBox
    $ui.DispMode.DropDownStyle = 'DropDownList'; $ui.DispMode.Location = UiPt 340 255; $ui.DispMode.Size = UiSz 240 24
    $ui.BtnDispMode = New-UiButton 'Set resolution / refresh' 586 252 180 30
    $ui.BtnDispRefresh = New-UiButton 'Refresh' 772 252 90 30
    $ui.BtnDispWin = New-UiButton 'Windows display settings' ($W - 212) 252 200 30 'Top,Right'
    $ui.DispNote = New-UiLabel '' 12 288 ($W - 330) 20 'Top,Left,Right'
    $ldr = New-UiLabel 'Undo a change after (s):' ($W - 306) 288 170 20 'Top,Right'
    $ldr.TextAlign = 'MiddleRight'
    $ui.DispRevert = New-Object System.Windows.Forms.NumericUpDown
    $ui.DispRevert.Minimum = 5; $ui.DispRevert.Maximum = 600; $ui.DispRevert.Increment = 5
    $ui.DispRevert.Location = UiPt ($W - 130) 285; $ui.DispRevert.Size = UiSz 70 24; $ui.DispRevert.Anchor = 'Top,Right'
    $ui.DispRevert.Value = [Math]::Max(5, [Math]::Min(600, [int]$script:AppSettings.DisplayRevertSec))
    $ui.DispNote.ForeColor = $script:Theme.Muted
    $gbL = New-Object System.Windows.Forms.GroupBox
    $gbL.Text = 'Saved layouts (which monitors are on, primary, positions, resolution, refresh rate and where your windows go)'
    $gbL.Location = UiPt 12 314; $gbL.Size = UiSz ($W - 24) ($H - 322); $gbL.Anchor = 'Top,Bottom,Left,Right'
    $ui.DispLayouts = New-UiListView 12 24 ($W - 48) ($H - 322 - 116) @('Layout', 180, 'Now', 70, 'Windows', 110, 'Used by', 180, 'Monitors', 470)
    $ui.BtnDispSave = New-UiButton 'Save current layout as...' 12 ($H - 322 - 84) 190 30 'Bottom,Left' $true
    $ui.BtnDispApply = New-UiButton 'Apply' 208 ($H - 322 - 84) 90 30 'Bottom,Left'
    $ui.BtnDispUpdate = New-UiButton 'Update to current' 304 ($H - 322 - 84) 140 30 'Bottom,Left'
    $ui.BtnDispRename = New-UiButton 'Rename' 450 ($H - 322 - 84) 90 30 'Bottom,Left'
    $ui.BtnDispDelete = New-UiButton 'Delete' 546 ($H - 322 - 84) 90 30 'Bottom,Left'
    $ui.BtnDispWindows = New-UiButton 'Windows...' 642 ($H - 322 - 84) 100 30 'Bottom,Left'
    $ld1 = New-UiLabel 'When no profile is active, use:' 12 ($H - 322 - 42) 200 20 'Bottom,Left'
    $ui.DispDefault = New-Object System.Windows.Forms.ComboBox
    $ui.DispDefault.DropDownStyle = 'DropDownList'; $ui.DispDefault.Location = UiPt 214 ($H - 322 - 45); $ui.DispDefault.Size = UiSz 240 24; $ui.DispDefault.Anchor = 'Bottom,Left'
    $ld2 = New-UiLabel 'Set your monitors up the way you want (here or in Windows), then save the layout. Each profile picks a layout on its Displays page.' 466 ($H - 322 - 46) ($W - 514) 36 'Bottom,Left,Right'
    $ld2.ForeColor = $script:Theme.Muted
    $gbL.Controls.AddRange(@($ui.DispLayouts, $ui.BtnDispSave, $ui.BtnDispApply, $ui.BtnDispUpdate, $ui.BtnDispRename, $ui.BtnDispDelete, $ui.BtnDispWindows, $ld1, $ui.DispDefault, $ld2))
    $cDisp.Controls.AddRange(@($ui.DispList, $ui.BtnDispOn, $ui.BtnDispOff, $ui.BtnDispPrimary, $ui.DispMode, $ui.BtnDispMode, $ui.BtnDispRefresh, $ui.BtnDispWin, $ui.DispNote, $ldr, $ui.DispRevert, $gbL))

    # ================= Keyboard & Mouse tab =================
    $gbK = New-Object System.Windows.Forms.GroupBox
    $gbK.Text = 'Windows keyboard and mouse settings (used everywhere, except while a profile sets its own)'
    $gbK.Location = UiPt 12 8; $gbK.Size = UiSz ($W - 24) 252; $gbK.Anchor = 'Top,Left,Right'
    $lk1 = New-UiLabel 'Pointer speed' 16 34 130
    $ui.KbmSpeed = New-Object System.Windows.Forms.TrackBar
    $ui.KbmSpeed.Minimum = 1; $ui.KbmSpeed.Maximum = 20; $ui.KbmSpeed.TickFrequency = 1; $ui.KbmSpeed.Location = UiPt 150 26; $ui.KbmSpeed.Size = UiSz 280 40
    $ui.KbmSpeedVal = New-UiLabel '' 436 34 170
    $ui.KbmAccel = New-Object System.Windows.Forms.CheckBox
    $ui.KbmAccel.Text = 'Enhance pointer precision (mouse acceleration)'; $ui.KbmAccel.Location = UiPt 16 74; $ui.KbmAccel.Size = UiSz 420 24
    $lk2 = New-UiLabel 'Scroll lines per notch' 620 34 150
    $ui.KbmScroll = New-Object System.Windows.Forms.NumericUpDown
    $ui.KbmScroll.Minimum = 1; $ui.KbmScroll.Maximum = 100; $ui.KbmScroll.Location = UiPt 776 31; $ui.KbmScroll.Size = UiSz 70 24
    $ui.KbmScrollPage = New-Object System.Windows.Forms.CheckBox
    $ui.KbmScrollPage.Text = 'One screen at a time'; $ui.KbmScrollPage.Location = UiPt 858 32; $ui.KbmScrollPage.Size = UiSz 200 24
    $lk3 = New-UiLabel 'Key repeat delay' 16 118 130
    $ui.KbmDelay = New-Object System.Windows.Forms.TrackBar
    $ui.KbmDelay.Minimum = 0; $ui.KbmDelay.Maximum = 3; $ui.KbmDelay.Location = UiPt 150 110; $ui.KbmDelay.Size = UiSz 280 40
    $ui.KbmDelayVal = New-UiLabel '' 436 118 170
    $lk4 = New-UiLabel 'Key repeat rate' 620 118 150
    $ui.KbmRate = New-Object System.Windows.Forms.TrackBar
    $ui.KbmRate.Minimum = 0; $ui.KbmRate.Maximum = 31; $ui.KbmRate.TickFrequency = 2; $ui.KbmRate.Location = UiPt 770 110; $ui.KbmRate.Size = UiSz 200 40
    $ui.KbmRateVal = New-UiLabel '' 976 118 100
    $ui.KbmAccess = New-Object System.Windows.Forms.CheckBox
    $ui.KbmAccess.Text = 'Turn off the Sticky / Filter / Toggle Keys shortcuts (no pop-up from pressing Shift 5 times or holding Shift)'
    $ui.KbmAccess.Location = UiPt 16 160; $ui.KbmAccess.Size = UiSz 800 24
    $ui.BtnKbmApply = New-UiButton 'Apply' 16 206 110 30 'Top,Left' $true
    $ui.BtnKbmReload = New-UiButton 'Reload' 132 206 100 30
    $ui.BtnKbmMouseCpl = New-UiButton 'Windows mouse settings' 238 206 180 30
    $ui.BtnKbmKbCpl = New-UiButton 'Keyboard properties' 424 206 160 30
    $ui.KbmNote = New-UiLabel 'Per-game changes (pointer speed, Windows key, ...) are on each profile''s Performance & input page.' 596 212 ($W - 640) 20 'Top,Left,Right'
    $ui.KbmNote.ForeColor = $script:Theme.Muted
    $gbK.Controls.AddRange(@($lk1, $ui.KbmSpeed, $ui.KbmSpeedVal, $ui.KbmAccel, $lk2, $ui.KbmScroll, $ui.KbmScrollPage, $lk3, $ui.KbmDelay, $ui.KbmDelayVal, $lk4, $ui.KbmRate, $ui.KbmRateVal, $ui.KbmAccess, $ui.BtnKbmApply, $ui.BtnKbmReload, $ui.BtnKbmMouseCpl, $ui.BtnKbmKbCpl, $ui.KbmNote))
    $gbD = New-Object System.Windows.Forms.GroupBox
    $gbD.Text = 'Keyboard and mouse software'
    $gbD.Location = UiPt 12 270; $gbD.Size = UiSz ($W - 24) 230; $gbD.Anchor = 'Top,Left,Right'
    $ui.KbmApps = New-UiListView 12 24 ($W - 48) 130 @('Software', 180, 'For', 110, 'Status', 120, 'Location', 600)
    $ui.BtnKbmOpen = New-UiButton 'Open selected' 12 164 130 30
    $ui.BtnKbmRescan = New-UiButton 'Refresh' 148 164 100 30
    $lk5 = New-UiLabel 'Wooting and Logitech keep per-game profiles in their own software and on the device. To have one open with a game, add it as a companion app in that profile. Your keyboards and mice are listed on the Devices tab (tick Show all USB HID devices).' 258 160 ($W - 300) 52 'Top,Left,Right'
    $lk5.ForeColor = $script:Theme.Muted
    $gbD.Controls.AddRange(@($ui.KbmApps, $ui.BtnKbmOpen, $ui.BtnKbmRescan, $lk5))
    $cKbm.Controls.AddRange(@($gbK, $gbD))

    # ================= VR tab =================
    $gbV = New-Object System.Windows.Forms.GroupBox
    $gbV.Text = 'SteamVR and headset'
    $gbV.Location = UiPt 12 8; $gbV.Size = UiSz ($W - 24) 300; $gbV.Anchor = 'Top,Left,Right'
    $ui.VrStatus = New-Object System.Windows.Forms.TextBox
    $ui.VrStatus.Multiline = $true; $ui.VrStatus.ReadOnly = $true; $ui.VrStatus.ScrollBars = 'Vertical'; $ui.VrStatus.WordWrap = $false
    $ui.VrStatus.Font = New-Object System.Drawing.Font('Consolas', 9); $ui.VrStatus.BackColor = $script:Theme.Surface
    $ui.VrStatus.Location = UiPt 16 24; $ui.VrStatus.Size = UiSz ($W - 56) 220; $ui.VrStatus.Anchor = 'Top,Left,Right'
    $ui.BtnVrStart = New-UiButton 'Start SteamVR' 16 254 130 30 'Top,Left' $true
    $ui.BtnVrRestart = New-UiButton 'Restart SteamVR' 152 254 140 30
    $ui.BtnVrRefresh = New-UiButton 'Refresh' 298 254 100 30
    $ui.BtnVrProfile = New-UiButton 'Create a VR profile' 404 254 160 30
    $gbV.Controls.AddRange(@($ui.VrStatus, $ui.BtnVrStart, $ui.BtnVrRestart, $ui.BtnVrRefresh, $ui.BtnVrProfile))
    $gbT = New-Object System.Windows.Forms.GroupBox
    $gbT.Text = 'Stability tweaks for VR'
    $gbT.Location = UiPt 12 318; $gbT.Size = UiSz ($W - 24) ($H - 326); $gbT.Anchor = 'Top,Bottom,Left,Right'
    $ui.BtnVrPower = New-UiButton 'Apply / revert' 16 26 130 30
    $lv1 = New-UiLabel 'Keep the headset''s USB devices powered (no "allow the computer to turn off this device"): helps with "headset not detected" and USB drop-outs.' 156 26 ($W - 320) 34 'Top,Left,Right'
    $ui.VrPowerState = New-UiLabel '' ($W - 160) 32 120 20 'Top,Right'
    $ui.BtnVrUsb = New-UiButton 'Apply / revert' 16 70 130 30
    $lv2 = New-UiLabel 'USB selective suspend off (current power plan): stops Windows idling the ports the headset, base-station dongles and controllers use.' 156 70 ($W - 320) 34 'Top,Left,Right'
    $ui.VrUsbState = New-UiLabel '' ($W - 160) 76 120 20 'Top,Right'
    $lv3 = New-UiLabel ("Tips:`n" +
        "- Create a VR profile (above) so the headset's speakers and mic, USB settings and companion apps switch on with SteamVR.`n" +
        "- SteamVR can also switch audio itself (SteamVR settings > Audio). Let only one of them do it, or they will undo each other.`n" +
        "- Audio mirroring (Audio tab) can play the headset's sound on your speakers or a capture device at the same time.`n" +
        "- Mic hotkeys work with the headset mic, for push-to-talk in VR.`n" +
        "- Controller battery, tracking and base stations are shown in SteamVR itself.") 16 116 ($W - 64) 130 'Top,Left,Right'
    $lv3.ForeColor = $script:Theme.Muted
    $gbT.Controls.AddRange(@($ui.BtnVrPower, $lv1, $ui.VrPowerState, $ui.BtnVrUsb, $lv2, $ui.VrUsbState, $lv3))
    $cVr.Controls.AddRange(@($gbV, $gbT))

    # ================= Controller Test tab =================
    $ui.JoyCombo = New-Object System.Windows.Forms.ComboBox
    $ui.JoyCombo.DropDownStyle = 'DropDownList'; $ui.JoyCombo.Location = UiPt 12 13; $ui.JoyCombo.Size = UiSz 300 24
    $ui.BtnJoyRefresh = New-UiButton 'Refresh list' 320 10 96 30
    $ui.BtnJoyReset = New-UiButton 'Reset min/max' 422 10 116 30
    $ui.BtnJoyRumble = New-UiButton 'Rumble test' 544 10 106 30
    $ui.BtnJoyAllOn = New-UiButton 'Enable all controllers' 656 10 160 30
    $ui.JoyKeys = New-Object System.Windows.Forms.CheckBox
    $ui.JoyKeys.Text = 'Also list keyboard and mouse keys'; $ui.JoyKeys.Location = UiPt 822 15; $ui.JoyKeys.Size = UiSz 270 22
    $ui.JoyAll = New-Object System.Windows.Forms.CheckBox
    $ui.JoyAll.Text = 'Display all joystick axes enabled for this profile:'; $ui.JoyAll.Location = UiPt 12 47; $ui.JoyAll.Size = UiSz 330 22
    $ui.JoyProfile = New-Object System.Windows.Forms.ComboBox
    $ui.JoyProfile.DropDownStyle = 'DropDownList'; $ui.JoyProfile.Location = UiPt 346 45; $ui.JoyProfile.Size = UiSz 260 24
    $ui.BtnJoyActivate = New-UiButton 'Activate profile' 614 42 180 30 'Top,Left' $true
    $ui.BtnJoyActivate.Visible = $false
    $ui.BtnJoyReader = New-UiButton 'Stop reader' 802 42 110 30
    $ui.JoyReaderState = New-UiLabel 'Reader: not started' 920 48 172 20
    $ui.JoyReaderState.Font = $ui.FontBold; $ui.JoyReaderState.ForeColor = $script:Theme.Muted
    $jh = New-UiLabel "Reads controllers directly, so it keeps working while a game has focus. Controllers disabled by the active profile won't appear. Xbox-style controllers also get a rumble test." 12 78 ($W - 24) 20 'Top,Left,Right'
    $ui.JoyHint = $jh; $ui.JoyHintBase = 'Reads controllers directly (works while a game has focus). Profile-disabled controllers won''t appear.'
    $jh.AutoEllipsis = $true
    $jh.ForeColor = $script:Theme.Muted
    $evW = 340
    $ui.JoyPanel = New-Object System.Windows.Forms.Panel
    $ui.JoyPanel.Location = UiPt 12 102; $ui.JoyPanel.Size = UiSz ($W - 36 - $evW) ($H - 114); $ui.JoyPanel.Anchor = 'Top,Bottom,Left,Right'
    $ui.JoyPanel.AutoScroll = $true; $ui.JoyPanel.BorderStyle = 'FixedSingle'; $ui.JoyPanel.BackColor = $script:Theme.Surface
    $lje = New-UiLabel 'Input events (newest first)' ($W - 12 - $evW) 102 $evW 20 'Top,Right'
    $lje.Font = $ui.FontBold
    $ui.JoyEvents = New-Object System.Windows.Forms.ListBox
    $ui.JoyEvents.Location = UiPt ($W - 12 - $evW) 124; $ui.JoyEvents.Size = UiSz $evW ($H - 170); $ui.JoyEvents.Anchor = 'Top,Bottom,Right'
    $ui.JoyEvents.IntegralHeight = $false; $ui.JoyEvents.HorizontalScrollbar = $true; $ui.JoyEvents.Font = $ui.FontSmall
    $ui.BtnJoyClear = New-UiButton 'Clear' ($W - 12 - $evW) ($H - 40) 90 30 'Bottom,Right'
    $ui.BtnJoyCopy = New-UiButton 'Copy events' ($W - 12 - $evW + 96) ($H - 40) 110 30 'Bottom,Right'
    $cTest.Controls.AddRange(@($ui.JoyCombo, $ui.BtnJoyAllOn, $ui.BtnJoyRefresh, $ui.BtnJoyReset, $ui.BtnJoyRumble, $ui.JoyKeys, $ui.JoyAll, $ui.JoyProfile, $ui.BtnJoyActivate, $ui.BtnJoyReader, $ui.JoyReaderState, $jh, $ui.JoyPanel, $lje, $ui.JoyEvents, $ui.BtnJoyClear, $ui.BtnJoyCopy))
    if ($script:JoyAvailable) {
        $ui.JoyView = New-Object JoystickView
        $ui.JoyView.Dock = 'Top'; $ui.JoyView.Height = 400; $ui.JoyView.Font = $ui.Font
        $ui.JoyPanel.Controls.Add($ui.JoyView)
    } else {
        $jerr = New-UiLabel "The controller test couldn't be loaded on this PC:`n$($script:JoyError)" 12 12 700 120
        $jerr.ForeColor = $script:Theme.Bad
        $ui.JoyPanel.Controls.Add($jerr)
        foreach ($jc in @($ui.JoyCombo, $ui.BtnJoyRefresh, $ui.BtnJoyReset, $ui.BtnJoyRumble, $ui.JoyKeys, $ui.JoyAll, $ui.JoyProfile, $ui.BtnJoyReader)) { $jc.Enabled = $false }
    }
    $ui.JoyTimer = New-Object System.Windows.Forms.Timer
    $ui.JoyTimer.Interval = 100

    # ================= Audio tab =================
    $gbMain = New-Object System.Windows.Forms.GroupBox
    $gbMain.Text = 'Main default devices - Windows returns to these when no profile is active'; $gbMain.Location = UiPt 12 12; $gbMain.Size = UiSz ($W - 24) 140; $gbMain.Anchor = 'Top,Left,Right'
    $lm1 = New-UiLabel 'Output (playback):' 16 30 140
    $ui.MAudOut = New-Object System.Windows.Forms.ComboBox
    $ui.MAudOut.DropDownStyle = 'DropDownList'; $ui.MAudOut.Location = UiPt 160 27; $ui.MAudOut.Size = UiSz ($W - 220) 24; $ui.MAudOut.Anchor = 'Top,Left,Right'
    $lm2 = New-UiLabel 'Input (recording):' 16 64 140
    $ui.MAudIn = New-Object System.Windows.Forms.ComboBox
    $ui.MAudIn.DropDownStyle = 'DropDownList'; $ui.MAudIn.Location = UiPt 160 61; $ui.MAudIn.Size = UiSz ($W - 220) 24; $ui.MAudIn.Anchor = 'Top,Left,Right'
    $ui.BtnMAudRefresh = New-UiButton 'Refresh devices' 160 98 130 30
    $ui.BtnMAudSave = New-UiButton 'Save main defaults' ($W - 210) 98 160 30 'Top,Right' $true
    $gbMain.Controls.AddRange(@($lm1, $ui.MAudOut, $lm2, $ui.MAudIn, $ui.BtnMAudRefresh, $ui.BtnMAudSave))
    $gbMir = New-Object System.Windows.Forms.GroupBox
    $gbMir.Text = 'Mirror output - these devices also play whatever the default output plays (when no profile sets its own list)'
    $gbMir.Location = UiPt 12 160; $gbMir.Size = UiSz ($W - 24) 244; $gbMir.Anchor = 'Top,Left,Right'
    $ui.MirMainList = New-UiListView 12 24 ($W - 290) 140 @('Output device (tick to mirror)', 420, 'Extra delay (ms)', 110, 'Status', 260) $true
    $ui.MirMainList.Anchor = 'Top,Left,Right'
    $lmd = New-UiLabel 'Extra delay for selected (ms):' ($W - 266) 26 200 20 'Top,Right'
    $ui.MirMainDelay = New-Object System.Windows.Forms.NumericUpDown
    $ui.MirMainDelay.Minimum = 0; $ui.MirMainDelay.Maximum = 500; $ui.MirMainDelay.Location = UiPt ($W - 266) 48; $ui.MirMainDelay.Size = UiSz 80 24; $ui.MirMainDelay.Anchor = 'Top,Right'
    $lmb = New-UiLabel 'Mirror buffer:' ($W - 266) 80 200 20 'Top,Right'
    $ui.MirBuffer = New-Object System.Windows.Forms.ComboBox
    $ui.MirBuffer.DropDownStyle = 'DropDownList'; $ui.MirBuffer.Location = UiPt ($W - 266) 102; $ui.MirBuffer.Size = UiSz 220 24; $ui.MirBuffer.Anchor = 'Top,Right'
    foreach ($b in @('5 ms (lowest delay)', '10 ms (low)', '15 ms (recommended)', '25 ms (safe)', '40 ms (safest)')) { [void]$ui.MirBuffer.Items.Add($b) }
    $ui.BtnMirSave = New-UiButton 'Save mirroring' ($W - 266) 136 140 30 'Top,Right' $true
    $ui.BtnFmtMatch = New-UiButton 'Match output formats' 12 172 170 30
    $ui.BtnFmtMatchIn = New-UiButton 'Match input formats' 188 172 160 30
    $ui.BtnFmtUndo = New-UiButton 'Undo format changes' 354 172 160 30
    $ui.MirNote = New-UiLabel '' 526 176 ($W - 566) 20 'Top,Left,Right'
    $ui.MirPauseChk = New-Object System.Windows.Forms.CheckBox
    $ui.MirPauseChk.Text = 'Pause mirroring after'; $ui.MirPauseChk.Location = UiPt 14 212; $ui.MirPauseChk.AutoSize = $true
    $ui.MirPauseSec = New-Object System.Windows.Forms.NumericUpDown
    $ui.MirPauseSec.Minimum = 5; $ui.MirPauseSec.Maximum = 3600; $ui.MirPauseSec.Location = UiPt 176 210; $ui.MirPauseSec.Size = UiSz 70 24
    $lmp = New-UiLabel 'seconds of silence while the PC is idle (closes the streams so it can sleep; resumes when sound plays)' 252 213 ($W - 300) 20 'Top,Left,Right'
    $ui.MirNote.ForeColor = $script:Theme.Muted
    $gbMir.Controls.AddRange(@($ui.MirMainList, $lmd, $ui.MirMainDelay, $lmb, $ui.MirBuffer, $ui.BtnMirSave, $ui.BtnFmtMatch, $ui.BtnFmtMatchIn, $ui.BtnFmtUndo, $ui.MirNote, $ui.MirPauseChk, $ui.MirPauseSec, $lmp))
    $lm3 = New-UiLabel 'Connected audio devices and where they are used' 12 412 600 20
    $lm3.Font = $ui.FontBold
    $ui.AudList = New-UiListView 12 434 ($W - 24) ($H - 446) @('Type', 80, 'Device', 380, 'Used by', 300, 'Mic hotkeys', 180)
    $cAud.Controls.AddRange(@($gbMain, $gbMir, $lm3, $ui.AudList))

    # ================= Mic Hotkeys tab =================
    $ui.MicBig = New-UiLabel 'OFF' 12 10 300 64
    $ui.MicBig.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 30)
    $ui.MicStatus = New-UiLabel '' 14 78 ($W - 28) 40 'Top,Left,Right'
    $ui.MicStatus.ForeColor = $script:Theme.Muted
    $ui.BtnMicGlobal = New-UiButton 'Global mic hotkey settings...' 12 126 230 30 'Top,Left' $true
    $ui.MicSuspend = New-Object System.Windows.Forms.CheckBox
    $ui.MicSuspend.Text = 'Suspend mic hotkeys (unmute all controlled inputs)'; $ui.MicSuspend.Location = UiPt 256 130; $ui.MicSuspend.Size = UiSz 380 24
    $lmc = New-UiLabel 'Per-profile mic hotkeys (double-click to edit)' 12 176 500 20
    $lmc.Font = $ui.FontBold
    $ui.MicList = New-UiListView 12 200 ($W - 24) ($H - 250) @('Profile', 280, 'Mic hotkeys', 500)
    $ui.MicList.MultiSelect = $false
    $ui.BtnMicProfile = New-UiButton "Edit selected profile's mic hotkeys..." 12 ($H - 40) 260 30 'Bottom,Left'
    $cMic.Controls.AddRange(@($ui.MicBig, $ui.MicStatus, $ui.BtnMicGlobal, $ui.MicSuspend, $lmc, $ui.MicList, $ui.BtnMicProfile))

    # ================= Tweaks tab =================
    $lt = New-UiLabel 'Tick a tweak to turn it on, untick it to turn it off. The change happens straight away and is logged. Original values are backed up the first time, so unticking puts them back. Tweaks stay in effect when this app is closed.' 12 8 ($W - 24) 40 'Top,Left,Right'
    $lt.ForeColor = $script:Theme.Muted
    $ui.TweakList = New-UiListView 12 52 ($W - 24) ($H - 150) @('Tweak (ticked = on)', 360, 'Category', 90, 'Status', 110, 'Takes effect', 130, 'Backup saved', 100) $true
    $ui.TweakList.MultiSelect = $false
    $ui.TweakDesc = New-UiLabel 'Select a tweak to see what it does.' 12 ($H - 92) ($W - 24) 44 'Bottom,Left,Right'
    $ui.TweakDesc.BorderStyle = 'FixedSingle'; $ui.TweakDesc.Padding = New-Object System.Windows.Forms.Padding(6); $ui.TweakDesc.BackColor = $script:Theme.Surface
    $ui.BtnTweakRefresh = New-UiButton 'Refresh status' 12 ($H - 40) 130 30 'Bottom,Left' $true
    $ui.BtnTweakRevert = New-UiButton 'Undo all tweaks made here' 150 ($H - 40) 190 30 'Bottom,Left'
    $ui.BtnRestorePoint = New-UiButton 'Create restore point' 348 ($H - 40) 170 30 'Bottom,Left'
    $ui.TweakUserNote = New-UiLabel '' 528 ($H - 44) ($W - 540) 40 'Bottom,Left,Right'
    $ui.TweakUserNote.ForeColor = $script:Theme.Bad
    $cTw.Controls.AddRange(@($lt, $ui.TweakList, $ui.TweakDesc, $ui.BtnTweakRefresh, $ui.BtnTweakRevert, $ui.BtnRestorePoint, $ui.TweakUserNote))

    # ================= Log tab =================
    $ui.BtnLogRefresh = New-UiButton 'Refresh' 12 10 90 30
    $ui.BtnLogFolder = New-UiButton 'Open logs folder' 108 10 130 30
    $ui.BtnLogClear = New-UiButton 'Clear log' 244 10 90 30
    $ll = New-UiLabel 'Level:' 350 16 44
    $ui.LogLevel = New-Object System.Windows.Forms.ComboBox
    $ui.LogLevel.DropDownStyle = 'DropDownList'; $ui.LogLevel.Location = UiPt 396 13; $ui.LogLevel.Size = UiSz 110 24
    [void]$ui.LogLevel.Items.AddRange(@('Disabled', 'Info', 'Debug'))
    $ui.LogLevel.SelectedItem = [string]$script:AppSettings.LogLevel
    $ui.LogAuto = New-Object System.Windows.Forms.CheckBox
    $ui.LogAuto.Text = 'Refresh automatically'; $ui.LogAuto.Location = UiPt 522 15; $ui.LogAuto.Size = UiSz 180 22; $ui.LogAuto.Checked = $true
    $ui.LogBox = New-Object System.Windows.Forms.TextBox
    $ui.LogBox.Multiline = $true; $ui.LogBox.ReadOnly = $true; $ui.LogBox.ScrollBars = 'Both'; $ui.LogBox.WordWrap = $false
    $ui.LogBox.Font = New-Object System.Drawing.Font('Consolas', 9); $ui.LogBox.BackColor = $script:Theme.Surface; $ui.LogBox.ForeColor = $script:Theme.Text
    $ui.LogBox.Location = UiPt 12 48; $ui.LogBox.Size = UiSz ($W - 24) ($H - 60); $ui.LogBox.Anchor = 'Top,Bottom,Left,Right'
    $cLog.Controls.AddRange(@($ui.BtnLogRefresh, $ui.BtnLogFolder, $ui.BtnLogClear, $ll, $ui.LogLevel, $ui.LogAuto, $ui.LogBox))
    $ui.LogTimer = New-Object System.Windows.Forms.Timer
    $ui.LogTimer.Interval = 2000

    # ================= Joystick IDs tab =================
    $ih = New-UiLabel "Windows gives every game controller an ID (1-16). Games and Game Controllers (joy.cpl) only see controllers whose ID works. Each ID is checked here; problems can be fixed, IDs can be moved or swapped, and the whole list can be rebuilt. Every change saves a backup first." 12 8 ($W - 24) 36 'Top,Left,Right'
    $ui.IdList = New-UiListView 12 48 ($W - 24) 300 @('ID', 44, 'Status', 300, 'Controller', 250, 'VID:PID', 90, 'Windows sees', 130, 'Used by profiles', 240) $false
    $ui.IdProblems = New-UiLabel '' 12 ($H - 260) ($W - 200) 60 'Bottom,Left,Right'
    $ui.BtnIdRepair = New-UiButton 'Repair && reboot...' ($W - 176) ($H - 258) 164 36 'Bottom,Right' $true
    $ui.IdShowEmpty = New-Object System.Windows.Forms.CheckBox
    $ui.IdShowEmpty.Text = 'Show empty IDs'; $ui.IdShowEmpty.Location = UiPt 12 ($H - 196); $ui.IdShowEmpty.Size = UiSz 160 24; $ui.IdShowEmpty.Anchor = 'Bottom,Left'
    $ui.IdUserNote = New-UiLabel '' 180 ($H - 194) ($W - 192) 40 'Bottom,Left,Right'
    $ui.IdUserNote.ForeColor = $script:Theme.Warn

    $y1 = $H - 150
    $ui.BtnIdRefresh = New-UiButton 'Refresh' 12 $y1 100 30 'Bottom,Left'
    $lmv = New-UiLabel 'Move selected to ID' 128 ($y1 + 6) 130 20 'Bottom,Left'
    $ui.IdMoveTo = New-Object System.Windows.Forms.ComboBox
    $ui.IdMoveTo.DropDownStyle = 'DropDownList'; $ui.IdMoveTo.Location = UiPt 260 ($y1 + 3); $ui.IdMoveTo.Size = UiSz 56 24; $ui.IdMoveTo.Anchor = 'Bottom,Left'
    for ($n = 1; $n -le 16; $n++) { [void]$ui.IdMoveTo.Items.Add([string]$n) }
    $ui.IdMoveTo.SelectedIndex = 0
    $ui.BtnIdMove = New-UiButton 'Move / swap' 322 $y1 110 30 'Bottom,Left'
    $ui.BtnIdClear = New-UiButton 'Clear ID' 438 $y1 100 30 'Bottom,Left'
    $ui.BtnIdReset = New-UiButton 'Reset cache' 544 $y1 100 30 'Bottom,Left'
    $ui.BtnIdDiag = New-UiButton 'Diagnose' 650 $y1 96 30 'Bottom,Left'
    $ui.BtnIdResetAll = New-UiButton 'Reset all DirectInput data' 752 $y1 190 30 'Bottom,Left'
    $ui.BtnIdFix = New-UiButton 'Fix problems' ($W - 152) $y1 140 30 'Bottom,Right' $true

    $y2 = $H - 108
    $lr = New-UiLabel 'Reset tools:' 12 ($y2 + 6) 90 20 'Bottom,Left'
    $ui.BtnIdReconnect = New-UiButton 'Reconnect controllers' 104 $y2 150 30 'Bottom,Left'
    $ui.BtnIdRebuild = New-UiButton 'Rebuild all IDs' 260 $y2 120 30 'Bottom,Left'
    $ui.BtnIdGhosts = New-UiButton 'Remove ghost devices' 386 $y2 160 30 'Bottom,Left'
    $ui.BtnIdUnplug = New-UiButton 'Unplug && clean up...' 552 $y2 160 30 'Bottom,Left'
    $ui.BtnIdRestore = New-UiButton 'Restore backup' 718 $y2 116 30 'Bottom,Left'
    $ui.BtnIdBackups = New-UiButton 'Backups' 840 $y2 90 30 'Bottom,Left'
    $ui.BtnIdJoyCpl = New-UiButton 'Game Controllers' ($W - 152) $y2 140 30 'Bottom,Right'

    $ui.IdTips = New-UiLabel "Tips: activate the profile that uses a controller before fixing it (disabled controllers can't be tested). IDs are stored per controller model, so two identical controllers can't be told apart. Moving IDs can change which controller a game treats as joystick 1, so check your bindings afterwards." 12 ($H - 64) ($W - 24) 54 'Bottom,Left,Right'
    $ui.IdTips.ForeColor = $script:Theme.Muted
    $cIds.Controls.AddRange(@($ih, $ui.IdList, $ui.IdProblems, $ui.BtnIdRepair, $ui.IdShowEmpty, $ui.IdUserNote, $ui.BtnIdRefresh, $lmv, $ui.IdMoveTo, $ui.BtnIdMove, $ui.BtnIdClear, $ui.BtnIdReset, $ui.BtnIdDiag, $ui.BtnIdResetAll, $ui.BtnIdFix, $lr, $ui.BtnIdReconnect, $ui.BtnIdRebuild, $ui.BtnIdGhosts, $ui.BtnIdUnplug, $ui.BtnIdRestore, $ui.BtnIdBackups, $ui.BtnIdJoyCpl, $ui.IdTips))
    $ui.IdList.Size = UiSz ($W - 24) ($H - 260 - 48 - 8)

    # ================= USB Ports tab =================
    $uh = New-UiLabel "Every USB controller, hub and port, with game controllers highlighted. Too many devices on one controller, or controllers behind several hubs, can make Windows drop devices. Hover over an entry to see its device ID and location." 12 8 ($W - 24) 36 'Top,Left,Right'
    $ui.BtnUsbRefresh = New-UiButton 'Refresh' 12 48 100 30
    $ui.UsbOnlyGames = New-Object System.Windows.Forms.CheckBox
    $ui.UsbOnlyGames.Text = 'Only branches with game controllers'; $ui.UsbOnlyGames.Location = UiPt 124 52; $ui.UsbOnlyGames.Size = UiSz 260 24
    $ui.UsbDetails = New-Object System.Windows.Forms.CheckBox
    $ui.UsbDetails.Text = 'Show interfaces and HID details'; $ui.UsbDetails.Location = UiPt 390 52; $ui.UsbDetails.Size = UiSz 240 24
    $ui.BtnUsbExpand = New-UiButton 'Expand all' 640 48 100 30
    $ui.BtnUsbCollapse = New-UiButton 'Collapse' 746 48 90 30
    $ui.BtnUsbCopy = New-UiButton 'Copy as text' ($W - 132) 48 120 30 'Top,Right'
    $ui.UsbTree = New-Object System.Windows.Forms.TreeView
    $ui.UsbTree.Location = UiPt 12 86; $ui.UsbTree.Size = UiSz ($W - 24) ($H - 86 - 150); $ui.UsbTree.Anchor = 'Top,Bottom,Left,Right'
    $ui.UsbTree.ShowNodeToolTips = $true; $ui.UsbTree.HideSelection = $false; $ui.UsbTree.Font = $ui.Font
    $lus = New-UiLabel 'Where each game controller is plugged in:' 12 ($H - 142) 400 20 'Bottom,Left'
    $lus.Font = $ui.FontBold
    $ui.UsbSummary = New-Object System.Windows.Forms.TextBox
    $ui.UsbSummary.Multiline = $true; $ui.UsbSummary.ReadOnly = $true; $ui.UsbSummary.ScrollBars = 'Vertical'; $ui.UsbSummary.WordWrap = $true
    $ui.UsbSummary.Location = UiPt 12 ($H - 118); $ui.UsbSummary.Size = UiSz ($W - 24) 106; $ui.UsbSummary.Anchor = 'Bottom,Left,Right'
    $ui.UsbSummary.Font = New-Object System.Drawing.Font('Consolas', 9); $ui.UsbSummary.BackColor = $script:Theme.Surface
    $cUsb.Controls.AddRange(@($uh, $ui.BtnUsbRefresh, $ui.UsbOnlyGames, $ui.UsbDetails, $ui.BtnUsbExpand, $ui.BtnUsbCollapse, $ui.BtnUsbCopy, $ui.UsbTree, $lus, $ui.UsbSummary))

    # Dock every canvas into its page now that all controls are placed
    foreach ($pair in @(@($pgDash, $cDash), @($pgProf, $cProf), @($pgDev, $cDev), @($pgTest, $cTest), @($pgIds, $cIds), @($pgUsb, $cUsb), @($pgAud, $cAud), @($pgMic, $cMic), @($pgTw, $cTw), @($pgLog, $cLog), @($pgKbm, $cKbm), @($pgVr, $cVr), @($pgDisp, $cDisp), @($pdsp, $cPd), @($pc, $cPc), @($pau, $cPau), @($pp, $cPp))) {
        Attach-UiCanvas $pair[0] $pair[1]
    }
    foreach ($pair in @(@($pc, 'Controllers'), @($pau, 'Audio'), @($pdsp, 'Displays'), @($pp, 'Perf'))) { $ui.InheritCovers[$pair[1]] = New-InheritCover $pair[0] $pair[1] 740 }

    Set-UiTips
    Register-ManagerEvents
    Set-ModernStyle $f
    $f.Add_HandleCreated({ param($s, $e) Set-WindowAppIdentity $s })
    if ($f.IsHandleCreated) { Set-WindowAppIdentity $f }
    Update-NavSelection
    Update-SegmentBar
    $ui.Ready = $true
    Write-Log 'Manager window created.' 'Debug'
}

# Applies a theme: saves it, swaps the palette and rebuilds the manager window in place (same page, size and position)
function Invoke-ThemeChange([string]$Mode) {
    $script:AppSettings.Theme = $Mode
    try { Save-Config } catch { }
    Set-ThemeMode $Mode
    Write-Log "Theme set to $Mode$(if ($Mode -eq 'System') { " ($(if ($script:IsDark) { 'dark' } else { 'light' }))" })."
    # Rebuild after the current click handler has returned (a control can't dispose its own window mid-event)
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 60
    $t.Add_Tick({ param($s, $e) $s.Stop(); $s.Dispose(); try { Rebuild-ManagerWindow } catch { Write-Log "Theme rebuild error: $($_.Exception.Message)" } })
    $t.Start()
}

function Rebuild-ManagerWindow {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Form -or $ui.Form.IsDisposed) { return }
    $old = $ui.Form
    $visible = $old.Visible
    $tab = if ($ui.Tabs -and $ui.Tabs.SelectedTab) { $ui.Tabs.SelectedTab.Name } else { '' }
    $state = $old.WindowState
    $bounds = if ($state -eq 'Normal') { $old.Bounds } else { $old.RestoreBounds }
    try { Confirm-ControllerChanges } catch { }
    try { Stop-JoyTest } catch { }
    foreach ($tm in @($ui.DashTimer, $ui.JoyTimer, $ui.LogTimer)) { if ($tm) { try { $tm.Stop(); $tm.Dispose() } catch { } } }
    $ui.Ready = $false
    try { $script:Exiting = $true; $old.Hide(); $old.Dispose() } catch { } finally { $script:Exiting = $false }
    $script:UI = $null
    if ($visible) {
        Show-Manager $tab
        try {
            $f = $script:UI.Form
            $f.StartPosition = 'Manual'; $f.Bounds = $bounds
            if ($state -eq 'Maximized') { $f.WindowState = 'Maximized' }
        } catch { }
    }
}

function Show-Manager([string]$Tab = '') {
    try {
        if (-not $script:UI -or -not $script:UI.Ready -or $script:UI.Form.IsDisposed) {
            # A window left half-built by an earlier error is thrown away and built again
            if ($script:UI -and $script:UI.Form) { try { $script:Exiting = $true; $script:UI.Form.Dispose() } catch { } finally { $script:Exiting = $false } }
            $script:UI = $null
            Initialize-ManagerWindow
        }
        $f = $script:UI.Form
        if (-not $f.Visible) { $f.Show() }
        if ($f.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { $f.WindowState = 'Normal' }
        $f.Activate()
        if ($Tab) { $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages[$Tab] }
        Refresh-ProfileList
        Update-ManagerHeader
        $script:UI.LogTimer.Start()
        $script:UI.DashTimer.Start()
        if ($script:UI.Tabs.SelectedTab.Name -eq 'Dashboard') { Fill-DashProfileCombo; Update-Dashboard }
        if ($script:UI.Tabs.SelectedTab.Name -eq 'Test') { Start-JoyTest }
        if ($null -eq $script:DeviceCache -and -not $script:UI.ScanRunning) { Request-DeviceScan $false }
    } catch {
        $msg = $_.Exception.Message
        $where = $_.InvocationInfo.PositionMessage
        Write-Log "Manager window error: $msg $where"
        [void][System.Windows.Forms.MessageBox]::Show("The manager window couldn't open:`n$msg`n`n$where`n`nDetails are in service_log.txt.", $script:AppName,
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    }
}

# ---------- Profile actions ----------
function New-ProfileFromUi {
    $raw = [Microsoft.VisualBasic.Interaction]::InputBox('Name for the new profile (e.g. Space, Racing, Flight):', $script:AppName, '')
    $name = ([string]$raw).Trim()
    if (-not $name) { return }
    if ($script:Profiles | Where-Object { $_.Name -ieq $name }) {
        [void][System.Windows.Forms.MessageBox]::Show("A profile named '$name' already exists.", $script:AppName)
        return
    }
    $np = New-ProfileObject $name
    # New profiles go into the category that's selected (or the selected profile's category)
    $selCat = Get-SelectedCategory
    if (-not $selCat) { $sp = Get-SelectedProfile; if ($sp) { $selCat = Find-Category $sp.Category } }
    if ($selCat) { $np.Category = $selCat.Name }
    [void]$script:Profiles.Add($np)
    Sort-ProfilesByCategory
    Save-Config
    Write-Log "Created profile '$name' (manager)$(if ($selCat) { " in category '$($selCat.Name)'" })."
    Rebuild-ContextMenu
    Refresh-ProfileList $np
    $script:UI.ProfileTabs.SelectedIndex = 0
    $script:UI.StatusText.Text = "Profile '$name' created. Tick its controllers, then add the programs that should trigger it."
}

function Rename-ProfileFromUi {
    $c = Get-SelectedCategory
    if ($c) { Rename-CategoryFromUi $c; return }
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $raw = [Microsoft.VisualBasic.Interaction]::InputBox('New name for the profile:', $script:AppName, $p.Name)
    $name = ([string]$raw).Trim()
    if (-not $name -or $name -ceq $p.Name) { return }
    if ($script:Profiles | Where-Object { $_.Name -ieq $name -and $_ -ne $p }) {
        [void][System.Windows.Forms.MessageBox]::Show("A profile named '$name' already exists.", $script:AppName)
        return
    }
    if ($script:ActiveProfileName -eq $p.Name) { $script:ActiveProfileName = $name }
    if ($script:ManualOverrideName -eq $p.Name) { $script:ManualOverrideName = $name }
    if ($script:ProfileStats.ContainsKey($p.Name)) {
        $script:ProfileStats[$name] = $script:ProfileStats[$p.Name]
        $script:ProfileStats.Remove($p.Name)
    }
    Write-Log "Renamed profile '$($p.Name)' to '$name'."
    $p.Name = $name
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $p
    $script:UI.ProfileTitle.Text = $name
    Update-Tooltip
}

function Remove-ProfileFromUi {
    $c = Get-SelectedCategory
    if ($c) { Remove-CategoryFromUi $c; return }
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $ans = [System.Windows.Forms.MessageBox]::Show("Delete the profile '$($p.Name)'?", $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    if ($script:ManualOverrideName -eq $p.Name) { $script:ManualOverrideName = '' }
    if ($script:ActiveProfileName -eq $p.Name) { Apply-ProfileState -TargetProfileName '' }
    [void]$script:Profiles.Remove($p)
    $script:ProfileStats.Remove($p.Name)
    $script:UI.CtlDirty = $false
    Save-Config
    Write-Log "Deleted profile '$($p.Name)' (manager)."
    Rebuild-ContextMenu
    Refresh-ProfileList
    Update-Tooltip
}

function Move-ProfileFromUi([int]$Delta) {
    $c = Get-SelectedCategory
    if ($c) { Move-CategoryFromUi $c $Delta; return }
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $i = $script:Profiles.IndexOf($p)
    $j = $i + $Delta
    if ($j -lt 0 -or $j -ge $script:Profiles.Count) { return }
    if ([string]$script:Profiles[$j].Category -ne [string]$p.Category) { return }   # moves stay inside the category
    $script:Profiles.RemoveAt($i)
    $script:Profiles.Insert($j, $p)
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $p
}

function Copy-ProfileFromUi {
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $c = Copy-ProfileObject $p (Get-UniqueProfileName "$($p.Name) copy")
    [void]$script:Profiles.Insert($script:Profiles.IndexOf($p) + 1, $c)
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $c
}

function Export-ProfilesFromUi([bool]$All) {
    $list = @(if ($All) { @($script:Profiles) } else { @(Get-SelectedProfile | Where-Object { $_ }) })
    if ($list.Count -eq 0) { return }
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = 'Profile export (*.json)|*.json'
    $safeName = ([string]$list[0].Name) -replace '[\\/:*?<>|"]', '_'
    $dlg.FileName = if ($All) { 'ControllerProfiles.json' } else { "$safeName.json" }
    if ($dlg.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $payload = [pscustomobject]@{ ExportedFrom = $script:AppName; Version = $script:AppVersion; Profiles = $list }
            $payload | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $dlg.FileName -Encoding UTF8
            Write-Log "Exported $($list.Count) profile(s) to '$($dlg.FileName)'."
            $script:UI.StatusText.Text = "Exported $($list.Count) profile(s)."
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show("Export failed: $($_.Exception.Message)", $script:AppName)
        }
    }
    $dlg.Dispose()
}

function Import-ProfilesFromUi {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Profile export (*.json)|*.json|All files (*.*)|*.*'
    if ($dlg.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $raw = Get-Content -LiteralPath $dlg.FileName -Raw | ConvertFrom-Json
            $items = @(if ($raw.Profiles) { @($raw.Profiles) } elseif ($raw.Name) { @($raw) } else { @() })
            $added = @()
            foreach ($r in $items) {
                if (-not $r.Name) { continue }
                $np = ConvertTo-ProfileObject $r
                $np.Name = Get-UniqueProfileName $np.Name
                if ($np.Category -and -not (Find-Category $np.Category)) { $np.Category = ''; $np.Inherit = New-InheritFlags; $np.OwnSaved = New-OwnSaved }
                [void]$script:Profiles.Add($np)
                $added += $np
            }
            Sort-ProfilesByCategory
            Save-Config
            Rebuild-ContextMenu
            if ($added.Count -gt 0) { Refresh-ProfileList $added[0] }
            Write-Log "Imported $($added.Count) profile(s) from '$($dlg.FileName)'."
            [void][System.Windows.Forms.MessageBox]::Show(
                "Imported $($added.Count) profile(s).`n`nController IDs are specific to the PC they came from. If these profiles came from another PC, re-tick the controllers on each profile's Controllers page.",
                $script:AppName)
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show("Import failed: $($_.Exception.Message)", $script:AppName)
        }
    }
    $dlg.Dispose()
}

function Confirm-ControllerChanges {
    # Asks about unsaved controller ticks before the editor switches to another profile
    $ui = $script:UI
    if (-not $ui.EditorProfile -or -not (Test-ControllerPageDirty)) { $ui.CtlDirty = $false; return }
    $ans = [System.Windows.Forms.MessageBox]::Show("Save the controller changes for '$($ui.EditorProfile.Name)'?", $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { Save-ControllerPage }
    $ui.CtlDirty = $false
}

function Edit-ProfileMic($ProfileObj) {
    if (-not $ProfileObj) { return }
    if (Test-ProfileInherits $ProfileObj 'Audio') {
        [void][System.Windows.Forms.MessageBox]::Show("'$($ProfileObj.Name)' uses the '$($ProfileObj.Category)' category's audio and mic settings. Change them on the category, or untick 'Use the category settings' on the profile's Audio & Mic page.", $script:AppName)
        return
    }
    $res = Show-PttSettingsDialog -Title "Mic Hotkeys - $($ProfileObj.Name)" -Current $ProfileObj.Ptt -IsProfile $true -ProfileName $ProfileObj.Name
    if ($null -eq $res) { return }
    $ProfileObj.Ptt = $res
    Save-Config
    Write-Log "Updated mic hotkeys for '$($ProfileObj.Name)' (Mode: $($res.Mode), HotkeyMode: $($res.HotkeyMode))."
    Update-PttEngine
    Update-Tooltip
    Rebuild-ContextMenu
    if ($script:UI.EditorProfile -eq $ProfileObj) { $script:UI.MicSummary.Text = "Mic hotkeys for this profile: $(Get-PttProfileSummary $ProfileObj)" }
    Fill-MicProfileList
}

# ---------- Event wiring ----------
function Register-ManagerEvents {
    $ui = $script:UI

    # ----- USB Ports tab -----
    $ui.BtnUsbRefresh.Add_Click({ if ($null -eq $script:DeviceCache) { Request-DeviceScan $false } else { Fill-UsbTree } })
    $ui.UsbOnlyGames.Add_CheckedChanged({ Fill-UsbTree })
    $ui.UsbDetails.Add_CheckedChanged({ Fill-UsbTree })
    $ui.BtnUsbExpand.Add_Click({ $script:UI.UsbTree.ExpandAll() })
    $ui.BtnUsbCollapse.Add_Click({ $script:UI.UsbTree.CollapseAll() })
    $ui.BtnUsbCopy.Add_Click({
        $t = @($script:UsbTreeText) -join "`r`n"
        $t += "`r`n`r`n" + $script:UI.UsbSummary.Text
        if ($t.Trim()) { [System.Windows.Forms.Clipboard]::SetText($t); $script:UI.StatusText.Text = 'USB tree copied to the clipboard.' }
    })


    # ----- Joystick IDs tab -----
    $ui.IdList.Add_SelectedIndexChanged({
        Update-JoyIdButtons
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.Slot -gt 0) { $script:UI.IdMoveTo.SelectedIndex = $r.Slot - 1 }
    })
    $ui.IdShowEmpty.Add_CheckedChanged({ Fill-JoyIdList })
    $ui.BtnIdRefresh.Add_Click({ Refresh-JoyIds $true })
    $ui.BtnIdMove.Add_Click({
        $r = Get-SelectedJoyIdRow
        if (-not $r) { return }
        $to = $script:UI.IdMoveTo.SelectedIndex + 1
        if ($r.Slot -gt 0 -and $to -eq $r.Slot) { [void][System.Windows.Forms.MessageBox]::Show("It's already ID $to. Pick a different ID.", $script:AppName); return }
        if (@($r.Devices).Count -gt 0) { Invoke-JoyIdAction { Move-ControllerToId $r $to } }
        elseif ($r.Slot -gt 0) { Invoke-JoyIdAction { Move-JoySlot $r.Slot $to } }
    })
    $ui.BtnIdClear.Add_Click({
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.Slot -gt 0) { Invoke-JoyIdAction { Clear-JoySlotFromUi $r.Slot } }
    })
    $ui.BtnIdReset.Add_Click({
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.VidPid) { Invoke-JoyIdAction { Reset-DirectInputCache @($r.VidPid) } }
    })
    $ui.BtnIdFix.Add_Click({ Invoke-JoyIdAction { Invoke-JoyIdFix } })
    $ui.BtnIdResetAll.Add_Click({ Invoke-JoyIdAction { Reset-AllDirectInputData } })
    $ui.BtnIdRepair.Add_Click({ Invoke-JoyIdAction { Invoke-FullControllerRepair } })
    $ui.BtnIdDiag.Add_Click({
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.VidPid) { try { Invoke-ControllerDiagnosis $r } catch { Write-Log "Diagnose failed: $($_.Exception.Message)"; [void][System.Windows.Forms.MessageBox]::Show("Diagnose failed: $($_.Exception.Message)", $script:AppName) } }
    })
    $ui.IdList.Add_DoubleClick({ $script:UI.BtnIdDiag.PerformClick() })
    $idMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miRereg = $idMenu.Items.Add('Re-register joystick (switch its other interfaces off briefly)')
    $miDiag = $idMenu.Items.Add('Diagnose')
    $miRereg.Add_Click({
        $r = Get-SelectedJoyIdRow
        $d = @($r.Devices | Where-Object { $_.Status -eq 'Enabled' } | Select-Object -First 1)
        if ($d.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Select an enabled controller first.', $script:AppName); return }
        Invoke-JoyIdAction {
            Invoke-WithPollerHeld {
                Set-Busy "Re-registering $($d[0].ActualProductName)..."
                $ok = $false
                try { $ok = Invoke-JoystickReRegister ([string]$d[0].InstanceId) ([string]$d[0].ActualProductName) } finally { Clear-Busy }
                $msg = if ($ok) { "$($d[0].ActualProductName) is now seen by games." } else { "$($d[0].ActualProductName) is still not seen by games (or it has no other interface to switch off). Run Diagnose for details." }
                [void][System.Windows.Forms.MessageBox]::Show($msg, "$($script:AppName) - Re-register")
            }
        }
    })
    $miDiag.Add_Click({ $script:UI.BtnIdDiag.PerformClick() })
    $ui.IdList.ContextMenuStrip = $idMenu
    $ui.BtnIdReconnect.Add_Click({
        $devs = @(Get-PresentGameControllers -EnabledOnly)
        if ($devs.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No enabled game controllers found.', $script:AppName); return }
        if (-not (Confirm-Action 'Reconnect controllers' "Switch these controllers off and back on, one at a time?`n`n- $((@($devs | ForEach-Object { $_.ActualProductName })) -join "`n- ")`n`nClose games first; they may lose the controllers until restarted.")) { return }
        Invoke-JoyIdAction { Invoke-WithPollerHeld { Invoke-ControllerReconnect $devs 1500 'Reconnecting controllers' } }
    })
    $ui.BtnIdRebuild.Add_Click({ Invoke-JoyIdAction { Invoke-JoyIdRebuild } })
    $ui.BtnIdGhosts.Add_Click({ Invoke-JoyIdAction { Remove-GhostDevices } })
    $ui.BtnIdUnplug.Add_Click({
        $r = Get-SelectedJoyIdRow
        if (-not $r -or -not $r.VidPid) { [void][System.Windows.Forms.MessageBox]::Show('Select the controller to clean up in the list first.', $script:AppName); return }
        Invoke-JoyIdAction { Show-UnplugCleanup $r }
    })
    $ui.BtnIdRestore.Add_Click({ Invoke-JoyIdAction { Restore-JoyBackup } })
    $ui.BtnIdBackups.Add_Click({
        if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
        Start-Process explorer.exe $script:JoyBackupDir
    })
    $ui.BtnIdJoyCpl.Add_Click({ Start-Process control.exe 'joy.cpl' })


    $ui.Form.Add_FormClosing({
        param($s, $e)
        if (-not $script:Exiting -and $e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
            Confirm-ControllerChanges
            $e.Cancel = $true
            Stop-JoyTest
            $script:UI.Form.Hide()
            $script:UI.LogTimer.Stop()
            $script:UI.DashTimer.Stop()
            if ($script:ProcWatchLoaded) { try { [ProcWatch]::TrimMemory() } catch { } }
        }
    })

    $ui.BtnPause.Add_Click({
        $script:IsPaused = -not $script:IsPaused
        Write-Log $(if ($script:IsPaused) { 'Polling paused by user.' } else { 'Polling resumed by user.' })
        Update-Tooltip
        Rebuild-ContextMenu
    })
    $ui.BtnSettings.Add_Click({ try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } })
    $ui.BtnTheme.Add_Click({ Invoke-ThemeChange $(if ($script:IsDark) { 'Light' } else { 'Dark' }) })

    $ui.Tabs.Add_SelectedIndexChanged({
        $name = $script:UI.Tabs.SelectedTab.Name
        if ($name -eq 'Test') { Start-JoyTest } else { Suspend-JoyTest }
        switch ($name) {
            'Dashboard' { Fill-DashProfileCombo; Update-Dashboard }
            'Devices' { if ($null -eq $script:DeviceCache) { Request-DeviceScan $script:UI.DevAllHid.Checked } else { Fill-DeviceList } }
            'Usb'     { if ($null -eq $script:DeviceCache) { if (-not $script:UI.ScanRunning) { Request-DeviceScan $false } } else { Fill-UsbTree } }
            'Ids'     {
                if ($null -eq $script:DeviceCache) { if (-not $script:UI.ScanRunning) { Request-DeviceScan $false } } else { Fill-JoyIdList }
                if (-not $script:UI.IdUserChecked) {
                    $script:UI.IdUserChecked = $true
                    if (Get-InteractiveUserWarning) { $script:UI.IdUserNote.Text = "This app runs as '$([Environment]::UserName)', not the signed-in account. Joystick IDs are stored per account, so changes here affect '$([Environment]::UserName)'. Run the app as the signed-in user for ID changes to reach your games." }
                }
            }
            'Audio'   { Fill-MainAudio }
            'Mic'     { Fill-MicProfileList; Update-MicTab }
            'Tweaks'  {
                if (-not $script:UI.TweaksLoaded) {
                    $script:UI.TweaksLoaded = $true
                    $script:UI.TweakUserNote.Text = Get-InteractiveUserWarning
                    Refresh-TweakList
                }
            }
            'Log'     { Refresh-LogView }
            'Input'   { Fill-KbmPage }
            'Disp'    { Fill-DisplayPage }
            'VR'      { Fill-VrPage }
        }
    })

    # ----- Displays tab -----
    $ui.DispList.Add_SelectedIndexChanged({ Update-DisplayButtons })
    $ui.BtnDispRefresh.Add_Click({ Fill-DisplayPage })
    $ui.DispRevert.Add_ValueChanged({
        $script:AppSettings.DisplayRevertSec = [int]$script:UI.DispRevert.Value
        Save-Config
        Update-DisplayNote
    })
    $ui.BtnDispWin.Add_Click({ try { Start-Process 'ms-settings:display' } catch { } })
    $ui.BtnDispOn.Add_Click({
        $m = Get-SelectedMonitor; if (-not $m) { return }
        Invoke-DisplayChange { [RigSwitchDisplay.Displays]::SetActive($m.AdapterLow, $m.AdapterHigh, $m.TargetId, $true) } "Turned on $($m.Name)."
    })
    $ui.BtnDispOff.Add_Click({
        $m = Get-SelectedMonitor; if (-not $m) { return }
        Invoke-DisplayChange { [RigSwitchDisplay.Displays]::SetActive($m.AdapterLow, $m.AdapterHigh, $m.TargetId, $false) } "Turned off $($m.Name)."
    })
    $ui.BtnDispPrimary.Add_Click({
        $m = Get-SelectedMonitor; if (-not $m) { return }
        Invoke-DisplayChange { [RigSwitchDisplay.Displays]::SetPrimary($m.AdapterLow, $m.AdapterHigh, $m.TargetId) } "$($m.Name) is now the primary monitor."
    })
    $ui.BtnDispMode.Add_Click({
        $m = Get-SelectedMonitor; $i = $script:UI.DispMode.SelectedIndex
        if (-not $m -or $i -lt 0 -or (Test-SoftLocked $script:UI.DispMode)) { return }
        $x = $script:UI.DispModes[$i]
        Invoke-DisplayChange { [RigSwitchDisplay.Displays]::SetMode($m.Gdi, $x.W, $x.H, $x.Hz) } "$($m.Name): $($x.W) x $($x.H) at $($x.Hz) Hz."
    })
    $ui.BtnDispSave.Add_Click({
        if (-not $script:DisplayOk) { return }
        $raw = [Microsoft.VisualBasic.Interaction]::InputBox('Name for this display layout (e.g. Desk, Racing rig, VR):', $script:AppName, '')
        $name = ([string]$raw).Trim()
        if (-not $name) { return }
        if ($name -eq '(keep)') { return }
        if ((Find-DisplayLayout $name) -and -not (Confirm-Action 'Replace layout' "Replace the saved layout '$name' with the current one?")) { return }
        [void](Save-CurrentDisplayLayout $name)
        Fill-DisplayLayouts
        $script:UI.StatusText.Text = "Display layout '$name' saved."
    })
    $ui.BtnDispUpdate.Add_Click({
        $l = Get-SelectedDisplayLayout; if (-not $l) { return }
        if (-not (Confirm-Action 'Update layout' "Replace '$($l.Name)' with the monitors as they are now?")) { return }
        [void](Save-CurrentDisplayLayout $l.Name); Fill-DisplayLayouts
    })
    $ui.BtnDispApply.Add_Click({
        $l = Get-SelectedDisplayLayout; if (-not $l) { return }
        $script:DispApplyLayout = $l
        Invoke-DisplayChange { if (Invoke-DisplayLayout $script:DispApplyLayout -Manual) { 0 } else { -1 } } "Layout '$($l.Name)' applied."
    })
    $ui.DispLayouts.Add_DoubleClick({ $script:UI.BtnDispApply.PerformClick() })
    $ui.BtnDispWindows.Add_Click({
        $l = Get-SelectedDisplayLayout; if (-not $l) { return }
        if (Show-LayoutWindowsDialog $l) { Fill-DisplayLayouts; $script:UI.StatusText.Text = "Windows for '$($l.Name)' saved." }
    })
    $ui.BtnDispRename.Add_Click({
        $l = Get-SelectedDisplayLayout; if (-not $l) { return }
        $name = ([string][Microsoft.VisualBasic.Interaction]::InputBox('New name for the layout:', $script:AppName, $l.Name)).Trim()
        if (-not $name -or $name -eq $l.Name -or $name -eq '(keep)' -or (Find-DisplayLayout $name)) { return }
        foreach ($p in $script:Profiles) { if ($p.DisplayLayout -eq $l.Name) { $p.DisplayLayout = $name } }
        if ($script:AppSettings.DefaultDisplayLayout -eq $l.Name) { $script:AppSettings.DefaultDisplayLayout = $name }
        $l.Name = $name; Save-Config; Fill-DisplayLayouts
    })
    $ui.BtnDispDelete.Add_Click({
        $l = Get-SelectedDisplayLayout; if (-not $l) { return }
        $users = @($script:Profiles | Where-Object { $_.DisplayLayout -eq $l.Name } | ForEach-Object { $_.Name })
        $extra = if ($users.Count) { " Profiles using it ($($users -join ', ')) will use the default layout instead." } else { '' }
        if (-not (Confirm-Action 'Delete layout' "Delete the layout '$($l.Name)'?$extra")) { return }
        foreach ($p in $script:Profiles) { if ($p.DisplayLayout -eq $l.Name) { $p.DisplayLayout = '' } }
        if ($script:AppSettings.DefaultDisplayLayout -eq $l.Name) { $script:AppSettings.DefaultDisplayLayout = '' }
        [void]$script:DisplayLayouts.Remove($l); Save-Config; Fill-DisplayLayouts
    })
    $ui.DispDefault.Add_SelectedIndexChanged({
        if ($script:UI.DispSuppress) { return }
        $i = $script:UI.DispDefault.SelectedIndex
        $script:AppSettings.DefaultDisplayLayout = if ($i -le 0) { '' } else { [string]$script:UI.DispDefault.Items[$i] }
        Save-Config
        Write-Log "Default display layout: $(if ($script:AppSettings.DefaultDisplayLayout) { $script:AppSettings.DefaultDisplayLayout } else { 'none' })."
        Fill-DisplayLayouts
    })
    # ----- Profile: Displays page -----
    $ui.PDispLayout.Add_SelectedIndexChanged({
        $i = $script:UI.PDispLayout.SelectedIndex
        $l = if ($i -ge 2) { Find-DisplayLayout ([string]$script:UI.PDispLayout.Items[$i]) } else { $null }
        $script:UI.PDispInfo.Text = if ($l) { Get-LayoutInfoText $l } elseif ($i -eq 0) { "Default layout: $(if ($script:AppSettings.DefaultDisplayLayout) { $script:AppSettings.DefaultDisplayLayout } else { 'none - displays stay as they are' })" } else { '' }
    })
    $ui.BtnPDispOpen.Add_Click({ $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Disp'] })
    $ui.BtnPDispSave.Add_Click({
        $p = $script:UI.EditorProfile; if (-not $p) { return }
        $i = $script:UI.PDispLayout.SelectedIndex
        $p.DisplayLayout = if ($i -le 0) { '' } elseif ($i -eq 1) { '(keep)' } else { [string]$script:UI.PDispLayout.Items[$i] }
        $p.VibranceOn = $script:UI.PDispVib.Checked
        $p.VibranceLevel = [int]$script:UI.PDispVibLevel.Value
        Save-Config
        Write-Log "Displays for '$($p.Name)': layout $(if (-not $p.DisplayLayout) { 'default' } elseif ($p.DisplayLayout -eq '(keep)') { 'unchanged' } else { $p.DisplayLayout }), vibrance $(if ($p.VibranceOn) { "$($p.VibranceLevel)%" } else { 'off' })."
        if ($script:ActiveProfileName -eq $p.Name) {
            Set-Busy 'Switching displays...'
            try { Set-DisplayForProfile $p; Set-ProfileVibranceNow $p } finally { Clear-Busy 'Display settings saved and applied.' }
        } else { $script:UI.StatusText.Text = 'Display settings saved. They apply when the profile activates.' }
    })

    # ----- Keyboard & Mouse tab -----
    foreach ($tb in @($ui.KbmSpeed, $ui.KbmDelay, $ui.KbmRate)) { $tb.Add_ValueChanged({ Update-KbmLabels }) }
    $ui.KbmScrollPage.Add_CheckedChanged({ Set-UiEnabled $script:UI.KbmScroll (-not $script:UI.KbmScrollPage.Checked) })
    $ui.BtnKbmApply.Add_Click({ try { Save-KbmSettings } catch { Write-Log "Keyboard/mouse settings error: $($_.Exception.Message)" } })
    $ui.BtnKbmReload.Add_Click({ Fill-KbmPage })
    $ui.BtnKbmRescan.Add_Click({ Fill-KbmPage })
    $ui.BtnKbmMouseCpl.Add_Click({ try { Start-Process 'ms-settings:mousetouchpad' } catch { Start-Process 'control.exe' 'main.cpl' } })
    $ui.BtnKbmKbCpl.Add_Click({ try { Start-Process 'control.exe' 'keyboard' } catch { } })
    $openApp = {
        $sel = @($script:UI.KbmApps.SelectedItems | ForEach-Object { $_.Tag } | Where-Object { $_.Path })
        if ($sel.Count -eq 0) { $script:UI.StatusText.Text = 'Select installed software to open.'; return }
        try { Start-Process -FilePath $sel[0].Path } catch { Write-Log "Couldn't open $($sel[0].Name): $($_.Exception.Message)" }
    }
    $ui.BtnKbmOpen.Add_Click($openApp)
    $ui.KbmApps.Add_DoubleClick($openApp)

    # ----- VR tab -----
    $ui.BtnVrStart.Add_Click({ Start-Process 'steam://rungameid/250820'; $script:UI.StatusText.Text = 'Starting SteamVR...' })
    $ui.BtnVrRestart.Add_Click({ try { Restart-SteamVr } catch { Write-Log "SteamVR restart error: $($_.Exception.Message)" } })
    $ui.BtnVrRefresh.Add_Click({ Fill-VrPage })
    $ui.BtnVrProfile.Add_Click({ try { New-VrProfile } catch { Write-Log "VR profile error: $($_.Exception.Message)" } })
    $ui.BtnVrPower.Add_Click({ Invoke-VrTweak 'VrPowerSaveOff' })
    $ui.BtnVrUsb.Add_Click({ Invoke-VrTweak 'UsbSuspendOff' })

    # ----- Profiles list -----
    $ui.ProfileList.Add_MeasureItem({
        param($s, $e)
        try { $r = $script:UI.ProfileRows[$e.Index]; $e.ItemHeight = if ($r.Kind -eq 'Profile') { 44 } else { 32 } } catch { $e.ItemHeight = 44 }
    })
    $ui.ProfileList.Add_DrawItem({
        param($s, $e)
        try {
            $rows = $script:UI.ProfileRows
            if (-not $rows -or $e.Index -lt 0 -or $e.Index -ge $rows.Count) { return }
            $r = $rows[$e.Index]
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $b = $e.Bounds
            $sel = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
            if ($r.Kind -ne 'Profile') {
                # Category header: arrow, name, live dot and profile count
                $open = if ($r.Kind -eq 'Category') { [bool]$r.Category.Expanded } else { [bool]$script:AppSettings.OtherProfilesExpanded }
                $bg = if ($sel) { $script:Theme.AccentBg } else { $script:Theme.Page }
                $br = New-Object System.Drawing.SolidBrush($bg); $g.FillRectangle($br, $b); $br.Dispose()
                if ($sel) { $br = New-Object System.Drawing.SolidBrush($script:Theme.Accent); $g.FillRectangle($br, $b.X, $b.Y, 4, $b.Height); $br.Dispose() }
                $arrow = if ($open) { [string][char]0x25BE } else { [string][char]0x25B8 }
                [System.Windows.Forms.TextRenderer]::DrawText($g, $arrow, $script:UI.FontBold, (UiPt ($b.X + 9) ($b.Y + 6)), $script:Theme.Muted)
                $name = if ($r.Kind -eq 'Category') { [string]$r.Category.Name } else { 'Not in a category' }
                $nameColor = if ($r.Kind -eq 'Category') { $script:Theme.Text } else { $script:Theme.Muted }
                [System.Windows.Forms.TextRenderer]::DrawText($g, $name.ToUpper(), $script:UI.FontBold, (UiPt ($b.X + 28) ($b.Y + 7)), $nameColor)
                $members = @($r.Members)
                $cnt = "$($members.Count)"
                $rc = New-Object System.Drawing.Rectangle(($b.Right - 46), $b.Y, 38, $b.Height)
                [System.Windows.Forms.TextRenderer]::DrawText($g, $cnt, $script:UI.FontSmall, $rc, $script:Theme.Muted, ([System.Windows.Forms.TextFormatFlags]'Right,VerticalCenter'))
                $hot = @($members | Where-Object { $_.Name -eq $script:ManualOverrideName -or $_.Name -eq $script:ActiveProfileName } | Where-Object { $_.Name })
                if ($hot.Count) {
                    $dot = if (@($hot | Where-Object { $_.Name -eq $script:ManualOverrideName }).Count) { $script:Theme.Accent } else { $script:Theme.Ok }
                    $br = New-Object System.Drawing.SolidBrush($dot); $g.FillEllipse($br, ($b.Right - 58), ($b.Y + 11), 9, 9); $br.Dispose()
                }
                $pen = New-Object System.Drawing.Pen($script:Theme.Border)
                $g.DrawLine($pen, $b.X, ($b.Bottom - 1), $b.Right, ($b.Bottom - 1)); $pen.Dispose()
                return
            }
            $p = $r.Profile
            $ix = if ($r.Indent) { 14 } else { 0 }
            $bg = if ($sel) { $script:Theme.AccentBg } else { $script:Theme.Surface }
            $br = New-Object System.Drawing.SolidBrush($bg); $g.FillRectangle($br, $b); $br.Dispose()
            if ($sel) { $br = New-Object System.Drawing.SolidBrush($script:Theme.Accent); $g.FillRectangle($br, $b.X, $b.Y, 4, $b.Height); $br.Dispose() }
            $dot = if ($script:ManualOverrideName -eq $p.Name) { $script:Theme.Accent } elseif ($script:ActiveProfileName -eq $p.Name) { $script:Theme.Ok } else { $script:Theme.Border }
            $br = New-Object System.Drawing.SolidBrush($dot); $g.FillEllipse($br, ($b.X + 12 + $ix), ($b.Y + 16), 10, 10); $br.Dispose()
            [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$p.Name, $script:UI.FontBold, (UiPt ($b.X + 30 + $ix) ($b.Y + 4)), $script:Theme.Text)
            [System.Windows.Forms.TextRenderer]::DrawText($g, (Get-ProfileSubtitle $p), $script:UI.FontSmall, (UiPt ($b.X + 30 + $ix) ($b.Y + 24)), $script:Theme.Muted)
            $pen = New-Object System.Drawing.Pen($script:Theme.Border)
            $g.DrawLine($pen, $b.X, ($b.Bottom - 1), $b.Right, ($b.Bottom - 1)); $pen.Dispose()
        } catch { }
    })
    $ui.ProfileList.Add_SelectedIndexChanged({
        if ($script:UI.SuppressSelect) { return }
        $p = Get-EditorTarget
        if ($p -and $p -eq $script:UI.EditorProfile) { return }
        Confirm-ControllerChanges
        Load-ProfileEditor
        Update-ManagerHeader
    })
    # Click the arrow of a category to open or close it; right-click selects the row for the menu
    $ui.ProfileList.Add_MouseDown({
        param($s, $e)
        $script:UI.ListClickX = $e.X
        $i = $s.IndexFromPoint($e.Location)
        if ($i -lt 0 -or -not $script:UI.ProfileRows -or $i -ge $script:UI.ProfileRows.Count) { return }
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) { if ($s.SelectedIndex -ne $i) { $s.SelectedIndex = $i }; return }
        $r = $script:UI.ProfileRows[$i]
        if ($r.Kind -ne 'Profile' -and $e.X -lt 26) { $script:UI.ToggleRow = $r }
    })
    $ui.ProfileList.Add_MouseUp({
        param($s, $e)
        $r = $script:UI.ToggleRow
        $script:UI.ToggleRow = $null
        if ($r) { Switch-ProfileGroup $r }
    })
    $ui.ProfileList.Add_DoubleClick({
        $r = Get-SelectedRow
        if ($r -and $r.Kind -ne 'Profile') { if ([int]$script:UI.ListClickX -ge 26) { Switch-ProfileGroup $r } }
        else { Rename-ProfileFromUi }
    })
    $ui.ProfileList.Add_KeyDown({
        param($s, $e)
        $r = Get-SelectedRow
        if (-not $r -or $r.Kind -eq 'Profile') { return }
        $open = if ($r.Kind -eq 'Category') { [bool]$r.Category.Expanded } else { [bool]$script:AppSettings.OtherProfilesExpanded }
        if (($e.KeyCode -eq 'Left' -and $open) -or ($e.KeyCode -eq 'Right' -and -not $open)) { $e.Handled = $true; Switch-ProfileGroup $r }
    })
    $ui.ProfileListMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $ui.ProfileListMenu.Add_Opening({ param($s, $e) Fill-ProfileListMenu $s })
    $ui.ProfileList.ContextMenuStrip = $ui.ProfileListMenu
    $ui.PCat.Add_SelectedIndexChanged({
        if ($script:UI.CatSuppress) { return }
        $p = Get-SelectedProfile
        if (-not $p) { return }
        $cb = $script:UI.PCat; $i = $cb.SelectedIndex
        if ($i -eq $cb.Items.Count - 1) {
            $c = New-CategoryFromUi -NoSelect
            if ($c) { Set-ProfileCategory $p $c.Name } else { Update-CategoryControls }
            return
        }
        Set-ProfileCategory $p $(if ($i -le 0) { '' } else { [string]$cb.Items[$i] })
    })
    $ui.PInherit.Add_Click({
        if ($script:UI.InheritSuppress) { return }
        $p = Get-SelectedProfile
        if (-not $p) { return }
        $sec = $script:PageSections[[string]$script:UI.ProfileTabs.SelectedTab.Name]
        if ($sec) { Set-ProfileInherit $p $sec $script:UI.PInherit.Checked }
    })

    $ui.NewMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miNewP = $ui.NewMenu.Items.Add('New profile...')
    $miNewC = $ui.NewMenu.Items.Add('New category...')
    $miNewP.Add_Click({ Confirm-ControllerChanges; New-ProfileFromUi })
    $miNewC.Add_Click({ Confirm-ControllerChanges; [void](New-CategoryFromUi) })
    $ui.BtnNew.Add_Click({ $script:UI.NewMenu.Show($script:UI.BtnNew, (UiPt 0 $script:UI.BtnNew.Height)) })
    $ui.BtnDup.Add_Click({ Confirm-ControllerChanges; Copy-ProfileFromUi })
    $ui.BtnDelete.Add_Click({ Remove-ProfileFromUi })
    $ui.BtnUp.Add_Click({ Move-ProfileFromUi -1 })
    $ui.BtnDown.Add_Click({ Move-ProfileFromUi 1 })
    $ui.BtnRename.Add_Click({ Rename-ProfileFromUi })
    $ui.BtnImport.Add_Click({ Confirm-ControllerChanges; Import-ProfilesFromUi })
    $ui.ExportMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miExpOne = $ui.ExportMenu.Items.Add('Export the selected profile...')
    $miExpAll = $ui.ExportMenu.Items.Add('Export all profiles...')
    $miExpOne.Add_Click({ Export-ProfilesFromUi $false })
    $miExpAll.Add_Click({ Export-ProfilesFromUi $true })
    $ui.BtnExport.Add_Click({ $script:UI.ExportMenu.Show($script:UI.BtnExport, (UiPt 0 $script:UI.BtnExport.Height)) })
    $ui.ProfileManual.Add_Click({
        $p = Get-SelectedProfile
        if (-not $p) { return }
        if ($script:ManualOverrideName -eq $p.Name) {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$($p.Name)'."
            Check-Pollers
        } else {
            $script:ManualOverrideName = $p.Name
            Write-Log "Manual override enabled for '$($p.Name)'."
            Set-Busy "Activating '$($p.Name)'..."
            try { Apply-ProfileState -TargetProfileName $p.Name -ForceReapply $true } finally { Clear-Busy "'$($p.Name)' is active (manual)." }
        }
        Update-Tooltip
        Rebuild-ContextMenu
    })

    $ui.ProfileTabs.Add_SelectedIndexChanged({
        if ($script:UI.ProfileTabs.SelectedTab.Name -eq 'Controllers' -and $null -eq $script:DeviceCache) { Request-DeviceScan $false }
        Update-InheritControls
    })

    # ----- Controllers page -----
    $ui.CtlList.Add_ItemChecked({
        param($s, $e)
        # Windows replays every tick while it creates the list on screen (first visit to the tab): not a user change
        if ($script:UI.SuppressCheck -or -not $s.Created) { return }
        $script:UI.CtlDirty = $true
        Update-RelatedInfo
        Update-ControllerOrderNumbers
    })
    $ui.BtnCtlUp.Add_Click({ Move-ControllerItem -1 })
    $ui.BtnCtlDown.Add_Click({ Move-ControllerItem 1 })
    $ui.BtnCtlRefresh.Add_Click({ Request-DeviceScan ($script:UI.CtlAllHid.Checked -or $script:UI.DevAllHid.Checked) })
    $ui.CtlAllHid.Add_CheckedChanged({
        if ($script:UI.CtlAllHid.Checked -and -not $script:UI.ScanWasAll) { Request-DeviceScan $true } else { Fill-ControllerList }
    })
    $ui.CtlEnforce.Add_Click({ $script:UI.CtlDirty = $true })
    $ui.CtlRelated.Add_Click({ $script:UI.CtlDirty = $true; Update-RelatedInfo })
    $ui.CtlDelay.Add_ValueChanged({ $script:UI.CtlDirty = $true })
    $ui.BtnCtlSave.Add_Click({ Save-ControllerPage })
    $ui.BtnOrderNow.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        if ($script:ActiveProfileName -ne $p.Name) {
            [void][System.Windows.Forms.MessageBox]::Show("'$($p.Name)' isn't active right now. Start one of its trigger programs or click 'Activate now (manual)' first, so its controllers are the ones in use.", $script:AppName)
            return
        }
        if (Test-ControllerPageDirty) { Save-ControllerPage }
        if (@($p.DeviceIds).Count -lt 2) {
            [void][System.Windows.Forms.MessageBox]::Show('Tick at least two controllers to set an order.', $script:AppName)
            return
        }
        Invoke-DeviceOrder $p
        $script:UI.StatusText.Text = "Controllers re-enabled in order. Check the order in Game Controllers (joy.cpl) or in your game."
        Request-DeviceScan $script:UI.ScanWasAll
    })
    $joy = { try { Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\control.exe') -ArgumentList 'joy.cpl' } catch { } }
    $ui.BtnJoy.Add_Click($joy)
    $ui.BtnDevJoy.Add_Click($joy)

    # ----- Triggers & Apps page -----
    $ui.CloseRestart.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        $p.Perf.RestartClosedApps = $script:UI.CloseRestart.Checked
        Save-Config
    })

    # ----- Audio & Mic page -----
    $ui.BtnPAudRefresh.Add_Click({ if ($script:UI.EditorProfile) { Fill-ProfileAudio } })
    $ui.BtnPAudSave.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        $o = Get-ComboAudioChoice $script:UI.PAudOut $script:UI.PAudOutIds
        $i = Get-ComboAudioChoice $script:UI.PAudIn $script:UI.PAudInIds
        $p.AudioOutputId = $o.Id; $p.AudioOutputName = $o.Name
        $p.AudioInputId = $i.Id; $p.AudioInputName = $i.Name
        $p.MirrorMode = @('Main', 'Off', 'Custom')[[Math]::Max(0, $script:UI.MirProfMode.SelectedIndex)]
        $p.MirrorTargets = @(Get-MirrorListTargets $script:UI.MirProfList)
        Save-Config
        if ($script:ActiveProfileName -eq $p.Name) { Update-AudioMirror -Force }
        Rebuild-ContextMenu
        Write-Log "Updated audio devices for '$($p.Name)' (Output: '$($o.Name)', Input: '$($i.Name)')."
        if ($script:ActiveProfileName -eq $p.Name) { Set-AudioForProfile $p }
        $script:UI.StatusText.Text = 'Audio saved.'
    })
    $ui.BtnMicEdit.Add_Click({ Edit-ProfileMic $script:UI.EditorProfile })

    # ----- Performance page -----
    $ui.BtnPerfCores.Add_Click({
        $r = Show-CoresDialog ([int[]]@($script:UI.PerfCoresWork))
        if ($r -is [array]) { $script:UI.PerfCoresWork = [int[]]@($r); Update-PerfCoresText; $script:UI.StatusText.Text = 'Cores chosen. Click Save to keep them.' }
    })
    $ui.BtnPerfBgReset.Add_Click({ $script:UI.PerfBgApps.Text = ($script:DefaultBackgroundApps -join ', ') })
    $ui.BtnPerfSave.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        $idx = $script:UI.PerfPlan.SelectedIndex
        $guid = if ($idx -ge 0) { [string]$script:UI.PlanIds[$idx] } else { '' }
        $p.Perf.PowerPlan = $guid
        $p.Perf.PowerPlanName = if ($guid) { ([string]$script:UI.PerfPlan.Items[$idx]) -replace '\s+\((current|missing)\)$', '' } else { '' }
        $p.Perf.UsbSuspendOff = $script:UI.PerfUsb.Checked
        $p.Perf.MouseAccelOff = $script:UI.PerfMouse.Checked
        $p.Perf.FlushDns = $script:UI.PerfDns.Checked
        $p.Perf.TriggerPriority = $script:PriorityChoices[[Math]::Max(0, $script:UI.PerfPrio.SelectedIndex)]
        $p.Perf.PointerSpeed = [Math]::Max(0, $script:UI.PerfPointer.SelectedIndex)
        $si = $script:UI.PerfScroll.SelectedIndex
        $p.Perf.ScrollLines = if ($si -eq 21) { -1 } else { [Math]::Max(0, $si) }
        $p.Perf.KeyDelay = $script:UI.PerfKeyDelay.SelectedIndex - 1
        $p.Perf.KeyRate = $script:UI.PerfKeyRate.SelectedIndex - 1
        $p.Perf.BlockWinKey = $script:UI.PerfWinKey.Checked
        $p.Perf.AccessKeysOff = $script:UI.PerfAccess.Checked
        $p.Perf.DisabledCores = [int[]]@($script:UI.PerfCoresWork)
        $p.Perf.LowerBackground = $script:UI.PerfBg.Checked
        $p.Perf.BackgroundPriority = $script:BackgroundPriorityChoices[[Math]::Max(0, $script:UI.PerfBgPrio.SelectedIndex)]
        $p.Perf.BackgroundApps = @(([string]$script:UI.PerfBgApps.Text) -split '[,;\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
        Save-Config
        Write-Log "Updated performance options for '$($p.Name)' (plan '$($p.Perf.PowerPlanName)', USB suspend off $($p.Perf.UsbSuspendOff), mouse accel off $($p.Perf.MouseAccelOff), DNS flush $($p.Perf.FlushDns), priority $($p.Perf.TriggerPriority))."
        if ($script:ActiveProfileName -eq $p.Name) {
            Set-Busy "Applying performance options for '$($p.Name)'..."
            try { Restore-PerfState; Apply-PerfForProfile $p; Update-TriggerPriority } finally { Clear-Busy 'Performance options saved and applied.' }
            $script:UI.PlanCache = $null
        } else {
            $script:UI.StatusText.Text = 'Performance options saved. They apply when the profile activates.'
        }
    })

    # ----- Devices tab -----
    $ui.BtnDevRefresh.Add_Click({ Request-DeviceScan ($script:UI.CtlAllHid.Checked -or $script:UI.DevAllHid.Checked) })
    $ui.DevAllHid.Add_CheckedChanged({
        if ($script:UI.DevAllHid.Checked -and -not $script:UI.ScanWasAll) { Request-DeviceScan $true } else { Fill-DeviceList }
    })
    $ui.BtnDevEnable.Add_Click({ Set-SelectedDevicesState $true })
    $ui.BtnDevDisable.Add_Click({ Set-SelectedDevicesState $false })
    $ui.BtnDevCopy.Add_Click({
        $ids = @($script:UI.DevList.SelectedItems | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -gt 0) { [System.Windows.Forms.Clipboard]::SetText(($ids -join "`r`n")); $script:UI.StatusText.Text = "Copied $($ids.Count) instance ID(s)." }
    })
    $ui.BtnDevMgr.Add_Click({ try { Start-Process -FilePath 'devmgmt.msc' } catch { } })
    $ui.BtnDevHide.Add_Click({
        $ids = @($script:UI.DevList.SelectedItems | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -eq 0) { return }
        $allHidden = (@($ids | Where-Object { -not (Test-DeviceHidden $_) }).Count -eq 0)
        Set-DevicesHidden $ids (-not $allHidden)
    })
    $ui.DevList.Add_SelectedIndexChanged({ Update-DevHideButton })
    $devMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miDevHide = $devMenu.Items.Add('Hide from profile lists')
    $miDevUnhide = $devMenu.Items.Add('Unhide')
    [void]$devMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miDevCopy = $devMenu.Items.Add('Copy instance ID')
    $miDevHide.Add_Click({ Set-DevicesHidden @($script:UI.DevList.SelectedItems | ForEach-Object { [string]$_.Tag }) $true })
    $miDevUnhide.Add_Click({ Set-DevicesHidden @($script:UI.DevList.SelectedItems | ForEach-Object { [string]$_.Tag }) $false })
    $miDevCopy.Add_Click({
        $ids = @($script:UI.DevList.SelectedItems | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -gt 0) { [System.Windows.Forms.Clipboard]::SetText(($ids -join "`r`n")); $script:UI.StatusText.Text = "Copied $($ids.Count) instance ID(s)." }
    })
    $ui.DevList.ContextMenuStrip = $devMenu
    # Profile controller list: hide from here, unhide everything from here
    $ctlMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miCtlHide = $ctlMenu.Items.Add('Hide from profile lists')
    $miCtlUnhide = $ctlMenu.Items.Add('Unhide all hidden devices')
    $ctlMenu.Add_Opening({
        param($s, $e)
        $sel = @($script:UI.CtlList.SelectedItems | Where-Object { $_.Tag -and -not $_.Checked })
        $s.Items[0].Enabled = ($sel.Count -gt 0)
        $s.Items[0].Text = if ($script:UI.CtlList.SelectedItems.Count -and $sel.Count -eq 0) { 'Hide from profile lists (untick it first)' } else { 'Hide from profile lists' }
        $n = @($script:AppSettings.HiddenDevices).Count
        $s.Items[1].Text = "Unhide all hidden devices ($n)"
        $s.Items[1].Enabled = ($n -gt 0)
    })
    $miCtlHide.Add_Click({ Set-DevicesHidden @($script:UI.CtlList.SelectedItems | Where-Object { $_.Tag -and -not $_.Checked } | ForEach-Object { [string]$_.Tag }) $true })
    $miCtlUnhide.Add_Click({ Set-DevicesHidden @($script:AppSettings.HiddenDevices) $false })
    $ui.CtlList.ContextMenuStrip = $ctlMenu

    # ----- Audio tab -----
    $ui.BtnMAudRefresh.Add_Click({ Fill-MainAudio })
    # ----- Audio mirroring -----
    $ui.MirMainList.Add_SelectedIndexChanged({
        $lv = $script:UI.MirMainList
        if ($lv.SelectedItems.Count) { $d = 0; [void][int]::TryParse([string]$lv.SelectedItems[0].SubItems[1].Text, [ref]$d); $script:UI.MirMainDelay.Value = [Math]::Min(500, $d) }
    })
    $ui.MirMainDelay.Add_ValueChanged({
        $lv = $script:UI.MirMainList
        if ($lv.SelectedItems.Count) { $lv.SelectedItems[0].SubItems[1].Text = [string][int]$script:UI.MirMainDelay.Value }
    })
    $ui.BtnMirSave.Add_Click({
        $script:DefaultAudio.MirrorTargets = @(Get-MirrorListTargets $script:UI.MirMainList)
        $script:AppSettings.MirrorBufferMs = @(5, 10, 15, 25, 40)[[Math]::Max(0, $script:UI.MirBuffer.SelectedIndex)]
        $script:AppSettings.MirrorPauseSec = if ($script:UI.MirPauseChk.Checked) { [int]$script:UI.MirPauseSec.Value } else { 0 }
        Save-Config
        Write-Log "Main mirror list saved: $((@($script:DefaultAudio.MirrorTargets | ForEach-Object { $_.Name })) -join ', ') (buffer $($script:AppSettings.MirrorBufferMs) ms)."
        Update-AudioMirror -Force
        Fill-MainAudio
        $script:UI.StatusText.Text = 'Mirroring saved.'
    })
    $ui.MirPauseChk.Add_CheckedChanged({ Set-UiEnabled $script:UI.MirPauseSec $script:UI.MirPauseChk.Checked })
    $ui.BtnFmtMatch.Add_Click({ try { Invoke-MatchAudioFormats -Kind 'Output' } catch { Write-Log "Match output formats failed: $($_.Exception.Message)" }; Fill-MainAudio })
    $ui.BtnFmtMatchIn.Add_Click({ try { Invoke-MatchAudioFormats -Kind 'Input' } catch { Write-Log "Match input formats failed: $($_.Exception.Message)" }; Fill-MainAudio })
    $ui.BtnFmtUndo.Add_Click({ try { Undo-AudioFormats } catch { Write-Log "Undo formats failed: $($_.Exception.Message)" }; Fill-MainAudio })
    $ui.MirProfMode.Add_SelectedIndexChanged({
        $on = ($script:UI.MirProfMode.SelectedIndex -eq 2)
        Set-UiEnabled $script:UI.MirProfList $on; Set-UiEnabled $script:UI.MirProfDelay $on
    })
    $ui.MirProfList.Add_SelectedIndexChanged({
        $lv = $script:UI.MirProfList
        if ($lv.SelectedItems.Count) { $d = 0; [void][int]::TryParse([string]$lv.SelectedItems[0].SubItems[1].Text, [ref]$d); $script:UI.MirProfDelay.Value = [Math]::Min(500, $d) }
    })
    $ui.MirProfDelay.Add_ValueChanged({
        $lv = $script:UI.MirProfList
        if ($lv.SelectedItems.Count) { $lv.SelectedItems[0].SubItems[1].Text = [string][int]$script:UI.MirProfDelay.Value }
    })

    $ui.BtnMAudSave.Add_Click({
        $o = Get-ComboAudioChoice $script:UI.MAudOut $script:UI.MAudOutIds
        $i = Get-ComboAudioChoice $script:UI.MAudIn $script:UI.MAudInIds
        $script:DefaultAudio.OutputId = $o.Id; $script:DefaultAudio.OutputName = $o.Name
        $script:DefaultAudio.InputId = $i.Id; $script:DefaultAudio.InputName = $i.Name
        Save-Config
        Write-Log "Updated main default audio (Output: '$($o.Name)', Input: '$($i.Name)')."
        $activeObj = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
        Set-AudioForProfile $activeObj
        Fill-MainAudio
        $script:UI.StatusText.Text = 'Main default audio saved.'
    })

    # ----- Mic tab -----
    $ui.BtnMicGlobal.Add_Click({
        $res = Show-PttSettingsDialog -Title 'Global Mic Hotkey Settings' -Current $script:GlobalPtt -IsProfile $false
        if ($null -ne $res) {
            $script:GlobalPtt = $res
            Save-Config
            Write-Log "Updated global mic hotkeys (Enabled: $($res.Enabled), HotkeyMode: $($res.HotkeyMode))."
            Update-PttEngine
            Update-Tooltip
            Rebuild-ContextMenu
            Update-MicTab
        }
    })
    $ui.MicSuspend.Add_Click({
        $script:PttSuspended = $script:UI.MicSuspend.Checked
        Write-Log $(if ($script:PttSuspended) { 'Mic hotkeys suspended by user.' } else { 'Mic hotkeys resumed by user.' })
        Update-PttEngine
        Update-Tooltip
        Rebuild-ContextMenu
    })
    $editMic = {
        if ($script:UI.MicList.SelectedItems.Count -gt 0) { Edit-ProfileMic $script:UI.MicList.SelectedItems[0].Tag }
    }
    $ui.MicList.Add_DoubleClick($editMic)
    $ui.BtnMicProfile.Add_Click($editMic)

    # ----- Tweaks tab -----
    $ui.TweakList.Add_SelectedIndexChanged({
        if ($script:UI.TweakList.SelectedItems.Count -eq 0) { return }
        $d = $script:UI.TweakList.SelectedItems[0].Tag
        $script:UI.TweakDesc.Text = "$($d.Description)$(if ($d.Restart) { "  Takes full effect after: $($d.Restart.ToLower())." })"
    })
    # Ticking applies, unticking reverts. Double-clicking a row must not flip the checkbox (ListView default).
    $ui.TweakList.Add_MouseDown({
        param($s, $e)
        $script:UI.TweakDblClick = ($e.Clicks -gt 1)
    })
    $ui.TweakList.Add_ItemCheck({
        param($s, $e)
        if ($script:UI.SuppressTweak -or -not $s.Created) { return }
        if ($script:UI.TweakDblClick -or $script:UI.TweakBusy) { $e.NewValue = $e.CurrentValue }
    })
    $ui.TweakList.Add_ItemChecked({
        param($s, $e)
        # Never apply a tweak because Windows replayed a tick while creating the list
        if ($script:UI.SuppressTweak -or $script:UI.TweakBusy -or -not $s.Created -or -not $e.Item -or -not $e.Item.Tag) { return }
        Set-TweakFromItem $e.Item
    })
    $ui.BtnTweakRevert.Add_Click({ Undo-AllTweaks })
    $ui.BtnTweakRefresh.Add_Click({ Refresh-TweakList })
    $ui.BtnRestorePoint.Add_Click({
        $script:UI.BtnRestorePoint.Enabled = $false
        Start-BgTask -Name 'Creating a restore point' -Script "Checkpoint-Computer -Description 'RigSwitch tweaks' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop; 'OK'" -Parameters @{} -OnDone {
            param($result, $err)
            $script:UI.BtnRestorePoint.Enabled = $true
            if ($err) {
                Write-Log "Restore point failed: $err"
                [void][System.Windows.Forms.MessageBox]::Show("The restore point could not be created:`n$err`n`nSystem Protection may be turned off for your system drive.", $script:AppName)
            } else {
                Write-Log 'Restore point created.'
                [void][System.Windows.Forms.MessageBox]::Show("Restore point requested. (Windows skips it if another restore point was created in the last 24 hours.)", $script:AppName)
            }
        }
    })

    # ----- Dashboard tab -----
    $ui.DashTimer.Add_Tick({
        $u = $script:UI
        if ($u.Form.Visible -and $u.Tabs.SelectedTab.Name -eq 'Dashboard') {
            try { Update-Dashboard } catch { Write-Log "Dashboard update error: $($_.Exception.Message)" 'Debug' }
        }
    })
    $ui.DashProfile.Add_SelectedIndexChanged({ Update-DashActivateButton })
    $ui.BtnDashActivate.Add_Click({
        $name = [string]$script:UI.DashProfile.SelectedItem
        if (-not $name) { return }
        if ($script:ManualOverrideName -eq $name) {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$name'."
            Check-Pollers
        } else {
            $script:ManualOverrideName = $name
            Write-Log "Manual override enabled for '$name'."
            Set-Busy "Activating '$name'..."
            try { Apply-ProfileState -TargetProfileName $name -ForceReapply $true } finally { Clear-Busy "'$name' is active (manual)." }
        }
        Update-Tooltip
        Rebuild-ContextMenu
        Update-Dashboard
    })
    $ui.BtnDashPause.Add_Click({
        $script:IsPaused = -not $script:IsPaused
        Write-Log $(if ($script:IsPaused) { 'Polling paused by user.' } else { 'Polling resumed by user.' })
        Update-Tooltip
        Rebuild-ContextMenu
        Update-Dashboard
    })
    $ui.BtnDashScan.Add_Click({ Request-DeviceScan ($script:UI.CtlAllHid.Checked -or $script:UI.DevAllHid.Checked) })
    $ui.BtnDashTest.Add_Click({ $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Test'] })
    $ui.BtnDashUpdate.Add_Click({ Check-ForUpdate $false; Update-Dashboard })
    $ui.DashProfiles.Add_DoubleClick({
        # Double-click a profile: open it on the Profiles tab
        if ($script:UI.DashProfiles.SelectedIndices.Count -eq 0) { return }
        $i = $script:UI.DashProfiles.SelectedIndices[0]
        if ($i -lt $script:Profiles.Count) {
            $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Profiles']
            Refresh-ProfileList $script:Profiles[$i]
        }
    })

    # ----- Controller Test tab -----
    $ui.JoyTimer.Add_Tick({ try { Update-JoyEvents } catch { Write-Log "Controller test update error: $($_.Exception.Message)" 'Debug' } })
    $ui.JoyCombo.Add_SelectedIndexChanged({ if (-not $script:UI.JoySuppress -and $script:JoyAvailable) { Set-JoySelection } })
    $ui.BtnJoyRefresh.Add_Click({
        Stop-JoyTest
        Start-JoyTest -Force
    })
    $ui.BtnJoyAllOn.Add_Click({
        try { if ($script:AllOnTest) { Restore-AfterAllControllersTest } else { Enable-AllControllersForTest } }
        catch { Write-Log "Enable all controllers failed: $($_.Exception.Message)"; Clear-Busy }
    })
    $ui.BtnJoyActivate.Add_Click({
        $prof = Get-JoyTargetProfile
        if (-not $prof) { return }
        if ([string]$script:UI.BtnJoyActivate.Tag -eq 'release') {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$($prof.Name)' (Controller Test)."
            Check-Pollers
            $script:UI.StatusText.Text = "Released '$($prof.Name)'. Profiles switch automatically again."
        } else {
            $script:ManualOverrideName = $prof.Name
            Write-Log "Manual override enabled for '$($prof.Name)' (Controller Test)."
            Set-Busy "Activating '$($prof.Name)' and enabling its controllers..."
            try { Apply-ProfileState -TargetProfileName $prof.Name -ForceReapply $true }
            finally { Clear-Busy "'$($prof.Name)' is active (manual). Its controllers appear here as Windows finishes enabling them." }
        }
        Update-Tooltip
        Rebuild-ContextMenu
        Set-JoySelection
    })
    $ui.BtnJoyReader.Add_Click({
        if ($script:UI.JoyRunning) {
            $script:UI.JoyUserStopped = $true
            Stop-JoyTest
            $script:UI.StatusText.Text = 'Controller reader stopped.'
            Write-Log 'Controller reader stopped by user.'
        } else {
            $script:UI.JoyUserStopped = $false
            Start-JoyTest -Force
            $script:UI.StatusText.Text = 'Controller reader started.'
            Write-Log 'Controller reader started by user.'
        }
    })
    $ui.BtnJoyReset.Add_Click({
        if ($script:UI.JoyAll.Checked) { foreach ($k in @($script:UI.JoyShownKeys)) { [JoyMonitor]::ResetStats([string]$k) } }
        else { [JoyMonitor]::ResetStats($script:UI.JoyView.DeviceKey) }
        $script:UI.JoyView.Invalidate()
    })
    $ui.JoyAll.Add_Click({
        if (-not $script:JoyAvailable) { return }
        $script:UI.JoyEvents.Items.Clear()
        Set-JoySelection
        $script:UI.JoyPanel.AutoScrollPosition = UiPt 0 0
    })
    $ui.JoyProfile.Add_SelectedIndexChanged({
        if ($script:UI.JoySuppress -or -not $script:JoyAvailable) { return }
        if ($script:UI.JoyAll.Checked) { $script:UI.JoyEvents.Items.Clear(); Set-JoySelection }
    })
    $ui.BtnJoyRumble.Add_Click({
        $dev = [JoyMonitor]::GetDevice($script:UI.JoyView.DeviceKey)
        if ($dev -and $dev.IsXInput) {
            if ([JoyMonitor]::Rumble($dev.XIndex, 50000, 50000, 800)) { $script:UI.StatusText.Text = 'Rumble sent (0.8 s, both motors).' }
            else { $script:UI.StatusText.Text = "The controller didn't accept the rumble command." }
        }
    })
    $ui.JoyKeys.Add_Click({
        [void][PushToTalk]::DrainKeyEvents()
        [PushToTalk]::KeyEventsEnabled = ($script:UI.JoyKeys.Checked -and $script:UI.JoyViewing)
    })
    $ui.BtnJoyClear.Add_Click({ $script:UI.JoyEvents.Items.Clear() })
    $ui.BtnJoyCopy.Add_Click({
        $all = @($script:UI.JoyEvents.Items | ForEach-Object { [string]$_ })
        if ($all.Count -gt 0) {
            [array]::Reverse($all)
            [System.Windows.Forms.Clipboard]::SetText(($all -join "`r`n"))
            $script:UI.StatusText.Text = "Copied $($all.Count) event(s)."
        }
    })
    $ui.BtnDevAwake.Add_Click({ try { Start-AwakeCheck } catch { Write-Log "Keeps-awake check failed: $($_.Exception.Message)"; $script:UI.BtnDevAwake.Enabled = $true } })
    $ui.BtnDevTest.Add_Click({
        if ($script:UI.DevList.SelectedItems.Count -gt 0) { $script:UI.JoyWantInstance = [string]$script:UI.DevList.SelectedItems[0].Tag }
        $script:UI.JoyAll.Checked = $false
        if ($script:UI.Tabs.SelectedTab.Name -eq 'Test') { Fill-JoyCombo }
        else { $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Test'] }
    })

    # ----- Log tab -----
    $ui.BtnLogRefresh.Add_Click({ Refresh-LogView })
    $ui.BtnLogFolder.Add_Click({ try { Start-Process explorer.exe $script:AppDir } catch { } })
    $ui.BtnLogClear.Add_Click({
        try { Remove-Item -LiteralPath $script:LogPath -Force -ErrorAction SilentlyContinue } catch { }
        Write-Log 'Log cleared by user.'
        Refresh-LogView
    })
    $ui.LogLevel.Add_SelectedIndexChanged({
        $new = [string]$script:UI.LogLevel.SelectedItem
        if (-not $new -or $new -eq [string]$script:AppSettings.LogLevel) { return }
        Write-Log "Log level changing from $($script:AppSettings.LogLevel) to $new."
        $script:AppSettings.LogLevel = $new
        Set-LogLevel $new
        Save-Config
        Write-Log "Log level is now $new."
        Refresh-LogView
    })
    $ui.LogTimer.Add_Tick({
        $u = $script:UI
        if ($u.Form.Visible -and $u.LogAuto.Checked -and $u.Tabs.SelectedTab.Name -eq 'Log') { Refresh-LogView }
    })
}

# ---------- Start Push-to-Talk engine ----------
try {
    [PushToTalk]::Start()
    if ([PushToTalk]::HookInstalled) {
        Write-Log 'Mic hotkey keyboard hook installed.' 'Debug'
    } else {
        Write-Log 'WARNING: Push-to-talk keyboard hook could not be installed; mic hotkeys will not work.'
    }
    # If a previous run was killed while inputs were muted, unmute everything push-to-talk may have touched.
    $pttKnownIds = Get-AllPttInputIds
    if ($pttKnownIds.Count -gt 0) { [PushToTalk]::ReleaseDevices([string[]]$pttKnownIds) }
} catch {
    Write-Log "Push-to-talk engine start error: $($_.Exception.Message)"
}
Update-PttEngine

Update-Tooltip
Rebuild-ContextMenu
$script:Tray.Visible = $true

$script:Tray.Add_DoubleClick({ Show-Manager })

# ---------- First run / installed copy ----------
Sync-LocalCopy
Ensure-AppIcon   # keeps the Desktop shortcut's icon file in step with the built-in icon
$script:WasFirstRun = -not [bool]$script:AppSettings.FirstRunDone
Invoke-FirstRun
Rebuild-ContextMenu   # reflect any 'Launch at Startup' change made during first run

# Audio mirroring: follow default-output changes, recover dropped devices, refresh the status columns
$script:MirrorTimer = New-Object System.Windows.Forms.Timer
$script:MirrorTimer.Interval = 3000
$script:MirrorTimer.Add_Tick({
    try {
        Test-AudioMirrorHealth
        $ui = $script:UI
        if ($ui -and $ui.Ready -and $ui.Form.Visible) {
            if ($ui.Tabs.SelectedTab.Name -eq 'Audio') { Update-MirrorListStatus $ui.MirMainList }
            elseif ($ui.Tabs.SelectedTab.Name -eq 'Profiles') { Update-MirrorListStatus $ui.MirProfList }
        }
    } catch { Write-Log "Mirror check error: $($_.Exception.Message)" 'Debug' }
})
$script:MirrorTimer.Start()
Update-AudioMirror

# Keep the tray tooltip's Mic: LIVE / MUTED in step with the engine
$script:LastMicOpen = $null
$script:MicStateTimer = New-Object System.Windows.Forms.Timer
$script:MicStateTimer.Interval = 200
$script:MicStateTimer.Add_Tick({
    try {
        $open = [PushToTalk]::IsMicOpen
        if ($open -ne $script:LastMicOpen) {
            $script:LastMicOpen = $open
            Update-Tooltip
        }
    } catch { }
})
$script:MicStateTimer.Start()

# First run, or nothing set up yet: open the manager so profiles can be created
if ($script:Profiles.Count -eq 0 -or $script:WasFirstRun) {
    try { Show-Manager 'Profiles' } catch { Write-Log "Manager window error: $($_.Exception.Message)" }
}

# Undo performance changes a previous session left behind (e.g. it was killed while a profile was active)
if ($script:PerfState) {
    Write-Log 'Restoring performance settings left over from the previous session.'
    Restore-PerfState
}

# ---------- Dynamic Poller Loop ----------
function Check-Pollers {
    if ($script:IsPaused) { return }
    $script:ProcSnap = $null   # fresh process snapshot for this check
    # First poll after launch: enforce the state fully (devices may be left over from before a reboot or a crash)
    $force = -not $script:StartupStateApplied
    $script:StartupStateApplied = $true
    if ($force) { Write-Log 'Startup: enforcing the current profile state on all managed controllers.' }

    # Enforce manual override if active
    if ($script:ManualOverrideName) {
        $exists = $script:Profiles | Where-Object { $_.Name -eq $script:ManualOverrideName } | Select-Object -First 1
        if ($exists) {
            Apply-ProfileState -TargetProfileName $script:ManualOverrideName -ForceReapply $force
            Update-TriggerPriority
            return
        } else {
            $script:ManualOverrideName = ''
        }
    }

    # Check profiles in list order for any running trigger executable
    $matchedProfileName = ''
    foreach ($prof in $script:Profiles) {
        $procNames = Get-ProcessNamesFromPaths $prof.TriggerExes
        if (Test-AnyProcessRunning $procNames) {
            $matchedProfileName = $prof.Name
            break
        }
    }
    if ($matchedProfileName -ne $script:ActiveProfileName) {
        Write-Log "Poller: trigger match changed to '$matchedProfileName' (was '$($script:ActiveProfileName)')." 'Debug'
    }

    Apply-ProfileState -TargetProfileName $matchedProfileName -ForceReapply $force
    Update-TriggerPriority

    # First poll only: if nothing is running at launch, put audio on the main default
    if (-not $script:AudioStartupApplied) {
        $script:AudioStartupApplied = $true
        if (-not $matchedProfileName) { Set-AudioForProfile $null }
    }
}

$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = $script:PollMs
$script:InPoll = $false
$script:Timer.Add_Tick({
    # Re-entrancy guard: ordered controller enabling and busy dialogs pump messages, which can fire this timer again
    if ($script:InPoll) { return }
    # With process events running, only do the full check when a program started/stopped, or every 15 s as a safety net
    if ($script:ProcWatchOk -and -not ([ProcWatch]::TakeDirty()) -and (-not $script:AppSettings.SafetyCheck15s -or ([DateTime]::UtcNow - $script:LastFullPoll).TotalSeconds -lt $script:PollHeartbeatSec)) { return }
    $script:LastFullPoll = [DateTime]::UtcNow
    $script:InPoll = $true
    try { Check-Pollers }
    catch { Write-Log "Tick error: $($_.Exception.Message)" }
    finally { $script:InPoll = $false }
})

# ---------- Crash check: did the last session end without exiting normally? ----------
$script:SessionMarker = Join-Path $script:AppDir 'session.running'
function Test-PreviousCrash {
    if (-not (Test-Path -LiteralPath $script:SessionMarker)) { return }
    try {
        $m = (Get-Content -LiteralPath $script:SessionMarker -Raw -ErrorAction Stop) -split '\|'
        $oldPid = [int]$m[0]
        $since = [DateTime]::Parse($m[1], [Globalization.CultureInfo]::InvariantCulture)
        $hexPid = '0x{0:x}' -f $oldPid
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = @(1000, 1026); StartTime = $since } -ErrorAction SilentlyContinue |
            Where-Object { $_.Message -match 'powershell' -and ($_.Message -match "(?i)$hexPid\b" -or $_.Message -match "\b$oldPid\b") } | Select-Object -First 2)
        if ($events.Count -eq 0) {
            Write-Log "The previous session (started $($since.ToString('yyyy-MM-dd HH:mm:ss'))) closed without exiting normally. Windows recorded no error for it (it may have been ended from Task Manager or by a shutdown)."
        } else {
            foreach ($ev in $events) {
                $body = (@($ev.Message -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 14) -join ' | '
                Write-Log "The previous session crashed at $($ev.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')) (Windows event $($ev.Id)): $body"
            }
        }
    } catch { Write-Log "Couldn't check how the previous session ended: $($_.Exception.Message)" 'Debug' }
}
# Removes the marker only if it belongs to this process (a restarted copy writes its own)
function Clear-SessionMarker {
    try {
        if (-not (Test-Path -LiteralPath $script:SessionMarker)) { return }
        $owner = ((Get-Content -LiteralPath $script:SessionMarker -Raw) -split '\|')[0]
        if ([int]$owner -eq $PID) { Remove-Item -LiteralPath $script:SessionMarker -Force -ErrorAction SilentlyContinue }
    } catch { }
}
Test-PreviousCrash
try { Set-Content -LiteralPath $script:SessionMarker -Value ("{0}|{1}" -f $PID, (Get-Date).ToString('o', [Globalization.CultureInfo]::InvariantCulture)) -ErrorAction Stop } catch { }
try { [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException) } catch { }
[System.Windows.Forms.Application]::add_ThreadException({ param($s, $e) Write-Log "Unhandled UI error: $($e.Exception.GetType().Name): $($e.Exception.Message) | $($e.Exception.StackTrace -replace '\r?\n', ' ')" })
[AppDomain]::CurrentDomain.add_UnhandledException({ param($s, $e) Write-Log "Fatal error: $($e.ExceptionObject)" })

Write-Log "Started v$($script:AppVersion). $($script:Profiles.Count) profile(s). Log level: $($script:AppSettings.LogLevel)."
Write-Log "Environment: PowerShell $($PSVersionTable.PSVersion), $([Environment]::OSVersion.VersionString), script: $(if ($script:SourceScriptPath) { $script:SourceScriptPath } else { '(in memory)' })" 'Debug'
Write-Log 'Dynamic Poller Engine Started Successfully.' 'Debug'
if (-not $script:JoyAvailable) { Write-Log "Controller test unavailable: $($script:JoyError)" }
Check-Pollers
if ($script:ProcWatchLoaded) {
    try { $script:ProcWatchOk = [ProcWatch]::Start() } catch { $script:ProcWatchOk = $false }
    if ($script:ProcWatchOk) { Write-Log "Process events active ($([ProcWatch]::Mode)): the poller only runs when a program starts or stops, plus a check every $($script:PollHeartbeatSec) s." }
    else { Write-Log "Process events unavailable ($([ProcWatch]::LastError)); polling every $([int]($script:PollMs / 1000)) s instead." }
}
$script:StartupDone = $true

# A newer RigSwitch was started: close cleanly so it can take over
$script:HandoverTimer = New-Object System.Windows.Forms.Timer
$script:HandoverTimer.Interval = 1000
$script:HandoverTimer.Add_Tick({
    try {
        if ($script:Handover.WaitOne(0)) {
            $script:HandoverTimer.Stop()
            Exit-RigSwitch 'A newer version of RigSwitch was started: closing so it can take over.'
        }
    } catch { }
})
$script:HandoverTimer.Start()

# Optional check for a newer version, once, 15 seconds after startup (notify only)
if ([bool]$script:AppSettings.AutoCheckUpdates) {
    $script:UpdateTimer = New-Object System.Windows.Forms.Timer
    $script:UpdateTimer.Interval = 15000
    $script:UpdateTimer.Add_Tick({
        $script:UpdateTimer.Stop()
        try { Check-ForUpdate $true } catch { Write-Log "Update check error: $($_.Exception.Message)" }
    })
    $script:UpdateTimer.Start()
}
$script:Timer.Start()


try {
    [System.Windows.Forms.Application]::Run()
} finally {
    Apply-ProfileState -TargetProfileName ''
    try { [PushToTalk]::Shutdown() } catch { }
    try { $script:Mutex.ReleaseMutex() } catch { }
    if ($script:ProcWatchOk) { try { [ProcWatch]::Stop() } catch { } }
    if ($script:AudioMirrorOk) { try { [AudioMirrorNs.AudioMirror]::Stop() } catch { } }
    Clear-SessionMarker
    Write-Log 'Exited.'
}
