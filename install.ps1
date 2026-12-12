# Run in Windows PowerShell 5.1 or PowerShell 7.
& {
    param([string] $ScriptRoot)

    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $Root = Join-Path $env:USERPROFILE '.studiorec'
    $Bin = Join-Path $Root 'bin'
    $Models = Join-Path $Root 'models'
    $Engine = Join-Path $Root 'engine'
    $Scratch = Join-Path ([IO.Path]::GetTempPath()) ('studiorec-' + [Guid]::NewGuid())
    New-Item -ItemType Directory -Force $Bin, $Models, $Engine, $Scratch | Out-Null

    function Refresh-Path {
        $paths = @($Bin) + ($env:Path -split ';') +
            ([Environment]::GetEnvironmentVariable('Path', 'User') -split ';') +
            ([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';')
        $env:Path = ($paths | Where-Object { $_ } | Select-Object -Unique) -join ';'
    }

    function Find-Tool([string] $Name) {
        $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $cmd.Source }
    }

    function Install-Package([string] $Id) {
        $winget = Find-Tool winget.exe
        if (!$winget) { return $false }
        & $winget install --id $Id --exact --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Host
        $status = $LASTEXITCODE
        Refresh-Path
        return $status -eq 0
    }

    function Get-Repo {
        if ($ScriptRoot -and (Test-Path (Join-Path $ScriptRoot 'engine\studio_web.py'))) {
            return $ScriptRoot
        }
        $git = Find-Tool git.exe
        if (!$git) {
            [void](Install-Package Git.Git)
            $git = Find-Tool git.exe
            if (!$git) {
                $git = Join-Path $env:ProgramFiles 'Git\cmd\git.exe'
                if (!(Test-Path $git)) { throw 'Install Git for Windows, then rerun the StudioRec installer.' }
            }
        }
        $clone = Join-Path $Root 'repo'
        if (Test-Path (Join-Path $clone '.git')) {
            & $git -C $clone pull --ff-only | Out-Host
        } else {
            & $git clone --depth 1 'https://github.com/yontanbe/studiorec.git' $clone | Out-Host
        }
        if ($LASTEXITCODE -ne 0) { throw 'Could not download StudioRec from GitHub.' }
        return $clone
    }

    function Test-FFmpeg {
        $ffmpeg = Find-Tool ffmpeg.exe
        $ffprobe = Find-Tool ffprobe.exe
        if (!$ffmpeg -or !$ffprobe) { return $false }
        $filters = (& $ffmpeg -hide_banner -filters | Out-String)
        if ($LASTEXITCODE -ne 0) { return $false }
        $encoders = (& $ffmpeg -hide_banner -encoders | Out-String)
        if ($LASTEXITCODE -ne 0) { return $false }
        & $ffprobe -version | Out-Null
        return ($LASTEXITCODE -eq 0 -and $filters -match '\bsubtitles\b' -and
                $filters -match '\bloudnorm\b' -and $filters -match '\bdeesser\b' -and
                $encoders -match '\blibx264\b' -and $encoders -match '\blibx265\b')
    }

    function Get-Archive([string] $Url, [string] $Name) {
        $archive = Join-Path $Scratch "$Name.zip"
        $directory = Join-Path $Scratch $Name
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $archive
        Expand-Archive -LiteralPath $archive -DestinationPath $directory
        return $directory
    }

    function Test-Python([string] $Exe, [string[]] $Flags = @()) {
        if (!$Exe) { return $false }
        & $Exe @Flags -c 'import sys, venv; raise SystemExit(sys.version_info < (3, 10))' 2>$null
        return $LASTEXITCODE -eq 0
    }

    function Get-Python {
        $launcher = Find-Tool py.exe
        if (Test-Python $launcher @('-3')) {
            $exe = & $launcher -3 -c 'import sys; print(sys.executable)'
            return $exe
        }
        $python = Find-Tool python.exe
        if ($python -and $python -notlike '*\Microsoft\WindowsApps\*' -and (Test-Python $python)) {
            return $python
        }
        foreach ($base in @((Join-Path $env:LOCALAPPDATA 'Programs\Python'), $env:ProgramFiles)) {
            $exe = Join-Path $base 'Python312\python.exe'
            if ((Test-Path $exe) -and (Test-Python $exe)) { return $exe }
        }
    }

    function Get-Model([string] $Name, [string] $Url) {
        $target = Join-Path $Models $Name
        if ((Test-Path $target) -and (Get-Item $target).Length -gt 0) { return }
        Write-Host "Downloading $Name"
        $curl = Find-Tool curl.exe
        if ($curl) {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & $curl -fL --retry 3 --continue-at - -o "$target.part" $Url
                if ($LASTEXITCODE -ne 0) {
                    & $curl -fL --retry 3 -o "$target.part" $Url
                    if ($LASTEXITCODE -ne 0) { throw "Failed to download $Name." }
                }
            } finally {
                $ErrorActionPreference = $prevEap
            }
        } else {
            Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile "$target.part"
        }
        Move-Item -Force "$target.part" $target
    }

    try {
        Refresh-Path
        $repo = Get-Repo
        if (!(Test-FFmpeg)) {
            [void](Install-Package Gyan.FFmpeg)
            if (!(Test-FFmpeg)) {
                # Gyan's ZIP includes the subtitle filters and both encoders StudioRec uses.
                $directory = Get-Archive 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip' ffmpeg
                foreach ($tool in @('ffmpeg.exe', 'ffprobe.exe')) {
                    $exe = Get-ChildItem $directory -Recurse -Filter $tool | Select-Object -First 1
                    if (!$exe) { throw "Missing $tool in FFmpeg archive." }
                    Copy-Item -Force $exe.FullName $Bin
                }
                if (!(Test-FFmpeg)) { throw 'FFmpeg is missing the required subtitle filters or codecs.' }
            }
        }
        $whisper = Find-Tool whisper-cli.exe
        if (!$whisper) {
            $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
            $assets = (Invoke-RestMethod -Uri 'https://api.github.com/repos/ggml-org/whisper.cpp/releases/latest').assets
            $names = switch ($arch) {
                ARM64 { 'whisper-bin-win-cpu-arm64.zip'; 'whisper-bin-x64.zip' }
                x86 { 'whisper-bin-Win32.zip' }
                default { 'whisper-bin-x64.zip' }
            }
            $asset = foreach ($name in $names) {
                $match = $assets | Where-Object { $_.name -eq $name } | Select-Object -First 1
                if ($match) { $match; break }
            }
            if (!$asset) { throw "whisper.cpp has no Windows CPU package for $arch." }
            $directory = Get-Archive $asset.browser_download_url whisper
            $exe = Get-ChildItem $directory -Recurse -Filter whisper-cli.exe | Select-Object -First 1
            if (!$exe) { throw 'Missing whisper-cli.exe in whisper.cpp archive.' }
            # Keep Windows DLLs and CPU backends alongside the executable.
            Copy-Item -Force -Recurse (Join-Path $exe.DirectoryName '*') $Bin
        }

        $Venv = Join-Path $Root 'venv'
        $python = Join-Path $Venv 'Scripts\python.exe'
        if (!(Test-Path $python) -or !(Test-Python $python)) {
            $base = Get-Python
            if (!$base) {
                [void](Install-Package Python.Python.3.12)
                $base = Get-Python
            }
            if (!$base) { throw 'Install Python 3.10 or later from python.org, then rerun the StudioRec installer.' }
            & $base -m venv $Venv
            if ($LASTEXITCODE -ne 0) { throw 'Could not create the StudioRec Python environment.' }
        }
        & $python -m pip install --upgrade pip
        if ($LASTEXITCODE -ne 0) { throw 'Could not update pip.' }
        & $python -m pip install 'pillow>=9.1' python-bidi arabic-reshaper noisereduce scipy soundfile
        if ($LASTEXITCODE -ne 0) { throw 'Could not install the Python rendering dependencies.' }
        try {
            & $python -m pip install pedalboard
            if ($LASTEXITCODE -ne 0) { Write-Host 'Spotify Pedalboard unavailable on this platform. StudioRec will use FFmpeg studio mastering.' }
        } catch {
            Write-Host 'Spotify Pedalboard unavailable on this platform. StudioRec will use FFmpeg studio mastering.'
        }
        Get-Model 'ggml-ivrit-turbo.bin' 'https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin'
        Get-Model 'ggml-large-v3-turbo.bin' 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin'
        foreach ($file in @('studiorec_engine.py', 'overlay_renderer.py', 'audio_mastering.py', 'studio_web.py')) {
            Copy-Item -Force (Join-Path $repo "engine\$file") $Engine
        }

        $userPaths = [Environment]::GetEnvironmentVariable('Path', 'User') -split ';'
        $userPaths = @($Bin) + ($userPaths | Where-Object { $_ -and $_ -ine $Bin })
        [Environment]::SetEnvironmentVariable('Path', ($userPaths -join ';'), 'User')
        $launcher = Join-Path $Root 'StudioRec.bat'
        @'
@echo off
setlocal
set "PATH=%~dp0bin;%PATH%"
"%~dp0venv\Scripts\python.exe" "%~dp0engine\studio_web.py" --open %*
if errorlevel 1 pause
'@ | Set-Content -LiteralPath $launcher -Encoding ASCII
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $desktop 'StudioRec.lnk'))
        $shortcut.TargetPath = $launcher
        $shortcut.WorkingDirectory = $Root
        $shortcut.Description = 'Open StudioRec Web Studio'
        $shortcut.IconLocation = "$python,0"
        $shortcut.Save()

        & $python (Join-Path $Engine 'studio_web.py') --ai-status
        Write-Host 'Open StudioRec with the desktop shortcut.'
    } finally {
        Remove-Item -LiteralPath $Scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
} $PSScriptRoot
