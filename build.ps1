$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$onWindows = if ($PSVersionTable.PSVersion.Major -ge 6) { [bool]$IsWindows } else { $true }
$exeSuffix = if ($onWindows) { '.exe' } else { '' }
$prefix    = if ($onWindows) { 'windows' } else { 'linux' }
$cmake     = Join-Path $PSScriptRoot ".deps/cmake/bin/cmake$exeSuffix"

$state = [ordered]@{
    Clean  = $false
    Open   = $false
    FixGpg = $false
}

function Run([string]$File, [string[]]$Arguments) {
    Write-Host ">> $File $($Arguments -join ' ')" -ForegroundColor DarkGray
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }
}

function Get-Presets {
    $names = @()
    $file = Join-Path $PSScriptRoot 'CMakePresets.json'
    if (Test-Path $file) {
        try {
            $json = Get-Content $file -Raw | ConvertFrom-Json
            $names = @($json.configurePresets |
                Where-Object { -not $_.hidden } |
                ForEach-Object { $_.name })
        } catch { }
    }
    $mine = @($names | Where-Object { $_ -like "$prefix*" })
    if ($mine.Count -gt 0) { return $mine }
    return @("$prefix-debug", "$prefix-release")
}

function Open-Folder([string]$Path) {
    if (-not (Test-Path $Path)) {
        Write-Host "Folder not found: $Path" -ForegroundColor Yellow
        $Path = Join-Path $PSScriptRoot 'build'
        if (-not (Test-Path $Path)) {
            Write-Host "No build folder yet." -ForegroundColor Yellow
            return
        }
    }
    if ($onWindows) {
        Start-Process explorer.exe -ArgumentList "`"$Path`""
    }
    elseif (Get-Command dolphin -ErrorAction SilentlyContinue) {
        Start-Process dolphin -ArgumentList "`"$Path`""
    }
    elseif (Get-Command xdg-open -ErrorAction SilentlyContinue) {
        Start-Process xdg-open -ArgumentList "`"$Path`""
    }
    else {
        Write-Host "No file manager found (tried dolphin and xdg-open). Folder: $Path" -ForegroundColor Yellow
    }
}

function Invoke-Bootstrap {
    $python = @('python', 'python3') |
        Where-Object { Get-Command $_ -ErrorAction SilentlyContinue } |
        Select-Object -First 1
    if (-not $python) { throw "Python not found on PATH." }

    $bsArgs = @('tools/bootstrap.py', '--jdk')
    if ($onWindows) { $bsArgs += '--angle' }

    $oldPath = $env:PATH
    try {
        if ($onWindows -and $state.FixGpg) {
            $gitBin = Join-Path $env:ProgramFiles 'Git\usr\bin'
            if (Test-Path (Join-Path $gitBin 'gpg.exe')) {
                $cleaned = ($env:PATH -split ';' | Where-Object { $_ -notmatch 'Gpg4win|GnuPG' }) -join ';'
                $env:PATH = "$gitBin;$cleaned"
                Write-Host "Using Git's gpg for bootstrap." -ForegroundColor Cyan
            }
            else {
                Write-Host "Git's gpg not found at $gitBin, continuing without it." -ForegroundColor Yellow
            }
        }
        Run $python $bsArgs
    }
    finally { $env:PATH = $oldPath }
}


function Invoke-Build([string]$Preset) {
    $outDir = Join-Path $PSScriptRoot "build/$Preset"

    if (-not (Test-Path $cmake)) {
        Write-Host "Pinned toolchain not found, running bootstrap first." -ForegroundColor Cyan
        Invoke-Bootstrap
    }
    if (-not (Test-Path $cmake)) {
        throw "Pinned cmake still missing at $cmake. Bootstrap did not finish."
    }

    if ($state.Clean -and (Test-Path $outDir)) {
        Write-Host "Removing $outDir" -ForegroundColor Cyan
        Remove-Item $outDir -Recurse -Force
    }

    $isDebug = $Preset -match '(^|-)debug($|-)'

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    Run $cmake @('--preset', $Preset)

    if ($isDebug) {
        Write-Host "Debug preset detected - building without tests." -ForegroundColor Yellow

        Run $cmake @('--build', '--preset', $Preset, '--target', 'venture', 'venture-runtime')
    }
    else {
        Run $cmake @('--build', '--preset', $Preset)

        Write-Host "Running tests for $Preset..." -ForegroundColor Cyan
        Run $cmake @('--build', '--preset', $Preset, '--target', 'test')
    }

    $sw.Stop()

    Write-Host ""
    Write-Host ("Build '{0}' finished in {1:mm\:ss}." -f $Preset, $sw.Elapsed) -ForegroundColor Green
    Write-Host "Output: $outDir"

    if ($state.Open) {
        Open-Folder $outDir
    }
}


function Invoke-Package {
    if (-not $onWindows) { throw "Windows installer packaging is available only on Windows." }
    if (-not (Test-Path $cmake)) {
        Write-Host "Pinned toolchain not found, running bootstrap first." -ForegroundColor Cyan
        Invoke-Bootstrap
    }
    if (-not (Test-Path $cmake)) { throw "Pinned cmake still missing at $cmake. Bootstrap did not finish." }

    $makensisCandidates = @(
        (Join-Path $PSScriptRoot '.deps/nsis/makensis.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe'),
        (Join-Path $env:ProgramFiles 'NSIS\makensis.exe')
    )
    $makensis = $makensisCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $makensis -and -not (Get-Command makensis.exe -ErrorAction SilentlyContinue)) {
        throw "NSIS 3 is required for the setup installer. Install it (for example: winget install --id NSIS.NSIS), then select Package again."
    }

    $preset = 'windows-release'
    $outDir = Join-Path $PSScriptRoot "build/$preset"
    if ($state.Clean -and (Test-Path $outDir)) {
        Write-Host "Removing $outDir" -ForegroundColor Cyan
        Remove-Item $outDir -Recurse -Force
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Run $cmake @('--preset', $preset)
    Run $cmake @('--build', $outDir, '--target', 'package-windows')
    $sw.Stop()
    Write-Host ""
    Write-Host ("Windows package finished in {0:mm\:ss}." -f $sw.Elapsed) -ForegroundColor Green
    Write-Host "Packages: $(Join-Path $PSScriptRoot 'dist')"
    if ($state.Open) { Open-Folder (Join-Path $PSScriptRoot 'dist') }
}

function Get-WslDistros([string]$WslExe) {
    $output = & $WslExe --list --quiet 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    return @($output | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ })
}

function Invoke-WslLinuxRelease {
    $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $wsl) { throw "WSL was not found. Enable WSL, then select All releases again." }
    $wslExe = $wsl.Source
    $distro = 'Ubuntu-22.04'

    if ((Get-WslDistros $wslExe) -notcontains $distro) {
        Write-Host "Installing WSL Ubuntu 22.04. WSL may ask for administrator approval or a reboot." -ForegroundColor Cyan
        & $wslExe --set-default-version 2
        if ($LASTEXITCODE -ne 0) { throw "Could not set WSL 2 as the default. Enable/update WSL, then retry." }
        & $wslExe --install --distribution $distro
        if ($LASTEXITCODE -ne 0) { throw "WSL could not install Ubuntu 22.04. Resolve the WSL prompt or reboot, then retry." }
        if ((Get-WslDistros $wslExe) -notcontains $distro) {
            throw "Ubuntu 22.04 is not ready yet. Reboot if WSL requested it, then select All releases again."
        }
    }

    $details = ((& $wslExe --list --verbose 2>$null) -join "`n") -replace "`0", ''
    $distroLine = ($details -split "`r?`n" | Where-Object { $_ -match [regex]::Escape($distro) } | Select-Object -First 1)
    if (-not $distroLine) { throw "Could not determine the WSL version for $distro." }
    if ($distroLine -notmatch '\s2\s*$') {
        Write-Host "Converting $distro to WSL 2..." -ForegroundColor Cyan
        Run $wslExe @('--set-version', $distro, '2')
    }

    $uidOutput = & $wslExe --distribution $distro --exec id -u 2>$null
    $uid = (($uidOutput -join '') -replace "`0", '').Trim()
    if ($LASTEXITCODE -ne 0 -or -not $uid -or $uid -eq '0') {
        Write-Host "Complete Ubuntu's first-run setup and create a normal Linux user." -ForegroundColor Yellow
        & $wslExe --distribution $distro
        if ($LASTEXITCODE -ne 0) { throw "Ubuntu first-run setup did not complete." }
        $uidOutput = & $wslExe --distribution $distro --exec id -u 2>$null
        $uid = (($uidOutput -join '') -replace "`0", '').Trim()
        if ($LASTEXITCODE -ne 0 -or -not $uid -or $uid -eq '0') {
            throw "Ubuntu needs a non-root default user. Complete its first-run setup, then retry."
        }
    }

    $linuxRootOutput = & $wslExe --distribution $distro --exec wslpath -a $PSScriptRoot
    if ($LASTEXITCODE -ne 0) { throw "Could not translate the repository path for WSL." }
    $linuxRoot = (($linuxRootOutput -join '') -replace "`0", '').Trim()
    $quotedRoot = $linuxRoot.Replace("'", "'\''")
    $command = "cd -- '$quotedRoot' && bash tools/build_linux_release_wsl.sh '$quotedRoot'"
    Write-Host "Building Linux release in $distro..." -ForegroundColor Cyan
    & $wslExe --distribution $distro --exec bash -lc $command
    if ($LASTEXITCODE -ne 0) { throw "The Ubuntu 22.04 Linux release build failed." }
}

function Publish-ReleaseUpload {
    $dist = Join-Path $PSScriptRoot 'dist'
    $linuxPackages = Join-Path $dist 'packages-wsl'
    $windowsFiles = @(
        (Join-Path $dist 'Lazer-windows64.zip'),
        (Join-Path $dist 'Lazer-windows64-setup.exe')
    )
    foreach ($path in $windowsFiles) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Expected Windows release file was not created: $path"
        }
    }

    $linuxFiles = @(Get-ChildItem -LiteralPath $linuxPackages -File |
        Where-Object { $_.Name -match '^Lazer-.*-linux-x86_64\.(tar\.gz|deb|rpm|AppImage|flatpak)$' })
    foreach ($format in @('tar\.gz$', '\.deb$', '\.rpm$', '\.AppImage$', '\.flatpak$')) {
        if (-not ($linuxFiles | Where-Object { $_.Name -match $format })) {
            throw "Linux packaging did not produce the expected format: $format"
        }
    }
    $linuxChecksums = Join-Path $linuxPackages 'SHA256SUMS-linux.txt'
    $aurSource = Join-Path $linuxPackages 'aur'
    if (-not (Test-Path -LiteralPath $linuxChecksums -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $aurSource 'PKGBUILD') -PathType Leaf)) {
        throw "Linux packaging did not produce its checksums and AUR metadata."
    }

    $staging = Join-Path $dist ('.release-upload-' + [Guid]::NewGuid().ToString('N'))
    $releaseFolder = Join-Path $dist 'release-upload'
    $backup = $null
    New-Item -ItemType Directory -Path $staging | Out-Null
    try {
        foreach ($path in $windowsFiles + @($linuxFiles.FullName) + @($linuxChecksums)) {
            Copy-Item -LiteralPath $path -Destination $staging
        }
        $aurTarget = Join-Path $staging 'aur'
        New-Item -ItemType Directory -Path $aurTarget | Out-Null
        Get-ChildItem -LiteralPath $aurSource -Force | Copy-Item -Destination $aurTarget -Recurse -Force

        $hashLines = @(Get-ChildItem -LiteralPath $staging -File -Recurse |
            Sort-Object FullName | ForEach-Object {
                $relative = $_.FullName.Substring($staging.Length).TrimStart('\').Replace('\', '/')
                '{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $relative
            })
        [IO.File]::WriteAllLines((Join-Path $staging 'SHA256SUMS.txt'), [string[]]$hashLines, [Text.Encoding]::ASCII)

        if (Test-Path -LiteralPath $releaseFolder) {
            $backup = Join-Path $dist ('release-upload.previous-' + [Guid]::NewGuid().ToString('N'))
            Move-Item -LiteralPath $releaseFolder -Destination $backup
        }
        Move-Item -LiteralPath $staging -Destination $releaseFolder
    }
    catch {
        if ($backup -and (Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $releaseFolder)) {
            Move-Item -LiteralPath $backup -Destination $releaseFolder
        }
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        throw
    }

    if ($backup) { Write-Host "Previous upload folder preserved at $backup" -ForegroundColor Yellow }
    Write-Host "All release files are in: $releaseFolder" -ForegroundColor Green
    if ($state.Open) { Open-Folder $releaseFolder }
}

function Invoke-AllReleases {
    Invoke-Package
    Invoke-WslLinuxRelease
    Publish-ReleaseUpload
}


function Show-Menu([string[]]$Presets) {
    Clear-Host
    Write-Host "================ Lazer build ================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host " Build" -ForegroundColor Yellow
    for ($i = 0; $i -lt $Presets.Count; $i++) {
        Write-Host ("   [{0}] {1}" -f ($i + 1), $Presets[$i])
    }
    Write-Host ""
    Write-Host " Options" -ForegroundColor Yellow
    Write-Host ("   [C] Clean before building      : {0}" -f $(if ($state.Clean) { 'ON' } else { 'off' }))
    Write-Host ("   [O] Open folder after build    : {0}" -f $(if ($state.Open) { 'ON' } else { 'off' }))
    if ($onWindows) {
        Write-Host ("   [G] Use Git's gpg in bootstrap : {0}" -f $(if ($state.FixGpg) { 'ON' } else { 'off' }))
    }
    Write-Host ""
    Write-Host " Tools" -ForegroundColor Yellow
    if ($onWindows) { Write-Host "   [P] Create Windows release package (ZIP + setup EXE)" }
    if ($onWindows) { Write-Host "   [A] Build all release files (Windows + Linux via WSL)" }
    Write-Host "   [B] Run bootstrap"
    Write-Host "   [F] Open a build folder"
    Write-Host "   [Q] Quit"
    Write-Host ""
}

function Read-PresetChoice([string[]]$Presets, [string]$Prompt) {
    $answer = Read-Host $Prompt
    $n = 0
    if ([int]::TryParse($answer, [ref]$n) -and $n -ge 1 -and $n -le $Presets.Count) {
        return $Presets[$n - 1]
    }
    return $null
}

$presets = Get-Presets

while ($true) {
    Show-Menu $presets
    $choice = (Read-Host "Choose").Trim()

    if ($choice -match '^[Qq]$') { break }

    try {
        if ($choice -match '^\d+$') {
            $n = [int]$choice
            if ($n -ge 1 -and $n -le $presets.Count) {
                Invoke-Build $presets[$n - 1]
            }
            else {
                Write-Host "No such option." -ForegroundColor Yellow
            }
        }
        elseif ($choice -match '^[Cc]$') { $state.Clean = -not $state.Clean; continue }
        elseif ($choice -match '^[Oo]$') { $state.Open = -not $state.Open; continue }
        elseif ($choice -match '^[Gg]$' -and $onWindows) { $state.FixGpg = -not $state.FixGpg; continue }
        elseif ($choice -match '^[Pp]$' -and $onWindows) { Invoke-Package }
        elseif ($choice -match '^[Aa]$' -and $onWindows) { Invoke-AllReleases }
        elseif ($choice -match '^[Bb]$') { Invoke-Bootstrap }
        elseif ($choice -match '^[Ff]$') {
            for ($i = 0; $i -lt $presets.Count; $i++) {
                Write-Host ("   [{0}] {1}" -f ($i + 1), $presets[$i])
            }
            $pick = Read-PresetChoice $presets "Which one"
            if ($pick) { Open-Folder (Join-Path $PSScriptRoot "build/$pick") }
            else { Write-Host "No such option." -ForegroundColor Yellow }
        }
        else {
            Write-Host "No such option." -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host ""
        Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
    }

    Write-Host ""
    Read-Host "Press Enter to return to the menu" | Out-Null
}