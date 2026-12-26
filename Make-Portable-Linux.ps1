<#
.SYNOPSIS
  Highly automated, one-click builder that installs any Linux ISO onto an external SSD/USB drive
  as a plug-and-play, UEFI-bootable portable Linux system — without touching your internal drive.
  Features:
    - Auto-detects single external drive and single ISO in Downloads or script folder
    - Saves resume state & registers RunOnce if a reboot is needed to enable Windows Hypervisor Platform
    - Auto-installs VirtualBox via winget if missing
    - Auto-builds portfix.iso with a no-prompt (-y) portable-fix.sh that also auto-shuts down the VM
    - Auto-detects VM shutdown and immediately cleans up, removes temp files, and brings the SSD online
#>

$ErrorActionPreference = 'Stop'
$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$Launcher   = Join-Path $ScriptDir 'Make-Portable-Linux.bat'
$WorkDir    = Join-Path $env:TEMP 'PortableLinuxBuilder'
$ResumeFile = Join-Path $WorkDir 'resume.json'
$FixSrcDir  = Join-Path $WorkDir 'fixiso'
$FixIso     = Join-Path $WorkDir 'portfix.iso'
$FixScript  = Join-Path $ScriptDir 'portable-fix.sh'
$RunOnceKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
$RunOnceVal = 'PortableLinuxBuilderResume'
$VmName     = 'PortableLinux-Builder'
$VmDir      = Join-Path $env:USERPROFILE "VirtualBox VMs\$VmName"
$VbmPath    = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
$FixCmd     = 'sudo mkdir -p /tmp/pf && sudo mount -L PORTFIX /tmp/pf && sudo bash /tmp/pf/portable-fix.sh -y'

# ---------------- UI Helpers ----------------
function Write-Banner {
  Clear-Host
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host '         PORTABLE LINUX SSD BUILDER  (Auto Mode)                ' -ForegroundColor Cyan
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host ''
  Write-Host '  What is going to happen:' -ForegroundColor White
  Write-Host '   1. Pick your USB drive and Linux file (auto-detected if only 1).' -ForegroundColor Gray
  Write-Host '   2. Confirm ONCE to erase that USB drive. Your PC drive is safe.' -ForegroundColor Gray
  Write-Host '   3. This tool installs VirtualBox (if needed) and sets up a' -ForegroundColor Gray
  Write-Host '      temporary virtual PC. If Windows needs a reboot, it will' -ForegroundColor Gray
  Write-Host '      auto-resume right after login.' -ForegroundColor Gray
  Write-Host '   4. A Linux window opens: click through the normal installer.' -ForegroundColor Gray
  Write-Host '      When it finishes, UNCHECK "Restart now".' -ForegroundColor Gray
  Write-Host '   5. Paste one short command in the Linux terminal. It makes the' -ForegroundColor Gray
  Write-Host '      drive work on ANY PC and shuts down the window for you.' -ForegroundColor Gray
  Write-Host '   6. This tool cleans everything up and your drive is ready!' -ForegroundColor Gray
  Write-Host '      To use it later: plug in, tap F11/F12 at startup, pick it.' -ForegroundColor Gray
  Write-Host ''
  Write-Host '================================================================' -ForegroundColor Cyan
}

function Write-Step([int]$num, [int]$total, [string]$msg) {
  Write-Host "`n[$num/$total] $msg" -ForegroundColor Yellow
  Write-Host ('-' * 64) -ForegroundColor DarkGray
}

function Write-Ok([string]$msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }
function Write-Info([string]$msg) { Write-Host "  [..] $msg" -ForegroundColor Gray }
function Write-Warn([string]$msg) { Write-Host "  [!]  $msg" -ForegroundColor Magenta }

function Clear-ResumeState {
  Remove-Item $ResumeFile -Force -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path $RunOnceKey -Name $RunOnceVal -ErrorAction SilentlyContinue
}

function Save-ResumeState($disk, [string]$isoPath) {
  New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
  $state = [ordered]@{
    FriendlyName = $disk.FriendlyName
    SerialNumber = $disk.SerialNumber
    DiskId       = $disk.UniqueId
    Size         = [int64]$disk.Size
    DiskFormat   = Get-DiskFormatSummary -disk $disk
    IsoPath      = $isoPath
    Confirmed    = $true
  }
  $state | ConvertTo-Json | Set-Content -Path $ResumeFile -Encoding UTF8
  Set-ItemProperty -Path $RunOnceKey -Name $RunOnceVal -Value "`"$Launcher`""
}

function Get-DiskFormatSummary($disk) {
  $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue)
  if ($parts.Count -eq 0) {
    return "$($disk.PartitionStyle) / no partitions"
  }

  $formats = @()
  foreach ($part in $parts) {
    $volume = Get-Volume -Partition $part -ErrorAction SilentlyContinue
    $fileSystem = if ($volume -and $volume.FileSystem) { $volume.FileSystem } else { 'unformatted/unknown' }
    $label = if ($volume -and $volume.FileSystemLabel) { " ($($volume.FileSystemLabel))" } else { '' }
    $formats += "$fileSystem$label"
  }

  $uniqueFormats = @($formats | Sort-Object -Unique)
  if ($uniqueFormats.Count -eq 0) {
    return "$($disk.PartitionStyle) / no readable partitions"
  }
  return "$($disk.PartitionStyle): $($uniqueFormats -join ', ')"
}

function Build-PortfixIso([string]$sourceScript, [string]$outIso) {
  if (Test-Path $FixSrcDir) { Remove-Item $FixSrcDir -Recurse -Force }
  New-Item -ItemType Directory -Path $FixSrcDir -Force | Out-Null

  # Normalize to LF line endings so Linux bash runs cleanly
  $content = [IO.File]::ReadAllText($sourceScript) -replace "`r`n", "`n"
  [IO.File]::WriteAllText((Join-Path $FixSrcDir 'portable-fix.sh'), $content, (New-Object Text.UTF8Encoding $false))

  if (-not ('IsoWriter' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices.ComTypes;
public static class IsoWriter {
  public static void Write(object stream, string path, int blockSize, int totalBlocks) {
    IStream s = (IStream)stream;
    byte[] buf = new byte[blockSize];
    using (FileStream fs = File.Create(path)) {
      for (int i = 0; i < totalBlocks; i++) {
        s.Read(buf, blockSize, IntPtr.Zero);
        fs.Write(buf, 0, blockSize);
      }
    }
  }
}
'@
  }
  $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
  $fsi.FileSystemsToCreate = 3  # ISO9660 + Joliet
  $fsi.VolumeName = 'PORTFIX'
  $fsi.Root.AddTree($FixSrcDir, $false)
  $res = $fsi.CreateResultImage()
  if (Test-Path $outIso) { Remove-Item $outIso -Force }
  [IsoWriter]::Write($res.ImageStream, $outIso, $res.BlockSize, $res.TotalBlocks)
}

function Select-IsoFile {
  Add-Type -AssemblyName System.Windows.Forms
  $dlg = New-Object System.Windows.Forms.OpenFileDialog
  $dlg.Title = 'Select the Linux ISO file'
  $dlg.Filter = 'ISO Images (*.iso)|*.iso|All Files (*.*)|*.*'
  $downloads = Join-Path $env:USERPROFILE 'Downloads'
  if (Test-Path $downloads) { $dlg.InitialDirectory = $downloads }
  if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
    return $dlg.FileName
  }
  return $null
}

# ---------------- Main ----------------
Write-Banner

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
  Write-Warn 'Please launch Make-Portable-Linux.bat (it requests Administrator permission).'
  Read-Host 'Press Enter to exit'
  exit 1
}
if (-not (Test-Path $FixScript)) {
  throw "Missing portable-fix.sh next to this script ($FixScript)."
}

$totalSteps = 7
$resuming   = $false
$TargetDisk = $null
$IsoPath    = $null

# Check if we are auto-resuming after a Hypervisor Platform reboot
if (Test-Path $ResumeFile) {
  try {
    $saved = Get-Content $ResumeFile -Raw | ConvertFrom-Json
    $match = @(Get-Disk | Where-Object {
      -not $_.IsBoot -and -not $_.IsSystem -and
      $_.FriendlyName -eq $saved.FriendlyName -and
      [int64]$_.Size -eq [int64]$saved.Size -and
      ((-not $saved.SerialNumber) -or ($_.SerialNumber -eq $saved.SerialNumber)) -and
      ((-not $saved.DiskId) -or ($_.UniqueId -eq $saved.DiskId))
    })
    if ($match.Count -eq 1 -and (Test-Path $saved.IsoPath) -and $saved.Confirmed) {
      $TargetDisk = $match[0]
      $IsoPath    = $saved.IsoPath
      $TargetFormat = Get-DiskFormatSummary -disk $TargetDisk
      if ($saved.DiskFormat -and $saved.DiskFormat -ne $TargetFormat) {
        Clear-ResumeState
        throw "Target disk format changed during the reboot: expected '$($saved.DiskFormat)', found '$TargetFormat'. Nothing was changed."
      }
      $resuming   = $true
      Clear-ResumeState
      Write-Ok "Resuming automatically after reboot!"
      Write-Ok "Drive : Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName)"
      Write-Ok "Format: $(Get-DiskFormatSummary -disk $TargetDisk)"
      Write-Ok "ISO   : $IsoPath"
    } else {
      Clear-ResumeState
    }
  } catch {
    Clear-ResumeState
  }
}

# Step 1: Target drive selection (auto-selects if only 1 candidate)
if (-not $resuming) {
  Write-Step 1 $totalSteps 'Detecting external SSD / USB drive'
  $candidates = @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and $_.OperationalStatus -ne 'Lost Communication' } | Sort-Object Number)
  if ($candidates.Count -eq 0) {
    Write-Warn 'No secondary drives detected. Plug in your external SSD/USB drive and re-run.'
    Read-Host 'Press Enter to exit'
    exit 1
  }

  for ($i = 0; $i -lt $candidates.Count; $i++) {
    $d = $candidates[$i]
    $sz = [math]::Round($d.Size / 1GB, 1)
    $volInfo = Get-DiskFormatSummary -disk $d
    Write-Host ("  [{0}] Disk {1} | {2} | {3} | {4} GB | {5}" -f ($i + 1), $d.Number, $d.FriendlyName, $d.BusType, $sz, $volInfo) -ForegroundColor White
  }

  if ($candidates.Count -eq 1) {
    $TargetDisk = $candidates[0]
    Write-Ok "Auto-selected the only external drive: Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName)"
  } else {
    $choice = 0
    while ($choice -lt 1 -or $choice -gt $candidates.Count) {
      $raw = Read-Host "  Enter drive number (1-$($candidates.Count))"
      [void][int]::TryParse($raw, [ref]$choice)
    }
    $TargetDisk = $candidates[$choice - 1]
    Write-Ok "Selected: Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName)"
  }

  # Step 2: ISO selection (auto-selects if exactly 1 ISO in script folder or Downloads)
  Write-Step 2 $totalSteps 'Detecting Linux ISO'
  $downloads = Join-Path $env:USERPROFILE 'Downloads'
  $localIsos = @(Get-ChildItem -Path $ScriptDir -Filter '*.iso' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'portfix.iso' })
  $dlIsos    = if (Test-Path $downloads) { @(Get-ChildItem -Path $downloads -Filter '*.iso' -File -ErrorAction SilentlyContinue) } else { @() }

  if ($localIsos.Count -eq 1) {
    $IsoPath = $localIsos[0].FullName
    Write-Ok "Auto-selected ISO in builder folder: $($localIsos[0].Name)"
  } elseif ($dlIsos.Count -eq 1) {
    $IsoPath = $dlIsos[0].FullName
    Write-Ok "Auto-selected ISO in Downloads: $($dlIsos[0].Name)"
  } else {
    Write-Info 'Opening file picker (multiple or no ISOs auto-detected)...'
    $IsoPath = Select-IsoFile
    if (-not $IsoPath) {
      $manual = (Read-Host '  Paste full ISO path (or Enter to cancel)').Trim().Trim('"')
      if (-not $manual -or -not (Test-Path $manual)) {
        Write-Warn 'Cancelled - no ISO selected.'
        exit 0
      }
      $IsoPath = $manual
    }
    Write-Ok "Selected ISO: $IsoPath"
  }

  # Single irreversible-action safety confirmation
  $TargetSizeGB = [math]::Round($TargetDisk.Size / 1GB, 1)
  $IsoSizeGB    = [math]::Round((Get-Item $IsoPath).Length / 1GB, 2)
  $TargetFormat = Get-DiskFormatSummary -disk $TargetDisk
  Write-Host ''
  Write-Host '  ===================== ONE-TIME CONFIRMATION ===================' -ForegroundColor Red
  Write-Host "  ERASE DRIVE : Disk $($TargetDisk.Number) - $($TargetDisk.FriendlyName) ($TargetSizeGB GB, $($TargetDisk.BusType))" -ForegroundColor White
  Write-Host "  EXISTING FORMAT: $TargetFormat" -ForegroundColor White
  Write-Host "  INSTALL ISO : $(Split-Path -Leaf $IsoPath) ($IsoSizeGB GB)" -ForegroundColor White
  Write-Host '  ALL DATA ON THE SELECTED DRIVE WILL BE PERMANENTLY DELETED!' -ForegroundColor Red
  Write-Host '  After this, everything runs automatically until the VM opens.' -ForegroundColor Green
  Write-Host '  ===============================================================' -ForegroundColor Red
  $confirm = (Read-Host '  Type ERASE to start (anything else cancels)').Trim()
  if ($confirm -cne 'ERASE') {
    Write-Warn 'Cancelled by user. Nothing was changed.'
    exit 0
  }
}

$TargetSizeGB = [math]::Round($TargetDisk.Size / 1GB, 1)

# Step 3: Virtualization & auto-enable WHP with RunOnce auto-resume
Write-Step 3 $totalSteps 'Checking Windows virtualization'
$cs  = Get-CimInstance Win32_ComputerSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
if (-not $cpu.VirtualizationFirmwareEnabled -and -not $cs.HypervisorPresent) {
  Write-Warn 'CPU virtualization (VT-x / AMD-V / SVM) appears disabled in BIOS. Enable it and re-run.'
  Read-Host 'Press Enter to exit'
  exit 1
}
Write-Ok 'Hardware virtualization is available.'

if ($cs.HypervisorPresent) {
  $whp = (Get-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform).State
  if ($whp -ne 'Enabled') {
    Write-Info 'Enabling Windows Hypervisor Platform automatically...'
    Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All -NoRestart | Out-Null
    Save-ResumeState -disk $TargetDisk -isoPath $IsoPath
    Write-Ok 'Windows Hypervisor Platform enabled. Auto-resume scheduled for next login.'
    Write-Host ''
    Write-Host '  A one-time restart is required. This script will AUTO-START after login!' -ForegroundColor Cyan
    $rb = (Read-Host '  Restart now? [Y/n]').Trim()
    if ($rb -eq '' -or $rb -match '^(y|yes)$') {
      Restart-Computer -Force
    }
    exit 0
  }
  Write-Ok 'Windows Hypervisor Platform is enabled.'
}

# Step 4: Auto-install VirtualBox if missing
Write-Step 4 $totalSteps 'Ensuring VirtualBox is installed'
if (-not (Test-Path $VbmPath)) {
  if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Warn 'winget not found. Install VirtualBox from https://www.virtualbox.org/ and re-run.'
    Read-Host 'Press Enter to exit'
    exit 1
  }
  Write-Info 'Installing Oracle VirtualBox via winget (automatic)...'
  & winget install --id Oracle.VirtualBox -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
  if (-not (Test-Path $VbmPath)) {
    Write-Warn 'VirtualBox installation failed. Please install it manually and re-run.'
    Read-Host 'Press Enter to exit'
    exit 1
  }
  Write-Ok 'VirtualBox installed.'
} else {
  Write-Ok 'VirtualBox is already installed.'
}

# Step 5: Build helper ISO & prepare target disk
Write-Step 5 $totalSteps 'Building helper disc and preparing target SSD'
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
Build-PortfixIso -sourceScript $FixScript -outIso $FixIso
Write-Ok 'Helper ISO (portfix.iso) created.'

$verifyDisk = Get-Disk -Number $TargetDisk.Number -ErrorAction Stop
if ($verifyDisk.IsBoot -or $verifyDisk.IsSystem -or $verifyDisk.FriendlyName -ne $TargetDisk.FriendlyName -or [int64]$verifyDisk.Size -ne [int64]$TargetDisk.Size -or
    ($TargetDisk.UniqueId -and $verifyDisk.UniqueId -ne $TargetDisk.UniqueId)) {
  throw 'Target disk identity changed unexpectedly! Aborting for safety.'
}
$verifyFormat = Get-DiskFormatSummary -disk $verifyDisk
if ($TargetFormat -and $verifyFormat -ne $TargetFormat) {
  throw "Target disk format changed unexpectedly: expected '$TargetFormat', found '$verifyFormat'. Aborting for safety."
}

Write-Info "Wiping Disk $($verifyDisk.Number) ($($verifyDisk.FriendlyName)) and converting it to GPT..."
if ($verifyDisk.IsOffline) { Set-Disk -Number $verifyDisk.Number -IsOffline $false }
if ($verifyDisk.PartitionStyle -ne 'RAW') {
  Clear-Disk -Number $verifyDisk.Number -RemoveData -RemoveOEM -Confirm:$false
}
Initialize-Disk -Number $verifyDisk.Number -PartitionStyle GPT -Confirm:$false
Write-Ok "Disk $($verifyDisk.Number) normalized to GPT."
Set-Disk -Number $verifyDisk.Number -IsOffline $true
Write-Ok "Disk $($verifyDisk.Number) wiped and set offline for exclusive VM access."

# Step 6: Create & launch UEFI VirtualBox VM + auto-watch for shutdown
Write-Step 6 $totalSteps 'Launching UEFI VirtualBox VM'
$ErrorActionPreference = 'Continue'
if ((& $VbmPath list vms) -match "`"$VmName`"") {
  & $VbmPath unregistervm $VmName --delete | Out-Null
}
$ErrorActionPreference = 'Stop'
if (Test-Path $VmDir) { Remove-Item $VmDir -Recurse -Force }

$ramMB = [math]::Min(8192, [math]::Max(4096, [math]::Floor(($cs.TotalPhysicalMemory / 1MB) / 4)))
$cpus  = [math]::Min(6, [math]::Max(2, [int]$env:NUMBER_OF_PROCESSORS - 2))

& $VbmPath createvm --name $VmName --ostype Linux_64 --register | Out-Null
& $VbmPath modifyvm $VmName --firmware efi --memory $ramMB --cpus $cpus --ioapic on `
  --graphicscontroller vmsvga --vram 128 --nic1 nat --audio-enabled off `
  --usb-xhci on --mouse usbtablet --boot1 dvd --boot2 disk --boot3 none --boot4 none | Out-Null
& $VbmPath createmedium disk --filename "$VmDir\ssd-raw.vmdk" --format VMDK --variant RawDisk `
  --property "RawDrive=\\.\PhysicalDrive$($verifyDisk.Number)" | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Failed to create raw disk pointer for VirtualBox.' }

& $VbmPath storagectl $VmName --name SATA --add sata --controller IntelAhci --portcount 3 --hostiocache on | Out-Null
& $VbmPath storageattach $VmName --storagectl SATA --port 0 --device 0 --type hdd --medium "$VmDir\ssd-raw.vmdk" | Out-Null
& $VbmPath storageattach $VmName --storagectl SATA --port 1 --device 0 --type dvddrive --medium $IsoPath | Out-Null
& $VbmPath storageattach $VmName --storagectl SATA --port 2 --device 0 --type dvddrive --medium $FixIso | Out-Null

& $VbmPath startvm $VmName --type gui | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Failed to start VirtualBox VM.' }
Write-Ok "VM running ($ramMB MB RAM, $cpus CPUs, UEFI mode)."

# Copy the one-liner to Windows clipboard for convenience
try { Set-Clipboard -Value $FixCmd } catch {}

Write-Host ''
Write-Host '================ IN THE VM WINDOW (ONLY MANUAL PART) ================' -ForegroundColor Cyan
Write-Host "  1. Run the Linux installer on the ONLY disk (VBOX HARDDISK, $TargetSizeGB GB)." -ForegroundColor White
Write-Host '     When done: UNCHECK "Restart now" and close the installer.' -ForegroundColor Gray
Write-Host '  2. Open a Terminal in the live desktop and run (also copied to clipboard):' -ForegroundColor White
Write-Host "     $FixCmd" -ForegroundColor Yellow
Write-Host '     It runs automatically with NO prompts and powers off the VM when done.' -ForegroundColor Gray
Write-Host '=====================================================================' -ForegroundColor Cyan
Write-Host ''
Write-Info 'Watching VM automatically... cleanup will start the moment it powers off.'

# Auto-detect VM shutdown (no Enter press needed!)
$ErrorActionPreference = 'Continue'
Start-Sleep -Seconds 5
while ((& $VbmPath list runningvms) -match "`"$VmName`"") {
  Start-Sleep -Seconds 3
}
Write-Ok 'VM shutdown detected! Running automatic cleanup...'

# Step 7: Fully automatic cleanup & SSD restore
Write-Step 7 $totalSteps 'Cleaning up VM and bringing SSD back online'
if ((& $VbmPath list vms) -match "`"$VmName`"") {
  & $VbmPath unregistervm $VmName --delete | Out-Null
  Write-Ok "Removed temporary VM '$VmName'."
}
if (Test-Path $VmDir) { Remove-Item $VmDir -Recurse -Force }
$ErrorActionPreference = 'Stop'

$finalDisk = Get-Disk -Number $verifyDisk.Number -ErrorAction SilentlyContinue
if ($finalDisk -and $finalDisk.IsOffline) {
  Set-Disk -Number $finalDisk.Number -IsOffline $false
  Write-Ok "Disk $($finalDisk.Number) is back online in Windows."
}

Clear-ResumeState
Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Ok 'Temporary helper files cleaned up.'

Write-Host ''
Write-Host '  Final disk layout:' -ForegroundColor Cyan
Get-Disk | Format-Table Number,FriendlyName,BusType,PartitionStyle,IsOffline,IsBoot,IsSystem,@{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}} -AutoSize | Out-Host
Get-Partition -DiskNumber $verifyDisk.Number -ErrorAction SilentlyContinue | Format-Table DiskNumber,PartitionNumber,Type,@{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}} -AutoSize | Out-Host

Write-Host '================================================================' -ForegroundColor Green
Write-Host '  ALL DONE! Your portable UEFI Linux SSD is ready to boot.      ' -ForegroundColor Green
Write-Host '================================================================' -ForegroundColor Green
Write-Host '  Boot menu keys: F11 (MSI/ASRock) | F12 (Dell/Lenovo/Gigabyte) | F9 (HP) | F8 (ASUS)' -ForegroundColor White
Write-Host '  If Windows asks to "format the disk", always click Cancel.' -ForegroundColor Gray
Write-Host ''
Read-Host 'Press Enter to close'
