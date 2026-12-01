# Automatic updates of the program files from the releases of the project on GitHub
# (config\updates.json). At most every "checkHours" hours, unzensiert asks GitHub for the
# newest release; if it is newer than the file VERSION and signed with a release key of this
# program (lib\Signature.ps1: release.json names the commit, its tree and the SHA-256 of the
# ZIP), the program folder is brought to it: with git (fetch the tag, check that it is the
# signed commit, check it out) or as the signed ZIP laid over the folder, where
# config\machine.json stays. Then the llama.cpp build of the new version is installed.
# Work in progress on main never arrives, and copies someone works on (a full git clone that
# is not on a release) are never touched. /update and unzensiert --update force it: also when
# the automatic updates are off, and over files of the program changed by hand (a copy of them
# is kept). Needs lib\Config.ps1, lib\Git.ps1, lib\AgentApi.ps1 (JSON), lib\Download.ps1 and
# lib\Signature.ps1. Keep this file ASCII-only. Description: docs\setup.md.

function Get-ProgramVersion {
    $file = Join-Path $script:ProjectRoot 'VERSION'
    if (-not (Test-Path $file)) { return '0.0.0' }
    return ([System.IO.File]::ReadAllText($file)).Trim()
}

function ConvertTo-ProgramVersion([string]$Text) {
    # "v1.2.3" or "1.2.3" as [version]; $null if it is none.
    $v = $null
    if ([version]::TryParse(([string]$Text).Trim().TrimStart('v', 'V'), [ref]$v)) { return $v }
    return $null
}

function Test-NewerVersion([string]$Candidate, [string]$Current) {
    $a = ConvertTo-ProgramVersion $Candidate
    $b = ConvertTo-ProgramVersion $Current
    if (-not $a -or -not $b) { return $false }
    return ($a -gt $b)
}

function Get-UpdateConfig {
    return (Read-Config 'updates')
}

function Set-UpdatesEnabled([bool]$Enabled) {
    # unzensiert --updates on|off: noted for this machine in config\machine.json.
    Set-MachineValue 'updates' 'enabled' $Enabled
}

function ConvertFrom-ReleaseInfo($Release, [string]$Repository) {
    # The parts of a GitHub release that count: @{ tag; version; url; assets } (assets: file
    # name -> @{ url; size }), or $null for a draft, a pre-release or a tag that is no version.
    # Whether it may be installed decides its signature (Get-ReleaseStatement).
    $tag = [string](Get-DictValue $Release 'tag_name')
    if (-not $tag -or (Get-DictValue $Release 'draft') -or (Get-DictValue $Release 'prerelease')) { return $null }
    if ($tag -notmatch '^v\d+\.\d+\.\d+$') { return $null }
    $assets = @{}
    # through a variable: @(Get-DictValue ...) would make the list one element of a list
    $list = Get-DictValue $Release 'assets'
    foreach ($a in @($list)) {
        $name = [string](Get-DictValue $a 'name')
        $url = [string](Get-DictValue $a 'browser_download_url')
        if ($name -and $url -match '^https://') { $assets[$name] = @{ url = $url; size = [long](Get-DictValue $a 'size') } }
    }
    return @{ tag = $tag; version = $tag.Substring(1); url = [string](Get-DictValue $Release 'html_url'); assets = $assets; assetBase = '' }
}

function ConvertFrom-ReleasePageAddress([string]$Location, [string]$Repository) {
    # The address github.com/<repository>/releases/latest sends on to (.../releases/tag/v1.2.3)
    # as a release like ConvertFrom-ReleaseInfo; its files are at the fixed addresses of
    # GitHub (.../releases/download/<tag>/<name>). $null if the address names no release.
    $m = [regex]::Match([string]$Location, '^https://github\.com/([^/]+/[^/]+)/releases/tag/(v\d+\.\d+\.\d+)$')
    if (-not $m.Success -or $m.Groups[1].Value -ne $Repository) { return $null }
    $tag = $m.Groups[2].Value
    $base = "https://github.com/$Repository/releases/download/$tag"
    $assets = @{}
    foreach ($name in @('release.json', 'release.json.sig')) { $assets[$name] = @{ url = "$base/$name"; size = 0 } }
    return @{ tag = $tag; version = $tag.Substring(1); url = "https://github.com/$Repository/releases/tag/$tag"; assets = $assets; assetBase = $base }
}

function Get-ReleaseAsset($Release, [string]$Name, [long]$Size = 0) {
    # A file of the release as @{ url; size }, $null if it has none. A release read from the
    # page of GitHub (no list of files) has every file at its fixed address.
    $asset = $Release.assets[$Name]
    if ($asset) { return $asset }
    if ($Release.assetBase -and $Name -match '^[A-Za-z0-9._-]+$') { return @{ url = "$($Release.assetBase)/$Name"; size = $Size } }
    return $null
}

function Get-WebProblem($ErrorRecord) {
    # What went wrong with a request, in a few words: the status of GitHub or the error of the
    # connection (timeout, name not found, proxy).
    $e = $ErrorRecord.Exception
    if ($e.InnerException) { $e = $e.InnerException }
    $text = [string]$e.Message
    if ($e -is [System.Net.WebException] -and $e.Response) {
        try {
            if ([string]$e.Response.Headers['X-RateLimit-Remaining'] -eq '0') { $text += ' - the limit of 60 questions an hour for this network address is used up' }
        } catch {}
    }
    return $text
}

$script:UpdateCheckProblem = ''

function Get-LatestRelease($Cfg, [int]$TimeoutSeconds = 0) {
    # The newest published release, $null if there is none or GitHub does not answer in time;
    # then $script:UpdateCheckProblem says why. First the API of GitHub; when it gives no answer
    # (it takes 60 questions an hour per network address, a school or a proxy may block it),
    # the page of the newest release on github.com, whose address names the tag.
    if ($TimeoutSeconds -le 0) { $TimeoutSeconds = [int]$Cfg.timeoutSeconds }
    $repository = [string]$Cfg.repository
    $script:UpdateCheckProblem = ''
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $problems = @()
    try {
        $request = [System.Net.HttpWebRequest]::Create("https://api.github.com/repos/$repository/releases/latest")
        $request.UserAgent = 'unzensiert-update-check'
        $request.Accept = 'application/vnd.github+json'
        $request.Timeout = $TimeoutSeconds * 1000
        $request.ReadWriteTimeout = $TimeoutSeconds * 1000
        $response = $request.GetResponse()
        try {
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $release = ConvertFrom-AgentJson $reader.ReadToEnd()
        } finally { $response.Close() }
        $info = ConvertFrom-ReleaseInfo $release $repository
        if ($info) { return $info }
        $problems += 'api.github.com: the newest release is no version vX.Y.Z'
    } catch {
        $problems += "api.github.com: $(Get-WebProblem $_)"
    }
    try {
        $request = [System.Net.HttpWebRequest]::Create("https://github.com/$repository/releases/latest")
        $request.Method = 'HEAD'
        $request.AllowAutoRedirect = $false
        $request.UserAgent = 'unzensiert-update-check'
        $request.Timeout = $TimeoutSeconds * 1000
        $request.ReadWriteTimeout = $TimeoutSeconds * 1000
        $response = $request.GetResponse()
        try { $location = [string]$response.Headers['Location'] } finally { $response.Close() }
        $info = ConvertFrom-ReleasePageAddress $location $repository
        if ($info) { return $info }
        $problems += "github.com: no release named (sent on to '$location')"
    } catch {
        $problems += "github.com: $(Get-WebProblem $_)"
    }
    $script:UpdateCheckProblem = $problems -join '; '
    return $null
}

function Get-InstallKind {
    # git: a copy made with git; zip: unpacked from a ZIP (the installer without git). A copy
    # of the installer made with git (shallow) on a computer that has no git any more is
    # brought up to date like a ZIP.
    $dotGit = Join-Path $script:ProjectRoot '.git'
    if (-not (Test-Path $dotGit)) { return 'zip' }
    if (-not (Get-GitExe) -and (Test-Path (Join-Path $dotGit 'shallow'))) { return 'zip' }
    return 'git'
}

function Invoke-ProgramGit([string[]]$Arguments) {
    # git in the program folder, also when the folder belongs to another account: an installer
    # started in a PowerShell "as administrator" leaves a folder of the Administrators group,
    # and git refuses it in a normal window ("dubious ownership"), so no update could ever run.
    # The exception (safe.directory) holds for this one call only, through the environment,
    # which git counts like its command line, and is written nowhere. It weakens nothing: the
    # scripts of this folder run here anyway, and the signature decides what is checked out.
    $set = @{ GIT_CONFIG_COUNT = [string]$env:GIT_CONFIG_COUNT }
    Add-GitConfig $set 'safe.directory' '*'
    $saved = @{}
    foreach ($k in @($set.Keys)) {
        $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
        [Environment]::SetEnvironmentVariable($k, [string]$set[$k], 'Process')
    }
    try { return (Invoke-Git $script:ProjectRoot $Arguments) }
    finally { foreach ($k in @($saved.Keys)) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') } }
}

function Get-UpdateBlocker([switch]$Force) {
    # Why this copy is not updated, '' if it may be. A git copy is updated only when it is a
    # copy of the installer (shallow) or sits on a release (detached at a tag); a development
    # clone is left alone, also with -Force. Files changed by hand stop the automatic update;
    # -Force (/update, unzensiert --update) takes a copy of the installer over them, and
    # Update-ProgramFiles keeps them.
    $cfg = Get-UpdateConfig
    if (-not $Force -and -not $cfg.enabled) { return 'automatic updates are switched off (unzensiert --updates on)' }
    if ((Get-InstallKind) -ne 'git') { return '' }
    if (-not (Get-GitExe)) { return 'git is not installed' }
    $changes = Invoke-ProgramGit @('status', '--porcelain', '--untracked-files=no')
    if ($changes.code -ne 0) { return 'git cannot read the program folder' }
    $shallow = ((Invoke-ProgramGit @('rev-parse', '--is-shallow-repository')).lines -join '').Trim() -eq 'true'
    $detached = (Invoke-ProgramGit @('symbolic-ref', '-q', 'HEAD')).code -ne 0
    $atTag = (Invoke-ProgramGit @('describe', '--tags', '--exact-match', 'HEAD')).code -eq 0
    if (-not $shallow -and -not ($detached -and $atTag)) { return 'this is a development copy (a git clone that is not on a release)' }
    if (@($changes.lines | Where-Object { "$_".Trim() }).Count -gt 0) {
        if ($Force -and $shallow) { return '' }
        if ($shallow) { return 'files of the program were changed by hand (/update or unzensiert --update installs it anyway and keeps a copy of them)' }
        return 'files of the program were changed by hand'
    }
    return ''
}

function Get-ReleaseStatement($Release) {
    # Downloads release.json and release.json.sig of a release and checks them
    # (lib\Signature.ps1). Returns the statement; throws why the release does not count.
    $json = Get-ReleaseAsset $Release 'release.json'
    $sig = Get-ReleaseAsset $Release 'release.json.sig'
    if (-not $json -or -not $sig) { throw 'it carries no signature (release.json)' }
    $tmp = Join-Path $env:TEMP "unzensiert-release-$PID"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        Save-HttpsFile $json.url (Join-Path $tmp 'release.json') 65536
        Save-HttpsFile $sig.url (Join-Path $tmp 'release.json.sig') 65536
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $tmp 'release.json'))
        $signature = [System.IO.File]::ReadAllText((Join-Path $tmp 'release.json.sig'))
        return (Confirm-ReleaseStatement $bytes $signature ([string](Get-UpdateConfig).repository) $Release.tag)
    } finally {
        Remove-Item -Recurse -Force -Path $tmp -ErrorAction SilentlyContinue
    }
}

function Save-ChangedProgramFiles {
    # Before a forced update of a git copy: the files of the program that differ from its
    # release go to <installRoot>\update-backup\<time>\, under their paths in the program
    # folder. Returns that folder, '' when no file was changed; throws when git cannot say.
    $r = Invoke-ProgramGit @('diff', '--name-only', '--no-renames', 'HEAD')
    if ($r.code -ne 0) { throw 'git cannot list the changed files' }
    $files = @($r.lines | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($files.Count -eq 0) { return '' }
    $target = Join-Path (Get-ServerConfig).installRoot ('update-backup\' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    foreach ($f in $files) {
        $from = Join-Path $script:ProjectRoot $f
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) { continue }
        $to = Join-Path $target $f
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
        Copy-Item -LiteralPath $from -Destination $to -Force
    }
    return $target
}

$script:UpdateBackup = ''

function Update-ProgramFiles($Release, $Statement, [switch]$Force) {
    # Brings the program folder to the release, as far as it is what the signed statement
    # names. Returns '' or what went wrong. -Force: files changed by hand in a git copy are
    # replaced too, after a copy of them ($script:UpdateBackup).
    $script:UpdateBackup = ''
    if ((Get-InstallKind) -eq 'git') {
        $r = Invoke-ProgramGit @('fetch', '--quiet', '--depth', '1', '--no-tags', 'origin', 'tag', $Release.tag)
        if ($r.code -ne 0) { return "git could not fetch $($Release.tag)" }
        $commit = ((Invoke-ProgramGit @('rev-parse', '--verify', '-q', "refs/tags/$($Release.tag)^{commit}")).lines -join '').Trim()
        if ($commit -cne $Statement.commit) { return "$($Release.tag) on GitHub ($commit) is not the signed commit $($Statement.commit)" }
        $tree = ((Invoke-ProgramGit @('rev-parse', '--verify', '-q', "$commit^{tree}")).lines -join '').Trim()
        if ($tree -cne $Statement.tree) { return "the files of $($Release.tag) are not the signed ones" }
        # the checked commit itself, not the name of the tag
        $checkout = @('checkout', '--quiet', '--detach')
        if ($Force) {
            try { $script:UpdateBackup = Save-ChangedProgramFiles } catch { return "$($_.Exception.Message); nothing was changed" }
            $checkout += '--force'
        }
        $r = Invoke-ProgramGit ($checkout + @($Statement.commit))
        if ($r.code -ne 0) { return "git could not switch to $($Release.tag)" }
        return ''
    }
    $asset = Get-ReleaseAsset $Release $Statement.zipName $Statement.zipSize
    if (-not $asset) { return "the release has no file $($Statement.zipName)" }
    $tmp = Join-Path $env:TEMP "unzensiert-update-$PID"
    $zip = "$tmp.zip"
    try {
        try { Save-HttpsFile $asset.url $zip ($Statement.zipSize + 1) } catch { return "$_" }
        if (-not (Test-FileDigest $zip $Statement.zipSize $Statement.zipSha256)) { return "the downloaded $($Statement.zipName) is not the signed file" }
        Expand-Archive -Path $zip -DestinationPath $tmp -Force
        $top = Get-ChildItem -Path $tmp -Directory | Select-Object -First 1
        if (-not $top -or -not (Test-Path (Join-Path $top.FullName 'scripts\unzensiert.ps1'))) { return 'the downloaded release has an unexpected layout' }
        # config\machine.json is not part of the ZIP and stays as it is
        try { Copy-Item -Path (Join-Path $top.FullName '*') -Destination $script:ProjectRoot -Recurse -Force -ErrorAction Stop }
        catch { return "not every file could be replaced ($($_.Exception.Message)); run the update again when no other window of Unzensiert is open" }
        return ''
    } finally {
        Remove-Item -Recurse -Force -Path $zip, $tmp -ErrorAction SilentlyContinue
    }
}

function Complete-ProgramUpdate([string]$BuildBefore) {
    # After new program files: the llama.cpp build the new version names (does nothing if it
    # is there), and a restart of the server when the build changed and no session uses it.
    # What they write on stderr becomes lines too; with 'Stop', Windows PowerShell 5.1 would
    # turn the first such line into an error.
    $ErrorActionPreference = 'Continue'
    $scripts = Join-Path $script:ProjectRoot 'scripts'
    & (Get-SystemProgram 'powershell') -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scripts 'Install-LlamaCpp.ps1') 2>&1 | ForEach-Object { "  $_" }
    $buildAfter = [string](Read-JsonFile (Join-Path $script:ConfigDir 'server.json')).build
    if ($buildAfter -ne $BuildBefore -and (Test-ServerUp) -and @(Get-OtherAgentSessions).Count -eq 0) {
        & (Get-SystemProgram 'powershell') -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scripts 'Restart-Server.ps1') 2>&1 | ForEach-Object { "  $_" }
    }
}

function Test-UpdateCheckDue($Cfg, [string]$StateFile) {
    # Whether the automatic check may ask GitHub now: after "checkHours" when GitHub answered
    # last time, after "retryMinutes" when it did not.
    if (-not (Test-Path $StateFile)) { return $true }
    try {
        $state = Read-JsonFile $StateFile
        $styles = [Globalization.DateTimeStyles]::RoundtripKind
        if ($state.PSObject.Properties['next'] -and [string]$state.next) {
            return ((Get-Date) -ge [datetime]::Parse([string]$state.next, [Globalization.CultureInfo]::InvariantCulture, $styles))
        }
        # written by an earlier version, without "next"
        $last = [datetime]::Parse([string]$state.checked, [Globalization.CultureInfo]::InvariantCulture, $styles)
        return (((Get-Date) - $last).TotalHours -ge [double]$Cfg.checkHours)
    } catch { return $true }
}

function Save-UpdateCheckState($Cfg, [string]$StateFile, $Release, [string]$Current) {
    # When the next automatic check is due: in "checkHours" after an answer of GitHub, in
    # "retryMinutes" without one (a computer that is offline at the start does not wait a day).
    $now = Get-Date
    $next = $now.AddHours([double]$Cfg.checkHours)
    $latest = ''
    if ($Release) { $latest = $Release.tag } else { $next = $now.AddMinutes([double]$Cfg.retryMinutes) }
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $StateFile) | Out-Null
        [System.IO.File]::WriteAllText($StateFile, (ConvertTo-AgentJson @{ checked = $now.ToString('o'); next = $next.ToString('o'); latest = $latest; current = $Current; problem = [string]$script:UpdateCheckProblem }))
    } catch {}
}

$script:ProgramUpdated = $false

function Invoke-UpdateCheck([switch]$Force) {
    # Checks for a newer release and installs it. Without -Force only if updates are on and
    # the check is due (Test-UpdateCheckDue); -Force (/update, unzensiert --update) checks now,
    # waits longer for GitHub, and installs also when the automatic updates are off or files of
    # the program were changed by hand (Get-UpdateBlocker). Returns the lines to show;
    # afterwards $script:ProgramUpdated says whether the files changed (the caller then starts
    # again).
    $script:ProgramUpdated = $false
    $cfg = Get-UpdateConfig
    $current = Get-ProgramVersion
    $stateFile = Join-Path (Get-ServerConfig).runDir 'update-check.json'
    if (-not $Force) {
        if (-not $cfg.enabled) { return }
        if (-not (Test-UpdateCheckDue $cfg $stateFile)) { return }
    }
    $timeout = [int]$cfg.timeoutSeconds
    if ($Force -and [int]$cfg.forceTimeoutSeconds -gt $timeout) { $timeout = [int]$cfg.forceTimeoutSeconds }
    $release = Get-LatestRelease $cfg $timeout
    Save-UpdateCheckState $cfg $stateFile $release $current
    $offNote = ''
    if (-not $cfg.enabled) { $offNote = 'unzensiert: automatic updates are off on this computer; unzensiert --updates on switches them on.' }
    if (-not $release) {
        if ($Force) { "unzensiert: GitHub named no release of $($cfg.repository): $script:UpdateCheckProblem." }
        return
    }
    if (-not (Test-NewerVersion $release.version $current)) {
        if ($Force) {
            "unzensiert: version $current is the newest."
            if ($offNote) { $offNote }
        }
        return
    }
    $blocker = Get-UpdateBlocker -Force:$Force
    if ($blocker) {
        "unzensiert: version $($release.version) is available ($($release.url)), but $blocker."
        return
    }
    $statement = $null
    try { $statement = Get-ReleaseStatement $release }
    catch {
        "unzensiert: version $($release.version) is available ($($release.url)), but it is not installed: $($_.Exception.Message)."
        return
    }
    "unzensiert: updating from $current to $($release.version) (signed with key $($statement.signer)) ..."
    $buildBefore = [string](Read-JsonFile (Join-Path $script:ConfigDir 'server.json')).build
    $problem = Update-ProgramFiles $release $statement -Force:$Force
    if ($problem) {
        "unzensiert: the update failed: $problem. The program stays at $current."
        return
    }
    if ($script:UpdateBackup) { "unzensiert: the files of the program you had changed are kept in $script:UpdateBackup" }
    Complete-ProgramUpdate $buildBefore
    "unzensiert: now at version $($release.version). Changes: $($release.url)"
    if ($offNote) { $offNote }
    elseif (-not $Force) { 'unzensiert: switch automatic updates off with: unzensiert --updates off' }
    $script:ProgramUpdated = $true
}
