param([string]$WorkRoot = (Join-Path $PSScriptRoot '.build'), [switch]$KeepWork, [switch]$PrepareOnly)
$ErrorActionPreference = 'Stop'
$env:VSLANG = '1033'
$env:DOTNET_CLI_UI_LANGUAGE = 'en-US'
$env:VCPKG_DISABLE_METRICS = '1'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'build.json') -Raw | ConvertFrom-Json
$WorkRoot = [IO.Path]::GetFullPath($WorkRoot)
$sourceRoot = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
$workPath = $WorkRoot.TrimEnd('\')
if ($workPath -eq [IO.Path]::GetPathRoot($WorkRoot).TrimEnd('\') -or $workPath -eq $sourceRoot -or $sourceRoot.StartsWith($workPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The build workspace must not contain the source directory or a drive root.'
}
$output = Join-Path $sourceRoot 'output'
$cacheRoot = [IO.Path]::GetFullPath((Join-Path $sourceRoot 'cache'))
$buildData = Join-Path $cacheRoot 'BuildData'
foreach ($retainedPath in @($output, $buildData)) {
    if ($retainedPath -eq $workPath -or $retainedPath.StartsWith($workPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The build workspace must not contain the output or retained build data directory.'
    }
}
$workspaceMarker = Join-Path $WorkRoot '.redsand-workspace'
if ((Test-Path -LiteralPath $WorkRoot) -and !(Test-Path -LiteralPath $workspaceMarker) -and (Get-ChildItem -LiteralPath $WorkRoot -Force | Select-Object -First 1)) {
    throw 'Use a new empty build workspace. Existing unmanaged directories are never cleaned.'
}
[IO.Directory]::CreateDirectory($WorkRoot) | Out-Null
if ((Get-Item -LiteralPath $WorkRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'A linked build workspace is not supported.' }
if (Test-Path -LiteralPath $workspaceMarker) {
    if ([IO.File]::ReadAllText($workspaceMarker) -ne $sourceRoot) { throw 'The build workspace belongs to a different source directory.' }
} else {
    [IO.File]::WriteAllText($workspaceMarker, $sourceRoot, $utf8)
}
[IO.Directory]::CreateDirectory($output) | Out-Null
[IO.Directory]::CreateDirectory($buildData) | Out-Null
$cacheMarker = Join-Path $cacheRoot '.redsand-cache'
if ((Test-Path -LiteralPath $cacheMarker) -and [IO.File]::ReadAllText($cacheMarker).Trim() -ne $sourceRoot) {
    throw 'The cache belongs to a different source directory.'
}
[IO.File]::WriteAllText($cacheMarker, $sourceRoot, $utf8)

function Run([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program failed with exit code $LASTEXITCODE" }
}

function Text([string]$Path) { return [IO.File]::ReadAllText($Path).Replace("`r`n", "`n") }
function Save([string]$Path, [string]$Content) { [IO.File]::WriteAllText($Path, $Content, $utf8) }
function Replace-One([string]$Content, [string]$Before, [string]$After) {
    if ([regex]::Matches($Content, [regex]::Escape($Before)).Count -ne 1) {
        throw 'Upstream source changed. Update the source fragments before building.'
    }
    return $Content.Replace($Before, $After)
}

function Find-PowerShell7 {
    $candidates = @(
        (Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
        (Join-Path $env:ProgramFiles 'PowerShell/7/pwsh.exe')
        (Join-Path $env:LOCALAPPDATA 'Programs/PowerShell/7/pwsh.exe')
    )
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (!$candidate -or !(Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        try {
            $version = & $candidate -NoLogo -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()' 2>$null
            if ($LASTEXITCODE -eq 0 -and ([version]($version | Select-Object -Last 1)).Major -ge 7) {
                Write-Host "Using local PowerShell $version`: $candidate"
                return $candidate
            }
        } catch { continue }
    }
}

function Invoke-VisibleTool([string]$Program, [string[]]$Arguments, [int]$TimeoutSeconds = 300) {
    $stdout = Join-Path $WorkRoot 'powershell-fetch.stdout.log'
    $stderr = Join-Path $WorkRoot 'powershell-fetch.stderr.log'
    $process = Start-Process -FilePath $Program -ArgumentList $Arguments -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $process.Handle | Out-Null
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $positions = @{}
    try {
        do {
            $finished = $process.WaitForExit(1000)
            foreach ($log in @($stdout, $stderr)) {
                $content = [string](Get-Content -LiteralPath $log -Raw)
                $position = [int]$positions[$log]
                if ($content.Length -gt $position) { Write-Host -NoNewline $content.Substring($position) }
                $positions[$log] = $content.Length
            }
            if (!$finished) {
                Write-Progress -Activity 'Preparing PowerShell 7' -Status ("Waiting for vcpkg: {0}s / {1}s" -f [int]$timer.Elapsed.TotalSeconds, $TimeoutSeconds)
                if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                    throw "PowerShell preparation timed out after $TimeoutSeconds seconds. Check your network/proxy or install PowerShell 7 and retry. Logs: $stdout and $stderr"
                }
            }
        } until ($finished)
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "PowerShell preparation failed with exit code $($process.ExitCode). Logs: $stdout and $stderr" }
        return [string](Get-Content -LiteralPath $stdout -Raw)
    } finally {
        if (!$process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
        Write-Progress -Activity 'Preparing PowerShell 7' -Completed
    }
}

function Sync-Repository([string]$Name, [string]$Url, [string]$Ref) {
    $repo = Join-Path $WorkRoot $Name
    $marker = Join-Path $repo '.redsand-managed'
    if (!(Test-Path -LiteralPath (Join-Path $repo '.git'))) {
        Run 'git' @('clone', '--depth', '1', $Url, $repo)
        Save $marker 'Redsand generated build workspace'
    }
    if (!(Test-Path -LiteralPath $marker)) { throw "Existing repository is not managed by this builder: $repo" }
    Run 'git' @('-C', $repo, 'fetch', '--depth', '1', $Url, $Ref)
    Run 'git' @('-C', $repo, 'checkout', '--detach', '--force', 'FETCH_HEAD')
    return $repo
}

try {
    Get-Command git -ErrorAction Stop | Out-Null
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    if (!(Test-Path -LiteralPath $vswhere)) { throw 'Install Visual Studio 2022 C++ build tools and a Windows SDK.' }
    $vs = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$vs) { throw 'Visual Studio 2022 C++ build tools were not found.' }
    $env:VCPKG_VISUAL_STUDIO_PATH = $vs.Trim()
    $ninja = Join-Path $vs 'Common7/IDE/CommonExtensions/Microsoft/CMake/Ninja'
    $cmakeBin = Join-Path $vs 'Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin'
    $env:PATH = "$ninja;$cmakeBin;$env:PATH"
    foreach ($candidate in @((Join-Path $env:ProgramFiles '7-Zip'), (Join-Path ([IO.Path]::GetPathRoot($vs)) '7-Zip'))) {
        if (Test-Path -LiteralPath (Join-Path $candidate '7z.exe')) { $env:PATH = "$candidate;$env:PATH" }
    }
    Get-Command cmake,ninja,7z -ErrorAction Stop | Out-Null
    $env:VCPKG_FORCE_SYSTEM_BINARIES = '1'
    $env:VCPKG_DOWNLOADS = Join-Path $WorkRoot 'vcpkg/downloads'
    $env:VCPKG_DEFAULT_BINARY_CACHE = Join-Path $WorkRoot 'vcpkg/cache'
    Write-Host 'Fetching Precision and build dependencies.'
    $precision = Sync-Repository 'Precision' $config.precisionRepository $config.precisionRef | Select-Object -Last 1
    $commonlib = Sync-Repository 'CommonLibSSE-NG' $config.commonLibRepository $config.commonLibRef | Select-Object -Last 1
    $vcpkg = Sync-Repository 'vcpkg' $config.vcpkgRepository 'HEAD' | Select-Object -Last 1
    [IO.Directory]::CreateDirectory($env:VCPKG_DEFAULT_BINARY_CACHE) | Out-Null
    Run 'git' @('-C', $precision, 'submodule', 'update', '--init', '--depth', '1')
    $manifest = Get-Content -LiteralPath (Join-Path $precision 'vcpkg.json') -Raw | ConvertFrom-Json
    Run 'git' @('-C', $vcpkg, 'fetch', '--depth', '1', $config.vcpkgRepository, $manifest.'builtin-baseline')
    if (!(Test-Path -LiteralPath (Join-Path $vcpkg 'vcpkg.exe'))) {
        Run (Join-Path $vcpkg 'bootstrap-vcpkg.bat') @('-disableMetrics')
    }
    Write-Host 'Preparing PowerShell 7 for vcpkg.'
    $powerShellExe = Find-PowerShell7
    if (!$powerShellExe) {
        Write-Host 'No local PowerShell 7 found. Downloading through vcpkg (five-minute timeout).'
        $env:VCPKG_FORCE_SYSTEM_BINARIES = $null
        try {
            $powerShellResult = Invoke-VisibleTool (Join-Path $vcpkg 'vcpkg.exe') @('fetch', 'powershell-core')
            $powerShellExe = ($powerShellResult.Trim() -split '\r?\n' | Select-Object -Last 1).Trim()
        } finally {
            $env:VCPKG_FORCE_SYSTEM_BINARIES = '1'
        }
    }
    if (!$powerShellExe -or !(Test-Path -LiteralPath $powerShellExe -PathType Leaf)) { throw 'The PowerShell 7 executable was not found.' }
    Run $powerShellExe @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', 'if ($PSVersionTable.PSVersion.Major -lt 7) { exit 1 }')
    $env:PATH = (Split-Path -Parent $powerShellExe) + ';' + $env:PATH
    $env:CommonLibSSEPath = $commonlib
    if ($PrepareOnly) {
        Write-Host 'Managed dependencies prepared. Native source and release package were not changed.'
        exit 0
    }
    $src = Join-Path $precision 'src'

    foreach ($retired in @('RedsandStaffCasting.h', 'RedsandStaffCasting.cpp', 'RedsandStaffCastPolicy.h', 'RedsandStaffProjectileSource.h')) {
        $retiredPath = [IO.Path]::GetFullPath((Join-Path $src $retired))
        if (!$retiredPath.StartsWith($precision.TrimEnd('\') + '\src\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Retired source escaped managed checkout.' }
        if (Test-Path -LiteralPath $retiredPath) {
            $retiredItem = Get-Item -LiteralPath $retiredPath -Force
            if ($retiredItem.PSIsContainer -or ($retiredItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected retired source path.' }
            Remove-Item -LiteralPath $retiredPath -Force
        }
    }
    $cppPath = Join-Path $src 'AttackTrail.cpp'
    $headerPath = Join-Path $src 'AttackTrail.h'
    $cpp = Text $cppPath
    $header = Text $headerPath
    if ($cpp.Contains('UpdateRedsandParticles')) { throw 'Unexpected pre-patched Precision checkout.' }
    $header = Replace-One $header 'std::optional<TrailOverride> a_trailOverride = std::nullopt);' 'std::optional<TrailOverride> a_trailOverride = std::nullopt, Redsand::Weapons::TrailLayer a_layer = Redsand::Weapons::TrailLayer::Primary);'
    $header = Replace-One $header "`tbool Update(float a_deltaTime);" "`t~AttackTrail();`n`tbool ShouldAddPrecisionTrail() const;`n`tbool ShouldAddOrdinaryParticles() const;`n`tbool IsRedsandSwingTrail() const { return redsandReleasedSelected; }`n`tstatic void WarmRedsandSwingModel();`n`tbool Update(float a_deltaTime);"
    $cpp = Replace-One $cpp 'std::optional<TrailOverride> a_trailOverride /*= std::nullopt*/) :' 'std::optional<TrailOverride> a_trailOverride /*= std::nullopt*/, Redsand::Weapons::TrailLayer a_layer) :'
    $cpp = Replace-One $cpp "`tactorHandle(a_actorHandle)" "`tactorHandle(a_actorHandle), redsandNativeOnly(a_layer == Redsand::Weapons::TrailLayer::Precision)"
    $anchor = "bool AttackTrail::Update(float a_deltaTime)`n{`n"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/NativeTrailLifecycle.inc')) + $anchor + "`tif (redsandReleasedSelected) { return UpdateRedsandSwingTrail(a_deltaTime); }`n" + (Text (Join-Path $PSScriptRoot 'source/NativeTrailUpdate.inc')))
    $includes = "#include `"RE/N/NiParticleSystem.h`"`n#include `"RE/N/NiPSysModifier.h`"`n#include `"RE/N/NiParticlesData.h`"`n#include `"RE/N/NiPSysData.h`"`n#include `"RE/N/NiInterpController.h`"`n#include `"RE/N/NiFloatInterpolator.h`"`n#include `"RE/N/NiFloatData.h`"`n#include `"RE/N/NiSourceTexture.h`"`n#include <atomic>`n#include <limits>`n"
    $cpp = Replace-One $cpp '#include "AttackTrail.h"' ("#include `"AttackTrail.h`"`n" + $includes)
    $anchor = "`t`t`tif (a_init) {"
    $cpp = Replace-One $cpp $anchor ("`t`t`tbool redsandMaterialCopied = false;`n" + $anchor)
    $anchor = "`t`t`t`t`teffectShader->SetMaterial(newMaterial, false);"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/ParticleMaterial.inc')).TrimEnd("`n"))
    $anchor = "`t`t`t`t`teffectShaderMaterial->baseColorScale *= Settings::fTrailBaseColorScaleMult;"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/ParticleBrightness.inc')) + $anchor)
    $anchor = "`t`t`tif (a_bExpired) {  // fade out alpha"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/ParticleLiveBrightness.inc')) + $anchor)
    $anchor = "`t`tstd::string trailMeshPath = Settings::attackTrailMeshPath;"
    $defaultMesh = "`t`tstd::string trailMeshPath = redsandLegacyTrail ? Settings::attackTrailMeshPath : `"RedsandParticles/Default.nif`";"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/TrailActorStyle.inc')) + (Text (Join-Path $PSScriptRoot 'source/NativeTrailOverride.inc')) + $defaultMesh)

    foreach ($list in @('All', 'Any')) {
        $anchor = "auto search$list = std::find_if(Settings::trailDefinitions$list.begin(), Settings::trailDefinitions$list.end(), [&](const TrailDefinition& a_trailDefinition) {"
        $guard = "`n`t`tconst bool particleDefinition = a_trailDefinition.trailOverride.meshOverride && Redsand::Weapons::IsParticleMesh(*a_trailDefinition.trailOverride.meshOverride);`n`t`tif (!Redsand::Weapons::TrailDefinitionAllowed(redsandLegacyTrail || a_ribbonColor, particleDefinition)) {`n`t`t`treturn false;`n`t`t}"
        $cpp = Replace-One $cpp $anchor ($anchor + $guard)
    }




    $magicGuard = 'if (actorValueForCost != RE::ActorValue::kNone) {'
    $chargeGuard = 'if (actor->AsActorValueOwner()->GetActorValue(actorValueForCost) >= cost) {'
    if ([regex]::Matches($cpp, [regex]::Escape($magicGuard)).Count -ne 2 -or [regex]::Matches($cpp, [regex]::Escape($chargeGuard)).Count -ne 2) { throw 'Upstream enchantment matching changed.' }
    $cpp = $cpp.Replace($magicGuard, 'if (Redsand::Weapons::CheckMagicConditions(redsandLegacyTrail, actorValueForCost != RE::ActorValue::kNone, redsandNativeOnly)) {')
    $cpp = $cpp.Replace($chargeGuard, 'if (actorValueForCost == RE::ActorValue::kNone || actor->AsActorValueOwner()->GetActorValue(actorValueForCost) >= cost) {')


    $anchor = "`t`t`t`tif (trailDefinition.trailOverride.meshOverride) {"
    $cpp = Replace-One $cpp $anchor ("`t`t`t`tif (!redsandLegacyTrail && trailDefinition.trailOverride.meshOverride && !Redsand::Weapons::IsParticleMesh(*trailDefinition.trailOverride.meshOverride)) { trailDefinition.trailOverride.meshOverride.reset(); }`n" + $anchor)

    foreach ($setting in @(@('fTrailSegmentLifetime', 3, '0.24f'), @('fTrailFadeOutTime', 4, '4.f'), @('fTrailBaseColorScaleMult', 1, '5.4f'))) {
        $needle = 'Settings::' + $setting[0]
        if ([regex]::Matches($cpp, [regex]::Escape($needle)).Count -ne $setting[1]) { throw 'Upstream trail settings changed. Review the ribbon compatibility patch.' }
        $cpp = $cpp.Replace($needle, "(redsandLegacyTrail ? $needle : $($setting[2]))")
    }
    $cpp = Replace-One $cpp 'if (!a_bTrailUseTrueLength) {' 'if (!a_bTrailUseTrueLength && !collisionParentNode->children.empty()) {'
    $header = Replace-One $header 'RE::NiPointer<RE::NiNode> weaponNode;' 'RE::NiPointer<RE::NiAVObject> weaponNode;'
    $cpp = Replace-One $cpp 'weaponNode = RE::NiPointer<RE::NiNode>(static_cast<RE::NiNode*>(a_node->parent->children[0].get()));' 'weaponNode = collisionParentNode->children[0];'
    $cpp = Replace-One $cpp 'if (weaponNode && weaponNode != collisionNode) {' 'if (weaponNode && weaponNode.get() != collisionNode.get()) {'
    $anchor = ([regex]::Match($cpp, '(?m)^		trailParticle = RE::NiPointer<RE::BSTempEffectParticle>.*;$')).Value
    if (!$anchor) { throw 'Upstream trail creation signature changed.' }
    $creation = "`t`tif (a_layer == Redsand::Weapons::TrailLayer::OrdinaryParticles && (!redsandOrdinaryAllowed || !redsandParticleSelected)) { bActive = false; return; }`n`t`tif (redsandReleasedSelected) {`n`t`t`tredsandSwingStart = collisionParentNode->world;`n`t`t} else {`n`t$anchor`n`t`t}"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/TrailEnchantment.inc')) +
        (Text (Join-Path $PSScriptRoot 'source/TrailDensity.inc')) + $creation)
    $anchor = "`t`tconstexpr RE::NiPoint3 forwardVector{ 1.f, 0.f, 0.f };"
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/TrailUpdate.inc')) + $anchor)
    $anchor = "`t`ttrailHistory.emplace_back(transform);"
    $cpp = Replace-One $cpp $anchor ("`t`tconstexpr std::size_t maxTrailHistory = 4;`n`t`tif (trailHistory.size() == maxTrailHistory) { trailHistory.erase(trailHistory.begin()); }`n" + $anchor)
    $cpp = Replace-One $cpp 'trailHistory.size() >= 4' 'trailHistory.size() == maxTrailHistory'
    $cpp = Replace-One $cpp 'auto trailRootNode = trailRoot->AsNode();' 'auto trailRootNode = trailRoot ? trailRoot->AsNode() : nullptr;'
    $anchor = 'if (!bAppliedTrailColorSettings || bExpired) {'
    $cpp = Replace-One $cpp $anchor 'if (!bAppliedTrailColorSettings || bExpired || redsandManaged) {'
    $anchor = "`t`tcurrentTime += a_deltaTime;"
    $cpp = Replace-One $cpp $anchor ("`t`tUpdateRedsandEmission();`n" + $anchor)
    $cpp = Replace-One $cpp 'TrailDefinition& a_outTrailDefinition) const' 'TrailDefinition& a_outTrailDefinition, bool a_ribbonColor) const'
    $header = Replace-One $header 'TrailDefinition& a_outTrailDefinition) const' 'TrailDefinition& a_outTrailDefinition, bool a_ribbonColor = false) const'
    $anchor = 'bool AttackTrail::GetTrailDefinition('
    $cpp = Replace-One $cpp $anchor ((Text (Join-Path $PSScriptRoot 'source/SwingTrailRuntime.inc')) + (Text (Join-Path $PSScriptRoot 'source/ParticleDrain.cpp.inc')) + (Text (Join-Path $PSScriptRoot 'source/ParticleDiagnostics.cpp.inc')) + (Text (Join-Path $PSScriptRoot 'source/SwordRuntime.inc')) + $anchor)
    $header = Replace-One $header '#include "Settings.h"' "#include `"Settings.h`"`n#include `"RedsandDrainState.h`"`n#include `"RedsandSwingTrail.h`"`n#include `"RedsandSettings.h`"`n#include `"RedsandMaterialColor.h`"`n#include `"RedsandLog.h`"`n#include `"RedsandMeleeStyle.h`"`n#include `"RedsandEnchantmentProfiles.h`"`n#include `"RedsandEmissionTuning.h`"`n#include `"RE/N/NiPSysGravityModifier.h`"`n#include `"RE/N/NiFloatInterpolator.h`""
    $header = Replace-One $header "private:`n" ("private:`n" + (Text (Join-Path $PSScriptRoot 'source/TrailMembers.inc')))
    $cpp = Replace-One $cpp '#include "AttackTrail.h"' "#include `"AttackTrail.h`"`n#include `"RE/B/BSModelDB.h`""
    Save $cppPath $cpp
    Save $headerPath $header

    $collisionPath = Join-Path $src 'AttackCollision.cpp'
    $collision = Text $collisionPath
    $anchor = "`t`t`t`t`t`t`tPrecisionHandler::GetSingleton()->_attackTrails.emplace_back(std::make_shared<AttackTrail>(attackCollisionNode.get(), actorHandle, cell, weaponItem, bIsLeftHand, Settings::bTrailUseAttackCollisionLength ? true : a_collisionDefinition.bTrailUseTrueLength, a_collisionDefinition.trailOverride));"
    $collision = Replace-One $collision $anchor ((Text (Join-Path $PSScriptRoot 'source/NativeTrailRegistration.inc')).TrimEnd("`n"))
    $anchor = "#include `"AttackCollision.h`""
    $collision = Replace-One $collision $anchor "#include `"AttackCollision.h`"`n#include `"RedsandLog.h`"`n#include <chrono>"
    $anchor = "`tauto newAttackCollision = std::make_shared<AttackCollision>(a_actorHandle, a_collisionDefinition);`n`n`tif (newAttackCollision->IsValid()) {"
    $replacement = @'
	auto newAttackCollision = std::make_shared<AttackCollision>(a_actorHandle, a_collisionDefinition);
	const bool valid = newAttackCollision->IsValid();
	if (RedsandLog::Enabled()) {
		if (auto actor = a_actorHandle.get(); actor && actor->IsPlayerRef()) {
			const auto time = std::chrono::duration_cast<std::chrono::milliseconds>(
				std::chrono::steady_clock::now().time_since_epoch()).count();
			RedsandLog::info("Redsand collision dispatch: time={} node={} valid={} noTrail={} displayTrails={}",
				time, a_collisionDefinition.nodeName, valid, a_collisionDefinition.bNoTrail, Settings::bDisplayTrails);
		}
	}
	if (valid) {
'@
    $collision = Replace-One $collision $anchor ($replacement.Replace("`r`n", "`n"))
    Save $collisionPath $collision

    $hooksPath = Join-Path $src 'Hooks.cpp'
    $hooks = Text $hooksPath
    $hooks = Replace-One $hooks '#include "Hooks.h"' "#include `"Hooks.h`"`n#include `"RedsandBowParticles.h`"`n#include `"RedsandSettings.h`"`n#include `"RedsandLog.h`"`n#include `"RedsandHavokLayout.h`"`n#include `"RedsandImpactVFX.h`"`n#include `"RedsandBlockLightning.h`""
    $anchor = "`t`t`t`t`tif (character->footIkDriver && character->setup && character->setup->data && character->setup->data->footIkDriverInfo) {"
    $hooks = Replace-One $hooks $anchor ((Text (Join-Path $PSScriptRoot 'source/HavokFootIK.inc')).TrimEnd("`n"))
    $anchor = "`t`tPrecisionHandler::GetSingleton()->Update(*g_deltaTime);"
    $hooks = Replace-One $hooks $anchor ($anchor + "`n`t`tRedsandBowParticles::Update(*g_deltaTime);`n`t`tRedsandImpactVFX::Update();`n`t`tRedsandSettings::TickPendingSave();`n`t`tRedsandLog::Sync();")
    $anchor = "`t`t_TESCamera_Update(a_this);"
    $hooks = Replace-One $hooks $anchor ($anchor + "`n`t`tPrecisionHandler::GetSingleton()->UpdateRedsandSwingTrails(*g_deltaTime, true);")
    Save $hooksPath $hooks
    $mainPath = Join-Path $src 'main.cpp'
    $main = Text $mainPath
    $main = Replace-One $main '#include "Events.h"' "#include `"Events.h`"`n#include `"RedsandBowParticles.h`"`n#include `"RedsandSettings.h`"`n#include `"RedsandLog.h`"`n#include `"RedsandMenu.h`"`n#include `"RedsandImpactVFX.h`"`n#include `"RedsandBlockLightning.h`""
    $anchor = "`t`tSettings::ReadSettings();"
    $main = Replace-One $main $anchor ($anchor + "`n`t`tRedsandImpactVFX::Initialize();")
    $anchor = "`tcase SKSE::MessagingInterface::kPostLoad:`n`t`tbreak;"
    $main = Replace-One $main $anchor "`tcase SKSE::MessagingInterface::kPostLoad:`n`t`tRedsandSettings::Load();`n`t`tRedsandLog::Initialize();`n`t`tRedsandLog::info(`"Redsand Particles $($config.packageVersion): material isolation, independent drain and Havok foot IK fix; runtime={}`", REL::Module::get().version().string());`n`t`tRedsandMenu::Register();`n`t`tbreak;"
    foreach ($anchor in @("`t`tPrecisionHandler::GetSingleton()->Initialize();", "`t`tSettings::OnPostLoadGame();")) {
        $main = Replace-One $main $anchor ($anchor + "`n`t`tRedsandBowParticles::SetEnabled(true);")
    }
    $anchor = "`t`tPrecisionHandler::GetSingleton()->OnPreLoadGame();"
    $main = Replace-One $main $anchor ("`t`tRedsandSettings::FlushPendingSave();`n`t`tRedsandBowParticles::SetEnabled(false);`n`t`tRedsandBlockLightning::Reset();`n" + $anchor)
    $anchor = "`tHooks::Install();"
    $main = Replace-One $main $anchor ($anchor + "`n`tRedsandBowParticles::Install();")

    $collisionPath = Join-Path $src 'AttackCollision.h'
    $collision = Text $collisionPath
    $collision = Replace-One $collision '#include "HitRefs.h"' "#include `"HitRefs.h`"`n#include `"RedsandSlashRandom.h`""
    $collision = Replace-One $collision "struct AttackCollision`n{" "struct AttackCollision`n{`n`tstd::uint32_t redsandSlashSeed = RedsandSlashRandom::NextSeed();"
    Save $collisionPath $collision
    $pendingPath = Join-Path $src 'PendingHit.cpp'
    $pending = Text $pendingPath
    $pending = Replace-One $pending '#include "PendingHit.h"' "#include `"PendingHit.h`"`n#include `"RedsandSlashRandom.h`""
    $pending = Replace-One $pending "void PendingHit::Run()`n{" "void PendingHit::Run()`n{`n`tRedsandSlashRandom::AttackScope randomSlashAttack(attackCollision ? attackCollision->redsandSlashSeed : 0u);"
    Save $pendingPath $pending
    $nativeFiles = @(
        'RedsandSwingTrail.h', 'RedsandDrainState.h', 'RedsandHavokLayout.h',
        'RedsandBowParticles.h', 'RedsandBowParticles.cpp', 'RedsandBowSimulation.h',
        'RedsandBowChargeState.h', 'RedsandBowEventState.h', 'RedsandBowStreamBudget.h',
        'BowGraphSnapshot.inc', 'BowArrowProcessing.inc', 'BowRenderer.inc', 'BowMotionDiagnostics.inc', 'RedsandMotionTrace.h',
        'RedsandEnchantmentProfiles.h', 'RedsandEnchantmentProfiles.cpp', 'RedsandSettings.h', 'RedsandSettings.cpp', 'RedsandLog.h', 'RedsandLog.cpp', 'RedsandMenu.h', 'RedsandMenu.cpp',
        'RedsandBlockLightning.h', 'RedsandBlockLightning.cpp', 'RedsandBlockLightningPolicy.h', 'RedsandImpactVFX.h', 'RedsandImpactVFX.cpp', 'RedsandImpactRouting.h', 'RedsandImpactManifest.h', 'RedsandSlashFrame.h',
        'RedsandAppearancePolicy.h', 'RedsandLiveAppearance.cpp', 'RedsandSlashRandom.h', 'RedsandMaterialColor.h', 'RedsandUpdateScope.h', 'RedsandVirtualHook.h',
        'RedsandWeaponProfiles.h', 'RedsandWeaponProfiles.cpp', 'RedsandMeleeStyle.h', 'RedsandEmissionTuning.h'
    )
    foreach ($file in $nativeFiles) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "source/$file") -Destination (Join-Path $src $file) -Force
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'source/vendor') -Destination $src -Recurse -Force
    $handlerPath = Join-Path $src 'PrecisionHandler.cpp'
    $handler = Text $handlerPath
    $handler = Replace-One $handler '#include "PrecisionHandler.h"' "#include `"PrecisionHandler.h`"`n#include `"RedsandBowParticles.h`""
    $anchor = "PrecisionHandler::EventResult PrecisionHandler::ProcessEvent(const RE::BSAnimationGraphEvent* a_event, RE::BSTEventSource<RE::BSAnimationGraphEvent>* a_eventSource)`n{"
    $handler = Replace-One $handler $anchor ($anchor + "`n`tRedsandBowParticles::OnAnimationEvent(a_event, a_eventSource);")
    $anchor = "#include `"RedsandBowParticles.h`""
    $handler = Replace-One $handler $anchor "#include `"RedsandBowParticles.h`"`n#include `"RedsandLog.h`"`n#include <chrono>"
    $anchor = "`tauto actor = const_cast<RE::Actor*>(static_cast<const RE::Actor*>(a_event->holder));"
    $replacement = @'
	auto actor = const_cast<RE::Actor*>(static_cast<const RE::Actor*>(a_event->holder));
	const bool traceSwing = actor->IsPlayerRef() &&
		(a_event->tag == "weaponSwing"sv || a_event->tag == "weaponLeftSwing"sv) && RedsandLog::Enabled();
	const auto logSwing = [&](std::string_view result, std::size_t collisions = 0) {
		if (traceSwing) {
			const auto time = std::chrono::duration_cast<std::chrono::milliseconds>(
				std::chrono::steady_clock::now().time_since_epoch()).count();
			RedsandLog::info("Redsand swing dispatch: time={} event={} result={} collisions={}",
				time, a_event->tag.c_str(), result, collisions);
		}
	};
'@
    $handler = Replace-One $handler $anchor ($replacement.Replace("`r`n", "`n"))
    $anchor = "`tif (!graphManager) {`n`t`treturn EventResult::kContinue;"
    $handler = Replace-One $handler $anchor "`tif (!graphManager) {`n`t`tlogSwing(`"no-graph`");`n`t`treturn EventResult::kContinue;"
    $anchor = "`tif (graphManager->graphs[activeGraphIdx] && graphManager->graphs[activeGraphIdx].get() != a_eventSource) {`n`t`treturn EventResult::kContinue;"
    $handler = Replace-One $handler $anchor "`tif (graphManager->graphs[activeGraphIdx] && graphManager->graphs[activeGraphIdx].get() != a_eventSource) {`n`t`tlogSwing(`"inactive-graph`");`n`t`treturn EventResult::kContinue;"
    $anchor = "`t`t`t`t`t`tAddAttack(actor->GetHandle(), attackDefinition);`n`t`t`t`t`t}`n`t`t`t`t}`n`t`t`t}"
    $replacement = @'
						const bool added = AddAttack(actor->GetHandle(), attackDefinition);
						logSwing(added ? "dispatched" : "actor-inactive", attackDefinition.collisions.size());
					} else {
						logSwing("no-definition");
					}
				} else {
					logSwing("unarmed-variant-already-claimed");
				}
			} else {
				logSwing("explicit-collision");
			}
'@
    $handler = Replace-One $handler $anchor ($replacement.Replace("`r`n", "`n"))
    $handler = Replace-One $handler 'if (!it->get()->Update(a_deltaTime)) {' 'if (!(*it)->IsRedsandSwingTrail() && !(*it)->Update(a_deltaTime)) {'
    $anchor = "`tif (bCameraShakeActive) {"
    $handler = Replace-One $handler $anchor ("`tUpdateRedsandSwingTrails(a_deltaTime, false);`n`n" + $anchor)
    $handler = Replace-One $handler "`t_attackTrails.clear();" "`t_attackTrails.clear();`n`tredsandSwingFrame.reset();`n`tredsandCameraFrame.reset();"
    $anchor = 'void PrecisionHandler::StartCollision('
    $handler = Replace-One $handler $anchor ((Text (Join-Path $PSScriptRoot 'source/SwingTrailDispatch.inc')) + "`n" + $anchor)
    $handlerHeaderPath = Join-Path $src 'PrecisionHandler.h'
    $handlerHeader = Text $handlerHeaderPath
    $anchor = "`tstd::vector<std::shared_ptr<AttackTrail>> _attackTrails;"
    $handlerHeader = Replace-One $handlerHeader $anchor ($anchor +
        "`n`tstd::optional<std::uint32_t> redsandSwingFrame, redsandCameraFrame;")
    $anchor = "`tvoid Update(float a_deltaTime);"
    $handlerHeader = Replace-One $handlerHeader $anchor ($anchor + "`n`tvoid UpdateRedsandSwingTrails(float delta, bool afterCamera);")
    Save $handlerHeaderPath $handlerHeader
    Save $handlerPath $handler
    $main = [regex]::Replace($main, '(?m)^\s*REL::Module::reset\(\);[^\n]*\n', '')
    Save $mainPath $main

    $noticeFile = Join-Path $WorkRoot 'RedsandThirdPartyNotices.txt'
    $resourceTemplate = Join-Path $precision 'cmake/version.rc.in'
    Save $resourceTemplate ((Text $resourceTemplate) + "`nREDSAND_THIRD_PARTY_LICENSES RCDATA `"$($noticeFile.Replace('\', '/'))`"`n")
    Write-Host 'Building the modified Precision DLL.'
    $build = Join-Path $precision 'build-release'
    Run 'cmake' @('-S', $precision, '-B', $build, '-G', 'Visual Studio 17 2022', '-A', 'x64', "-DCMAKE_TOOLCHAIN_FILE=$vcpkg/scripts/buildsystems/vcpkg.cmake", '-DVCPKG_TARGET_TRIPLET=x64-windows-static-md', "-DCompiledPluginsPath=$WorkRoot/output", '-DCOPY_OUTPUT=OFF', '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL', '-DCMAKE_POLICY_VERSION_MINIMUM=3.5', '-DBUILD_TESTS=OFF', '-DENABLE_SKYRIM_SE=ON', '-DENABLE_SKYRIM_AE=ON', '-DENABLE_SKYRIM_VR=OFF', "-DCMAKE_CXX_FLAGS=/MP$($config.jobs) /EHsc /utf-8")
    $noticeText = "Redsand Particles - Third-party copyright and license notices`n`n"
    foreach ($license in (Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'licenses') -File | Sort-Object Name)) {
        $noticeText += "===== $($license.Name) =====`n" + (Text $license.FullName) + "`n`n"
    }
    $noticeText += "===== glm =====`n" + (Text (Join-Path $precision 'extern/glm/copying.txt')) + "`n`n"
    $share = Join-Path $build 'vcpkg_installed/x64-windows-static-md/share'
    foreach ($dependency in (Get-ChildItem -LiteralPath $share -Directory | Sort-Object Name)) {
        $copyright = Join-Path $dependency.FullName 'copyright'
        if (Test-Path -LiteralPath $copyright) { $noticeText += "===== $($dependency.Name) =====`n" + (Text $copyright) + "`n`n" }
    }
    Save $noticeFile $noticeText
    Run 'cmake' @('--build', $build, '--config', 'Release', '--parallel', "$($config.jobs)")
    $testBuild = Join-Path $WorkRoot 'drain-tests'
    Run 'cmake' @('-S', (Join-Path $PSScriptRoot 'tests'), '-B', $testBuild, '-G', 'Visual Studio 17 2022', '-A', 'x64', "-Dtomlplusplus_DIR=$build/vcpkg_installed/x64-windows-static-md/share/tomlplusplus")
    Run 'cmake' @('--build', $testBuild, '--config', 'Release')
    Run 'ctest' @('--test-dir', $testBuild, '-C', 'Release', '--output-on-failure')
    $dll = Join-Path $build 'src/Release/Precision.dll'
    if (!(Test-Path -LiteralPath $dll)) { throw 'Precision.dll was not produced.' }
    if (![Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($dll)).Contains($noticeText)) { throw 'The DLL is missing its embedded license resource.' }
    $stage = Join-Path $WorkRoot ('package-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($stage) | Out-Null

    $runtimeAssets = Join-Path $PSScriptRoot 'assets/Basic'
    foreach ($asset in Get-ChildItem -LiteralPath $runtimeAssets -Recurse -File) {
        $relative = $asset.FullName.Substring($runtimeAssets.Length + 1)
        if ($relative -notmatch '^(Meshes[\\/].+\.nif|Textures[\\/].+\.dds|SKSE[\\/].+\.(ini|toml))$') { continue }
        if ($relative -match '[\\/]Density(5|25|50|75)[\\/]' -or $asset.Name -match '^(LICENSE|COPYING|NOTICE)([. -]|$)') { continue }
        $target = [IO.Path]::GetFullPath((Join-Path $stage $relative))
        if (!$target.StartsWith($stage + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Runtime asset escaped staging directory.' }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
        Copy-Item -LiteralPath $asset.FullName -Destination $target -Force
    }
    $impactAssets = Join-Path $PSScriptRoot 'assets/ImpactVFX'
    $impactAssetHashes = [ordered]@{}
    if (Test-Path -LiteralPath $impactAssets -PathType Container) {
        foreach ($asset in Get-ChildItem -LiteralPath $impactAssets -Recurse -File) {
            $relative = $asset.FullName.Substring($impactAssets.Length + 1)
            if ($relative -match '^Docs[\\/]') { continue }
            if ($relative -match '^Meshes[\\/]StellarImpact[\\/]Runtime[\\/]') { continue }
            if ($relative -notmatch '^(SKSE[\\/]Plugins[\\/]RedsandImpactVFX\.toml|Meshes[\\/]StellarImpact[\\/].+\.nif|Textures[\\/]StellarImpact[\\/].+\.dds)$') {
                throw "Unexpected ImpactVFX module file: $relative"
            }
            $target = [IO.Path]::GetFullPath((Join-Path $stage $relative))
            if (!$target.StartsWith($stage + '\', [StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $target)) { throw 'ImpactVFX module path escapes or overwrites Basic assets.' }
            [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
            Copy-Item -LiteralPath $asset.FullName -Destination $target
            $impactAssetHashes[$relative.Replace('\', '/')] = (Get-FileHash -LiteralPath $asset.FullName -Algorithm SHA256).Hash
        }
        Run (Join-Path $testBuild 'Release/impact_vfx_tests.exe') @((Join-Path $stage 'SKSE/Plugins/RedsandImpactVFX.toml'))
    }
    $plugins = Join-Path $stage 'SKSE/Plugins'
    [IO.Directory]::CreateDirectory($plugins) | Out-Null
    Copy-Item -LiteralPath $dll -Destination (Join-Path $plugins 'Precision.dll') -Force
    $dllHash = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash
    $sourceHashes = [ordered]@{}
    $nativeSourceRoot = Join-Path $sourceRoot 'source'
    foreach ($sourceFile in (Get-ChildItem -LiteralPath $nativeSourceRoot -Recurse -File | Sort-Object FullName)) {
        $sourceName = $sourceFile.FullName.Substring($nativeSourceRoot.Length + 1).Replace('\', '/')
        $sourceHashes[$sourceName] = (Get-FileHash -LiteralPath $sourceFile.FullName -Algorithm SHA256).Hash
    }
    $provenance = [ordered]@{
        precisionRepository=$config.precisionRepository
        precisionVersion=[Diagnostics.FileVersionInfo]::GetVersionInfo($dll).FileVersion
        precisionCommit=(& git -C $precision rev-parse HEAD)
        commonLibRepository=$config.commonLibRepository
        commonLibCommit=(& git -C $commonlib rev-parse HEAD)
        dllSHA256=$dllHash
        particleRate=1600
        havokFootIKLayoutFix=2
        footIKDriverInfoOffset='0x88'
        footIKFixRuntimes=@('SE', 'AE')
        runtimePolicy='Upstream Precision'
        buildUtc=[DateTime]::UtcNow.ToString('o')
        particleMaterialIsolationFix=1
        particleDiagnostics=1
        diagnosticLoggingDefault=$true
        independentDiagnosticLog='RedsandParticles.log'
        diagnosticLogMode='OverwritePerGameSession'
        diagnosticLogMaxBytes=8388608
        scopedMeleeMeshSelection=1
        drainStopsEmissionOnce=$true
        bowParticles=17
        bowMotionDiagnostics=2
        embeddedLicenseNotices=$true
        licenseNoticesSHA256=(Get-FileHash -LiteralPath $noticeFile -Algorithm SHA256).Hash
        redsandRealtimeMenu=1
        skseMenuFrameworkAPI=2
        swordTipAttachment=2
        swordTipWorldSpaceParticlesDoNotDrift=$false
        optionalPrecisionRibbonAlongsideParticles=$true
        keepPrecisionTrailDefault=$true
        impactVFXControls=7
        blockLightning=@{ playerOnly=$true; additive=$true; altersTime=$false; screenSpace=$false; maxInstances=3; branchesPerInstance=60; stationaryCoreMeshes=60; geometryOscillation=$false; translucentShells=0; customDefaultColor=$true; lifetime=1.55; travellingHeadTail=$true; defaultEnabled=$true; defaultChance=1.0 }
        impactVFXContinuous=$true
        approvedAppearanceUnitBaseline=@{ brightness=10.0; density=10.0; cutLength=10.0 }
        impactDensityDefault=0.1
        randomSlashColorDefault=$false
        randomSlashValuesDefault=$false
        independentEnchantmentProfiles=$true
        enchantmentCategoryKeys=@('none','fire','frost','shock','green','purple','blue','red','bound','sun','unknown')
        enchantmentCategoriesIndependentOfMain=$true
        enchantmentCategoriesUseOriginalPriority=$true
        redsandMode=@{ defaultEnabled=$true; replacesPrecisionRibbon=$true; perCategory=$true; ordinaryParticlesIndependent=$true; arcFade='progressive-dim-core'; ribbonLifetime=0.102222; particleLifetime=0.204444; ribbonWidth=0.15; ribbonWidthMultiplierDefault=1.0; ribbonWidthMultiplierRange=@(0.0,2.0); trailMomentum=1.0; trailMomentumRange=@(0.0,2.0); lifetimeKeysRepresentHoldTime=$true; ribbonFadeOut=0.153333; particleFadeOut=0.255556; particleDrag=3.0; emissionWindow='weapon-collision'; curve='measured-tip-local-spline'; zeroFrameLookahead=$true; roundGrains=$true; unifiedGrainDensity=$true; tailFlutter=$true; maximumInstances=32; maximumParticlesPerInstance=4096; damageProjectile=$false }
        impactVFXBrightnessRange=@(0.0,20.0)
        impactVFXDensityRange=@(0.0,10.0)
        impactVFXSizeRange=@(0.05,10.0)
        impactVFXAssetModule=(Test-Path -LiteralPath $impactAssets -PathType Container)
        impactVFXPluginFree=$true
        impactVFXNativeLayers=4
        impactVFXRequiresMIF=$false
        impactVFXIncludesSounds=$false
        impactVFXPresetCount=64
        sharedImpactModels=$true
        omittedLegacyImpactMeshes=640
        distinctBlockStyles=1
        redsandSharedCurveEvaluation=$true
        redsandSharedDampingCoefficients=$true
        impactVFXNativeMeasuredSlash=1
        impactVFXModelRouteTypes=@('IPCT')
        impactVFXRoutePlugins=@('Skyrim.esm')
        bundledCombatPlugins=$false
        overwritesOtherCombatMods=$false
        impactVFXDefaultLevels=@(2, 2, 2)
        impactVFXBrightnessLevels=@(0.10, 0.50, 1.0, 12.0)
        impactVFXDensityLevels=@(0.10, 0.50, 1.0, 6.0)
        impactVFXSizeLevels=@(0.10, 0.50, 1.0, 6.0)
        impactVFXAssetSHA256=$impactAssetHashes
        swordTipSweptEmitter=$true
        swordEmitterObjectTraversal=$true
        staffParticlesRemoved=$true
        swordSpreadControl=$true
        swordSizeControl=$true
        bilingualMenu=$true
        defaultMenuLanguage='English'
        bowRapidFireRecovery=4
        runtimeParticleSettings=1
        bowContinuousSamplingRecovery=1
        vanillaWeaponClassStyles=1
        modWeaponStyleFallback='Default'
        weaponStyleProfiles=9
        weaponShapeTextures=9
        sharedWeaponColorMeshes=$true
        particleMeshFiles=10
        flatParticleAssetPaths=$true
        sourceSHA256=$sourceHashes
        bowRapidFireStreamRecovery=1
        bowOrderedReleaseProcessing=1
        bowRendererInitializationRecovery=1
        bowCameraSwitchFix=2
        bowHeldGraphPolling=1
        bowGraphTraversalCrashFix=1
        bowRapidComboCompatibility=1
        bowParticlesOptional=$true
        bowParticleScope='RuntimeMenu'
        bowIndependentOfSwordOptions=$true
        packageType='full'
        packageFormat='RuntimeFiles'
        redsandESPRequired=$false
        packageVersion=$config.packageVersion
        requiresPreviousRedsand=$false
        bowParticleEffects=@('chargeConvergence', 'releaseRing', 'worldSpaceArrowTrail')
    }
    $manifestPath = Join-Path $buildData 'BUILD.json'
    Save $manifestPath ($provenance | ConvertTo-Json)
    & (Join-Path $PSScriptRoot 'tests/package_layout_tests.ps1') -StagePath $stage -AssetsPath (Join-Path $PSScriptRoot 'assets') -ManifestPath $manifestPath
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $runtimeOutput = Join-Path $buildData 'Runtime'
    [IO.Directory]::CreateDirectory($runtimeOutput) | Out-Null
    $archive = Join-Path $runtimeOutput 'Redsand Particles.zip'
    $pending = Join-Path $WorkRoot ('package-' + [guid]::NewGuid().ToString('N') + '.zip')
    $zip = [IO.Compression.ZipFile]::Open($pending, [IO.Compression.ZipArchiveMode]::Create)
    try {

        foreach ($file in Get-ChildItem -LiteralPath $stage -File -Recurse) {
            $entryName = $file.FullName.Substring($stage.Length + 1).Replace('\', '/')
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file.FullName, $entryName) | Out-Null
        }
    } finally { $zip.Dispose() }
    Move-Item -LiteralPath $pending -Destination $archive -Force
    $symbols = Join-Path $build 'src/Release/Precision.pdb'
    if (Test-Path -LiteralPath $symbols) {
        $symbolOutput = Join-Path $buildData 'Symbols'
        [IO.Directory]::CreateDirectory($symbolOutput) | Out-Null
        Copy-Item -LiteralPath $symbols -Destination (Join-Path $symbolOutput 'Precision.pdb') -Force
    }
    Run 'python' @((Join-Path $PSScriptRoot 'tools/package_public.py'), '--root', $sourceRoot, '--archive', $archive, '--manifest', $manifestPath)
    $installer = Join-Path $WorkRoot 'Redsand Particles.zip'
    Run 'python' @((Join-Path $PSScriptRoot 'tools/build_installer.py'), '--runtime', $archive, '--output', $installer, '--manifest', $manifestPath)
    Run 'python' @((Join-Path $PSScriptRoot 'tools/verify_installer.py'), '--archive', $installer, '--runtime', $archive, '--decoder', (Join-Path $testBuild 'Release/impact_vfx_tests.exe'), '--manifest', $manifestPath)
    $installerFiles = Join-Path $WorkRoot ('installer-files-' + [guid]::NewGuid().ToString('N'))
    [IO.Compression.ZipFile]::ExtractToDirectory($installer, $installerFiles)
    $installer7z = Join-Path $WorkRoot ('installer-' + [guid]::NewGuid().ToString('N') + '.7z')
    Push-Location -LiteralPath $installerFiles
    try { Run '7z' @('a', '-t7z', '-mx=9', $installer7z, '*') }
    finally { Pop-Location }
    Run '7z' @('t', $installer7z)
    $verifiedFiles = Join-Path $WorkRoot ('installer-verified-' + [guid]::NewGuid().ToString('N'))
    Run '7z' @('x', $installer7z, "-o$verifiedFiles", '-y')
    $expectedFiles = @(Get-ChildItem -LiteralPath $installerFiles -File -Recurse)
    $actualFiles = @(Get-ChildItem -LiteralPath $verifiedFiles -File -Recurse)
    if ($expectedFiles.Count -ne $actualFiles.Count) { throw 'Repacked installer file count differs' }
    foreach ($file in $expectedFiles) {
        $relative = $file.FullName.Substring($installerFiles.Length + 1)
        $extracted = Join-Path $verifiedFiles $relative
        if ((Get-FileHash -LiteralPath $file.FullName).Hash -ne (Get-FileHash -LiteralPath $extracted).Hash) {
            throw "Repacked installer file differs: $relative"
        }
    }
    $release = Join-Path $output 'Redsand Particles.7z'
    Copy-Item -LiteralPath $installer7z -Destination $release -Force
    $buildManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
    $buildManifest['nexusInstallerSHA256'] = (Get-FileHash -LiteralPath $release).Hash
    $buildManifest['nexusInstallerFileCount'] = $actualFiles.Count
    Save $manifestPath ($buildManifest | ConvertTo-Json -Depth 12)
    Write-Host "Created Nexus installer: $release"
    if ($KeepWork) {
        Write-Host 'Build completed. Generated intermediates retained by -KeepWork.'
        exit 0
    }
    $resolvedWork = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath.TrimEnd('\')
    if (![string]::Equals($resolvedWork, $workPath, [StringComparison]::OrdinalIgnoreCase) -or [IO.File]::ReadAllText($workspaceMarker) -ne $sourceRoot) {
        throw 'Workspace verification failed. Cleanup was skipped.'
    }
    $cacheRoot = [IO.Path]::GetFullPath((Join-Path $sourceRoot 'cache'))
    if ($cacheRoot -ne $sourceRoot + '\cache') { throw 'Unexpected cache root.' }
    New-Item -ItemType Directory -Path $cacheRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $cacheRoot '.redsand-cache'), $sourceRoot)
    $cachedWork = [IO.Path]::GetFullPath((Join-Path $cacheRoot ('build-' + [guid]::NewGuid().ToString('N'))))
    if (!$cachedWork.StartsWith($cacheRoot + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Build cache escaped its root.' }
    Write-Host 'Archiving generated build intermediates into cache.'
    Move-Item -LiteralPath $resolvedWork -Destination $cachedWork -ErrorAction Stop
    if (Test-Path -LiteralPath $resolvedWork) { throw 'The package was created, but workspace archival did not complete.' }
    Write-Host 'Build completed. ClearCache.cmd can delete the archived intermediates.'
    exit 0
} catch {
    Write-Host $_.Exception.Message
    Save (Join-Path $WorkRoot 'BUILD_ERROR.txt') $_.Exception.ToString()
    exit 1
}
