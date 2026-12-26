# Portable Linux SSD Builder (Auto Mode)

A distributable Windows tool that turns an external SSD or USB drive into a **plug-and-play portable Linux drive** — without touching your internal Windows drive.

## What Is Going to Happen?
1. **Pick your drive & Linux file** — If you only have one external drive and one `.iso` file, the tool selects them for you automatically.
2. **One confirmation** — Type `ERASE` once to approve wiping that USB drive. Your main Windows drive is never touched or even visible to the installer.
   The detected disk format is shown before confirmation and is normalized to GPT before installation.
3. **Automatic setup** — The tool installs **VirtualBox** (if not already installed) and prepares a temporary virtual PC. If Windows needs a one-time restart first, it restarts and picks back up automatically.
4. **Install Linux** — A window opens with the normal Linux installer. Click through it and **uncheck "Restart now"** when it finishes.
5. **One short command** — Open the Terminal inside that Linux window and paste the command shown on screen. It makes the drive boot on **any** PC and powers the window off automatically.
6. **Automatic cleanup** — The tool deletes the temporary virtual PC, brings your drive back online, and tells you it's done. After that, just plug the drive into any PC, tap the boot menu key (`F11`/`F12`/`F9`/`F8`), and pick it.

## What's Automated?
- **Auto-detects** your external drive (if only 1 non-system drive is attached) and your Linux ISO (if 1 `.iso` is in this folder or `Downloads`).
- **One safety confirmation**: type `ERASE` once to approve wiping the target drive.
- **Disk format conversion**: detects the existing partition style and file systems, then wipes and initializes the target as GPT before use.
- **Auto-enables Windows Hypervisor Platform** if Hyper-V / Memory Integrity is active, **saves your selections**, and **auto-resumes after reboot** via `RunOnce`.
- **Auto-installs VirtualBox** via `winget` if it isn't installed.
- **Auto-builds `portfix.iso`**, launches a UEFI VM with *only* your target SSD attached, and copies the one-line fix command to your clipboard.
- **Zero-prompt fix + auto-shutdown**: `portable-fix.sh -y` applies all portability fixes with no prompts and powers off the VM automatically.
- **Auto-detects VM shutdown**, removes the temporary VM, deletes temp files, brings your SSD back online in Windows, and prints the final layout.

## How to Use
1. Plug in your external SSD/USB drive (20 GB+ recommended; **everything on it will be erased**).
2. Double-click **`Make-Portable-Linux.bat`** and approve the Administrator prompt.
3. Confirm the detected drive & ISO by typing **`ERASE`**.
4. *(If prompted for a one-time reboot, approve it — the tool automatically resumes after login.)*
5. When the VirtualBox window opens:
   - Run the normal Linux installer on `VBOX HARDDISK` and **uncheck "Restart now"** when done.
   - Open a Terminal in the live desktop and run:
     ```bash
     sudo mkdir -p /tmp/pf && sudo mount -L PORTFIX /tmp/pf && sudo bash /tmp/pf/portable-fix.sh -y
     ```
   - The script runs automatically and **powers off the VM**.
6. Wait a few seconds — the PowerShell window detects shutdown automatically and finishes everything.

## Booting Your Portable SSD
- Power on and tap your PC's boot menu key:
  - **F11**: MSI, ASRock
  - **F12**: Dell, Lenovo, Gigabyte
  - **F9**: HP
  - **F8**: ASUS
- Select your USB SSD.
- On some PCs you may need to disable **Secure Boot** in BIOS (or enroll keys with `sbctl`).
- On an **NVIDIA** PC using CachyOS, run `sudo chwd -a` once after first boot.
- Always click **Cancel** if Windows prompts to format the Linux partition.

## Files in This Folder
- `Make-Portable-Linux.bat` — One-click elevated launcher
- `Make-Portable-Linux.ps1` — Automated orchestrator (auto-detect, RunOnce resume, auto-cleanup)
- `portable-fix.sh` — Zero-prompt (`-y`) portability script (Arch/CachyOS, Debian/Ubuntu, Fedora)
- `README.md` — This guide
