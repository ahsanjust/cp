# fix-vscode.ps1 — One-command repair for a broken C++ setup in VS Code (Windows)
#
# Fixes the classic "launch: program '...' does not exist" error by walking
# through every possible cause instead of assuming one:
#   1) Finds g++, or installs it (winget WinLibs -> MSYS2 -> direct download)
#   2) Finds gdb, or installs it alongside g++
#   3) Puts the compiler bin folder on PATH (User scope + current session)
#   4) Finds VS Code, or installs it (winget -> direct download)
#   5) Checks the VS Code version and updates it if it is outdated
#   6) Installs C/C++, Code Runner and CPH extensions
#   7) Backs up and rewrites .vscode/{tasks,launch,settings,c_cpp_properties}.json
#      using absolute compiler/debugger paths + a run_cpp.cmd wrapper, so it
#      works even in folders with spaces and before PATH refreshes
#   8) Smoke test: compiles and runs a real hello.cpp
#
# Run in PowerShell (Run as Administrator recommended). It can be run from
# ANY folder - the script locates your project folder itself (current folder
# with .cpp files -> VS Code's most recently opened folder -> search of
# Desktop / Documents / Downloads / drive roots).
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
#   - may install g++/gdb, VS Code, and 3 VS Code extensions
#   - appends the compiler bin folder to your USER PATH (nothing else on PATH)
#   - writes .vscode\ config files in one folder (old ones are backed up)
#   - writes cp-setup-log.txt next to them
#   It does not touch the registry, does not disable security features, and
#   does not install anything to C:\Windows.
#
# After it finishes: close VS Code COMPLETELY and reopen it.

$ErrorActionPreference = "Continue"

# Windows PowerShell 5.1 needs TLS 1.2 spelled out before any download.
try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

# ---------------------------------------------------------------- logging
# Everything printed also goes to a log file, so a student can send one file
# instead of describing the error in words.
$LogFile = Join-Path (Get-Location).Path "cp-setup-log.txt"
try { Set-Content -Path $LogFile -Value "cp-setup-log  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -Encoding UTF8 } catch { $LogFile = $null }

function Write-Log ($line) {
    if (-not $LogFile) { return }
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch { }
}
function Write-Step ($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan;     Write-Log "`n==> $msg" }
function Write-Ok ($msg)   { Write-Host " [ok] $msg" -ForegroundColor Green;    Write-Log " [ok] $msg" }
function Write-Warn ($msg) { Write-Host " [!] $msg" -ForegroundColor Yellow;    Write-Log " [!] $msg" }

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

# TEMP is not guaranteed to be set; fall back until we find a writable place.
$TempDir = $env:TEMP
if (-not $TempDir) { $TempDir = $env:TMP }
if (-not $TempDir) { $TempDir = $env:USERPROFILE }
if (-not $TempDir) { $TempDir = "." }
if (-not (Test-Path $TempDir)) { New-Item -ItemType Directory -Force -Path $TempDir | Out-Null }

Write-Log "arch: $Arch | powershell: $($PSVersionTable.PSVersion) | temp: $TempDir"

# winget installs portable packages behind symlinks in ...\WinGet\Links.
# Those shims break DLL loading for MinGW (ArchiveBinariesDependOnPath), so
# always resolve back to the real g++.exe inside the package folder.
function Resolve-RealExe ($path) {
    if (-not $path) { return $null }
    if ($path -notmatch "\\WinGet\\Links\\") { return $path }
    try {
        $item = Get-Item $path -ErrorAction Stop
        if ($item.LinkType -eq "SymbolicLink" -and $item.Target) {
            $t = $item.Target
            if ($t -is [array]) { $t = $t[0] }
            if (Test-Path $t) { return $t }
        }
    } catch { }
    $hit = Get-ChildItem -Path "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" `
            -Filter "g++.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    return $path
}

function Get-Gpp {
    $c = Get-Command g++ -ErrorAction SilentlyContinue
    if ($c) { return (Resolve-RealExe $c.Source) }

    $candidates = @(
        "C:\msys64\ucrt64\bin\g++.exe",
        "C:\msys64\mingw64\bin\g++.exe",
        "C:\mingw64\bin\g++.exe",
        "C:\MinGW\bin\g++.exe",
        "C:\TDM-GCC-64\bin\g++.exe",
        "C:\w64devkit\bin\g++.exe",
        "C:\ProgramData\chocolatey\bin\g++.exe"
    )
    foreach ($p in $candidates) { if (Test-Path $p) { return $p } }

    foreach ($root in @("$env:LOCALAPPDATA\Microsoft\WinGet\Packages",
                        "$env:ProgramFiles",
                        "${env:ProgramFiles(x86)}",
                        "$env:LOCALAPPDATA\Programs")) {
        if ($root -and (Test-Path $root)) {
            $hit = Get-ChildItem -Path $root -Filter "g++.exe" -Recurse `
                    -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    }
    return $null
}

function Get-Gdb ($gpp) {
    $c = Get-Command gdb -ErrorAction SilentlyContinue
    if ($c) { return (Resolve-RealExe $c.Source) }
    if ($gpp) {
        $sibling = Join-Path (Split-Path $gpp) "gdb.exe"
        if (Test-Path $sibling) { return $sibling }
    }
    foreach ($p in @("C:\msys64\ucrt64\bin\gdb.exe", "C:\msys64\mingw64\bin\gdb.exe",
                     "C:\mingw64\bin\gdb.exe", "C:\w64devkit\bin\gdb.exe")) {
        if (Test-Path $p) { return $p }
    }
    return $null
}

function Get-VsCode {
    $c = Get-Command code -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($p in @("$env:LOCALAPPDATA\Programs\Microsoft VS Code\bin\code.cmd",
                     "$env:ProgramFiles\Microsoft VS Code\bin\code.cmd",
                     "${env:ProgramFiles(x86)}\Microsoft VS Code\bin\code.cmd")) {
        if (Test-Path $p) { return $p }
    }
    return $null
}

# The script may be run from anywhere (C:\Users\Name, C:\Windows\System32 if
# elevated). Work out the folder that actually holds the student's code:
#   1) the current folder, if it has .cpp files
#   2) the most recently opened folder in VS Code's storage
#   3) Desktop / Documents / Downloads / OneDrive / drive roots (shallow scan)
function Find-ProjectFolder {
    $cwd = (Get-Location).Path
    if (Get-ChildItem -Path $cwd -Filter "*.cpp" -File -ErrorAction SilentlyContinue |
            Select-Object -First 1) {
        return $cwd
    }

    # VS Code keeps recent workspaces in storage.json
    foreach ($storage in @(
        "$env:APPDATA\Code\User\globalStorage\storage.json",
        "$env:APPDATA\Code\storage.json")) {
        if (Test-Path $storage) {
            try {
                $j = Get-Content $storage -Raw -ErrorAction Stop | ConvertFrom-Json
                $uris = @()
                if ($j.windowsState.openedWindows) {
                    $uris = $j.windowsState.openedWindows |
                            ForEach-Object { $_.folder } | Where-Object { $_ }
                }
                foreach ($u in $uris) {
                    $f = $u
                    if ($f -like "file:///*") { $f = $f.Substring(8) }
                    $f = [Uri]::UnescapeDataString($f).Replace("/", "\").TrimEnd("\")
                    if ($f -match '^[A-Za-z]:\\' -and (Test-Path $f)) {
                        $hit = Get-ChildItem -Path $f -Filter "*.cpp" -File `
                                -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($hit) { return $f }
                    }
                }
            } catch { }
        }
    }

    # shallow scan of the usual student folders
    $roots = @("$env:USERPROFILE\Desktop", "$env:USERPROFILE\Documents",
               "$env:USERPROFILE\Downloads", "$env:USERPROFILE\OneDrive\Desktop",
               "$env:USERPROFILE\OneDrive\Documents")
    foreach ($r in $roots) {
        if (-not $r -or -not (Test-Path $r)) { continue }
        $hit = Get-ChildItem -Path $r -Filter "*.cpp" -File -Recurse -Depth 3 `
                -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return $hit.DirectoryName }
    }

    foreach ($d in @("C:\", "D:\", "E:\")) {
        if (-not (Test-Path $d)) { continue }
        $hit = Get-ChildItem -Path $d -Filter "*.cpp" -File -Recurse -Depth 3 `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -notmatch "\\Windows\\|\\Program Files" } |
                Select-Object -First 1
        if ($hit) { return $hit.DirectoryName }
    }
    return $null
}

function Install-Gpp {
    # Route A: winget WinLibs (portable, ships g++ and gdb)
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        winget install --id $WinLibsId -e --silent `
            --accept-source-agreements --accept-package-agreements
        $g = Get-Gpp
        if ($g) { return $g }
    }

    # Route B: MSYS2 + pacman gcc/gdb
    if (-not (Test-Path "C:\msys64\usr\bin\bash.exe")) {
        if (Get-Command winget -ErrorAction SilentlyContinue) {
            winget install --id $Msys2Id -e --silent `
                --accept-source-agreements --accept-package-agreements
        }
        if (-not (Test-Path "C:\msys64\usr\bin\bash.exe")) {
            $sfx = Join-Path $TempDir "msys2-base.sfx.exe"
            try {
                Invoke-WebRequest -Uri $Msys2Sfx -OutFile $sfx -UseBasicParsing
                Start-Process -FilePath $sfx -ArgumentList "-y", "-oC:\" -Wait
            } catch { Write-Warn "MSYS2 download failed: $($_.Exception.Message)" }
        }
    }
    if (Test-Path "C:\msys64\usr\bin\bash.exe") {
        # a fresh MSYS2 fails the first sync without an initialised keyring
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
        winget install --id $VsCodeId -e --silent `
            --accept-source-agreements --accept-package-agreements
        Start-Sleep -Seconds 5
        $v = Get-VsCode
        if ($v) { return $v }
    }
    $exe = Join-Path $TempDir "VSCodeUserSetup.exe"
    try {
        Invoke-WebRequest -Uri $VsCodeUrl -OutFile $exe -UseBasicParsing
        Start-Process -FilePath $exe -ArgumentList "/VERYSILENT", "/MERGETASKS=!runcode" -Wait
    } catch { Write-Warn "VS Code download failed: $($_.Exception.Message)" }
    return Get-VsCode
}

# Installed VS Code version, e.g. "1.151.0"
function Get-VsCodeVersion ($codePath) {
    if (-not $codePath) { return $null }
    try {
        $out = & $codePath --version 2>$null | Select-Object -First 1
        if ($out) { return ($out -replace "[^0-9\.].*$", "").Trim() }
    } catch { }
    return $null
}

# Latest stable version + installer URL + sha256 straight from Microsoft's update API
function Get-LatestVsCode {
    $api = "https://update.code.visualstudio.com/api/update/win32-$Arch-user/stable/latest"
    try {
        $j = Invoke-RestMethod -Uri $api -UseBasicParsing -ErrorAction Stop
        $ver = $j.productVersion
        if (-not $ver) { $ver = $j.name }
        return [pscustomobject]@{ Version = $ver; Url = $j.url; Sha256 = $j.sha256hash }
    } catch { return $null }
}

# Compare a downloaded file against Microsoft's published sha256, when known.
function Test-Sha256 ($path, $expected) {
    if (-not $expected) { Write-Warn "no published checksum - skipping integrity check"; return $true }
    try {
        $actual = (Get-FileHash -Path $path -Algorithm SHA256).Hash
        if ($actual -eq $expected.ToUpper()) { Write-Ok "checksum verified"; return $true }
        Write-Warn "checksum MISMATCH (expected $expected, got $actual)"
        return $false
    } catch { Write-Warn "could not verify checksum: $($_.Exception.Message)"; return $true }
}

function Update-VsCode ($codePath) {
    $cur = Get-VsCodeVersion $codePath
    if (-not $cur) { Write-Warn "could not read installed VS Code version - skipping update check"; return $false }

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

    Write-Warn "VS Code is outdated ($cur -> $($latest.Version)) - updating"
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        winget upgrade --id $VsCodeId -e --silent `
            --accept-source-agreements --accept-package-agreements
        $now = Get-VsCodeVersion (Get-VsCode)
        if ($now -and $now -eq $latest.Version) { Write-Ok "updated via winget to $now"; return $true }
    }
    # winget cannot upgrade a manually-installed copy - run the installer directly
    $exe = Join-Path $TempDir "VSCodeUpdate.exe"
    try {
        Invoke-WebRequest -Uri $latest.Url -OutFile $exe -UseBasicParsing
        if (-not (Test-Sha256 $exe $latest.Sha256)) {
            Write-Warn "refusing to run an unverified installer"
            return $false
        }
        Start-Process -FilePath $exe -ArgumentList "/VERYSILENT", "/MERGETASKS=!runcode" -Wait
        $now = Get-VsCodeVersion (Get-VsCode)
        if ($now) { Write-Ok "updated via installer to $now" }
        return $true
    } catch {
        Write-Warn "VS Code update failed: $($_.Exception.Message)"
        return $false
    }
}

function Write-VsCodeConfigs ($Folder, $gpp, $gdb) {
    $dir = Join-Path $Folder ".vscode"
    if (Test-Path $dir) {
        $bak = Join-Path $Folder (".vscode-backup-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
        Copy-Item -Path $dir -Destination $bak -Recurse -Force -ErrorAction SilentlyContinue
        # keep only the 3 newest backups so re-runs do not pile up
        $old = Get-ChildItem -Path $Folder -Directory -Force -Filter ".vscode-backup-*" `
                -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -Skip 3
        foreach ($o in $old) { Remove-Item -Path $o.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    # plain variables first: `if` inline inside a hashtable is PS7-only
    $compiler = "g++"
    if ($gpp) { $compiler = $gpp }
    $debugger = "gdb.exe"
    if ($gdb) { $debugger = $gdb }
    $incDir = ""
    if ($gpp) { $incDir = Join-Path (Split-Path (Split-Path $gpp)) "include" }

    # VS Code runs the build "command" through cmd.exe. If the compiler path
    # contains a space (e.g. C:\Users\Ahsanul Haque\...\g++.exe) it must be
    # wrapped in quotes, otherwise the build task dies with
    # "The term 'C:\Users\Ahsanul' is not recognized".
    $compilerCmd = $compiler
    if ($compiler -match "\s") { $compilerCmd = "`"$compiler`"" }

    $exePath = '${fileDirname}\${fileBasenameNoExtension}.exe'

    # space-safe launcher: Code Runner shells out through cmd, so quoting
    # inside executorMap is fragile. A .cmd wrapper sidesteps that entirely.
    # chcp 65001 makes non-ASCII folder names (e.g. Bangla) survive cmd.exe.
    $runner = Join-Path $dir "run_cpp.cmd"
    $lines = @(
        "@echo off"
        "chcp 65001 >nul 2>&1"
        "setlocal"
        "`"$compiler`" -std=c++17 `"%~1`" -o `"%~dpn1.exe`""
        "if errorlevel 1 exit /b 1"
        "`"%~dpn1.exe`""
    )
    Set-Content -Path $runner -Value $lines -Encoding ASCII

    $tasks = [ordered]@{
        version = "2.0.0"
        tasks   = @(
            [ordered]@{
                label          = "build"
                type           = "shell"
                command        = $compilerCmd
                args           = @("-g", "-std=c++17", '${file}', "-o", $exePath)
                group          = [ordered]@{ kind = "build"; isDefault = $true }
                problemMatcher = @('$gcc')
            }
        )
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

    $settings = [ordered]@{
        "code-runner.runInTerminal"       = $true
        "code-runner.saveFileBeforeRun"   = $true
        "code-runner.clearPreviousOutput" = $true
        "code-runner.preserveFocus"       = $false
        "code-runner.executorMap"         = [ordered]@{
            cpp = "`"$runner`" `"`$fullFileName`""
        }
    }

    $cppProps = [ordered]@{
        configurations = @(
            [ordered]@{
                name                     = "Win32"
                includePath              = @('${workspaceFolder}/**')
                defines                  = @()
                compilerPath             = $compiler
                cStandard                = "c17"
                cppStandard              = "c++17"
                intelliSenseMode         = "windows-gcc-x64"
            }
        )
        version = 4
    }

    # IntelliSense needs the toolchain's own include dir on some WinLibs builds
    if ($incDir -and (Test-Path $incDir)) {
        $cppProps.configurations[0].includePath += $incDir
    }

    $tasks    | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $dir "tasks.json")    -Encoding UTF8
    $launch   | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $dir "launch.json")   -Encoding UTF8
    $settings | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $dir "settings.json") -Encoding UTF8
    $cppProps | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $dir "c_cpp_properties.json") -Encoding UTF8
    return $dir
}

# ============================================================ main

# The script can be started from anywhere (irm | iex runs in the current
# shell folder). Find the folder that actually holds the student's .cpp files.
Write-Step "0/8  Locating your project folder"
$here = Find-ProjectFolder
if (-not $here) {
    $here = (Get-Location).Path
    Write-Warn "no folder with .cpp files found - using the current folder"
    Write-Warn "if your code is elsewhere, cd into it and re-run this script"
} else {
    Write-Ok "project folder: $here"
}

# put the log next to the code, not in whatever folder the shell started in
$newLog = Join-Path $here "cp-setup-log.txt"
if ($LogFile -ne $newLog) {
    $LogFile = $newLog
    try { Add-Content -Path $LogFile -Value "`nproject folder: $here" -Encoding UTF8 } catch { $LogFile = $null }
}

if ($Arch -eq "arm64") {
    Write-Warn "ARM64 Windows detected - installing the ARM64 build of VS Code"
    Write-Warn "the MinGW toolchain is x64 and will run under emulation (slower but works)"
}

Write-Step "1/8  Looking for a C++ compiler"
$gpp = Get-Gpp
if ($gpp) {
    Write-Ok "g++ found: $gpp"
} else {
    Write-Warn "g++ not found - installing"
    Write-Step "2/8  Installing MinGW-w64 (WinLibs) / MSYS2 fallback"
    $gpp = Install-Gpp
    if ($gpp) { Write-Ok "installed: $gpp" }
    else { Write-Warn "g++ still missing - install MinGW-w64 manually and re-run" }
}

Write-Step "3/8  Looking for a debugger (gdb)"
$gdb = Get-Gdb $gpp
if ($gdb) { Write-Ok "gdb found: $gdb" }
else { Write-Warn "gdb not found - compiling/running still works, F5 debugging will not" }

Write-Step "4/8  Configuring PATH"
if ($gpp) {
    $bin = Split-Path $gpp
    try {
        $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
        if (-not $userPath) { $userPath = "" }
        if ($userPath -notlike "*$bin*") {
            [Environment]::SetEnvironmentVariable("Path", ($userPath.TrimEnd(";") + ";" + $bin), "User")
        }
        Write-Ok "User PATH includes $bin"
    } catch { Write-Warn "could not update User PATH: $($_.Exception.Message)" }
    if ($env:Path -notlike "*$bin*") { $env:Path = "$bin;$env:Path" }
    Write-Ok "session PATH updated"
}

Write-Step "5/8  Looking for VS Code"
$code = Get-VsCode
if (-not $code) {
    Write-Warn "VS Code not found - installing"
    $code = Install-VsCode
}
if ($code) { Write-Ok "VS Code: $code" }
else { Write-Warn "VS Code install failed - download from code.visualstudio.com" }

Write-Step "6/8  Checking VS Code version (update if outdated)"
if ($code) { $null = Update-VsCode $code }

Write-Step "7/8  Installing extensions (C/C++, Code Runner, CPH)"
if ($code) {
    $exts = @("ms-vscode.cpptools",
              "formulahendry.code-runner",
              "DivyanshuAgrawal.competitive-programming-helper")
    foreach ($ext in $exts) {
        & $code --install-extension $ext --force | Out-Null
        Write-Ok "extension: $ext"
    }
}

Write-Step "8/8  Writing .vscode config in: $here"
$cfg = Write-VsCodeConfigs -Folder $here -gpp $gpp -gdb $gdb
Write-Ok "written: $cfg"

Write-Step "Smoke test"
$probe = Join-Path $TempDir ("cp_smoke_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force -Path $probe | Out-Null
$hello = Join-Path $probe "hello.cpp"
@'
#include <iostream>
int main() {
    std::cout << "hello world\n";
    return 0;
}
'@ | Set-Content $hello -Encoding UTF8

if ($gpp) {
    & $gpp $hello -o (Join-Path $probe "hello.exe")
    if (Test-Path (Join-Path $probe "hello.exe")) {
        & (Join-Path $probe "hello.exe")
        Write-Ok "compile + run works"
    } else {
        Write-Warn "compile failed - read the g++ output above"
    }
} else {
    Write-Warn "skipped: no compiler"
}
Remove-Item -Recurse -Force $probe -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- summary
Write-Host "`n---------------- SUMMARY ----------------" -ForegroundColor Cyan
Write-Log "`n---------------- SUMMARY ----------------"

$smokeOk = (Test-Path $cfg)
$gppVer = "missing"
if ($gpp) { try { $gppVer = (& $gpp --version 2>$null | Select-Object -First 1) } catch { $gppVer = "error" } }
$gdbVer = "missing"
if ($gdb) { try { $gdbVer = (& $gdb --version 2>$null | Select-Object -First 1) } catch { $gdbVer = "error" } }
$codeVer = "missing"
if ($code) { $codeVer = Get-VsCodeVersion $code }

$rows = @(
    @("project folder", $here),
    @("g++",            $gppVer),
    @("gdb",            $gdbVer),
    @("VS Code",        "$codeVer  ($Arch)"),
    @(".vscode config", $(if ($smokeOk) { "written" } else { "FAILED" })),
    @("PATH",           $(if ($gpp) { "set" } else { "not set" })),
    @("log file",       $LogFile)
)
foreach ($r in $rows) {
    $line = "  {0,-16} : {1}" -f $r[0], $r[1]
    Write-Host $line
    Write-Log $line
}

Write-Host "`nDone." -ForegroundColor Cyan
Write-Host "Close VS Code COMPLETELY, reopen it, then open this folder:" -ForegroundColor Cyan
Write-Host "  $here" -ForegroundColor Cyan
Write-Host "Use the Run Code button to run, or F5 to debug." -ForegroundColor Cyan
if ($LogFile) {
    Write-Host "`nIf something is still broken, send this file to your TA:" -ForegroundColor Yellow
    Write-Host "  $LogFile" -ForegroundColor Yellow
}
Write-Log "`nDone. Reopen VS Code completely."
