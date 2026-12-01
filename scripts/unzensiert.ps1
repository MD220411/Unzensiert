# Unzensiert: the coding agent of this project. It works in the current folder with a local
# model of llama-server - reads and changes files, runs commands - and needs no cloud and no
# other program. The guard (config\guard.json) checks every tool call, the closing check
# ("stopCheck" in config\agent.json) runs the tests of the project before the model reports
# "done". Settings: config\unzensiert.json, config\agent.json. Description: docs\unzensiert.md.
#
#   unzensiert                            conversation at the terminal
#   unzensiert "task"                     the same, starting with this request
#   unzensiert -Model schnell             another model (short name or profile name)
#   unzensiert -p "question"              one request without a terminal, the answer as text
#   unzensiert -p --output-format json    ... as one JSON line (the benchmark reads it)
#   unzensiert -c | --continue            continue the last conversation in this folder
#   unzensiert --resume [id]              continue an earlier one (without id: choose)
#   unzensiert --permission-mode edits    ask, edits, plan or all (Claude Code's names work too)
#   unzensiert --allowedTools "Bash(python:*)" ...   allowed without a question
#   unzensiert --max-turns 30             at most this many rounds of tool calls
#   unzensiert --trust                    use instructions, check command and git programs of the
#                                         folder in this run without asking (docs\security.md)
#   unzensiert -OnExit keep               unload, stop or keep (default: "onExit" in agent.json)
#   unzensiert --version | --help
#   unzensiert --update                   install a new release now (inside: /update)
#   unzensiert --updates on|off           automatic updates on this machine
#
# No param() block on purpose, like claude-local: PowerShell would take -p and the flags of
# Claude Code as its own. ConvertFrom-AgentArgs (lib\AgentRepl.ps1) splits the arguments.

. "$PSScriptRoot\_common.ps1"
$opt = ConvertFrom-AgentArgs $args
$positional = @($opt.positional)
$unknown = @($opt.unknown)

# the closing check (scripts\hooks\Check-Stop.ps1) names the agent in its messages
$env:CLAUDE_LOCAL_AGENT = 'Unzensiert'

if ($opt.version) { "Unzensiert $(Get-ProgramVersion)"; exit 0 }
if ($opt.help) {
    # the lines of the header that list the calls
    (Get-Content -Path $PSCommandPath -TotalCount 22 | Select-Object -Skip 6 | ForEach-Object { $_ -replace '^#\s?', '' }) -join "`n"
    exit 0
}
if ($opt.updates) {
    if ($opt.updates -match '^(on|an|ein|true|1|yes|ja)$') { $on = $true }
    elseif ($opt.updates -match '^(off|aus|false|0|no|nein)$') { $on = $false }
    else { [Console]::Error.WriteLine("unzensiert: --updates takes on or off, not '$($opt.updates)'"); exit 1 }
    Set-UpdatesEnabled $on
    $state = 'off'
    if ($on) { $state = 'on' }
    "unzensiert: automatic updates are $state on this machine (config\machine.json)."
    exit 0
}
if ($opt.update) { Invoke-UpdateCheck -Force; exit 0 }
foreach ($u in $unknown) { [Console]::Error.WriteLine("unzensiert: unknown option $u is ignored (--help lists the options)") }

$agent = Get-AgentConfig
$cfg = Get-AgentSettings
$server = Get-ServerConfig

# piped input without -p: one request, like -p
if (-not $opt.print -and [Console]::IsInputRedirected) { $opt.print = $true }
$interactive = -not $opt.print -and -not [Console]::IsOutputRedirected

function Write-LaunchNote([string]$Text) {
    # Notes before the session: in a -p run to stderr, so stdout holds only the answer.
    if ($opt.print) { [Console]::Error.WriteLine("unzensiert: $Text") } else { "unzensiert: $Text" }
}

# a new release: install it and start again with the new files (once)
if ($interactive -and -not $env:UNZENSIERT_UPDATED) {
    Invoke-UpdateCheck
    if ($script:ProgramUpdated) {
        $env:UNZENSIERT_UPDATED = '1'
        & (Get-SystemProgram 'powershell') -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @args
        exit $LASTEXITCODE
    }
}

# install folder and program folder only for this account (lib\FolderRights.ps1); an update
# brings this to installations that had them open
foreach ($n in @(Protect-ProgramFolders)) { Write-LaunchNote $n }

$start = Resolve-StartModel $opt.model
if ($start.problem) { [Console]::Error.WriteLine("unzensiert: $($start.problem)"); exit 1 }
$model = $start.model

# the terminal in the look of the style (lib\AgentUi.ps1); nothing of it in a -p run
$savedEncoding = [Console]::OutputEncoding
if ($opt.print) { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) }
Initialize-AgentUi $interactive ([bool]$cfg.showThinking)

# saved conversations older than sessionKeepDays go, at most once a day (lib\AgentSession.ps1);
# before the session of this start makes its folder
$oldSessions = 0
try { $oldSessions = Remove-OldSessions } catch {}
if ($oldSessions -gt 0) { Write-LaunchNote (Get-UiText 'notes.oldSessions' $oldSessions ([int]$cfg.sessionKeepDays)) }

# what the folder brings along is only used after a yes (lib\Trust.ps1), and before that nothing
# of it is read or started
$cwd = (Get-Location -PSProvider FileSystem).ProviderPath
$session = New-AgentSession $cwd $model
$session.trustOnce = [bool]$opt.trust
if ($opt.trust) { Set-TrustOnce $cwd }
$trusted = Confirm-ProjectTrust $session
if ($trusted -eq 'quit') { Exit-AgentUi; [Console]::OutputEncoding = $savedEncoding; exit 0 }
# commands of the model as an account of their own, when this computer has the sandbox
# (lib\Sandbox.ps1); a sandbox that is set up but cannot be used is said
Initialize-SandboxSession $session
if (-not $session.sandbox -and @('off', 'notSetUp') -notcontains $session.sandboxWhy) { Write-LaunchNote (Get-UiText 'sandbox.off' (Get-SandboxWhyText $session)) }
if ($trusted -eq 'limited' -and -not $script:Ui.on) {
    $open = @((Get-FolderTrust $cwd).open | ForEach-Object { [string]$_.name }) -join ', '
    Write-LaunchNote (Get-UiText 'trust.note' $open)
}

if (-not (Test-ServerUp)) {
    # the llama.cpp build a new version names, when its download after the update failed
    if (-not (Test-Path (Get-ServerConfig).exe)) {
        Write-LaunchNote "llama.cpp $((Get-ServerConfig).build) is missing, installing it ..."
        & (Get-SystemProgram 'powershell') -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Install-LlamaCpp.ps1') | ForEach-Object { Write-LaunchNote "  $_" }
    }
    if ($script:Ui.on) { Write-UiNote (Get-UiText 'notes.serverStarting') 'warn' }
    else { Write-LaunchNote 'llama-server is not running, starting it ...' }
    foreach ($line in @(Start-Server)) { if ($line) { if ($script:Ui.on) { Write-UiNote ([string]$line) } else { Write-LaunchNote ([string]$line) } } }
}

# --- the session --------------------------------------------------------------------------
if ($opt.mode) {
    $mode = ConvertTo-PermissionMode $opt.mode
    if (-not $mode) { [Console]::Error.WriteLine("unzensiert: unknown permission mode '$($opt.mode)' (ask, edits, plan, all)"); [Console]::OutputEncoding = $savedEncoding; exit 1 }
    $session.mode = $mode
}
if (-not (ConvertTo-PermissionMode $session.mode)) { $session.mode = 'ask' }
$session.allowedTools = @($opt.allowed)
$session.maxTurns = $opt.maxTurns
Initialize-AgentSession $session

$continued = $null
if ($opt.continue) {
    $last = @(Get-SessionFiles $cwd) | Select-Object -First 1
    if ($last) { Import-AgentSession $session $last.file; $continued = $last.time }
    else { Write-LaunchNote 'there is no earlier conversation in this folder, starting a new one' }
} elseif ($null -ne $opt.resume) {
    $file = ''
    if ($opt.resume) {
        $file = Join-Path $session.folder "$($opt.resume).jsonl"
        if (-not (Test-Path $file)) { [Console]::Error.WriteLine("unzensiert: no conversation $($opt.resume) in this folder"); [Console]::OutputEncoding = $savedEncoding; exit 1 }
    } elseif ($interactive) {
        $file = Select-SessionFile $session ''
    }
    if ($file) { Import-AgentSession $session $file; $continued = (Get-Item $file).LastWriteTime }
}
if ($continued -and -not $script:Ui.on) { Write-LaunchNote "continuing the conversation of $($continued.ToString('yyyy-MM-dd HH:mm'))" }

# the models this run may have loaded: the start model and the ones of the picker
$pickerModels = @(@($agent.picker) | Where-Object { $_ -and (Test-ModelInstalled ([string]$_.model)) } | ForEach-Object { [string]$_.model })
$sessionModels = @(@($model) + $pickerModels | Select-Object -Unique)
if (-not $opt.onExit) { $opt.onExit = [string]$agent.onExit }
if (-not $opt.onExit) { $opt.onExit = 'keep' }
Register-AgentSession $model

if ($opt.print) {
    $prompt = ($positional -join ' ')
    if ([Console]::IsInputRedirected) {
        # the prompt from a pipe or file, read as UTF-8 like the other agents do
        $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
        $piped = $reader.ReadToEnd()
        if ($piped.Trim()) { $prompt = ($prompt + "`n`n" + $piped).Trim() }
    }
    $code = 1
    try {
        if (-not $prompt.Trim()) { [Console]::Error.WriteLine('unzensiert: -p needs a request, as argument or on stdin') }
        else { $code = Invoke-AgentPrint $session $prompt $opt.format }
    } finally {
        [Console]::Error.WriteLine("unzensiert: $(Complete-AgentSession $opt.onExit $sessionModels)")
        [Console]::OutputEncoding = $savedEncoding
    }
    exit $code
}

# --- at the terminal ------------------------------------------------------------------------
$sessionStart = Get-Date
Enter-LocalLook
if ($script:Ui.on) {
    # the welcome of the style: picture, facts of the session, a saying, the keys
    $info = Get-AgentUiInfo $session
    $info.serverUp = Test-ServerUp
    if ($continued) { $info.continued = Get-UiText 'welcome.continued' ($continued.ToString('MMM d, HH:mm', $script:StyleCulture)) (Get-UiCount ($session.messages.Count - 1) 'messages') }
    Write-UiWelcome $session $info
    if ($agent.gitCheck) {
        $note = Get-GitSafetyNote $cwd
        if ($note) { Write-UiNote $note 'warn' }
    }
    # from here on the status bar stands under the text (lib\AgentUiBar.ps1)
    Enable-UiBar $session
} else {
    $ctx = Get-SessionContextSize $session
    Get-LocalLookBanner $model $server.baseUrl ([int]($ctx * [double]$cfg.compactAt)) $ctx $pickerModels 'unzensiert'
    if ($agent.gitCheck -and $interactive) {
        $note = Get-GitSafetyNote $cwd
        if ($note) { "unzensiert: $note" }
    }
}
try {
    Start-AgentRepl $session ($positional -join ' ')
} finally {
    Remove-ForgottenSession $session
    # after /update the new version goes on at once: the models stay loaded, no farewell
    $restart = [bool]$session.restartAfterUpdate
    $onExit = $opt.onExit
    if ($restart) { $onExit = 'keep' }
    $closing = Complete-AgentSession $onExit $sessionModels
    if ($script:Ui.on) {
        if (-not $restart) { Write-UiFarewell $session $sessionStart $closing }
        Exit-AgentUi
    }
    [Console]::OutputEncoding = $savedEncoding
    Exit-LocalLook
    if (-not $script:Ui.on -and -not $restart) {
        Get-LocalLookFarewell $sessionStart
        "unzensiert: $closing"
    }
}
if ($restart) {
    # /update installed a new release: its files go on with this conversation (once)
    $env:UNZENSIERT_UPDATED = '1'
    $again = @(Get-UpdateRestartArguments $session $opt)
    & (Get-SystemProgram 'powershell') -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @again
    exit $LASTEXITCODE
}
exit 0
