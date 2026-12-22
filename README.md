# PC Health

Two scripts that diagnose a computer and tell you what is probably wrong with it:

| System | Script |
|---|---|
| Windows 10, 11, Server 2016 or newer | `pc-health-windows.ps1` |
| Linux | `pc-health-linux.sh` |

Each script is a single file that uses only what the system already has: nothing is downloaded or installed. They only read information: they don't repair, delete or change settings. The one thing they leave behind is a text report.

A progress bar shows the current step. A run usually takes under a minute. Slow checks are cut off so that the whole run stays at about 3 minutes even on a struggling computer; anything cut off is listed under **NOT CHECKED**.

## Using a pen drive

Copy `run-windows.cmd`, `pc-health-windows.ps1` and `pc-health-linux.sh` to the pen drive and run them from there. The report is saved as `pc-health-<computer>-<date>-<time>.txt` next to the scripts, not on the computer being checked. The pen drive must not be write-protected.

## Windows

**Easiest way:** put `run-windows.cmd` and `pc-health-windows.ps1` in the same folder, double-click `run-windows.cmd` and click **Yes** when Windows asks for permission. It inspects the last 30 days, and the window stays open at the end so you can read the result. If Windows shows "Windows protected your PC" for a downloaded file, choose **More info > Run anyway**.

**From PowerShell**, if you want to choose the options:

1. Copy `pc-health-windows.ps1` to the computer, for example to the Desktop.
2. Open the Start menu, type `powershell`, right-click **Windows PowerShell** and choose **Run as administrator**.
3. Run this, adjusting the path if you put the file elsewhere:

```powershell
powershell -ExecutionPolicy Bypass -File "$HOME\Desktop\pc-health-windows.ps1"
```

If the Desktop is synced by OneDrive, the path is usually `"$HOME\OneDrive\Desktop\pc-health-windows.ps1"`. If you typed another account's password to become administrator, `$HOME` is that account's folder, so write the full path instead.

`-ExecutionPolicy Bypass` applies only to this one run. The report is saved in the same folder as the script.

| Option | Meaning |
|---|---|
| `-Days 30` | Inspect 30 days of event logs (default 7) |
| `-Offline` | Skip the internet tests |
| `-Output C:\report.txt` | Save the report somewhere else |

## Linux

```bash
sudo bash pc-health-linux.sh
```

The report is saved in the same folder as the script. Detailed disk SMART data is included only if `smartctl` is already on the computer; otherwise the script uses the basic check most desktops have built in.

| Option | Meaning |
|---|---|
| `--days 30` | Inspect 30 days of logs (default 7) |
| `--offline` | Skip the internet tests |
| `--output FILE` | Choose where to save the report |

It needs bash 4 or newer. Under WSL it cannot see the physical hardware, so run the Windows script on that computer too.

## Reading the result

Start at **LIKELY PROBLEMS**, near the end:

- **LIKELY PROBLEMS**: the probable causes, combining related symptoms, each with the first thing to do. These are informed guesses, not proof.
- **ALL FINDINGS**: every problem found, with the evidence and what to do.
  - `CRITICAL`: act now. If it mentions a disk, back up before anything else.
  - `WARNING`: should be fixed, or is a likely cause of trouble.
  - `INFO`: worth knowing, often harmless.
- **NOT CHECKED**: tests that could not run, and why. Problems there would not show up, so don't read a clean result as "all good" until you have looked at this list.

The exit code is 0 for nothing serious, 1 for warnings and 2 for critical problems.

## Diagnosing a slow computer

1. Run the script **while the computer is being slow**. CPU, memory and disk activity are measured only for a few seconds.
2. Use `-Days 30` (or `--days 30`) to catch occasional crashes and disk errors.
3. Handle disk failure warnings first: back up before cleaning up or reinstalling anything.
4. The usual culprits are a mechanical hard disk, too little RAM, a full disk, overheating and, on Windows, too many startup programs or two antivirus programs.
5. Restart, apply one fix at a time and run the script again to compare reports.

## What is checked

| Area | Windows | Linux |
|---|---|---|
| CPU | Load, top programs, reduced speed | Load, top programs, I/O wait, VM steal |
| Memory | Free, committed, installed, top programs | Free, swap, pressure, ECC errors, top programs |
| Disk | Space, health, wear, response time, HDD or SSD | Space, inodes, SMART, RAID, response time, HDD or SSD |
| Crashes | Blue screens, hardware errors, abrupt stops, program crashes | Kernel crashes, hardware errors, abrupt stops, segfaults, out-of-memory kills |
| Heat and power | Temperature, CPU limiting, battery, power plan | Temperature, CPU limiting, battery, low voltage |
| Startup and services | Startup programs, startup time, crashing services, broken drivers | Failed or restarting services, startup time, unhealthy containers |
| Network | Packet loss, Wi-Fi, DNS, internet, clock | Packet loss, Wi-Fi, DNS, internet, clock |
| Security and updates | Antivirus, active malware, firewall, old or failing updates, system files | Pending updates, SSH, password guessing, extra root accounts |

## Limits

- The scripts cannot detect everything. They don't stress-test RAM, CPU or graphics card, and they are not a malware scanner.
- Some computers don't share temperature or disk health with the system.
- The internet tests contact `1.1.1.1` and `www.google.com`. Nothing from the report is sent anywhere.
- The report contains the computer name, installed program names and network details. Check it before sharing.
