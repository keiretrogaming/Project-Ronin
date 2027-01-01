<#
.SYNOPSIS
    Project Ronin Core Engine v8.1.0 - Background worker, registry helpers, job dispatcher.

.DESCRIPTION
    Module loaded by Ronin.ps1. Contains:
    - Registry read/write helpers with snapshot-based rollback
    - Scheduled task and service helpers (with schtasks.exe fallback)
    - Background runspace worker for async tweak application
    - System audit / sensor / app detection routines

.NOTES
    Project: https://github.com/keiretrogaming/Project-Ronin
    License: MIT
#>

# --- PROJECT RONIN: CORE ENGINE v8.1.0 "SHOGUN EDITION" ---

Add-Type -AssemblyName PresentationFramework, System.Windows.Forms, System.Drawing, WindowsBase

$Global:SnapshotFile = "$env:ProgramData\Ronin\Ronin_Snapshots.json"
$Global:SnapshotCache = @{}

$Global:RoninLogFile = "$env:ProgramData\Ronin\Ronin.log"
$Global:RoninDiagFile = "$env:ProgramData\Ronin\Ronin_Diagnostic.log"
$Global:RoninAuditFile = "$env:ProgramData\Ronin\Ronin_StateReport.txt"
# Diagnostic mode captures verbose internals (thread tags, durations, full exceptions, stack traces).
# Always on by default in 7.3.1 so users can produce a complete log for bug reports.
$Global:RoninDiagMode = $true

function Log ($Msg) { 
    # User-facing log: shows in the console panel + persists to Ronin.log
    # Full date in every line: Ronin.log persists across days, and dateless timestamps made a
    # 4-day-old crash bundle look current during triage. Costs a little width, removes ambiguity.
    $Time = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $FinalMsg = "[$Time] $Msg"
    # Persist to log file so user can review failures after the fact
    try {
        $logDir = Split-Path $Global:RoninLogFile -Parent
        if (!(Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
        Add-Content -Path $Global:RoninLogFile -Value $FinalMsg -ErrorAction SilentlyContinue
    } catch {}
    # Mirror to the diagnostic log too (so the diag file is a complete superset).
    # Guarded: Log may be called during early startup before Write-Diag is defined.
    if (Get-Command Write-Diag -ErrorAction SilentlyContinue) { Write-Diag $Msg "USER" }
    # On-screen console: drop the line in the UI's mailbox; the UI's own timer appends it
    # (Invoke-EngineMailbox, src/Ronin.ps1). 8.0: this used to BeginInvoke an engine-made closure,
    # and those were silently LOST while the engine was busy - the console stayed on "PLEASE
    # WAIT..." after every audit because "System Audit Complete." never arrived. Safe from any thread.
    try { if ($SyncHash -and $SyncHash.LogQueue) { $SyncHash.LogQueue.Enqueue($FinalMsg) } } catch {}
}

function Write-Diag ($Msg, $Level = "INFO") {
    # Verbose diagnostic logger. Captures thread id, level, millisecond timestamp.
    # Writes to Ronin_Diagnostic.log only (never touches the UI, so it's thread-safe and fast).
    if (-not $Global:RoninDiagMode) { return }
    try {
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
        $threadId = [System.Threading.Thread]::CurrentThread.ManagedThreadId
        # Identify the thread role where possible
        $role = "?"
        try {
            if ($SyncHash -and $SyncHash.MainThreadId -and $threadId -eq $SyncHash.MainThreadId) { $role = "UI" }
            elseif ($SyncHash -and $SyncHash.EngineThreadId -and $threadId -eq $SyncHash.EngineThreadId) { $role = "ENGINE" }
            elseif ($SyncHash -and $SyncHash.WatcherThreadId -and $threadId -eq $SyncHash.WatcherThreadId) { $role = "WATCHER" }
        } catch {}
        $line = "[$ts][T$threadId/$role][$Level] $Msg"
        $logDir = Split-Path $Global:RoninDiagFile -Parent
        if (!(Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
        Add-Content -Path $Global:RoninDiagFile -Value $line -ErrorAction SilentlyContinue
    } catch {}
}

function Write-DiagException ($Context, $ErrorRecord) {
    # Detailed exception logger - captures message, type, line number, and call stack.
    if (-not $Global:RoninDiagMode) { return }
    try {
        $exMsg  = $ErrorRecord.Exception.Message
        $exType = $ErrorRecord.Exception.GetType().FullName
        $line   = $ErrorRecord.InvocationInfo.ScriptLineNumber
        $cmd    = $ErrorRecord.InvocationInfo.Line
        if ($cmd) { $cmd = $cmd.Trim() }
        Write-Diag "EXCEPTION in [$Context]: $exMsg" "ERROR"
        Write-Diag "  Type: $exType | Line: $line" "ERROR"
        if ($cmd) { Write-Diag "  Statement: $cmd" "ERROR" }
        if ($ErrorRecord.ScriptStackTrace) {
            foreach ($stackLine in ($ErrorRecord.ScriptStackTrace -split "`n")) {
                if ($stackLine.Trim()) { Write-Diag "  Stack: $($stackLine.Trim())" "ERROR" }
            }
        }
    } catch {}
}

function Start-DiagSession {
    # Writes a session header to the diagnostic log with full environment info.
    if (-not $Global:RoninDiagMode) { return }
    try {
        $logDir = Split-Path $Global:RoninDiagFile -Parent
        if (!(Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
        $sep = "=" * 78
        Add-Content -Path $Global:RoninDiagFile -Value "" -ErrorAction SilentlyContinue
        Add-Content -Path $Global:RoninDiagFile -Value $sep -ErrorAction SilentlyContinue
        Add-Content -Path $Global:RoninDiagFile -Value "  PROJECT RONIN DIAGNOSTIC SESSION" -ErrorAction SilentlyContinue
        Add-Content -Path $Global:RoninDiagFile -Value "  Started: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ErrorAction SilentlyContinue
        Add-Content -Path $Global:RoninDiagFile -Value $sep -ErrorAction SilentlyContinue

        # Environment block - everything needed to reproduce/diagnose
        $os = $null; $cs = $null; $cpu = $null
        try { $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue } catch {}
        try { $cs  = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue } catch {}
        try { $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
        $gpu = $null
        try { $gpu = (Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Select-Object -First 1).Name } catch {}

        Write-Diag "Ronin Version    : 8.1.0" "ENV"
        Write-Diag "OS               : $($os.Caption) (Build $($os.BuildNumber))" "ENV"
        Write-Diag "OS Version       : $($os.Version)" "ENV"
        Write-Diag "PowerShell       : $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))" "ENV"
        Write-Diag "Machine Model    : $($cs.Manufacturer) $($cs.Model)" "ENV"
        Write-Diag "CPU              : $($cpu.Name)" "ENV"
        Write-Diag "GPU              : $gpu" "ENV"
        Write-Diag "RAM (GB)         : $([Math]::Round($cs.TotalPhysicalMemory / 1GB, 1))" "ENV"
        $isAdmin = $false
        try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch {}
        Write-Diag "Administrator    : $isAdmin" "ENV"
        Write-Diag "Culture          : $((Get-Culture).Name)" "ENV"
        Add-Content -Path $Global:RoninDiagFile -Value $sep -ErrorAction SilentlyContinue
    } catch {}
}

# --- DEFENSIVE ENGINEER FIX: PS 5.1 Compatible JSON Parsing ---
if (Test-Path $Global:SnapshotFile) {
    try { 
        $jsonContent = Get-Content $Global:SnapshotFile -Raw
        if (-not [string]::IsNullOrWhiteSpace($jsonContent)) {
            $jsonObj = $jsonContent | ConvertFrom-Json
            if ($jsonObj) {
                $jsonObj.psobject.properties | ForEach-Object {
                    $Global:SnapshotCache[$_.Name] = $_.Value
                }
            }
        }
    } catch { 
        Log "Snapshot Warning: Failed to parse previous backups. Initiating fresh cache." 
    }
}

function Backup-Value ($Path, $Name) {
    try {
        $ID = "$Path\$Name".ToLower()
        if ($Global:SnapshotCache.ContainsKey($ID)) { return }
        if (Test-Path $Path) {
            $current = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
            if ($current -and $current.$Name -ne $null) {
                $Global:SnapshotCache[$ID] = $current.$Name
                # NOTE: Disk write is batched after job completion, not per-call
            }
        }
    } catch { Log "Snapshot Error: $($_.Exception.Message)" }
}

# --- ORIGINAL-STATE MARKERS (HKLM:\SOFTWARE\Ronin\Originals) ---
# For values that are MACHINE-SPECIFIC (a service's original startup type, an OEM auto-start
# command line), Revert has to restore what THIS machine had - "set it to Automatic" is a
# change, not a revert, on a box that shipped it Manual.
# $Global:SnapshotCache cannot be used for this: Set-Reg/Remove-Reg call Backup-Value, which
# re-poisons the cache with the APPLIED value, so the second apply/revert cycle restores the
# wrong thing (this is the bug that made the old FSE tweak un-revertable).
# These write the marker with raw cmdlets, deliberately NOT Set-Reg, so recording an original
# can never feed back into the snapshot cache.
# $Was = the text the caller read before (blank = none): then an existing record is replaced, but only if it still says
# that. Read the record back to learn whether it worked.
function Save-OriginalState ($Id, $Value, $Was) {
    try {
        $p = "HKLM:\SOFTWARE\Ronin\Originals"
        if (!(Test-Path $p)) { New-Item -Path $p -Force -ErrorAction Stop | Out-Null }
        # Record only the FIRST time. A second Apply without an intervening Revert must not
        # overwrite the true original with the already-applied value.
        $cur = Get-ItemProperty -Path $p -Name $Id -ErrorAction SilentlyContinue
        if ($PSBoundParameters.ContainsKey('Was')) {
            $now = "$($cur.$Id)"
            if ("$now$Was".Trim() -and $now -cne "$Was") { Log "  - Could not update the original state for ${Id}: the record was changed in the meantime."; return }
        }
        elseif ($cur -and $null -ne $cur.$Id) { return }
        New-ItemProperty -Path $p -Name $Id -Value "$Value" -PropertyType String -Force -ErrorAction Stop | Out-Null
    } catch { Log "  - Could not record original state for ${Id}: $($_.Exception.Message)" }
}

# -Names lists the records that belong to a tweak instead: "<Key>", "<Key>.<part>", and per power plan "<Id>@<plan>".
function Get-OriginalState ($Id, [switch]$Names) {
    $p = "HKLM:\SOFTWARE\Ronin\Originals"
    if ($Names) {
        $k = Get-Item -Path $p -ErrorAction SilentlyContinue
        if ($k) { foreach ($n in $k.GetValueNames()) { if ($n -eq $Id -or $n -like "$Id.*" -or $n -like "$Id@*") { $n } } }
        return
    }
    try {
        $v = (Get-ItemProperty -Path $p -Name $Id -ErrorAction SilentlyContinue).$Id
        if (-not [string]::IsNullOrWhiteSpace("$v")) { return "$v" }
    } catch {}
    return $null
}

function Clear-OriginalState ($Id) {
    # Cleared after a successful restore so the next Apply captures a fresh original.
    # Remembered first: if the undo turns out to have failed, the batch loop puts the record back.
    if ($Global:RoninUndo.Look) { return }
    $was = Get-OriginalState $Id
    if ($null -ne $was) { $Global:RoninCleared += @([PSCustomObject]@{ Id = $Id; Value = $was }) }
    try { Remove-ItemProperty -Path "HKLM:\SOFTWARE\Ronin\Originals" -Name $Id -ErrorAction SilentlyContinue } catch {}
}

# --- APPLIED LEDGER (HKLM:\SOFTWARE\Ronin\Applied) ---
# Records which tweaks RONIN actually changed on this PC. "Reset All" undoes exactly this set.
# Without it, Reset All ran every Revert in the database: on a PC where the user had enabled WSL or
# Hyper-V themselves, "reset to default" DISABLED them (and re-enabled Recall, turned hibernation
# on, switched off dark mode...). Check can't tell "Ronin did this" from "you did this"; this can.
# Raw cmdlets, not Set-Reg, so the ledger never feeds the snapshot cache.
# Data = "yyyy-MM-dd HH:mm", or "yyyy-MM-dd HH:mm|unfinished" when an undo or an Apply got only part of the way. Written
# here and read in Get-AppliedLedger, nowhere else. -Unfinished and -KeepDate keep the date the tweak was applied.
function Add-AppliedMark ($Key, [switch]$Unfinished, [switch]$KeepDate) {
    try {
        $p = "HKLM:\SOFTWARE\Ronin\Applied"
        if (!(Test-Path $p)) { New-Item -Path $p -Force -ErrorAction Stop | Out-Null }
        $data = Get-Date -Format 'yyyy-MM-dd HH:mm'
        if ($Unfinished -or $KeepDate) { foreach ($r in (Get-AppliedLedger)) { if ($r.Key -eq $Key -and $r.When) { $data = $r.When } } }
        if ($Unfinished) { $data += '|unfinished' }
        New-ItemProperty -Path $p -Name $Key -Value $data -PropertyType String -Force -ErrorAction Stop | Out-Null
        # The UI polls this to know the "Changes made by Ronin" list is stale (it never gets called into).
        if ($SyncHash) { $SyncHash.LedgerVersion = [int]$SyncHash.LedgerVersion + 1 }
    } catch { Write-Diag "Applied-ledger write failed for ${Key}: $($_.Exception.Message)" "ERROR" }
}

function Remove-AppliedMark ($Key) {
    try { Remove-ItemProperty -Path "HKLM:\SOFTWARE\Ronin\Applied" -Name $Key -ErrorAction SilentlyContinue } catch {}
    if ($SyncHash) { $SyncHash.LedgerVersion = [int]$SyncHash.LedgerVersion + 1 }
}

# Tweaks Ronin applied (ledger) whose Check now says they're off: something - usually a Windows
# update - undid them. Pure function (unit-tested). Combo tweaks are skipped: the ledger records
# THAT they were applied, not which value, so "different value now" can't be told from "undone".
#   8.0: tweaks flagged Expires=$true (an update pause) are skipped - a pause running out is the
#   tweak doing what it said, not Windows undoing it. On a non-English display language, tweaks
#   flagged LocaleText=$true (the two Checks that still read English command output) are skipped
#   instead of switching the whole alert off, as 7.6 did.
function Get-UndoneTweaks ($Applied, $Status, [bool]$NonEnglish = $false) {
    $out = @()
    if (-not $Status) { return ,$out }
    foreach ($k in @($Applied)) {
        if (-not $k -or -not $RoninDB.ContainsKey($k) -or -not $Status.ContainsKey($k)) { continue }
        if ($RoninDB[$k].Expires) { continue }
        if ($NonEnglish -and $RoninDB[$k].LocaleText) { continue }
        $v = $Status[$k]
        if ($v -is [int]) { continue }
        if ("$v" -eq "False") { $out += $k }
    }
    return ,$out
}

# 8.0: ledger keys of Expires tweaks whose Check is now off - their time ran out. Pure (unit-tested).
function Get-ExpiredTweaks ($Applied, $Status) {
    $out = @()
    if (-not $Status) { return ,$out }
    foreach ($k in @($Applied)) {
        if (-not $k -or -not $RoninDB.ContainsKey($k) -or -not $RoninDB[$k].Expires -or -not $Status.ContainsKey($k)) { continue }
        if ("$($Status[$k])" -eq "False") { $out += $k }
    }
    return ,$out
}

# 7.6: after the STARTUP audit only, find tweaks Ronin applied that are now off and show the banner.
# Runs on the engine; the UI acts on $SyncHash.UndoneTweaks when a banner button is clicked.
function Invoke-ResetCheck {
    try {
        $SyncHash.UndoneTweaks = @()
        $marks = Get-AppliedMarks -Finished      # an unfinished one reads off because of Ronin, not Windows, and is never forgotten
        # 8.0: a finished update pause leaves the ledger quietly, with one log line.
        $expired = Get-ExpiredTweaks $marks $SyncHash.StatusCache
        foreach ($k in $expired) {
            Remove-AppliedMark $k
            $what = if ($k -eq 'Dcl_WU_Off') { "'Turn Updates Off'" } else { "update pause" }
            Log "Your Windows Update $what has ended (or was resumed in Settings), so it's no longer listed as a Ronin change."
        }
        if (-not ($SyncHash.Settings -and $SyncHash.Settings.ResetAlert)) { return }
        $ui = (Get-UICulture).Name
        $nonEnglish = [bool]($ui -and $ui -notlike 'en-*')
        if ($nonEnglish) { Write-Diag "Reset alert: non-English display language ($ui) - skipping the LocaleText checks" "ENGINE" }
        $undone = Get-UndoneTweaks $marks $SyncHash.StatusCache $nonEnglish
        if ($undone.Count -eq 0) { return }
        # 8.0: first launch after a Ronin update - these read "off" because the new version checks them
        # correctly (or works differently), not because Windows undid them. Say that, once, in the console;
        # no banner. Their ledger marks go, so the same message never comes back - unless something of Ronin's is
        # still in place: then the mark stays as unfinished, so it can still be undone.
        if ($SyncHash.RoninChangedFrom) {
            $left = @()
            foreach ($k in $undone) {
                $many = $RoninDB[$k].Parts -or $RoninDB[$k].Spec
                $rest = if ($many -or "$($RoninDB[$k].Revert)" -match 'Restore-(Reg|Power)Original') { Test-RoninLeft $k }
                if ($many -and $rest -ne 'No') { Add-AppliedMark $k -Unfinished; $left += $k; continue }
                Remove-AppliedMark $k
                if ($rest -eq 'No') { foreach ($id in @(Get-OriginalState $k -Names)) { Clear-OriginalState $id } }
            }
            Log "Ronin was updated (from $($SyncHash.RoninChangedFrom)) and now checks some tweaks more accurately. These aren't on in their corrected form on this PC: $($undone -join ', '). Tick them and Apply to switch them on."
            if ($left.Count) { Log "Some settings of these may still be changed, so they stay on Ronin's list as unfinished until you undo or re-apply them: $($left -join ', ')." }
            return
        }
        $SyncHash.UndoneTweaks = $undone
        # "undid one of your tweaks" / "undid 3 of your tweaks" (it used to say "undid 1 of your tweak").
        $n = $undone.Count; $what = if ($n -eq 1) { "one of your tweaks" } else { "$n of your tweaks" }
        $msg = if ($SyncHash.BuildChangedTo) { "Windows updated to build $($SyncHash.BuildChangedTo) and undid $what." }
               else { "A Windows update or another app undid $what." }
        Log "Reset alert: $msg ($($undone -join ', '))"
        # 8.0: via the UI's mailbox (an engine-made BeginInvoke closure could be lost while the engine was busy).
        $SyncHash.ResetBannerMsg = $msg
        if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('RESET_BANNER') }
    } catch { Write-DiagException "Reset check" $_ }
}

# Ledger entries with their timestamps, for the "Changes made by Ronin" list. The one place that reads the mark's text.
function Get-AppliedLedger {
    $rows = @()
    try {
        $k = Get-Item -Path "HKLM:\SOFTWARE\Ronin\Applied" -ErrorAction Stop
        foreach ($n in $k.GetValueNames()) { if ($n) { $d = "$($k.GetValue($n))".Split('|'); $rows += [PSCustomObject]@{ Key = $n; When = $d[0]; Unfinished = ($d[-1] -eq 'unfinished') } } }
    } catch {}
    return ,$rows
}

# An undo was asked for, but the Check reads "off". That can mean never applied, already undone, half undone, or changed
# since by the user or Windows. Pure (unit-tested): $Ledger = Get-AppliedLedger, $SomeLeft = something of Ronin's is (or may
# be) still in place, $OtherPause = another update pause is active right now. Returns Skip (nothing on record), Wait (leave
# it, keep the mark), Forget (drop the mark, write nothing) or Run (do the undo).
function Get-UndoStep ($Key, $Ledger, [bool]$SomeLeft, [bool]$OtherPause) {
    $e = $RoninDB[$Key]; $mine = $null
    foreach ($r in @($Ledger)) { if ($r -and $r.Key -eq $Key) { $mine = $r } }
    if (-not $mine) { return 'Skip' }
    # Two update pauses write the same values: undoing the covered one would switch the active one off. Only an undo that
    # already failed is tried again, and only while no other pause is active or lies on top of it.
    if ($e.Expires -and (-not $mine.Unfinished -or $OtherPause)) { return 'Wait' }
    if ($e.OffIsDone -or -not $SomeLeft) { return 'Forget' }
    if ($mine.Unfinished -or $e.Spec -or $e.Parts) { return 'Run' }
    return 'Forget'      # its one value was changed since: a later choice, not Ronin's to overwrite
}

# --- LATER CHOICES WIN ---
# An undo may only touch values that still are what Ronin wrote. What that is, is read from the tweak's own Spec or Apply
# code, so it needs no extra record and works for tweaks applied by an older Ronin. While an undo runs, $Global:RoninUndo
# holds (Start-RoninLoop sets it and always clears it; Test-RoninLeft does the same for its look around):
#   Wrote   what Apply writes (Get-RoninWrites)      WasOn      the Check read "on" before the undo
#   Kept    names left alone, for one log line       OtherPlan  only undoable from the power plan used back then
#   NotOurs other power plans have a record, the one in use now has none
#   Unsure  an old power record that can't be matched to the plan in use: nothing written, record and mark stay
#   Look    change nothing, only set Left when something of Ronin's is still in place
# One row per write: Path ($null = only known while it runs), Name, Value ($null = it removes the value), Known ($false =
# the value is only known while it runs). Writes = the same list by hand, for an Apply that uses another program (fsutil).
function Get-RoninWrites ($Key) {
    $e = $RoninDB[$Key]; $out = @()
    foreach ($s in @(@($e.Spec) + @($e.Writes))) { if ($s) { $out += @{ Path = $s.P; Name = $s.N; Value = $s.V; Known = $true } } }
    if (-not $e.Apply) { return ,$out }
    foreach ($c in $e.Apply.Ast.FindAll({ param($x) $x -is [Management.Automation.Language.CommandAst] }, $true)) {
        $a = @($c.CommandElements); $cmd = "$($c.GetCommandName())"
        if ($a.Count -lt 3) { continue }
        if ($cmd -eq 'Set-Service-Registry' -and $a[2].Value -eq 'Disabled') { $out += @{ Path = $null; Name = 'Start'; Value = 4; Known = $true } }
        if ($cmd -ne 'Set-Reg' -and $cmd -ne 'Remove-Reg') { continue }
        $w = @{ Path = $null; Name = $a[2].Value; Value = $null; Known = $true }
        if ($a[1] -is [Management.Automation.Language.StringConstantExpressionAst]) { $w.Path = $a[1].Value }
        if ($cmd -eq 'Set-Reg') { $w.Known = $a[3] -is [Management.Automation.Language.ConstantExpressionAst]; $w.Value = $a[3].Value }
        $out += $w
    }
    return ,$out
}

# During an undo: should this value stay as it is? $Want = what the undo is about to write ($null = remove it).
function Test-LeaveAlone ($Path, $Name, $Want) {
    $u = $Global:RoninUndo; if (-not $u) { return $false }
    $match = { param($v) if ($null -ne $v) { Test-Reg-Read $Path $Name $v } else { $null -eq (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue) } }
    $listed = $false; $ours = $false
    foreach ($w in $u.Wrote) {
        if ($w.Name -ne $Name -or ($w.Path -and $w.Path -ne $Path)) { continue }
        $listed = $true
        if (-not $w.Known -or (& $match $w.Value)) { $ours = $true; break }
    }
    if ($listed -and -not $ours) {
        if (-not $u.Look -and -not (& $match $Want)) { $u.Kept += $Name }      # already back = nothing to mention
        return $true
    }
    if (-not $u.Look) { return $false }
    if ($listed -and -not (& $match $Want)) { $u.Left = $true }
    return $true
}

# Is something of Ronin's still in place for this tweak? 'Yes', 'No', 'Unsure' (see below) or 'Unknown'. Walks through the tweak's own undo with
# Look on, so nothing is written - but only if every command in it is one that knows about Look or only reads.
function Test-RoninLeft ($Key) {
    $rev = $RoninDB[$Key].Revert; if (-not $rev) { return 'Unknown' }
    $safe = '^(Set-Reg|Remove-Reg|Restore-RegOriginal|Restore-PowerOriginal|Restore-ServiceStart|Set-PCIe-Mode|Invoke-SpecRevert|Set-Service-Registry|Enable-Task|Clear-OriginalState|Get-.+|Test-.+|ForEach-Object|Out-Null)$'
    foreach ($c in $rev.Ast.FindAll({ param($x) $x -is [Management.Automation.Language.CommandAst] -or $x -is [Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
        if ($c -is [Management.Automation.Language.CommandAst]) { if ("$($c.GetCommandName())" -notmatch $safe) { return 'Unknown' } }
        elseif ("$($c.Member)" -notmatch '^(Remove|Substring)$') { return 'Unknown' }
    }
    try {
        $u = @{ Look = $true; Left = $false; WasOn = $false; Kept = @(); Wrote = (Get-RoninWrites $Key) }
        $Global:RoninUndo = $u
        & { $ErrorActionPreference = 'Continue'; & $rev } | Out-Null
        if ($u.Unsure) { return 'Unsure' } elseif ($u.Left) { return 'Yes' } else { return 'No' }
    } catch { Write-DiagException "What is left of [$Key]" $_; return 'Unknown' }
    finally { $Global:RoninUndo = $null }
}

# --- 8.0: DNS (Advanced > DNS Command Center) ---
# 7.x set only IPv4 servers. On dual-stack networks (most home ISPs now) Windows kept asking the ISP's
# IPv6 DNS, so "Cloudflare / Google / Quad9" was only half applied. And AUTO reset every adapter to
# DHCP, wiping DNS servers the user had typed in themselves. Now each provider sets IPv4 AND IPv6, and
# each adapter's own static servers are recorded per family (empty = automatic) before Ronin first changes that adapter,
# and its row stays until they are really back, so AUTO puts back exactly that. Record: "{guid}|v4 servers|v6 servers;..." in the Originals key.
function ConvertTo-DnsRecord ($Rows) {      # pure, unit-tested
    $parts = @(); foreach ($r in @($Rows)) { if ($r -and $r.Guid) { $parts += "$($r.Guid)|$("$($r.V4)" -replace '[|;]', '')|$("$($r.V6)" -replace '[|;]', '')" } }
    return ($parts -join ';')
}

function ConvertFrom-DnsRecord ($Text) {    # pure, unit-tested
    $out = @()
    foreach ($part in "$Text".Split(';')) {
        $f = $part.Split('|')
        if ($f.Count -ne 3 -or $f[0] -notmatch '^\{[0-9A-Fa-f-]{36}\}$') { continue }
        $out += [PSCustomObject]@{ Guid = $f[0]; V4 = $f[1]; V6 = $f[2] }
    }
    return ,$out
}

# An adapter's own servers right now. Ours = both families are exactly what Ronin 8.0/8.1 wrote for one provider.
# That list is frozen: it describes what those versions wrote, so never change it along with the DNS buttons.
function Get-AdapterDns ($Guid) {
    $v4 = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$Guid" -Name NameServer -ErrorAction SilentlyContinue).NameServer
    $v6 = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces\$Guid" -Name NameServer -ErrorAction SilentlyContinue).NameServer
    $wrote = @('1.1.1.1 1.0.0.1|2606:4700:4700::1111 2606:4700:4700::1001',
               '8.8.8.8 8.8.4.4|2001:4860:4860::8888 2001:4860:4860::8844',
               '9.9.9.9 149.112.112.112|2620:fe::fe 2620:fe::9')
    $has = (("$v4".Trim() -split '[,\s]+') -join ' ') + '|' + (("$v6".Trim() -split '[,\s]+') -join ' ')
    return [PSCustomObject]@{ Guid = "$Guid"; V4 = "$v4"; V6 = "$v6"; Ours = ($wrote -contains $has) }
}

# Adds a row for every active adapter that has none. Existing rows are never touched: they are the TRUE originals.
function Save-DnsOriginals {
    $old = Get-OriginalState "DNS.Adapters"
    $known = @{}; foreach ($r in (ConvertFrom-DnsRecord $old)) { $known[$r.Guid.ToUpper()] = $true }
    $rows = @()
    foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
        $g = "$($a.InterfaceGuid)"
        if ($a.Status -ne 'Up' -or -not $g -or $known[$g.ToUpper()]) { continue }
        $row = Get-AdapterDns $g
        # 8.0/8.1 changed adapters that joined later without writing them down: Ronin's servers are not the user's own.
        if ($old -and $row.Ours) {
            Log "  - $($a.Name): already has DNS servers an earlier Ronin set ($($row.V4), $($row.V6)) with no note of what was there before. Noted as automatic."
            $row.V4 = ''; $row.V6 = ''
        }
        $rows += $row; $known[$g.ToUpper()] = $true
    }
    if (-not $rows.Count) { return }
    $new = ConvertTo-DnsRecord $rows; if ($old) { $new = "$old;$new" }
    Save-OriginalState "DNS.Adapters" $new $old
}

function Set-RoninDns ($Label, [string[]]$Servers) {
    Save-DnsOriginals
    $known = @{}; foreach ($r in (ConvertFrom-DnsRecord (Get-OriginalState "DNS.Adapters"))) { $known[$r.Guid.ToUpper()] = $true }
    $n = 0
    foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
        if ($a.Status -ne 'Up') { continue }
        if (-not $known["$($a.InterfaceGuid)".ToUpper()]) { Log "  - $($a.Name): left alone, because its current DNS couldn't be written down first."; continue }
        try { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $Servers -ErrorAction Stop; $n++ }
        catch { Log "  - $($a.Name): couldn't set DNS ($($_.Exception.Message))" }
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
    Log "DNS: $Label on $n adapter(s), IPv4 and IPv6. Cache flushed. AUTO puts your previous DNS back."
}

function Restore-RoninDns {
    $was = Get-OriginalState "DNS.Adapters"
    $byGuid = @{}; $done = @{}; $failed = 0
    $rec = ConvertFrom-DnsRecord $was
    foreach ($r in $rec) { $byGuid[$r.Guid.ToUpper()] = $r }
    if ($rec.Count -eq 0) { Log "DNS: there is no earlier DNS on record, so every network that is on goes back to automatic." }
    foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
        if ($a.Status -ne 'Up') { continue }
        $g = "$($a.InterfaceGuid)".ToUpper(); $r = $byGuid[$g]
        if ($rec.Count -and -not $r) {
            if (-not (Get-AdapterDns $g).Ours) { Log "  - $($a.Name): left as it is, Ronin has no note of changing it."; continue }
            $r = [PSCustomObject]@{ Guid = $g; V4 = ''; V6 = '' }; $rec += $r      # set by an earlier Ronin: automatic, and kept if that fails
        }
        $own = @()
        if ($r) {
            foreach ($s in ("$($r.V4) $($r.V6)" -split '[,\s]+')) {
                $ip = $null; if (-not $s) { continue }
                if ([Net.IPAddress]::TryParse($s, [ref]$ip)) { $own += $s } else { Log "  - $($a.Name): '$s' on record is not a DNS address, skipped." }
            }
        }
        try {
            # Reset BOTH families to automatic first, then put back any servers typed in by hand -
            # setting only the static family would leave Ronin's servers on the other one.
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop
            if ($own.Count) { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $own -ErrorAction Stop; Log "  - $($a.Name): back to your own DNS ($($own -join ', '))." }
            else { Log "  - $($a.Name): automatic DNS (from your router)." }
            $done[$g] = $true
        } catch { $failed++; Log "  - $($a.Name): couldn't restore DNS ($($_.Exception.Message))" }
    }
    # A network that is off or was refused keeps its row for the next AUTO. Until then a finished one whose own servers look
    # like Ronin's keeps its row too, or that AUTO would take them for an earlier Ronin's and remove them.
    $pending = @(foreach ($r in $rec) { if (-not $done[$r.Guid.ToUpper()]) { $r } })
    if ($done.Count -and $pending.Count) {
        $kept = @(foreach ($r in $rec) { if (-not $done[$r.Guid.ToUpper()] -or (Get-AdapterDns $r.Guid).Ours) { $r } })
        Save-OriginalState "DNS.Adapters" (ConvertTo-DnsRecord $kept) $was
    }
    elseif ($done.Count -and -not $failed) { Clear-OriginalState "DNS.Adapters" }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
    if ($pending.Count) { Log "DNS: $($pending.Count) network(s) are not restored yet, because they are off or Windows refused. Their earlier DNS is still on record: connect them and press AUTO again." }
    elseif ($failed) { Log "DNS: Windows refused the change on $failed network(s). Press AUTO again." }
    elseif (-not $done.Count) { Log "DNS: no network is on right now, so nothing was changed. Connect one and press AUTO again." }
    else { Log "DNS restored. Cache flushed." }
}

# --- 8.0: DEBLOAT REMOVAL RECORD (HKLM:\SOFTWARE\Ronin\Removed) ---
# App removal is the one thing Ronin can't undo, so it is at least written down: value name =
# package, data = "yyyy-MM-dd HH:mm|Friendly name". Shown (no UNDO) in Maintenance > Changes made by
# Ronin. Never part of Reset All or the reset alert - those read the Applied ledger only.
function Add-RemovedApp ($Pkg, $Friendly) {
    try {
        $p = "HKLM:\SOFTWARE\Ronin\Removed"
        if (!(Test-Path $p)) { New-Item -Path $p -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -Path $p -Name "$Pkg" -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm')|$Friendly" -PropertyType String -Force -ErrorAction Stop | Out-Null
        if ($SyncHash) { $SyncHash.LedgerVersion = [int]$SyncHash.LedgerVersion + 1 }
    } catch { Write-Diag "Removal record write failed for ${Pkg}: $($_.Exception.Message)" "ERROR" }
}

# Pure parse of one record value (unit-tested): "yyyy-MM-dd HH:mm|Friendly" -> When/Friendly.
function ConvertFrom-RemovedRecord ($Pkg, $Data) {
    $s = "$Data"; $i = $s.IndexOf('|')
    if ($i -lt 0) { return [PSCustomObject]@{ Name = "$Pkg"; Friendly = "$Pkg"; When = $s } }
    $f = $s.Substring($i + 1); if (-not $f) { $f = "$Pkg" }
    return [PSCustomObject]@{ Name = "$Pkg"; Friendly = $f; When = $s.Substring(0, $i) }
}

function Get-RemovedApps {
    $rows = @()
    try {
        $k = Get-Item -Path "HKLM:\SOFTWARE\Ronin\Removed" -ErrorAction Stop
        foreach ($n in $k.GetValueNames()) { if ($n) { $rows += (ConvertFrom-RemovedRecord $n $k.GetValue($n)) } }
    } catch {}
    return ,$rows
}

# -Finished leaves out the unfinished ones.
function Get-AppliedMarks ([switch]$Finished) {
    $names = @()
    if ($Finished) { foreach ($r in (Get-AppliedLedger)) { if (-not $r.Unfinished) { $names += $r.Key } }; return ,$names }
    try {
        $k = Get-Item -Path "HKLM:\SOFTWARE\Ronin\Applied" -ErrorAction Stop
        foreach ($n in $k.GetValueNames()) { if ($n) { $names += $n } }
    } catch {}
    return ,$names
}

# --- MACHINE-ORIGINAL HELPERS (built on the markers above) ---
# The 7.5.0 hand audit found 15 tweaks whose Revert wrote a GUESS instead of what the machine
# had - e.g. HH_WifiPower reverted Wi-Fi to "maximum power saving" even on AC, HH_CoreIso forced
# Memory Integrity ON for machines that never had it. These record the real original at Apply.
# Every Restore takes a fallback for when nothing was recorded (tweak applied by an older Ronin,
# or never applied by Ronin at all), so a revert is never worse than the old hardcoded value.

function Get-PowerIndex ($Sub, $Setting, $Plan = 'scheme_current', [switch]$ActivePlan) {
    # -ActivePlan returns the GUID of the power plan in use instead ($null if Windows doesn't say).
    # Locale-independent: powercfg /qh always prints the CURRENT AC then DC index as the last two
    # 0x%08X tokens, in any display language. (Min/max/increment lines of range settings come
    # before them.) Avoids the English "Current AC Power Setting Index" text the old Checks parse.
    # A setting that doesn't exist on this hardware makes powercfg write to stderr, which becomes a
    # TERMINATING error under a caller's ErrorActionPreference=Stop. Contain it locally and return
    # $null, so no bogus "original" is ever recorded.
    $ErrorActionPreference = 'SilentlyContinue'
    $o = ""
    if ($ActivePlan) {
        if ((& powercfg /getactivescheme 2>$null | Out-String) -match '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}') { return $Matches[0].ToLower() }
        return $null
    }
    try { $o = (& powercfg /qh $Plan $Sub $Setting 2>$null) | Out-String } catch { return $null }
    if ($LASTEXITCODE -ne 0) { return $null }
    $hex = @()
    foreach ($m in [regex]::Matches($o, '0x[0-9a-fA-F]{8}')) { $hex += $m.Value }
    if ($hex.Count -lt 2) { return $null }
    return @{ AC = [Convert]::ToInt64($hex[$hex.Count - 2], 16); DC = [Convert]::ToInt64($hex[$hex.Count - 1], 16) }
}

# Every power plan has its own copy of a setting, and Apply only changes the plan in use. So the record is per plan:
#   "<Id>@<plan GUID>" = "AC,DC|AC,DC"    what the plan had | what Ronin wrote (added by -Wrote, after the change)
# Records from before 8.1 ("<Id>" = "AC,DC") don't say which plan they belong to.
function Save-PowerOriginal ($Id, $Sub, $Setting, [switch]$Wrote) {
    $v = Get-PowerIndex $Sub $Setting
    if (-not $v) { return }
    $plan = Get-PowerIndex -ActivePlan
    $rec = if ($plan) { "$Id@$plan" } else { $Id }
    $was = Get-OriginalState $rec
    if (-not $Wrote) {
        # An older Ronin's record has no plan in its name. It stays exactly as it is; this plan's own values go next to it.
        Save-OriginalState $rec "$($v.AC),$($v.DC)"
    } elseif ($was) {
        $try = if ($was -like '*|old') { '|old' }; $was = $was.Split('|')[0]
        if ("$($v.AC),$($v.DC)" -ne $was) { $Global:RoninChanges++ }
        if ($plan) { Clear-OriginalState $rec; Save-OriginalState $rec "$was|$($v.AC),$($v.DC)$try" }
    }
}

# What Windows itself gives a plan for a setting, as "AC,DC". $null = not on record, as for a plan the user added.
function Get-PowerDefault ($Sub, $Setting, $Plan) {
    foreach ($k in "$Sub\$Setting", $Setting) {      # settings without a subgroup sit one level higher
        $d = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerSettings\$k\DefaultPowerSchemeValues\$Plan" -ErrorAction SilentlyContinue
        if ($null -ne $d.ACSettingIndex -and $null -ne $d.DCSettingIndex) { return "$($d.ACSettingIndex),$($d.DCSettingIndex)" }
    }
    return $null
}

# An old record doesn't name its plan. Does it belong to another plan than the one in use? One answer for the whole tweak:
#   Only   this PC has no other plan
#   No     no other plan without a record of its own has a value this tweak writes (PowerSet in RoninDB), or it has them from
#          Windows (High performance: PCIe 0/0)
#   Maybe  one has, even if only plugged in or on battery. It isn't known why: the user can have picked it, or added the plan
#   Yes    one has them all, and the original on record is that plan's own Windows default, but not this plan's
function Test-OtherPlan ($Id) {
    $rows = @($RoninDB["$Id".Split('.')[0]].PowerSet | Where-Object { $_ })
    if (-not $rows.Count) { return 'No' }
    $active = Get-PowerIndex -ActivePlan; $answer = 'No'; $foreign = $false; $others = $false; $listed = $false
    foreach ($r in $rows) {
        $now = Get-PowerIndex $r.S $r.G
        $own = "$(Get-OriginalState "$($r.I)@$active")".Split('|')[0]; if (-not $own -and $now) { $own = "$($now.AC),$($now.DC)" }
        $old = Get-OriginalState $r.I
        if ($old -and $old -ne $own -and $old -ne (Get-PowerDefault $r.S $r.G $active)) { $foreign = $true }
    }
    foreach ($m in [regex]::Matches((powercfg /list | Out-String), '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')) {
        $p = $m.Value.ToLower(); if ($p -eq $active) { $listed = $true; continue }
        $others = $true
        $all = $true; $some = $false; $fits = $true
        foreach ($r in $rows) {
            $v = if (-not (Get-OriginalState "$($r.I)@$p")) { Get-PowerIndex $r.S $r.G $p }
            if (-not $v) { $all = $false; continue }
            $d = Get-PowerDefault $r.S $r.G $p
            if ($v.AC -ne $r.V -or $v.DC -ne $r.V) { $all = $false }
            if (($v.AC -eq $r.V -or $v.DC -eq $r.V) -and $d -ne "$($v.AC),$($v.DC)") { $some = $true }
            if (-not $d -or $d -ne (Get-OriginalState $r.I)) { $fits = $false }
        }
        if ($all -and $some -and $fits -and $foreign) { return 'Yes' }
        if ($some) { $answer = 'Maybe' }
    }
    if ($listed -and -not $others) { return 'Only' }
    return $answer
}

function Restore-PowerOriginal ($Id, $Sub, $Setting, $FallbackAC, $FallbackDC, $Side = 'Both') {
    # $Side matters for the AC/DC combo pairs (HH_BoostMode_*, HH_EPP_*): they share one setting
    # GUID, so reverting the AC tweak must never also rewrite the DC value (and vice versa).
    $u = $Global:RoninUndo
    $sides = if ($Side -eq 'Both') { 'AC', 'DC' } else { $Side }
    $label = @{ AC = 'plugged in'; DC = 'on battery' }
    $active = Get-PowerIndex -ActivePlan
    $plans = @(); $todo = @()
    foreach ($n in @(@(Get-OriginalState $Id -Names) + "$Id@$active")) {
        $p = "$n".Substring([Math]::Min("$n".Length, "$Id@".Length))
        if ("$n" -eq "$Id@$p" -and $p -and $plans -notcontains $p -and (Get-OriginalState $n) -match '^\d+,\d+') { $plans += $p }
    }
    # An older Ronin's record has no plan in its name, so it is used like that Ronin did: in the plan in use. If Windows refused
    # that, the plan it was tried in has a copy ending in "|old": then the record is used up, and no other plan gets it by mistake.
    $old = Get-OriginalState $Id
    if ($old -notmatch '^\d+,\d+$') { $old = $null }
    $tried = $false; foreach ($p in $plans) { if ((Get-OriginalState "$Id@$p") -like '*|old') { $tried = $true } }
    $mixed = $u -and -not $u.WasOn -and $Side -eq 'Both'      # the tweak reads off, but a part of it may still be there
    $other = if (-not $tried -and ($mixed -or ($u -and $old -and $plans -contains $active))) { Test-OtherPlan $Id } else { 'No' }
    # 1. Every plan with a record gets its own values back, on each side that still holds what Ronin wrote.
    foreach ($p in $plans) {
        $want, $set = "$(Get-OriginalState "$Id@$p")".Split('|')[0, 1]
        if ($p -eq $active -and $old -and -not $tried -and $other -ne 'Yes') {
            $want = $old      # applied again: the older note is the original
            if (-not $u.Look) {
                Clear-OriginalState "$Id@$p"; Save-OriginalState "$Id@$p" "$old|$set|old"
                $Global:RoninCleared = @(foreach ($c in $Global:RoninCleared) { if ($c.Id -ne "$Id@$p") { $c } })
            }
        }
        $want = @{ AC = $want.Split(',')[0]; DC = $want.Split(',')[1] }; $set = @{ AC = "$set".Split(',')[0]; DC = "$set".Split(',')[1] }
        $now = Get-PowerIndex $Sub $Setting $p; $write = @{}
        if ($now) {
            foreach ($s in $sides) {
                if ("$($now.$s)" -eq $want.$s) { continue }
                if ($set.$s -and "$($now.$s)" -ne $set.$s) { if ($u) { $u.Kept += "$Id ($($label.$s))" }; continue }
                $write.$s = $want.$s
            }
        } elseif (-not (Get-PowerIndex $Sub $Setting) -or (powercfg /list | Out-String) -match $p) {
            Log "  - Power setting NOT restored: Windows doesn't let Ronin read $Id in power plan $p."
            $Global:RoninFails++; if ($u) { $u.Left = $true }
        }      # else the user deleted that plan: nothing to put back
        $todo += @{ Rec = "$Id@$p"; Plan = $p; Write = $write }
    }
    # 2. The plan in use has no record of its own: it is only written if this PC has nothing better to go by.
    $set = $null; $subId = $Sub; foreach ($r in @($RoninDB["$Id".Split('.')[0]].PowerSet)) { if ($r -and $r.I -eq $Id) { $set = $r.V; $subId = $r.S } }
    $now = Get-PowerIndex $Sub $Setting
    if ($other -eq 'Yes') { $u.OtherPlan = $true; $u.Left = $true }
    elseif ($plans -contains $active) { if ($old) { $todo += @{ Rec = $Id; Plan = 'scheme_current'; Write = @{} } } }      # used up
    elseif ($tried -and -not ($u -and $u.WasOn -and $null -ne $set -and $now -and $now.AC -eq $set -and $now.DC -eq $set -and
            (Get-PowerDefault $subId $Setting $active) -ne "$set,$set")) { $todo += @{ Rec = $Id; Plan = 'scheme_current'; Write = @{} } }
    elseif (-not $old -and $plans.Count) { if ($u) { $u.NotOurs = $true } }
    elseif (-not $old -and $null -eq $FallbackAC -and $null -eq $FallbackDC) {
        Log "  - Ronin has no record of what $Id was set to before, so nothing was changed. Please pick the setting you want yourself on the Handheld tab."; $Global:RoninNoRecord++
    }
    elseif ($mixed -or ($u -and $null -ne $set -and $now)) {
        # Per side: Ronin's value goes back, anything else is a later choice and stays.
        $want = if ($old) { @{ AC = $old.Split(',')[0]; DC = $old.Split(',')[1] } } else { @{ AC = $FallbackAC; DC = $FallbackDC } }
        # Reads off, and there are other plans: Ronin may have changed one of those. Its number here only proves something if this
        # plan has another one by default (100 % CPU is every stock plan's own).
        $own = @{}; $own.AC, $own.DC = "$(if ($mixed) { Get-PowerDefault $subId $Setting $active })".Split(',')
        $write = @{}; $back = 0; $kept = @(); $proof = $other -ne 'Maybe'
        foreach ($s in $sides) {
            if (-not $now -or $null -eq $want.$s) { continue }
            if ("$($now.$s)" -eq "$($want.$s)") { $back++ }
            elseif ($null -ne $set -and "$($now.$s)" -eq "$set") { $write.$s = "$($want.$s)"; if (-not $own.$s -or $own.$s -eq "$set") { $proof = $false } }
            else { $kept += "$Id ($($label.$s))" }
        }
        # No proof, or nothing here fits the record: the whole tweak stays as it is.
        # Unless other plans have a record of their own: those are certain, so they are done, and this stays open.
        if ($mixed -and (($other -ne 'Only' -and -not $proof) -or ($old -and -not $write.Count -and -not $back))) {
            if ($old -and $plans.Count) { $u.OtherPlan = $true } else { $u.Unsure = $true }
            $u.Left = $true
        } else {
            $u.Kept += $kept
            if (-not $old -and $write.Count -and -not $u.Look) { Log "  - No recorded original for $Id; restoring the Windows default instead." }
            $todo += @{ Rec = $Id; Plan = 'scheme_current'; Write = $write }
        }
    }
    else {
        $ac = $FallbackAC; $dc = $FallbackDC
        if ($old) { $ac, $dc = $old.Split(',') } else { Log "  - No recorded original for $Id; restoring the Windows default instead." }
        $write = @{}; foreach ($s in $sides) { $x = if ($s -eq 'AC') { $ac } else { $dc }; if ($null -ne $x) { $write.$s = "$x" } }
        $todo += @{ Rec = $Id; Plan = 'scheme_current'; Write = $write }
    }
    if ($u.Look) { foreach ($t in $todo) { if ($t.Write.Count) { $u.Left = $true } }; return }
    if ($old -and $active -and $now -and $plans -notcontains $active) {
        foreach ($t in @($todo)) {
            if ($t.Rec -ne $Id -or -not $t.Write.Count) { continue }
            $ref = if ($null -ne $set) { "$set,$set" } else { "$($now.AC),$($now.DC)" }      # what may be written over; a later choice may not
            Save-OriginalState "$Id@$active" "$old|$ref|old"; $todo += @{ Rec = "$Id@$active"; Plan = $active; Write = @{} }
        }
    }
    # 3. Write. powercfg can report success and change nothing, so read back what was written (and only that side).
    foreach ($t in $todo) {
        foreach ($s in $t.Write.Keys) { powercfg "/set$($s.ToLower())valueindex" $t.Plan $Sub $Setting $t.Write.$s | Out-Null }
        if ($t.Write.Count) {
            if ($t.Plan -eq 'scheme_current' -or $t.Plan -eq $active) { powercfg /setactive scheme_current | Out-Null }
            $now = Get-PowerIndex $Sub $Setting $t.Plan
            foreach ($s in $t.Write.Keys) {
                if ("$($now.$s)" -eq $t.Write.$s) { $Global:RoninChanges++; continue }
                Log "  - Power setting NOT restored: $Id ($($label.$s)) should be $($t.Write.$s), but Windows reports '$($now.$s)'."
                $Global:RoninFails++
            }
        }
        Clear-OriginalState $t.Rec
    }
}

function Save-RegOriginal ($Id, $Path, $Name) {
    # Records "ABSENT" or "<Kind>|<value>" so Revert can put back exactly what was there,
    # including restoring absence (the common case for policy values).
    # 8.0: Binary is recorded as hex and MultiString one entry per line - "$val" used to flatten
    # both into a space-separated string that Restore then wrote back as a plain String.
    $state = "ABSENT"
    try {
        if (Test-Path $Path) {
            $k = Get-Item -Path $Path -ErrorAction Stop
            $val = $k.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
            if ($null -ne $val) {
                $kind = "$($k.GetValueKind($Name))"
                $txt = if ($kind -eq 'Binary') { -join @(foreach ($b in $val) { ([byte]$b).ToString('X2') }) }
                       elseif ($kind -eq 'MultiString') { @($val) -join "`n" }
                       else { "$val" }
                $state = "$kind|$txt"
            }
        }
    } catch {}
    Save-OriginalState $Id $state
}

function Restore-RegOriginal ($Id, $Path, $Name) {
    # Returns $false when nothing was recorded, so the caller can apply its own fallback.
    $o = Get-OriginalState $Id
    if (-not $o) { return $false }
    if ($o -eq "ABSENT") { Remove-Reg $Path $Name }
    elseif ($o -match '(?s)^(\w+)\|(.*)$') {
        $kind = $Matches[1]; $val = $Matches[2]
        switch ($kind) {
            'DWord'        { Set-Reg $Path $Name ([int]$val) 'DWord' }
            'QWord'        { Set-Reg $Path $Name ([long]$val) 'QWord' }
            'ExpandString' { Set-Reg $Path $Name $val 'ExpandString' }
            'Binary'       { $bytes = [byte[]]@(for ($i = 0; $i + 1 -lt $val.Length; $i += 2) { [Convert]::ToByte($val.Substring($i, 2), 16) }); Set-Reg $Path $Name $bytes 'Binary' }
            'MultiString'  { Set-Reg $Path $Name ([string[]]@($val -split "`n")) 'MultiString' }
            default        { Set-Reg $Path $Name $val 'String' }
        }
    }
    Clear-OriginalState $Id
    return $true
}

# 8.0: did Ronin itself apply this tweak (and not revert it since)? Reads the applied ledger.
function Test-AppliedMark ($Key) {
    try { return ($null -ne (Get-ItemProperty -Path "HKLM:\SOFTWARE\Ronin\Applied" -Name $Key -ErrorAction SilentlyContinue)) } catch { return $false }
}

# 8.0: tweaks that write a value in common - Twin (two boxes for the very same Windows setting) or
# Shares (one value in common). Reverting one can switch its partner off as well; that is Ronin
# doing what the user asked, not "Windows undid it", so the partner's ledger mark goes too and the
# startup reset alert doesn't blame a Windows update for it. A partner with values of its own (Parts) is only half off now,
# so it stays on record as unfinished instead.
function Clear-PartnerMarks ($Key) {
    $e = $RoninDB[$Key]
    if (-not $e) { return }
    foreach ($o in @(@($e.Twin) + @($e.Shares))) {
        if (-not $o -or -not $RoninDB.ContainsKey($o) -or -not $RoninDB[$o].Check) { continue }
        if (-not (Test-AppliedMark $o)) { continue }
        $on = & { $ErrorActionPreference = 'SilentlyContinue'; & $RoninDB[$o].Check }
        if ("$on" -eq "True" -or "$on" -eq "1") { continue }
        if ($RoninDB[$o].Parts) { Add-AppliedMark $o -Unfinished; Log "  - $o shares a setting with $Key, so it is now only partly on. Undo it too to put the rest back." }
        else { Remove-AppliedMark $o; Log "  - $o shares a setting with $Key, so it is now off as well." }
    }
}

# --- 8.0: DIRECTX GRAPHICS SETTINGS (Settings > Display > Graphics) ---
# Windows keeps several of these in ONE string value, e.g. on the dev PC:
#   HKCU\Software\Microsoft\DirectX\UserGpuPreferences\DirectXUserGlobalSettings =
#   "AutoHDREnable=1;VRROptimizeEnable=0;SwapEffectUpgradeEnable=1;"
# Game_VRR used to overwrite the whole string with "VRROptimize=1": a name Windows never reads (the
# tweak did nothing) that also wiped Auto HDR and "Optimizations for windowed games". These change ONE
# entry and leave the rest exactly as they were.
function ConvertFrom-DxSettings ($Text) {    # pure, unit-tested
    $d = [ordered]@{}
    foreach ($part in ("$Text" -split ';')) { if ($part -match '^\s*([^=]+?)\s*=\s*(.*?)\s*$') { $d[$Matches[1]] = $Matches[2] } }
    return $d
}

function ConvertTo-DxSettings ($Dict) {      # pure, unit-tested
    $s = ''; foreach ($k in $Dict.Keys) { $s += "$k=$($Dict[$k]);" }; return $s
}

function Get-DxUserSetting ($Name) {
    $v = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences" -Name "DirectXUserGlobalSettings" -ErrorAction SilentlyContinue).DirectXUserGlobalSettings
    $d = ConvertFrom-DxSettings $v
    if ($d.Contains($Name)) { return $d[$Name] }
    return $null
}

function Set-DxUserSetting ($Name, $Value) {    # $null removes that entry; every other entry is kept
    $p = "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences"
    $v = (Get-ItemProperty -Path $p -Name "DirectXUserGlobalSettings" -ErrorAction SilentlyContinue).DirectXUserGlobalSettings
    $d = ConvertFrom-DxSettings $v
    if ($null -eq $Value) { if ($d.Contains($Name)) { $d.Remove($Name) } } else { $d[$Name] = "$Value" }
    $s = ConvertTo-DxSettings $d
    if ($s) { Set-Reg $p "DirectXUserGlobalSettings" $s "String" } elseif ($null -ne $v) { Remove-Reg $p "DirectXUserGlobalSettings" }
}

# --- 8.0: DECLARATIVE REGISTRY TWEAKS ---
# A pure-registry tweak can declare its values once and use these three helpers:
#   Spec = @( @{ P = <path>; N = <name>; V = <applied value>; T = 'DWord'|'String'; D = <fallback> }, ... )
#   Apply={ Invoke-SpecApply 'Key' }   Revert={ Invoke-SpecRevert 'Key' }   Check={ Test-Spec 'Key' }
# Check mirrors Apply BY CONSTRUCTION (invariant 4 can't drift), and every value's original is
# recorded before the first write and put back exactly (absent -> removed again). D is only used
# when no original was recorded (applied by hand or by an older Ronin): $null removes the value,
# anything else is written back. Originals are keyed "<Key>.<index>" - never reorder a Spec.
function Invoke-SpecApply ($Key) {
    $i = 0
    foreach ($s in @($RoninDB[$Key].Spec)) {
        $t = if ($s.T) { $s.T } else { 'DWord' }
        Save-RegOriginal "$Key.$i" $s.P $s.N
        Set-Reg $s.P $s.N $s.V $t
        $i++
    }
}

function Invoke-SpecRevert ($Key) {
    $i = 0
    foreach ($s in @($RoninDB[$Key].Spec)) {
        $t = if ($s.T) { $s.T } else { 'DWord' }
        if (-not (Restore-RegOriginal "$Key.$i" $s.P $s.N)) {
            if ($null -eq $s.D) { Remove-Reg $s.P $s.N } else { Set-Reg $s.P $s.N $s.D $t }
        }
        $i++
    }
}

function Test-Spec ($Key) {
    $spec = @($RoninDB[$Key].Spec)
    if ($spec.Count -eq 0) { return $false }
    foreach ($s in $spec) { if (-not (Test-Reg-Read $s.P $s.N $s.V)) { return $false } }
    return $true
}

# --- 8.0: WINDOWS UPDATE PAUSE ---
# Uses the values the Settings app itself writes (HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings)
# on EVERY edition: no policy keys, so Settings never says "managed by your organization", and
# Settings' own "Resume updates" button keeps working. Times are UTC "yyyy-MM-ddTHH:mm:ssZ".
function ConvertFrom-WuTime ($s) {
    if ([string]::IsNullOrWhiteSpace("$s")) { return $null }
    $d = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetime]::TryParse("$s", [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) { return $d }
    return $null
}

# Pure (unit-tested): whole days of pause left, 0 = not paused. $Expiry = raw PauseUpdatesExpiryTime.
function Get-WuPauseDaysLeft ($Expiry, $Now) {
    if (-not $Now) { $Now = (Get-Date).ToUniversalTime() }
    $e = ConvertFrom-WuTime $Expiry
    if (-not $e) { return 0 }
    $left = ($e - $Now).TotalDays
    if ($left -le 0) { return 0 }
    return [int][Math]::Ceiling($left)
}

function Read-WuPauseExpiry {
    try { return (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" -Name "PauseUpdatesExpiryTime" -ErrorAction SilentlyContinue).PauseUpdatesExpiryTime } catch { return $null }
}

function Set-WuPause ($Key, [int]$Days) {
    $p = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings"
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $now = (Get-Date).ToUniversalTime()
    $start = $now.ToString("yyyy-MM-ddTHH:mm:ssZ", $inv)
    $end = $now.AddDays($Days).ToString("yyyy-MM-ddTHH:mm:ssZ", $inv)
    $names = @("PauseFeatureUpdatesStartTime", "PauseFeatureUpdatesEndTime", "PauseQualityUpdatesStartTime", "PauseQualityUpdatesEndTime", "PauseUpdatesStartTime", "PauseUpdatesExpiryTime")
    $i = 0
    foreach ($n in $names) { Save-RegOriginal "$Key.$i" $p $n; $i++ }
    # Beyond Windows' own 35-day limit the pause ceiling has to be raised too (the Settings app's
    # pause list grows to match). Recorded and restored like everything else.
    if ($Days -gt 35) { Save-RegOriginal "$Key.Max" $p "FlightSettingsMaxPauseDays"; Set-Reg $p "FlightSettingsMaxPauseDays" $Days }
    Set-Reg $p "PauseFeatureUpdatesStartTime" $start "String"
    Set-Reg $p "PauseFeatureUpdatesEndTime" $end "String"
    Set-Reg $p "PauseQualityUpdatesStartTime" $start "String"
    Set-Reg $p "PauseQualityUpdatesEndTime" $end "String"
    Set-Reg $p "PauseUpdatesStartTime" $start "String"
    Set-Reg $p "PauseUpdatesExpiryTime" $end "String"
    # 8.0: Windows' own pause STATE as well (0 = not paused, 1 = paused, 2 = auto-resumed), as written when
    # you pause in Settings - the widely used "pause-windows-updates" .reg sets the same four values. Without
    # them the pause depended on Windows re-reading the UX values above. Recorded and restored like the rest.
    $up = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UpdatePolicy\Settings"
    $j = 0
    foreach ($n in @("PausedFeatureStatus", "PausedQualityStatus", "PausedFeatureDate", "PausedQualityDate")) { Save-RegOriginal "$Key.UP$j" $up $n; $j++ }
    Set-Reg $up "PausedFeatureStatus" 1; Set-Reg $up "PausedQualityStatus" 1
    Set-Reg $up "PausedFeatureDate" $start "String"; Set-Reg $up "PausedQualityDate" $start "String"
    Log "  - Windows Update paused until $($now.AddDays($Days).ToLocalTime().ToString('d MMM yyyy'))."
}

function Restore-WuPause ($Key) {
    $p = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings"
    $names = @("PauseFeatureUpdatesStartTime", "PauseFeatureUpdatesEndTime", "PauseQualityUpdatesStartTime", "PauseQualityUpdatesEndTime", "PauseUpdatesStartTime", "PauseUpdatesExpiryTime")
    $i = 0
    # No recorded original = "not paused" is the true default: remove the pause values.
    foreach ($n in $names) { if (-not (Restore-RegOriginal "$Key.$i" $p $n)) { Remove-Reg $p $n }; $i++ }
    # The ceiling is only touched if this tweak recorded it (never removes a value someone else set).
    [void](Restore-RegOriginal "$Key.Max" $p "FlightSettingsMaxPauseDays")
    # 8.0: Windows' pause state. No record (paused by an earlier 8.0 build) = "not paused": status 0, no dates.
    $up = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UpdatePolicy\Settings"
    $j = 0
    foreach ($n in @("PausedFeatureStatus", "PausedQualityStatus", "PausedFeatureDate", "PausedQualityDate")) {
        if (-not (Restore-RegOriginal "$Key.UP$j" $up $n)) { if ($n -like '*Status') { Set-Reg $up $n 0 } else { Remove-Reg $up $n } }
        $j++
    }
}

# --- WHAT REALLY HAPPENED DURING ONE TWEAK ---
# A Check reads one moment; it can't tell that the 5th of 8 writes was refused. So the helpers count, and the batch loop
# compares before and after. Start-RoninLoop owns these four; a helper only ever adds to them (adding to a missing one
# works too, so a helper can run on its own):
#   $Global:RoninFails     writes Windows refused or ignored       $Global:RoninChanges   registry values that really changed
#   $Global:RoninNoRecord  undos with no earlier setting on record $Global:RoninCleared   originals cleared by this undo
function Set-Reg ($Path, $Name, $Val, $Type="DWord") {
    if ($Global:RoninUndo -and (Test-LeaveAlone $Path $Name $Val)) { return }
    Backup-Value $Path $Name
    $n = if ($Name -eq '(default)') { '' } else { $Name }
    $read = { $k = Get-Item -Path $Path -ErrorAction SilentlyContinue; if ($k) { $v = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'); if ($null -ne $v) { "$($k.GetValueKind($n))|$(@($v) -join "`0")" } } }
    $ok = $false; $before = $null; $after = $null
    # Failures are LOGGED, never rethrown (a tweak keeps its non-terminating flow).
    # Silent write failures made "APPLY ran but Check still reports not-applied" undiagnosable
    # from user logs (see the Priv_Widgets false-fail on the G14 bundle) - now the log names
    # exactly which write failed and why.
    try {
        if(!(Test-Path $Path)){ New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
        $before = & $read      # already right = nothing to write, so a protected key can't refuse it either
        if ($before -cne "$Type|$(@($Val) -join "`0")") { New-ItemProperty -Path $Path -Name $Name -Value $Val -PropertyType $Type -Force -ErrorAction Stop | Out-Null }
        $ok = $true
        $after = & $read
    } catch {
        Log "  - Registry write FAILED: $Path\$Name : $($_.Exception.Message)"
        if (Get-Command Write-Diag -ErrorAction SilentlyContinue) { Write-Diag "Set-Reg failed: $Path\$Name : $($_.Exception.Message)" "ERROR" }
    }
    if (-not $ok) { $Global:RoninFails++ } elseif ($after -cne $before) { $Global:RoninChanges++ }
}

function Remove-Reg ($Path, $Name) {
    if ($Global:RoninUndo -and (Test-LeaveAlone $Path $Name $null)) { return }
    Backup-Value $Path $Name
    if (Test-Path $Path) {
        # Removing an ABSENT value stays a silent no-op (that is normal revert behavior);
        # only a real removal failure (e.g. ACL/tamper protection) is logged.
        $existing = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
        if ($null -ne $existing) {
            $ok = $false
            try {
                Remove-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
                $ok = $true
            } catch {
                Log "  - Registry delete FAILED: $Path\$Name : $($_.Exception.Message)"
                if (Get-Command Write-Diag -ErrorAction SilentlyContinue) { Write-Diag "Remove-Reg failed: $Path\$Name : $($_.Exception.Message)" "ERROR" }
            }
            if ($ok) { $Global:RoninChanges++ } else { $Global:RoninFails++ }
        }
    }
}

function Test-Reg-Read ($Path, $Name, $TargetVal) {
    # Uses SilentlyContinue + null check to avoid generating terminating errors
    # for missing properties. Terminating errors get logged to Start-Transcript
    # even when caught, polluting the crash log with hundreds of false positives.
    if (-not (Test-Path -LiteralPath $Path -ErrorAction SilentlyContinue)) { return $false }
    $v = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $v) { return $false }
    $actual = $v.$Name
    if ($null -eq $actual) { return $false }
    return ("$actual" -eq "$TargetVal")
}

function Test-Reg-Robust ($Path, $Name, $TargetVal, $RetryCount=3) {
    for ($i = 0; $i -lt $RetryCount; $i++) {
        if (Test-Reg-Read $Path $Name $TargetVal) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return $false
}

function Disable-Task ($Path, $Name) {
    $taskFull = ($Path.TrimEnd('\') + '\' + $Name)
    # First check if the task even exists - many tasks listed in our DB are not present on all SKUs
    $task = Get-ScheduledTask -TaskPath ($Path.TrimEnd('\') + '\') -TaskName $Name -ErrorAction SilentlyContinue
    if (-not $task) { Log "  - Task not present (skipped): $taskFull"; return $true }
    if ($task.State -eq 'Disabled') { Log "  - Already disabled: $taskFull"; return $true }
    # Try the cmdlet first
    try {
        Disable-ScheduledTask -TaskPath ($Path.TrimEnd('\') + '\') -TaskName $Name -ErrorAction Stop | Out-Null
        Log "  - Disabled: $taskFull"
        return $true
    } catch {
        # Fallback to schtasks.exe (sometimes succeeds where the cmdlet fails)
        try {
            $out = & schtasks.exe /Change /TN $taskFull /Disable 2>&1
            if ($LASTEXITCODE -eq 0) {
                Log "  - Disabled via schtasks: $taskFull"
                return $true
            } else {
                Log "  - PROTECTED (cannot disable, system-locked): $taskFull"
                return $false
            }
        } catch {
            Log "  - PROTECTED (cannot disable, system-locked): $taskFull"
            return $false
        }
    }
}

function Enable-Task ($Path, $Name) {
    $taskFull = ($Path.TrimEnd('\') + '\' + $Name)
    $task = Get-ScheduledTask -TaskPath ($Path.TrimEnd('\') + '\') -TaskName $Name -ErrorAction SilentlyContinue
    if ($Global:RoninUndo.Look) { if ("$($task.State)" -eq 'Disabled') { $Global:RoninUndo.Left = $true }; return }
    if (-not $task) { Log "  - Task not present (skipped): $taskFull"; return $true }
    if ($task.State -ne 'Disabled') { Log "  - Already enabled: $taskFull"; return $true }
    try {
        Enable-ScheduledTask -TaskPath ($Path.TrimEnd('\') + '\') -TaskName $Name -ErrorAction Stop | Out-Null
        Log "  - Enabled: $taskFull"
        return $true
    } catch {
        try {
            $out = & schtasks.exe /Change /TN $taskFull /Enable 2>&1
            if ($LASTEXITCODE -eq 0) {
                Log "  - Enabled via schtasks: $taskFull"
                return $true
            } else {
                Log "  - PROTECTED (cannot enable): $taskFull"
            }
        } catch {
            Log "  - PROTECTED (cannot enable): $taskFull"
        }
    }
    $Global:RoninFails++
    return $false
}

function Set-Service-Registry ($ServiceName, $StartType) {
    # Bypass for system-protected services that reject Set-Service
    # Start values: 2=Automatic, 3=Manual, 4=Disabled
    $val = switch ($StartType) { 'Automatic' { 2 } 'Manual' { 3 } 'Disabled' { 4 } default { 3 } }
    $path = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    if (Test-Path $path) {
        if ($Global:RoninUndo -and (Test-LeaveAlone $path 'Start' $val)) { return $true }
        try {
            Set-ItemProperty -LiteralPath $path -Name "Start" -Value $val -Type DWord -Force -ErrorAction Stop
            Log "  - Service $ServiceName -> $StartType (via registry)"
            return $true
        } catch {
            Log "  - Failed to set $ServiceName via registry: $($_.Exception.Message)"
        }
        $Global:RoninFails++
        return $false
    } else {
        Log "  - Service $ServiceName not present (skipped)"
        return $true
    }
}

# Undo for a service Ronin set to Disabled. Set to something else since = the user's later choice, so it stays.
function Restore-ServiceStart ($Name, $Type) {
    $now = "$((Get-Service $Name -ErrorAction SilentlyContinue).StartType)"
    if (-not $now -or $now -eq $Type) { return }
    if ($now -ne 'Disabled') { if ($Global:RoninUndo) { $Global:RoninUndo.Kept += "service $Name" }; return }
    if ($Global:RoninUndo.Look) { $Global:RoninUndo.Left = $true; return }
    try { Set-Service $Name -StartupType $Type -ErrorAction Stop } catch { Log "  - Service ${Name}: $($_.Exception.Message)" }
    if ("$((Get-Service $Name -ErrorAction SilentlyContinue).StartType)" -eq 'Disabled') { Log "  - Service $Name is still disabled."; $Global:RoninFails++ }
}

function Restart-Explorer {
    # Kill-and-hope was the old behaviour: Windows only respawns the shell when Winlogon's
    # AutoRestartShell is on. Debloated machines sometimes have it off, which left the user on a
    # permanently blank screen. Wait for the automatic respawn, and start it ourselves if it
    # doesn't come back.
    Log "Restarting Explorer to apply shell changes..."
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    $back = $false
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 250
        if (Get-Process explorer -ErrorAction SilentlyContinue) { $back = $true; break }
    }
    if (-not $back) {
        Log "  - Explorer did not respawn on its own; starting it."
        try { Start-Process "explorer.exe" -ErrorAction Stop } catch { Log "  - Could not start Explorer: $($_.Exception.Message). Press Ctrl+Shift+Esc > Run new task > explorer." }
    }
}

# 8.0: start a program and wait for it while stamping the engine's liveness beat every second. A plain
# "Start-Process -Wait" froze the beat, so DISM /ResetBase (often 10-30 min) raised a false "ENGINE NOT
# RESPONDING" banner after 3 minutes. Stops WAITING (never kills) after $MaxMinutes. Returns the exit
# code, or $null if it couldn't start or is still running.
function Invoke-RoninProcess ($File, $Arguments, [int]$MaxMinutes = 60) {
    $sp = @{ FilePath = $File; PassThru = $true; NoNewWindow = $true; ErrorAction = 'Stop' }
    if ($Arguments) { $sp.ArgumentList = $Arguments }
    try { $p = Start-Process @sp } catch { Log "  - Could not start ${File}: $($_.Exception.Message)"; return $null }
    $null = $p.Handle   # keeps ExitCode readable after the process exits
    $t0 = Get-Date
    while (-not $p.WaitForExit(1000)) {
        $SyncHash.LastBeat = Get-Date
        if (((Get-Date) - $t0).TotalMinutes -ge $MaxMinutes) { Log "  - $File is still running after $MaxMinutes min; Ronin stopped waiting for it (it carries on in the background)."; return $null }
    }
    $SyncHash.LastBeat = Get-Date
    return $p.ExitCode
}

# ---------------------------------------------------------------------------------------------------------------
# 8.1 INSTALL APPS (laptop bug report 2026-11-23: "the app installer didn't install VLC" - VLC was already there).
# winget's install of an app that is ALREADY installed turns into an UPGRADE (winget-cli UpdateFlow.cpp: "Found
# installed package, converting to upgrade flow"), so Ronin silently ran VLC's own installer over the old one -
# and the log ended on "Installing VLC..." with nothing after it. The dialog promises "Already-installed apps are
# skipped": --no-upgrade makes that true (winget exits 0x8A150061 and changes nothing). Ronin also logs what
# winget says now, so a stuck install shows WHERE it stopped.
# ---------------------------------------------------------------------------------------------------------------

# The sentences in winget's output (redirected to a file it writes plain lines; a console's spinner / progress
# bars, rewritten in place with CR, are dropped just in case). Without -Final, a last line not yet ended by a line
# break is left out (winget may still be writing it). Pure, unit-tested.
function Get-WingetLines ([string]$Text, [switch]$Final) {
    if (-not $Text) { return @() }
    $t = $Text -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', ''
    $parts = @($t -split '[\r\n]')
    if (-not $Final -and $t -notmatch '[\r\n]$') { $parts = if ($parts.Count -le 1) { @() } else { @($parts[0..($parts.Count - 2)]) } }
    $out = New-Object System.Collections.Generic.List[string]
    $blocks = '[' + [char]0x2580 + '-' + [char]0x259F + ']'   # Unicode block elements (source stays ASCII)
    foreach ($raw in $parts) {
        $l = "$raw".Trim()
        if ($l -cnotmatch '[A-Za-z]{3}') { continue }          # spinner frames, "40 MB / 40 MB", "57%"
        if ($l -match $blocks) { continue }                # progress-bar blocks
        if ($l -match '^(This application is licensed to you by its owner|Microsoft is not responsible for)') { continue }
        if ($out.Count -and $out[$out.Count - 1] -eq $l) { continue }
        $out.Add($l)
    }
    return $out.ToArray()
}

# What an exit code means, in plain words. Codes from winget's own table (winget-cli
# doc/windows/package-manager/winget/returnCodes.md). Kind: ok / had (already there, left alone) / fail. Pure.
function Get-WingetResult ($Code) {
    if ($null -eq $Code) { return @{ Kind = 'fail'; Reboot = $false; Text = 'Ronin stopped waiting after 30 minutes (the installer may still finish on its own).' } }
    $c = [int64]$Code; if ($c -gt [int]::MaxValue) { $c -= 4294967296 }
    $map = @{
        '0'           = @('ok',   'installed.')
        '-1978335135' = @('had',  'already installed - left as it is.')                  # 0x8A150061 PACKAGE_ALREADY_INSTALLED (--no-upgrade)
        '-1978335189' = @('had',  'already installed - left as it is.')                  # 0x8A15002B UPDATE_NOT_APPLICABLE
        '-1978334963' = @('had',  'another version is already installed - left as it is.') # 0x8A15010D INSTALL_ALREADY_INSTALLED
        '-1978334962' = @('had',  'a newer version is already installed - left as it is.') # 0x8A15010E INSTALL_DOWNGRADE
        '-1978334967' = @('ok',   'installed - restart your PC to finish.')              # 0x8A150109 REBOOT_REQUIRED_TO_FINISH
        '-1978334965' = @('ok',   'installed - your PC will restart to finish.')         # 0x8A15010B REBOOT_INITIATED
        '-1978334975' = @('fail', 'it is open right now. Close it, then try again.')     # 0x8A150101 PACKAGE_IN_USE
        '-1978334973' = @('fail', 'a file it needs is in use. Close the app, then try again.')   # 0x8A150103 FILE_IN_USE
        '-1978334959' = @('fail', 'another app is using it. Close other apps, then try again.') # 0x8A150111 IN_USE_BY_APPLICATION
        '-1978334974' = @('fail', 'another installation is running (often Windows Update). Try again in a few minutes.')  # 0x8A150102
        '-1978334971' = @('fail', 'not enough free disk space. Free some up, then try again.')  # 0x8A150105 DISK_FULL
        '-1978334970' = @('fail', 'not enough free memory. Close other apps, then try again.')  # 0x8A150106
        '-1978334969' = @('fail', 'it needs the internet. Check your connection, then try again.')    # 0x8A150107 NO_NETWORK
        '-1978335224' = @('fail', 'the download failed. Check your connection, then try again.')      # 0x8A150008 DOWNLOAD_FAILED
        '-1978335186' = @('fail', 'the download was incomplete. Check your connection, then try again.') # 0x8A15002E
        '-1978335098' = @('fail', 'the download came back empty. Check your connection, then try again.') # 0x8A150086
        '-1978335215' = @('fail', "the download didn't match winget's checksum (the publisher may have just released an update). Try again later.") # 0x8A150011
        '-1978335212' = @('fail', "winget couldn't find it (its catalog may be updating). Try again later.")  # 0x8A150014
        '-1978335230' = @('fail', "your winget is too old for Ronin's install options. Update 'App Installer' from the Microsoft Store, then try again.") # 0x8A150002
        '-1978335174' = @('fail', 'blocked by a policy on this PC (work or school settings).')  # 0x8A15003A
        '-1978334961' = @('fail', 'blocked by a policy on this PC (work or school settings).')  # 0x8A15010F
        '-1978334966' = @('fail', 'restart your PC, then try again.')                     # 0x8A15010A REBOOT_REQUIRED_FOR_INSTALL
        '-1978334964' = @('fail', 'the installer was cancelled.')                         # 0x8A15010C CANCELLED_BY_USER
    }
    $k = "$c"
    if ($map.ContainsKey($k)) {
        return @{ Kind = $map[$k][0]; Reboot = ($k -eq '-1978334967' -or $k -eq '-1978334965'); Text = $map[$k][1] }
    }
    return @{ Kind = 'fail'; Reboot = $false; Text = ("failed (winget code 0x{0:X8}). Check your internet connection, or install it from the publisher's site." -f [int]$c) }
}

# Reads a file another process is still writing (FileShare ReadWrite). '' when it doesn't exist yet.
function Read-SharedText ([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8, $true); return $sr.ReadToEnd() } finally { $fs.Dispose() }
    } catch { return '' }
}

# Runs ONE winget install and returns its exit code ($null = still running when Ronin stopped waiting). Shares
# Ronin's console (-NoNewWindow, like Invoke-RoninProcess) with its output going to a temp file; logs each new
# line of it as it comes, and a "still working" line when it goes quiet for 2 minutes. Keeps the watchdog beat.
function Invoke-WingetInstall ([string]$Exe, [string]$Id, [int]$MaxMinutes = 30) {
    # A fresh pair of files per install: an installer left running after STOP (or the 30-minute limit) could still
    # hold the last pair open, and the next install must not fail to start because of it.
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $out = Join-Path ([IO.Path]::GetTempPath()) "Ronin-winget-$PID.$tag.out.txt"
    $err = Join-Path ([IO.Path]::GetTempPath()) "Ronin-winget-$PID.$tag.err.txt"
    $wargs = "install --id $Id --exact --source winget --silent --no-upgrade --disable-interactivity --accept-package-agreements --accept-source-agreements"
    $p = Start-Process -FilePath $Exe -ArgumentList $wargs -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err -ErrorAction Stop
    $null = $p.Handle   # PS 5.1: without this ExitCode can come back $null
    $t0 = Get-Date; $quietSince = $t0; $nextRead = $t0; $shown = 0; $maxShown = 15; $lastMin = 0
    try {
        while (-not $p.WaitForExit(1000)) {
            $now = Get-Date; $SyncHash.LastBeat = $now
            # 8.1: STOP on the install banner. Stops winget only: an installer it already started is left to finish
            # (killing one halfway can leave the app broken). The caller sees $null + InstallStop and skips the rest.
            if ($SyncHash.InstallStop) { try { $p.Kill() } catch {}; return $null }
            $min = [int][Math]::Floor(($now - $t0).TotalMinutes)
            if ($min -ne $lastMin) { $lastMin = $min; if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('INSTALL_BANNER') } }   # the banner's minute count
            if ($now -ge $nextRead) {
                $nextRead = $now.AddSeconds(2)
                $lines = @(Get-WingetLines (Read-SharedText $out))
                if ($lines.Count -gt $shown) {
                    for ($i = $shown; $i -lt $lines.Count -and $i -lt $maxShown; $i++) { Log "      winget: $($lines[$i])" }
                    $shown = $lines.Count; $quietSince = $now
                    $SyncHash.InstallLine = $lines[$lines.Count - 1]   # the banner's second line: what winget said last
                    if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('INSTALL_BANNER') }
                }
                elseif (($now - $quietSince).TotalMinutes -ge 2) {
                    $quietSince = $now
                    Log ("      still working ({0} min) - installers can take a while. Ronin waits up to $MaxMinutes min." -f [int]($now - $t0).TotalMinutes)
                }
            }
            if (($now - $t0).TotalMinutes -ge $MaxMinutes) { try { $p.Kill() } catch {}; return $null }
        }
        $SyncHash.LastBeat = Get-Date
        $lines = @(Get-WingetLines ((Read-SharedText $out) + "`n" + (Read-SharedText $err)) -Final)
        for ($i = $shown; $i -lt $lines.Count -and $i -lt $maxShown; $i++) { Log "      winget: $($lines[$i])" }
        if ($lines.Count) { $SyncHash.InstallLine = $lines[$lines.Count - 1] }
        return $p.ExitCode
    } finally {
        Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    }
}

# The Install Apps queue: one winget install at a time, the banner kept current, STOP honoured between and during
# installs. Returns the counts for the summary line. ($Sel = objects with Id + Name, from the dialog.)
function Invoke-InstallApps ([string]$Exe, $Sel, [int]$MaxMinutes = 30) {
    $r = @{ Ok = 0; Had = 0; Bad = 0; Skipped = 0; Stopped = $false; StoppedAt = ''; Reboot = $false }
    $list = @($Sel); $n = 0
    foreach ($app in $list) {
        $n++
        if ($SyncHash.InstallStop) { $r.Stopped = $true; $r.Skipped = $list.Count - $n + 1; break }
        if ($SyncHash.Window -and $SyncHash.ProgBar) { $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Value = $n }) }
        if ("$($app.Id)" -cnotmatch '^[A-Za-z0-9][A-Za-z0-9.+_-]*$') { Log "  - Skipped '$($app.Id)' (not a valid package ID)."; $r.Bad++; continue }
        $SyncHash.CurrentOp = "Install $($app.Id) ($n/$($list.Count))"; $SyncHash.LastBeat = Get-Date
        $SyncHash.InstallBannerMsg = ('INSTALLING {0} ({1} OF {2})' -f "$($app.Name)".ToUpperInvariant(), $n, $list.Count)
        $SyncHash.InstallLine = ''; $SyncHash.InstallSince = Get-Date
        if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('INSTALL_BANNER') }
        Log "  - Installing $($app.Name)..."
        try {
            $code = Invoke-WingetInstall $Exe "$($app.Id)" $MaxMinutes
            if ($null -eq $code -and $SyncHash.InstallStop) {
                Log "    -> stopped. If its installer had already started, it may still finish on its own (check Settings > Apps)."
                Write-Diag "INSTALL $($app.Id): stopped by the user" "ENGINE"
                $r.Stopped = $true; $r.StoppedAt = "$($app.Name)"; $r.Skipped = $list.Count - $n; break
            }
            $res = Get-WingetResult $code
            Write-Diag "INSTALL $($app.Id): exit $(if ($null -eq $code) { 'none (still running)' } else { '0x{0:X8}' -f [int]$code }) -> $($res.Kind)" "ENGINE"
            if ($res.Kind -eq 'ok') { $r.Ok++ } elseif ($res.Kind -eq 'had') { $r.Had++ } else { $r.Bad++ }
            if ($res.Reboot) { $r.Reboot = $true }
            Log "    -> $($res.Text)"
        } catch { $r.Bad++; Log "    -> couldn't start winget: $($_.Exception.Message)" }
    }
    return $r
}

# ---------------------------------------------------------------------------------------------------------------
# 8.1 DEBLOAT REMOVE (same laptop report): Bing Search and Get Help logged "FAILED: The system cannot find the path
# specified." The whole removal was ONE try block, so an error in ANY step skipped the "is it still there?" check:
# the app was reported as failed and left out of the removal record (Maintenance > Changes) even when it was gone.
# That message's shape (a bare Windows error, no "Deployment failed") is DISM's, i.e. the step that removes Windows'
# copy for NEW accounts, which runs AFTER the app itself was removed. Now every step has its own try, -AllUsers
# falls back to this account, and only the final check decides. Returns @{ Ok; Note }.
# ---------------------------------------------------------------------------------------------------------------
function Remove-RoninAppx ([string]$Name, $Prov) {
    $errs = New-Object System.Collections.Generic.List[string]
    $pkgs = @(); try { $pkgs = @(Get-AppxPackage -Name $Name -AllUsers -ErrorAction SilentlyContinue) } catch {}
    if ($pkgs.Count -eq 0) { try { $pkgs = @(Get-AppxPackage -Name $Name -ErrorAction SilentlyContinue) } catch {} }
    foreach ($pk in $pkgs) {
        if (-not $pk -or -not $pk.PackageFullName) { continue }
        try { Remove-AppxPackage -Package $pk.PackageFullName -AllUsers -ErrorAction Stop }
        catch {
            $errs.Add((("$($_.Exception.Message)" -replace '\s+', ' ').Trim()))
            # -AllUsers can fail where removing it for this account works (e.g. a package still registered to a
            # deleted account).
            try { Remove-AppxPackage -Package $pk.PackageFullName -ErrorAction Stop } catch { $errs.Add((("$($_.Exception.Message)" -replace '\s+', ' ').Trim())) }
        }
    }
    $provNote = $null
    foreach ($pp in @($Prov)) {
        if (-not $pp -or $pp.DisplayName -ne $Name) { continue }
        try { $null = Remove-AppxProvisionedPackage -Online -PackageName $pp.PackageName -ErrorAction Stop }
        catch { $provNote = (("$($_.Exception.Message)" -replace '\s+', ' ').Trim()) }
    }
    $still = $null
    try { $still = @(Get-AppxPackage -Name $Name -ErrorAction Stop) }
    catch { return @{ Ok = $false; Note = "couldn't check whether it's gone: " + (("$($_.Exception.Message)" -replace '\s+', ' ').Trim()) } }
    if ($still.Count -gt 0 -and $still[0]) {
        $why = if ($errs.Count) { $errs[0] } else { 'Windows kept it (system-protected on this build)' }
        return @{ Ok = $false; Note = $why }
    }
    return @{ Ok = $true; Note = $provNote }
}

function Test-BitLocker { try { $bl = Get-BitLockerVolume -MountPoint "C:" -ErrorAction SilentlyContinue; if ($bl -and $bl.ProtectionStatus -eq "On") { return $true } } catch {}; return $false }

# Is drive C: decrypted? Off = $true (or no BitLocker here), $false, or $null when Windows doesn't say. Vol = the volume or $null.
# ProtectionStatus alone can't tell: a drive can be fully encrypted with protection off (common on new Windows 11 PCs).
function Get-DriveEncryption {
    $vol = $null; $err = $null; $off = $null; $c = $null
    try { $vol = Get-CimInstance -Namespace "root/cimv2/Security/MicrosoftVolumeEncryption" -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'" -ErrorAction Stop; if (-not $vol) { $off = $true } }
    catch {
        # Invalid namespace / class = this Windows has no BitLocker. By number: the message is translated.
        if ("$($_.FullyQualifiedErrorId)" -match '0x8004100e|0x80041010') { $off = $true } else { $err = $_ }
    }
    if ($vol) {
        $c = $vol.ConversionStatus      # filled in by the query itself (Microsoft documents it on the class)
        # 0 decrypted, 3 decrypting, 5 decrypting paused: 3 and 5 count too, because the decryption has been started and only has
        # to finish. 1 encrypted, 2 encrypting, 4 encrypting paused. Compared as text, so a missing value is never taken for 0.
        if ('0', '3', '5' -contains "$c") { $off = $true }
        elseif ('1', '2', '4' -contains "$c") { $off = $false }
        elseif ("$($vol.ProtectionStatus)" -eq '0') { $off = $true }
        elseif ('1', '2' -contains "$($vol.ProtectionStatus)") { $off = $false }
    }
    # Once per run of failures: the watcher keeps polling.
    if ($err -and -not $SyncHash.BdeReadFailed) { Write-DiagException "Drive encryption status" $err }
    if ($SyncHash) { $SyncHash.BdeReadFailed = [bool]$err }
    return [PSCustomObject]@{ Vol = $vol; Off = $off }
}

function Get-GpuRegistryPath ($VendorString) {
    # Expand vendor aliases so callers can pass simple names ("AMD", "NVIDIA", "Intel")
    # while matching against the official ProviderName strings used by drivers
    # (e.g. AMD's official ProviderName is "Advanced Micro Devices, Inc." which doesn't contain "AMD")
    $expandedPattern = switch -Regex ($VendorString) {
        '^AMD$'                  { 'AMD|Advanced Micro Devices|ATI Technologies' }
        '^NVIDIA$'               { 'NVIDIA' }
        '^Intel$'                { 'Intel' }
        '^NVIDIA\|AMD$|^AMD\|NVIDIA$' { 'NVIDIA|AMD|Advanced Micro Devices|ATI Technologies' }
        default                  { $VendorString }
    }
    try {
        $ClassPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
        if (!(Test-Path -LiteralPath $ClassPath)) { return $null }
        $Keys = Get-ChildItem -LiteralPath $ClassPath -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' }
        foreach ($k in $Keys) {
            $Prov = (Get-ItemProperty -LiteralPath $k.PSPath -Name "ProviderName" -ErrorAction SilentlyContinue).ProviderName
            $Desc = (Get-ItemProperty -LiteralPath $k.PSPath -Name "DriverDesc"   -ErrorAction SilentlyContinue).DriverDesc
            if (($Prov -and $Prov -match $expandedPattern) -or ($Desc -and $Desc -match $expandedPattern)) { 
                return $k.PSPath 
            }
        }
    } catch {}
    return $null
}

# Auto Optimize rows this PC has no hardware for (8.1): hidden there and left out of the rank, which they used to cap.
function Get-AutoNotApplicable {
    $na = @()
    if (-not (Get-GpuRegistryPath "AMD")) { $na += 'Game_VariBright' }
    if (-not (Get-Intel-Video-Key)) { $na += 'Game_DPST' }
    return ,$na
}

function Set-AMD-Feature ($FeatureName, $Value) {
    $ok = $false
    try {
        $p = Get-GpuRegistryPath "AMD"
        if ($p) {
            # Use -LiteralPath to safely handle the {GUID} braces in the registry path
            Set-ItemProperty -LiteralPath $p -Name $FeatureName -Value $Value -Type DWord -Force -ErrorAction Stop
            Log "  - AMD Feature $FeatureName = $Value (path: $p)"
        } else {
            Log "  - AMD GPU not detected; skipping $FeatureName"
        }
        $ok = $true
    } catch { Log "  - AMD Feature Error ($FeatureName): $($_.Exception.Message)" }
    if (-not $ok) { $Global:RoninFails++ }
}

# 8.0: these three read through Get-PowerIndex (hex tokens, any display language) instead of
# matching the English "Current AC Power Setting Index" text. Same return values as before.
function Get-CpuBoostMode ($State = "AC") {
    try { $v = Get-PowerIndex sub_processor be337238-0d82-4146-a960-4f3749d470c7; if ($v) { return [int]$v[$State] } } catch {}
    return -1
}

function Get-EPP-Value ($State = "AC") {
    try { $v = Get-PowerIndex sub_processor 36687f9e-e3a5-4dbf-b1dc-15eb381c6863; if ($v) { return [int]$v[$State] } } catch {}
    return 50
}

# Off = 0 on AC and battery. Undo puts back what this PC had; with nothing on record, the Balanced plan's Windows default
# (1 on AC, 2 on battery). Until 8.1 it wrote 2 (maximum saving) for both.
function Set-PCIe-Mode ($EnablePerformance) {
    try {
        $sub = "501a4d13-42af-4429-9fd1-a8218c268e20"
        $setting = "ee12f906-d277-404b-b6da-e5fa1a576df5"
        if ($EnablePerformance) {
            Save-PowerOriginal "Game_PCIe" $sub $setting
            powercfg /setacvalueindex scheme_current $sub $setting 0 | Out-Null
            powercfg /setdcvalueindex scheme_current $sub $setting 0 | Out-Null
            powercfg /setactive scheme_current | Out-Null
            Save-PowerOriginal "Game_PCIe" $sub $setting -Wrote
        } else { Restore-PowerOriginal "Game_PCIe" $sub $setting 1 2 'Both' }
    } catch { Log "PCIe Error: $($_.Exception.Message)" }
}

function Get-PCIe-State {
    try { $v = Get-PowerIndex 501a4d13-42af-4429-9fd1-a8218c268e20 ee12f906-d277-404b-b6da-e5fa1a576df5; if ($v) { return [int]$v.AC } } catch {}
    return -1
}

# --- AV SAFE SENSORS (Standard WMI/CIM Loop) ---
function Update-Sensors {
    try {
        if ($SyncHash.Window.Dispatcher.HasShutdownStarted) { return }
        # Was a WMI Win32_OperatingSystem query (~97 ms + WmiPrvSE load) EVERY SECOND for one label.
        # ComputerInfo reads the same numbers from GlobalMemoryStatusEx in ~0.5 ms.
        if (-not $script:CompInfo) {
            Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
            $script:CompInfo = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
        }
        $ram = "..."
        try {
            $used = $script:CompInfo.TotalPhysicalMemory - $script:CompInfo.AvailablePhysicalMemory
            $ram = "$([Math]::Round($used / 1GB, 1)) GB"
            $SyncHash.SensorRamPct = [Math]::Round(100.0 * $used / $script:CompInfo.TotalPhysicalMemory)   # 8.0: status bar meter
        } catch {}
        # 8.0: publish the values; the UI's mailbox timer writes the labels (engine-made BeginInvoke
        # closures could be lost while the engine was busy).
        $SyncHash.SensorRam = $ram
        $SyncHash.SensorCpu = $script:CpuName
    } catch {}
}

function Update-Tweaks {
    if ($SyncHash.Window.Dispatcher.HasShutdownStarted) { return }
    Log "Auditing System State..."
    $Status = @{} ; $totalActive = 0; $relevantDbSize = 0
    foreach ($k in $RoninDB.Keys) {
        if ($RoninDB[$k].Check) {
            # SlowCheck=$true used to be documentation only - nothing read it, so every post-batch
            # audit re-ran each slow check. Now their results are cached for the session under
            # "audit:<key>". The batch loop drops a key's entry whenever it touches that tweak, and
            # Run System Audit clears the whole cache, so the audit never shows a stale state.
            $ck = "audit:$k"
            if ($RoninDB[$k].SlowCheck -and $SyncHash.SlowCheckCache -and $SyncHash.SlowCheckCache.ContainsKey($ck)) {
                $Status[$k] = $SyncHash.SlowCheckCache[$ck]; continue
            }
            try {
                $Status[$k] = & {
                    $ErrorActionPreference = 'SilentlyContinue'
                    & $RoninDB[$k].Check
                }
            } catch { $Status[$k] = $false }
            if ($RoninDB[$k].SlowCheck -and $SyncHash.SlowCheckCache) { $SyncHash.SlowCheckCache[$ck] = $Status[$k] }
        }
    }

    # Publish the results so the UI thread can use them without running Checks itself
    # (the apply preview, the counters and Reset All's "left alone" count). Plain loop on the engine thread.
    if ($SyncHash.StatusCache) { foreach ($sk in $Status.Keys) { $SyncHash.StatusCache[$sk] = $Status[$sk] } }

    # --- WRITE FULL STATE REPORT ---
    # Persist the on/off state of every tweak so the user can review exactly what is
    # active, inactive, or failing -- the event log shows actions, this shows current state.
    try {
        $rep = New-Object System.Collections.Generic.List[string]
        $rep.Add("=" * 72)
        $rep.Add("  PROJECT RONIN v8.1.0 - SYSTEM STATE REPORT")
        $rep.Add("  Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
        $rep.Add("  Legend: [ON ] active   [off] inactive/default   [SET#] combo-box index")
        $rep.Add("=" * 72)
        $onCount = 0
        foreach ($k in ($Status.Keys | Sort-Object)) {
            $v = $Status[$k]
            if ($v -is [int]) {
                $tag = "SET$v"
                if ($v -ge 1) { $onCount++ }
            } elseif (($v -is [bool] -and $v) -or ("$v" -eq "True")) {
                $tag = "ON "; $onCount++
            } else {
                $tag = "off"
            }
            $rep.Add(("  [{0}] {1}" -f $tag, $k))
        }
        $rep.Add("-" * 72)
        $rep.Add("  Summary: $onCount of $($Status.Count) tweaks active.  Full event log: Ronin.log")
        [System.IO.File]::WriteAllLines($Global:RoninAuditFile, $rep)
        Write-Diag "State report written ($onCount/$($Status.Count) active) -> $Global:RoninAuditFile" "ENGINE"
    } catch { Write-Diag "State report write failed: $($_.Exception.Message)" "ERROR" }

    # Read the cached handheld flag (computed ONCE at startup). NEVER call Get-CimInstance
    # inside the Dispatcher.Invoke below: WMI can stall for seconds, which froze the whole
    # UI thread mid-audit (intermittent "the app froze during audit" bug). Lazy-compute as a
    # null-safe fallback only if the cache was never populated (e.g. direct Update-Tweaks).
    $isHandheld = $SyncHash.IsHandheld
    if ($null -eq $isHandheld) {
        $isHandheld = $false
        try {
            $cimComp = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
            if ($cimComp -and ($cimComp.Model -match "RC71|83[E-G]1|83S|Claw|Jupiter")) { $isHandheld = $true }
        } catch {}
        $SyncHash.IsHandheld = $isHandheld
    }

    $autoNA = Get-AutoNotApplicable   # registry reads: before the Invoke, never inside it (invariant 1)
    $SyncHash.Window.Dispatcher.Invoke([Action]{
        foreach ($k in $Status.Keys) {
            $c = $SyncHash.Window.FindName($k)
            if ($null -ne $c) {
                # Hardware Relevance Check
                $isHardwareRelevant = $true
                if ($k.StartsWith("HH_") -and -not $isHandheld) { $isHardwareRelevant = $false }

                if ($c -is [System.Windows.Controls.CheckBox]) {
                    $c.IsChecked = $Status[$k]
                    # 8.0 Black Ice: the switch style colours the label from IsChecked, so no Foreground here
                    # (a local value would override the style), and the audit clears the "queued" mark.
                    $c.Tag = $null
                    if ($Status[$k] -and $isHardwareRelevant) { $totalActive++ }

                    # DENOMINATOR: Only count CheckBoxes in the "Total" possible score
                    if ($isHardwareRelevant) { $relevantDbSize++ }
                }
                elseif ($c -is [System.Windows.Controls.ComboBox]) {
                    # Update UI position but EXCLUDE from points math entirely.
                    # Guarded: Status value must be a non-null integer and within the ComboBox range.
                    try {
                        $sval = $Status[$k]
                        if ($null -ne $sval -and $sval -is [int] -and $sval -ge 0 -and $sval -lt $c.Items.Count) {
                            $c.SelectedIndex = $sval
                        }
                    } catch {}
                }
            }
        }
        
        # UI Profile Sync
        foreach ($sysKey in $AutoMap.Keys) {
            $autoC = $SyncHash.Window.FindName($AutoMap[$sysKey])
            if ($null -ne $autoC) {
                $autoC.IsChecked = $Status[$sysKey]; $autoC.Tag = $null
                if ($autoNA -contains $sysKey) { $autoC.Visibility = 'Collapsed' } else { $autoC.Visibility = 'Visible' }
            }
        }

        # --- Final Rank Math (weighted, recommended-set based) ---
        # The old math was "active toggles / ALL hardware-relevant toggles", which (a) made
        # 100% impossible without enabling every expert/optional toggle, (b) ignored combo-box
        # tweaks entirely, and (c) rewarded enabling optional features (WSL/Hyper-V) as if they
        # were optimizations. Instead we score against the curated Auto-Optimize set ($AutoMap),
        # weighted by real impact. 100% = "the recommended profile is fully applied".
        $RankWeights = @{
            'Priv_Tele'=3; 'Sys_Recall'=3; 'Game_HAGS'=3; 'Sys_VisualFX'=2; 'Priv_Copilot'=2;
            'Priv_AdID'=2; 'Priv_ActivityUpload'=2; 'Sys_StartAds'=2; 'Game_GameMode'=2;
            'Priv_ConsumerFeatures'=2; 'Sys_CpuOpt'=2; 'Sys_DeviceInstall'=2
        }
        $earned = 0.0; $possible = 0.0
        foreach ($sysKey in $AutoMap.Keys) {
            if (-not $RoninDB.ContainsKey($sysKey)) { continue }
            if ($AutoOptional -contains $sysKey -or $autoNA -contains $sysKey) { continue }   # 8.1: the user's own call / no such hardware
            if ($sysKey.StartsWith("HH_") -and -not $isHandheld) { continue }   # skip handheld tweaks on desktops
            $w = if ($RankWeights.ContainsKey($sysKey)) { $RankWeights[$sysKey] } else { 1 }
            $possible += $w
            $sv = $Status[$sysKey]
            if (($sv -is [bool] -and $sv) -or ("$sv" -eq "True") -or ($sv -is [int] -and $sv -ge 1)) { $earned += $w }
        }
        $percent = if ($possible -gt 0) { [Math]::Min(100, ($earned / $possible) * 100) } else { 0 }
        $SyncHash.HealthBar.Value = $percent

        # 8.0 Black Ice: the card shows the tier big and the score + verdict small; the UI paints the hex badge
        # and the C/B/A/S ladder from these fields (mailbox 'RANK', queued after this Invoke).
        $tier = if ($percent -ge 80) { 'S' } elseif ($percent -ge 60) { 'A' } elseif ($percent -ge 35) { 'B' } else { 'C' }
        $verdict = if ($tier -eq 'S') { 'FULLY OPTIMIZED' } elseif ($tier -eq 'A') { 'WELL TUNED' } elseif ($tier -eq 'B') { 'PARTLY TUNED' } else { 'UNOPTIMIZED' }
        $SyncHash.HealthRank.Text = "$tier-TIER"
        $SyncHash.RankTier = $tier
        $SyncHash.RankNote = "$([int][Math]::Round($percent))/100 $verdict"

        $tabs = $SyncHash.Window.FindName("MainTabs")
        if ($tabs) { $tabs.IsEnabled = $true; $tabs.Opacity = 1.0 }

    }, [System.Windows.Threading.DispatcherPriority]::ContextIdle)

    # 8.0 Black Ice: the rank card and the per-tab counts are painted by the UI from the fields above.
    try { if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('RANK'); $SyncHash.UiRequests.Enqueue('COUNTS') } } catch {}
    Log "System Audit Complete."
}

# 8.0.1: the Claw's log said "Restore point skipped: This command cannot be run due to the following error: the
# service cannot be started because it is disabled..." - Windows' words for "you turned System Restore off" (its
# Disable System Restore tweak was applied). Say that plainly; otherwise give the likely reason plus Windows' own
# (clipped) words. $SrDisabled = Ronin's DisableSR value (or the policy) is 1.
function Get-RestoreSkipMessage ($WinError, $SrDisabled) {
    $tail = 'Continuing - every tweak is still individually reversible.'
    if ($SrDisabled) { return "Restore point skipped: System Restore is turned off on this PC ('Disable System Restore' in System Core is on). $tail" }
    $w = ("$WinError" -replace '\s+', ' ').Trim()
    if ($w.Length -gt 200) { $w = $w.Substring(0, 197) + '...' }
    if (-not $w) { $w = 'no reason given' }
    return "Restore point skipped: Windows could not create one - System Protection is probably off for drive $env:SystemDrive (Windows said: $w). $tail"
}

function New-RoninRestorePoint ($Description, $TimeoutSec = 90) {
    # Creates a System Restore point WITHOUT ever blocking the app indefinitely.
    # Checkpoint-Computer relies on Windows VSS / System Protection, which can hang for
    # a very long time (or is disabled) on some machines -- which previously froze the
    # entire apply on "Creating System Restore Point..." for 30+ minutes. We run it on a
    # throwaway runspace and wait at most $TimeoutSec; if it doesn't finish we log it and
    # move on. Tweaks remain individually reversible via Ronin's own per-tweak snapshots.
    try {
        $rpPs = [PowerShell]::Create()
        [void]$rpPs.AddScript({
            param($desc)
            # Windows allows ONE restore point per 24 h by default (SystemRestorePointCreationFrequency).
            # Inside that window Checkpoint-Computer only WARNS and creates nothing - which used to be
            # logged as "Restore point created." So count real restore points before and after.
            try {
                $before = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue)
                Checkpoint-Computer -Description $desc -RestorePointType "MODIFY_SETTINGS" -ErrorAction Stop -WarningAction SilentlyContinue
                $after = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue)
                if ($after.Count -gt $before.Count) { "OK" }
                else {
                    $last = $after | Sort-Object SequenceNumber | Select-Object -Last 1
                    $when = if ($last) { try { ([Management.ManagementDateTimeConverter]::ToDateTime($last.CreationTime)).ToString('yyyy-MM-dd HH:mm') } catch { "earlier today" } } else { "earlier today" }
                    "THROTTLED:$when"
                }
            }
            catch { "ERR:$($_.Exception.Message)" }
        }).AddArgument($Description)
        $h = $rpPs.BeginInvoke()
        if ($h.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($TimeoutSec))) {
            $res = "$($rpPs.EndInvoke($h))"
            $rpPs.Dispose()
            if ($res -like "ERR:*") {
                $srOff = $false
                foreach ($k in @('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore', 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore')) {
                    try { if ("$((Get-ItemProperty -Path $k -Name DisableSR -ErrorAction Stop).DisableSR)" -eq '1') { $srOff = $true } } catch {}
                }
                Log (Get-RestoreSkipMessage $res.Substring(4) $srOff)
                return $false
            }
            if ($res -like "THROTTLED:*") {
                Log "No new restore point: Windows allows one per 24 hours, and the most recent is from $($res.Substring(10)). Continuing - every tweak is individually reversible."
                return $false
            }
            Log "Restore point created."
            return $true
        } else {
            # Timed out: VSS / System Protection is stuck or busy. Do NOT block the apply.
            # (We intentionally don't Dispose the stuck runspace -- that would block too.)
            Log "Restore point is taking too long (Windows System Protection / VSS looks busy or disabled). Skipping it and continuing - every tweak is still individually reversible from within Ronin."
            return $false
        }
    } catch {
        Log "Restore point error: $($_.Exception.Message). Continuing."
        try { Write-DiagException "New-RoninRestorePoint" $_ } catch {}
        return $false
    }
}

# =====================================================================================================
# 8.1 HARDWARE - read-only facts and setup checks for the Hardware tab, plus the drive-health check at launch.
# Design: _mockups/hardware/DESIGN.md. Three layers:
#   Get-HwScanScript   raw reads, run in a THROWAWAY runspace. Invoke-HwCollect waits with a budget and keeps the
#                      watchdog beat, so a hung WMI provider (storage WMI on a dying disk is the classic) costs the
#                      budget, never the engine. Numeric enums and registry values only: no localized text is parsed.
#   ConvertTo-HwReport pure: raw -> cards + checks. Unit-tested with fixtures (test-81.ps1).
#   the UI             paints $SyncHash.HwReport when the mailbox says 'HW' (src/Ronin.ps1, Show-HwReport).
# Accuracy rule: a missing reading is shown as missing, never guessed; a verdict needs a reading it can stand on.
# Nothing here writes anything, and no serial number, device instance id, PC name or username reaches the report.
# =====================================================================================================
function Get-HwScanScript {
    return @'
param($o, [string[]]$Only)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US') } catch {}   # like the engine
function Sec ([string]$Name, [scriptblock]$Body) {
    if ($Only -and $Only -notcontains $Name) { return }
    $o.Current = $Name
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $o[$Name] = & $Body } catch { $o["err.$Name"] = "$($_.Exception.Message)" }
    $o["ms.$Name"] = [int]$sw.ElapsedMilliseconds
}
$stor = 'root\Microsoft\Windows\Storage'

Sec 'system' {
    $b = Get-CimInstance Win32_BaseBoard; $i = Get-CimInstance Win32_BIOS; $c = Get-CimInstance Win32_ComputerSystem; $os = Get-CimInstance Win32_OperatingSystem
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $ch = @(); try { foreach ($e in @(Get-CimInstance Win32_SystemEnclosure)) { $ch += @($e.ChassisTypes) } } catch {}
    @{ BoardMaker = "$($b.Manufacturer)"; Board = "$($b.Product)"; BiosVer = "$($i.SMBIOSBIOSVersion)"; BiosDate = $i.ReleaseDate; Chassis = @(foreach ($c in $ch) { [int]$c })
       Maker = "$($c.Manufacturer)"; Model = "$($c.Model)"; PCSystemType = [int]$c.PCSystemType; TotalRam = [double]$c.TotalPhysicalMemory
       OsCaption = "$($os.Caption)"; LastBoot = $os.LastBootUpTime; DisplayVersion = "$($cv.DisplayVersion)"; Build = "$($cv.CurrentBuild)"; UBR = "$($cv.UBR)" }
}
Sec 'disks' {
    $dd = @(Get-CimInstance Win32_DiskDrive)
    ,@(foreach ($d in @(Get-CimInstance -Namespace $stor -ClassName MSFT_PhysicalDisk)) {
        $pnp = ''; foreach ($x in $dd) { if ("$($x.Index)" -eq "$($d.DeviceId)") { $pnp = "$($x.PNPDeviceID)" } }
        @{ Id = "$($d.DeviceId)"; Name = "$($d.FriendlyName)".Trim(); Media = [int]$d.MediaType; Bus = [int]$d.BusType; Health = [int]$d.HealthStatus
           Size = [double]$d.Size; Fw = "$($d.FirmwareVersion)".Trim(); Pnp = $pnp }
    })
}
Sec 'volumes' {
    $parts = @(Get-CimInstance -Namespace $stor -ClassName MSFT_Partition)
    @{ Parts = @(foreach ($p in $parts) { $l = [int][char]$p.DriveLetter; if ($l -ge 65 -and $l -le 90) { @{ Disk = "$($p.DiskNumber)"; Letter = "$([char]$l)" } } })
       Vols = @(foreach ($v in @(Get-CimInstance Win32_LogicalDisk)) { @{ Letter = "$($v.DeviceID)".TrimEnd(':'); Size = [double]$v.Size; Free = [double]$v.FreeSpace } })
       SysDrive = "$env:SystemDrive".TrimEnd(':') }
}
Sec 'predict' {
    ,@(foreach ($p in @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus)) { @{ Inst = "$($p.InstanceName)"; Fail = [bool]$p.PredictFailure } })
}
Sec 'reliability' {
    $r = @{}
    foreach ($d in @(Get-CimInstance -Namespace $stor -ClassName MSFT_PhysicalDisk)) {
        try {
            $c = @(Get-StorageReliabilityCounter -PhysicalDisk $d)[0]
            if ($c) { $r["$($d.DeviceId)"] = @{ Temp = $c.Temperature; TempMax = $c.TemperatureMax; Wear = $c.Wear; Hours = $c.PowerOnHours; ReadUnc = $c.ReadErrorsUncorrected; WriteUnc = $c.WriteErrorsUncorrected } }
        } catch {}
    }
    $r
}
Sec 'cpu' {
    ,@(foreach ($p in @(Get-CimInstance Win32_Processor)) {
        @{ Name = "$($p.Name)".Trim(); Maker = "$($p.Manufacturer)"; Cores = [int]$p.NumberOfCores; Threads = [int]$p.NumberOfLogicalProcessors
           MaxMHz = [int]$p.MaxClockSpeed; L2KB = [int]$p.L2CacheSize; L3KB = [int]$p.L3CacheSize; Socket = "$($p.SocketDesignation)" }
    })
}
Sec 'memory' {
    $slots = 0; foreach ($a in @(Get-CimInstance Win32_PhysicalMemoryArray)) { if ([int]$a.Use -eq 3) { $slots += [int]$a.MemoryDevices } }
    @{ Slots = $slots
       Sticks = @(foreach ($m in @(Get-CimInstance Win32_PhysicalMemory)) {
           @{ Bank = "$($m.BankLabel)"; Loc = "$($m.DeviceLocator)"; Bytes = [double]$m.Capacity; Speed = [int]$m.Speed; Conf = [int]$m.ConfiguredClockSpeed
              Maker = "$($m.Manufacturer)".Trim(); Part = "$($m.PartNumber)".Trim(); Type = [int]$m.SMBIOSMemoryType; Form = [int]$m.FormFactor } }) }
}
Sec 'gpus' {
    $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $regs = @(foreach ($k in @(Get-ChildItem $cls -ErrorAction SilentlyContinue)) {
        if ($k.PSChildName -notmatch '^\d{4}$') { continue }
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue; if (-not $p -or -not $p.MatchingDeviceId) { continue }
        $mem = $p.'HardwareInformation.qwMemorySize'; if ($null -eq $mem -and $p.'HardwareInformation.MemorySize' -is [int]) { $mem = $p.'HardwareInformation.MemorySize' }
        @{ Match = "$($p.MatchingDeviceId)"; Mem = $mem; Radeon = "$($p.RadeonSoftwareVersion)" }
    })
    ,@(foreach ($v in @(Get-CimInstance Win32_VideoController)) {
        $pnp = "$($v.PNPDeviceID)"; $mem = $null; $rad = ''
        foreach ($r in $regs) { if ($r.Match -and $pnp -like "$($r.Match)*" -and $null -ne $r.Mem) { $mem = [double]$r.Mem; $rad = $r.Radeon; break } }
        @{ Name = "$($v.Name)".Trim(); Driver = "$($v.DriverVersion)"; DriverDate = $v.DriverDate; CurHz = [int]$v.CurrentRefreshRate; MaxHz = [int]$v.MaxRefreshRate
           W = [int]$v.CurrentHorizontalResolution; H = [int]$v.CurrentVerticalResolution; Pnp = $pnp; Err = [int]$v.ConfigManagerErrorCode; Vram = $mem; Radeon = $rad }
    })
}
Sec 'monitors' {
    $con = @(); try { $con = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorConnectionParams) } catch {}
    ,@(foreach ($m in @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID)) {
        $tech = $null; foreach ($c in $con) { if ($c.InstanceName -eq $m.InstanceName) { $tech = [long]$c.VideoOutputTechnology } }
        @{ Name = (-join @(foreach ($ch in @($m.UserFriendlyName)) { if ($ch) { [char]$ch } })).Trim()
           Maker = (-join @(foreach ($ch in @($m.ManufacturerName)) { if ($ch) { [char]$ch } })).Trim(); Active = [bool]$m.Active; Tech = $tech }
    })
}
Sec 'net' {
    ,@(foreach ($a in @(Get-CimInstance -Namespace root\StandardCimv2 -ClassName MSFT_NetAdapter)) {
        if (-not $a.HardwareInterface -or $a.Virtual) { continue }
        @{ Desc = "$($a.InterfaceDescription)"; Medium = [int]$a.NdisPhysicalMedium; Conn = [int]$a.MediaConnectState; Speed = [double]$a.Speed }
    })
}
Sec 'security' {
    $sb = $null; try { $sb = [int](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction Stop).UEFISecureBootEnabled } catch {}
    $tpm = 'none'
    foreach ($d in @(Get-PnpDevice -Class SecurityDevices -PresentOnly -ErrorAction SilentlyContinue)) {
        $ids = (@($d.HardwareID) + @($d.CompatibleID)) -join ' '
        if ($ids -match 'MSFT0101') { if ("$($d.Status)" -eq 'OK') { $tpm = '2.0' } elseif ($tpm -ne '2.0') { $tpm = '2.0-error' } }
        elseif ($ids -match 'PNP0C31' -and $tpm -eq 'none') { $tpm = '1.2' }
    }
    $hvci = $null
    try { $dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard; $hvci = (@($dg.SecurityServicesRunning) -contains 2) } catch {}
    @{ SecureBoot = $sb; Tpm = $tpm; Hvci = $hvci }
}
Sec 'battery' {
    $b = @(Get-CimInstance Win32_Battery)
    if (-not $b.Count) { return @{ Present = $false } }
    $design = 0; $full = 0; $cyc = 0
    try { foreach ($x in @(Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData)) { $design += [double]$x.DesignedCapacity } } catch {}
    try { foreach ($x in @(Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity)) { $full += [double]$x.FullChargedCapacity } } catch {}
    try { foreach ($x in @(Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount)) { $cyc += [int]$x.CycleCount } } catch {}
    @{ Present = $true; Charge = [int]$b[0].EstimatedChargeRemaining; Status = [int]$b[0].BatteryStatus; Design = $design; Full = $full; Cycles = $cyc }
}
Sec 'trim' {
    $v = $null; try { $v = [int](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name DisableDeleteNotification -ErrorAction Stop).DisableDeleteNotification } catch {}
    @{ Ntfs = $v }
}
Sec 'nvmelink' {
    # ONE device per Get-PnpDeviceProperty call. Asked about several at once it intermittently returns the FIRST
    # device's answer for all of them (measured 2026-11-22: 2 of 4 cold runs gave both NVMe drives the same parent).
    # Several KEYS for one device per call is fine.
    $r = @{}
    foreach ($d in @($o.disks)) {
        if ($d.Bus -ne 17 -or -not $d.Pnp) { continue }
        try {
            $parent = "$((Get-PnpDeviceProperty -InstanceId $d.Pnp -KeyName 'DEVPKEY_Device_Parent').Data)"
            if (-not $parent) { continue }
            $h = @{}; $compat = ''
            foreach ($p in @(Get-PnpDeviceProperty -InstanceId $parent -KeyName 'DEVPKEY_Device_CompatibleIds', 'DEVPKEY_PciDevice_CurrentLinkSpeed', 'DEVPKEY_PciDevice_CurrentLinkWidth', 'DEVPKEY_PciDevice_MaxLinkSpeed', 'DEVPKEY_PciDevice_MaxLinkWidth')) {
                if ("$($p.InstanceId)" -ne $parent) { continue }   # belt and braces: only this device's answers
                if ($p.KeyName -eq 'DEVPKEY_Device_CompatibleIds') { $compat = (@($p.Data) -join ' ') }
                elseif ($null -ne $p.Data) { $h[($p.KeyName -replace '^DEVPKEY_PciDevice_', '')] = [int]$p.Data }
            }
            # Only a real NVMe controller (class code 01 08 02). Behind Intel RST / VMD the parent is the RAID
            # controller, whose link says nothing about the drive.
            if ($compat -match 'CC_010802') { $r[$d.Id] = $h }
        } catch {}
    }
    $r
}
Sec 'gpulink' {
    $r = @{}
    foreach ($g in @($o.gpus)) {
        if ($g.Pnp -notlike 'PCI\*') { continue }
        try {
            $h = @{}
            foreach ($p in @(Get-PnpDeviceProperty -InstanceId $g.Pnp -KeyName 'DEVPKEY_PciDevice_CurrentLinkSpeed', 'DEVPKEY_PciDevice_CurrentLinkWidth', 'DEVPKEY_PciDevice_MaxLinkSpeed', 'DEVPKEY_PciDevice_MaxLinkWidth')) {
                if ("$($p.InstanceId)" -ne $g.Pnp) { continue }
                if ($null -ne $p.Data) { $h[($p.KeyName -replace '^DEVPKEY_PciDevice_', '')] = [int]$p.Data }
            }
            $r[$g.Pnp] = $h
        } catch {}
    }
    $r
}
Sec 'nvsmi' {
    $exe = "$env:SystemRoot\System32\nvidia-smi.exe"
    if (-not (Test-Path $exe)) { return $null }
    # Ships with NVIDIA's driver. Runs in Ronin's own (minimised) console, never a hidden window; 8 s cap.
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, '--query-gpu=name,temperature.gpu,power.draw,memory.used,memory.total --format=csv,noheader,nounits'
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $task = $p.StandardOutput.ReadToEndAsync(); [void]$p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(8000)) { try { $p.Kill() } catch {}; throw 'nvidia-smi did not answer within 8 s' }
    ,@(foreach ($l in @("$($task.Result)" -split "`r?`n")) {
        $f = @($l -split ','); if ($f.Count -lt 5) { continue }
        @{ Name = $f[0].Trim(); Temp = $f[1].Trim(); Power = $f[2].Trim(); MemUsed = $f[3].Trim(); MemTotal = $f[4].Trim() }
    })
}
$o.Current = ''
$o.Done = $true
'@
}

# Runs the collector (all sections, or -Only these) in its own runspace and waits at most $BudgetSec, keeping the
# engine's watchdog beat and showing the section in CurrentOp. Returns a plain copy of what was read; on a timeout the
# stuck runspace is left behind on purpose (disposing it would block exactly like the hang it is stuck in).
function Invoke-HwCollect ([string[]]$Only, [int]$BudgetSec = 45) {
    $o = [hashtable]::Synchronized(@{})
    $t0 = Get-Date
    # At most ONE abandoned read at a time: RESCAN pressed again and again on a PC whose storage WMI hangs would
    # otherwise leave a stuck thread behind each time.
    if ($script:HwStuckScan -and -not $script:HwStuckScan.IsCompleted) {
        return @{ 'err.script' = 'An earlier hardware read is still stuck inside Windows. Restart Ronin to scan again.'; TimedOut = 'an earlier scan'; Seconds = 0 }
    }
    $script:HwStuckScan = $null
    try {
        $ps = [PowerShell]::Create()
        [void]$ps.AddScript((Get-HwScanScript)).AddArgument($o).AddArgument($Only)
        $h = $ps.BeginInvoke()
        while (-not $h.IsCompleted) {
            $SyncHash.LastBeat = Get-Date
            if ($o.Current) { $SyncHash.CurrentOp = "Hardware scan: $($o.Current)" }
            if (((Get-Date) - $t0).TotalSeconds -ge $BudgetSec) { $o['TimedOut'] = "$($o.Current)"; $script:HwStuckScan = $h; break }
            Start-Sleep -Milliseconds 150
        }
        if ($h.IsCompleted) { try { [void]$ps.EndInvoke($h) } catch { $o['err.script'] = "$($_.Exception.Message)" }; $ps.Dispose() }
    } catch { $o['err.script'] = "$($_.Exception.Message)" }
    $snap = @{}
    [System.Threading.Monitor]::Enter($o.SyncRoot)
    try { foreach ($k in @($o.Keys)) { $snap[$k] = $o[$k] } } finally { [System.Threading.Monitor]::Exit($o.SyncRoot) }
    $snap['Seconds'] = [Math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    return $snap
}

# ---------- formatting helpers (pure) ----------
function Format-HwSize ([double]$Bytes) {
    # Binary units, like Explorer, so "887 GB free" matches what the user sees there.
    $ic = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -le 0) { return '--' }
    $tb = $Bytes / 1TB; $gb = $Bytes / 1GB
    if ($tb -ge 1) { return ($tb.ToString('0.00', $ic) + ' TB') }
    if ($gb -ge 100) { return ($gb.ToString('0', $ic) + ' GB') }
    if ($gb -ge 1) { return ($gb.ToString('0.0', $ic) + ' GB') }
    return (($Bytes / 1MB).ToString('0', $ic) + ' MB')
}
function Format-HwCapacity ([double]$Bytes) {
    # The size on the box (decimal): a "2 TB" SSD has 2,000,398,934,016 bytes.
    $ic = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -le 0) { return '--' }
    $gb = $Bytes / 1e9
    if ($gb -ge 1000) { $t = [Math]::Round($gb / 1000, 1); return ($t.ToString('0.#', $ic) + ' TB') }
    return ([Math]::Round($gb).ToString('0', $ic) + ' GB')
}
function Format-HwAge ($From, [datetime]$Now) {
    if (-not ($From -is [datetime])) { return '' }
    $d = ($Now - $From).TotalDays
    if ($d -lt 1) { return 'TODAY' }
    if ($d -lt 14) { $n = [int][Math]::Floor($d); return "$n DAY$(if ($n -ne 1) { 'S' })" }
    if ($d -lt 61) { return "$([int][Math]::Floor($d / 7)) WEEKS" }
    if ($d -lt 730) { $n = [int][Math]::Floor($d / 30.44); return "$n MONTH$(if ($n -ne 1) { 'S' })" }
    $n = [int][Math]::Floor($d / 365.25); return "$n YEAR$(if ($n -ne 1) { 'S' })"
}
function Get-HwShortMaker ([string]$Maker) {
    $m = "$Maker".Trim()
    switch -Regex ($m) {
        '^Micro-Star' { return 'MSI' }
        '^ASUSTeK|^ASUS' { return 'ASUS' }
        '^Gigabyte' { return 'Gigabyte' }
        '^ASRock' { return 'ASRock' }
        '^LENOVO$' { return 'Lenovo' }
        '^Dell' { return 'Dell' }
        '^(HP|Hewlett)' { return 'HP' }
        '^Microsoft' { return 'Microsoft' }
    }
    return (($m -replace ',?\s+(Co\.,?\s*Ltd\.?|Inc\.?|Corporation|Corp\.?|Limited|GmbH)$', '').Trim())
}
function Test-HwJunk ([string]$S) {
    # SMBIOS placeholders some boards ship with.
    return (-not "$S".Trim() -or "$S" -match '(?i)^(To Be Filled|System Product Name|System manufacturer|Default string|Not Applicable|O\.?E\.?M|None|Base Board Product Name)')
}
# Memory: brand + rated speed from the part number, ONLY for brands with a documented naming scheme. Jedec = the
# brand sells plain JEDEC modules, whose own SMBIOS speed IS the rated speed. Anything else: Rated 0 (no verdict).
function Get-HwMemRated ([string]$Part) {
    $p = "$Part".Trim().ToUpperInvariant()
    $r = @{ Brand = ''; Rated = 0; Jedec = $false }
    if (-not $p) { return $r }
    if ($p -cmatch '^F[345]-(\d{4})') { $r.Brand = 'G.Skill'; $r.Rated = [int]$Matches[1] }
    elseif ($p -cmatch '^CM[A-Z0-9]*?X[45]M\d[A-Z]?(\d{4})') { $r.Brand = 'Corsair'; $r.Rated = [int]$Matches[1] }
    elseif ($p -cmatch '^(?:KF|HX)[45](\d{2})C') { $r.Brand = 'Kingston'; $r.Rated = [int]$Matches[1] * 100 }
    elseif ($p -cmatch '^KHX(\d{4})C') { $r.Brand = 'Kingston'; $r.Rated = [int]$Matches[1] }
    elseif ($p -cmatch '^KVR\d') { $r.Brand = 'Kingston'; $r.Jedec = $true }
    elseif ($p -cmatch '^BL\d*K?\d+G(\d{2})C') { $r.Brand = 'Crucial'; $r.Rated = [int]$Matches[1] * 100 }
    elseif ($p -cmatch '^(?:CT|CP)\d') { $r.Brand = 'Crucial'; $r.Jedec = $true }
    elseif ($p -cmatch '^PV[A-Z]*\d{1,3}G(\d{3})C') { $r.Brand = 'Patriot'; $r.Rated = [int]$Matches[1] * 10 }
    elseif ($p -cmatch '^AX[45]U(\d{4})') { $r.Brand = 'ADATA'; $r.Rated = [int]$Matches[1] }
    elseif ($p -cmatch '^(?:TF|TED|TT|FF|TLZ|TPD)\w*?D[45]\d{1,3}G(\d{4})HC') { $r.Brand = 'TeamGroup'; $r.Rated = [int]$Matches[1] }
    elseif ($p -cmatch '^M[34]\d{2}[A-Z]\d') { $r.Brand = 'Samsung'; $r.Jedec = $true }
    elseif ($p -cmatch '^HM[A-Z]') { $r.Brand = 'SK hynix'; $r.Jedec = $true }
    elseif ($p -cmatch '^MT[A-Z0-9]') { $r.Brand = 'Micron'; $r.Jedec = $true }
    return $r
}
# Which memory channel a stick sits in, from its SMBIOS labels; $null when they don't say.
function Get-HwMemChannel ([string]$Bank, [string]$Loc) {
    if ("$Loc" -match '(?i)Controller\s*(\d+)\W*Channel\s*([A-H])\b') { return "$($Matches[1])$($Matches[2].ToUpperInvariant())" }
    if ("$Bank" -match '(?i)\bChannel\s*([A-H])\b') { return $Matches[1].ToUpperInvariant() }
    if ("$Loc" -match '(?i)\bChannel\s*([A-H])\b') { return $Matches[1].ToUpperInvariant() }
    if ("$Loc" -match '(?i)^\s*(?:DIMM|SODIMM)?[\s_-]*([A-H])[\s_-]?\d\s*$') { return $Matches[1].ToUpperInvariant() }
    return $null
}
# A short slot name ("A2") from a stick's locator, or ''.
function Get-HwSlotName ([string]$Loc) {
    if ("$Loc" -match '(?i)Channel\s*([A-H])\W*DIMM\s*(\d)\s*$') { return "$($Matches[1].ToUpperInvariant())$($Matches[2])" }
    if ("$Loc" -match '(?i)^\s*(?:DIMM|SODIMM)?[\s_-]*([A-H])[\s_-]?(\d)\s*$') { return "$($Matches[1].ToUpperInvariant())$($Matches[2])" }
    return ''
}
function Get-HwGpuKind ([string]$Name, [string]$Pnp) {
    if ("$Name" -match '(?i)Microsoft Basic (Display|Render)|Microsoft Remote Display') { return 'basic' }
    if ("$Pnp" -notmatch '(?i)^PCI\\') { return 'virtual' }
    if ("$Pnp" -match '(?i)VEN_10DE') { return 'discrete' }
    if ("$Pnp" -match '(?i)VEN_1002' -and "$Name" -match '(?i)\bRX\s?\d|Radeon Pro|FirePro|Radeon VII|Instinct') { return 'discrete' }
    if ("$Pnp" -match '(?i)VEN_8086' -and "$Name" -match '(?i)\bArc(\(TM\))?\s+[AB]\d{3}\b') { return 'discrete' }
    if ("$Pnp" -match '(?i)VEN_(1002|8086)') { return 'integrated' }
    if ("$Pnp" -match '(?i)VEN_1414') { return 'virtual' }
    return 'discrete'
}
# NVIDIA's public driver number is the last five digits of Windows' version: 32.0.16.2124 -> 621.24.
function Get-HwDriverLabel ($Gpu) {
    $v = "$($Gpu.Driver)"
    if ("$($Gpu.Pnp)" -match '(?i)VEN_10DE') { $d = $v -replace '\D', ''; if ($d.Length -ge 5) { return "$($d.Substring($d.Length - 5, 3)).$($d.Substring($d.Length - 2))" } }
    if ("$($Gpu.Radeon)") { return "$($Gpu.Radeon)" }
    return $v
}
function Get-HwMonitorMaker ([string]$Code) {
    $map = @{ DEL = 'Dell'; SAM = 'Samsung'; GSM = 'LG'; ACR = 'Acer'; AUS = 'ASUS'; MSI = 'MSI'; BNQ = 'BenQ'; AOC = 'AOC'; HWP = 'HP'; HPN = 'HP'
              LEN = 'Lenovo'; GBT = 'Gigabyte'; VSC = 'ViewSonic'; PHL = 'Philips'; SNY = 'Sony'; AOR = 'Alienware'; XMI = 'Xiaomi'; HKC = 'HKC'; KTC = 'KTC' }
    $c = "$Code".Trim().ToUpperInvariant()
    if ($map.ContainsKey($c)) { return $map[$c] }
    return ''
}
# Disk number -> its drive letters, system drive first.
function Get-HwDiskLetters ($Raw) {
    $r = @{}
    $v = $Raw['volumes']; if (-not $v) { return $r }
    foreach ($p in @($v.Parts)) { if (-not $p) { continue }; if (-not $r.ContainsKey("$($p.Disk)")) { $r["$($p.Disk)"] = New-Object System.Collections.ArrayList }; [void]$r["$($p.Disk)"].Add("$($p.Letter)") }
    foreach ($k in @($r.Keys)) {
        $sorted = @(foreach ($l in @($r[$k])) { $l }) | Sort-Object { if ($_ -eq $v.SysDrive) { '0' } else { "1$_" } }
        $r[$k] = @($sorted)
    }
    return $r
}
# The physical disks worth showing (no virtual / file-backed disks, nothing with size 0).
function Get-HwRealDisks ($Raw) {
    return @(foreach ($d in @($Raw['disks'])) { if ($d -and $d.Bus -ne 14 -and $d.Bus -ne 15 -and $d.Size -gt 0) { $d } })
}
# A disk's SMART failure-prediction entry, matched by its device instance path (the WMI instance name is that path
# + "_0"), or $null when SMART wasn't read for it (not elevated, or a drive/driver that doesn't report it).
function Get-HwPredictEntry ($Raw, $Disk) {
    foreach ($p in @($Raw['predict'])) { if ($p -and $Disk.Pnp -and (($p.Inst -replace '_\d+$', '') -ieq $Disk.Pnp)) { return $p } }
    return $null
}
function Test-HwPredicted ($Raw, $Disk) {
    $p = Get-HwPredictEntry $Raw $Disk
    return [bool]($p -and $p.Fail)
}
# Drives that say they're failing: HealthStatus Unhealthy, or SMART predicts failure. Used by the launch banner AND
# the tab, so both always agree. A predicted failure no disk could be matched to still counts (Letter '?').
function Get-HwDriveAlerts ($Raw) {
    $out = New-Object System.Collections.ArrayList
    $letters = Get-HwDiskLetters $Raw
    $matched = 0
    foreach ($d in @(Get-HwRealDisks $Raw)) {
        $pred = Test-HwPredicted $Raw $d
        if ($pred) { $matched++ }
        if ($d.Health -eq 2 -or $pred) {
            $l = if ($letters.ContainsKey($d.Id)) { "$(@($letters[$d.Id])[0]):" } else { '' }
            [void]$out.Add(@{ Id = $d.Id; Letter = $l; Name = $d.Name; Why = $(if ($pred) { 'SMART predicts failure' } else { 'Windows reports it unhealthy' }) })
        }
    }
    $fails = @(foreach ($p in @($Raw['predict'])) { if ($p -and $p.Fail) { $p } })
    if ($fails.Count -gt $matched) { [void]$out.Add(@{ Id = ''; Letter = ''; Name = 'a drive'; Why = 'SMART predicts failure' }) }
    return $out.ToArray()   # callers wrap in @() - never `return ,` (it nests inside @())
}
function New-HwCheck ($Id, $Label, $Status, $Value, $Info, $Source, $Chip) {
    return @{ Id = $Id; Label = $Label; Status = $Status; Value = "$Value"; Info = "$Info"; Source = "$Source"; Chip = $Chip }
}

# ---------- the report (pure) ----------
function ConvertTo-HwReport ($Raw, [datetime]$Now, [bool]$IsHandheld) {
    $ic = [Globalization.CultureInfo]::InvariantCulture
    $dot = " $([char]0xB7) "; $x = [char]0xD7; $deg = "$([char]0xB0)C"
    $rep = @{ ScannedAt = $Now; Seconds = $Raw['Seconds']; TimedOut = "$($Raw['TimedOut'])"; Errors = @(); Mobile = $false; Handheld = $IsHandheld }
    $rep.Errors = @(foreach ($k in @($Raw.Keys)) { if ("$k" -like 'err.*') { "$("$k".Substring(4)): $($Raw[$k])" } })
    $checks = New-Object System.Collections.ArrayList
    $sys = $Raw['system']
    # Laptop / handheld: Ronin's own handheld detection, Windows' PC type, or a portable chassis (SMBIOS 8-14, 18, 21, 30-32).
    # NOT "has a battery": a desktop with a USB UPS has one too.
    $portable = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)
    $chassisMobile = $false; if ($sys) { foreach ($c in @($sys.Chassis)) { if ($portable -contains [int]$c) { $chassisMobile = $true } } }
    $mobile = $IsHandheld -or ($sys -and $sys.PCSystemType -eq 2) -or $chassisMobile
    $rep.Mobile = [bool]$mobile

    # ---- system strip ----
    $machine = ''
    if ($sys) {
        $model = "$(Get-HwShortMaker $sys.Maker) $($sys.Model)".Trim()
        $boardName = $sys.Board -replace '\s*\([^)]*\)\s*$', ''   # "MAG X870E TOMAHAWK WIFI (MS-7E59)" -> without the code
        $board = "$(Get-HwShortMaker $sys.BoardMaker) $boardName".Trim()
        if ($mobile -and -not (Test-HwJunk $sys.Model)) { $machine = $model }
        elseif (-not (Test-HwJunk $sys.Board)) { $machine = $board }
        elseif (-not (Test-HwJunk $sys.Model)) { $machine = $model }
    }
    $bios = ''
    if ($sys -and $sys.BiosVer) { $bios = "$($sys.BiosVer)"; if ($sys.BiosDate -is [datetime]) { $bios += " ($($sys.BiosDate.ToString('d MMM yyyy', $ic).ToUpperInvariant()))" } }
    $os = ''
    if ($sys) { $os = ("$($sys.OsCaption)" -replace '^Microsoft\s+', '').ToUpperInvariant(); if ($sys.DisplayVersion) { $os += " $($sys.DisplayVersion)" }; if ($sys.Build) { $os += "$dot$($sys.Build)" } }
    $up = ''
    if ($sys -and $sys.LastBoot -is [datetime]) { $span = $Now - $sys.LastBoot; if ($span.TotalSeconds -ge 0) { $up = if ($span.TotalDays -ge 1) { "$([int][Math]::Floor($span.TotalDays))D $($span.Hours)H" } else { "$($span.Hours)H $($span.Minutes)M" } } }
    $rep.Strip = @{ Machine = $(if ($machine) { $machine.ToUpperInvariant() } else { 'THIS PC' }); Bios = $bios; Os = $os; Up = $up }

    # ---- storage ----
    $letters = Get-HwDiskLetters $Raw
    $vols = @{}; if ($Raw['volumes']) { foreach ($v in @($Raw['volumes'].Vols)) { if ($v) { $vols["$($v.Letter)"] = $v } } }
    $sysLetter = if ($Raw['volumes']) { "$($Raw['volumes'].SysDrive)" } else { 'C' }
    $rel = $Raw['reliability']; if (-not $rel) { $rel = @{} }
    $nvl = $Raw['nvmelink']; if (-not $nvl) { $nvl = @{} }
    $disks = New-Object System.Collections.ArrayList
    $sysDisk = $null
    foreach ($d in @(Get-HwRealDisks $Raw)) {
        $ls = if ($letters.ContainsKey($d.Id)) { @($letters[$d.Id]) } else { @() }
        $isSys = ($ls -contains $sysLetter)
        $size = 0.0; $free = 0.0
        foreach ($l in $ls) { if ($vols.ContainsKey($l)) { $size += $vols[$l].Size; $free += $vols[$l].Free } }
        $bus = switch ($d.Bus) { 17 { 'NVMe' } 11 { 'SATA' } 7 { 'USB' } 8 { 'RAID' } 10 { 'SAS' } 3 { 'ATA' } 12 { 'SD card' } 19 { 'UFS' } default { '' } }
        $kind = if ($d.Bus -eq 17) { 'NVMe' } elseif ($d.Media -eq 4) { "$bus SSD".Trim() } elseif ($d.Media -eq 3) { "$bus hard drive".Trim() } else { "$bus drive".Trim() }
        $meta = @($kind)
        $ln = if ($nvl.ContainsKey($d.Id)) { $nvl[$d.Id] } else { $null }
        if ($ln -and $ln.CurrentLinkSpeed -gt 0 -and $ln.CurrentLinkWidth -gt 0) { $meta += "PCIe $($ln.CurrentLinkSpeed).0 $x$($ln.CurrentLinkWidth)" }
        $meta += (Format-HwCapacity $d.Size)
        if ($d.Fw) { $meta += "FW $($d.Fw)" }
        $pred = Test-HwPredicted $Raw $d
        $state = if ($d.Health -eq 2 -or $pred) { 'fail' } elseif ($d.Health -eq 1) { 'warn' } elseif ($d.Health -eq 0) { 'ok' } else { 'unknown' }
        $r = if ($rel.ContainsKey($d.Id)) { $rel[$d.Id] } else { $null }
        $life = -1
        if ($d.Bus -eq 17 -and $r -and $null -ne $r.Wear) { $life = [Math]::Max(0, [Math]::Min(100, 100 - [int]$r.Wear)) }
        $right = @()
        if ($r -and $r.Temp -gt 0 -and $r.Temp -lt 100) { $right += "$([int]$r.Temp)$deg" }
        if ($r -and $r.Hours -gt 0) { $right += [string]::Format($ic, '{0:N0} h', [double]$r.Hours) }
        $smart = if ($pred) { 'PREDICTS FAILURE' } elseif ($state -eq 'fail') { 'UNHEALTHY' } elseif ($state -eq 'warn') { 'WARNING' } elseif ($state -eq 'ok') { 'OK' } else { '--' }
        # "SMART" only when SMART really was read for this drive; otherwise it's Windows' own health flag.
        $smartLabel = if (Get-HwPredictEntry $Raw $d) { 'SMART' } else { 'HEALTH' }
        # The hover explanation: only what this drive actually reported (Microsoft's definitions:
        # Wear = % of the rated wear limit used; TemperatureMax = the highest temperature it is RATED for).
        $inf = @()
        $hw = switch ($d.Health) { 0 { 'Healthy' } 1 { 'a Warning' } 2 { 'Unhealthy' } default { 'nothing (unknown)' } }
        $inf += "Windows reports $hw."
        $inf += if ($pred) { 'SMART PREDICTS FAILURE: back up what is on it now.' } elseif ($smartLabel -eq 'SMART') { 'SMART: no failure predicted.' } else { "SMART isn't reported for this drive (normal for many NVMe and USB drives), so the health shown is Windows' own." }
        if ($life -ge 0) { $inf += "Life left: $life% (its own wear counter says $([int]$r.Wear)% used; 100% would be its rated limit)." }
        if ($r -and $r.Temp -gt 0 -and $r.Temp -lt 100) { $inf += "Temperature: $([int]$r.Temp)$deg$(if ($r.TempMax -gt $r.Temp -and $r.TempMax -lt 150) { ", rated for up to $([int]$r.TempMax)$deg" })." }
        if ($r -and $r.Hours -gt 0) { $inf += [string]::Format($ic, 'Powered on for {0:N0} hours (about {1}).', [double]$r.Hours, $(if ($r.Hours -ge 17532) { "$([Math]::Round($r.Hours / 8766, 1)) years" } elseif ($r.Hours -ge 1461) { "$([int][Math]::Round($r.Hours / 730.5)) months" } else { "$([int][Math]::Round($r.Hours / 24)) days" })) }
        if ($r -and ($null -ne $r.ReadUnc -or $null -ne $r.WriteUnc)) {
            $ru = if ($null -ne $r.ReadUnc) { [double]$r.ReadUnc } else { 0 }; $wu = if ($null -ne $r.WriteUnc) { [double]$r.WriteUnc } else { 0 }
            $inf += if ($ru + $wu -gt 0) { "Uncorrected errors: $ru read, $wu write - data the drive could not fix. Worth a backup and a closer look." } else { 'Uncorrected errors: none.' }
        }
        if (-not $r) { $inf += "Temperature, wear and hours: not reported by this drive." }
        $inf += "$($meta -join ', ')."
        if ($ls.Count) { $inf += "Drive letter$(if ($ls.Count -gt 1) { 's' }): $(($ls | ForEach-Object { "$($_):" }) -join ' ')$(if ($size -gt 0) { " - $(Format-HwSize ($size - $free)) used of $(Format-HwSize $size)" })." }
        $entry = @{ Id = $d.Id; Letter = $(if ($ls.Count) { "$($ls[0]):" } else { '--' }); Letters = @($ls); System = $isSys; Name = $d.Name; Meta = ($meta -join $dot)
                    UsedPct = $(if ($size -gt 0) { [int][Math]::Max(0.0, [Math]::Min(100.0, [Math]::Round(100 * ($size - $free) / $size))) } else { -1 })   # clamped: a volume can misreport free > size
                    UsedTxt = $(if ($size -gt 0) { "$(Format-HwSize ($size - $free)) used" } else { 'no drive letter' })
                    FreeTxt = $(if ($size -gt 0) { "$(Format-HwSize $free) free" } else { '' })
                    Life = $life; Right = ($right -join $dot); State = $state; Smart = $smart; SmartLabel = $smartLabel; Bus = $d.Bus; Media = $d.Media
                    Info = (($inf -join ' ') -replace [char]0xB7, ','); Source = 'MSFT_PhysicalDisk + StorageReliabilityCounter + SMART' }
        if ($isSys) { $sysDisk = $entry }
        [void]$disks.Add($entry)
    }
    $rep.Disks = @(@($disks.ToArray()) | Sort-Object @{ e = { if ($_.System) { 0 } else { 1 } } }, @{ e = { if ($_.Letter -eq '--') { 'ZZ' } else { $_.Letter } } })

    # ---- CPU ----
    $cpu = @($Raw['cpu'])[0]
    if ($cpu) {
        $cn = ("$($cpu.Name)" -replace '\((R|TM)\)', '' -replace '\s+\d+-Core Processor', '' -replace '\s+(CPU|Processor)\b', '' -replace '\s*@.*$', '' -replace 'with Radeon.*$', '' -replace '\s+', ' ').Trim()
        $cm = @("$($cpu.Cores) cores", "$($cpu.Threads) threads"); if ($cpu.Socket -and $cpu.Socket -notmatch '(?i)^(None|Other|Unknown|CPU ?\d*)$') { $cm += "Socket $($cpu.Socket)" }
        $stats = @(); if ($cpu.MaxMHz -gt 0) { $stats += , @('BASE', (($cpu.MaxMHz / 1000).ToString('0.0#', $ic) + ' GHz')) }   # '4.3 GHz': a tile is ~60 px
        if ($cpu.L2KB -gt 0) { $stats += , @('L2 CACHE', "$([Math]::Round($cpu.L2KB / 1024)) MB") }
        if ($cpu.L3KB -gt 0) { $stats += , @('L3 CACHE', "$([Math]::Round($cpu.L3KB / 1024)) MB") }
        $rep.Cpu = @{ Name = $cn; Meta = ($cm -join $dot); Stats = $stats }
    } else { $rep.Cpu = @{ Name = 'Processor'; Meta = 'not readable'; Stats = @() } }

    # ---- memory ----
    $mem = $Raw['memory']
    $sticks = @(foreach ($s in @($(if ($mem) { $mem.Sticks }))) { if ($s -and $s.Bytes -gt 0) { $s } })
    $typeName = @{ '24' = 'DDR3'; '26' = 'DDR4'; '29' = 'LPDDR3'; '30' = 'LPDDR4'; '34' = 'DDR5'; '35' = 'LPDDR5' }   # string keys: an Int64 never matches an Int32 key
    $totalB = 0.0; foreach ($s in $sticks) { $totalB += $s.Bytes }
    if ($totalB -le 0 -and $sys) { $totalB = $sys.TotalRam }
    $t0 = if ($sticks.Count) { $sticks[0].Type } else { 0 }
    $tn = if ($typeName.ContainsKey("$t0")) { $typeName["$t0"] } else { '' }
    $socketed = ($sticks.Count -gt 0)
    foreach ($s in $sticks) { if (($s.Form -ne 8 -and $s.Form -ne 12) -or @(27, 28, 29, 30, 35) -contains $s.Type) { $socketed = $false } }
    # Running speed in MT/s. Some firmware reports DDR's clock (half): 1600 for DDR4-3200.
    $conf = 0
    foreach ($s in $sticks) {
        $c = [int]$s.Conf
        if ($c -gt 0 -and (($s.Type -eq 26 -and $c -lt 1700) -or ($s.Type -eq 34 -and $c -lt 3000)) -and $s.Speed -ge ($c * 2 * 0.95)) { $c = $c * 2 }
        if ($c -gt 0 -and ($conf -eq 0 -or $c -lt $conf)) { $conf = $c }
    }
    $rated = 0; $ratedFrom = ''; $brands = @(); $ratedKnown = ($sticks.Count -gt 0)
    foreach ($s in $sticks) {
        $mr = Get-HwMemRated $s.Part
        if ($mr.Brand -and $brands -notcontains $mr.Brand) { $brands += $mr.Brand }
        $one = if ($mr.Rated -gt 0) { $mr.Rated } elseif ($mr.Jedec -and $s.Speed -gt 0) { $s.Speed } else { 0 }
        if ($one -le 0) { $ratedKnown = $false } elseif ($rated -eq 0 -or $one -lt $rated) { $rated = $one; $ratedFrom = $(if ($mr.Rated -gt 0) { 'part' } else { 'jedec' }) }
    }
    if (-not $ratedKnown) { $rated = 0 }
    $jedecMax = 0; foreach ($s in $sticks) { if ($s.Speed -gt $jedecMax) { $jedecMax = $s.Speed } }
    $slotList = $null
    if ($socketed) {
        $names = @(foreach ($s in $sticks) { Get-HwSlotName $s.Loc })
        $total = if ($mem.Slots -gt $sticks.Count) { $mem.Slots } else { $sticks.Count }
        $parsed = ($names -notcontains '')
        $grid = New-Object System.Collections.ArrayList
        if ($parsed -and $total -eq 4) {
            $letters2 = @(foreach ($n in $names) { $n.Substring(0, 1) }) | Sort-Object -Unique
            if ($letters2.Count -le 2) {
                $chs = @('A', 'B'); if ($letters2.Count -eq 2) { $chs = @($letters2) }
                foreach ($ch in $chs) { foreach ($dn in 1, 2) { $nm = "$ch$dn"; $sz = ''; for ($i = 0; $i -lt $sticks.Count; $i++) { if ($names[$i] -eq $nm) { $sz = "$([Math]::Round($sticks[$i].Bytes / 1GB)) GB" } }; [void]$grid.Add(@{ Name = $nm; Size = $sz }) } }
            }
        }
        if ($grid.Count -eq 0) {
            for ($i = 0; $i -lt $sticks.Count; $i++) { [void]$grid.Add(@{ Name = $(if ($names[$i]) { $names[$i] } else { "$($i + 1)" }); Size = "$([Math]::Round($sticks[$i].Bytes / 1GB)) GB" }) }
            for ($i = $sticks.Count; $i -lt $total -and $i -lt 8; $i++) { [void]$grid.Add(@{ Name = ''; Size = '' }) }
        }
        $slotList = @($grid.ToArray())
    }
    $partShown = if ($sticks.Count) { "$($sticks[0].Part)" } else { '' }
    $memMeta = @()
    if ($partShown) { $bp = if ($brands.Count -eq 1) { "$($brands[0]) " } else { '' }; $memMeta += "$bp$partShown$(if ($sticks.Count -gt 1) { " $x$($sticks.Count)" })" }
    if (-not $socketed -and $sticks.Count) { $memMeta += 'soldered' }
    if ($rated -gt 0) { $memMeta += "rated $rated" }
    $rep.Memory = @{ Total = "$(if ($totalB -gt 0) { [Math]::Round($totalB / 1GB) } else { '--' }) GB $tn".Trim(); Speed = $(if ($conf -gt 0) { "$conf MT/s" } else { '' }); SpeedState = 'ok'; Slots = $slotList; Meta = ($memMeta -join $dot) }

    # ---- graphics ----
    $gpus = @(foreach ($g in @($Raw['gpus'])) { if ($g) { $g.Kind = Get-HwGpuKind $g.Name $g.Pnp; $g } })
    $prim = $null
    foreach ($g in $gpus) { if ($g.Kind -eq 'discrete' -and (-not $prim -or $g.Vram -gt $prim.Vram)) { $prim = $g } }
    if (-not $prim) { foreach ($k in 'integrated', 'basic', 'virtual') { foreach ($g in $gpus) { if (-not $prim -and $g.Kind -eq $k) { $prim = $g } } } }
    $gl = $Raw['gpulink']; if (-not $gl) { $gl = @{} }
    if ($prim) {
        $gm = @()
        if ($prim.Kind -eq 'discrete' -and $prim.Vram -gt 0) { $gm += "$([Math]::Round($prim.Vram / 1GB)) GB VRAM" }
        elseif ($prim.Kind -eq 'integrated') { $gm += 'Integrated, shares system memory' }
        $pl = if ($gl.ContainsKey($prim.Pnp)) { $gl[$prim.Pnp] } else { $null }
        if ($prim.Kind -eq 'discrete' -and $pl -and $pl.MaxLinkSpeed -gt 0 -and $pl.MaxLinkWidth -gt 0) { $gm += "PCIe $($pl.MaxLinkSpeed).0 $x$($pl.MaxLinkWidth)" }
        $drv = "Driver $(Get-HwDriverLabel $prim)"; if ($prim.DriverDate -is [datetime]) { $drv += "$dot$($prim.DriverDate.ToString('d MMM yyyy', $ic))" }
        $stats = @()
        $nv = @($Raw['nvsmi'])[0]
        if ($nv -and "$($prim.Pnp)" -match '(?i)VEN_10DE') {
            $tv = 0.0; $pv = 0.0; $mv = 0.0
            if ([double]::TryParse("$($nv.Temp)", [Globalization.NumberStyles]::Float, $ic, [ref]$tv)) { $stats += , @('GPU TEMP', "$([int]$tv)$deg") }
            if ([double]::TryParse("$($nv.MemUsed)", [Globalization.NumberStyles]::Float, $ic, [ref]$mv)) { $stats += , @('VRAM USED', (($mv / 1024).ToString('0.0', $ic) + ' GB')) }
            if ([double]::TryParse("$($nv.Power)", [Globalization.NumberStyles]::Float, $ic, [ref]$pv)) { $stats += , @('POWER', "$([int][Math]::Round($pv)) W") }
        }
        $rep.Gpu = @{ Name = (("$($prim.Name)" -replace '\((R|TM)\)', '' -replace '\s+', ' ').Trim()); Meta = ($gm -join $dot); Driver = $drv; Stats = $stats; Kind = $prim.Kind; More = [Math]::Max(0, @(foreach ($g in $gpus) { if ($g.Kind -eq 'discrete' -or $g.Kind -eq 'integrated') { $g } }).Count - 1) }
    } else { $rep.Gpu = @{ Name = 'Graphics'; Meta = 'not readable'; Driver = ''; Stats = @(); Kind = ''; More = 0 } }

    # ---- display ----
    $mons = @(foreach ($m in @($Raw['monitors'])) { if ($m -and $m.Active) { $m } })
    $drive = @(foreach ($g in $gpus) { if ($g.CurHz -gt 0) { $g } })
    $techName = @{ '0' = 'VGA'; '4' = 'DVI'; '5' = 'HDMI'; '10' = 'DisplayPort'; '11' = 'Built-in (eDP)'; '6' = 'Built-in (LVDS)'; '2147483648' = 'Built-in'; '15' = 'Miracast'; '16' = 'Indirect' }
    if ($mons.Count -ge 1) {
        $m0 = $mons[0]
        $internal = ("$($m0.Tech)" -in @('11', '6', '2147483648'))
        $mk = Get-HwMonitorMaker $m0.Maker
        $nm = if ($m0.Name) { if ($mk -and $m0.Name -notmatch "^(?i)$([regex]::Escape($mk))") { "$mk $($m0.Name)" } else { $m0.Name } } elseif ($internal) { 'Built-in display' } else { 'Display' }
        $dm = @()
        if ($mons.Count -eq 1 -and $drive.Count -eq 1) {
            $g0 = $drive[0]
            if ($g0.W -gt 0) { $dm += "$($g0.W)$x$($g0.H)" }
            if ($null -ne $m0.Tech -and $techName.ContainsKey("$($m0.Tech)")) { $dm += $techName["$($m0.Tech)"] }
            if ($g0.MaxHz -gt 0) { $dm += "up to $($g0.MaxHz) Hz" }
            $rep.Display = @{ Name = $nm; Hz = "$($g0.CurHz) Hz"; HzState = 'ok'; Meta = ($dm -join $dot) }
        } else {
            if ($null -ne $m0.Tech -and $techName.ContainsKey("$($m0.Tech)")) { $dm += $techName["$($m0.Tech)"] }
            if ($mons.Count -gt 1) { $dm += "+$($mons.Count - 1) more" }
            $rep.Display = @{ Name = $nm; Hz = $(if ($mons.Count -gt 1) { "$($mons.Count) DISPLAYS" } else { '' }); HzState = 'none'; Meta = ($dm -join $dot) }
        }
    } else { $rep.Display = @{ Name = 'Display'; Hz = ''; HzState = 'none'; Meta = 'not readable' } }

    # ---- battery ----
    $bat = $Raw['battery']
    $rep.Battery = $null
    if ($bat -and $bat.Present -and $mobile) {   # a desktop's "battery" is a UPS: not this card
        $health = if ($bat.Design -gt 0 -and $bat.Full -gt 0) { [int][Math]::Round(100 * $bat.Full / $bat.Design) } else { -1 }
        $stTxt = switch ($bat.Status) { 1 { 'ON BATTERY' } 4 { 'ON BATTERY' } 5 { 'ON BATTERY' } 2 { 'PLUGGED IN' } 6 { 'CHARGING' } 7 { 'CHARGING' } 8 { 'CHARGING' } 9 { 'CHARGING' } 3 { 'FULL' } default { '' } }
        $rep.Battery = @{ Health = $health; Charge = $bat.Charge; State = $stTxt
                          Design = $(if ($bat.Design -gt 0) { (($bat.Design / 1000).ToString('0.#', $ic) + ' Wh') } else { '--' })
                          Full = $(if ($bat.Full -gt 0) { (($bat.Full / 1000).ToString('0.#', $ic) + ' Wh') } else { '--' })
                          Cycles = $(if ($bat.Cycles -gt 0) { "$($bat.Cycles)" } else { '' }) }
    }

    # ================= checks =================
    # Display refresh rate: one display on one adapter, or no verdict.
    if ($mons.Count -eq 1 -and $drive.Count -eq 1 -and $drive[0].MaxHz -gt 0) {
        $c = $drive[0].CurHz; $mx = $drive[0].MaxHz
        if ($c -lt 0.8 * $mx -and ($mx - $c) -ge 20) {
            $rep.Display.HzState = 'tip'
            [void]$checks.Add((New-HwCheck 'refresh' 'Display refresh rate' 'tip' "$c/$mx Hz" "Windows is running $($rep.Display.Name) at $c Hz, but it reports up to $mx Hz (possibly only at a lower resolution). This often happens after a driver install or a cable swap. OPEN goes to Settings > Display > Advanced display: pick the highest rate under 'Choose a refresh rate'. Ronin changes nothing itself." 'Win32_VideoController' 'OPEN'))
        } else {
            [void]$checks.Add((New-HwCheck 'refresh' 'Display refresh rate' 'pass' "$c/$mx Hz" "Windows runs this display at $c Hz; the most it reports is $mx Hz." 'Win32_VideoController'))
        }
    } elseif ($mons.Count -gt 1) {
        [void]$checks.Add((New-HwCheck 'refresh' 'Display refresh rate' 'note' "$($mons.Count) DISPLAYS" "With more than one display, Windows doesn't say which refresh rate belongs to which screen here. Check each one in Settings > Display > Advanced display." 'WmiMonitorID'))
    }

    # Display on the graphics card (desktops with a discrete GPU): the classic mistake is the cable in the motherboard's
    # port - then the integrated GPU drives the screen. An adapter driving a screen has a current refresh rate.
    $dActive = @(foreach ($g in $gpus) { if ($g.Kind -eq 'discrete' -and $g.CurHz -gt 0) { $g } })
    $iActive = @(foreach ($g in $gpus) { if ($g.Kind -eq 'integrated' -and $g.CurHz -gt 0) { $g } })
    $hasD = @(foreach ($g in $gpus) { if ($g.Kind -eq 'discrete') { $g } }).Count -gt 0
    if ($hasD -and -not $mobile -and $mons.Count -ge 1) {
        if ($dActive.Count) { [void]$checks.Add((New-HwCheck 'gpuport' 'Display on the graphics card' 'pass' 'YES' 'Your screen is plugged into the graphics card, so games draw straight to it.' 'Win32_VideoController')) }
        elseif ($iActive.Count) { [void]$checks.Add((New-HwCheck 'gpuport' 'Display on the graphics card' 'tip' 'MOTHERBOARD' "Your screen is plugged into the motherboard's video port, so the processor's built-in graphics drive it, not your graphics card. Games either run on the weaker chip or get copied across, costing FPS and adding lag. Move the cable to a port on the graphics card itself (the horizontal row lower down on the back of the PC)." 'Win32_VideoController')) }
    }

    # GPU slot speed: discrete GPU, compare link WIDTH (speed drops at idle by design).
    $dgpu = $null; foreach ($g in $gpus) { if ($g.Kind -eq 'discrete' -and -not $dgpu) { $dgpu = $g } }
    if ($dgpu -and $gl.ContainsKey($dgpu.Pnp)) {
        $ln = $gl[$dgpu.Pnp]
        if ($ln.CurrentLinkWidth -gt 0 -and $ln.MaxLinkWidth -gt 0) {
            $gen = if ($ln.MaxLinkSpeed -gt 0) { "Gen$($ln.MaxLinkSpeed) " } else { '' }
            if ($ln.CurrentLinkWidth -lt $ln.MaxLinkWidth) {
                $how = if ($mobile) { 'note' } else { 'tip' }
                [void]$checks.Add((New-HwCheck 'gpulink' 'GPU slot speed' $how "$x$($ln.CurrentLinkWidth) of $x$($ln.MaxLinkWidth)" "The graphics card is connected with $($ln.CurrentLinkWidth) PCIe lanes but supports $($ln.MaxLinkWidth). On a desktop that usually means it's in a secondary slot, or an M.2 drive shares its lanes - the top full-length slot normally gives all of them. Check your board manual." 'PCI link (DEVPKEY_PciDevice)'))
            } else {
                [void]$checks.Add((New-HwCheck 'gpulink' 'GPU slot speed' 'pass' "$gen$x$($ln.CurrentLinkWidth)" "The graphics card has all $($ln.MaxLinkWidth) of its PCIe lanes. (The link speed drops when the GPU is idle - that's normal power saving, so only the lane count is checked.)" 'PCI link (DEVPKEY_PciDevice)'))
            }
        }
    }

    # Memory channels: socketed DIMMs/SODIMMs only.
    if ($socketed) {
        $chs = @(foreach ($s in $sticks) { Get-HwMemChannel $s.Bank $s.Loc })
        if ($sticks.Count -eq 1) {
            $rep.Memory.SpeedState = 'tip'
            [void]$checks.Add((New-HwCheck 'memchan' 'Memory channels' 'tip' '1 STICK' "One memory stick runs in single-channel mode: half the memory bandwidth of two. A second matching stick (same size and speed) in the slot your manual calls the second channel - usually A2 + B2 - is one of the cheapest FPS upgrades." 'Win32_PhysicalMemory'))
        } elseif ($chs -contains $null) {
            [void]$checks.Add((New-HwCheck 'memchan' 'Memory channels' 'note' "$($sticks.Count) STICKS" "This PC's firmware doesn't say which channel each stick is in, so Ronin can't check dual-channel. Your board manual lists the right slots (usually A2 + B2 for two sticks)." 'Win32_PhysicalMemory'))
        } elseif (@($chs | Sort-Object -Unique).Count -lt 2) {
            [void]$checks.Add((New-HwCheck 'memchan' 'Memory channels' 'tip' 'SAME CHANNEL' "All $($sticks.Count) sticks are in the same memory channel, so they work like single-channel memory. Moving one to the other channel's slot (your manual shows which - usually A2 + B2) doubles the bandwidth." 'Win32_PhysicalMemory'))
        } else {
            $sn = @(foreach ($s in $sticks) { $n = Get-HwSlotName $s.Loc; if ($n) { $n } })
            $val = if ($sn.Count -eq $sticks.Count -and $sticks.Count -le 2) { $sn -join ' + ' } else { 'DUAL' }
            [void]$checks.Add((New-HwCheck 'memchan' 'Memory channels' 'pass' $val "The memory sticks are spread across $(@($chs | Sort-Object -Unique).Count) channels, so the CPU gets the full bandwidth." 'Win32_PhysicalMemory'))
        }
    }

    # Memory speed: a verdict only when the rated speed is certain.
    if ($conf -gt 0) {
        if ($rated -gt 0 -and $conf -lt 0.95 * $rated) {
            $how = if ($mobile -or $ratedFrom -eq 'jedec') { 'note' } else { 'tip' }
            if ($how -eq 'tip') { $rep.Memory.SpeedState = 'tip' }
            [void]$checks.Add((New-HwCheck 'memspeed' 'Memory speed' $how "$conf/$rated" "The memory is rated for $rated MT/s but runs at $conf. On a desktop that almost always means XMP (Intel) / EXPO (AMD) is off in the BIOS - one setting, usually on the BIOS's first page; Maintenance > Restart to BIOS gets you there. On laptops the CPU often caps the speed, so there may be nothing to do." 'Win32_PhysicalMemory (part number)'))
        } elseif ($rated -gt 0) {
            [void]$checks.Add((New-HwCheck 'memspeed' 'Memory speed' 'pass' "$conf MT/s" "The memory runs at its rated $rated MT/s." 'Win32_PhysicalMemory (part number)'))
        } elseif ($jedecMax -gt $conf * 1.05 -and -not $mobile) {
            [void]$checks.Add((New-HwCheck 'memspeed' 'Memory speed' 'note' "$conf/$jedecMax" "The memory runs at $conf MT/s; its own standard rating is $jedecMax. Ronin can't read this kit's XMP/EXPO speed from its part number, so it can't say what it should run at." 'Win32_PhysicalMemory'))
        } else {
            [void]$checks.Add((New-HwCheck 'memspeed' 'Memory speed' 'note' "$conf MT/s" "$(if ($socketed) { "Ronin can't tell this kit's rated speed from its part number, so there's no verdict. Your kit's label or box says what it's rated for." } else { 'Soldered memory runs at the speed the maker set - there is nothing to change.' })" 'Win32_PhysicalMemory'))
        }
    }

    # Windows on an SSD.
    $sd = $null; foreach ($d in @(Get-HwRealDisks $Raw)) { if ($sysDisk -and $d.Id -eq $sysDisk.Id) { $sd = $d } }
    if ($sd) {
        $isSsd = ($sd.Bus -eq 17 -or $sd.Media -eq 4 -or $sd.Bus -eq 19)
        if ($isSsd) { [void]$checks.Add((New-HwCheck 'winssd' 'Windows on an SSD' 'pass' "$($sysLetter): $(if ($sd.Bus -eq 17) { 'NVMe' } else { 'SSD' })" 'Windows is installed on a solid-state drive.' 'MSFT_PhysicalDisk')) }
        elseif ($sd.Media -eq 3) { [void]$checks.Add((New-HwCheck 'winssd' 'Windows on an SSD' 'tip' 'HARD DRIVE' 'Windows is on a spinning hard drive. Moving it to any SSD is the biggest speed-up a PC can get - boot, updates, game loads and everyday snappiness.' 'MSFT_PhysicalDisk')) }
        else { [void]$checks.Add((New-HwCheck 'winssd' 'Windows on an SSD' 'note' 'UNKNOWN' "Windows doesn't report what kind of drive $($sysLetter): is (common behind RAID or some storage drivers)." 'MSFT_PhysicalDisk')) }
        # SSD link speed: the system NVMe drive's PCIe link against what the drive supports.
        if ($sd.Bus -eq 17 -and $nvl.ContainsKey($sd.Id)) {
            $ln = $nvl[$sd.Id]
            if ($ln.CurrentLinkSpeed -gt 0 -and $ln.CurrentLinkWidth -gt 0 -and $ln.MaxLinkSpeed -gt 0 -and $ln.MaxLinkWidth -gt 0) {
                if ($ln.CurrentLinkSpeed -lt $ln.MaxLinkSpeed -or $ln.CurrentLinkWidth -lt $ln.MaxLinkWidth) {
                    $how = if ($mobile) { 'note' } else { 'tip' }
                    $sv2 = if ($ln.CurrentLinkSpeed -lt $ln.MaxLinkSpeed -and $ln.CurrentLinkWidth -lt $ln.MaxLinkWidth) { "Gen$($ln.CurrentLinkSpeed) $x$($ln.CurrentLinkWidth)" } elseif ($ln.CurrentLinkSpeed -lt $ln.MaxLinkSpeed) { "Gen$($ln.CurrentLinkSpeed) OF Gen$($ln.MaxLinkSpeed)" } else { "$x$($ln.CurrentLinkWidth) OF $x$($ln.MaxLinkWidth)" }
                    [void]$checks.Add((New-HwCheck 'ssdlink' 'SSD link speed' $how $sv2 "The Windows drive is connected at PCIe Gen$($ln.CurrentLinkSpeed) $x$($ln.CurrentLinkWidth), but the drive supports Gen$($ln.MaxLinkSpeed) $x$($ln.MaxLinkWidth). The M.2 slot it's in is slower - on desktops another M.2 slot (usually the one nearest the CPU) is often faster. Load times are where you'd notice it." 'PCI link (DEVPKEY_PciDevice)'))
                } else {
                    [void]$checks.Add((New-HwCheck 'ssdlink' 'SSD link speed' 'pass' "Gen$($ln.CurrentLinkSpeed) $x$($ln.CurrentLinkWidth)" "The Windows drive runs at its full PCIe link: Gen$($ln.CurrentLinkSpeed) $x$($ln.CurrentLinkWidth)." 'PCI link (DEVPKEY_PciDevice)'))
                }
            }
        }
    }

    # TRIM: only matters with an SSD.
    $anySsd = $false; foreach ($d in @(Get-HwRealDisks $Raw)) { if ($d.Bus -eq 17 -or $d.Media -eq 4) { $anySsd = $true } }
    if ($anySsd -and $Raw['trim']) {
        $tv = $Raw['trim'].Ntfs
        if ($null -eq $tv -or $tv -eq 0) { [void]$checks.Add((New-HwCheck 'trim' 'TRIM (SSD upkeep)' 'pass' 'ON' 'Windows tells your SSDs which blocks are free (TRIM), which keeps them fast over the years.' 'HKLM\SYSTEM\...\FileSystem  DisableDeleteNotification')) }
        else { [void]$checks.Add((New-HwCheck 'trim' 'TRIM (SSD upkeep)' 'tip' 'OFF' "TRIM is turned off, so SSDs slowly lose write speed. Windows' default is on. To turn it back on, run this in an admin terminal:  fsutil behavior set DisableDeleteNotify 0" 'HKLM\SYSTEM\...\FileSystem  DisableDeleteNotification')) }
    }

    # Drive health.
    $real = @(Get-HwRealDisks $Raw)
    if ($real.Count) {
        $alerts = @(Get-HwDriveAlerts $Raw)
        $warn = @(foreach ($d in $real) { if ($d.Health -eq 1) { $d } })
        if ($alerts.Count) {
            $a0 = $alerts[0]; $who = if ($a0.Letter) { "$($a0.Letter) FAILING" } else { 'FAILING' }
            $names = @(foreach ($a in $alerts) { "$(if ($a.Letter) { "$($a.Letter) " })$($a.Name) ($($a.Why))" }) -join '; '
            [void]$checks.Add((New-HwCheck 'health' 'Drive health' 'alert' $who "BACK UP NOW: $names. A drive that reports this can stop working at any time. Copy anything you care about to another drive or the cloud today, then replace it." 'MSFT_PhysicalDisk + SMART (MSStorageDriver_FailurePredictStatus)'))
        } elseif ($warn.Count) {
            [void]$checks.Add((New-HwCheck 'health' 'Drive health' 'tip' "$($warn.Count) WARNING" "Windows reports a warning for: $(($warn | ForEach-Object { $_.Name }) -join ', '). It isn't failing, but it's worth backing up and keeping an eye on." 'MSFT_PhysicalDisk'))
        } else {
            $smartNote = if (@($Raw['predict']).Count) { ' and none predicts a failure (SMART)' } else { '' }
            [void]$checks.Add((New-HwCheck 'health' 'Drive health' 'pass' "$($real.Count) / $($real.Count)" "Every drive reports healthy$smartNote." 'MSFT_PhysicalDisk + SMART'))
        }
    }

    # Free space on the Windows drive.
    if ($vols.ContainsKey($sysLetter) -and $vols[$sysLetter].Size -gt 0) {
        $sv = $vols[$sysLetter]; $pct = [int][Math]::Max(0.0, [Math]::Min(100.0, [Math]::Floor(100 * $sv.Free / $sv.Size)))
        $st = if ($pct -lt 5 -or $sv.Free -lt 10GB) { 'alert' } elseif ($pct -lt 15 -or $sv.Free -lt 20GB) { 'tip' } else { 'pass' }
        $info = if ($st -eq 'pass') { "$(Format-HwSize $sv.Free) free on $($sysLetter): - plenty for Windows updates and caches." } else { "Only $(Format-HwSize $sv.Free) free on $($sysLetter):. Windows needs room for updates, the page file and game shader caches; below ~15% things slow down and big updates fail. CLEAN opens Windows' Storage settings (Cleanup recommendations, Storage Sense)." }
        [void]$checks.Add((New-HwCheck 'freec' "Free space on $($sysLetter):" $st "$pct%" $info 'Win32_LogicalDisk' $(if ($st -ne 'pass') { 'CLEAN' } else { $null })))
    }

    # GPU driver.
    if ($prim) {
        if ($prim.Kind -eq 'basic') {
            [void]$checks.Add((New-HwCheck 'gpudrv' 'GPU driver' 'alert' 'NO DRIVER' "Windows is using its Basic Display Adapter: no real graphics driver is installed, so games run badly or not at all. Install the driver from NVIDIA, AMD or Intel (or your laptop maker)." 'Win32_VideoController'))
        } elseif ($prim.Err -ne 0) {
            [void]$checks.Add((New-HwCheck 'gpudrv' 'GPU driver' 'alert' "ERROR $($prim.Err)" "Device Manager reports a problem with the graphics driver (code $($prim.Err)). Reinstalling the driver usually fixes it." 'Win32_VideoController'))
        } elseif ($prim.DriverDate -is [datetime]) {
            $age = Format-HwAge $prim.DriverDate $Now
            if (($Now - $prim.DriverDate).TotalDays -gt 183) {
                [void]$checks.Add((New-HwCheck 'gpudrv' 'GPU driver' 'tip' $age "The graphics driver is from $($prim.DriverDate.ToString('MMMM yyyy', $ic)). New drivers fix bugs and speed up recent games - get the latest from NVIDIA, AMD or Intel (handhelds: the maker's app or site). Ronin doesn't download anything itself." 'Win32_VideoController'))
            } else {
                [void]$checks.Add((New-HwCheck 'gpudrv' 'GPU driver' 'pass' $(if ($age -eq 'TODAY') { 'NEW' } else { "$age OLD" }) "The graphics driver is from $($prim.DriverDate.ToString('d MMMM yyyy', $ic))." 'Win32_VideoController'))
            }
        }
    }

    # Anti-cheat readiness: Secure Boot + TPM 2.0.
    $sec = $Raw['security']
    if ($sec -and $null -ne $sec.SecureBoot) {
        $miss = @(); if ($sec.SecureBoot -ne 1) { $miss += 'SECURE BOOT' }; if ($sec.Tpm -ne '2.0') { $miss += 'TPM 2.0' }
        $mv = if ($miss.Count -eq 2) { 'SB + TPM OFF' } elseif ($miss[0] -eq 'SECURE BOOT') { 'SECURE BOOT OFF' } else { 'NO TPM 2.0' }   # short: the row is ~220 px
        if ($miss.Count) {
            [void]$checks.Add((New-HwCheck 'anticheat' 'Anti-cheat ready' 'tip' $mv "Some games' anti-cheat (for example Valorant and Battlefield 6) won't start without Secure Boot and TPM 2.0. Both are switched on in the BIOS (TPM may be called fTPM or PTT). Maintenance > Restart to BIOS gets you there." 'SecureBoot\State + TPM device'))
        } else {
            [void]$checks.Add((New-HwCheck 'anticheat' 'Anti-cheat ready' 'pass' 'SECURE BOOT+TPM' 'Secure Boot and TPM 2.0 are both on - what kernel anti-cheat in games like Valorant and Battlefield 6 requires.' 'SecureBoot\State + TPM device'))
        }
    }

    # Wired connection: a verdict for desktops only.
    $nets = @($Raw['net'])
    if ($Raw.ContainsKey('net') -and -not $Raw['err.net']) {
        $eth = @(foreach ($n in $nets) { if ($n -and $n.Medium -eq 14) { $n } })
        $wifi = @(foreach ($n in $nets) { if ($n -and $n.Medium -eq 9) { $n } })
        $ethUp = @(foreach ($n in $eth) { if ($n.Conn -eq 1) { $n } }); $wifiUp = @(foreach ($n in $wifi) { if ($n.Conn -eq 1) { $n } })
        if ($ethUp.Count) { [void]$checks.Add((New-HwCheck 'wired' 'Wired connection' $(if ($mobile) { 'note' } else { 'pass' }) 'ETHERNET' 'Connected by cable - the steadiest connection for online games.' 'MSFT_NetAdapter')) }
        elseif ($wifiUp.Count -and $eth.Count -and -not $mobile) {
            $sp = if ($wifiUp[0].Speed -gt 0) { " ($((($wifiUp[0].Speed) / 1e9).ToString('0.#', $ic)) Gbps link)" } else { '' }
            [void]$checks.Add((New-HwCheck 'wired' 'Wired connection' 'tip' 'ON WI-FI' "This PC is on Wi-Fi$sp while its Ethernet port is unplugged. Wi-Fi adds latency spikes and jitter a cable doesn't - for online games, Ethernet is the single biggest ping fix." 'MSFT_NetAdapter'))
        }
        elseif ($wifiUp.Count) { [void]$checks.Add((New-HwCheck 'wired' 'Wired connection' 'note' 'ON WI-FI' "On Wi-Fi. $(if ($mobile) { 'Normal for a laptop or handheld; ' } else { '' })for online games, a cable (or a USB/dock Ethernet adapter) is steadier when you can use one." 'MSFT_NetAdapter')) }
        else { [void]$checks.Add((New-HwCheck 'wired' 'Wired connection' 'note' 'OFFLINE' 'No network connection right now.' 'MSFT_NetAdapter')) }
    }

    # Battery health.
    if ($rep.Battery -and $rep.Battery.Health -gt 0) {
        $h = $rep.Battery.Health
        if ($h -lt 80) { [void]$checks.Add((New-HwCheck 'battery' 'Battery health' 'tip' "$h%" "The battery now holds $h% of what it did new ($($rep.Battery.Full) of $($rep.Battery.Design)), so expect shorter battery life. That's normal wear after a few hundred charge cycles; it isn't dangerous." 'BatteryFullChargedCapacity / BatteryStaticData')) }
        else { [void]$checks.Add((New-HwCheck 'battery' 'Battery health' 'pass' "$([Math]::Min(100, $h))%" "The battery holds $h% of its original capacity ($($rep.Battery.Full) of $($rep.Battery.Design))." 'BatteryFullChargedCapacity / BatteryStaticData')) }
    }

    # Notes (never scored).
    if ($sec -and $null -ne $sec.Hvci) {
        [void]$checks.Add((New-HwCheck 'hvci' 'Memory Integrity (HVCI)' 'note' $(if ($sec.Hvci) { 'ON' } else { 'OFF' }) "$(if ($sec.Hvci) { 'Memory Integrity is on: stronger protection against malicious drivers, at a small cost in some games. ' } else { 'Memory Integrity is off. ' })Ronin's Handheld tab has the switch (Disable Core Isolation); Windows Security > Device security has it too." 'Win32_DeviceGuard'))
    }
    if ($sys -and $sys.BiosDate -is [datetime]) {
        [void]$checks.Add((New-HwCheck 'bios' 'BIOS age' 'note' (Format-HwAge $sys.BiosDate $Now) "The BIOS/firmware is from $($sys.BiosDate.ToString('MMMM yyyy', $ic)). Updates fix stability and security issues and add CPU and memory support - your $(if ($mobile) { 'laptop/handheld' } else { 'board' }) maker's support page has them." 'Win32_BIOS'))
    }

    $rep.Checks = @($checks.ToArray())
    $rep.Scored = @(foreach ($c in $rep.Checks) { if ($c.Status -ne 'note') { $c } }).Count
    $rep.Passed = @(foreach ($c in $rep.Checks) { if ($c.Status -eq 'pass') { $c } }).Count
    $rep.Tips = @(foreach ($c in $rep.Checks) { if ($c.Status -eq 'tip') { $c } }).Count
    $rep.Alerts = @(foreach ($c in $rep.Checks) { if ($c.Status -eq 'alert') { $c } }).Count
    $rep.Notes = @(foreach ($c in $rep.Checks) { if ($c.Status -eq 'note') { $c } }).Count
    $sum = "$($rep.Passed)/$($rep.Scored) checks passed"
    if ($rep.Tips) { $sum += ", $($rep.Tips) tip$(if ($rep.Tips -ne 1) { 's' })" }
    if ($rep.Alerts) { $sum += ", $($rep.Alerts) ALERT$(if ($rep.Alerts -ne 1) { 'S' })" }
    $rep.Summary = $sum

    # Copy Specs: plain ASCII, no serial numbers, no PC name.
    $specLines = New-Object System.Collections.ArrayList
    [void]$specLines.Add("Hardware summary (Project Ronin)")
    $biosTxt = ''; if ($sys -and $sys.BiosVer) { $biosTxt = " (BIOS $($sys.BiosVer)$(if ($sys.BiosDate -is [datetime]) { ", $($sys.BiosDate.ToString('d MMM yyyy', $ic))" }))" }
    [void]$specLines.Add("PC       : $(if ($machine) { $machine } else { 'this PC' })$biosTxt")
    if ($sys -and $sys.OsCaption) { [void]$specLines.Add("OS       : $("$($sys.OsCaption)" -replace '^Microsoft\s+', '')$(if ($sys.DisplayVersion) { " $($sys.DisplayVersion)" }) (build $($sys.Build)$(if ($sys.UBR) { ".$($sys.UBR)" }))") }
    [void]$specLines.Add("CPU      : $($rep.Cpu.Name) ($($rep.Cpu.Meta -replace [char]0xB7, '/'))")
    [void]$specLines.Add("Memory   : $($rep.Memory.Total)$(if ($rep.Memory.Speed) { " @ $($rep.Memory.Speed)" })$(if ($rep.Memory.Meta) { " ($($rep.Memory.Meta -replace [char]0xB7, '/' -replace [char]0xD7, 'x'))" })")
    [void]$specLines.Add("GPU      : $($rep.Gpu.Name)$(if ($rep.Gpu.Meta) { " ($($rep.Gpu.Meta -replace [char]0xB7, '/' -replace [char]0xD7, 'x'))" })$(if ($prim) { ", driver $(Get-HwDriverLabel $prim)" })")
    [void]$specLines.Add("Display  : $($rep.Display.Name)$(if ($rep.Display.Hz) { " @ $($rep.Display.Hz)" })$(if ($rep.Display.Meta) { " ($($rep.Display.Meta -replace [char]0xB7, '/' -replace [char]0xD7, 'x'))" })")
    foreach ($d in $rep.Disks) { [void]$specLines.Add("Storage  : $($d.Letter) $($d.Name) ($($d.Meta -replace [char]0xB7, '/' -replace [char]0xD7, 'x')) - $($d.Smart)") }
    if ($rep.Battery) { [void]$specLines.Add("Battery  : $($rep.Battery.Health)% health ($($rep.Battery.Full) of $($rep.Battery.Design))$(if ($rep.Battery.Cycles) { ", $($rep.Battery.Cycles) cycles" })") }
    [void]$specLines.Add("Checks   : $sum")
    $rep.SpecsText = (($specLines.ToArray()) -join "`r`n") -replace [char]0xB0, ' '
    return $rep
}

# INIT, after the audit: a short drive-health read (disks + SMART only). A red banner only when a drive says it's failing.
function Invoke-DriveHealthCheck {
    try {
        $raw = Invoke-HwCollect @('disks', 'volumes', 'predict') 20
        if ($raw['err.disks'] -or $raw['TimedOut']) { Write-Diag "Drive health check skipped: $($raw['err.disks'])$($raw['TimedOut'])" "ENGINE"; return }
        $alerts = @(Get-HwDriveAlerts $raw)
        if ($alerts.Count -eq 0) { Write-Diag "Drive health check: every drive reports healthy ($($raw['Seconds']) s)" "ENGINE"; return }
        $what = @(foreach ($a in $alerts) { "$(if ($a.Letter) { "$($a.Letter) " })($($a.Name))" })
        $msg = if ($alerts.Count -eq 1) { "DRIVE $($what[0]) REPORTS IT IS FAILING. BACK UP WHAT'S ON IT NOW." } else { "$($alerts.Count) DRIVES REPORT THEY ARE FAILING: $($what -join ', '). BACK UP WHAT'S ON THEM NOW." }
        Log "WARNING: $msg ($(@(foreach ($a in $alerts) { $a.Why }) -join '; '))"
        $SyncHash.DriveBannerMsg = $msg
        if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('DRIVE_BANNER') }
    } catch { Write-DiagException "Drive health check" $_ }
}

# Job HW_SCAN (the Hardware tab's first visit and RESCAN).
function Invoke-HardwareScan {
    Log "Hardware scan (read-only)..."
    $raw = Invoke-HwCollect
    $rep = $null
    try { $rep = ConvertTo-HwReport $raw (Get-Date) ([bool]$SyncHash.IsHandheld) }
    catch { Write-DiagException "Hardware report" $_; $rep = @{ Failed = "$($_.Exception.Message)"; Checks = @(); Disks = @(); Summary = 'scan failed' } }
    foreach ($k in @($raw.Keys)) { if ("$k" -like 'ms.*') { Write-Diag "HW section $("$k".Substring(3)): $($raw[$k]) ms$(if ($raw["err.$("$k".Substring(3))"]) { " - $($raw["err.$("$k".Substring(3))"])" })" "ENGINE" } }
    if ($raw['TimedOut'] -eq 'an earlier scan') { Log "  - $($raw['err.script'])" }
    elseif ($raw['TimedOut']) { Log "  - Some hardware readings didn't answer within 45 s (stopped at: $($raw['TimedOut'])); the rest is shown." }
    $SyncHash.HwReport = $rep
    if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('HW') }
    Log "Hardware scan done: $($rep.Summary) ($($raw['Seconds']) s)"
}

function Start-RoninLoop ($SyncHash) {
    # 8.1: en-US formats and case rules on this thread too (a runspace starts each run with the host's culture; on
    # Turkish Windows -match 'i' never matches 'I'). See "0a" at the top of src/Ronin.ps1.
    try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US') } catch {}
    $script:LastSensorUpdate = [DateTime]::MinValue
    $script:LastDiagBeat = Get-Date
    # Liveness signal read by the UI watchdog (see the DispatcherTimer in Ronin.ps1). LastBeat is
    # stamped everywhere the engine proves it is still moving; CurrentOp names what it was doing
    # so a stall can be reported instead of just sitting there silently. Assignments are inline
    # (not a helper) on purpose: helpers must be added to $CoreFunctions to cross the runspace,
    # and a missed injection would silently disable the watchdog.
    $SyncHash.LastBeat = Get-Date
    $SyncHash.CurrentOp = "starting up"
    # What the registry / power helpers report back about the current tweak (described above Set-Reg).
    $Global:RoninFails = 0; $Global:RoninChanges = 0; $Global:RoninNoRecord = 0; $Global:RoninCleared = @(); $Global:RoninUndo = $null
    # Record this thread's ID so Write-Diag can tag engine-thread log lines
    try { $SyncHash.EngineThreadId = [System.Threading.Thread]::CurrentThread.ManagedThreadId } catch {}
    Write-Diag "Engine worker thread started (formats: $([System.Threading.Thread]::CurrentThread.CurrentCulture.Name))" "ENGINE"
    # CPU name straight from the registry (instant). It was a WMI Win32_Processor query that took
    # ~1 s of every startup, before the first audit could begin.
    $script:CpuName = "Unknown CPU"
    try {
        $n = (Get-ItemProperty -Path "HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0" -Name ProcessorNameString -ErrorAction Stop).ProcessorNameString
        if ($n) { $script:CpuName = $n.Trim() }
    } catch {}
    $script:LastPowerCheck = [DateTime]::MinValue
    $script:InStandby = $false
    if (!(Test-Path "$env:ProgramData\Ronin")) { New-Item -Path "$env:ProgramData\Ronin" -ItemType Directory -Force | Out-Null }
    
    Log "Ronin Core v8.1.0 Shogun Edition Online."

    # --- RE-HOME TWEAK SCRIPTBLOCKS INTO THIS (ENGINE) RUNSPACE ---
    # $RoninDB's Apply/Revert/Check scriptblocks were created on the UI thread and injected
    # here by reference. Executing UI-runspace scriptblocks on the engine thread is fragile:
    # after a handful of invocations the engine intermittently loses command resolution
    # ("X is not recognized" / "module could not be loaded"), so every tweak past that point
    # silently fails to apply. Recreating each scriptblock from its source text binds it to
    # THIS runspace, where the injected helper functions and default cmdlets always resolve
    # (the engine's own native code already works reliably, so re-homed blocks will too).
    try {
        $rehomed = 0
        foreach ($k in @($RoninDB.Keys)) {
            $e = $RoninDB[$k]
            foreach ($slot in 'Apply','Revert','Check') {
                if ($e.$slot -is [scriptblock]) { $e.$slot = [scriptblock]::Create($e.$slot.ToString()); $rehomed++ }
            }
        }
        Write-Diag "Re-homed $rehomed tweak scriptblocks into engine runspace" "ENGINE"
    } catch { Write-Diag "Scriptblock re-home failed: $($_.Exception.Message)" "ERROR" }

    while ($SyncHash.Running) {
        Try {
            if ($SyncHash.Window.Dispatcher.HasShutdownStarted) { break }
            # Modern-Standby guard: pause while the device is entering standby (Kernel-Power 506).
            # Was queried on EVERY loop pass (~27 ms each, forever); every 10 s is plenty.
            if (((Get-Date) - $script:LastPowerCheck).TotalSeconds -ge 10) {
                $script:LastPowerCheck = Get-Date
                try {
                    $lastPowerEvent = Get-WinEvent -ProviderName "Microsoft-Windows-Kernel-Power" -MaxEvents 1 -ErrorAction SilentlyContinue
                    $script:InStandby = [bool]($lastPowerEvent -and $lastPowerEvent.Id -eq 506)
                } catch { $script:InStandby = $false }
            }
            if ($script:InStandby) { Start-Sleep -Seconds 5; $script:LastPowerCheck = [DateTime]::MinValue; continue }
            
            $SleepDuration = 1000 
            
            if ($SyncHash.JobQueue.Count -gt 0) {
                $SleepDuration = 50 
                $job = $SyncHash.JobQueue.Dequeue()
                $jobDesc = if ($job -is [string]) { $job } elseif ($job -is [System.Collections.IEnumerable]) { "BATCH[$($job.Count) items]" } else { "$($job.GetType().Name)" }
                Write-Diag "Job dequeued: $jobDesc (queue depth now $($SyncHash.JobQueue.Count))" "ENGINE"
                # 8.0: CurrentJob = WHICH job is running (Submit-RoninJob's duplicate check). CurrentOp may be
                # overwritten with progress ("Install 7zip.7zip (1/3)"), which used to defeat that check.
                $SyncHash.LastBeat = Get-Date; $SyncHash.CurrentOp = $jobDesc; $SyncHash.CurrentJob = $jobDesc
                $jobStart = Get-Date
                
                if ($job -eq "INIT") { Update-Tweaks; Invoke-ResetCheck; Invoke-DriveHealthCheck }   # 8.1: a red banner only if a drive reports failing
                elseif ($job -eq "HW_SCAN") { Invoke-HardwareScan }   # 8.1 Hardware tab: read-only, in a timed side runspace
                elseif ($job -eq "AUDIT_SYSTEM") { if ($SyncHash.SlowCheckCache) { $SyncHash.SlowCheckCache.Clear() }; Update-Tweaks }
                elseif ($job -eq "RESTART_EXPLORER") { Log "Restarting Explorer..."; Restart-Explorer }
                elseif ($job -eq "LOG_HANDHELD") { Log "Handheld Detected. Optimizations ready." }
                
                elseif ($job -eq "BOOT_UEFI") {
                    Log "SYSTEM: Rebooting to UEFI Firmware..."
                    Start-Sleep -Seconds 1
                    Start-Process "shutdown.exe" -ArgumentList "/r /fw /t 0" -NoNewWindow
                }
                elseif ($job -eq "BOOT_RECOVERY") {
                    Log "SYSTEM: Rebooting to Advanced Recovery..."
                    Start-Sleep -Seconds 1
                    Start-Process "shutdown.exe" -ArgumentList "/r /o /t 0" -NoNewWindow
                }
                # (REVERT_ALL removed in 7.5.0: "Reset All" now builds a normal revert batch from the
                # applied ledger in the controller - see Get-ResetAllBatch - so it gets the Check
                # gate, per-tweak verification, one Explorer restart and the summary dialog.)

                elseif ($job -is [System.Collections.IEnumerable] -and $job -isnot [string] -and $job -isnot [System.Collections.DictionaryEntry]) {
                    if ($job.Count -gt 0) {
                        $firstItem = $job[0]

                        if ($firstItem -is [PSCustomObject] -or $firstItem -is [System.Collections.DictionaryEntry] -or $firstItem -is [System.Collections.Hashtable]) {
                            $safeModeRef = [ref]$false
                            $total = $job.Count
                            
                            $SyncHash.Window.Dispatcher.Invoke({ 
                                if ($SyncHash.SafeMode) { $safeModeRef.Value = [bool]$SyncHash.SafeMode.IsChecked }
                                $SyncHash.ProgBar.Visibility = "Visible"
                                $SyncHash.ProgBar.Maximum = $total
                                $SyncHash.ProgBar.Value = 0
                                $tabs = $SyncHash.Window.FindName("MainTabs")
                                if ($tabs) { $tabs.IsEnabled = $false; $tabs.Opacity = 0.5 }
                            })
                            
                            if ($safeModeRef.Value) {
                                Log "Creating System Restore Point (up to 90s)..."
                                New-RoninRestorePoint "Ronin Pre-Flight" | Out-Null
                            }
                            
                            $count = 0
                            $rebootTriggered = $false
                            $restartShell = $false   # set by tweaks flagged Explorer=$true; restart ONCE after the batch
                            $applied = 0; $reverted = 0; $skipped = 0; $failed = 0; $failedKeys = @(); $manualKeys = @()

                            foreach ($taskItem in $job) {
                                $count++; $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Value = $count })
                                if ($count % 5 -eq 0) { Start-Sleep -Milliseconds 2 }
                                # Per-task liveness beat. WITHOUT this the watchdog is unusable: the
                                # loop-bottom heartbeat can't fire while a single slow tweak runs
                                # (CompactOS ~35s, DISM ResetBase minutes), so a legitimate long
                                # operation would look exactly like a deadlock and raise a false alarm.
                                $SyncHash.LastBeat = Get-Date
                                $SyncHash.CurrentOp = "$($taskItem.Action) $($taskItem.Key) ($count/$total)"
                                # This tweak is about to change: its cached audit result is now stale.
                                if ($SyncHash.SlowCheckCache) { $SyncHash.SlowCheckCache.Remove("audit:$($taskItem.Key)") }

                                Try {
                                    $dbEntry = $RoninDB[$taskItem.Key]
                                    if ($dbEntry) {
                                        if ($dbEntry.Check) {
                                            $currentState = & { $ErrorActionPreference='SilentlyContinue'; & $dbEntry.Check }
                                            if ($taskItem.Action -eq "Apply") {
                                                $target = if ($taskItem.Value -ne $null) { $taskItem.Value } else { $true }
                                                if ($target -is [int] -and $target -lt 0) { 
                                                    Log "Skipping $($taskItem.Key) (Invalid or Unselected State)."
                                                    $skipped++; continue
                                                }
                                                if ("$currentState" -eq "$target") {
                                                    # On, but on record as unfinished: it is complete again.
                                                    foreach ($r in (Get-AppliedLedger)) { if ($r.Key -eq $taskItem.Key -and $r.Unfinished) { Add-AppliedMark $r.Key -KeepDate } }
                                                    $skipped++; Log "Skipping $($taskItem.Key) (Already Optimized)."; if ($dbEntry.SlowCheck -and $SyncHash.SlowCheckCache) { $SyncHash.SlowCheckCache["audit:$($taskItem.Key)"] = $currentState }; continue
                                                }
                                            } else {
                                                if ("$currentState" -eq "$false") {
                                                    # "Off" isn't always "nothing to undo": a half-undone tweak reads off too.
                                                    $left = if (Test-AppliedMark $taskItem.Key) { Test-RoninLeft $taskItem.Key }
                                                    $otherPause = $false
                                                    if ($dbEntry.Expires) {
                                                        # Another pause goes first if it is active, or was put on top of this one (what it saved is dated later):
                                                        # undoing that one last would bring this pause back.
                                                        foreach ($k in @($RoninDB.Keys)) {
                                                            if ($k -eq $taskItem.Key -or -not $RoninDB[$k].Expires) { continue }
                                                            $onTop = (Test-AppliedMark $k) -and [string]::CompareOrdinal("$(Get-OriginalState "$k.UP2")", "$(Get-OriginalState "$($taskItem.Key).UP2")") -gt 0
                                                            if ($onTop -or (& $RoninDB[$k].Check)) { $otherPause = $true }
                                                        }
                                                    }
                                                    $step = Get-UndoStep $taskItem.Key (Get-AppliedLedger) ($left -ne 'No') $otherPause
                                                    if ($step -eq 'Run' -and $left -eq 'Unsure') { $step = 'Unsure' }      # for the whole tweak, before anything is written
                                                    if ($step -eq 'Run') { Log "$($taskItem.Key) reads as off, but some of its settings may still be changed, so it is undone anyway." }
                                                    else {
                                                        if ($step -eq 'Forget') {
                                                            Remove-AppliedMark $taskItem.Key
                                                            # Nothing of Ronin's left: the next Apply must record what this PC has by then.
                                                            if ($left -eq 'No') { foreach ($id in @(Get-OriginalState $taskItem.Key -Names)) { Clear-OriginalState $id } }
                                                            Log "Skipping $($taskItem.Key) rollback: it is already off or was set to something else since, and that is left alone. Taken off Ronin's list."
                                                        }
                                                        elseif ($step -eq 'Wait') { Log "Skipping $($taskItem.Key) rollback: it isn't what is pausing updates right now, so nothing was changed. It stays on Ronin's list." }
                                                        elseif ($step -eq 'Unsure') { Log "Skipping $($taskItem.Key) rollback: nothing was changed. An older Ronin applied this and didn't note in which power plan, so Ronin can't tell if the values in use now are its own. It stays on Ronin's list. To put the original back in this plan, apply the tweak and undo it." }
                                                        else { Log "Skipping $($taskItem.Key) rollback (already at default)." }
                                                        $skipped++; if ($dbEntry.SlowCheck -and $SyncHash.SlowCheckCache) { $SyncHash.SlowCheckCache["audit:$($taskItem.Key)"] = $currentState }; continue
                                                    }
                                                }
                                            }
                                            # (8.0: a SKIPPED slow tweak keeps the fresh result just read above as its
                                            # audit cache entry. It used to stay dropped, so the re-audit after every
                                            # batch re-ran each slow Check in the tab - e.g. two scheduled-task Checks,
                                            # ~1.5 s each, on every Privacy Apply - for tweaks the batch never touched.)
                                        }
                                        if ($taskItem.Action -eq "Apply" -and $dbEntry.Apply) { 
                                            Log "APPLY: $($taskItem.Key)..."
                                            $applyStart = Get-Date
                                            $failedBefore = $failed; $changesBefore = $Global:RoninChanges
                                            try {
                                                if ($taskItem.Value -ne $null) { 
                                                    & { $ErrorActionPreference='Continue'; Invoke-Command -ScriptBlock $dbEntry.Apply -ArgumentList $taskItem.Value } | Out-Null
                                                } else { 
                                                    & { $ErrorActionPreference='Continue'; Invoke-Command -ScriptBlock $dbEntry.Apply } | Out-Null
                                                }
                                                $applyMs = [int]((Get-Date) - $applyStart).TotalMilliseconds
                                                # Verify by re-running Check
                                                $verified = $null
                                                if ($dbEntry.Check) { $verified = & { $ErrorActionPreference='SilentlyContinue'; & $dbEntry.Check } }
                                                if ($null -eq $verified) {
                                                    Log "  -> APPLY done ($($applyMs)ms, no Check defined)"; $applied++; Add-AppliedMark $taskItem.Key
                                                } elseif ("$verified" -eq "True" -or "$verified" -eq "1" -or ($null -ne $taskItem.Value -and "$verified" -eq "$($taskItem.Value)")) {
                                                    # Verified: checkbox tweaks return True/1; combo-box tweaks return their
                                                    # selected index, so accept a match against the value we just applied.
                                                    Log "  -> APPLY verified ($($applyMs)ms)"; $applied++; Add-AppliedMark $taskItem.Key
                                                } else {
                                                    Log "  -> APPLY ran but Check still reports not-applied. The tweak may be system-protected on this Windows build, blocked by group policy, or require a reboot to take effect."
                                                    $failed++; $failedKeys += $taskItem.Key
                                                }
                                            } catch {
                                                Log "  -> APPLY FAILED: $($_.Exception.Message)"
                                                Write-DiagException "Apply [$($taskItem.Key)]" $_
                                                $failed++; $failedKeys += $taskItem.Key
                                            }
                                            # Half an Apply still changed this PC: put it on record, so it can be undone.
                                            if ($failed -gt $failedBefore -and $Global:RoninChanges -gt $changesBefore) {
                                                Add-AppliedMark $taskItem.Key -Unfinished
                                                Log "  - Part of it was changed, so it is on Ronin's list as unfinished. You can undo it."
                                            } elseif ($failed -gt $failedBefore -and -not (Test-AppliedMark $taskItem.Key) -and (Test-RoninLeft $taskItem.Key) -eq 'No') {
                                                # Nothing was changed: what it saved must not be mistaken for this PC's original later on.
                                                foreach ($id in @(Get-OriginalState $taskItem.Key -Names)) { Clear-OriginalState $id }
                                            }
                                            if ($dbEntry.Reboot) { $rebootTriggered = $true }
                                            if ($dbEntry.Explorer) { $restartShell = $true }
                                        } elseif ($taskItem.Action -eq "Revert" -and $dbEntry.Revert) { 
                                            Log "REVERT: $($taskItem.Key)..."
                                            if ($dbEntry.Explorer) { $restartShell = $true }
                                            $revertStart = Get-Date
                                            $undone = $false; $undoFailed = $false
                                            $undo = @{ Look = $false; Left = $false; WasOn = (-not $dbEntry.Check -or "$currentState" -ne "$false"); Kept = @(); Wrote = @() }
                                            $failsBefore = $Global:RoninFails; $changesBefore = $Global:RoninChanges; $noRecordBefore = $Global:RoninNoRecord; $Global:RoninCleared = @()
                                            try {
                                                # One value that reads "on" is Ronin's by its own Check, which may count a missing value as on.
                                                if ($dbEntry.Spec -or $dbEntry.Parts -or -not $undo.WasOn) { $undo.Wrote = Get-RoninWrites $taskItem.Key }
                                                $Global:RoninUndo = $undo
                                                try { & { $ErrorActionPreference='Continue'; Invoke-Command -ScriptBlock $dbEntry.Revert } | Out-Null }
                                                finally { $Global:RoninUndo = $null }
                                                if ($undo.Kept.Count) { Log "  - Left alone, because it was changed after Ronin set it: $(@($undo.Kept | Select-Object -Unique) -join ', ')." }
                                                $revertMs = [int]((Get-Date) - $revertStart).TotalMilliseconds
                                                # Verify the revert exactly like Apply is verified. This used to log
                                                # "REVERT done" unconditionally - Adv_PhotoViewer and Sys_DupliDrive
                                                # "reverted" for months while changing nothing. Now every revert a
                                                # user runs either proves itself or names itself in the summary.
                                                $stillOn = $null
                                                if ($dbEntry.Check) { $stillOn = & { $ErrorActionPreference='SilentlyContinue'; & $dbEntry.Check } }
                                                $refused = $Global:RoninFails - $failsBefore
                                                $hadOriginal = $false; foreach ($c in $Global:RoninCleared) { if ($c.Value -ne 'ABSENT') { $hadOriginal = $true } }
                                                # A list's number says which step is chosen, and this PC's own setting can be step 1. So once a list's
                                                # original was put back (and read back), 1 doesn't mean "still on".
                                                $isOn = ("$stillOn" -eq "True" -or ("$stillOn" -eq "1" -and -not ($stillOn -is [int] -and $hadOriginal)))
                                                if ($isOn -and $undo.NotOurs) { $isOn = $false; Log "  - Ronin has no note of changing the power plan in use now, so that plan is left alone." }
                                                if ($isOn -and $dbEntry.UndoManual) {
                                                    # Only the user can finish this one (re-encrypting a drive), so the mark stays.
                                                    Log "  -> REVERT: $($dbEntry.RevertNote)"; $manualKeys += $taskItem.Key
                                                } elseif ($undo.OtherPlan) {
                                                    Log "  -> REVERT NOT FINISHED: another power plan on this PC still has these values, and Ronin only knows how to undo them there. Switch to the power plan you used before and press UNDO again."
                                                    $undoFailed = $true
                                                } elseif ($Global:RoninNoRecord -gt $noRecordBefore -and $refused -eq 0) {
                                                    Log "  -> REVERT: nothing was changed; this one has to be set by hand (see above)."; $manualKeys += $taskItem.Key; Remove-AppliedMark $taskItem.Key
                                                } elseif ($isOn -and $dbEntry.RevertNote -and -not $hadOriginal -and $refused -eq 0) {
                                                    # Already at the Windows default before Ronin. Say so plainly
                                                    # instead of reporting a policy/MDM failure that isn't real.
                                                    Log "  -> REVERT: $($dbEntry.RevertNote)"; $reverted++; $undone = $true
                                                } elseif ($isOn) {
                                                    Log "  -> REVERT ran but Check still reports applied. The setting may be enforced by group policy / an MDM profile, or need a reboot."
                                                    $undoFailed = $true
                                                } elseif ($refused -gt 0) {
                                                    Log "  -> REVERT INCOMPLETE: Windows refused $refused of its changes (named above), so part of this tweak is still in place."
                                                    $undoFailed = $true
                                                } else {
                                                    if ($null -eq $stillOn) { Log "  -> REVERT done ($($revertMs)ms, no Check defined)" } else { Log "  -> REVERT verified ($($revertMs)ms)" }
                                                    $reverted++; $undone = $true
                                                    if ($dbEntry.Reboot) { $rebootTriggered = $true }
                                                }
                                            } catch {
                                                Log "  -> REVERT FAILED: $($_.Exception.Message)"
                                                Write-DiagException "Revert [$($taskItem.Key)]" $_
                                                $undoFailed = $true
                                            }
                                            if ($undone) {
                                                Remove-AppliedMark $taskItem.Key
                                                if ($dbEntry.Twin -or $dbEntry.Shares) { Clear-PartnerMarks $taskItem.Key }
                                            }
                                            if ($undoFailed) {
                                                $failed++; $failedKeys += $taskItem.Key
                                                # Only another plan is left to undo: the plan in use is finished, so its own record is used up.
                                                if ($undo.OtherPlan -and $Global:RoninFails -eq $failsBefore) { $Global:RoninCleared = @() }
                                                # Keep this PC's originals and the mark, so trying again restores the real thing. A setting that Ronin
                                                # never applied, and that this undo didn't change either, stays off Ronin's list.
                                                foreach ($c in $Global:RoninCleared) { Save-OriginalState $c.Id $c.Value }
                                                if ((Test-AppliedMark $taskItem.Key) -or $Global:RoninChanges -gt $changesBefore) { Add-AppliedMark $taskItem.Key -Unfinished }
                                            }
                                        }
                                    }
                                } Catch { 
                                    Log "ERROR on $($taskItem.Key): $($_.Exception.Message)"
                                    Write-DiagException "Task processing [$($taskItem.Key)]" $_
                                    $failed++; $failedKeys += $taskItem.Key
                                }
                            }
                            
                            # --- BATCH SUMMARY ---
                            $summaryLine = "Batch complete: $applied applied, $reverted reverted, $skipped already-optimal, $failed failed/incomplete."
                            if ($manualKeys.Count) { $summaryLine += " $($manualKeys.Count) to finish by hand: $($manualKeys -join ', ')." }
                            Log $summaryLine
                            if ($failed -gt 0 -and $failedKeys.Count -gt 0) { Log ("  Needs attention: " + (($failedKeys | Select-Object -Unique) -join ", ")) }

                            # One announced shell restart for the whole batch, before the re-audit so the
                            # audit reads the settled state. Previously Gallery/Home each force-killed
                            # Explorer mid-batch - a blank screen that users read as a crash.
                            if ($restartShell) {
                                # 7.6 "Only when I click a button": never prompt from the engine (no modals
                                # here) - show the non-modal Explorer banner and let the user choose.
                                if ($SyncHash.Settings -and $SyncHash.Settings.ExplorerRestart -eq 'ask') {
                                    Log "Taskbar / Start / Explorer changes are ready - restart Explorer from the banner above when it suits you."
                                    if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('EXPLORER_BANNER') }
                                } else { Restart-Explorer }
                            }

                            # Settle the batch FIRST (re-audit + UI refresh) so the summary dialog appears on
                            # an idle UI and its OK button closes instantly instead of competing with the audit.
                            Start-Sleep -Milliseconds 750
                            Update-Tweaks
                            try { if ($Global:SnapshotCache.Count -gt 0) { $Global:SnapshotCache | ConvertTo-Json -Depth 2 | Set-Content $Global:SnapshotFile -Force } } catch {}
                            $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Visibility = "Collapsed"; if ($rebootTriggered -and $SyncHash.RebootBanner) { $SyncHash.RebootBanner.Visibility = "Visible" } })

                            # The summary dialog is built by the UI (Show-BatchSummary in src/Ronin.ps1). The engine
                            # never creates windows or attaches handlers: an engine-runspace OK/Close handler
                            # can hang the UI thread (invariant 12). Publish the numbers, ask the UI, move on.
                            $SyncHash.BatchSummary = @{ Applied = $applied; Reverted = $reverted; Skipped = $skipped; Failed = $failed; FailedKeys = @($failedKeys); ManualKeys = @($manualKeys) }
                            if ($SyncHash.ShowBatchSummary) { [void]$SyncHash.Window.Dispatcher.BeginInvoke($SyncHash.ShowBatchSummary) }
                            [System.GC]::Collect()
                        }
                    }
                }
                
                elseif ($job -eq "MAINT_SFC") { Log "Running SFC..."; Start-Process "cmd.exe" -ArgumentList "/k sfc /scannow" }
                elseif ($job -eq "MAINT_DISM") { Log "Running DISM..."; Start-Process "cmd.exe" -ArgumentList "/k dism /online /cleanup-image /restorehealth" }
                elseif ($job -eq "MAINT_CLEAN") { Log "Cleaning Temp..."; Remove-Item "$env:TEMP\*" -Recurse -Force -ErrorAction SilentlyContinue }
                elseif ($job -eq "MAINT_UPDATE") { Log "Cleaning Updates..."; Start-Process "cmd.exe" -ArgumentList "/k dism /online /cleanup-image /startcomponentcleanup" }
                elseif ($job -eq "MAINT_NET") { Log "Resetting Network..."; Start-Process "ipconfig" "/flushdns" -Wait; Start-Process "netsh" "winsock reset" -Wait }
                elseif ($job -eq "MAINT_WURESET") {
                    Log "Resetting Windows Update (services + download cache)..."
                    # '&' (not '&&') so the chain continues even if a service is already stopped.
                    # The old version stopped cryptSvc and never restarted it (broke cert checks
                    # until reboot) and never cleared the SoftwareDistribution cache.
                    Start-Process "cmd.exe" -ArgumentList "/k net stop wuauserv & net stop cryptSvc & net stop bits & rd /s /q %systemroot%\SoftwareDistribution.old 2>nul & ren %systemroot%\SoftwareDistribution SoftwareDistribution.old & net start cryptSvc & net start bits & net start wuauserv & echo. & echo Windows Update reset complete. Reboot recommended."
                }
                elseif ($job -eq "MAINT_STORERESET") { 
                    Log "Resetting Microsoft Store..."
                    [void](Invoke-RoninProcess "powershell" "-Command `"Get-AppxPackage -allusers Microsoft.WindowsStore | Foreach {Add-AppxPackage -DisableDevelopmentMode -Register `"`$(`$_.InstallLocation)\AppXManifest.xml`"`}`"" 15)
                    Log "Store Reset Complete."
                }
                elseif ($job -eq "MAINT_DRIVERS") {
                    # 8.0 fix: the old fallback ran "winget upgrade Nvidia.GeForceExperience" /
                    # "AMD.Adrenalin.Edition" - neither ID exists in winget (verified against
                    # microsoft/winget-pkgs), so on PCs without the vendor app this silently did
                    # nothing. It also only looked at the FIRST GPU, which on gaming laptops is the
                    # integrated one. Now: every GPU is checked (discrete vendor first); the vendor's
                    # own app opens if installed, otherwise the vendor's official driver page opens in
                    # the browser - through explorer.exe, so the browser doesn't run as administrator.
                    Log "Checking your graphics hardware..."
                    $gpuNames = @(); foreach ($vc in @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)) { if ($vc.Name) { $gpuNames += "$($vc.Name)" } }
                    $nv = $null; $amd = $null; $intel = $null
                    foreach ($gn in $gpuNames) { if (-not $nv -and $gn -match 'NVIDIA') { $nv = $gn } elseif (-not $amd -and $gn -match 'AMD|Radeon') { $amd = $gn } elseif (-not $intel -and $gn -match 'Intel') { $intel = $gn } }
                    $vendorApp = $null; $page = $null; $label = $null
                    if ($nv) {
                        $label = "NVIDIA ($nv)"; $page = "https://www.nvidia.com/en-us/geforce/drivers/"
                        foreach ($c in @("$env:ProgramFiles\NVIDIA Corporation\NVIDIA App\CEF\NVIDIA App.exe", "$env:ProgramFiles\NVIDIA Corporation\NVIDIA GeForce Experience\NVIDIA GeForce Experience.exe")) { if (-not $vendorApp -and (Test-Path -LiteralPath $c)) { $vendorApp = $c } }
                    } elseif ($amd) {
                        $label = "AMD ($amd)"; $page = "https://www.amd.com/en/support/download/drivers.html"
                        $c = "$env:ProgramFiles\AMD\CNext\CNext\RadeonSoftware.exe"; if (Test-Path -LiteralPath $c) { $vendorApp = $c }
                    } elseif ($intel) {
                        $label = "Intel ($intel)"; $page = "https://www.intel.com/content/www/us/en/support/detect.html"
                    }
                    if ($vendorApp) { Log "$label - opening the vendor app; use its Drivers page to update."; Start-Process $vendorApp }
                    elseif ($page) { Log "$label - no vendor app installed, so opening the official driver page in your browser."; Start-Process "explorer.exe" -ArgumentList $page }
                    else { Log "No NVIDIA, AMD or Intel graphics found - opening Windows Update's optional (driver) updates."; Start-Process "ms-settings:windowsupdate-optionalupdates" }
                }
                elseif ($job -eq "MAINT_RESTORE") { Log "Creating Restore Point (up to 90s)..."; New-RoninRestorePoint "Ronin Manual Restore" | Out-Null }
                elseif ($job -eq "MAINT_RECLAIM") {
                    # Deep space reclaim: Windows.old + DISM /ResetBase (permanent).
                    # 8.0: the confirmation is the UI's two-step button (src/Ronin.ps1, Btn_Reclaim) and
                    # this job is only queued after it. It used to show a MODAL MessageBox from here,
                    # through Dispatcher.Invoke - the engine-modal pattern behind earlier freezes
                    # (invariants 2 and 12). ronin-build now rejects any MessageBox in the engine.
                    $result = "Yes"
                    if ($result -eq "Yes") {
                        $before = (Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue).Free
                        Log "RECLAIM: Starting deep clean (this can take 10-30 minutes - watch this console)..."
                        # 1. Windows.old via cleanmgr's documented 'Previous Installations' handler
                        #    (avoids ACL battles with takeown/icacls, which are also AV heuristics)
                        if (Test-Path "$env:SystemDrive\Windows.old") {
                            Log "RECLAIM: Removing Windows.old..."
                            $vc = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches"
                            foreach ($cat in "Previous Installations","Temporary Setup Files") {
                                if (Test-Path "$vc\$cat") { Set-ItemProperty -Path "$vc\$cat" -Name "StateFlags0117" -Value 2 -Type DWord -Force -ErrorAction SilentlyContinue }
                            }
                            [void](Invoke-RoninProcess "cleanmgr.exe" "/sagerun:117" 60)
                        } else { Log "RECLAIM: No Windows.old found (skipping)." }
                        # 2. Deep component-store clean
                        Log "RECLAIM: Compressing superseded updates (DISM ResetBase)..."
                        [void](Invoke-RoninProcess "dism" "/Online /Cleanup-Image /StartComponentCleanup /ResetBase" 120)
                        $after = (Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue).Free
                        if ($before -and $after) {
                            $freedGB = [Math]::Round(($after - $before) / 1GB, 2)
                            if ($freedGB -lt 0) { $freedGB = 0 }
                            Log "RECLAIM COMPLETE: Freed $freedGB GB of disk space."
                        } else { Log "RECLAIM COMPLETE." }
                    } else { Log "Reclaim Space cancelled." }
                }
                # 8.0: the REAL Desktop (OneDrive's Desktop backup moves it - %USERPROFILE%\Desktop may not exist), and a
                # plain message when there's no report (a desktop PC has no battery) instead of opening a missing file.
                # 8.1: -NoNewWindow (Ronin's own minimised console), not -WindowStyle Hidden - the launcher avoids hidden
                # windows because AV heuristics read them as evasion.
                elseif ($job -eq "MAINT_BATTERY") { Log "Battery Report..."; $rpt = Join-Path ([Environment]::GetFolderPath('Desktop')) "battery_report.html"; Start-Process "powercfg" "/batteryreport /output `"$rpt`"" -Wait -NoNewWindow; if (Test-Path $rpt) { Start-Process $rpt; Log "  - Saved to your Desktop: battery_report.html" } else { Log "  - No battery report: this PC has no battery Windows can report on." } }
                elseif ($job -eq "MAINT_SLEEP") { Log "Sleep Study..."; $rpt = Join-Path ([Environment]::GetFolderPath('Desktop')) "sleep_study.html"; Start-Process "powercfg" "/sleepstudy /output `"$rpt`"" -Wait -NoNewWindow; if (Test-Path $rpt) { Start-Process $rpt; Log "  - Saved to your Desktop: sleep_study.html" } else { Log "  - No sleep study: it needs Modern Standby (most laptops and handhelds; not most desktops)." } }
                elseif ($job -eq "MAINT_OPEN_BACKUPS") { Log "Opening Snapshot Folder..."; Invoke-Item "$env:ProgramData\Ronin" -ErrorAction SilentlyContinue }
                elseif ($job -eq "MAINT_GPURESET") {
                    Log "INITIATING GPU STACK RESET..."
                    Get-Process -Name "clinfo", "amdocl*", "nvcontainer*", "RadeonSoftware", "NVIDIA Web Helper", "Steam", "EpicGamesLauncher" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                    $paths = @("$env:LOCALAPPDATA\NVIDIA\GLCache", "$env:LOCALAPPDATA\NVIDIA\DXCache", "$env:LOCALAPPDATA\AMD\DxCache", "$env:LOCALAPPDATA\AMD\GLCache", "$env:LOCALAPPDATA\AMD\OclCache", "$env:LOCALAPPDATA\Intel\ShaderCache", "$env:LOCALAPPDATA\Intel\GPUCache", "$env:LOCALAPPDATA\D3DSCache", "$env:ProgramData\NVIDIA Corporation\NV_Cache")
                    foreach ($p in $paths) { if(Test-Path $p){ Remove-Item "$p\*" -Recurse -Force -ErrorAction SilentlyContinue } }
                    # 8.0: was "cleanmgr /autoclean /d C: /verylowdisk" - a full, unscoped Disk Cleanup with
                    # Windows' default selections, nothing to do with the GPU. Now only the DirectX shader
                    # cache, through Ronin's own Disk Cleanup profile 119.
                    $d3d = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches\D3D Shader Cache"
                    if (Test-Path $d3d) {
                        try { Set-ItemProperty -Path $d3d -Name "StateFlags0119" -Value 2 -Type DWord -Force -ErrorAction Stop; [void](Invoke-RoninProcess "cleanmgr.exe" "/sagerun:119" 30) } catch {}
                    }
                    [void](Invoke-RoninProcess "pnputil" "/scan-devices" 10)
                    Log "GPU Stack Reset Complete. Restart Recommended."
                }
                elseif ($job -eq "MAINT_SHADER") {
                    # 8.0: covers the same caches as the GPU stack reset (it used to clear only NVIDIA's
                    # OpenGL cache, AMD's DX cache and Intel's - missing NVIDIA's DirectX cache and Windows'
                    # own D3D cache, the ones most games use). Caches rebuild themselves as games run.
                    Log "Clearing GPU shader caches (games rebuild them on next launch)..."
                    $freed = 0
                    foreach ($sc in @("$env:LOCALAPPDATA\NVIDIA\DXCache", "$env:LOCALAPPDATA\NVIDIA\GLCache", "$env:ProgramData\NVIDIA Corporation\NV_Cache",
                                      "$env:LOCALAPPDATA\AMD\DxCache", "$env:LOCALAPPDATA\AMD\DxcCache", "$env:LOCALAPPDATA\AMD\GLCache", "$env:LOCALAPPDATA\AMD\VkCache",
                                      "$env:LOCALAPPDATA\Intel\ShaderCache", "$env:LOCALAPPDATA\D3DSCache")) {
                        if (Test-Path -LiteralPath $sc) {
                            try { $freed += (Get-ChildItem -LiteralPath $sc -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum } catch {}
                            Remove-Item -Path "$sc\*" -Recurse -Force -ErrorAction SilentlyContinue
                        }
                    }
                    Log "Shader caches cleared (about $([Math]::Round($freed / 1MB)) MB; files in use by a running game are skipped)."
                }
                elseif ($job -eq "MAINT_VCREDIST") {
                    # 8.1: Ronin never probes the internet itself (zero network). Offline, winget's exit code gives the reason (Get-WingetResult), as in Install Apps.
                    # 8.0: x64 AND x86 (32-bit games - most "MSVCP140.dll missing" errors - need the x86 runtime),
                    # with the same non-interactive, exact-ID flags as Install Apps (winget could otherwise sit on
                    # an invisible prompt). Both IDs verified in winget-pkgs 2026-11-20.
                    foreach ($vc in @("Microsoft.VCRedist.2015+.x64", "Microsoft.VCRedist.2015+.x86")) {
                        Log "Installing $vc..."
                        $rc = Invoke-RoninProcess "winget" @("install", "--id", $vc, "--exact", "--source", "winget", "--silent", "--disable-interactivity", "--accept-source-agreements", "--accept-package-agreements") 30
                        # 8.1: the same plain-English results as Install Apps (Get-WingetResult: "installed - restart your
                        # PC to finish", "another installation is running"... instead of a bare hex code). No --no-upgrade
                        # here on purpose: this button exists to bring the runtimes up to date.
                        # ($null = couldn't start / still running: Invoke-RoninProcess has already said which.)
                        if ($null -ne $rc) {
                            $vr = Get-WingetResult $rc
                            Log "  -> $($vr.Text)"
                            Write-Diag ("VCREDIST ${vc}: exit 0x{0:X8} -> $($vr.Kind)" -f [int]$rc) "ENGINE"
                        }
                    }
                }
                elseif ($job -eq "MAINT_DISKCLEAN") {
                    # 8.0 fix: "/sagerun:1" only cleans what an earlier "/sageset:1" ticked - and nothing
                    # ever ticked anything, so this ran Disk Cleanup with every box empty. Ronin now ticks
                    # its OWN profile (118, inert unless run) with a SAFE list only: temp files, caches,
                    # logs and crash dumps. Never Downloads, the Recycle Bin, Windows.old, old drivers,
                    # update rollback files, or the Reset-this-PC image.
                    $vc = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches"
                    $safe = @("Active Setup Temp Folders", "D3D Shader Cache", "Delivery Optimization Files", "Diagnostic Data Viewer database files",
                              "Downloaded Program Files", "Feedback Hub Archive log files", "Internet Cache Files", "Old ChkDsk Files",
                              "RetailDemo Offline Content", "Setup Log Files", "System error memory dump files", "System error minidump files",
                              "Temporary Files", "Thumbnail Cache", "Windows Error Reporting Files", "Windows Reset Log Files", "Windows Upgrade Log Files")
                    $cats = 0
                    foreach ($cat in $safe) { if (Test-Path "$vc\$cat") { try { Set-ItemProperty -Path "$vc\$cat" -Name "StateFlags0118" -Value 2 -Type DWord -Force -ErrorAction Stop; $cats++ } catch {} } }
                    $before = (Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue).Free
                    Log "Disk Cleanup: cleaning $cats safe categories (temp files, caches, logs, crash dumps)..."
                    try {
                        $p = Start-Process "cleanmgr.exe" -ArgumentList "/sagerun:118" -PassThru
                        $null = $p.Handle; $t0 = Get-Date
                        while (-not $p.WaitForExit(1000)) { $SyncHash.LastBeat = Get-Date; if (((Get-Date) - $t0).TotalMinutes -ge 30) { break } }
                        $after = (Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue).Free
                        if ($before -and $after) { $freed = [Math]::Max(0, [Math]::Round(($after - $before) / 1GB, 2)); Log "Disk Cleanup complete: freed $freed GB." } else { Log "Disk Cleanup complete." }
                    } catch { Log "Disk Cleanup couldn't start: $($_.Exception.Message)" }
                }
                elseif ($job -eq "MAINT_TRIM") { 
                    Log "Starting SSD Health Audit..."
                    $health = "Unknown"
                    try {
                        $pd = Get-Partition -DriveLetter C | Get-Disk | Get-PhysicalDisk
                        $stats = Get-StorageReliabilityCounter -PhysicalDisk $pd
                        if ($stats.Wear -ne $null) { 
                            $pct = 100 - $stats.Wear
                            $health = "$pct%"
                        }
                    } catch { $health = "Not Reported by Controller" }
                    Log "Primary Drive Health: $health"
                    # 8.0: TRIM works on BitLocker drives (Windows' own weekly Optimize Drives retrims them), so the
                    # old "Skip TRIM: BitLocker Encrypted" made this do nothing on every PC with device encryption on.
                    Log "Forcing TRIM cycle..."
                    Start-Process "powershell" -ArgumentList "Optimize-Volume -DriveLetter C -ReTrim -Verbose; Pause"
                }
                elseif ($job -eq "MAINT_ICON") {
                    # 8.0 fix: Windows 10/11 keep the icon cache in Explorer\iconcache_*.db; the old code only
                    # deleted the legacy IconCache.db, so the rebuild changed nothing on current Windows. It
                    # also started explorer.exe itself every time (from this ELEVATED engine) instead of
                    # letting Windows respawn the shell as the user - same respawn logic as Restart-Explorer.
                    Log "Rebuilding the icon cache (the taskbar and desktop blink for a moment)..."
                    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                    $cleared = 0
                    $cacheFiles = @(Get-Item -LiteralPath "$env:LOCALAPPDATA\IconCache.db" -Force -ErrorAction SilentlyContinue) + @(Get-ChildItem -LiteralPath "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -Filter "iconcache_*.db" -Force -ErrorAction SilentlyContinue)
                    foreach ($fi in $cacheFiles) { if ($fi) { try { Remove-Item -LiteralPath $fi.FullName -Force -ErrorAction Stop; $cleared++ } catch {} } }
                    $back = $false
                    for ($i = 0; $i -lt 20; $i++) { Start-Sleep -Milliseconds 250; if (Get-Process explorer -ErrorAction SilentlyContinue) { $back = $true; break } }
                    if (-not $back) { try { Start-Process "explorer.exe" -ErrorAction Stop } catch { Log "  - Could not start Explorer: press Ctrl+Shift+Esc > Run new task > explorer." } }
                    Log "Icon cache rebuilt ($cleared cache file(s) cleared). If an icon still looks wrong, sign out and back in."
                }
                # 8.0: DISM first, then SFC (Microsoft's own order: SFC repairs from the component store DISM fixes), and
                # "&" not "&&" - SFC's non-zero exit after finding problems used to skip DISM, the step that fixes them.
                elseif ($job -eq "REPAIR_FULL") { Log "Full Repair (DISM RestoreHealth, then SFC, then a CHKDSK scan)..."; Start-Process "cmd.exe" -ArgumentList "/k dism /online /cleanup-image /restorehealth & sfc /scannow & chkdsk C: /scan" }
                elseif ($job -eq "DEBLOAT_SCAN") {
                    Log "DEBLOAT: Scanning installed apps (a few seconds)..."
                    # Never shown - removing these breaks Windows, the Store, winget, or Ronin itself
                    $dbProtected = @(
                        "Microsoft.WindowsStore","Microsoft.DesktopAppInstaller","Microsoft.SecHealthUI",
                        "Microsoft.WindowsTerminal","Microsoft.AAD.BrokerPlugin","Microsoft.AccountsControl",
                        "Microsoft.Windows.ShellExperienceHost","Microsoft.Windows.StartMenuExperienceHost",
                        "Microsoft.Windows.Search","Microsoft.UI.Xaml","Microsoft.VCLibs","Microsoft.NET",
                        "Microsoft.WindowsAppRuntime","Microsoft.Win32WebViewHost","Microsoft.MicrosoftEdge",
                        "Microsoft.EdgeWebView","MicrosoftWindows.Client","Microsoft.Windows.CloudExperienceHost",
                        "Microsoft.ApplicationCompatibilityEnhancements","Microsoft.AV1VideoExtension",
                        "Microsoft.HEVCVideoExtension","Microsoft.VP9VideoExtensions","Microsoft.WebpImageExtension",
                        "Microsoft.HEIFImageExtension","Microsoft.RawImageExtension","Microsoft.StorePurchaseApp",
                        "Microsoft.Services.Store.Engagement","Microsoft.XboxGameCallableUI","Microsoft.Windows.NarratorQuickStart",
                        # 8.0: infrastructure the scan used to OFFER under raw package names (found on the dev PC):
                        # display-language packs, the Windows App Runtime's other package names, winget's own
                        # sources (Install Apps + the VC++ button need them), Game Pass' Gaming Services,
                        # media codecs, handwriting recognition, the widgets runtime, and WSL.
                        "Microsoft.LanguageExperiencePack","Microsoft.Ink.Handwriting","Microsoft.WinAppRuntime",
                        "MicrosoftCorporationII.WinAppRuntime","Microsoft.Winget.","Microsoft.GamingServices",
                        "Microsoft.WebMediaExtensions","Microsoft.MPEG2VideoExtension","Microsoft.AVCEncoderVideoExtension",
                        "Microsoft.DolbyAudioExtensions","Microsoft.WidgetsPlatformRuntime","MicrosoftCorporationII.WindowsSubsystemForLinux"
                    )
                    # Pre-checked junk. Xbox/Game Bar apps deliberately NOT pre-checked (handheld users need Game Pass).
                    $dbRecommended = @(
                        "Microsoft.BingNews","Microsoft.BingWeather","Microsoft.BingSearch","Microsoft.GetHelp",
                        "Microsoft.Getstarted","Microsoft.MicrosoftOfficeHub","Microsoft.MicrosoftSolitaireCollection",
                        "Microsoft.People","Microsoft.SkypeApp","Microsoft.Wallet","Microsoft.WindowsFeedbackHub",
                        "Microsoft.WindowsMaps","Microsoft.ZuneVideo","Microsoft.MixedReality.Portal",
                        "Microsoft.Microsoft3DViewer","MSTeams","MicrosoftTeams","Clipchamp.Clipchamp",
                        "Microsoft.OutlookForWindows","Microsoft.PowerAutomateDesktop","Microsoft.Todos",
                        "MicrosoftCorporationII.MicrosoftFamily","Microsoft.OneConnect","Microsoft.Print3D",
                        "SpotifyAB.SpotifyMusic","Disney.37853FC22B2CE","Netflix.Netflix","BytedancePte.Ltd.TikTok",
                        "king.com.CandyCrushSaga","king.com.CandyCrushSodaSaga","Facebook.Facebook","Facebook.InstagramBeta",
                        "7EE7776C.LinkedInforWindows","AmazonVideo.PrimeVideo"
                    )
                    $dbFriendly = @{
                        "Microsoft.BingNews"="Microsoft News"; "Microsoft.BingWeather"="Weather"; "Microsoft.BingSearch"="Bing Search";
                        "Microsoft.GetHelp"="Get Help"; "Microsoft.Getstarted"="Tips / Get Started"; "Microsoft.MicrosoftOfficeHub"="Office Hub (M365 promo)";
                        "Microsoft.MicrosoftSolitaireCollection"="Solitaire Collection"; "Microsoft.People"="People"; "Microsoft.SkypeApp"="Skype";
                        "Microsoft.Wallet"="Microsoft Wallet"; "Microsoft.WindowsFeedbackHub"="Feedback Hub"; "Microsoft.WindowsMaps"="Windows Maps";
                        "Microsoft.ZuneVideo"="Movies & TV"; "Microsoft.ZuneMusic"="Windows Media Player"; "Microsoft.MixedReality.Portal"="Mixed Reality Portal";
                        "Microsoft.Microsoft3DViewer"="3D Viewer"; "MSTeams"="Microsoft Teams"; "MicrosoftTeams"="Microsoft Teams (Classic)";
                        "Clipchamp.Clipchamp"="Clipchamp Video Editor"; "Microsoft.OutlookForWindows"="Outlook (new)"; "Microsoft.PowerAutomateDesktop"="Power Automate";
                        "Microsoft.Todos"="Microsoft To Do"; "MicrosoftCorporationII.MicrosoftFamily"="Family Safety"; "Microsoft.OneConnect"="Mobile Plans";
                        "Microsoft.Print3D"="Print 3D"; "Microsoft.Office.OneNote"="OneNote (Store)"; "Microsoft.WindowsAlarms"="Clock & Alarms";
                        "Microsoft.WindowsCamera"="Camera"; "Microsoft.WindowsCalculator"="Calculator"; "Microsoft.Windows.Photos"="Photos";
                        "Microsoft.WindowsNotepad"="Notepad"; "Microsoft.ScreenSketch"="Snipping Tool"; "Microsoft.Paint"="Paint";
                        "Microsoft.WindowsSoundRecorder"="Sound Recorder"; "Microsoft.YourPhone"="Phone Link"; "Microsoft.GamingApp"="Xbox App (Game Pass)";
                        "Microsoft.XboxGamingOverlay"="Xbox Game Bar"; "Microsoft.XboxIdentityProvider"="Xbox Identity (sign-in)";
                        "Microsoft.XboxSpeechToTextOverlay"="Xbox Speech-to-Text"; "Microsoft.Xbox.TCUI"="Xbox Social (TCUI)";
                        "microsoft.windowscommunicationsapps"="Mail & Calendar (legacy)"; "Microsoft.MicrosoftStickyNotes"="Sticky Notes";
                        "SpotifyAB.SpotifyMusic"="Spotify (preinstalled stub)"; "Disney.37853FC22B2CE"="Disney+"; "Netflix.Netflix"="Netflix";
                        "BytedancePte.Ltd.TikTok"="TikTok"; "king.com.CandyCrushSaga"="Candy Crush Saga"; "king.com.CandyCrushSodaSaga"="Candy Crush Soda";
                        "Facebook.Facebook"="Facebook"; "Facebook.InstagramBeta"="Instagram"; "7EE7776C.LinkedInforWindows"="LinkedIn";
                        "AmazonVideo.PrimeVideo"="Prime Video"; "Microsoft.549981C3F5F10"="Cortana"; "Microsoft.WindowsLiveTiles"="Live Tiles";
                        "Microsoft.Windows.DevHome"="Dev Home"; "MicrosoftCorporationII.QuickAssist"="Quick Assist";
                        "Microsoft.StartExperiencesApp"="Start Experiences (Start menu ads)";
                        # 8.0: driver / hardware companions get plain labels so nobody removes them by mistake
                        "NVIDIACorp.NVIDIAControlPanel"="NVIDIA Control Panel (driver settings)";
                        "AdvancedMicroDevicesInc-2.AMDRadeonSoftware"="AMD Radeon Software (driver settings)";
                        "AppUp.IntelGraphicsExperience"="Intel Graphics Command Center (driver settings)";
                        "RealtekSemiconductorCorp.RealtekAudioControl"="Realtek Audio Console (audio settings)";
                        "DolbyLaboratories.DolbyAccess"="Dolby Access (audio settings)"; "9426MICRO-STARINTERNATION.MSICenter"="MSI Center";
                        "MicrosoftCorporationII.WindowsHDRCalibration"="Windows HDR Calibration"; "MicrosoftWindows.CrossDevice"="Cross-device experiences (Phone Link helper)";
                        "Microsoft.XboxApp"="Xbox Console Companion (old)"; "Microsoft.XboxGameOverlay"="Xbox Game Bar add-on (old)";
                        "Microsoft.Copilot"="Copilot"; "Microsoft.Edge.GameAssist"="Edge Game Assist"
                    }
                    $found = New-Object System.Collections.Generic.List[object]
                    try {
                        $pkgs = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object {
                            -not $_.IsFramework -and -not $_.NonRemovable
                        } | Sort-Object Name -Unique
                        foreach ($p in $pkgs) {
                            $isProtected = $false
                            foreach ($pref in $dbProtected) { if ($p.Name -like "$pref*") { $isProtected = $true; break } }
                            if ($isProtected) { continue }
                            $disp = if ($dbFriendly.ContainsKey($p.Name)) { $dbFriendly[$p.Name] } else { ($p.Name -replace '^(Microsoft(CorporationII)?|MicrosoftWindows)\.','') }
                            $rec = ($dbRecommended -contains $p.Name)
                            $found.Add([PSCustomObject]@{ Pkg=$p.Name; Display=$disp; Rec=$rec })
                        }
                    } catch { Log "DEBLOAT: Scan error: $($_.Exception.Message)" }
                    # OneDrive desktop app (not an Appx) - offered as an extra entry when present
                    $odSetup = if ([Environment]::Is64BitOperatingSystem) { "$env:SystemRoot\SysWOW64\OneDriveSetup.exe" } else { "$env:SystemRoot\System32\OneDriveSetup.exe" }
                    if ((Test-Path $odSetup) -and (Test-Path "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe")) {
                        $found.Add([PSCustomObject]@{ Pkg="RONIN_ONEDRIVE"; Display="Microsoft OneDrive (desktop app)"; Rec=$false })
                    }
                    $SyncHash.DebloatApps = @($found | Sort-Object @{e={-not $_.Rec}}, Display)
                    Log "DEBLOAT: Found $($SyncHash.DebloatApps.Count) removable apps."
                    # The dialog is built by the UI (Show-DebloatCenter in src/Ronin.ps1), never here: when the
                    # engine built it, CANCEL could hang the UI thread forever (invariant 12).
                    if ($SyncHash.ShowDebloatCenter) { [void]$SyncHash.Window.Dispatcher.BeginInvoke($SyncHash.ShowDebloatCenter); Write-Diag "DEBLOAT: asked the UI to open the dialog" "ENGINE" }
                    else { Log "DEBLOAT: Could not open the Debloat Center (UI not ready)." }
                }
                elseif ($job -eq "DEBLOAT_REMOVE") {
                    $sel = @($SyncHash.DebloatSelection)
                    if ($sel.Count -gt 0) {
                        Log "DEBLOAT: Removing $($sel.Count) app(s)..."
                        $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Visibility = "Visible"; $SyncHash.ProgBar.Maximum = $sel.Count; $SyncHash.ProgBar.Value = 0 })
                        $okCount = 0; $failCount = 0; $n = 0
                        # 8.0: friendly names for the removal record (Maintenance > Changes made by Ronin).
                        $friendly = @{}; foreach ($a in @($SyncHash.DebloatApps)) { if ($a -and $a.Pkg) { $friendly["$($a.Pkg)"] = "$($a.Display)" } }
                        # 8.0: the provisioned-package list (several seconds to read) is read ONCE, not once per app.
                        $prov = @(); try { $prov = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue) } catch {}
                        foreach ($name in $sel) {
                            $n++; $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Value = $n })
                            # 8.0: per-app liveness beat. An all-users removal can take 10-30 s, so 20 apps
                            # outlasted the 180 s watchdog and raised a false "ENGINE NOT RESPONDING" banner.
                            $SyncHash.CurrentOp = "Remove $name ($n/$($sel.Count))"; $SyncHash.LastBeat = Get-Date
                            if ($name -eq "RONIN_ONEDRIVE") {
                                Log "  - Uninstalling OneDrive (desktop app)..."
                                try {
                                    Stop-Process -Name "OneDrive" -Force -ErrorAction SilentlyContinue
                                    $odSetup = if ([Environment]::Is64BitOperatingSystem) { "$env:SystemRoot\SysWOW64\OneDriveSetup.exe" } else { "$env:SystemRoot\System32\OneDriveSetup.exe" }
                                    if (Test-Path $odSetup) { [void](Invoke-RoninProcess $odSetup "/uninstall" 15); $okCount++; Add-RemovedApp $name "Microsoft OneDrive (desktop app)" }
                                } catch { Log "    -> OneDrive removal error: $($_.Exception.Message)"; $failCount++ }
                                continue
                            }
                            Log "  - Removing $name..."
                            # 8.1: each step tried on its own; only "is it still there?" decides (Remove-RoninAppx).
                            $rm = $null
                            try { $rm = Remove-RoninAppx $name $prov } catch { $rm = @{ Ok = $false; Note = (("$($_.Exception.Message)" -replace '\s+', ' ').Trim()) } }
                            if ($rm.Ok) {
                                $okCount++; Add-RemovedApp $name $(if ($friendly.ContainsKey($name)) { $friendly[$name] } else { $name })
                                if ($rm.Note) { Log "    -> removed. (Windows kept its copy for new accounts: $($rm.Note))" } else { Log "    -> removed." }
                            } else { $failCount++; Log "    -> not removed: $($rm.Note)" }
                        }
                        $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Visibility = "Collapsed" })
                        Log "DEBLOAT COMPLETE: $okCount removed, $failCount could not be removed."
                    }
                }
                elseif ($job -eq "WINGET_INSTALL") {
                    # 8.0 App installer (Declutter > Install Apps). The ONLY Ronin feature that reaches the
                    # internet on its own initiative - through Microsoft's winget, and only after the user
                    # ticks apps and confirms. Package IDs are a fixed, verified list in src/Ronin.ps1
                    # ($script:AppCatalog); nothing typed by anyone is ever passed to winget.
                    $sel = @($SyncHash.InstallSelection)
                    $wg = Get-Command "winget.exe" -ErrorAction SilentlyContinue
                    if ($sel.Count -eq 0) { Log "INSTALL: nothing selected." }
                    elseif (-not $wg) { Log "INSTALL: winget isn't available on this PC. Install or update 'App Installer' from the Microsoft Store, then try again." }
                    else {
                        Log "INSTALL: $($sel.Count) app(s) via winget. This downloads from each app's publisher."
                        $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Visibility = "Visible"; $SyncHash.ProgBar.Maximum = $sel.Count; $SyncHash.ProgBar.Value = 0 })
                        # 8.1: --no-upgrade (an installed app is left alone, as the dialog says), winget's own words in
                        # the log, plain-English results, and a STOP banner (Invoke-InstallApps / Invoke-WingetInstall).
                        $SyncHash.InstallStop = $false
                        $ir = $null
                        try { $ir = Invoke-InstallApps $wg.Source $sel 30 }
                        finally {
                            $SyncHash.Window.Dispatcher.Invoke({ $SyncHash.ProgBar.Visibility = "Collapsed" })
                            if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('INSTALL_DONE') }   # hide the banner, whatever happened
                        }
                        $rb = if ($ir.Reboot) { ' Restart your PC to finish.' } else { '' }
                        if ($ir.Stopped) { Log "INSTALL STOPPED: $($ir.Ok) installed, $($ir.Had) already installed, $($ir.Bad) failed, $($ir.Skipped) not started.$rb" }
                        else { Log "INSTALL COMPLETE: $($ir.Ok) installed, $($ir.Had) already installed, $($ir.Bad) failed.$rb" }
                    }
                }
                # 8.0: IPv4 + IPv6 for every provider, and AUTO restores what each adapter had (Set-/Restore-RoninDns).
                elseif ($job -eq "DNS_Cloudflare") { Set-RoninDns "Cloudflare (1.1.1.1)" @("1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001") }
                elseif ($job -eq "DNS_Google") { Set-RoninDns "Google (8.8.8.8)" @("8.8.8.8", "8.8.4.4", "2001:4860:4860::8888", "2001:4860:4860::8844") }
                elseif ($job -eq "DNS_Quad9") { Set-RoninDns "Quad9 (9.9.9.9, blocks known malware domains)" @("9.9.9.9", "149.112.112.112", "2620:fe::fe", "2620:fe::9") }
                elseif ($job -eq "DNS_Auto") { Log "DNS: putting your previous DNS back..."; Restore-RoninDns }
                else { Write-Diag "Unhandled job type: $jobDesc" "WARN" }
                Write-Diag "Job complete: $jobDesc ($([int]((Get-Date) - $jobStart).TotalMilliseconds)ms)" "ENGINE"
                $SyncHash.LastBeat = Get-Date; $SyncHash.CurrentOp = "idle"; $SyncHash.CurrentJob = "idle"
            }
            if (((Get-Date) - $script:LastSensorUpdate).TotalSeconds -ge 3) {
                Update-Sensors
                $script:LastSensorUpdate = Get-Date
            }
            # Liveness beat, stamped every loop pass. The UI watchdog reads this; if it goes
            # stale the engine thread is dead or deadlocked.
            $SyncHash.LastBeat = Get-Date
            # 8.0 UI-THREAD WATCHDOG (diagnose-only, never touches the UI). The UI stamps
            # $SyncHash.UiBeat every 2 s; if that stops while the engine is idle, the window is
            # hung - exactly what the 7.6.0 Debloat freeze looked like (engine beating, UI dead,
            # nothing in any log). This writes the evidence: how long, and the last UI action.
            # After any gap in this loop (sleep/hibernate, a long job) it waits 15 s before judging,
            # so a resumed PC never reports a false stall.
            $nowLoop = Get-Date
            if ($script:LastLoopAt -and ($nowLoop - $script:LastLoopAt).TotalSeconds -gt 10) { $script:UiGraceUntil = $nowLoop.AddSeconds(15) }
            $script:LastLoopAt = $nowLoop
            if ($SyncHash.UiBeat -and (-not $script:UiGraceUntil -or $nowLoop -gt $script:UiGraceUntil)) {
                $uiAge = [int]($nowLoop - $SyncHash.UiBeat).TotalSeconds
                if ($uiAge -ge 30 -and -not $script:UiStallLogged) {
                    $script:UiStallLogged = $true
                    $opAt = if ($SyncHash.UiOpAt) { $SyncHash.UiOpAt.ToString('HH:mm:ss') } else { '?' }
                    Write-Diag "UI THREAD NOT RESPONDING for ${uiAge}s - last UI action: '$($SyncHash.UiOp)' at $opAt" "ERROR"
                } elseif ($uiAge -lt 10 -and $script:UiStallLogged) {
                    $script:UiStallLogged = $false
                    Write-Diag "UI thread responding again" "UI"
                }
            }
            # Heartbeat: if this line stops appearing in the diag log, the engine
            # thread is dead or deadlocked - the smoking gun for "app went silent"
            if (((Get-Date) - $script:LastDiagBeat).TotalSeconds -ge 60) {
                Write-Diag "Engine heartbeat (queue=$($SyncHash.JobQueue.Count))" "ENGINE"
                $script:LastDiagBeat = Get-Date
            }
            # 8.1: wait on JobWake instead of a blind sleep - Submit-RoninJob sets it, so a click starts its job at
            # once instead of up to a second later (the idle poll). Same timeout, so nothing else changes.
            if ($SyncHash.JobWake) { [void]$SyncHash.JobWake.WaitOne($SleepDuration) } else { Start-Sleep -Milliseconds $SleepDuration }
        } Catch { 
            Log "Fatal Core Error: $($_.Exception.Message)"
            Write-DiagException "Engine main loop" $_
            # 8.0: RECOVER instead of staying "busy". A job that died here left CurrentOp/CurrentJob naming
            # it, so Submit-RoninJob refused that button - after a crashed batch, EVERY Apply ("Ignored
            # duplicate request: BATCH") - until another job happened to run, and the tabs stayed greyed
            # out and the progress bar showing: an app that looks frozen. Plain assignments only (inv. 1).
            $SyncHash.CurrentOp = "idle"; $SyncHash.CurrentJob = "idle"
            try { if ($SyncHash.UiRequests) { $SyncHash.UiRequests.Enqueue('RECOVER_UI') } } catch {}
            Start-Sleep -Seconds 1
        }
    }
    Write-Diag "Engine worker thread exiting (Running=$($SyncHash.Running))" "ENGINE"
}