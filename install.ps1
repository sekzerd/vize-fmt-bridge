<#
.SYNOPSIS
    Install vize-fmt-bridge from a GitHub release and wire it into Zed's formatting and
    Vue language-server configuration.

.DESCRIPTION
    * downloads the release asset for this machine's architecture (.zip); verifies .sha256 when present
    * installs into %LOCALAPPDATA%\Programs\vize-fmt-bridge (override with -Prefix)
    * locates the local vize.exe (native exe on PATH / common install locations)
    * locates Zed's settings.json (%APPDATA%\Zed\settings.json)
    * writes: lsp.vue-language-server     -> vize lsp
              languages.Vue.js            -> Vize formats .vue itself
              languages.TypeScript/TSX/JavaScript -> vize-fmt-bridge as external formatter
    Keys you already have are never replaced, only their paths are refreshed.
    The file is backed up before writing and validated afterwards.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File install.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File install.ps1 -Version v0.1.0 -DryRun

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File install.ps1 -FromFile .\dist\vize-fmt-bridge.exe -NoConfig
#>
[CmdletBinding()]
param(
    [string]$Version = "latest",
    [string]$Prefix,
    [string]$VizePath,
    [string]$Settings,
    [switch]$NoConfig,
    [string]$FromFile,
    [switch]$DryRun,
    [switch]$ReplaceEslint,
    # Upgrade only when a different release is published (the default behaviour; kept for scripts)
    [switch]$Update,
    # Reinstall even when the installed version already matches
    [switch]$Force,
    # Report installed vs latest and exit without touching anything
    [switch]$Check,
    # HTTP(S) proxy for the GitHub calls, e.g. http://127.0.0.1:10808 (also read from $env:HTTPS_PROXY)
    [string]$Proxy
)

$ErrorActionPreference = "Stop"
$Repo    = "sekzerd/vize-fmt-bridge"
$BinName = "vize-fmt-bridge"

# GitHub needs TLS 1.2; Windows PowerShell 5.1 defaults lower on some machines.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

function Resolve-Proxy {
    if ($Proxy) { return $Proxy }
    foreach ($n in @("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy")) {
        $v = [Environment]::GetEnvironmentVariable($n)
        if ($v) { return $v }
    }
    return ""
}
$ProxyUrl = Resolve-Proxy

# Every network call is bounded: without a timeout a filtered connection looks like a hang.
function Invoke-ReleaseApi([string]$url) {
    $p = @{
        Uri             = $url
        Headers         = @{ "User-Agent" = "vize-fmt-bridge-installer" }
        TimeoutSec      = 60
        UseBasicParsing = $true
    }
    if ($ProxyUrl) { $p.Proxy = $ProxyUrl }
    Invoke-RestMethod @p
}

function Save-Url([string]$url, [string]$dest) {
    $p = @{
        Uri             = $url
        OutFile         = $dest
        TimeoutSec      = 600
        UseBasicParsing = $true
    }
    if ($ProxyUrl) { $p.Proxy = $ProxyUrl }
    Invoke-WebRequest @p
}

function Write-Info($m)  { Write-Host "[vize-bridge] $m" -ForegroundColor Cyan }
function Write-Ok($m)    { Write-Host "[vize-bridge] $m" -ForegroundColor Green }
function Write-Warn2($m) { Write-Host "[vize-bridge] $m" -ForegroundColor Yellow }
function Fail($m) {
    Write-Host "[vize-bridge] error: $m" -ForegroundColor Red
    # `irm ... | iex` runs this as a script block: `exit` there closes the user's shell, so only
    # exit when we were launched via -File.
    if ($PSCommandPath) { exit 1 }
    throw ("vize-fmt-bridge installer failed: " + $m)
}

# ---------------- 1. target platform ----------------
switch ($env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { $arch = "x86_64" }
    "ARM64" { $arch = "aarch64" }
    default { Fail "unsupported architecture: $env:PROCESSOR_ARCHITECTURE" }
}
$Target = $arch + "-pc-windows-msvc"

if (-not $Prefix) { $Prefix = Join-Path $env:LOCALAPPDATA ("Programs\" + $BinName) }
$ExePath = Join-Path $Prefix ($BinName + ".exe")

Write-Info ("target: " + $Target)
Write-Info ("install dir: " + $Prefix)

# ---------------- 2. fetch the binary ----------------
function Get-Release([string]$ver) {
    $api = if ($ver -eq "latest") {
        "https://api.github.com/repos/$Repo/releases/latest"
    } else {
        "https://api.github.com/repos/$Repo/releases/tags/$ver"
    }
    return Invoke-ReleaseApi $api
}

function Save-Asset($release, [string]$name, [string]$dest) {
    $asset = $release.assets | Where-Object { $_.name -eq $name }
    if (-not $asset) {
        $have = ($release.assets | ForEach-Object { $_.name }) -join ", "
        Fail ("release " + $release.tag_name + " has no " + $name + ". Available assets: " + $have)
    }
    Save-Url $asset.browser_download_url $dest

    $shaAsset = $release.assets | Where-Object { $_.name -eq ($name + ".sha256") }
    if ($shaAsset) {
        $shaFile = $dest + ".sha256"
        Save-Url $shaAsset.browser_download_url $shaFile
        $expect = (([string](Get-Content $shaFile -Raw)) -split "\s+")[0].ToLower()
        $actual = (Get-FileHash $dest -Algorithm SHA256).Hash.ToLower()
        Remove-Item $shaFile -ErrorAction SilentlyContinue
        if ($expect -ne $actual) { Fail ("sha256 mismatch (expected " + $expect + ", got " + $actual + ")") }
        Write-Ok "sha256 verified"
    }
}

$VersionFile = Join-Path $Prefix "VERSION"

# Run "<exe> --version" without blocking: an older build that does not know the flag falls back to
# reading stdin, and an inherited console stdin would make it wait forever.
function Get-ExeVersion([string]$exe) {
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = "--version"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.StandardInput.Close()
        if (-not $proc.WaitForExit(5000)) {
            try { $proc.Kill() } catch { }
            return ""
        }
        $out = $proc.StandardOutput.ReadToEnd()
        if ($out -match '(\d+\.\d+\.\d+)') { return "v" + $Matches[1] }
    } catch { }
    return ""
}

function Get-InstalledTag {
    if (Test-Path $VersionFile) { return [string]((Get-Content $VersionFile -Raw)).Trim() }
    if (Test-Path $ExePath) { return (Get-ExeVersion $ExePath) }
    return ""
}

function Normalize-Ver([string]$v) { return ($v -replace '^v', '') }

$release = $null
$Tag = ""
if (-not $FromFile) {
    Write-Info ("proxy: " + $(if ($ProxyUrl) { $ProxyUrl } else { "none (using the system default)" }))
    Write-Info ("resolving " + $(if ($Version -eq "latest") { "the latest release" } else { $Version }) + " from api.github.com ...")
    try {
        $release = Get-Release $Version
    } catch {
        Fail ("could not reach api.github.com: " + $_.Exception.Message +
              ". If you are behind a proxy, run with -Proxy http://127.0.0.1:10808 (or set `$env:HTTPS_PROXY).")
    }
    if (-not $release -or -not $release.tag_name) { Fail "could not determine the latest release tag" }
    $Tag = [string]$release.tag_name
    Write-Ok ("release: " + $Tag)
}
$Installed = Get-InstalledTag

if ($Check) {
    Write-Host ("installed : " + $(if ($Installed) { $Installed } else { "none" }))
    Write-Host ("latest    : " + $(if ($Tag) { $Tag } else { "unknown (local build)" }))
    if ($Tag) {
        if ($Installed -and (Normalize-Ver $Installed) -eq (Normalize-Ver $Tag)) {
            Write-Host "status    : up to date"
        } else {
            Write-Host "status    : update available"
        }
    }
    if ($PSCommandPath) { exit 0 }
    return
}

$NeedInstall = $true
if (-not $FromFile -and -not $Force -and $Installed -and $Tag -and
    (Normalize-Ver $Installed) -eq (Normalize-Ver $Tag)) {
    $NeedInstall = $false
    Write-Ok ("already at " + $Tag + ", nothing to download")
}

if ($DryRun) {
    if ($NeedInstall) {
        Write-Info ("[dry-run] would install " + $(if ($Tag) { $Tag } else { "local build" }) + " to " + $ExePath)
    } else {
        Write-Info ("[dry-run] " + $ExePath + " is already at " + $Tag)
    }
} elseif ($NeedInstall) {
    New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("vize-bridge-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        if ($FromFile) {
            if (-not (Test-Path $FromFile)) { Fail ("not found: " + $FromFile) }
            Write-Info ("using local file: " + $FromFile)
            Copy-Item $FromFile $ExePath -Force
        } else {
            # Assets carry the version since v0.2.1; older releases used "<bin>-<target>.zip".
            $names = @()
            if ($Tag) { $names += ($BinName + "-" + $Tag + "-" + $Target + ".zip") }
            $names += ($BinName + "-" + $Target + ".zip")
            $Asset = $null
            foreach ($n in $names) {
                if ($release.assets | Where-Object { $_.name -eq $n }) { $Asset = $n; break }
            }
            if (-not $Asset) { Fail ("release " + $Tag + " has neither " + ($names -join " nor ")) }

            Write-Info ("downloading " + $Asset + " (" + $Tag + ")")
            $zip = Join-Path $tmp $Asset
            Save-Asset $release $Asset $zip
            Expand-Archive -Path $zip -DestinationPath $tmp -Force
            $found = Get-ChildItem -Path $tmp -Filter ($BinName + ".exe") -Recurse -File | Select-Object -First 1
            if (-not $found) { Fail ("archive does not contain " + $BinName + ".exe") }
            Copy-Item $found.FullName $ExePath -Force
        }
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    $stamp = if ($Tag) { $Tag } else { "local" }
    [System.IO.File]::WriteAllText($VersionFile, $stamp + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ("installed " + $ExePath + " (" + $stamp + ")")
}

# ---------------- 3. locate vize ----------------
function Find-Vize {
    if ($VizePath) {
        if (-not (Test-Path $VizePath)) { Fail ("-VizePath points at a missing file: " + $VizePath) }
        return [string](Resolve-Path $VizePath).Path
    }
    # Only native exes count: npm's vize.cmd shim cannot be spawned as a language server by Zed.
    $cmd = Get-Command "vize.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { return [string]$cmd.Source }

    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\vize\vize.exe"),
        (Join-Path $env:LOCALAPPDATA "vize\vize.exe"),
        (Join-Path $HOME ".vize\bin\vize.exe"),
        "C:\Program Files\vize\vize.exe",
        "D:\SDK\vize\vize.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return [string](Resolve-Path $c).Path }
    }

    $shim = Get-Command "vize" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($shim -and $shim.Source) {
        Fail ("found " + $shim.Source + ", but that is npm's .cmd shim and Zed cannot use it to " +
              "start a language server; point -VizePath at a native vize.exe instead.")
    }
    Fail "no vize binary found. Install the Vize CLI (https://vizejs.dev) or pass -VizePath."
}

$VizeExe = ""
if (-not $NoConfig) {
    $VizeExe = [string](Find-Vize)
    if (-not $VizeExe) { Fail "could not locate vize" }
    Write-Ok ("vize: " + $VizeExe)

    # Keep the bridge pointed at the same vize Zed is configured to use; it reads this file when
    # neither --exe nor $env:VIZE_PATH is set (so it works without vize being on PATH).
    $VizePathFile = Join-Path $Prefix "vize.path"
    if ($DryRun) {
        Write-Info ("[dry-run] would write " + $VizePathFile + " -> " + $VizeExe)
    } else {
        New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
        [System.IO.File]::WriteAllText($VizePathFile, $VizeExe + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        Write-Info ("wrote " + $VizePathFile)
    }
}

# ---------------- 4. patch Zed's settings ----------------
function To-ZedPath([string]$p) { return ([string]$p).Replace('\', '/') }

function Test-Jsonc([string]$text) {
    $s = [regex]::Replace($text, '(?m)^\s*//.*$', '')
    $s = [regex]::Replace($s, ',(\s*[}\]])', '$1')
    try { $null = $s | ConvertFrom-Json; return $true } catch { return $false }
}

# Attach lines (each carrying its own relative indent) under the top-level "key": { ... };
# when the key does not exist, create it just before the root object's closing brace.
function Add-TopLevelBlock([string]$text, [string]$key, [string[]]$lines) {
    $m = [regex]::Match($text, '(?m)^(\s*)"' + $key + '"\s*:\s*\{\s*$')
    if ($m.Success) {
        $base = $m.Groups[1].Value + "  "
        $body = ($lines | ForEach-Object { $base + [string]$_ }) -join "`r`n"
        return [string]($text.Insert($m.Index + $m.Length, "`r`n" + $body))
    }

    $tail = [regex]::Match($text, '(?s)\}(\s*)$')
    if (-not $tail.Success) { return "" }

    $before = $text.Substring(0, $tail.Index).TrimEnd()
    if ($before.Length -gt 0 -and -not $before.EndsWith(",") -and -not $before.EndsWith("{")) {
        $before = $before + ","
    }
    $inner = @('  "' + $key + '": {')
    $inner += ($lines | ForEach-Object { "    " + [string]$_ })
    $inner += '  }'
    return [string]($before + "`r`n" + ($inner -join "`r`n") + "`r`n" + $tail.Value)
}

if (-not $NoConfig) {
    $settingsPath = if ($Settings) { $Settings } else { Join-Path $env:APPDATA "Zed\settings.json" }
    $settingsExists = Test-Path $settingsPath
    if (-not $settingsExists) {
        if ($DryRun) {
            Write-Info ("[dry-run] " + $settingsPath + " does not exist yet; it would be created")
        } else {
            Write-Warn2 ($settingsPath + " not found; creating it")
            New-Item -ItemType Directory -Force -Path (Split-Path $settingsPath) | Out-Null
            [System.IO.File]::WriteAllText($settingsPath, "{`r`n}`r`n", (New-Object System.Text.UTF8Encoding($false)))
            $settingsExists = $true
        }
    }

    $original = if ($settingsExists) { [string](Get-Content -Path $settingsPath -Raw -Encoding utf8) } else { "{`r`n}`r`n" }
    if (-not $original -or -not $original.Trim()) { $original = "{`r`n}`r`n" }
    $text = $original

    $bridge = To-ZedPath $ExePath
    $vize   = To-ZedPath $VizeExe

    # 4a. refresh paths in place (so moving the install dir is fixed by re-running)
    $text = [regex]::Replace($text, '("command"\s*:\s*")[^"]*vize-fmt-bridge[^"]*(")', ('${1}' + $bridge + '${2}'))
    $text = [regex]::Replace($text, '("vue-language-server"[\s\S]{0,600}?"path"\s*:\s*")[^"]*(")', ('${1}' + $vize + '${2}'))

    # 4b. lsp.vue-language-server
    if ($text -notmatch '"vue-language-server"') {
        $lines = @(
            '"vue-language-server": {',
            '  // Vize LSP replaces @vue/language-server',
            ('  "binary": {{ "path": "{0}", "arguments": ["lsp"] }},' -f $vize),
            '  "initialization_options": { "editor": true, "ecosystem": true, "lint": true, "typecheck": true },',
            '},'
        )
        $new = Add-TopLevelBlock $text "lsp" $lines
        if ($new) { $text = $new } else { Write-Warn2 'unexpected settings.json structure; skipped the LSP block' }
    }

    # 4c. languages.*
    $langLines = New-Object System.Collections.Generic.List[string]

    if ($text -notmatch '"Vue\.js"\s*:') {
        $langLines.Add('"Vue.js": {')
        if ($ReplaceEslint) {
            $langLines.Add('  "language_servers": ["vue-language-server", "!eslint", "..."],')
        }
        $langLines.Add('  "formatter": "language_server",')
        $langLines.Add('},')
    }

    foreach ($lang in @("TypeScript", "TSX", "JavaScript")) {
        if ($text -match ('"' + $lang + '"\s*:\s*\{')) { continue }
        $langLines.Add('"' + $lang + '": {')
        $langLines.Add('  "formatter": {')
        $langLines.Add('    "external": {')
        $langLines.Add(('      "command": "{0}",' -f $bridge))
        $langLines.Add('      "arguments": ["--path", "{buffer_path}"],')
        $langLines.Add('    }')
        $langLines.Add('  }')
        $langLines.Add('},')
    }

    if ($langLines.Count -gt 0) {
        $new = Add-TopLevelBlock $text "languages" $langLines.ToArray()
        if ($new) { $text = $new } else { Write-Warn2 'unexpected settings.json structure; skipped the language block' }
    }

    if ($text -ne $original) {
        if (-not (Test-Jsonc $text)) {
            Write-Host "----- generated content (validation failed) -----" -ForegroundColor DarkGray
            Write-Host $text
            Write-Host "----- end -----" -ForegroundColor DarkGray
            Fail "generated settings are not valid JSON(C); nothing was written"
        }
        $backup = $settingsPath + ".bak-vize-" + (Get-Date -Format "yyyyMMdd-HHmmss")
        if ($DryRun) {
            Write-Info ("[dry-run] would write " + $settingsPath + " (backup would go to " + $backup + ")")
            Write-Host "----- preview start -----"
            Write-Host $text
            Write-Host "----- preview end -----"
        } else {
            Copy-Item $settingsPath $backup -Force
            [System.IO.File]::WriteAllText($settingsPath, $text, (New-Object System.Text.UTF8Encoding($false)))
            Write-Ok ("updated " + $settingsPath)
            Write-Info ("backup: " + $backup)
        }
    } else {
        Write-Info "Zed settings are already up to date"
    }
}

# ---------------- 5. wrap up ----------------
Write-Host ""
Write-Ok "done"
Write-Host ("  binary    : " + $ExePath)
Write-Host ("  version   : " + $(if (Get-InstalledTag) { Get-InstalledTag } else { "unknown" }))
if (-not $NoConfig) {
    Write-Host ("  zed conf  : " + $settingsPath)
    Write-Host ("  vize      : " + $VizeExe)
}
Write-Host "  next      : restart Zed once so the language server and formatter settings take effect"
Write-Host "  uninstall : delete the binary and remove the lsp.vue-language-server / languages.* entries"
