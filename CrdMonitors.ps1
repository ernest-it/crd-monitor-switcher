<#
  CrdMonitors.ps1  -  switch monitors for Chrome Remote Desktop sessions
    remote : save current layout + window positions, keep only one monitor active,
             disable screen saver + display-off timeout
    local  : restore the saved layout (falls back to Windows "Extend"),
             the screen saver / display-off settings, and window positions
    watch  : (started by remote) until disconnect, keep windows inside the resized monitor
             and switch back to the single monitor if other displays come back on
    list   : show active displays

  -KeepMonitor : part of the monitor name to keep (see `list`); empty = current primary display
  -Force       : run remote/local even if the newest Chrome Remote Desktop event says otherwise
#>
param(
    [ValidateSet('remote','local','watch','list')][string]$Mode = 'list',
    [string]$KeepMonitor = '',
    [switch]$Force
)

$Dir = Join-Path $env:LOCALAPPDATA 'CrdMonitorSwitcher'
New-Item -ItemType Directory -Force -Path $Dir | Out-Null
$Saved   = Join-Path $Dir 'saved-layout.bin'
$LogFile = Join-Path $Dir 'CrdMonitors.log'

function Log($msg) {
    $line = "{0:yyyy-MM-dd HH:mm:ss}  [{1}] {2}" -f (Get-Date), $Mode, $msg
    Add-Content -Path $LogFile -Value $line
    Write-Output $line
}

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Linq;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class DisplayCfg {
    [StructLayout(LayoutKind.Sequential)] public struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] public struct RATIONAL { public uint N; public uint D; }
    [StructLayout(LayoutKind.Sequential)] public struct PATH_SOURCE { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }
    [StructLayout(LayoutKind.Sequential)] public struct PATH_TARGET {
        public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology;
        public uint rotation; public uint scaling; public RATIONAL refreshRate; public uint scanLineOrdering;
        public int targetAvailable; public uint statusFlags; }
    [StructLayout(LayoutKind.Sequential)] public struct PATH_INFO { public PATH_SOURCE src; public PATH_TARGET tgt; public uint flags; }
    [StructLayout(LayoutKind.Explicit, Size = 64)] public struct MODE_INFO {
        [FieldOffset(0)] public uint infoType; [FieldOffset(4)] public uint id; [FieldOffset(8)] public LUID adapterId;
        [FieldOffset(16)] public uint width; [FieldOffset(20)] public uint height; [FieldOffset(24)] public uint pixelFormat;
        [FieldOffset(28)] public int posX; [FieldOffset(32)] public int posY; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct TARGET_NAME {
        public uint type; public uint size; public LUID adapterId; public uint id;
        public uint flags; public uint outputTechnology; public ushort edidManufactureId; public ushort edidProductCodeId;
        public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]  public string friendlyName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string devicePath; }

    [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint nPath, out uint nMode);
    [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint nPath, [Out] PATH_INFO[] paths, ref uint nMode, [Out] MODE_INFO[] modes, IntPtr topo);
    [DllImport("user32.dll")] static extern int SetDisplayConfig(uint nPath, PATH_INFO[] paths, uint nMode, MODE_INFO[] modes, uint flags);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref TARGET_NAME req);

    const uint QDC_ONLY_ACTIVE_PATHS = 0x2;
    // SDC_SAVE_TO_DATABASE: make Windows remember the layout for the connected set of monitors. Without it,
    // a monitor that drops out and reconnects (some do when they lose signal) makes Windows re-apply the
    // layout it remembered, turning every display back on in the middle of a session.
    const uint SDC_TOPOLOGY_EXTEND = 0x4, SDC_USE_SUPPLIED = 0x20, SDC_APPLY = 0x80, SDC_SAVE_TO_DATABASE = 0x200, SDC_ALLOW_CHANGES = 0x400;
    const uint MODE_SOURCE = 1;

    static void Query(out PATH_INFO[] paths, out MODE_INFO[] modes) {
        uint np, nm;
        int r = GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out np, out nm);
        if (r != 0) throw new Exception("GetDisplayConfigBufferSizes failed: " + r);
        paths = new PATH_INFO[np]; modes = new MODE_INFO[nm];
        r = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref np, paths, ref nm, modes, IntPtr.Zero);
        if (r != 0) throw new Exception("QueryDisplayConfig failed: " + r);
        Array.Resize(ref paths, (int)np); Array.Resize(ref modes, (int)nm);
    }

    public static string Name(PATH_INFO p) {
        var t = new TARGET_NAME { type = 2, size = (uint)Marshal.SizeOf(typeof(TARGET_NAME)), adapterId = p.tgt.adapterId, id = p.tgt.id };
        return DisplayConfigGetDeviceInfo(ref t) == 0 ? t.friendlyName : "?";
    }

    public static string[] List() {
        PATH_INFO[] p; MODE_INFO[] m; Query(out p, out m);
        return p.Select(x => {
            var s = m[x.src.modeInfoIdx];
            return string.Format("{0}  {1}x{2} @ ({3},{4})", Name(x), s.width, s.height, s.posX, s.posY);
        }).ToArray();
    }

    public static int ActiveCount() { PATH_INFO[] p; MODE_INFO[] m; Query(out p, out m); return p.Length; }

    static byte[] ToBytes<T>(T[] arr) where T : struct {
        int sz = Marshal.SizeOf(typeof(T)); var buf = new byte[sz * arr.Length];
        var h = GCHandle.Alloc(arr, GCHandleType.Pinned);
        try { Marshal.Copy(h.AddrOfPinnedObject(), buf, 0, buf.Length); } finally { h.Free(); }
        return buf;
    }
    static T[] FromBytes<T>(byte[] buf, int count) where T : struct {
        var arr = new T[count];
        var h = GCHandle.Alloc(arr, GCHandleType.Pinned);
        try { Marshal.Copy(buf, 0, h.AddrOfPinnedObject(), buf.Length); } finally { h.Free(); }
        return arr;
    }

    public static void Save(string file) {
        PATH_INFO[] p; MODE_INFO[] m; Query(out p, out m);
        using (var w = new BinaryWriter(File.Create(file))) {
            var pb = ToBytes(p); var mb = ToBytes(m);
            w.Write(p.Length); w.Write(m.Length); w.Write(pb); w.Write(mb);
        }
    }

    public static int Restore(string file) {
        int r = -1;
        if (File.Exists(file)) {
            using (var rd = new BinaryReader(File.OpenRead(file))) {
                int np = rd.ReadInt32(), nm = rd.ReadInt32();
                var p = FromBytes<PATH_INFO>(rd.ReadBytes(np * Marshal.SizeOf(typeof(PATH_INFO))), np);
                var m = FromBytes<MODE_INFO>(rd.ReadBytes(nm * Marshal.SizeOf(typeof(MODE_INFO))), nm);
                r = SetDisplayConfig((uint)np, p, (uint)nm, m, SDC_APPLY | SDC_USE_SUPPLIED | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE);
            }
        }
        if (r != 0) r = SetDisplayConfig(0, null, 0, null, SDC_APPLY | SDC_TOPOLOGY_EXTEND) == 0 ? 1 : r;
        return r;   // 0 = saved layout restored, 1 = fell back to Extend
    }

    // Keep only the display whose friendly name contains `match` (empty = the primary display, at 0,0);
    // move it to (0,0) so it's primary.
    public static int KeepOnly(string match) {
        PATH_INFO[] p; MODE_INFO[] m; Query(out p, out m);
        var keep = string.IsNullOrEmpty(match)
            ? p.Where(x => m[x.src.modeInfoIdx].posX == 0 && m[x.src.modeInfoIdx].posY == 0).ToArray()
            : p.Where(x => Name(x).IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0).ToArray();
        if (keep.Length == 0) {
            if (string.IsNullOrEmpty(match)) throw new Exception("No active display at (0,0)");
            return ActivateOnly(match);
        }
        var k = keep[0];
        m[k.src.modeInfoIdx].posX = 0; m[k.src.modeInfoIdx].posY = 0;
        return SetDisplayConfig(1, new[] { k }, (uint)m.Length, m, SDC_APPLY | SDC_USE_SUPPLIED | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE);
    }

    // The wanted display is connected but switched off (Windows fell back to the other monitors):
    // turn it on as the only display and let Windows pick its mode.
    static int ActivateOnly(string match) {
        const uint QDC_ALL_PATHS = 0x1, PATH_ACTIVE = 0x1, IDX_INVALID = 0xffffffff;
        uint np, nm;
        int r = GetDisplayConfigBufferSizes(QDC_ALL_PATHS, out np, out nm);
        if (r != 0) throw new Exception("GetDisplayConfigBufferSizes failed: " + r);
        var p = new PATH_INFO[np]; var m = new MODE_INFO[nm];
        r = QueryDisplayConfig(QDC_ALL_PATHS, ref np, p, ref nm, m, IntPtr.Zero);
        if (r != 0) throw new Exception("QueryDisplayConfig failed: " + r);
        var keep = p.Take((int)np).Where(x => x.tgt.targetAvailable != 0 &&
                       Name(x).IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0).ToArray();
        if (keep.Length == 0) throw new Exception("No connected display matching '" + match + "'");
        var k = keep[0];
        k.flags |= PATH_ACTIVE; k.src.modeInfoIdx = IDX_INVALID; k.tgt.modeInfoIdx = IDX_INVALID;
        return SetDisplayConfig(1, new[] { k }, 0, null, SDC_APPLY | SDC_USE_SUPPLIED | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE);
    }

    // Friendly names of the active displays
    public static string[] Names() {
        PATH_INFO[] p; MODE_INFO[] m; Query(out p, out m);
        return p.Select(x => Name(x)).ToArray();
    }
}
'@

Add-Type -Namespace Win32 -Name Spi -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint action, uint uParam, ref int pvParam, uint winIni);
[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint action, uint uParam, IntPtr pvParam, uint winIni);
'@

$SavedIdle = Join-Path $Dir 'saved-idle.json'

function Get-DisplayTimeout {
    $q = powercfg /query SCHEME_CURRENT SUB_VIDEO VIDEOIDLE
    $ac = ($q | Select-String 'Current AC Power Setting Index: (0x[0-9a-f]+)').Matches[0].Groups[1].Value
    $dc = ($q | Select-String 'Current DC Power Setting Index: (0x[0-9a-f]+)').Matches[0].Groups[1].Value
    @{ AC = [Convert]::ToInt32($ac, 16); DC = [Convert]::ToInt32($dc, 16) }
}

function Set-DisplayTimeout($ac, $dc) {
    powercfg /setacvalueindex SCHEME_CURRENT SUB_VIDEO VIDEOIDLE $ac
    powercfg /setdcvalueindex SCHEME_CURRENT SUB_VIDEO VIDEOIDLE $dc
    powercfg /setactive SCHEME_CURRENT
}

# Screen saver + display-off timeout: disable while remote, restore afterwards
function Disable-Idle {
    if (-not (Test-Path $SavedIdle)) {
        # read the registry value; SPI_GETSCREENSAVEACTIVE reports 0 when no screen saver is chosen
        $active = [int](Get-ItemProperty 'HKCU:\Control Panel\Desktop').ScreenSaveActive
        $t = Get-DisplayTimeout
        @{ ScreenSaveActive = $active; DisplayAC = $t.AC; DisplayDC = $t.DC } | ConvertTo-Json | Set-Content $SavedIdle
        Log "Saved idle settings: screensaver=$active, display-off AC=$($t.AC)s DC=$($t.DC)s"
    }
    [void][Win32.Spi]::SystemParametersInfo(0x11, 0, [IntPtr]::Zero, 3)                 # SPI_SETSCREENSAVEACTIVE off
    Set-DisplayTimeout 0 0
    Log "Screen saver and display-off timeout disabled"
}

function Restore-Idle {
    if (-not (Test-Path $SavedIdle)) { Log "No saved idle settings to restore"; return }
    $s = Get-Content $SavedIdle -Raw | ConvertFrom-Json
    [void][Win32.Spi]::SystemParametersInfo(0x11, [uint32]$s.ScreenSaveActive, [IntPtr]::Zero, 3)
    Set-DisplayTimeout $s.DisplayAC $s.DisplayDC
    Remove-Item $SavedIdle
    Log "Restored idle settings: screensaver=$($s.ScreenSaveActive), display-off AC=$($s.DisplayAC)s DC=$($s.DisplayDC)s"
}

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class Windows {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] public struct WINDOWPLACEMENT { public int length, flags, showCmd; public POINT ptMin, ptMax; public RECT rcNormal; }
    [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags; }
    delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h);
    [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr h);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int idx);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder sb, int n);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int hgt, uint flags);
    [DllImport("user32.dll")] static extern bool GetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT p);
    [DllImport("user32.dll")] static extern bool SetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT p);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr mon, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int v, int size);

    const int GWL_EXSTYLE = -20, WS_EX_TOOLWINDOW = 0x80;
    const int DWMWA_EXTENDED_FRAME_BOUNDS = 9, DWMWA_CLOAKED = 14;
    const uint SWP_NOZORDER = 0x4, SWP_NOACTIVATE = 0x10, SWP_NOOWNERZORDER = 0x200;
    static readonly HashSet<string> SkipClasses = new HashSet<string> { "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd" };

    // physical pixels, regardless of display scaling
    static void PerMonitorDpi() { SetThreadDpiAwarenessContext(new IntPtr(-4)); }

    // visible, titled, non-tool, non-cloaked top-level app windows
    static List<IntPtr> AppWindows() {
        var list = new List<IntPtr>();
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h) || GetWindowTextLength(h) == 0) return true;
            if ((GetWindowLong(h, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) != 0) return true;
            int cloaked; if (DwmGetWindowAttribute(h, DWMWA_CLOAKED, out cloaked, 4) == 0 && cloaked != 0) return true;
            var sb = new StringBuilder(256); GetClassName(h, sb, sb.Capacity);
            if (SkipClasses.Contains(sb.ToString())) return true;
            list.Add(h); return true;
        }, IntPtr.Zero);
        return list;
    }

    public static int SavePlacements(string file) {
        PerMonitorDpi();
        var lines = new List<string>();
        foreach (var h in AppWindows()) {
            var p = new WINDOWPLACEMENT { length = Marshal.SizeOf(typeof(WINDOWPLACEMENT)) };
            if (!GetWindowPlacement(h, ref p)) continue;
            lines.Add(string.Join("|", h.ToInt64(), p.flags, p.showCmd, p.ptMin.X, p.ptMin.Y, p.ptMax.X, p.ptMax.Y,
                                  p.rcNormal.L, p.rcNormal.T, p.rcNormal.R, p.rcNormal.B));
        }
        File.WriteAllLines(file, lines);
        return lines.Count;
    }

    public static int RestorePlacements(string file) {
        PerMonitorDpi();
        if (!File.Exists(file)) return 0;
        var fg = GetForegroundWindow(); int n = 0;
        foreach (var line in File.ReadAllLines(file)) {
            var f = line.Split('|'); if (f.Length != 11) continue;
            var h = new IntPtr(long.Parse(f[0])); if (!IsWindow(h)) continue;
            var p = new WINDOWPLACEMENT { length = Marshal.SizeOf(typeof(WINDOWPLACEMENT)),
                flags = int.Parse(f[1]), showCmd = int.Parse(f[2]),
                ptMin = new POINT { X = int.Parse(f[3]), Y = int.Parse(f[4]) },
                ptMax = new POINT { X = int.Parse(f[5]), Y = int.Parse(f[6]) },
                rcNormal = new RECT { L = int.Parse(f[7]), T = int.Parse(f[8]), R = int.Parse(f[9]), B = int.Parse(f[10]) } };
            if (p.showCmd == 1) p.showCmd = 4;        // SW_SHOWNORMAL -> SW_SHOWNOACTIVATE
            else if (p.showCmd == 2) p.showCmd = 7;   // SW_SHOWMINIMIZED -> SW_SHOWMINNOACTIVE
            if (SetWindowPlacement(h, ref p)) n++;
        }
        if (fg != IntPtr.Zero) SetForegroundWindow(fg);
        return n;
    }

    // Move/shrink any normal (non-maximized, non-minimized) window so its visible frame fits its monitor's work area.
    public static int FitOnScreen() {
        PerMonitorDpi();
        int n = 0;
        foreach (var h in AppWindows()) {
            if (IsIconic(h) || IsZoomed(h)) continue;
            RECT wr, vr; if (!GetWindowRect(h, out wr)) continue;
            if (DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, out vr, 16) != 0) vr = wr;
            var mi = new MONITORINFO { cbSize = Marshal.SizeOf(typeof(MONITORINFO)) };
            if (!GetMonitorInfo(MonitorFromWindow(h, 2), ref mi)) continue;   // MONITOR_DEFAULTTONEAREST
            var w = mi.rcWork;
            int vw = Math.Min(vr.R - vr.L, w.R - w.L), vh = Math.Min(vr.B - vr.T, w.B - w.T);
            int vx = Math.Max(w.L, Math.Min(vr.L, w.R - vw)), vy = Math.Max(w.T, Math.Min(vr.T, w.B - vh));
            if (vx == vr.L && vy == vr.T && vw == vr.R - vr.L && vh == vr.B - vr.T) continue;
            // translate visible-frame target back to window rect (invisible resize borders)
            int dl = vr.L - wr.L, dt = vr.T - wr.T, dr = wr.R - vr.R, db = wr.B - vr.B;
            if (SetWindowPos(h, IntPtr.Zero, vx - dl, vy - dt, vw + dl + dr, vh + dt + db, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER)) n++;
        }
        return n;
    }
}
'@

$SavedWindows = Join-Path $Dir 'saved-windows.txt'
$RemoteFlag   = Join-Path $Dir 'remote-active.flag'
$WatcherTask  = 'CRD - keep windows on screen'

# A connect and a disconnect can fire within a second of each other (a connection that drops at once,
# or a quick reconnect). Run remote/local one at a time, and let only the one that matches the newest
# Chrome Remote Desktop event act, so the monitors never end up in the wrong state.
# -Force skips that check, for running remote/local by hand.
$mutex = $null
if ($Mode -in 'remote','local') {
    $mutex = New-Object System.Threading.Mutex($false, 'CrdMonitorSwitcher')
    try { [void]$mutex.WaitOne(60000) } catch [System.Threading.AbandonedMutexException] {}
    if (-not $Force) {
        $last = $null
        try {
            $last = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'chromoting'; Id = 1, 2 } -MaxEvents 1 -ErrorAction Stop
        } catch { }   # no events / log unreadable: carry on
        $want = @{ remote = 1; local = 2 }[$Mode]
        if ($last -and $last.Id -ne $want) {
            Log "Skipped: the newest Chrome Remote Desktop event is $($last.Id) ($($last.TimeCreated.ToString('HH:mm:ss'))), so '$Mode' is out of date (use -Force to run anyway)"
            exit 0
        }
    }
}

try {
    switch ($Mode) {
        'list'   { [DisplayCfg]::List() }
        'remote' {
            if ([DisplayCfg]::ActiveCount() -gt 1) {
                [DisplayCfg]::Save($Saved)
                Log ("Saved layout: " + ([DisplayCfg]::List() -join ' | '))
                Log ("Saved positions of " + [Windows]::SavePlacements($SavedWindows) + " windows")
            } else {
                Log "Only one display active; keeping existing saved layout"
            }
            $r = [DisplayCfg]::KeepOnly($KeepMonitor)
            Log ("KeepOnly result: $r  ->  " + ([DisplayCfg]::List() -join ' | '))
            Disable-Idle
            # the flag holds the kept display's name, so the watcher can switch back to it
            $kept = @([DisplayCfg]::Names())
            Set-Content -Path $RemoteFlag -Value $(if ($kept.Count -eq 1) { $kept[0] } else { '' })
            Start-ScheduledTask -TaskName $WatcherTask
        }
        'watch'  {
            # runs for the whole remote session; CRD resizes the display whenever the client window changes
            Log "Window watcher started"
            $keep = "$(Get-Content $RemoteFlag -ErrorAction SilentlyContinue | Select-Object -First 1)".Trim()
            $lastErr = $null
            while (Test-Path $RemoteFlag) {
                # a failure here (e.g. the kept display briefly missing) must not end the watcher: log once, keep retrying
                try {
                    # the active displays can change mid-session (the CRD client, or a monitor reconnecting,
                    # turns the others back on; the kept display drops out): switch back to the kept one.
                    # Needs the kept display's name, so it's skipped for displays that don't report one.
                    if ($keep) {
                        $names = @([DisplayCfg]::Names())
                        if (-not ($names.Count -eq 1 -and $names[0] -eq $keep) -and (Test-Path $RemoteFlag)) {
                            $before = [DisplayCfg]::List() -join ' | '
                            $r = [DisplayCfg]::KeepOnly($keep)
                            if ($r -ne 0) { throw "KeepOnly failed ($r) while displays were: $before" }
                            Log ("Displays were: $before; switched back  ->  " + ([DisplayCfg]::List() -join ' | '))
                        }
                    }
                    $n = [Windows]::FitOnScreen()
                    if ($n -gt 0) { Log "Pulled $n window(s) back on screen" }
                    if ($lastErr) { Log "Recovered"; $lastErr = $null }
                } catch {
                    $msg = $_.Exception.Message
                    if ($msg -ne $lastErr) { Log "ERROR (still watching, will retry): $msg"; $lastErr = $msg }
                }
                Start-Sleep -Seconds 2
            }
            Log "Window watcher stopped"
        }
        'local'  {
            Remove-Item $RemoteFlag -ErrorAction SilentlyContinue   # stops the watcher
            Start-Sleep -Seconds 2   # let CRD finish tearing down its session
            $r = [DisplayCfg]::Restore($Saved)
            $how = @{0 = 'restored saved layout'; 1 = 'fell back to Extend'}[$r]
            if (-not $how) { $how = "FAILED ($r)" }
            Log ("Restore: $how  ->  " + ([DisplayCfg]::List() -join ' | '))
            Restore-Idle
            Start-Sleep -Seconds 2   # let Windows finish its own window shuffle first
            Log ("Restored positions of " + [Windows]::RestorePlacements($SavedWindows) + " windows")
        }
    }
} catch {
    Log ("ERROR: " + $_.Exception.Message)
    exit 1
}
