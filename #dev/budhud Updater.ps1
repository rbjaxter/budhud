# budhud Updater (rewrite)
# Windows: double-click "budhud Updater.bat"
# Linux:   pwsh "budhud Updater.ps1"   (needs PowerShell 7)
# Keep both files in  .../Team Fortress 2/tf/custom/<your budhud folder>/
#
# Based on the original by Whisker, sheybey and Revan. HUD compiler by Lange.

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # progress bars slow downloads badly on PS 5.1

$OnWindows = $env:OS -eq 'Windows_NT'         # $IsWindows doesn't exist in PS 5.1
$Root      = $PSScriptRoot
$Dev       = Join-Path $Root '#dev'
$TfDir     = Split-Path (Split-Path $Root -Parent) -Parent
$GameDir   = if ($TfDir) { Split-Path $TfDir -Parent } else { $null }

$RepoZip     = 'https://github.com/rbjaxter/budhud/archive/master.zip'
$CompilerUrl = 'https://github.com/rbjaxter/budhud-compiler/releases/latest/download/budhud-compiler.exe'
$Discord     = 'https://discord.gg/TkxNKU2'

$Translated   = 'brazilian','czech','finnish','french','german','italian','japanese','norwegian',
                'polish','romanian','russian','schinese','spanish','tchinese','turkish','ukrainian'
$Untranslated = 'bulgarian','danish','dutch','english','greek','hungarian','korean','portuguese','swedish','thai'

$SettingsFile = Join-Path $Dev 'updater_language.txt'
$BackupRes    = Join-Path $Dev 'resource_backup'
$BackupScr    = Join-Path $Dev 'scripts_backup'
# Files written by the updater get this "last modified" date. Editing a file changes it,
# so edits can be spotted without keeping any list on disk.
$Stamp        = [datetime]::SpecifyKind([datetime]'2000-01-01', 'Utc')

# ---------------------------------------------------------------- UI helpers
function Say($Text, $Color = 'Gray') { Write-Host "  $Text" -ForegroundColor $Color }
function Ok($Text)   { Say "[ OK ] $Text" Green }
function Warn($Text) { Say "[ !! ] $Text" Yellow }
function Bad($Text)  { Say "[FAIL] $Text" Red }
function Step($Text) { Say "  ...  $Text" Cyan }

function Title($Text) {
    Clear-Host
    Write-Host ''
    Say $Text White
    Say ('-' * 60) DarkGray
}

function Confirm-Action($Question) {
    Write-Host ''
    return ((Read-Host "  $Question [y/N]").Trim() -match '^(y|yes)$')
}

# ---------------------------------------------------------------- File helpers
function Test-Exists($Path) { Test-Path -LiteralPath $Path }

function New-Folder($Path) { [void][IO.Directory]::CreateDirectory($Path) }

function Remove-Folder($Path) {
    if (Test-Exists $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

# Copies the CONTENTS of one folder into another (never nests folders by accident)
function Copy-Tree($Source, $Destination) {
    $base = (Get-Item -LiteralPath $Source -Force).FullName.TrimEnd('\','/')
    New-Folder $Destination
    foreach ($file in Get-ChildItem -LiteralPath $base -Recurse -File -Force) {
        $target = Join-Path $Destination $file.FullName.Substring($base.Length + 1)
        New-Folder (Split-Path $target -Parent)
        Copy-Item -LiteralPath $file.FullName -Destination $target -Force
    }
}

function New-TempFolder {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('budhud_' + [Guid]::NewGuid().ToString('N'))
    New-Folder $path
    return $path
}

# Safety copy taken before anything destructive
function Save-Snapshot($Reason) {
    $stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + "-$Reason"
    $snap  = Join-Path (Join-Path $Dev 'snapshots') $stamp
    foreach ($name in 'resource','scripts') {
        $src = Join-Path $Root $name
        if (Test-Exists $src) { Copy-Tree $src (Join-Path $snap $name) }
    }
    Ok "Safety copy saved to #dev/snapshots/$stamp"
}

# ---------------------------------------------------------------- Change records
# Hash of a file's contents. For text files, line-ending differences don't count.
function Get-ContentHash($Path) {
    if ([IO.Path]::GetExtension($Path) -notin '.res','.txt','.vdf','.cfg','.vmt') {
        return (Get-FileHash -LiteralPath $Path).Hash
    }
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::GetEncoding(28591))   # still honours a BOM
    $text = $text.Replace("`r", '').TrimEnd("`n")
    $sha = [Security.Cryptography.SHA256]::Create()
    return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))
}

# A record is "relative/path -> hash" for files this updater wrote. A file that no
# longer matches its record was changed by someone else.
# Relative paths (always with /) of every file under a folder
function Get-RelativeFiles($Base, $Folder) {
    $dir = Join-Path $Base $Folder
    if (-not (Test-Exists $dir)) { return }
    $full = (Get-Item -LiteralPath $Base -Force).FullName.TrimEnd('\','/')
    Get-ChildItem -LiteralPath $dir -Recurse -File -Force |
        ForEach-Object { $_.FullName.Substring($full.Length + 1).Replace('\','/') }
}

function Set-Stamp($Paths) {
    foreach ($path in $Paths) {
        $full = Join-Path $Root $path
        if (Test-Exists $full) { [IO.File]::SetLastWriteTimeUtc($full, $Stamp) }
    }
}

function Test-Stamped($FullPath) { [IO.File]::GetLastWriteTimeUtc($FullPath) -eq $Stamp }

# True if the updater has written any of these before (otherwise nothing can be told apart)
function Test-AnyStamped($Paths) {
    foreach ($path in $Paths) {
        $full = Join-Path $Root $path
        if ((Test-Exists $full) -and (Test-Stamped $full)) { return $true }
    }
    return $false
}

# 'same' = untouched since we wrote it, 'edited' = changed since, 'unknown' = can't tell
function Get-FileState($FullPath, $Tracked) {
    if (Test-Stamped $FullPath) { return 'same' }
    if ($Tracked) { return 'edited' }
    return 'unknown'
}

function Show-List($Heading, $Paths) {
    if (-not $Paths.Count) { return }
    Write-Host ''
    Warn "$Heading ($($Paths.Count)):"
    $Paths | Sort-Object | ForEach-Object { Say "       $_" White }
}

# Changes made to resource/scripts since the last compile
function Get-CompileEdits {
    $now = @(Get-RelativeFiles $Root 'resource') + @(Get-RelativeFiles $Root 'scripts')
    $now = @($now | Where-Object { $_ -notlike 'resource/chat_*.txt' })
    if (-not (Test-AnyStamped $now)) { return }
    $now | Where-Object { -not (Test-Stamped (Join-Path $Root $_)) }
}

function Test-Compiled { (Test-Exists $BackupRes) -and (Test-Exists $BackupScr) }

# ---------------------------------------------------------------- Checks
function Test-TF2Running {
    [bool](Get-Process -Name 'hl2','tf','tf_win64','hl2_linux','tf_linux64' -ErrorAction SilentlyContinue)
}

function Assert-Ready {
    if (Test-TF2Running) { throw 'Team Fortress 2 is running. Close it, then try again.' }
    if (-not ($TfDir -and (Test-Exists (Join-Path $TfDir 'tf2_misc_dir.vpk')))) {
        throw "This folder isn't inside Team Fortress 2/tf/custom. Current location: $Root"
    }
}

# ---------------------------------------------------------------- Installation check
function Show-Problem($Title, [string[]]$Explain, [string[]]$Fix) {
    Write-Host ''
    Write-Host "  [FAIL] $Title" -ForegroundColor Red
    foreach ($line in $Explain) { Say "       $line" Gray }
    Write-Host ''
    Say '       How to fix it:' Yellow
    for ($i = 0; $i -lt $Fix.Count; $i++) { Say "         $($i + 1). $($Fix[$i])" White }
    Write-Host ''
}

# Every TF2 install that Steam knows about
function Find-TF2Installs {
    $steam = @()
    if ($OnWindows) {
        $key = Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
        if ($key.SteamPath) { $steam += $key.SteamPath }
    }
    else {
        $steam += "$HOME/.local/share/Steam", "$HOME/.steam/steam",
                  "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam"
    }
    $libraries = @()
    foreach ($dir in $steam) {
        $libraries += $dir
        $list = Join-Path $dir 'steamapps/libraryfolders.vdf'
        if (Test-Exists $list) {
            foreach ($line in Get-Content -LiteralPath $list -Encoding UTF8) {
                if ($line -match '^\s*"path"\s+"(.+)"') { $libraries += $Matches[1].Replace('\\', '\') }
            }
        }
    }
    $found = foreach ($library in $libraries) {
        $tf = Join-Path $library 'steamapps/common/Team Fortress 2/tf'
        if (Test-Path -LiteralPath (Join-Path $tf 'gameinfo.txt') -ErrorAction SilentlyContinue) { Resolve-RealPath $tf }
    }
    $found | Sort-Object -Unique        # not case-sensitive, which suits Windows
}

function Resolve-RealPath($Path) {
    if ($OnWindows) { return [IO.Path]::GetFullPath($Path).TrimEnd('\') }
    return "$(& readlink -f -- $Path)"  # Steam uses symlinks on Linux
}

# Other things in tf/custom that could replace the same files as budhud
function Find-OtherHuds($CustomDir) {
    foreach ($item in Get-ChildItem -LiteralPath $CustomDir -Force) {
        if ($item.FullName -eq $Root) { continue }
        if ($item.PSIsContainer) {
            $has = @('info.vdf', 'resource', 'scripts' | Where-Object { Test-Exists (Join-Path $item.FullName $_) })
            if ($has) { @{ Item = $item; Label = "Folder '$($item.Name)'  (contains: $($has -join ', '))" } }
        }
        elseif ($item.Extension -eq '.vpk') {
            try {
                $files = (Get-VpkIndex $item.FullName).Files.Keys
                if ($files | Where-Object { $_ -eq 'info.vdf' -or $_ -like 'resource/*' -or $_ -like 'scripts/*' }) {
                    @{ Item = $item; Label = "File '$($item.Name)'  (a packed mod with HUD-related files)" }
                }
            }
            catch { }                   # unreadable or split-part VPK: not something we can judge
        }
    }
}

# Moves (never deletes) clashing items into tf/custom_disabled, which TF2 does not load
function Move-ToDisabled($Others) {
    Write-Host ''
    Say 'I can move these out of the way for you. Nothing gets deleted.' Cyan
    if (Test-TF2Running) { Warn 'Close TF2 first, then run this check again.'; return }
    $disabled = Join-Path $TfDir 'custom_disabled'
    foreach ($other in $Others) {
        $item = $other.Item
        if (-not (Confirm-Action "Move $($other.Label) to custom_disabled?")) { continue }
        try {
            New-Folder $disabled
            $files = @($item)
            if ($item.Name -match '^(.*)_dir\.vpk$') {      # packed mods split into parts move together
                $part = '^' + [regex]::Escape($Matches[1]) + '_\d{3}\.vpk$'
                $files += @(Get-ChildItem -LiteralPath $item.DirectoryName -File | Where-Object { $_.Name -match $part })
            }
            # Never overwrite something that was disabled earlier
            $target = $disabled
            if ($files | Where-Object { Test-Exists (Join-Path $disabled $_.Name) }) {
                $target = Join-Path $disabled (Get-Date -Format 'yyyyMMdd-HHmmss')
                New-Folder $target
            }
            foreach ($file in $files) { Move-Item -LiteralPath $file.FullName -Destination (Join-Path $target $file.Name) }
            Ok "Moved to $target"
            Say '       To bring it back, drag it into the custom folder again.'
        }
        catch { Bad "Could not move $($item.Name): $($_.Exception.Message)" }
    }
}

function Invoke-Check {
    Title 'Check installation (nothing changes unless you say yes)'
    Say "Your HUD folder: $Root" Cyan
    $script:problems = 0
    $others = @()
    $needsRepair = $false
    $customDir = Split-Path $Root -Parent
    $inPlace = (Split-Path $customDir -Leaf) -eq 'custom' -and (Test-Exists (Join-Path $TfDir 'gameinfo.txt'))

    # 1. Location
    if ($inPlace) { Ok 'HUD is in the right place (tf/custom)' }
    else {
        $script:problems++
        $fix = @('Close TF2.',
                 "In Steam, right-click Team Fortress 2 > Manage > Browse local files.",
                 'Open the tf folder, then custom (create "custom" if it is not there).',
                 "Move your budhud folder there, so you get  tf/custom/$(Split-Path $Root -Leaf)/info.vdf")
        # Is it inside 'custom', just buried in one or more extra folders?
        $extra = @()
        $walk = $customDir
        while ($walk -and (Split-Path $walk -Leaf) -ne 'custom') {
            $extra = @(Split-Path $walk -Leaf) + $extra
            $walk = Split-Path $walk -Parent
        }
        if ($walk -and $extra) {
            $hud = Split-Path $Root -Leaf
            Show-Problem 'Your HUD is buried inside an extra folder' @(
                "TF2 only looks ONE folder deep inside 'custom'. It opens '$($extra[0])',",
                'does not find the HUD files directly in it, and never looks further in.',
                '',
                "What you have:   custom / $($extra -join ' / ') / $hud / info.vdf",
                "What TF2 needs:  custom / $hud / info.vdf") @(
                'Close TF2.',
                "Open your '$($extra[-1])' folder (this check can open it for you below).",
                "Drag '$hud' from there into your 'custom' folder.",
                "If '$($extra[0])' is now empty, delete it.")
        }
        else {
            Show-Problem 'HUD is in the wrong place' 'TF2 only loads HUDs from tf/custom, so you get the default HUD.' $fix
        }
    }

    # 2. A second copy nested inside this one
    $nested = @(Get-ChildItem -LiteralPath $Root -Directory -Force | Where-Object { Test-Exists (Join-Path $_.FullName 'info.vdf') })
    foreach ($folder in $nested) {
        $script:problems++
        Show-Problem "There is a second HUD inside this one: $($folder.Name)" 'This usually comes from extracting a zip twice over.' @(
            "If it is a newer copy, move it out into tf/custom and use it instead.",
            "Otherwise delete the inner folder '$($folder.Name)'.")
    }

    # 3. Required files
    $missing = @('info.vdf','_budhud','_tf2hud','#customization','materials','resource','scripts' |
                 Where-Object { -not (Test-Exists (Join-Path $Root $_)) })
    if ($missing) {
        $script:problems++
        $needsRepair = $true
        Show-Problem "Missing: $($missing -join ', ')" 'The HUD will look broken or partly default, or the game may crash.' @(
            'Go back to the main menu and choose 2 (Update or repair budhud).',
            'Make sure you copied the WHOLE budhud folder, not only _budhud.')
    }
    else { Ok 'All required files and folders are present' }

    # 4. info.vdf version
    $info = Join-Path $Root 'info.vdf'
    if (Test-Exists $info) {
        if ((Get-Content -LiteralPath $info -Raw) -match '"ui_version"\s+"3"') { Ok 'info.vdf has the expected HUD version' }
        else {
            $script:problems++
            $needsRepair = $true
            Show-Problem 'info.vdf has an unexpected ui_version' 'TF2 may ignore the HUD (for example, only the menu background changes).' @(
                'Choose 2 (Update or repair budhud) from the main menu.')
        }
    }

    # 5. Other HUDs
    if ($inPlace) {
        $others = @(Find-OtherHuds $customDir)
        if ($others) {
            $script:problems++
            $explain = @("Found in:  $customDir", '') + @($others | ForEach-Object { "  - $($_.Label)" }) + @(
                '',
                'These can replace the same files as budhud, which may break parts of your HUD.')
            Show-Problem "Something else in 'custom' could clash with budhud" $explain @(
                'Close TF2.',
                "Move the items listed above OUT of 'custom' (the Desktop is fine).",
                "Leave '$(Split-Path $Root -Leaf)' where it is: that is the HUD you are checking.",
                'Start TF2 again.')
        }
        else { Ok 'No other HUDs in tf/custom' }
    }

    # 6. More than one TF2 install
    $installs = @(Find-TF2Installs)
    if (-not $installs) { Warn 'Could not ask Steam where TF2 is installed, so that check was skipped.' }
    elseif ($inPlace -and $installs -notcontains (Resolve-RealPath $TfDir)) {
        $script:problems++
        Show-Problem 'Steam does not launch TF2 from this folder' 'This HUD is in a different copy of the game from the one you play.' @(
            "Move your budhud folder into:  $(Join-Path $installs[0] 'custom')")
    }
    elseif ($installs.Count -gt 1) {
        Warn 'Steam has more than one TF2 folder. This HUD is in one of them:'
        $installs | ForEach-Object { Say "         $_" White }
        Say '       If the HUD does not show, check which one Steam opens with "Browse local files".'
    }
    else { Ok 'Only one TF2 install found' }

    # Helpful notes
    if (Test-TF2Running) { Warn 'TF2 is open. Fully close and reopen it after fixing anything.' }
    if (Test-Compiled) { Warn 'HUD is compiled: after changing customizations, run Compile HUD again.' }

    Write-Host ''
    if ($script:problems -eq 0) {
        Say 'No common problems found.' Green
        Say "If something still looks wrong, restart TF2, then ask on Discord: $Discord"
    }
    else {
        Say "$($script:problems) problem(s) found. Fix them from the top down, then run this check again." Yellow
        Say "Need help? $Discord"
        if ($others) { Move-ToDisabled $others }
        if ($OnWindows -and (Confirm-Action 'Open the folder that contains your HUD now?')) { Invoke-Item -LiteralPath $customDir }
        if ($needsRepair -and $inPlace -and (Confirm-Action 'Run "Update or repair" now to restore the HUD files?')) { Invoke-Update }
    }
}

# ---------------------------------------------------------------- VPK reader (replaces vpk.exe)
function Get-VpkIndex($VpkPath) {
    $reader = New-Object IO.BinaryReader ([IO.File]::OpenRead($VpkPath))
    try {
        if ($reader.ReadUInt32() -ne 0x55AA1234) { throw "Not a VPK file: $VpkPath" }
        $version  = $reader.ReadUInt32()
        $treeSize = $reader.ReadUInt32()
        $header   = 12
        if ($version -eq 2) { $header = 28; [void]$reader.ReadBytes(16) }
        $tree = $reader.ReadBytes($treeSize)       # the whole file list in one read
    }
    finally { $reader.Dispose() }

    $utf8 = [Text.Encoding]::UTF8
    $zero = [byte]0
    $pos  = 0
    $index = @{}                                   # case-insensitive keys
    # The list is nested: extension > folder > file name, each ending with a zero byte
    while ($true) {
        $end = [Array]::IndexOf($tree, $zero, $pos)
        $ext = $utf8.GetString($tree, $pos, $end - $pos); $pos = $end + 1
        if (-not $ext) { break }
        while ($true) {
            $end = [Array]::IndexOf($tree, $zero, $pos)
            $dir = $utf8.GetString($tree, $pos, $end - $pos); $pos = $end + 1
            if (-not $dir) { break }
            while ($true) {
                $end = [Array]::IndexOf($tree, $zero, $pos)
                $name = $utf8.GetString($tree, $pos, $end - $pos); $pos = $end + 1
                if (-not $name) { break }
                $path = "$name.$ext"
                if ($dir -ne ' ') { $path = "$dir/$path" }
                # 18 bytes of details (CRC, preload size, archive, offset, length, end mark)
                $index[$path] = @{ Path = $path; At = $pos }
                $pos += 18 + [BitConverter]::ToUInt16($tree, $pos + 4)
            }
        }
    }
    return @{ Path = $VpkPath; DataStart = [long]($header + $treeSize); Files = $index; Tree = $tree }
}

function Export-VpkFile($Vpk, $Name, $Destination) {
    $entry = $Vpk.Files[$Name]
    if (-not $entry) { throw "$Name was not found in $($Vpk.Path)" }
    $at = $entry.At
    $preload = [BitConverter]::ToUInt16($Vpk.Tree, $at + 4)
    $archive = [BitConverter]::ToUInt16($Vpk.Tree, $at + 6)
    $offset  = [long][BitConverter]::ToUInt32($Vpk.Tree, $at + 8)
    $length  = [int][BitConverter]::ToUInt32($Vpk.Tree, $at + 12)
    $target = Join-Path $Destination $Name.ToLowerInvariant()    # budhud uses all-lowercase names
    New-Folder (Split-Path $target -Parent)
    $out = [IO.File]::Create($target)
    try {
        $out.Write($Vpk.Tree, $at + 18, $preload)
        if ($length -gt 0) {
            $source = $Vpk.Path
            if ($archive -eq 0x7FFF) { $offset += $Vpk.DataStart }
            else { $source = $Vpk.Path -replace '_dir\.vpk$', ('_{0:D3}.vpk' -f $archive) }
            $stream = [IO.File]::OpenRead($source)
            try {
                [void]$stream.Seek($offset, 'Begin')
                $buffer = New-Object byte[] $length
                $done = 0
                while ($done -lt $buffer.Length) {
                    $read = $stream.Read($buffer, $done, $buffer.Length - $done)
                    if ($read -le 0) { throw "Unexpected end of $source" }
                    $done += $read
                }
                $out.Write($buffer, 0, $buffer.Length)
            }
            finally { $stream.Dispose() }
        }
    }
    finally { $out.Dispose() }
}

# ---------------------------------------------------------------- Default HUD
function Disable-Conditionals($Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    # Latin-1 maps bytes 1:1, so files without a BOM come out byte-for-byte unchanged apart from the edit
    $encoding = [Text.Encoding]::GetEncoding(28591); $skip = 0
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { $encoding = [Text.Encoding]::Unicode; $skip = 2 }
    $text = $encoding.GetString($bytes, $skip, $bytes.Length - $skip)
    $text = $text -replace '\$OSX|\$X360|_minmode|_lodef|_hidef|if_', '$$_disabled_'
    $text = $text -replace '\r?\n', "`r`n"           # same line endings the old updater wrote
    if (-not $text.EndsWith("`n")) { $text += "`r`n" }
    $result = New-Object IO.MemoryStream
    $result.Write($bytes, 0, $skip)
    $body = $encoding.GetBytes($text)
    $result.Write($body, 0, $body.Length)
    [IO.File]::WriteAllBytes($Path, $result.ToArray())
}

function Invoke-DefaultHud {
    Title 'Refresh default HUD files (use after a TF2 update)'
    Assert-Ready
    if (-not (Confirm-Action 'Replace the _tf2hud folder with fresh files from your game?')) { return }
    $temp = New-TempFolder
    try {
        Step 'Reading game archives'
        $misc     = Get-VpkIndex (Join-Path $TfDir 'tf2_misc_dir.vpk')
        $platform = Get-VpkIndex (Join-Path $GameDir 'platform/platform_misc_dir.vpk')
        $hl2      = Get-VpkIndex (Join-Path $GameDir 'hl2/hl2_misc_dir.vpk')

        Step 'Extracting (this can take a minute)'
        foreach ($name in @($misc.Files.Keys | Where-Object { $_ -like 'resource/*' })) {
            Export-VpkFile $misc $misc.Files[$name].Path $temp
        }
        # These are not under resource/, so ask for them by name (lookup ignores case)
        foreach ($name in 'scripts/hudlayout.res','scripts/hudanimations_tf.txt','scripts/mod_textures.txt') {
            Export-VpkFile $misc $name $temp
        }
        Export-VpkFile $platform 'resource/sourceschemebase.res' $temp
        foreach ($name in 'resource/ui/basechat.res','resource/ui/econ/confirmdialog.res','resource/ui/econ/messageboxdialog.res') {
            Export-VpkFile $hl2 $name $temp
        }

        Step 'Adding files that are not in the game archives'
        $extras = @{}
        foreach ($f in 'vsh_hud','vsh_hud_hell','vsh_hud_maul','cp_powerhouse_event_hud','hudarenavscript') {
            $extras["$f.res"] = "resource/ui/$f.res"
        }
        $extras['tug_of_war_hud.res'] = 'resource/tug_of_war/tug_of_war_hud.res'
        foreach ($name in $extras.Keys) {
            $source = Join-Path $Dev $name
            if (-not (Test-Exists $source)) { Warn "#dev/$name is missing, skipped"; continue }
            $target = Join-Path $temp $extras[$name]
            New-Folder (Split-Path $target -Parent)
            Copy-Item -LiteralPath $source -Destination $target -Force
        }

        Step 'Removing console/minmode conditionals'
        Get-ChildItem -LiteralPath $temp -Recurse -File |
            Where-Object { $_.Extension -in '.res','.txt' } |
            ForEach-Object { Disable-Conditionals $_.FullName }

        # Before replacing anything, work out which of your changes would be lost
        $mine = @(Get-RelativeFiles $Root '_tf2hud')
        $chats = @($Untranslated | ForEach-Object { "resource/chat_$_.txt" })
        if (Test-Compiled) { $chats = @() }     # covered by the compile check below
        $tracked = Test-AnyStamped $mine
        $edited = @(); $unknown = @(); $fromGame = @()
        foreach ($path in $mine + $chats) {
            $full = Join-Path $Root $path
            if (-not (Test-Exists $full)) { continue }
            $new = if ($path -like '_tf2hud/*') { Join-Path $temp $path.Substring(8) } else { Join-Path $Root 'resource/chat_default.txt' }
            if ((Test-Exists $new) -and (Get-ContentHash $new) -eq (Get-ContentHash $full)) { continue }
            $state = Get-FileState $full $tracked
            if ($state -eq 'edited')  { $edited += $path }
            if ($state -eq 'unknown') { $unknown += $path }
            if ($state -eq 'same')    { $fromGame += $path }
        }
        if (Test-Compiled) { $edited += @(Get-CompileEdits) }
        Show-List 'Default files that have changed in the game' $fromGame
        Show-List 'Files you changed that would be replaced' $edited
        Show-List 'Files that differ, with no record of who changed them' $unknown
        if ($edited.Count -or $unknown.Count) {
            if (-not (Confirm-Action 'Continue? (copies are saved first)')) { return }
            $snap = Join-Path (Join-Path $Dev 'snapshots') ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-before-refresh')
            New-Folder $snap
            foreach ($name in '_tf2hud','resource','scripts') {
                if (Test-Exists (Join-Path $Root $name)) { Copy-Tree (Join-Path $Root $name) (Join-Path $snap $name) }
            }
            Ok 'Safety copy saved in #dev/snapshots'
        }

        # Only now, with everything built and checked, replace the old folder
        Remove-Folder (Join-Path $Root '_tf2hud')
        Copy-Tree $temp (Join-Path $Root '_tf2hud')

        $default = Join-Path $Root 'resource/chat_default.txt'
        if (Test-Exists $default) {
            foreach ($lang in $Untranslated) {
                Copy-Item -LiteralPath $default -Destination (Join-Path $Root "resource/chat_$lang.txt") -Force
            }
            Restore-Language
        }
        Set-Stamp (@(Get-RelativeFiles $Root '_tf2hud') + @($Untranslated | ForEach-Object { "resource/chat_$_.txt" }))
        Ok 'Default HUD files refreshed'
        if (Test-Compiled) { Warn 'Your HUD is compiled: run Compile HUD again to include the new files.' }
    }
    finally { Remove-Folder $temp }
}

# ---------------------------------------------------------------- Language
function Get-Language {
    if (Test-Exists $SettingsFile) { return (Get-Content -LiteralPath $SettingsFile -TotalCount 1) }
    return 'default'
}

function Restore-Language {
    $lang = Get-Language
    $source = Join-Path $Root "resource/chat_$lang.txt"
    if (Test-Exists $source) {
        Copy-Item -LiteralPath $source -Destination (Join-Path $Root 'resource/chat_english.txt') -Force
    }
}

function Invoke-SetLanguage {
    Title "Chat language (current: $(Get-Language))"
    Assert-Ready
    $choices = @('default') + $Translated
    for ($i = 0; $i -lt $choices.Count; $i++) { Say ('{0,3}. {1}' -f ($i + 1), $choices[$i]) White }
    Write-Host ''
    $answer = (Read-Host '  Number, or Enter to cancel').Trim()
    $number = 0
    if (-not $answer) { return }
    if (-not [int]::TryParse($answer, [ref]$number) -or $number -lt 1 -or $number -gt $choices.Count) {
        Bad 'That is not one of the numbers.'; return
    }
    $lang = $choices[$number - 1]
    if (-not (Test-Exists (Join-Path $Root "resource/chat_$lang.txt"))) { throw "resource/chat_$lang.txt is missing." }
    $english = Join-Path $Root 'resource/chat_english.txt'
    $current = Join-Path $Root "resource/chat_$(Get-Language).txt"
    if ((Test-Exists $english) -and (Test-Exists $current) -and -not (Test-Stamped $english) -and
        (Get-ContentHash $english) -ne (Get-ContentHash $current)) {
        Warn 'You edited resource/chat_english.txt. Changing language replaces it.'
        if (-not (Confirm-Action 'Continue? (a safety copy is taken first)')) { return }
        Save-Snapshot 'before-language'
    }
    New-Folder $Dev
    Set-Content -LiteralPath $SettingsFile -Value $lang
    Restore-Language
    Ok "Language set to $lang"
}

# ---------------------------------------------------------------- Compiler
function Restore-Originals {
    foreach ($pair in @(@($BackupRes,'resource'), @($BackupScr,'scripts'))) {
        $target = Join-Path $Root $pair[1]
        Remove-Folder $target
        Copy-Tree $pair[0] $target
    }
    Remove-Folder $BackupRes
    Remove-Folder $BackupScr
    Restore-Language
}

function Invoke-Revert {
    Title 'Undo HUD compile'
    Assert-Ready
    if (-not (Test-Compiled)) { Warn 'No compile backup found, so there is nothing to undo.'; return }
    Say 'resource and scripts go back to how they were before compiling.'
    Show-List 'Changes you made since compiling, which will be removed' @(Get-CompileEdits)
    if (-not (Confirm-Action 'Continue? (a safety copy is taken first)')) { return }
    Save-Snapshot 'before-undo'
    Restore-Originals
    Ok 'Compile undone'
}

function Invoke-Compile {
    Title 'Compile HUD (compiler by Lange)'
    Assert-Ready
    if (-not $OnWindows -and -not (Get-Command wine -ErrorAction SilentlyContinue)) {
        Warn 'The compiler is a Windows program. Install Wine to try it here (untested).'; return
    }
    foreach ($name in '_budhud','_tf2hud','resource','scripts') {
        if (-not (Test-Exists (Join-Path $Root $name))) { throw "Required folder '$name' is missing." }
    }

    $exe = Join-Path $Root 'budhud-compiler.exe'
    if (-not (Test-Exists $exe)) {
        Say 'The compiler (about 62 MB) is not here yet.'
        if (-not (Confirm-Action 'Download it from GitHub?')) { return }
        Step 'Downloading'
        $part = "$exe.part"                      # so a broken download is never mistaken for the real one
        Invoke-WebRequest -Uri $CompilerUrl -OutFile $part -UseBasicParsing
        Move-Item -LiteralPath $part -Destination $exe -Force
    }

    if (Test-Compiled) {
        $edits = @(Get-CompileEdits)
        Show-List 'Changes you made since compiling, which will not carry over' $edits
        if (-not (Confirm-Action 'Recompile? (a safety copy is taken first)')) { return }
    }
    elseif (-not (Confirm-Action 'Compile now? (the originals are backed up first)')) { return }

    $omit = Confirm-Action 'Omit missing #base files? Say No if you add quick customizations later'
    Save-Snapshot 'before-compile'

    $firstCompile = -not (Test-Compiled)
    if ($firstCompile) {
        Remove-Folder $BackupRes; Remove-Folder $BackupScr     # clear half-made backups
        Copy-Tree (Join-Path $Root 'resource') $BackupRes
        Copy-Tree (Join-Path $Root 'scripts')  $BackupScr
    }

    $temp = New-TempFolder
    $success = $false
    try {
        Copy-Tree (Join-Path $Root 'resource') (Join-Path $temp 'resource')
        Copy-Tree (Join-Path $Root 'scripts')  (Join-Path $temp 'scripts')
        foreach ($name in 'resource','scripts','resource_backup','scripts_backup') { Remove-Folder (Join-Path $Root $name) }
        Copy-Tree $BackupRes (Join-Path $Root 'resource_backup')
        Copy-Tree $BackupScr (Join-Path $Root 'scripts_backup')

        $options = @('-s')
        if ($omit) { $options += '-m' }
        $options += '-i','resource_backup','scripts_backup','-o','resource','scripts'
        Step 'Compiling'
        Push-Location -LiteralPath $Root
        try {
            if ($OnWindows) { & $exe @options } else { & wine $exe @options }
            if ($LASTEXITCODE -ne 0) { throw "The compiler failed (exit code $LASTEXITCODE)." }
        }
        finally { Pop-Location }
        Restore-Language
        New-Folder $Dev
        Set-Stamp (@(Get-RelativeFiles $Root 'resource') + @(Get-RelativeFiles $Root 'scripts'))
        $success = $true
        Ok 'Compile complete'
    }
    finally {
        if (-not $success) {                    # put everything back the way it was
            foreach ($name in 'resource','scripts') {
                $saved = Join-Path $temp $name
                if (Test-Exists $saved) {
                    Remove-Folder (Join-Path $Root $name)
                    Copy-Tree $saved (Join-Path $Root $name)
                }
            }
            if ($firstCompile) { Remove-Folder $BackupRes; Remove-Folder $BackupScr }
            Warn 'Nothing was changed.'
        }
        Remove-Folder (Join-Path $Root 'resource_backup')
        Remove-Folder (Join-Path $Root 'scripts_backup')
        Remove-Folder $temp
    }
}

# ---------------------------------------------------------------- Update from GitHub
function Invoke-Update {
    Title 'Update budhud from GitHub'
    Assert-Ready
    Warn 'Files you edited that ship with budhud will be replaced.'
    Say '       Files you added (such as #users/custom) are left alone.'
    if (Test-Compiled) { Warn 'Your compile will be undone first. Compile again afterwards.' }
    if (-not (Confirm-Action 'Download and install the latest version?')) { return }

    $temp = New-TempFolder
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $zip = Join-Path $temp 'budhud.zip'
        Step 'Downloading'
        Invoke-WebRequest -Uri $RepoZip -OutFile $zip -UseBasicParsing
        Step 'Unpacking'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $unpacked = Join-Path $temp 'unpacked'
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $unpacked)
        $source = (Get-ChildItem -LiteralPath $unpacked -Directory | Select-Object -First 1).FullName
        if (-not ($source -and (Test-Exists (Join-Path $source 'info.vdf')))) { throw 'The download does not look like budhud.' }

        # Compare everything BEFORE changing anything
        $incoming = @(Get-RelativeFiles $source '')
        $tracked = Test-AnyStamped $incoming
        $edited = @(); $unknown = @(); $replace = @{}
        foreach ($path in $incoming) {
            $local = Join-Path $Root $path
            # When compiled, your pre-compile originals are the files to compare
            if ((Test-Compiled) -and $path -notlike 'resource/chat_*' -and $path -match '^(resource|scripts)/(.*)$') {
                $local = Join-Path (Join-Path $Dev "$($Matches[1])_backup") $Matches[2]
            }
            if (-not (Test-Exists $local)) { continue }
            if ((Get-ContentHash $local) -eq (Get-ContentHash (Join-Path $source $path))) { continue }
            $replace[$path] = $local
            $state = Get-FileState $local $tracked
            if ($state -eq 'edited')  { $edited += $path }
            if ($state -eq 'unknown') { $unknown += $path }
        }
        $compileEdits = @(if (Test-Compiled) { Get-CompileEdits })

        Show-List 'budhud files you edited, which will be replaced' $edited
        Show-List 'Files that differ, with no record of who changed them' $unknown
        Show-List 'Changes you made since compiling, which will be removed' $compileEdits
        if ($edited.Count -or $unknown.Count -or $compileEdits.Count) {
            if (-not (Confirm-Action 'Install anyway? (copies are saved first)')) { return }
        }

        $snap = Join-Path (Join-Path $Dev 'snapshots') ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-before-update')
        foreach ($path in $replace.Keys) {
            $keep = Join-Path $snap $path
            New-Folder (Split-Path $keep -Parent)
            Copy-Item -LiteralPath $replace[$path] -Destination $keep -Force
        }
        if (Test-Compiled) { Save-Snapshot 'before-update-compiled'; Restore-Originals }

        Step 'Installing'
        $oldUpdater = (Get-FileHash -LiteralPath $PSCommandPath).Hash
        Copy-Tree $source $Root
        Restore-Language
        Set-Stamp $incoming
        Ok 'budhud is up to date'
        if ((Get-FileHash -LiteralPath $PSCommandPath).Hash -ne $oldUpdater) {
            Warn 'The updater was updated too. Close this window and open it again.'
        }
        if ($replace.Count) { Say "$($replace.Count) replaced file(s) were saved in #dev/snapshots." }
    }
    finally { Remove-Folder $temp }
}

# ---------------------------------------------------------------- Main menu
function Show-Menu {
    Title 'budhud Updater'
    if (Test-TF2Running) { Warn 'TF2 is running: close it before making changes' } else { Ok 'TF2 is closed' }
    $compiled = if (Test-Compiled) { 'yes' } else { 'no' }
    Say "Compiled: $compiled    Language: $(Get-Language)"
    Write-Host ''
    Say '1  Check installation        (asks before fixing)' White
    Say '2  Update or repair budhud   (latest files from GitHub)' White
    Say '3  Refresh default HUD files (after a TF2 update)' White
    Say '4  Chat language' White
    Say '5  Compile HUD' White
    Say '6  Undo compile' White
    Say 'Q  Quit' White
    Write-Host ''
}

while ($true) {
    Show-Menu
    $choice = "$(Read-Host '  Choose')".Trim().ToLower()
    if ($choice -eq 'q') { break }
    if ($choice -notmatch '^[1-6]$') { continue }
    try {
        switch ($choice) {
            '1'     { Invoke-Check }
            '2'     { Invoke-Update }
            '3'     { Invoke-DefaultHud }
            '4'     { Invoke-SetLanguage }
            '5'     { Invoke-Compile }
            '6'     { Invoke-Revert }
        }
    }
    catch { Write-Host ''; Bad $_.Exception.Message }
    Write-Host ''
    [void](Read-Host '  Press Enter to return to the menu')
}
