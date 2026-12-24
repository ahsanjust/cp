# fix-vscode.ps1 — One-command repair for a broken C++ setup in VS Code (Windows)
#
# Fixes the classic "launch: program '...' does not exist" error by walking
# through every possible cause instead of assuming one:
#   1) Finds g++, or installs it (winget WinLibs -> MSYS2 -> direct download)
#   2) Finds gdb, or installs it alongside g++
#   3) Puts the compiler bin folder on PATH (User scope + current session)
#   4) Finds VS Code, or installs it (winget -> direct download)
#   5) Checks the VS Code version and updates it if it is outdated
#   6) Installs missing C/C++, Code Runner and CPH extensions
#   7) Backs up and rewrites .vscode/{tasks,launch,settings,c_cpp_properties}.json
#      using absolute compiler/debugger paths + a run_cpp.cmd wrapper, so it
#      works even in folders with spaces/Unicode and before PATH refreshes
#   8) Smoke test: compiles and runs a real hello.cpp and checks output
#
# Run in Windows PowerShell (NOT Command Prompt). Can be run from ANY folder —
# including C:\WINDOWS\System32:
#   irm https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/windows/fix-vscode.ps1 | iex
#
# IF POWERSHELL BLOCKS THIS SCRIPT ("running scripts is disabled",
# "malicious content", AMSI/Defender warning), use this instead:
#   $f="$env:USERPROFILE\fix-vscode.ps1"
#   (New-Object Net.WebClient).DownloadFile("https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/windows/fix-vscode.ps1",$f)
#   Unblock-File $f
#   powershell -ExecutionPolicy Bypass -File $f
#
# WHAT THIS SCRIPT CHANGES ON YOUR PC:
#   - may install g++/gdb, VS Code, and up to 3 VS Code extensions
#   - appends the compiler bin folder to your USER PATH (nothing else on PATH)
#   - writes .vscode\ config files in one folder (old ones are backed up)
#   - writes cp-setup-log.txt next to them (or in %TEMP% if folder is read-only)
#   It does not touch the registry, does not disable security features, and
#   does not install anything to C:\Windows.
#
# After it finishes: close VS Code COMPLETELY and reopen it.

$ErrorActionPreference = "Continue"
$SavedProgress = $ProgressPreference
# Hide PowerShell's slow blue overlay bar; we draw our own fast inline bars.
$ProgressPreference = "SilentlyContinue"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$TotalSteps = 8
$StartTime = Get-Date

try {

# Windows PowerShell 5.1 needs TLS 1.2 spelled out before any download.
try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

# ---------------------------------------------------------------- helpers
function Write-Utf8NoBom ($path, $text) {
    [IO.File]::WriteAllText($path, $text, $Utf8NoBom)
}

function Test-DirWritable ($dir) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return $false }
    $probe = Join-Path $dir (".cp_wtest_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    try {
        [IO.File]::WriteAllText($probe, "", $Utf8NoBom)
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Test-PathHasDir ($pathList, $target) {
    if (-not $pathList -or -not $target) { return $false }
    $norm = $target.TrimEnd("\")
    foreach ($entry in ($pathList -split ";")) {
        if ($entry -and ($entry.Trim().TrimEnd("\") -ieq $norm)) { return $true }
    }
    return $false
}

function Invoke-SafeRemove ($path) {
    if ($path -and (Test-Path -LiteralPath $path)) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Format-Bar ($current, $total, $width = 20) {
    if ($total -le 0) { return ("-" * $width) }
    $ratio = [Math]::Max(0.0, [Math]::Min(1.0, ([double]$current / [double]$total)))
    $filled = [int][Math]::Round($ratio * $width)
    $empty = $width - $filled
    return ("#" * $filled) + ("-" * $empty)
}

function Format-Duration ($seconds) {
    if ($seconds -lt 0 -or [double]::IsNaN($seconds) -or [double]::IsInfinity($seconds)) { return "--" }
    $s = [int][Math]::Round($seconds)
    if ($s -lt 60) { return "${s}s" }
    $m = [int][Math]::Floor($s / 60)
    $rem = $s % 60
    return "${m}m ${rem}s"
}

function Write-Banner {
    Write-Host ""
    Write-Host "==============================================================" -ForegroundColor Cyan
    Write-Host "  VS Code C++ Repair Tool  (Windows)" -ForegroundColor White
    Write-Host "==============================================================" -ForegroundColor Cyan
    Write-Host "  Checks and fixes g++, gdb, PATH, VS Code, extensions, and" -ForegroundColor Gray
    Write-Host "  .vscode config files automatically." -ForegroundColor Gray
    Write-Host "  Your .cpp files will NOT be deleted or modified." -ForegroundColor Gray
    Write-Host "  Existing .vscode configs are backed up before any change." -ForegroundColor Gray
    Write-Host "==============================================================" -ForegroundColor Cyan
}

# ---------------------------------------------------------------- temp + logging
# Initialize TEMP before logging so read-only CWDs (like C:\WINDOWS\System32)
# silently fall back to %TEMP%\cp-setup-log.txt instead of printing red errors.
$TempDir = $null
foreach ($cand in @($env:TEMP, $env:TMP, $env:USERPROFILE, (Get-Location).Path)) {
    if (-not $cand) { continue }
    if (-not (Test-Path -LiteralPath $cand)) {
        try { New-Item -ItemType Directory -Force -Path $cand -ErrorAction Stop | Out-Null } catch { continue }
    }
    if (Test-DirWritable $cand) { $TempDir = $cand; break }
}
if (-not $TempDir) { $TempDir = $env:TEMP }

$LogHeader = "cp-setup-log  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
$LogFile = $null
$cwdPath = (Get-Location).Path
foreach ($logDir in @($cwdPath, $TempDir)) {
    if (-not (Test-DirWritable $logDir)) { continue }
    $candidateLog = Join-Path $logDir "cp-setup-log.txt"
    try {
        Write-Utf8NoBom $candidateLog ($LogHeader + "`r`n")
        $LogFile = $candidateLog
        break
    } catch { }
}

function Write-Log ($line) {
    if (-not $LogFile) { return }
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Write-Step ($num, $msg) {
    $bar = Format-Bar $num $TotalSteps 16
    $pct = [int][Math]::Round(($num / [double]$TotalSteps) * 100)
    $header = "`n[$bar] {0,3}%  Step {1}/{2} - {3}" -f $pct, $num, $TotalSteps, $msg
    Write-Host $header -ForegroundColor Cyan
    Write-Log "`n==> Step $num/$TotalSteps - $msg"
}

function Write-Ok ($msg)   { Write-Host "  [ok]   $msg" -ForegroundColor Green;  Write-Log "  [ok]   $msg" }
function Write-Info ($msg) { Write-Host "  [...]  $msg" -ForegroundColor Gray;   Write-Log "  [...]  $msg" }
function Write-Warn ($msg) { Write-Host "  [warn] $msg" -ForegroundColor Yellow; Write-Log "  [warn] $msg" }
function Write-Fail ($msg) { Write-Host "  [fail] $msg" -ForegroundColor Red;    Write-Log "  [fail] $msg" }

# Fast streaming download with a clean inline bar (%, MB, speed, ETA).
# Falls back to curl.exe (built into Win10/11) and finally Invoke-WebRequest.
function Invoke-FileDownload ($url, $outFile, $label) {
    if (-not $label) { $label = Split-Path -Path $outFile -Leaf }
    Write-Info "Downloading $label..."
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    $inStream = $null
    $outStream = $null

    try {
        $req = [Net.HttpWebRequest]::Create($url)
        $req.AllowAutoRedirect = $true
        $req.UserAgent = "cp-fix-vscode/1.0"
        $req.Timeout = 30000
        $req.ReadWriteTimeout = 30000

        $resp = $req.GetResponse()
        $total = $resp.ContentLength
        $inStream = $resp.GetResponseStream()
        $outStream = [IO.File]::Create($outFile)

        $buffer = New-Object byte[] 65536
        $downloaded = [long]0
        $lastDrawMs = -500
        $lastWidth = 0

        while ($true) {
            $read = $inStream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $outStream.Write($buffer, 0, $read)
            $downloaded += $read

            $elapsedMs = $sw.ElapsedMilliseconds
            if (($elapsedMs - $lastDrawMs) -ge 200) {
                $lastDrawMs = $elapsedMs
                $elapsedSec = [Math]::Max(0.1, ($elapsedMs / 1000.0))
                $mbDone = $downloaded / 1MB
                $speed = $mbDone / $elapsedSec

                if ($total -gt 0) {
                    $mbTotal = $total / 1MB
                    $pct = [int][Math]::Min(100, [Math]::Round(($downloaded * 100.0) / $total))
                    $bar = Format-Bar $downloaded $total 24
                    $eta = if ($speed -gt 0.01) { ($mbTotal - $mbDone) / $speed } else { -1 }
                    $line = "  [{0}] {1,3}%  {2,5:N1}/{3,5:N1} MB  {4,4:N1} MB/s  ETA {5}" -f `
                            $bar, $pct, $mbDone, $mbTotal, $speed, (Format-Duration $eta)
                } else {
                    $line = "  [downloading...]  {0,5:N1} MB  {1,4:N1} MB/s  elapsed {2}" -f `
                            $mbDone, $speed, (Format-Duration $elapsedSec)
                }

                $pad = if ($lastWidth -gt $line.Length) { " " * ($lastWidth - $line.Length) } else { "" }
                $lastWidth = $line.Length
                Write-Host ("`r" + $line + $pad) -NoNewline -ForegroundColor White
            }
        }

        $sw.Stop()
        $elapsedSec = [Math]::Max(0.1, $sw.Elapsed.TotalSeconds)
        $mbDone = $downloaded / 1MB
        $avgSpeed = $mbDone / $elapsedSec
        $finalBar = Format-Bar 1 1 24
        $finalLine = "  [{0}] 100%  {1:N1} MB in {2} ({3:N1} MB/s)" -f `
                     $finalBar, $mbDone, (Format-Duration $elapsedSec), $avgSpeed
        $pad = if ($lastWidth -gt $finalLine.Length) { " " * ($lastWidth - $finalLine.Length) } else { "" }
        Write-Host ("`r" + $finalLine + $pad) -ForegroundColor Green
        Write-Log "  [ok]   Downloaded $label ($('{0:N1}' -f $mbDone) MB in $(Format-Duration $elapsedSec))"
        return $true
    } catch {
        Write-Host ""
        $netErr = $_.Exception.Message
        if ($outStream) { $outStream.Dispose(); $outStream = $null }
        if ($inStream)  { $inStream.Dispose();  $inStream = $null }
        if ($resp)      { $resp.Close();        $resp = $null }
        Invoke-SafeRemove $outFile

        # Fallback 1: native Windows curl.exe (great for proxies and flaky Wi-Fi)
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            Write-Warn "retrying download with curl.exe..."
            try {
                & curl.exe -fL --retry 2 --progress-bar -o $outFile $url
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $outFile)) {
                    Write-Ok "Downloaded $label"
                    return $true
                }
            } catch { }
            Invoke-SafeRemove $outFile
        }

        # Fallback 2: PowerShell Invoke-WebRequest
        try {
            Write-Warn "retrying download with Invoke-WebRequest..."
            Invoke-WebRequest -Uri $url -OutFile $outFile -UseBasicParsing -ErrorAction Stop
            if (Test-Path -LiteralPath $outFile) {
                Write-Ok "Downloaded $label"
                return $true
            }
        } catch {
            Write-Fail "Download failed for $label : $($_.Exception.Message) (first error: $netErr)"
        }
        Invoke-SafeRemove $outFile
        return $false
    } finally {
        if ($outStream) { $outStream.Dispose() }
        if ($inStream)  { $inStream.Dispose() }
        if ($resp)      { $resp.Close() }
    }
}

# ---------------------------------------------------------------- architecture
# Snapdragon/ARM64 laptops need a different VS Code build, and the MinGW
# toolchain is x86/x64 only (it runs under emulation there).
$Arch = "x64"
if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or $env:PROCESSOR_ARCHITEW6432 -eq "ARM64") {
    $Arch = "arm64"
}

$WinLibsId = "BrechtSanders.WinLibs.POSIX.UCRT"
$Msys2Id   = "MSYS2.MSYS2"
$VsCodeId  = "Microsoft.VisualStudioCode"
$Msys2Sfx  = "https://github.com/msys2/msys2-installer/releases/download/nightly-x86_64/msys2-base-x86_64-latest.sfx.exe"
$VsCodeUrl = "https://update.code.visualstudio.com/latest/win32-$Arch-user/stable"

Write-Banner
Write-Log "arch: $Arch | powershell: $($PSVersionTable.PSVersion) | cwd: $cwdPath | temp: $TempDir"

# winget installs portable packages behind symlinks in ...\WinGet\Links.
# Those shims break DLL loading for MinGW (ArchiveBinariesDependOnPath), so
# always resolve back to the real executable inside the package folder.
function Resolve-RealExe ($path) {
    if (-not $path) { return $null }
    if ($path -notmatch "\\WinGet\\Links\\") {
        if (Test-Path -LiteralPath $path) { return $path }
        return $null
    }
    try {
        $item = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($item.LinkType -eq "SymbolicLink" -and $item.Target) {
            $t = $item.Target
            if ($t -is [array]) { $t = $t[0] }
            if ($t -and (Test-Path -LiteralPath $t)) { return $t }
        }
    } catch { }
    $leaf = Split-Path -Path $path -Leaf
    $wgPkg = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages"
    if ($leaf -and (Test-Path -LiteralPath $wgPkg)) {
        $hit = Get-ChildItem -Path $wgPkg -Filter $leaf -Recurse -ErrorAction SilentlyContinue |
                Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    if (Test-Path -LiteralPath $path) { return $path }
    return $null
}

function Get-Gpp {
    $c = Get-Command g++ -ErrorAction SilentlyContinue
    if ($c -and $c.Source) {
        $r = Resolve-RealExe $c.Source
        if ($r) { return $r }
    }

    $candidates = @(
        "C:\msys64\ucrt64\bin\g++.exe",
        "C:\msys64\mingw64\bin\g++.exe",
        "C:\mingw64\bin\g++.exe",
        "C:\MinGW\bin\g++.exe",
        "C:\TDM-GCC-64\bin\g++.exe",
        "C:\w64devkit\bin\g++.exe",
        "C:\ProgramData\chocolatey\bin\g++.exe"
    )
    foreach ($p in $candidates) { if (Test-Path -LiteralPath $p) { return $p } }

    foreach ($root in @("$env:LOCALAPPDATA\Microsoft\WinGet\Packages",
                        "$env:LOCALAPPDATA\Programs",
                        "$env:ProgramFiles",
                        "${env:ProgramFiles(x86)}")) {
        if ($root -and (Test-Path -LiteralPath $root)) {
            $hit = Get-ChildItem -Path $root -Filter "g++.exe" -Recurse -Depth 6 `
                    -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    }
    return $null
}

function Get-Gdb ($gpp) {
    $c = Get-Command gdb -ErrorAction SilentlyContinue
    if ($c -and $c.Source) {
        $r = Resolve-RealExe $c.Source
        if ($r) { return $r }
    }
    if ($gpp) {
        $gppDir = Split-Path -Path $gpp -Parent
        if ($gppDir) {
            $sibling = Join-Path $gppDir "gdb.exe"
            if (Test-Path -LiteralPath $sibling) { return $sibling }
        }
    }
    foreach ($p in @("C:\msys64\ucrt64\bin\gdb.exe", "C:\msys64\mingw64\bin\gdb.exe",
                     "C:\mingw64\bin\gdb.exe", "C:\w64devkit\bin\gdb.exe")) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Get-VsCode {
    $c = Get-Command code -ErrorAction SilentlyContinue
    if ($c -and $c.Source -and (Test-Path -LiteralPath $c.Source)) { return $c.Source }
    foreach ($p in @("$env:LOCALAPPDATA\Programs\Microsoft VS Code\bin\code.cmd",
                     "$env:ProgramFiles\Microsoft VS Code\bin\code.cmd",
                     "${env:ProgramFiles(x86)}\Microsoft VS Code\bin\code.cmd")) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

# The script may be run from anywhere (C:\Users\Name, C:\WINDOWS\System32 if
# elevated). Work out the folder that actually holds the student's code:
#   1) the current folder, if it is writable and has .cpp files
#   2) the most recently opened / last active folder in VS Code's storage
#   3) Desktop / Documents / Downloads / OneDrive / drive roots (fast shallow scan)
function Find-ProjectFolder {
    $cwd = (Get-Location).Path
    if ((Test-DirWritable $cwd) -and
        (Get-ChildItem -LiteralPath $cwd -Filter "*.cpp" -File -ErrorAction SilentlyContinue |
            Select-Object -First 1)) {
        return $cwd
    }

    # VS Code keeps recent workspaces in storage.json
    foreach ($storage in @(
        "$env:APPDATA\Code\User\globalStorage\storage.json",
        "$env:APPDATA\Code\storage.json")) {
        if (-not (Test-Path -LiteralPath $storage)) { continue }
        try {
            $j = Get-Content -LiteralPath $storage -Raw -ErrorAction Stop | ConvertFrom-Json
            $uris = @()
            if ($j.windowsState) {
                if ($j.windowsState.lastActiveWindow -and $j.windowsState.lastActiveWindow.folder) {
                    $uris += $j.windowsState.lastActiveWindow.folder
                }
                if ($j.windowsState.openedWindows) {
                    foreach ($w in @($j.windowsState.openedWindows)) {
                        if ($w -and $w.folder) { $uris += $w.folder }
                    }
                }
            }
            foreach ($u in $uris) {
                $f = "$u"
                if ($f -like "file:///*") { $f = $f.Substring(8) }
                $f = [Uri]::UnescapeDataString($f).Replace("/", "\").TrimEnd("\")
                if ($f -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $f -PathType Container)) {
                    $hit = Get-ChildItem -LiteralPath $f -Filter "*.cpp" -File `
                            -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($hit -and (Test-DirWritable $f)) { return $f }
                }
            }
        } catch { }
    }

    # shallow scan of the usual student folders
    $roots = @("$env:USERPROFILE\Desktop", "$env:USERPROFILE\Documents",
               "$env:USERPROFILE\Downloads", "$env:USERPROFILE\OneDrive\Desktop",
               "$env:USERPROFILE\OneDrive\Documents")
    foreach ($r in $roots) {
        if (-not $r -or -not (Test-Path -LiteralPath $r)) { continue }
        $hit = Get-ChildItem -LiteralPath $r -Filter "*.cpp" -File -Recurse -Depth 3 `
                -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit -and (Test-DirWritable $hit.DirectoryName)) { return $hit.DirectoryName }
    }

    # fast drive scan: skip noisy system folders BEFORE recursing
    $skipDirs = @("Windows", "Program Files", "Program Files (x86)", "ProgramData",
                  '$Recycle.Bin', "System Volume Information", "Recovery", "PerfLogs")
    foreach ($d in @("C:\", "D:\", "E:\")) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $hit = Get-ChildItem -LiteralPath $d -Filter "*.cpp" -File -ErrorAction SilentlyContinue |
                Select-Object -First 1
        if ($hit -and (Test-DirWritable $hit.DirectoryName)) { return $hit.DirectoryName }

        $topDirs = Get-ChildItem -LiteralPath $d -Directory -ErrorAction SilentlyContinue |
                   Where-Object { $skipDirs -notcontains $_.Name }
        foreach ($td in $topDirs) {
            $hit = Get-ChildItem -LiteralPath $td.FullName -Filter "*.cpp" -File -Recurse -Depth 2 `
                    -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit -and (Test-DirWritable $hit.DirectoryName)) { return $hit.DirectoryName }
        }
    }
    return $null
}

function Install-Gpp {
    # Route A: winget WinLibs (portable, ships g++ and gdb)
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Write-Info "Installing WinLibs MinGW-w64 via winget (usually 1-3 min, please wait)..."
        try {
            winget install --id $WinLibsId -e --silent `
                --accept-source-agreements --accept-package-agreements
        } catch { Write-Warn "winget WinLibs failed: $($_.Exception.Message)" }
        $g = Get-Gpp
        if ($g) { return $g }
    }

    # Route B: MSYS2 + pacman gcc/gdb
    if (-not (Test-Path -LiteralPath "C:\msys64\usr\bin\bash.exe")) {
        if (Get-Command winget -ErrorAction SilentlyContinue) {
            Write-Info "Trying MSYS2 via winget (fallback)..."
            try {
                winget install --id $Msys2Id -e --silent `
                    --accept-source-agreements --accept-package-agreements
            } catch { Write-Warn "winget MSYS2 failed: $($_.Exception.Message)" }
        }
        if (-not (Test-Path -LiteralPath "C:\msys64\usr\bin\bash.exe")) {
            $sfx = Join-Path $TempDir "msys2-base.sfx.exe"
            try {
                $ok = Invoke-FileDownload $Msys2Sfx $sfx "MSYS2 base installer"
                if ($ok) {
                    Write-Info "Extracting MSYS2 to C:\msys64 (please wait)..."
                    Start-Process -FilePath $sfx -ArgumentList "-y", "-oC:\" -Wait
                }
            } finally {
                Invoke-SafeRemove $sfx
            }
        }
    }
    if (Test-Path -LiteralPath "C:\msys64\usr\bin\bash.exe") {
        # a fresh MSYS2 fails the first sync without an initialised keyring
        Write-Info "Installing gcc and gdb inside MSYS2 (this can take 1-2 min)..."
        & "C:\msys64\usr\bin\bash.exe" -lc "pacman-key --init 2>/dev/null; pacman-key --populate msys2 2>/dev/null; true"
        & "C:\msys64\usr\bin\bash.exe" -lc "pacman -Sy --noconfirm"
        & "C:\msys64\usr\bin\bash.exe" -lc "pacman -S --noconfirm --needed mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-gdb"
        $g = Get-Gpp
        if ($g) { return $g }
    }
    return $null
}

function Install-VsCode {
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Write-Info "Installing VS Code via winget (please wait)..."
        try {
            winget install --id $VsCodeId -e --silent `
                --accept-source-agreements --accept-package-agreements
            Start-Sleep -Seconds 3
        } catch { Write-Warn "winget VS Code failed: $($_.Exception.Message)" }
        $v = Get-VsCode
        if ($v) { return $v }
    }
    $exe = Join-Path $TempDir "VSCodeUserSetup.exe"
    try {
        $ok = Invoke-FileDownload $VsCodeUrl $exe "VS Code installer ($Arch)"
        if ($ok) {
            Write-Info "Running VS Code setup silently (usually 20-40s, please wait)..."
            Start-Process -FilePath $exe -ArgumentList "/VERYSILENT", "/MERGETASKS=!runcode" -Wait
        }
    } finally {
        Invoke-SafeRemove $exe
    }
    return Get-VsCode
}

# Installed VS Code version, e.g. "1.151.0"
function Get-VsCodeVersion ($codePath) {
    if (-not $codePath) { return $null }
    try {
        $out = & $codePath --version 2>$null |
               Where-Object { $_ -match '^\d+\.\d+' } |
               Select-Object -First 1
        if ($out) { return ($out -replace "[^0-9\.].*$", "").Trim() }
    } catch { }
    return $null
}

# Latest stable version + installer URL + sha256 straight from Microsoft's update API
function Get-LatestVsCode {
    $api = "https://update.code.visualstudio.com/api/update/win32-$Arch-user/stable/latest"
    try {
        $j = Invoke-RestMethod -Uri $api -UseBasicParsing -TimeoutSec 15 -ErrorAction Stop
        $ver = $j.productVersion
        if (-not $ver) { $ver = $j.name }
        if (-not $ver -or -not $j.url) { return $null }
        return [pscustomobject]@{ Version = $ver; Url = $j.url; Sha256 = $j.sha256hash }
    } catch { return $null }
}

# Compare a downloaded file against Microsoft's published sha256, when known.
function Test-Sha256 ($path, $expected) {
    if (-not $expected) { Write-Warn "no published checksum - skipping integrity check"; return $true }
    try {
        $actual = (Get-FileHash -Path $path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($actual -eq $expected.ToUpper()) { Write-Ok "checksum verified (SHA-256 OK)"; return $true }
        Write-Fail "checksum MISMATCH (expected $expected, got $actual)"
        return $false
    } catch { Write-Warn "could not verify checksum: $($_.Exception.Message)"; return $true }
}

function Update-VsCode ($codePath) {
    $cur = Get-VsCodeVersion $codePath
    if (-not $cur) { Write-Warn "could not read installed VS Code version - skipping update check"; return $false }

    Write-Info "Checking latest VS Code version online..."
    $latest = Get-LatestVsCode
    if (-not $latest) { Write-Warn "could not reach Microsoft update API - skipping update check"; return $false }
    Write-Ok "installed: $cur  |  latest stable: $($latest.Version)"

    $needUpdate = $false
    try {
        if ([version]$latest.Version -gt [version]$cur) { $needUpdate = $true }
    } catch {
        if ($latest.Version -ne $cur) { $needUpdate = $true }
    }
    if (-not $needUpdate) { Write-Ok "VS Code is already up to date"; return $true }

    Write-Info "VS Code update available ($cur -> $($latest.Version)) - updating safely..."
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Write-Info "Trying upgrade via winget..."
        try {
            winget upgrade --id $VsCodeId -e --silent `
                --accept-source-agreements --accept-package-agreements
            $now = Get-VsCodeVersion (Get-VsCode)
            if ($now -and $now -eq $latest.Version) { Write-Ok "updated via winget to $now"; return $true }
        } catch { }
    }
    # winget cannot upgrade a manually-installed copy - download & verify directly
    $exe = Join-Path $TempDir "VSCodeUpdate.exe"
    try {
        $ok = Invoke-FileDownload $latest.Url $exe "VS Code $($latest.Version) ($Arch)"
        if (-not $ok) { return $false }
        Write-Info "Verifying installer integrity..."
        if (-not (Test-Sha256 $exe $latest.Sha256)) {
            Write-Fail "refusing to run an unverified installer"
            return $false
        }
        Write-Info "Applying VS Code update silently (close VS Code if prompted; usually 20-40s)..."
        Start-Process -FilePath $exe -ArgumentList "/VERYSILENT", "/MERGETASKS=!runcode" -Wait
        $now = Get-VsCodeVersion (Get-VsCode)
        if ($now) { Write-Ok "updated via installer to $now" }
        return $true
    } catch {
        Write-Warn "VS Code update failed: $($_.Exception.Message)"
        return $false
    } finally {
        Invoke-SafeRemove $exe
    }
}

function Write-VsCodeConfigs ($Folder, $gpp, $gdb) {
    $dir = Join-Path $Folder ".vscode"
    if (Test-Path -LiteralPath $dir) {
        $bak = Join-Path $Folder (".vscode-backup-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
        Copy-Item -LiteralPath $dir -Destination $bak -Recurse -Force -ErrorAction SilentlyContinue
        Write-Info "Backed up existing .vscode to $(Split-Path -Path $bak -Leaf)"
        # keep only the 3 newest backups so re-runs do not pile up
        $old = Get-ChildItem -LiteralPath $Folder -Directory -Force -Filter ".vscode-backup-*" `
                -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -Skip 3
        foreach ($o in $old) { Invoke-SafeRemove $o.FullName }
    }
    New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null

    # plain variables first: inline `if` inside a hashtable is PS7-only
    $compiler = "g++"
    $binDir   = ""
    $incDir   = ""
    if ($gpp) {
        $compiler = $gpp
        $binDir   = Split-Path -Path $gpp -Parent
        if ($binDir) {
            $rootDir = Split-Path -Path $binDir -Parent
            if ($rootDir) { $incDir = Join-Path $rootDir "include" }
        }
    }
    $debugger = "gdb.exe"
    if ($gdb) { $debugger = $gdb }

    $exePath = '${fileDirname}\${fileBasenameNoExtension}.exe'

    # space- & Unicode-safe launcher:
    # - UTF-8 without BOM so @echo off never breaks AND non-ASCII usernames survive
    # - prepends $binDir to PATH so MinGW runtime DLLs always load before reboot
    # - cd /d "%~dp1" so relative freopen("input.txt", ...) always works
    $runner = Join-Path $dir "run_cpp.cmd"
    $compilerBat = $compiler.Replace("%", "%%")
    $lines = @(
        "@echo off"
        "chcp 65001 >nul 2>&1"
        "setlocal"
    )
    if ($binDir) {
        $binBat = $binDir.Replace("%", "%%")
        $lines += "set `"PATH=$binBat;%PATH%`""
    }
    $lines += @(
        "`"$compilerBat`" -std=c++17 `"%~1`" -o `"%~dpn1.exe`""
        "if errorlevel 1 exit /b 1"
        "cd /d `"%~dp1`""
        "`"%~dpn1.exe`""
    )
    Write-Utf8NoBom $runner (($lines -join "`r`n") + "`r`n")

    # type=process invokes g++.exe directly without cmd/PowerShell quoting bugs
    $buildTask = [ordered]@{
        label          = "build"
        type           = "process"
        command        = $compiler
        args           = @("-g", "-std=c++17", '${file}', "-o", $exePath)
        group          = [ordered]@{ kind = "build"; isDefault = $true }
        problemMatcher = @('$gcc')
    }
    if ($binDir) {
        $buildTask.options = [ordered]@{
            env = [ordered]@{
                PATH = "$binDir;`${env:PATH}"
            }
        }
    }
    $tasks = [ordered]@{
        version = "2.0.0"
        tasks   = @($buildTask)
    }

    $launch = [ordered]@{
        version        = "0.2.0"
        configurations = @(
            [ordered]@{
                name            = "C++ Run"
                type            = "cppdbg"
                request         = "launch"
                program         = $exePath
                args            = @()
                stopAtEntry     = $false
                cwd             = '${fileDirname}'
                environment     = @()
                externalConsole = $false
                MIMode          = "gdb"
                miDebuggerPath  = $debugger
                preLaunchTask   = "build"
                setupCommands   = @(
                    [ordered]@{
                        description    = "Enable pretty-printing for gdb"
                        text           = "-enable-pretty-printing"
                        ignoreFailures = $true
                    }
                )
            }
        )
    }

    # Command Prompt avoids PowerShell's `Unexpected token` error when Code Runner
    # runs `"<runner>" "<fullFileName>"` with spaces in paths.
    $settings = [ordered]@{
        "terminal.integrated.defaultProfile.windows" = "Command Prompt"
        "code-runner.runInTerminal"                  = $true
        "code-runner.saveFileBeforeRun"              = $true
        "code-runner.clearPreviousOutput"            = $true
        "code-runner.preserveFocus"                  = $false
        "code-runner.executorMap"                    = [ordered]@{
            cpp = "`"$runner`" `"`$fullFileName`""
        }
    }

    $cppProps = [ordered]@{
        configurations = @(
            [ordered]@{
                name             = "Win32"
                includePath      = @('${workspaceFolder}/**')
                defines          = @()
                compilerPath     = $compiler
                cStandard        = "c17"
                cppStandard      = "c++17"
                intelliSenseMode = "windows-gcc-x64"
            }
        )
        version = 4
    }

    # IntelliSense needs the toolchain's own include dir on some WinLibs builds
    if ($incDir -and (Test-Path -LiteralPath $incDir)) {
        $cppProps.configurations[0].includePath += $incDir
    }

    Write-Utf8NoBom (Join-Path $dir "tasks.json")            ($tasks    | ConvertTo-Json -Depth 10)
    Write-Utf8NoBom (Join-Path $dir "launch.json")           ($launch   | ConvertTo-Json -Depth 10)
    Write-Utf8NoBom (Join-Path $dir "settings.json")         ($settings | ConvertTo-Json -Depth 10)
    Write-Utf8NoBom (Join-Path $dir "c_cpp_properties.json") ($cppProps | ConvertTo-Json -Depth 10)
    return $dir
}

# ============================================================ main

Write-Step 0 "Locating your project folder"
Write-Info "Scanning current folder, VS Code recent folders, and Desktop/Documents..."
$here = Find-ProjectFolder
if (-not $here) {
    $fallback = (Get-Location).Path
    if (Test-DirWritable $fallback) {
        $here = $fallback
        Write-Warn "no folder with .cpp files found - using current folder: $here"
    } else {
        $here = Join-Path $env:USERPROFILE "cp"
        try { New-Item -ItemType Directory -Force -Path $here -ErrorAction Stop | Out-Null } catch { }
        Write-Warn "no folder with .cpp files found and current folder is read-only"
        Write-Warn "created/using: $here"
    }
    Write-Warn "if your code is elsewhere, cd into it and re-run this script"
} else {
    Write-Ok "project folder: $here"
}

# Move log next to the code when $here is writable; preserve earlier entries.
if (Test-DirWritable $here) {
    $newLog = Join-Path $here "cp-setup-log.txt"
    if ($LogFile -ne $newLog) {
        try {
            $oldLog = $LogFile
            $prior = ""
            if ($oldLog -and (Test-Path -LiteralPath $oldLog)) {
                $prior = Get-Content -LiteralPath $oldLog -Raw -ErrorAction SilentlyContinue
            }
            if (-not $prior) { $prior = $LogHeader + "`r`n" }
            Write-Utf8NoBom $newLog ($prior + "`r`nproject folder: $here`r`n")
            if ($oldLog -and ($oldLog -ne $newLog)) { Invoke-SafeRemove $oldLog }
            $LogFile = $newLog
        } catch {
            # keep existing fallback log file if move fails
        }
    }
}

if ($Arch -eq "arm64") {
    Write-Warn "ARM64 Windows detected - installing the ARM64 build of VS Code"
    Write-Warn "the MinGW toolchain is x64 and will run under emulation (slower but works)"
}

Write-Step 1 "Checking C++ compiler (g++)"
$gpp = Get-Gpp
if ($gpp) {
    Write-Ok "g++ found: $gpp"
} else {
    Write-Warn "g++ not found - will install it in Step 2"
}

Write-Step 2 "Installing MinGW-w64 compiler (if needed)"
if ($gpp) {
    Write-Ok "already installed - skipped"
} else {
    $gpp = Install-Gpp
    if ($gpp) { Write-Ok "installed: $gpp" }
    else { Write-Fail "g++ still missing - install MinGW-w64 manually and re-run" }
}

Write-Step 3 "Checking debugger (gdb)"
$gdb = Get-Gdb $gpp
if ($gdb) { Write-Ok "gdb found: $gdb" }
else { Write-Warn "gdb not found - compiling/running works, F5 debugging will not" }

Write-Step 4 "Configuring PATH"
if ($gpp) {
    $bin = Split-Path -Path $gpp -Parent
    if ($bin) {
        try {
            $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
            if (-not $userPath) { $userPath = "" }
            if (-not (Test-PathHasDir $userPath $bin)) {
                $updated = if ($userPath.Trim()) { $userPath.TrimEnd(";") + ";" + $bin } else { $bin }
                [Environment]::SetEnvironmentVariable("Path", $updated, "User")
                Write-Ok "added to User PATH: $bin"
            } else {
                Write-Ok "User PATH already includes: $bin"
            }
        } catch { Write-Warn "could not update User PATH: $($_.Exception.Message)" }
        if (-not (Test-PathHasDir $env:Path $bin)) {
            $env:Path = if ($env:Path) { "$bin;$env:Path" } else { $bin }
        }
        Write-Ok "session PATH ready"
    }
} else {
    Write-Warn "skipped: no compiler found"
}

Write-Step 5 "Checking VS Code"
$code = Get-VsCode
if (-not $code) {
    Write-Warn "VS Code not found - installing"
    $code = Install-VsCode
}
if ($code) { Write-Ok "VS Code found: $code" }
else { Write-Fail "VS Code install failed - download from code.visualstudio.com" }

Write-Step 6 "Checking VS Code updates"
if ($code) { $null = Update-VsCode $code }
else { Write-Warn "skipped: VS Code not installed" }

Write-Step 7 "Installing VS Code extensions"
if ($code) {
    $exts = @(
        @{ Id = "ms-vscode.cpptools";                             Name = "C/C++ (IntelliSense & Debug)" },
        @{ Id = "formulahendry.code-runner";                      Name = "Code Runner" },
        @{ Id = "DivyanshuAgrawal.competitive-programming-helper"; Name = "CPH (Competitive Programming Helper)" }
    )
    Write-Info "Checking currently installed extensions..."
    $installed = @()
    try {
        $installed = @(& $code --list-extensions 2>$null | ForEach-Object { "$_".Trim().ToLower() })
    } catch { }
    $idx = 0
    foreach ($ext in $exts) {
        $idx++
        $prefix = "[$idx/$($exts.Count)] $($ext.Name)"
        if ($installed -contains $ext.Id.ToLower()) {
            Write-Ok "$prefix - already installed"
            continue
        }
        Write-Info "$prefix - installing..."
        try {
            & $code --install-extension $ext.Id --force | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Ok "$prefix - installed" }
            else { Write-Warn "$prefix - failed (exit $LASTEXITCODE)" }
        } catch {
            Write-Warn "$prefix - failed ($($_.Exception.Message))"
        }
    }
} else {
    Write-Warn "skipped: VS Code not installed"
}

Write-Step 8 "Writing .vscode config files"
Write-Info "Target folder: $here"
$cfg = $null
try {
    $cfg = Write-VsCodeConfigs -Folder $here -gpp $gpp -gdb $gdb
    Write-Ok "written: tasks.json, launch.json, settings.json, c_cpp_properties.json, run_cpp.cmd"
} catch {
    Write-Fail "could not write .vscode config: $($_.Exception.Message)"
}

Write-Host "`n[################] 100%  Final Check - Smoke Test" -ForegroundColor Cyan
Write-Log "`n==> Smoke Test"
Write-Info "Compiling and running a temporary hello.cpp..."
$smokeOk = $false
$probe = Join-Path $TempDir ("cp_smoke_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $probe -ErrorAction Stop | Out-Null
    $hello = Join-Path $probe "hello.cpp"
    $helloExe = Join-Path $probe "hello.exe"
    Write-Utf8NoBom $hello "#include <iostream>`r`nint main() { std::cout << `"hello world\n`"; return 0; }`r`n"

    if ($gpp) {
        & $gpp -std=c++17 $hello -o $helloExe
        if ((Test-Path -LiteralPath $helloExe) -and $LASTEXITCODE -eq 0) {
            $out = & $helloExe 2>&1
            if ($LASTEXITCODE -eq 0 -and ("$out" -match "hello world")) {
                Write-Ok "compile + run passed (output: $out)"
                $smokeOk = $true
            } else {
                Write-Fail "compiled, but running hello.exe failed (exit $LASTEXITCODE): $out"
            }
        } else {
            Write-Fail "compile failed - read the g++ output above"
        }
    } else {
        Write-Warn "skipped: no compiler"
    }
} catch {
    Write-Fail "smoke test error: $($_.Exception.Message)"
} finally {
    Invoke-SafeRemove $probe
}

# ---------------------------------------------------------------- summary
$totalTime = Format-Duration ((Get-Date) - $StartTime).TotalSeconds
Write-Host ""
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host "  SUMMARY  (completed in $totalTime)" -ForegroundColor White
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Log "`n---------------- SUMMARY ($totalTime) ----------------"

$cfgOk = [bool]($cfg -and (Test-Path -LiteralPath $cfg))
$gppVer = "missing"
if ($gpp) { try { $gppVer = (& $gpp --version 2>$null | Select-Object -First 1) } catch { $gppVer = "error" } }
$gdbVer = "missing"
if ($gdb) { try { $gdbVer = (& $gdb --version 2>$null | Select-Object -First 1) } catch { $gdbVer = "error" } }
$codeVer = "missing"
if ($code) { $codeVer = Get-VsCodeVersion $code }

$rows = @(
    @("Project folder", $here, ($cfgOk)),
    @("g++",            $gppVer, ([bool]$gpp)),
    @("gdb",            $gdbVer, ([bool]$gdb)),
    @("VS Code",        "$codeVer  ($Arch)", ([bool]$code)),
    @(".vscode config", $(if ($cfgOk) { "written" } else { "FAILED" }), $cfgOk),
    @("Smoke test",     $(if ($smokeOk) { "passed" } else { "FAILED / skipped" }), $smokeOk),
    @("PATH",           $(if ($gpp) { "configured" } else { "not set" }), ([bool]$gpp)),
    @("Log file",       $(if ($LogFile) { $LogFile } else { "disabled" }), ([bool]$LogFile))
)
foreach ($r in $rows) {
    $line = "  {0,-16} : {1}" -f $r[0], $r[1]
    $color = if ($r[2]) { "Green" } else { "Yellow" }
    Write-Host $line -ForegroundColor $color
    Write-Log $line
}
Write-Host "==============================================================" -ForegroundColor Cyan

Write-Host "`nNext steps:" -ForegroundColor White
Write-Host "  1. Close VS Code COMPLETELY (not just the tab)." -ForegroundColor Cyan
Write-Host "  2. Reopen VS Code and open this folder:" -ForegroundColor Cyan
Write-Host "       $here" -ForegroundColor White
Write-Host "  3. Click the Run Code button to run, or press F5 to debug." -ForegroundColor Cyan

if ($LogFile) {
    Write-Host "`nNeed help? Send this log file to your TA:" -ForegroundColor Yellow
    Write-Host "  $LogFile" -ForegroundColor Yellow
}
Write-Host ""
Write-Log "`nDone ($totalTime). Reopen VS Code completely."

} finally {
    $ProgressPreference = $SavedProgress
}
