<#
.SYNOPSIS
  Instaluje Codex CLI na Windows 11 i ustawia LLM Lab (PP) jako dostawcę modelu.

.DESCRIPTION
  Wymaga tylko tego, co jest w Windows 11: Windows PowerShell 5.1, curl.exe, tar.exe.
  Nie potrzebuje Node.js/npm ani uprawnień administratora.

  Kroki:
    0. Self-check: czy Codex, klucz i konfiguracja LLM Lab już są i działają.
    1. Pobranie oficjalnej paczki Codexa z GitHub Releases -> %LOCALAPPDATA%\Programs\codex
       i dopisanie jej do PATH użytkownika.
    2. Weryfikacja klucza LLM Lab (domyślnie "llmlab", bez pytania).
    3. %USERPROFILE%\.codex\config.toml z dostawcą "llmlab" i kluczem wpisanym w config
       (bez zmiennych środowiskowych) + katalog modeli llmlab-models.json
       (w /model widać tylko model LLM Lab), pełne uprawnienia (approval_policy = never,
       sandbox_mode = danger-full-access). Kopia zapasowa starego configu.
    4. GitHub CLI (gh, wersja portable) -> %LOCALAPPDATA%\Programs\gh. Codex używa go do pracy
       z GitHubem (issues, PR-y); logowanie: gh auth login (raz, w przeglądarce).
    5. Test `codex exec` przez LLM Lab i raport końcowy.

  Uruchomienie:
    powershell -ExecutionPolicy Bypass -File .\install-codex-llmlab.ps1

.PARAMETER ApiKey      Klucz API do LLM Lab (domyślnie "llmlab").
.PARAMETER Model       Model w LLM Lab (domyślnie "default" - alias LLM Lab na aktualny model).
.PARAMETER Version     Konkretna wersja Codexa, np. 0.172.0 (domyślnie najnowsza).
.PARAMETER Force       Instaluje/konfiguruje od nowa, nawet gdy self-check przechodzi.
.PARAMETER SkipSmokeTest  Pomija test `codex exec`.
.PARAMETER SkipGh      Nie instaluje GitHub CLI (gh).
#>
[CmdletBinding()]
param(
    [string]$ApiKey = "llmlab",
    [string]$Model = "default",
    [string]$BaseUrl = "https://llmlab.cs.put.poznan.pl/v1",
    [int]$ContextWindow = 262144,
    [string]$Version,
    [switch]$Force,
    [switch]$SkipSmokeTest,
    [switch]$SkipGh
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$InstallDir = Join-Path $env:LOCALAPPDATA "Programs\codex"
$CodexExe   = Join-Path $InstallDir "bin\codex.exe"
$PathDirs   = @((Join-Path $InstallDir "bin"), (Join-Path $InstallDir "codex-path"))
$CodexHome  = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE ".codex" }
$ConfigPath = Join-Path $CodexHome "config.toml"
$CatalogPath = Join-Path $CodexHome "llmlab-models.json"
# Katalog domyślnie obecny w PATH użytkownika w Windows 11 -> shim działa od razu, także w otwartych terminalach.
$ShimDir    = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"
$ShimPath   = Join-Path $ShimDir "codex.cmd"
$GhDir      = Join-Path $env:LOCALAPPDATA "Programs\gh"
$GhExe      = Join-Path $GhDir "bin\gh.exe"
$GhShimPath = Join-Path $ShimDir "gh.cmd"
$Report     = New-Object System.Collections.ArrayList

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "    [OK] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "    [!]  $m" -ForegroundColor Yellow }
function Fail($m) {
    Write-Host "    [X]  $m" -ForegroundColor Red
    Write-Host "`nINSTALACJA NIEUDANA." -ForegroundColor Red
    exit 1
}
function Add-Report($item, $status) { [void]$Report.Add([pscustomobject]@{ Element = $item; Status = $status }) }

# Uruchamia natywny program i zwraca stdout+stderr jako tekst (w PS 5.1 stderr + "Stop" przerwałby skrypt).
function Invoke-Native([string]$exe, [string[]]$arguments) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    try { $out = & $exe @arguments 2>&1 | Out-String; return @{ Code = $LASTEXITCODE; Out = $out } }
    finally { $ErrorActionPreference = $prev }
}

function Get-InstalledVersion {
    if (-not (Test-Path $CodexExe)) { return $null }
    $r = Invoke-Native $CodexExe @("--version")
    if ($r.Out -match "(\d+\.\d+\.\d+)") { return $Matches[1] }
    return $null
}

function Get-LatestRelease {
    if ($Version) { return @{ Tag = "rust-v$Version"; Version = $Version } }
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/openai/codex/releases/latest" `
               -Headers @{ "User-Agent" = "install-codex-llmlab" } -TimeoutSec 30
        if ($rel.tag_name -match "(\d+\.\d+\.\d+)") { return @{ Tag = $rel.tag_name; Version = $Matches[1] } }
    } catch { }
    return $null
}

function Test-LlmLab([string]$key) {
    try {
        $m = Invoke-RestMethod -Uri "$BaseUrl/models" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 30
        return @{ Ok = $true; Models = @($m.data | ForEach-Object { $_.id }) }
    } catch { return @{ Ok = $false; Error = $_.Exception.Message } }
}

function Write-ModelCatalog {
    # Bierze instrukcje systemowe z wbudowanego katalogu Codexa (pusty CODEX_HOME = niezależnie od
    # bieżącego configu) i tworzy katalog z jednym modelem: LLM Lab.
    $empty = Join-Path $env:TEMP "codex-empty-home-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    New-Item -ItemType Directory -Force -Path $empty | Out-Null
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
    $prevHome = $env:CODEX_HOME; $env:CODEX_HOME = $empty
    try { $json = (& $CodexExe debug models 2>$null) -join "`n" }
    finally {
        $env:CODEX_HOME = $prevHome; [Console]::OutputEncoding = $prevEnc; $ErrorActionPreference = $prevEap
        Remove-Item $empty -Recurse -Force -ErrorAction SilentlyContinue
    }
    $instr = $null
    try { $instr = (($json | ConvertFrom-Json).models | Where-Object { $_.base_instructions } | Select-Object -First 1).base_instructions } catch { }
    if (-not $instr) { return $false }
    $entry = [ordered]@{
        slug = $Model; display_name = "LLM Lab ($Model)"; description = "Model z LLM Lab PP"
        priority = 1; visibility = "list"; supported_in_api = $true; shell_type = "shell_command"
        support_verbosity = $false; supported_reasoning_levels = @(); experimental_supported_tools = @()
        truncation_policy = [ordered]@{ mode = "bytes"; limit = 10000 }; input_modalities = @("text")
        context_window = $ContextWindow; base_instructions = $instr
    }
    $out = @{ models = @($entry) } | ConvertTo-Json -Depth 10
    [IO.File]::WriteAllText($CatalogPath, $out, (New-Object Text.UTF8Encoding($false)))
    return $true
}

function ConvertTo-TomlString([string]$v) { '"' + ($v -replace '\\', '/' -replace '"', '\"') + '"' }

function Test-ConfigOk {
    if (-not (Test-Path $ConfigPath)) { return $false }
    $c = Get-Content $ConfigPath -Raw
    return ($c -match '(?m)^\s*model_provider\s*=\s*"llmlab"') -and
           ($c -match '\[model_providers\.llmlab\]') -and
           ($c -match [regex]::Escape($BaseUrl)) -and
           ($c -match "(?m)^\s*model\s*=\s*`"$([regex]::Escape($Model))`"") -and
           ($c -match "(?m)^\s*experimental_bearer_token\s*=\s*`"$([regex]::Escape($ApiKey))`"") -and
           ($c -match '(?m)^\s*model_catalog_json\s*=') -and (Test-Path $CatalogPath) -and
           ($c -match '(?m)^\s*daemon_auto_start\s*=\s*false') -and
           ($c -match '(?m)^\s*alternate_screen\s*=\s*"never"') -and
           ($c -match '(?m)^\s*approval_policy\s*=\s*"never"') -and
           ($c -match '(?m)^\s*sandbox_mode\s*=\s*"danger-full-access"')
}

function Test-InPath([string]$dir) {
    $all = ([Environment]::GetEnvironmentVariable("Path", "User") + ";" +
            [Environment]::GetEnvironmentVariable("Path", "Machine")) -split ";" |
           ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd("\") }
    return $all -contains $dir.TrimEnd("\")
}

function Get-ShimContent {
    # CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT=1: ogranicza "krzaczki" (sekwencje sterujące w polu >),
    # znany błąd Codexa na Windows (github.com/openai/codex/issues/28869).
    # %LOCALAPPDATA% zamiast rozwiniętej ścieżki - plik .cmd jest w ASCII, a nazwa użytkownika może mieć polskie znaki.
    "@echo off`r`nset `"CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT=1`"`r`nset `"PATH=%LOCALAPPDATA%\Programs\codex\codex-path;%PATH%`"`r`n`"%LOCALAPPDATA%\Programs\codex\bin\codex.exe`" %*`r`n"
}

function Test-UserPathOk {
    foreach ($d in $PathDirs) { if (-not (Test-InPath $d)) { return $false } }
    if (Test-InPath $ShimDir) {
        if (-not (Test-Path $ShimPath)) { return $false }
        if ((Get-Content $ShimPath -Raw) -ne (Get-ShimContent)) { return $false }
    }
    return $true
}

function Get-GhExe {
    # Własna instalacja albo gh już obecny w systemie (np. z winget/MSI).
    if (Test-Path $GhExe) { return $GhExe }
    $c = Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    return $null
}

function Get-GhShimContent {
    "@echo off`r`n`"%LOCALAPPDATA%\Programs\gh\bin\gh.exe`" %*`r`n"
}

function Test-GhLoggedIn([string]$exe) {
    if (-not $exe) { return $false }
    return (Invoke-Native $exe @("auth", "status", "--hostname", "github.com")).Code -eq 0
}

function Install-Gh {
    $rel = $null
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/cli/cli/releases/latest" `
               -Headers @{ "User-Agent" = "install-codex-llmlab" } -TimeoutSec 30
    } catch { return "Nie mogę pobrać informacji o wydaniu gh z GitHuba." }
    $ver = $rel.tag_name.TrimStart("v")
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "amd64" }
    $asset = "gh_${ver}_windows_$arch.zip"
    $url = "https://github.com/cli/cli/releases/download/$($rel.tag_name)/$asset"
    $tmp = Join-Path $env:TEMP "gh-install-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $zip = Join-Path $tmp $asset
    Write-Host "    Pobieram $asset (ok. 15 MB)..."
    & curl.exe -L --fail --retry 3 --progress-bar -o $zip $url
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $zip)) { return "Pobieranie nie powiodło się: $url" }
    $extract = Join-Path $tmp "pkg"
    Expand-Archive -Path $zip -DestinationPath $extract -Force
    if (-not (Test-Path (Join-Path $extract "bin\gh.exe"))) { return "W paczce brak bin\gh.exe." }
    if (Test-Path $GhDir) { Remove-Item $GhDir -Recurse -Force }
    Move-Item $extract $GhDir
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    return $null
}

function Invoke-SmokeTest {
    $dir = Join-Path $env:TEMP "codex-llmlab-test"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Push-Location $dir
    try {
        # Odpowiedź (42) nie występuje w prompcie, a codex exec wypisuje też sam prompt.
        $r = Invoke-Native $CodexExe @("exec", "--skip-git-repo-check", "Ile to 17 plus 25? Odpowiedz tylko liczba.")
    } finally { Pop-Location }
    return @{ Ok = ($r.Out -match "\b42\b"); Out = $r.Out }
}

function Show-Summary([string]$title) {
    Write-Host "`n==================================================================" -ForegroundColor Green
    Write-Host "  $title" -ForegroundColor Green
    Write-Host "==================================================================" -ForegroundColor Green
    $Report | Format-Table -AutoSize | Out-String | Write-Host
    Write-Host "  Uruchomienie Codexa:" -ForegroundColor White
    Write-Host "    1. Otwórz terminal (PowerShell lub Windows Terminal; najlepiej Windows Terminal)."
    Write-Host "    2. Przejdź do katalogu projektu, np.:  cd C:\projekty\moj-projekt"
    Write-Host "    3. Wpisz:" -NoNewline; Write-Host "  codex" -ForegroundColor Yellow
    Write-Host "`n  Jeśli 'codex' nie jest rozpoznawany, użyj pełnej ścieżki:"
    Write-Host "    & `"$CodexExe`"" -ForegroundColor Yellow
    Write-Host "  Szybki test bez interfejsu:  codex exec --skip-git-repo-check `"Powiedz czesc`""
    Write-Host "  Konfiguracja: $ConfigPath"
    $gh = Get-GhExe
    if ($gh -and -not (Test-GhLoggedIn $gh)) {
        Write-Host "`n  GitHub (raz, w nowym oknie terminala):" -ForegroundColor White
        Write-Host "    gh auth login --web --git-protocol https" -ForegroundColor Yellow
        Write-Host "    gh auth setup-git" -ForegroundColor Yellow
        Write-Host "  Potem Codex sam użyje gh do issues/PR-ów, a git push zadziała bez hasła."
    }
}

# ===================================================================== 0. SELF-CHECK
Step "Self-check: co już jest zainstalowane"
$os = Get-CimInstance Win32_OperatingSystem
Write-Host "    $($os.Caption) (build $($os.BuildNumber)), PowerShell $($PSVersionTable.PSVersion)"
if ([int]$os.BuildNumber -lt 22000) { Warn "To nie wygląda na Windows 11 - kontynuuję bez gwarancji." }
foreach ($t in @("curl.exe", "tar.exe")) {
    if (-not (Get-Command $t -ErrorAction SilentlyContinue)) { Fail "Brak $t w systemie (powinien być w Windows 10 1803+ / 11)." }
}

$installed = Get-InstalledVersion
$latest    = Get-LatestRelease

$chkCodex  = [bool]$installed
$chkLatest = $chkCodex -and ((-not $latest) -or $(if ($Version) { $installed -eq $Version } else { [version]$installed -ge [version]$latest.Version }))
$chkPath   = Test-UserPathOk
$chkConfig = Test-ConfigOk
$chkGh     = $SkipGh -or [bool](Get-GhExe)
$chkKey    = (Test-LlmLab $ApiKey).Ok

$fmt = { param($b) if ($b) { "OK" } else { "brak / do poprawy" } }
Write-Host ("    Codex zainstalowany      : " + $(if ($chkCodex) { "OK ($installed)" } else { "brak" }))
Write-Host ("    Docelowa wersja          : " + $(if ($latest) { $latest.Version } else { "nie udało się sprawdzić" }))
Write-Host ("    Codex w PATH użytkownika : " + (& $fmt $chkPath))
Write-Host ("    Klucz LLM Lab działa     : " + (& $fmt $chkKey))
Write-Host ("    config.toml -> llmlab    : " + (& $fmt $chkConfig))
Write-Host ("    GitHub CLI (gh)          : " + $(if ($SkipGh) { "pominięty" } else { & $fmt $chkGh }))

if (-not $Force -and $chkCodex -and $chkLatest -and $chkPath -and $chkKey -and $chkConfig -and $chkGh) {
    $smoke = if ($SkipSmokeTest) { @{ Ok = $true } } else { Write-Host "    Test codex exec..."; Invoke-SmokeTest }
    if ($smoke.Ok) {
        Add-Report "Codex CLI"            "OK ($installed, już zainstalowany)"
        Add-Report "Klucz LLM Lab"        "OK"
        Add-Report "config.toml"          "OK (model $Model)"
        Add-Report "Test przez LLM Lab"   $(if ($SkipSmokeTest) { "pominięty" } else { "OK" })
        if (-not $SkipGh) { Add-Report "GitHub CLI (gh)" $(if (Test-GhLoggedIn (Get-GhExe)) { "OK (zalogowany)" } else { "OK (niezalogowany)" }) }
        Show-Summary "WSZYSTKO JUŻ BYŁO ZAINSTALOWANE I DZIAŁA - nic nie zmieniono"
        Write-Host "`n  (Aby wymusić ponowną instalację: dodaj parametr -Force)"
        exit 0
    }
    Warn "Wszystko wygląda na zainstalowane, ale test codex exec nie przeszedł - naprawiam konfigurację."
    $chkConfig = $false
}

# ===================================================================== 1. CODEX CLI
Step "Codex CLI"
if ($chkCodex -and $chkLatest -and -not $Force) {
    Ok "Codex $installed jest aktualny - pomijam pobieranie."
    Add-Report "Codex CLI" "OK ($installed, bez zmian)"
} else {
    if (-not $latest) { Fail "Nie mogę pobrać informacji o wydaniu z GitHuba (sieć/proxy?)." }
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "aarch64" } else { "x86_64" }
    $asset = "codex-package-$arch-pc-windows-msvc.tar.gz"
    $url = "https://github.com/openai/codex/releases/download/$($latest.Tag)/$asset"
    $tmp = Join-Path $env:TEMP "codex-install-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $archive = Join-Path $tmp $asset

    Write-Host "    Pobieram $asset ($($latest.Version), ok. 200 MB)..."
    & curl.exe -L --fail --retry 3 --progress-bar -o $archive $url
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $archive)) { Fail "Pobieranie nie powiodło się: $url" }

    Write-Host "    Rozpakowuję..."
    $extract = Join-Path $tmp "pkg"
    New-Item -ItemType Directory -Force -Path $extract | Out-Null
    & tar.exe -xzf $archive -C $extract
    if ($LASTEXITCODE -ne 0) { Fail "Rozpakowanie archiwum nie powiodło się." }
    if (-not (Test-Path (Join-Path $extract "bin\codex.exe"))) { Fail "W paczce brak bin\codex.exe - zmienił się format wydania?" }

    # Zatrzymaj działające instancje, żeby dało się nadpisać pliki.
    Get-Process -Name "codex*" -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith($InstallDir) } | Stop-Process -Force -ErrorAction SilentlyContinue
    if (Test-Path $InstallDir) { Remove-Item $InstallDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path (Split-Path $InstallDir) | Out-Null
    Move-Item $extract $InstallDir
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

    $installed = Get-InstalledVersion
    if (-not $installed) { Fail "codex.exe nie uruchamia się po instalacji ($CodexExe)." }
    Ok "Zainstalowano Codex $installed w $InstallDir"
    Add-Report "Codex CLI" "OK ($installed, zainstalowany teraz)"
}

# PATH użytkownika (+ bieżąca sesja)
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$parts = @(); if ($userPath) { $parts = $userPath -split ";" | Where-Object { $_ } }
$changed = $false
foreach ($d in $PathDirs) { if ($parts -notcontains $d) { $parts += $d; $changed = $true } }
if ($changed) { [Environment]::SetEnvironmentVariable("Path", ($parts -join ";"), "User"); Ok "Dopisano Codexa do PATH użytkownika" }
foreach ($d in $PathDirs) { if (($env:Path -split ";") -notcontains $d) { $env:Path = "$env:Path;$d" } }

# Shim codex.cmd w katalogu, który już jest w PATH (nie trzeba otwierać nowego terminala).
if (Test-InPath $ShimDir) {
    New-Item -ItemType Directory -Force -Path $ShimDir | Out-Null
    [IO.File]::WriteAllText($ShimPath, (Get-ShimContent), (New-Object Text.ASCIIEncoding))
    Ok "Utworzono $ShimPath - polecenie 'codex' działa od razu"
} else {
    Warn "$ShimDir nie jest w PATH - 'codex' zadziała dopiero w nowym oknie terminala."
}

$other = Get-Command codex -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -and -not $_.Source.StartsWith($InstallDir) -and $_.Source -ne $ShimPath }
if ($other) { Warn "W PATH jest też inny 'codex': $($other[0].Source) (np. z npm). Może przesłaniać tę instalację." }

# ===================================================================== 2. KLUCZ API
Step "Klucz API do LLM Lab"
$key = $ApiKey   # domyślnie "llmlab" - bez pytania użytkownika
$t = Test-LlmLab $key
if (-not $t.Ok) { Fail "LLM Lab odrzuca klucz lub jest nieosiągalny: $($t.Error). Klucz `"llmlab`" działa tylko z sieci laboratorium; poza nią podaj własny: -ApiKey sk-... Z eduroam LLM Lab jest niedostępny." }
Ok "Połączenie z LLM Lab działa. Modele: $($t.Models -join ', ')"
if ($t.Models -notcontains $Model) { Fail "Model '$Model' niedostępny. Uruchom ponownie z -Model <jeden z powyższych>." }
Add-Report "Klucz LLM Lab" "OK (wpisany w config.toml)"

# ===================================================================== 3. CONFIG.TOML
Step "Konfiguracja Codexa"
if ($chkConfig -and -not $Force) {
    Ok "config.toml już wskazuje na LLM Lab - bez zmian."
    Add-Report "config.toml" "OK (bez zmian)"
} else {
    New-Item -ItemType Directory -Force -Path $CodexHome | Out-Null
    if (Test-Path $ConfigPath) {
        $backup = "$ConfigPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $ConfigPath $backup
        Warn "Poprzedni config.toml zapisano jako $backup"
    }
    $catalogLine = ""
    if (Write-ModelCatalog) {
        $catalogLine = "model_catalog_json = $(ConvertTo-TomlString $CatalogPath)"
        Ok "Zapisano katalog modeli $CatalogPath"
    } else {
        Warn "Nie udało się zbudować katalogu modeli - Codex użyje domyślnych metadanych (lista /model pokaże modele OpenAI)."
    }
    $config = @"
# Wygenerowane przez install-codex-llmlab.ps1 ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))
model = "$Model"
model_provider = "llmlab"
model_context_window = $ContextWindow
$catalogLine

# Pełne uprawnienia (maszyny laboratoryjne): bez pytań o zgodę i bez sandboxa.
approval_policy = "never"
sandbox_mode = "danger-full-access"

[model_providers.llmlab]
name = "LLM Lab (Politechnika Poznanska)"
base_url = "$BaseUrl"
experimental_bearer_token = $(ConvertTo-TomlString $key)
wire_api = "responses"
supports_websockets = false

[features]
# Bez osobnego procesu app-server w tle (na Windows TUI gubi z nim połączenie: "Reconnecting to server").
daemon_auto_start = false

[tui]
# Tryb "scrollback" zamiast pełnoekranowego. Terminal JetBrains (JediTerm) błędnie obsługuje
# raportowanie myszy w trybie pełnoekranowym -> "krzaczki" w polu > (github.com/openai/codex/issues/52003).
# Przy okazji: natywne przewijanie i kopiowanie w każdym terminalu.
alternate_screen = "never"

[notice]
hide_full_access_warning = true
"@
    # UTF-8 bez BOM (parser TOML Codexa nie akceptuje BOM-u).
    [IO.File]::WriteAllText($ConfigPath, $config, (New-Object Text.UTF8Encoding($false)))
    Ok "Zapisano $ConfigPath"
    Add-Report "config.toml" "OK (model $Model przez LLM Lab)"
}

# ===================================================================== 4. GITHUB CLI
if (-not $SkipGh) {
    Step "GitHub CLI (gh)"
    $gh = Get-GhExe
    if ($gh -and -not $Force) {
        Ok "gh już jest: $gh"
    } else {
        $err = Install-Gh
        if ($err) { Warn "$err Codex działa bez gh; GitHub tylko przez git." }
        else { Ok "Zainstalowano $GhExe"; $gh = $GhExe }
    }
    if ($gh -and $gh -eq $GhExe) {
        $ghBin = Split-Path $GhExe
        $up = [Environment]::GetEnvironmentVariable("Path", "User")
        if (($up -split ";") -notcontains $ghBin) { [Environment]::SetEnvironmentVariable("Path", (($up.TrimEnd(";")) + ";" + $ghBin), "User") }
        if (($env:Path -split ";") -notcontains $ghBin) { $env:Path = "$env:Path;$ghBin" }
        if (Test-InPath $ShimDir) { [IO.File]::WriteAllText($GhShimPath, (Get-GhShimContent), (New-Object Text.ASCIIEncoding)) }
    }
    if ($gh) {
        $logged = Test-GhLoggedIn $gh
        Add-Report "GitHub CLI (gh)" $(if ($logged) { "OK (zalogowany)" } else { "OK (zaloguj: gh auth login)" })
    } else { Add-Report "GitHub CLI (gh)" "brak" }
}

# ===================================================================== 5. TEST + RAPORT
if ($SkipSmokeTest) {
    Add-Report "Test przez LLM Lab" "pominięty"
} else {
    Step "Test: codex exec przez LLM Lab (do ok. minuty)"
    $smoke = Invoke-SmokeTest
    if (-not $smoke.Ok) {
        Write-Host $smoke.Out
        Add-Report "Test przez LLM Lab" "BŁĄD"
        $Report | Format-Table -AutoSize | Out-String | Write-Host
        Fail "Codex nie zwrócił oczekiwanej odpowiedzi (wyjście powyżej)."
    }
    Ok "Codex odpowiada przez LLM Lab."
    Add-Report "Test przez LLM Lab" "OK"
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Warn "Brak Gita. Codex działa bez niego, ale na zajęciach będzie potrzebny: https://git-scm.com/download/win"
    Add-Report "Git (zalecany)" "brak"
}

# mvnw.cmd (testy uruchamiane przez agenta) potrzebuje Javy w PATH albo JAVA_HOME.
$javaOk = [bool](Get-Command java -ErrorAction SilentlyContinue)
if (-not $javaOk -and $env:JAVA_HOME) { $javaOk = Test-Path (Join-Path $env:JAVA_HOME "bin\java.exe") }
if (-not $javaOk) {
    Warn "Brak Javy w PATH i JAVA_HOME. Testy w IntelliJ zadziałają, ale .\mvnw.cmd w terminalu (i agent) nie."
    Warn "Ustaw JAVA_HOME na katalog JDK 17/21 (np. z File -> Project Structure -> SDKs) i uruchom ponownie IntelliJ."
    Add-Report "Java (dla mvnw.cmd)" "brak"
}

Show-Summary "INSTALACJA ZAKOŃCZONA POWODZENIEM"
exit 0
