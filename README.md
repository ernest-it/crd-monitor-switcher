# crd-monitor-switcher

Automatically switch a multi-monitor Windows PC to a **single monitor** while you're connected through
[Chrome Remote Desktop](https://remotedesktop.google.com/), and put everything back when you disconnect.

With one active display, Chrome Remote Desktop can resize it to fit your client window
(the "Resize desktop to fit" option), so you get a clean, native-resolution remote view instead of
scrolling around a giant multi-monitor desktop.

## What it does

**When you connect:**
- Saves your monitor layout (positions, rotation, resolution) and every window's position
- Turns off every monitor except the one you choose (default: your primary display)
- Disables the screen saver and the "turn off display" timeout
- Starts a watcher that pulls windows back on screen whenever CRD resizes the display, and switches back to
  the single monitor if the other displays come back on mid-session (for example a monitor that reconnects
  after losing signal)

**When you disconnect:**
- Restores your exact monitor layout (falls back to Windows' "Extend" if that's not possible, e.g. after a reboot)
- Restores your screen saver and display-off settings
- Moves every window back to where it was, including maximized/minimized state

No extra software to install - it's a single PowerShell script that calls the Windows display API
(`SetDisplayConfig`) through a small block of inline C#.

## Requirements

- Windows 10 (1607+) or Windows 11
- Chrome Remote Desktop host installed on the PC (the `chromoting` service)
- Windows PowerShell 5.1 (built in)

## Install

1. Download or clone this repo to a permanent folder (the scheduled tasks point at it).
2. Open PowerShell in that folder and see your display names:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\CrdMonitors.ps1 list
   ```
   ```
   LG ULTRAGEAR+  3440x1440 @ (0,0)
   ARZOPA  1920x1080 @ (-1080,-284)
   ```

3. Install the scheduled tasks, either keeping your primary display (the one at `(0,0)`) or a named one:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Install.ps1
   powershell -ExecutionPolicy Bypass -File .\Install.ps1 -KeepMonitor "LG ULTRAGEAR"
   ```

That's it. Connect from another device and the other monitors switch off.

## Manual use

```powershell
.\CrdMonitors.ps1 remote -Force [-KeepMonitor "name"]   # switch to single-monitor mode now
.\CrdMonitors.ps1 local -Force                          # restore everything now
.\CrdMonitors.ps1 list                                  # show active displays
```

Without `-Force`, `remote` and `local` only act when they match the newest Chrome Remote Desktop event
(connected / disconnected). That keeps a connection that drops within a second from leaving the PC stuck
in single-monitor mode.

## How it works

Chrome Remote Desktop writes to the Windows **Application** event log under the source `chromoting`:
event **1** when a client connects and event **2** when it disconnects. `Install.ps1` registers three
scheduled tasks for the current user:

| Task | Trigger | Runs |
|---|---|---|
| `CRD - single monitor on connect` | `chromoting` event 1 | `CrdMonitors.ps1 remote` |
| `CRD - restore monitors on disconnect` | `chromoting` event 2 | `CrdMonitors.ps1 local` |
| `CRD - keep windows on screen` | started by `remote` | `CrdMonitors.ps1 watch` (loops until disconnect) |

The tasks run hidden (`conhost.exe --headless`), as you, only while you're logged in - Windows only
allows display and window changes from inside your own session.

`CrdMonitors.ps1` is PowerShell with two embedded C# classes compiled at runtime via `Add-Type`:

- **`DisplayCfg`** - wraps `QueryDisplayConfig` / `SetDisplayConfig`. The active display paths and modes
  are saved as raw bytes and re-applied on restore; single-monitor mode applies only the chosen path.
- **`Windows`** - enumerates real app windows (`EnumWindows`, skipping hidden, tool and cloaked windows),
  saves/restores them with `Get/SetWindowPlacement`, and `FitOnScreen` moves or shrinks any normal window
  whose visible frame (`DWMWA_EXTENDED_FRAME_BOUNDS`) doesn't fit its monitor's work area.

Screen saver and display timeout are changed with `SystemParametersInfo` and `powercfg`; the originals
are saved to JSON and restored on disconnect.

State and the log live in `%LOCALAPPDATA%\CrdMonitorSwitcher\` (`CrdMonitors.log` shows every switch).

## Limitations

- Windows you move during the remote session go back to their pre-session position on disconnect;
  windows opened during the session are left alone.
- Windows belonging to programs running as administrator can't be moved by a normal-privilege script.
- The single-monitor layout is saved to Windows' display settings for the session, so reconnecting monitors
  don't undo it. If you later use the PC with a different set of monitors connected than at disconnect,
  Windows may still show one display; press Win+P and choose Extend once.
- If the PC reboots mid-session, the saved layout can't be re-applied exactly (adapter IDs change),
  so it falls back to Windows' "Extend" topology.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\Uninstall.ps1              # remove the tasks
powershell -ExecutionPolicy Bypass -File .\Uninstall.ps1 -RemoveData  # also delete saved state + log
```

## License

[MIT](LICENSE)
