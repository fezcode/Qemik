param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Version,
    [string]$Forge = (Join-Path $PSScriptRoot '../../Forge/build/forge.exe')
)
# Reads the manifest embedded in a Forge 2 Setup without running it, and checks it against what a
# Qemik release must contain. Packaging calls this; it fails loudly rather than shipping a bad installer.
#
# Forge 2 layout: [stub][zstd entries + index][72-byte trailer "FRGTRL2A"...sha256..."FRGTRL2B"].
# The checksum is verified here; entries are zstd-compressed, so the manifest and payload listing come
# from `forge inspect`, and the license is checked by size against the repository's LICENSE.txt.
$ErrorActionPreference = 'Stop'
$bytes = [IO.File]::ReadAllBytes($Path)
$trailer = $bytes.Length - 72
if ($trailer -lt 64) { throw 'Setup is too small to carry a Forge payload.' }
if ([Text.Encoding]::ASCII.GetString($bytes, $trailer, 8) -ne 'FRGTRL2A' -or [Text.Encoding]::ASCII.GetString($bytes, $trailer + 64, 8) -ne 'FRGTRL2B') { throw 'Missing Forge 2 trailer.' }
if ([BitConverter]::ToUInt32($bytes, $trailer + 8) -ne 2) { throw 'Unsupported Forge 2 trailer version.' }
$offset = [BitConverter]::ToInt64($bytes, $trailer + 16)
$length = [BitConverter]::ToInt64($bytes, $trailer + 24)
if ($offset -lt 64 -or $length -le 0 -or $offset + $length -ne $trailer) { throw 'Invalid Forge payload bounds.' }
$sha = [Security.Cryptography.SHA256]::Create()
try { $hash = $sha.ComputeHash($bytes, $offset, $length) } finally { $sha.Dispose() }
if ([BitConverter]::ToString($hash) -ne [BitConverter]::ToString($bytes, $trailer + 32, 32)) { throw 'Forge checksum mismatch.' }

$forgeExecutable = [IO.Path]::GetFullPath($Forge)
if (-not (Test-Path -LiteralPath $forgeExecutable)) { throw "Forge not found (needed to read the manifest): $forgeExecutable" }
$lines = @(& $forgeExecutable inspect $Path)
if ($LASTEXITCODE -ne 0) { throw "forge inspect failed with exit code $LASTEXITCODE" }
$split = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($line) $line -match '^payload:' })
if ($split -lt 1) { throw 'forge inspect printed no payload listing.' }
$manifest = ($lines[0..($split - 1)] -join "`n") | ConvertFrom-Json
# Listing rows: "<size>  <entry path>".
$entries = @{}
foreach ($line in $lines[($split + 1)..($lines.Count - 1)]) {
    if ($line -match '^\s*(\d+)\s+(\S.*?)\s*$') { $entries[$Matches[2]] = [long]$Matches[1] }
}
if ($entries.Count -eq 0) { throw 'Installer payload is empty.' }
# Installed files: explicit [[files]] plus every payload entry under a [[dirs]] source.
$destinations = @($manifest.files | Where-Object { $_ } | ForEach-Object { $_.dst })
foreach ($dir in @($manifest.dirs | Where-Object { $_ })) {
    $prefix = $dir.src.TrimEnd('/') + '/'
    foreach ($entry in $entries.Keys) {
        if ($entry.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $destinations += $dir.dst.TrimEnd('/') + '/' + $entry.Substring($prefix.Length) }
    }
}

if ($manifest.app.id -ne 'com.fezcode.qemik' -or $manifest.app.version -ne $Version) { throw 'Incorrect installer identity/version.' }
if ($manifest.ui.theme -ne 'glass') { throw 'Installer must use the glass theme.' }
if (($manifest.steps.type -join ',') -ne 'welcome,license,folder,shortcuts,install,finish') { throw 'Installer must contain all six wizard steps in order.' }
foreach ($step in $manifest.steps) { if ([string]::IsNullOrWhiteSpace($step.title) -or [string]::IsNullOrWhiteSpace($step.body)) { throw "Wizard step $($step.type) has no title or body." } }
$licenseFile = $manifest.steps[1].file
if (-not $entries.ContainsKey($licenseFile)) { throw "Installer is missing $licenseFile" }
$repoLicense = Join-Path $PSScriptRoot "../$licenseFile"
if ($entries[$licenseFile] -ne (Get-Item -LiteralPath $repoLicense).Length) { throw "Bundled $licenseFile differs in size from the repository's." }
if ((Get-Content -LiteralPath $repoLicense -Raw) -notmatch 'MIT License') { throw 'MIT license agreement is missing.' }
if (@($manifest.shortcuts).Count -ne 2) { throw 'Expected Desktop and Start Menu choices.' }
foreach ($shortcut in $manifest.shortcuts) {
    if (-not $shortcut.optional -or -not $shortcut.default -or $shortcut.target -ne '${INSTALLDIR}/Qemik.exe') { throw 'Incorrect shortcut configuration.' }
}
if (($manifest.shortcuts.location -join '|') -ne '${DESKTOP}/Qemik.lnk|${STARTMENU}/Qemik.lnk') { throw 'Unexpected shortcut destinations.' }
foreach ($name in @('InstallDir', 'Version')) {
    $entry = @($manifest.registry | Where-Object { $_.value -eq $name -and $_.hive -eq 'HKCU' -and $_.key -eq 'Software\fezcode\Qemik' })
    $expected = if ($name -eq 'Version') { '${app.version}' } else { '${INSTALLDIR}' }
    if ($entry.Count -ne 1 -or $entry[0].data -ne $expected) { throw "Missing vendor registration: $name" }
}
# The Qemik library holds guest disks; the uninstaller must never offer to delete it.
if (@($manifest.uninstall.settings_dirs | Where-Object { $_ }).Count -ne 0) { throw 'Uninstall must not offer to remove the Qemik library.' }
$launch = $manifest.steps[5].launches
if (@($launch).Count -ne 1 -or -not $launch[0].checked -or $launch[0].target -ne '${INSTALLDIR}/Qemik.exe') { throw 'Open Qemik must be selected on Finish.' }
foreach ($file in @('Qemik.exe', 'Qemik.dll', 'Qemik.Core.dll', 'Qemik.deps.json', 'Qemik.runtimeconfig.json', 'coreclr.dll', 'e_sqlite3.dll', 'Assets/qemik.ico', 'LICENSE.txt')) {
    if ($destinations -notcontains ('${INSTALLDIR}/' + $file)) { throw "Payload is missing installed file $file" }
}
foreach ($forbidden in @('*.iso', '*.qcow2', '*.vhdx', '*.raw', '*.img', 'qemu-system-*')) {
    $hit = @($destinations | Where-Object { $_ -like "*/$forbidden" })
    if ($hit.Count -gt 0) { throw "Payload must not bundle QEMU or guest media: $($hit[0])" }
}
# Forge copies every .ico image verbatim into the Setup's RT_ICON resources, but only
# warns when patching fails. Search the executable part (before the payload) so the
# bundled copy of the icon cannot satisfy the check.
if ($manifest.app.icon -ne 'native/Qemik.Desktop/Assets/qemik.ico') { throw 'Installer icon must be Qemik''s icon.' }
$ico = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot '../native/Qemik.Desktop/Assets/qemik.ico'))
$latin1 = [Text.Encoding]::GetEncoding(28591)
$stub = $latin1.GetString($bytes, 0, [int]$offset)
for ($i = 0; $i -lt [BitConverter]::ToUInt16($ico, 4); $i++) {
    $size = [BitConverter]::ToInt32($ico, 6 + $i * 16 + 8); $start = [BitConverter]::ToInt32($ico, 6 + $i * 16 + 12)
    if ($stub.IndexOf($latin1.GetString($ico, $start, $size), [StringComparison]::Ordinal) -lt 0) { throw "Setup executable is missing Qemik icon image $($i + 1); Forge did not patch the icon." }
}
# Forge 2 renders the wizard natively; a Setup without these entries falls back to message boxes.
foreach ($wizard in @('wizard/Forge.Wizard.exe', 'wizard/libSkiaSharp.dll', 'wizard/libHarfBuzzSharp.dll')) {
    if (-not $entries.ContainsKey($wizard)) { throw "Installer is missing the native wizard ($wizard)." }
}
Write-Host "Verified Qemik ${Version}: bundle checksum, Setup icon, six steps, MIT license, shortcuts, registry, preserved library, folder payload, native wizard and finish launch."
