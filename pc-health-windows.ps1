<#
PC health check for Windows 10, 11 and Server 2016 or newer (PowerShell 5.1+).
Read-only: it changes nothing except writing a report file.

Open PowerShell as Administrator (some checks are skipped otherwise) and run:
  powershell -ExecutionPolicy Bypass -File .\pc-health-windows.ps1

Usually takes under a minute and never much more than 3 minutes. Needs nothing installed.

Options:
  -Days N        how many days of event logs to inspect (default 7)
  -Offline       skip the internet tests
  -Output FILE   where to save the report (default: Desktop)

Exit code: 0 = nothing serious, 1 = warnings, 2 = critical problems
#>
param(
    [ValidateRange(1, 365)][int]$Days = 7,
    [switch]$Offline,
    [string]$Output
)

$ErrorActionPreference = 'Stop'
$since = (Get-Date).AddDays(-$Days)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $Output) {
    $folder = [Environment]::GetFolderPath('Desktop')
    if (-not $folder) { $folder = $env:TEMP }
    $Output = Join-Path $folder ("pc-health-{0}-{1:yyyyMMdd-HHmmss}.txt" -f $env:COMPUTERNAME, (Get-Date))
}

# ---------------------------------------------------------------- helpers

# Checks run in a second thread and share these with it
$reportLines = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
$findings = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
$skipped = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
$tags = [hashtable]::Synchronized(@{})
$facts = [hashtable]::Synchronized(@{ isWorkstation = $true })
$colors = @{ CRITICAL = 'Red'; WARNING = 'Yellow'; INFO = 'Cyan' }

function Say([string]$Text, [string]$Color) {
    [void]$reportLines.Add([pscustomobject]@{ Text = $Text; Color = $Color })
}
function Detail([string]$Text) { Say "  $Text" }
function Skip([string]$Text) { [void]$skipped.Add($Text) }

function Add-Finding([string]$Severity, [string]$Tag, [string]$Title, [string]$Evidence, [string]$Advice) {
    [void]$findings.Add([pscustomobject]@{ Severity = $Severity; Title = $Title; Evidence = $Evidence; Advice = $Advice })
    $tags[$Tag] = $true
    Say "  [$Severity] $Title" $colors[$Severity]
}
function Test-Tag { foreach ($tag in $args) { if ($tags[$tag]) { return $true } }; return $false }

function Get-Cim([string]$Class, [string]$Namespace = 'root\cimv2') {
    Get-CimInstance -ClassName $Class -Namespace $Namespace -OperationTimeoutSec 20
}
function Get-Events([hashtable]$Filter) {
    try { Get-WinEvent -FilterHashtable $Filter -MaxEvents 10000 }
    catch { if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
}
# "chrome x12, explorer x3" from a list of names
function Format-Counts($Names) {
    ($Names | Where-Object { $_ } | Group-Object | Sort-Object Count -Descending | Select-Object -First 5 |
        ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ', '
}

# Prints what the checks reported since the last call
$script:printedLines = 0
function Show-NewLines {
    while ($printedLines -lt $reportLines.Count) {
        $line = $reportLines[$printedLines]
        $script:printedLines++
        if ($line.Color) { Write-Host $line.Text -ForegroundColor $line.Color } else { Write-Host $line.Text }
    }
}

# Only cosmetic, so a console that cannot draw it must never stop the diagnosis
function Show-Progress([string]$Status, [int]$Percent, [switch]$Completed) {
    try { Write-Progress -Activity 'PC health check' -Status $Status -PercentComplete ([math]::Min(100, $Percent)) -Completed:$Completed } catch { }
}

function New-Worker {
    $state = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in 'Say', 'Detail', 'Skip', 'Add-Finding', 'Get-Cim', 'Get-Events', 'Format-Counts') {
        $state.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry $name, (Get-Content "function:$name")))
    }
    $values = @{
        reportLines = $reportLines; findings = $findings; skipped = $skipped; tags = $tags; facts = $facts; colors = $colors
        since = $since; isAdmin = $isAdmin; Offline = $Offline; ErrorActionPreference = 'Stop'; ProgressPreference = 'SilentlyContinue'
    }
    foreach ($name in $values.Keys) {
        $state.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry $name, $values[$name], ''))
    }
    $runspace = [runspacefactory]::CreateRunspace($state)
    $runspace.Open()
    $runspace
}

# Runs one check in the second thread while this one moves the progress bar. A check that breaks or
# hangs (a dying disk can block Windows calls) is abandoned: the others still run and the report says so.
$clock = [Diagnostics.Stopwatch]::StartNew()
$timeBudget = 180
$stepNumber = 0
$abandoned = $false
$stepCount = if ($isAdmin) { 21 } else { 18 }
$worker = New-Worker
function Invoke-Check([string]$Name, [scriptblock]$Check, [int]$Limit = 30) {
    $script:stepNumber++
    $limitSeconds = [math]::Min($Limit, $timeBudget - $clock.Elapsed.TotalSeconds)
    if ($limitSeconds -le 0) { Skip "${Name}: the $timeBudget s time limit was reached"; return }
    $shell = [powershell]::Create()
    $shell.Runspace = $worker
    [void]$shell.AddScript($Check.ToString())
    $stepClock = [Diagnostics.Stopwatch]::StartNew()
    $running = $shell.BeginInvoke()
    do {
        Show-Progress "Step $stepNumber of ${stepCount}: $Name ($([int]$clock.Elapsed.TotalSeconds) s)" (100 * ($stepNumber - 1) / $stepCount)
        $finished = $running.AsyncWaitHandle.WaitOne(300)
        Show-NewLines
    } until ($finished -or $stepClock.Elapsed.TotalSeconds -ge $limitSeconds)
    if ($finished) {
        try { [void]$shell.EndInvoke($running) } catch { Skip "${Name}: $($_.Exception.GetBaseException().Message.Trim())" }
        $shell.Dispose()
    } else {
        [void]$shell.BeginStop($null, $null)
        $script:abandoned = $true
        $script:worker = New-Worker
        Skip "${Name}: stopped after $([int]$limitSeconds) s without finishing"
    }
}

# ---------------------------------------------------------------- checks

Say "PC health check - $env:COMPUTERNAME - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
if (-not $isAdmin) { Say 'Not running as Administrator: some checks will be skipped.' 'Yellow' }

Say ''; Say '== System ==' 'Cyan'
Invoke-Check 'System information' {
    $os = Get-Cim Win32_OperatingSystem
    $computer = Get-Cim Win32_ComputerSystem
    $processor = @(Get-Cim Win32_Processor)[0]
    $uptimeDays = [int]((Get-Date) - $os.LastBootUpTime).TotalDays
    $facts.isWorkstation = $os.ProductType -eq 1
    Detail "OS:      $($os.Caption) build $($os.BuildNumber)"
    Detail "Machine: $($computer.Manufacturer) $($computer.Model)"
    Detail "CPU:     $($processor.Name.Trim()) ($($computer.NumberOfLogicalProcessors) threads)"
    Detail "Started: $($os.LastBootUpTime.ToString('yyyy-MM-dd HH:mm')) ($uptimeDays days ago)"

    if ($facts.isWorkstation -and [int]$os.BuildNumber -lt 22000 -and $os.Caption -notmatch 'LTS[BC]') {
        Add-Finding WARNING os-eol 'This Windows version is out of support' "$($os.Caption), support ended 2025-10-14 at the latest" `
            'Upgrade to Windows 11, or enrol in Extended Security Updates if the hardware is not compatible.'
    }
    if ($facts.isWorkstation -and $uptimeDays -ge 14) {
        Add-Finding WARNING uptime 'Windows has not been restarted for a long time' "$uptimeDays days" `
            'Choose Restart. "Shut down" is not enough: Fast Startup keeps the old session.'
    }
    if ($facts.isWorkstation -and $computer.NumberOfLogicalProcessors -le 2) {
        Add-Finding WARNING weak-cpu 'The processor is very limited for current Windows' "$($processor.Name.Trim()), $($computer.NumberOfLogicalProcessors) threads" `
            'Keep few programs and tabs open, and make sure it has an SSD and 8 GB of RAM. If it is still too slow, replace the computer: the processor cannot be upgraded cheaply.'
    }
}
Invoke-Check 'Pending restart' {
    $rebootKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    if ($rebootKeys | Where-Object { Test-Path $_ }) {
        Add-Finding WARNING reboot 'A restart is pending' 'Windows is waiting to finish an update' 'Restart the computer.'
    }
}

Say ''; Say '== CPU and disk activity (sampling about 8 seconds) ==' 'Cyan'
Invoke-Check 'CPU and disk activity' {
    $threads = (Get-Cim Win32_ComputerSystem).NumberOfLogicalProcessors
    $diskBefore = @(Get-Cim Win32_PerfRawData_PerfDisk_PhysicalDisk)
    $cpuSamples = @(); $performanceSamples = @(); $diskBusy = @{}; $processTotals = @{}
    foreach ($sample in 1..4) {
        Start-Sleep -Seconds 1
        $cpu = Get-Cim Win32_PerfFormattedData_Counters_ProcessorInformation | Where-Object Name -eq '_Total'
        $cpuSamples += [double]$cpu.PercentProcessorTime
        $performanceSamples += [double]$cpu.PercentProcessorPerformance
        foreach ($disk in Get-Cim Win32_PerfFormattedData_PerfDisk_PhysicalDisk) {
            $diskBusy[$disk.Name] += (100 - [math]::Min(100, [double]$disk.PercentIdleTime)) / 4
        }
        foreach ($process in Get-Cim Win32_PerfFormattedData_PerfProc_Process) {
            if ($process.Name -in '_Total', 'Idle' -or $process.IDProcess -eq $PID) { continue }
            $processTotals[($process.Name -replace '#\d+$')] += [double]$process.PercentProcessorTime / $threads / 4
        }
    }
    $diskAfter = @(Get-Cim Win32_PerfRawData_PerfDisk_PhysicalDisk)

    $busy = [int]($cpuSamples | Measure-Object -Average).Average
    $performance = [int]($performanceSamples | Measure-Object -Average).Average
    $topText = ($processTotals.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5 |
        ForEach-Object { '{0} {1:N0}%' -f $_.Key, $_.Value }) -join ', '
    Detail "CPU busy $busy%, running at $performance% of its base speed"
    Detail "Top CPU: $topText"
    if ($busy -ge 85) {
        Add-Finding WARNING cpu "CPU is saturated ($busy% busy)" "Top: $topText" `
            'Close or investigate the top program. If it is Windows Update or antivirus, let it finish and test again.'
    }
    if ($busy -ge 40 -and $performance -gt 0 -and $performance -lt 60) {
        Add-Finding WARNING heat 'The CPU is running far below its normal speed under load' "$performance% of base speed at $busy% load" `
            'Usually overheating or a weak charger: clean the fans, use the original charger, check the power mode.'
    }

    foreach ($after in $diskAfter | Where-Object Name -ne '_Total') {
        $before = $diskBefore | Where-Object Name -eq $after.Name
        if (-not $before) { continue }
        $operations = [double]$after.AvgDisksecPerTransfer_Base - [double]$before.AvgDisksecPerTransfer_Base
        $ticks = [double]$after.AvgDisksecPerTransfer - [double]$before.AvgDisksecPerTransfer
        if ($ticks -lt 0) { $ticks += 4294967296 }    # 32-bit counter wrapped around
        $busyPercent = [int]$diskBusy[$after.Name]
        if ($operations -lt 20) { Detail "Disk $($after.Name): idle"; continue }
        $latency = 1000 * $ticks / [double]$after.Frequency_PerfTime / $operations
        Detail ('Disk {0}: {1:N1} ms per operation, {2}% busy' -f $after.Name, $latency, $busyPercent)
        if ($latency -ge 100 -or $busyPercent -ge 90) {
            Add-Finding WARNING disk-slow "Disk $($after.Name) is overloaded or slow" ('{0:N0} ms per operation, {1}% busy' -f $latency, $busyPercent) `
                'Sort Task Manager by the Disk column and pause or close the top program. If nothing is using it, back up and check disk health. Normal is ~1 ms for an SSD and ~10-20 ms for a hard disk.'
        }
    }
}

Say ''; Say '== Memory ==' 'Cyan'
Invoke-Check 'Memory' {
    $os = Get-Cim Win32_OperatingSystem
    $counters = Get-Cim Win32_PerfFormattedData_PerfOS_Memory
    $installedGb = (Get-Cim Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum / 1GB
    if (-not $installedGb) { $installedGb = $os.TotalVisibleMemorySize / 1MB }
    $availablePercent = [int](100 * $os.FreePhysicalMemory / $os.TotalVisibleMemorySize)
    $commitPercent = [int]$counters.PercentCommittedBytesInUse
    $topText = (Get-Process | Group-Object ProcessName | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Megabytes = ($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB }
        } | Sort-Object Megabytes -Descending | Select-Object -First 5 |
        ForEach-Object { '{0} {1:N0} MB' -f $_.Name, $_.Megabytes }) -join ', '
    Detail ('RAM {0:N0} GB, {1}% available; committed {2}% of the limit' -f $installedGb, $availablePercent, $commitPercent)
    Detail "Top memory (same name added up): $topText"

    $evidence = "$availablePercent% available, $commitPercent% committed. Top: $topText"
    if ($availablePercent -lt 5 -or $commitPercent -ge 95) {
        Add-Finding CRITICAL memory 'Memory is almost exhausted' $evidence 'Close the top programs or add RAM.'
    } elseif ($availablePercent -lt 15 -or $commitPercent -ge 85) {
        Add-Finding WARNING memory 'Memory is running low' $evidence 'Close the top programs or add RAM.'
    }
    if ($facts.isWorkstation -and $installedGb -lt 7) {
        Add-Finding WARNING small-ram 'This computer has little RAM for current Windows' ('{0:N0} GB installed' -f $installedGb) `
            'Upgrade to at least 8 GB (16 GB is comfortable), if the model allows it.'
    }
}

Say ''; Say '== Disks ==' 'Cyan'
Invoke-Check 'Disk space' {
    foreach ($volume in Get-Cim Win32_LogicalDisk | Where-Object { $_.DriveType -eq 3 -and $_.Size -gt 0 }) {
        $freeGb = $volume.FreeSpace / 1GB
        $freePercent = 100 * $volume.FreeSpace / $volume.Size
        $isSystem = $volume.DeviceID -eq $env:SystemDrive
        $evidence = '{0:N0} GB free of {1:N0} GB ({2:N0}%)' -f $freeGb, ($volume.Size / 1GB), $freePercent
        Detail "$($volume.DeviceID) $evidence"
        if (($isSystem -and $freeGb -lt 5) -or ($freePercent -lt 3 -and $freeGb -lt 20)) {
            $severity = 'CRITICAL'
        } elseif (($isSystem -and $freeGb -lt 20) -or ($freePercent -lt 10 -and $freeGb -lt 50)) {
            $severity = 'WARNING'
        } else { continue }
        Add-Finding $severity disk-full "Drive $($volume.DeviceID) is nearly full" $evidence `
            'Use Settings > System > Storage > Cleanup recommendations, and move large files elsewhere. Windows slows down and updates fail without free space.'
        if ($isSystem) {
            foreach ($folder in "$env:SystemDrive\Windows.old", "$env:SystemRoot\SoftwareDistribution\Download", "$env:SystemRoot\Temp", $env:TEMP, "$env:USERPROFILE\Downloads") {
                # -Recurse on a missing folder would search the whole drive for that name
                if (-not (Test-Path -LiteralPath $folder)) { continue }
                $size = 0
                $timer = [Diagnostics.Stopwatch]::StartNew()
                do {    # runs once; gives "break" a loop to leave when a huge folder takes too long
                    Get-ChildItem -LiteralPath $folder -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
                        $size += $_.Length
                        if ($timer.Elapsed.TotalSeconds -gt 4) { break }
                    }
                } while ($false)
                if ($size -ge 500MB) { Detail ('  at least {0:N1} GB in {1}' -f ($size / 1GB), $folder) }
            }
        }
    }
}
Invoke-Check 'Disk health' {
    $systemDiskNumber = $null
    try { $systemDiskNumber = (Get-Partition -DriveLetter $env:SystemDrive[0]).DiskNumber } catch { Skip 'Which disk holds Windows: could not be determined' }
    foreach ($disk in Get-PhysicalDisk) {
        $isSystem = $null -ne $systemDiskNumber -and "$($disk.DeviceId)" -eq "$systemDiskNumber"
        $label = "$($disk.FriendlyName) ($($disk.MediaType), $($disk.BusType), {0:N0} GB)" -f ($disk.Size / 1GB)
        Detail "$label$(if ($isSystem) { ' [Windows is here]' }): $($disk.HealthStatus)"
        if ("$($disk.HealthStatus)" -in 'Unhealthy', 'Warning') {
            Add-Finding CRITICAL disk-fail "Disk $($disk.FriendlyName) reports bad health" "$($disk.HealthStatus), $($disk.OperationalStatus -join ' ')" 'Back up immediately and replace the disk.'
        }
        if ($isSystem -and "$($disk.MediaType)" -eq 'HDD') {
            Add-Finding WARNING slow-hdd 'Windows runs from a mechanical hard disk' $label `
                'Moving Windows to an SSD is usually the biggest speed-up for an old computer.'
        }
        if ($isAdmin) {
            $reliability = $disk | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
            if ($reliability) {
                Detail "  wear $($reliability.Wear)%, uncorrected read errors $($reliability.ReadErrorsUncorrected), temperature $($reliability.Temperature) C, $($reliability.PowerOnHours) hours on"
                if ($reliability.ReadErrorsUncorrected -gt 0 -or $reliability.Wear -ge 90) {
                    Add-Finding CRITICAL disk-fail "Disk $($disk.FriendlyName) shows damage or wear" `
                        "uncorrected read errors $($reliability.ReadErrorsUncorrected), wear $($reliability.Wear)%" 'Back up now and plan to replace the disk.'
                }
                if ($reliability.Temperature -ge 70) {
                    Add-Finding WARNING heat "Disk $($disk.FriendlyName) is very hot" "$($reliability.Temperature) C" 'Improve cooling or add an SSD heatsink.'
                }
            }
        }
    }
    if (-not $isAdmin) { Skip 'Disk wear, read errors and SMART failure prediction: need Administrator' }
}
if ($isAdmin) {
    Invoke-Check 'SMART failure prediction (many NVMe and USB disks do not support it)' {
        foreach ($disk in Get-Cim MSStorageDriver_FailurePredictStatus 'root\wmi' | Where-Object PredictFailure) {
            Add-Finding CRITICAL disk-fail 'A disk predicts its own failure (SMART)' $disk.InstanceName 'Back up immediately and replace the disk.'
        }
    }
}

Say ''; Say "== Event logs (last $Days days) ==" 'Cyan'
Invoke-Check 'System event log' {
    $events = @(Get-Events @{ LogName = 'System'; Level = 1, 2, 3; StartTime = $since })
    Detail "$($events.Count) errors and warnings in the System log"
    function Select-Event([string]$Provider, [int[]]$Ids) {
        $events | Where-Object { $_.ProviderName -match $Provider -and (-not $Ids -or $_.Id -in $Ids) }
    }
    function Add-EventFinding($Matched, [int]$Minimum, [string]$Severity, [string]$Tag, [string]$Title, [string]$Advice, [string]$Extra) {
        $list = @($Matched | Where-Object { $_ })    # an empty result arrives as one $null
        if ($list.Count -lt $Minimum) { return }
        $sources = Format-Counts ($list | ForEach-Object { "$($_.ProviderName) event $($_.Id)" })
        $evidence = "$sources; last $($list[0].TimeCreated.ToString('yyyy-MM-dd HH:mm'))"
        if ($Extra) { $evidence += "; $Extra" }
        Add-Finding $Severity $Tag $Title $evidence $Advice
    }

    Add-EventFinding (Select-Event '^disk$' 7, 52) 1 CRITICAL disk-fail 'Windows found bad blocks or a failing disk' `
        'Back up first, then check the disk with the manufacturer tool. A USB stick can also cause this.'
    $diskErrors = @(Select-Event '^disk$' 11, 51, 153, 154) + @(Select-Event '^(stor|iaStor|nvme|amd_?sata|rcraid)' 11, 129)
    $devices = Format-Counts ($diskErrors | Where-Object { $_.Properties.Count } | ForEach-Object { "$($_.Properties[0].Value)" })
    Add-EventFinding $diskErrors 3 WARNING disk-errors 'A disk is not answering reliably' `
        'Back up. Check cable and SSD firmware, or the USB disk if the number belongs to one. Causes long freezes.' $devices
    Add-EventFinding (Select-Event '^(Ntfs|Microsoft-Windows-Ntfs)$' 55) 1 CRITICAL disk-fail 'The file system is damaged' `
        'Back up, then run as Administrator: chkdsk C: /scan (use the affected drive letter)'

    $hardware = @(Select-Event 'WHEA-Logger')
    Add-EventFinding ($hardware | Where-Object Level -le 2) 1 CRITICAL hardware 'The CPU, RAM, or motherboard reported hardware errors' `
        'Undo overclock/XMP, update the BIOS, test RAM (mdsched.exe), check cooling and power supply.'
    Add-EventFinding ($hardware | Where-Object Level -eq 3) 10 WARNING whea-corrected 'Many corrected hardware errors' `
        'Often a PCIe device (SSD, Wi-Fi, GPU). Update BIOS and chipset drivers, reseat the card.'
    Add-EventFinding (Select-Event 'MemoryDiagnostics-Results') 1 CRITICAL hardware 'The Windows memory test reported a problem' 'Test the RAM modules one at a time and replace the bad one.'

    $blueScreens = @(Select-Event 'WER-SystemErrorReporting|^BugCheck$' 1001)
    $codes = Format-Counts ($blueScreens | Where-Object { $_.Properties.Count } | ForEach-Object { "$($_.Properties[0].Value)".Split(' ')[0] })
    Add-EventFinding $blueScreens 1 CRITICAL bluescreen 'Windows crashed with a blue screen' `
        'Search the code on learn.microsoft.com. Update drivers and BIOS; if codes vary, test the RAM.' "codes: $codes"
    # Event 41 follows every abrupt stop; code 0 means Windows itself did not crash
    $powerLoss = Select-Event 'Kernel-Power' 41 | Where-Object { $_.Properties.Count -and "$($_.Properties[0].Value)" -eq '0' }
    Add-EventFinding $powerLoss 1 WARNING unclean 'The computer stopped without shutting down properly' `
        'If nobody cut the power or held the button: 1) check the power cable, outlet and charger; 2) clean the fans and watch temperatures under load; 3) test the RAM with mdsched.exe.'

    Add-EventFinding (Select-Event 'Kernel-Processor-Power' 37) 5 WARNING heat 'The firmware is limiting the CPU speed' `
        'Usually heat or a weak charger: clean the fans, use the original charger, update the BIOS.'
    Add-EventFinding (Select-Event 'Resource-Exhaustion-Detector' 2004) 1 CRITICAL memory 'Windows ran out of memory' 'Close heavy programs, let Windows manage the page file, or add RAM.'
    Add-EventFinding (@(Select-Event '^Display$' 4101) + @(Select-Event '^nvlddmkm$' 13, 14, 153)) 1 WARNING gpu 'The graphics driver crashed or stopped answering' `
        'Reinstall the graphics driver from the manufacturer; check GPU temperature.'

    $serviceCrashes = @(Select-Event '^Service Control Manager$' 7031, 7034)
    Add-EventFinding $serviceCrashes 3 WARNING service 'Windows services are crashing' 'Update or reinstall the program that owns the service.' `
        (Format-Counts ($serviceCrashes | ForEach-Object { "$($_.Properties[0].Value)" }))
    $serviceTimeouts = @(Select-Event '^Service Control Manager$' 7000, 7001, 7009, 7011)
    Add-EventFinding $serviceTimeouts 5 INFO service-start 'Some services fail or take too long to start' 'Harmless if nothing is missing. Otherwise reinstall or remove the related program.' `
        (Format-Counts ($serviceTimeouts | ForEach-Object { "$($_.Properties[$(if ($_.Id -in 7009, 7011) { 1 } else { 0 })].Value)" }))
    Add-EventFinding (Select-Event 'WindowsUpdateClient' 20) 3 WARNING updates 'Windows updates keep failing' `
        'Free disk space, restart, then run as Administrator: DISM /Online /Cleanup-Image /RestoreHealth and sfc /scannow'
}
Invoke-Check 'Application crashes' {
    $crashes = @(Get-Events @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $since })
    $hangs = @(Get-Events @{ LogName = 'Application'; ProviderName = 'Application Hang'; Id = 1002; StartTime = $since })
    Detail "$($crashes.Count) program crashes, $($hangs.Count) programs stopped responding"
    if ($crashes.Count -ge 3) {
        Add-Finding WARNING app-crash 'Programs are crashing' (Format-Counts ($crashes | ForEach-Object { "$($_.Properties[0].Value)" })) `
            'One program: update or reinstall it. Many different programs: suspect bad RAM or damaged system files (sfc /scannow).'
    }
    if ($hangs.Count -ge 3) {
        Add-Finding WARNING app-hang 'Programs stop responding' (Format-Counts ($hangs | ForEach-Object { "$($_.Properties[0].Value)" })) `
            'Often a slow disk or low memory; see the other findings. Otherwise update the program.'
    }
}

Say ''; Say '== Startup and services ==' 'Cyan'
Invoke-Check 'Startup programs' {
    # Task Manager stores disabled items here: an odd first byte means disabled
    $disabled = foreach ($hive in 'HKCU:', 'HKLM:') {
        foreach ($kind in 'Run', 'Run32', 'StartupFolder') {
            $key = Get-Item "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\$kind" -ErrorAction SilentlyContinue
            if ($key) { $key.GetValueNames() | Where-Object { $key.GetValue($_) -is [byte[]] -and $key.GetValue($_)[0] % 2 -eq 1 } | ForEach-Object { $_ -replace '\.lnk$' } }
        }
    }
    $programs = @(Get-Cim Win32_StartupCommand | Where-Object { ($_.Name -replace '\.lnk$') -notin $disabled -and $_.User -notmatch 'NT AUTHORITY|\.DEFAULT' } |
        Select-Object -ExpandProperty Name -Unique)
    Detail "$($programs.Count) programs start with Windows: $($programs -join ', ')"
    if ($programs.Count -ge 10) {
        Add-Finding WARNING startup 'Too many programs start with Windows' "$($programs.Count): $($programs -join ', ')" `
            'Disable what is not needed in Task Manager > Startup apps. Keep the antivirus.'
    }
}
if ($isAdmin) {
    Invoke-Check 'Startup time' {
        $log = 'Microsoft-Windows-Diagnostics-Performance/Operational'
        $boot = Get-Events @{ LogName = $log; Id = 100 } | Select-Object -First 1
        if ($boot) {
            $values = @{}
            foreach ($item in ([xml]$boot.ToXml()).Event.EventData.Data) { $values[$item.Name] = $item.'#text' }
            $seconds = [int]([double]$values['BootTime'] / 1000)
            Detail "Last measured startup: $seconds s"
            if ($seconds -ge 120) {
                $slowItems = Get-Events @{ LogName = $log; Id = 101, 102, 103, 109; StartTime = $boot.TimeCreated.AddMinutes(-15) } | ForEach-Object {
                    (([xml]$_.ToXml()).Event.EventData.Data | Where-Object Name -eq 'Name').'#text' }
                Add-Finding WARNING slow-boot 'Windows takes long to start' "$seconds s until idle on $($boot.TimeCreated.ToString('yyyy-MM-dd')). Slow items: $(Format-Counts $slowItems)" `
                    'Disable unneeded startup programs. If Windows is on a hard disk, move it to an SSD.'
            }
        }
    }
} else { Skip 'Startup time: needs Administrator' }
Invoke-Check 'Devices' {
    # 22 = disabled by the user, 45 = not connected now
    $broken = @(Get-Cim Win32_PnPEntity | Where-Object { $_.ConfigManagerErrorCode -notin 0, 22, 45, $null })
    Detail "$($broken.Count) devices with problems"
    if ($broken.Count) {
        Add-Finding WARNING driver 'Some devices have driver problems' (($broken | Select-Object -First 6 | ForEach-Object { "$($_.Name) (code $($_.ConfigManagerErrorCode))" }) -join ', ') `
            'Install the driver from the computer manufacturer. See Device Manager for details.'
    }
}

Say ''; Say '== Battery, power and temperature ==' 'Cyan'
Invoke-Check 'Power mode' {
    if ((powercfg /getactivescheme) -match 'a1841308-3541-4fab-bc81-f71556f20b4a') {
        Add-Finding WARNING power-saver 'The Power saver plan is active' 'It slows the CPU on purpose' 'Choose Balanced in Control Panel > Power Options.'
    }
}
Invoke-Check 'Battery' {
    if (-not (Get-Cim Win32_Battery)) { Detail 'No battery'; return }
    $batteryFile = Join-Path $env:TEMP "pc-health-battery-$PID.xml"
    try {
        [void](powercfg /batteryreport /xml /output $batteryFile)
        foreach ($battery in ([xml](Get-Content $batteryFile -Raw)).BatteryReport.Batteries.Battery) {
            if ([double]$battery.DesignCapacity -le 0) { continue }
            $health = [int](100 * [double]$battery.FullChargeCapacity / [double]$battery.DesignCapacity)
            Detail "Battery holds $health% of its original capacity, $(if ([int]$battery.CycleCount) { $battery.CycleCount } else { 'unknown' }) cycles"
            if ($health -lt 60) { Add-Finding WARNING battery 'The battery is worn out' "$health% of its original capacity" 'Replace the battery.' }
        }
    } finally { Remove-Item $batteryFile -ErrorAction SilentlyContinue }
}
Invoke-Check 'Temperature (many computers do not share it with Windows)' {
    $zones = @(Get-Cim Win32_PerfFormattedData_Counters_ThermalZoneInformation | Where-Object { $_.Temperature -gt 283 })
    if (-not $zones.Count) { Skip 'CPU temperature: this computer does not share it with Windows (HWiNFO can read it)'; return }
    $hottest = [int]($zones | Measure-Object Temperature -Maximum).Maximum - 273
    Detail "Hottest thermal zone: $hottest C"
    if ($hottest -ge 95 -and $hottest -le 130) {
        Add-Finding WARNING heat 'The computer is very hot' "$hottest C" 'Clean fans and vents, renew thermal paste, do not use the laptop on a bed or sofa.'
    }
}

Say ''; Say '== Network ==' 'Cyan'
Invoke-Check 'Network' {
    foreach ($adapter in Get-NetAdapter -Physical | Where-Object Status -eq 'Up') {
        Detail "$($adapter.Name): $($adapter.InterfaceDescription), $($adapter.LinkSpeed)"
        $statistics = $adapter | Get-NetAdapterStatistics -ErrorAction SilentlyContinue
        $errorCount = $statistics.ReceivedPacketErrors + $statistics.OutboundPacketErrors
        $packetCount = $statistics.ReceivedUnicastPackets + $statistics.SentUnicastPackets
        if ($errorCount -ge 100 -and $errorCount * 1000 -ge $packetCount) {
            Add-Finding WARNING net-link "Network card $($adapter.Name) has many transmission errors" "$errorCount errors in $packetCount packets" 'Replace the cable or update the network driver.'
        }
    }
    # The signal is the only percentage in this output, whatever the Windows language
    $signalMatch = [regex]::Match(((netsh wlan show interfaces 2>$null) -join "`n"), '(\d+)%')
    if ($signalMatch.Success) {
        $signal = [int]$signalMatch.Groups[1].Value
        Detail "Wi-Fi signal: $signal%"
        if ($signal -lt 50) { Add-Finding WARNING wifi 'Wi-Fi signal is weak' "$signal%" 'Move closer to the router or use a cable.' }
    }
    if ($Offline) { Skip 'Internet tests: -Offline was used'; return }

    $gateway = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object NextHop -ne '0.0.0.0' | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1 -ExpandProperty NextHop
    $replies = 0
    if ($gateway) {
        $ping = New-Object Net.NetworkInformation.Ping
        foreach ($attempt in 1..10) { try { if ($ping.Send($gateway, 1000).Status -eq 'Success') { $replies++ } } catch { } }
        Detail "Gateway $gateway answered $replies of 10 pings"
        if ($replies -gt 0 -and $replies -le 8) {
            Add-Finding WARNING net-link 'Packets are being lost on the local network' "$replies of 10 pings answered by $gateway" '1) Test with a network cable next to the router; 2) if that fixes it, the problem is Wi-Fi: move closer or change channel; 3) if not, change the cable, then restart or replace the router. The internet provider is not the cause.'
        }
    }
    $client = New-Object Net.Sockets.TcpClient
    try { $ipWorks = $client.ConnectAsync('1.1.1.1', 443).Wait(4000) } catch { $ipWorks = $false } finally { $client.Close() }
    try { $dnsWorks = [Net.Dns]::GetHostAddresses('www.google.com').Count -gt 0 } catch { $dnsWorks = $false }
    $response = $null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $response = Invoke-WebRequest 'https://www.google.com/generate_204' -UseBasicParsing -TimeoutSec 10
    } catch { }
    $webWorks = $response -and $response.StatusCode -eq 204
    Detail "Internet by IP: $ipWorks, DNS: $dnsWorks, HTTPS: $([bool]$webWorks)"

    if ($webWorks) {
        $serverTime = [DateTimeOffset]::Parse("$($response.Headers['Date'])", [Globalization.CultureInfo]::InvariantCulture)
        $offset = [int][math]::Abs(([DateTimeOffset]::Now - $serverTime).TotalSeconds)
        Detail "Clock difference from the internet: $offset s"
        if ($offset -ge 120) { Add-Finding WARNING clock 'The system clock is wrong' "off by $offset seconds" 'Settings > Time > Sync now. If it returns after power-off, replace the motherboard battery.' }
    } elseif (-not $gateway -and -not $ipWorks) {
        Add-Finding CRITICAL network 'Not connected to any network' 'no default gateway' 'Check cable, Wi-Fi and airplane mode.'
    } elseif ($ipWorks -and -not $dnsWorks) {
        Add-Finding CRITICAL network 'DNS is broken: the internet works but names do not resolve' '1.1.1.1 reachable, www.google.com does not resolve' 'Change the DNS server (for example 1.1.1.1) or check VPN software.'
    } elseif (-not $ipWorks -and $replies -gt 0) {
        Add-Finding CRITICAL network 'The router answers but the internet does not' "gateway $gateway replies, 1.1.1.1 and HTTPS fail" 'Restart the router or contact the provider; on a company network, check firewall and proxy.'
    } elseif (-not $ipWorks) {
        Add-Finding CRITICAL network 'No internet and the router does not answer' "gateway $gateway, 1.1.1.1 and HTTPS all fail" 'Check cable or Wi-Fi, then restart the router.'
    } else {
        Add-Finding WARNING network 'Secure websites do not load although the connection works' 'HTTPS request to www.google.com failed' 'Check proxy, firewall, antivirus and the system clock.'
    }
}

Say ''; Say '== Security and updates ==' 'Cyan'
Invoke-Check 'Antivirus' {
    if ($facts.isWorkstation) {
        $products = @(Get-Cim AntiVirusProduct 'root\SecurityCenter2')
        # Bit 0x1000 of productState means real-time protection is on
        $active = @($products | Where-Object { $_.productState -band 0x1000 } | Select-Object -ExpandProperty displayName -Unique)
        Detail "Active antivirus: $($active -join ', ')"
        if ($active.Count -eq 0) {
            Add-Finding CRITICAL security 'No antivirus is active' "installed: $($products.displayName -join ', ')" 'Turn on real-time protection in Windows Security.'
        } elseif ($active.Count -ge 2) {
            Add-Finding WARNING two-av 'More than one antivirus is active' ($active -join ', ') 'Keep only one. Two scan every file twice and slow everything down.'
        }
    }
}
Invoke-Check 'Microsoft Defender' {
    $defender = Get-MpComputerStatus
    if ($defender.AntivirusEnabled) {
        Detail "Defender signatures: $($defender.AntivirusSignatureAge) days old"
        if ($defender.AntivirusSignatureAge -ge 7) {
            Add-Finding WARNING security 'Antivirus definitions are old' "$($defender.AntivirusSignatureAge) days" 'Windows Security > Virus protection > Check for updates.'
        }
        $threats = @(Get-MpThreat | Where-Object IsActive)
        if ($threats.Count) {
            Add-Finding CRITICAL malware 'Active malware was detected' ($threats.ThreatName -join ', ') 'Run a Microsoft Defender Offline scan and change important passwords from another device.'
        }
    }
}
Invoke-Check 'Firewall' {
    $open = @(Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object { "$($_.Enabled)" -ne 'True' })
    if ($open.Count) { Add-Finding WARNING security 'The Windows firewall is off' "profiles: $($open.Name -join ', ')" 'Turn it on in Windows Security, unless another security product replaces it.' }
}
Invoke-Check 'Last update' {
    $lastUpdate = (New-Object -ComObject Microsoft.Update.AutoUpdate).Results.LastInstallationSuccessDate
    if ($lastUpdate) {
        $age = [int]((Get-Date) - $lastUpdate).TotalDays
        Detail "Last successful update: $age days ago"
        if ($age -ge 60) { Add-Finding WARNING updates 'Windows has not been updated for a long time' "$age days" 'Run Windows Update.' }
    }
}
if ($isAdmin) {
    Invoke-Check 'Windows system files' {
        $image = Repair-WindowsImage -Online -CheckHealth
        Detail "Windows component store: $($image.ImageHealthState)"
        if ("$($image.ImageHealthState)" -ne 'Healthy') {
            Add-Finding WARNING system-files 'Windows system files are damaged' "component store: $($image.ImageHealthState)" `
                'Run as Administrator: DISM /Online /Cleanup-Image /RestoreHealth and then sfc /scannow'
        }
    }
} else { Skip 'Windows system file health: needs Administrator' }

# ---------------------------------------------------------------- conclusions

Show-Progress 'Done' 100 -Completed

$script:causeNumber = 0
function Add-Cause([string]$Title, [string]$Reason, [string]$FirstStep) {
    $script:causeNumber++
    Say "$causeNumber. $Title" 'Yellow'
    Say "   Why: $Reason"
    Say "   Start with: $FirstStep"
}

Say ''
Say '============================================================'
Say 'LIKELY PROBLEMS'
Say '============================================================'
if (Test-Tag malware) { Add-Cause 'The computer is infected.' 'Defender reports active malware, which can explain almost any other symptom.' `
        'disconnect it from the internet, then run Windows Security > Scan options > Microsoft Defender Offline scan.' }
if (Test-Tag disk-fail disk-errors) {
    Add-Cause 'A disk is probably failing, or its cable or connection is bad. BACK UP FIRST.' `
        "disk errors were found$(if (Test-Tag disk-slow app-hang slow-boot) { ', which also explains the slowness and freezes' })." `
        'copy important files to another disk today. Only then test or replace the disk.'
}
if ((Test-Tag hardware) -or ((Test-Tag bluescreen) -and (Test-Tag app-crash))) {
    Add-Cause 'Faulty hardware is likely: RAM first, then CPU, motherboard or power supply.' 'hardware errors, or crashes in both Windows and programs, were logged.' `
        'undo any overclock or XMP, then press Windows+R, run mdsched.exe and let it test the RAM.'
} elseif (Test-Tag bluescreen) { Add-Cause 'A driver is probably crashing Windows.' 'blue screens were logged without hardware errors.' `
        'install the latest graphics, Wi-Fi and chipset drivers from the computer manufacturer, and undo any recent driver change.' }
if (Test-Tag heat) {
    Add-Cause 'The computer is overheating or not getting enough power, so it slows itself down.' "heat or speed limits were found$(if (Test-Tag unclean) { ', and heat can also cause the sudden shutdowns' })." `
        'turn it off, clean the dust from fans and vents, and use the original charger. Then run this script again.'
}
if (Test-Tag slow-hdd) { Add-Cause 'Windows is on a mechanical hard disk, a very common cause of a slow computer.' 'Windows does constant small reads, where an SSD is many times faster.' `
        'back up, then clone Windows to an SSD or reinstall it there.' }
if (Test-Tag memory small-ram) {
    Add-Cause 'There is not enough free memory for what is running.' "memory is short, or less than 8 GB is installed$(if (Test-Tag slow-hdd disk-slow) { '; Windows then uses the slow disk as memory, which makes it much worse' })." `
        'close the program using the most memory, named in the findings below. If you need it open, add RAM.'
}
if (Test-Tag disk-full) { Add-Cause 'A drive is nearly full.' "see the usage below$(if (Test-Tag updates) { '; this can also be why updates fail' })." `
        'open Settings > System > Storage > Cleanup recommendations, then move large files to another disk.' }
if (Test-Tag cpu) { Add-Cause 'A program is using all of the CPU.' 'the CPU was saturated during the test; the finding below names the program.' `
        'restart that program. If it goes back to the top, update or uninstall it.' }
if ((Test-Tag disk-slow) -and -not (Test-Tag slow-hdd disk-fail disk-errors)) { Add-Cause 'The disk was overloaded during the test.' 'it was slow or busy without error messages; a program is probably using it heavily.' `
        'open Task Manager, sort by Disk, and pause or close the top program. Then run this script again.' }
if (Test-Tag startup two-av power-saver uptime weak-cpu slow-boot) {
    $reasons = @()
    $firstStep = if (Test-Tag two-av) { 'keep one antivirus: uninstall the extra program (Windows Defender takes over by itself) and restart. On a company computer, ask IT first.' }
        elseif (Test-Tag startup slow-boot) { 'open Task Manager > Startup apps, disable what is not needed, then restart.' }
        elseif (Test-Tag power-saver) { 'choose Balanced in Control Panel > Power Options.' }
        elseif (Test-Tag uptime) { 'choose Restart (not Shut down) in the Start menu.' }
        else { 'close programs and browser tabs that are not in use.' }
    if (Test-Tag startup) { $reasons += 'many startup programs' }
    if (Test-Tag two-av) { $reasons += 'two antivirus programs' }
    if (Test-Tag power-saver) { $reasons += 'Power saver plan' }
    if (Test-Tag uptime) { $reasons += 'no restart for weeks' }
    if (Test-Tag weak-cpu) { $reasons += 'limited processor' }
    if (Test-Tag slow-boot) { $reasons += 'slow startup' }
    Add-Cause 'Other things are making this computer slower.' "$($reasons -join ', ')." $firstStep
}
if ((Test-Tag unclean) -and -not (Test-Tag hardware heat bluescreen disk-fail)) { Add-Cause 'Sudden power loss or a hard freeze.' 'there were abrupt stops but no crash or hardware error in the log.' `
        'ask whether someone cut the power or held the power button. If not, try another outlet and charger or power supply.' }
if (Test-Tag network net-link wifi) { Add-Cause 'There is a network connection problem.' 'see the network findings below.' `
        'restart the router, then test with a cable instead of Wi-Fi.' }
if ($causeNumber -eq 0) { Say 'No underlying hardware or resource problem was detected.' 'Green' }

Say ''
Say "ALL FINDINGS ($($findings.Count)), most serious first"
foreach ($severity in 'CRITICAL', 'WARNING', 'INFO') {
    foreach ($finding in $findings | Where-Object Severity -eq $severity) {
        Say ''
        Say "[$severity] $($finding.Title)" $colors[$severity]
        Say "   Evidence: $($finding.Evidence)"
        Say "   Do this:  $($finding.Advice)"
    }
}
if (-not $findings.Count) { Say 'None.' }
if ($skipped.Count) {
    Say ''
    Say 'NOT CHECKED (problems here would not show up above)'
    foreach ($entry in $skipped) { Say " - $entry" }
}
Say ''
Show-NewLines
try {
    # Written once at the end: antivirus or OneDrive can lock a file that is appended to repeatedly
    Set-Content -Path $Output -Value $reportLines.Text -Encoding UTF8
    Write-Host "Report saved to $Output"
} catch { Write-Host "Could not save the report: $($_.Exception.Message)" -ForegroundColor Red }
$exitCode = 0
if ($findings | Where-Object Severity -eq 'WARNING') { $exitCode = 1 }
if ($findings | Where-Object Severity -eq 'CRITICAL') { $exitCode = 2 }
# A plain exit would wait for a hung check. Not done in an interactive window, which this would close.
if ($abandoned -and [Environment]::GetCommandLineArgs() -contains '-File') { [Environment]::Exit($exitCode) }
exit $exitCode
