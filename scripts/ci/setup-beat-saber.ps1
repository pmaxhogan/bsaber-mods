# setup-beat-saber.ps1 - fallback for the nicoco007/setup-beat-saber action.
#
# Usage: pwsh -File scripts/ci/setup-beat-saber.ps1 -ProjectPath <csproj> -Path <dir>
#
# Does what the action does, from the same BeatMods API (v3), but fails at once when a dependency
# is missing (the action only warns and leaves the build to fail on missing references):
#   1. downloads nicoco007/BeatSaberReferenceAssemblies at tag v<GameVersion> (stripped game DLLs),
#   2. downloads, for every <DependsOn> mod, the lowest BeatMods version that satisfies its range and
#      supports that game version (the action takes the lowest too, so both use the same DLLs),
#   3. writes BeatSaberDir / GameDirectory to $GITHUB_ENV (when set) so the build finds them.
# GameVersion and DependsOn are read straight from the csproj (they are literals in this repo).
# Runs locally too: point -Path at a scratch folder and build with -p:BeatSaberDir=<Path>\.
param(
  [Parameter(Mandatory)][string]$ProjectPath,
  [Parameter(Mandatory)][string]$Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$headers = @{ 'User-Agent' = 'MaxTweaks-ci-setup-beat-saber' }
$githubHeaders = $headers.Clone()
$githubHeaders['Accept'] = 'application/vnd.github+json'
$githubHeaders['X-GitHub-Api-Version'] = '2022-11-28'
if ($env:GITHUB_TOKEN) { $githubHeaders['Authorization'] = "Bearer $env:GITHUB_TOKEN" }

$csproj = Get-Content -LiteralPath $ProjectPath -Raw
if ($csproj -notmatch '<GameVersion>([^<]+)</GameVersion>') { throw "no <GameVersion> in $ProjectPath" }
$gameVersion = $Matches[1].Trim()
$deps = @{}
foreach ($m in [regex]::Matches($csproj, '<DependsOn\s+Include="([^"]+)"\s+Version="([^"]+)"')) {
  $deps[$m.Groups[1].Value] = $m.Groups[2].Value
}
if ($deps.Count -eq 0) { throw "no <DependsOn> items in $ProjectPath" }
Write-Host "game $gameVersion; dependencies: $(($deps.Keys | Sort-Object) -join ', ')"

New-Item -ItemType Directory -Force -Path $Path | Out-Null
$Path = (Resolve-Path -LiteralPath $Path).Path.TrimEnd('\')
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("setup-beat-saber-" + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# Downloads a zip and extracts it into $Path. $Strip removes that many leading path segments from
# every entry: GitHub zipballs wrap everything in "<owner>-<repo>-<sha>/", and the reference
# assemblies repo keeps its files under "Beat Saber/" on top of that (the action strips both).
function Expand-ZipInto {
  param([string]$Url, [hashtable]$Headers, [int]$Strip)
  $zip = Join-Path $work ([guid]::NewGuid().ToString('n') + '.zip')
  Invoke-WebRequest -Uri $Url -Headers $Headers -OutFile $zip
  $stage = Join-Path $work ([guid]::NewGuid().ToString('n'))
  Expand-Archive -LiteralPath $zip -DestinationPath $stage -Force
  $root = $stage
  for ($i = 0; $i -lt $Strip; $i++) {
    $top = @(Get-ChildItem -LiteralPath $root)
    if ($top.Count -ne 1 -or -not $top[0].PSIsContainer) { throw "unexpected zip layout from $Url" }
    $root = $top[0].FullName
  }
  Copy-Item -Path (Join-Path $root '*') -Destination $Path -Recurse -Force
}

Write-Host "downloading reference assemblies v$gameVersion"
Expand-ZipInto -Url "https://api.github.com/repos/nicoco007/BeatSaberReferenceAssemblies/zipball/refs/tags/v$gameVersion" -Headers $githubHeaders -Strip 2

Write-Host "fetching BeatMods mods for $gameVersion"
$api = 'https://beatmods.com/api/v3'
$mods = Invoke-RestMethod -Uri "$api/mods?gameName=beatsaber&status=verified&status=unverified&status=queue&status=testing" -Headers $headers
foreach ($name in ($deps.Keys | Sort-Object)) {
  $range = $deps[$name]
  # The ranges in this repo are caret ranges on a major >= 1: same major, not below the given version.
  if ($range -notmatch '^\^([1-9]\d*\.\d+\.\d+)$') { throw "$name range '$range' is not a ^x.y.z range" }
  $minimum = [version]$Matches[1]
  $project = $mods | ForEach-Object { $_.project } | Where-Object { $_.nameId -eq $name } | Select-Object -First 1
  if (-not $project) { throw "mod '$name' is not listed on BeatMods" }
  $entry = (Invoke-RestMethod -Uri "$api/mods/$($project.id)" -Headers $headers).versions |
    Where-Object { $_.semver -match '^\d+\.\d+\.\d+$' } |
    Where-Object { ([version]$_.semver).Major -eq $minimum.Major -and [version]$_.semver -ge $minimum } |
    Where-Object { @($_.supportedGameVersions | ForEach-Object { $_.version }) -contains $gameVersion } |
    Sort-Object { [version]$_.semver } | Select-Object -First 1
  if (-not $entry) { throw "mod '$name' has no build for Beat Saber $gameVersion satisfying '$range' on BeatMods" }
  Write-Host "downloading $name $($entry.semver)"
  Expand-ZipInto -Url $entry.downloadUrl -Headers $headers -Strip 0
  if ($name -eq 'BSIPA') {
    # IPA.exe moves these when it installs; the build references them from their installed places.
    foreach ($pair in @(@('IPA\Libs', 'Libs'), @('IPA\Data', 'Beat Saber_Data'))) {
      $dest = Join-Path $Path $pair[1]
      New-Item -ItemType Directory -Force -Path $dest | Out-Null
      Copy-Item -Path (Join-Path $Path ($pair[0] + '\*')) -Destination $dest -Recurse -Force
    }
  }
}

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
if ($env:GITHUB_ENV) {
  Add-Content -LiteralPath $env:GITHUB_ENV -Value "BeatSaberDir=$Path`nGameDirectory=$Path"
}
Write-Host "ready: $Path"
