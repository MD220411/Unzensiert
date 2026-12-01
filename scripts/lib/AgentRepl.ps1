# The two ways to use the agent Unzensiert: the conversation at the terminal (input line,
# commands with a slash, ! for a command of your own) and the one-shot run (-p) for scripts
# and the benchmark, with the result as text or as the JSON line Claude Code prints.
# Needs lib\AgentLoop.ps1 and the files it needs. Keep this file ASCII-only.
# Description: docs\unzensiert.md.

$script:InitPrompt = 'Look at this project and write the file AGENTS.md in the project folder with what a coding agent needs to know to work here: ' +
    'what the project is, how it is built and started, the exact commands for tests and checks, the layout of the folders, ' +
    'conventions of code and style that are not obvious, and what to be careful about. Keep it short (about 60 lines at most), concrete and correct; ' +
    'read the files instead of guessing. If AGENTS.md or CLAUDE.md exists already, improve that file instead.'

# The planner /gpu runs for the chosen cards (the tests put a script of their own here).
$script:PlannerScript = Join-Path $script:ProjectRoot 'scripts\Plan-Models.ps1'

# --- sessions -----------------------------------------------------------------------------------

function Initialize-AgentSession($Session) {
    # Puts a fresh system prompt in front: date, git state and project rules of today.
    Set-SessionSystemPrompt $Session (New-AgentSystemPrompt $Session)
}

function Reset-AgentSession($Session, [string]$File = '') {
    # Starts over in the same object (/clear), or with an earlier session (/resume). Model,
    # mode and the "always" answers stay.
    Remove-ForgottenSession $Session
    $fresh = New-AgentSession $Session.cwd $Session.model
    foreach ($k in 'mode', 'modeBeforePlan', 'allowed', 'allowedTools', 'showThinking', 'maxTurns', 'trustOnce', 'checkAnswer', 'guard', 'sandbox', 'sandboxWhy') { $fresh[$k] = $Session[$k] }
    foreach ($k in @($fresh.Keys)) { $Session[$k] = $fresh[$k] }
    Initialize-AgentSession $Session
    if ($File) { Import-AgentSession $Session $File }
    # the activity line shows the step in progress of the task list (none after /clear)
    if ($script:Ui.on) { Set-UiStep $Session.todos }
}

function Select-SessionFile($Session, [string]$Choice) {
    # An earlier session of this folder: by number from the list, or asked at the terminal.
    $files = @(Get-SessionFiles $Session.cwd | Where-Object { $_.file -ne $Session.file } | Select-Object -First 15)
    if ($files.Count -eq 0) { Write-UiNote (Get-UiText 'notes.noEarlier'); return '' }
    if (-not $Choice) {
        Show-UiSessionList $files
        $Choice = Read-UiLine (Get-UiText 'notes.chooseNumber')
    }
    $n = 0
    if ([int]::TryParse([string]$Choice, [ref]$n) -and $n -ge 1 -and $n -le $files.Count) { return $files[$n - 1].file }
    return ''
}

# --- input --------------------------------------------------------------------------------------

function ConvertTo-UserContent([string]$Text) {
    # The text of the user as a message; images inserted with Alt+V ("[image: path]") go
    # along as pictures, written again as PNG by Windows (lib\AgentTools.ps1).
    $found = [regex]::Matches($Text, '\[image: ([^\]]+)\]')
    if ($found.Count -eq 0) { return $Text }
    $parts = @(@{ type = 'text'; text = $Text })
    foreach ($m in $found) {
        $path = $m.Groups[1].Value.Trim()
        $ext = [System.IO.Path]::GetExtension($path).ToLower()
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or -not $script:ImageTypes.ContainsKey($ext)) { continue }
        try {
            $clean = ConvertTo-CleanImage ([System.IO.File]::ReadAllBytes($path))
            $parts += , @{ type = 'image_url'; image_url = @{ url = "data:$($clean.mime);base64,$($clean.data)" } }
        } catch {
            $parts += , @{ type = 'text'; text = "[image left out: $path cannot be shown: $($_.Exception.Message)]" }
        }
    }
    return , $parts
}

function Invoke-UserCommand($Session, [string]$Command) {
    # !command: runs a command of the user's own in the project folder; the model sees the
    # command and its output with the next request.
    if (-not $Command) { return }
    $kind = 'PowerShell'
    if ($Session.gitBash) { $kind = 'Bash' }
    $a = @{ command = $Command }
    Write-UiToolStart $kind $a $Session.cwd
    $result = Invoke-ToolShell $Session $kind $a { Test-UiStop } $true
    Write-UiToolResult $result $kind
    $Session.pending += "The user ran this command ($kind):`n$ $Command`n$($result.text)`n"
}

function Get-AgentCommands {
    # The commands in config\<pluginDir>\commands\*.md (/feature, /bugfix, /review), the
    # same files claude-local loads as plugin: name, description, hint and text.
    $commands = @{}
    $dir = Get-PluginDir
    if (-not $dir -or -not (Test-Path (Join-Path $dir 'commands'))) { return $commands }
    foreach ($f in Get-ChildItem -Path (Join-Path $dir 'commands') -Filter '*.md') {
        $text = [System.IO.File]::ReadAllText($f.FullName)
        $entry = @{ name = $f.BaseName; description = ''; hint = ''; body = $text.Trim() }
        $m = [regex]::Match($text, '(?s)^---\r?\n(.*?)\r?\n---\r?\n(.*)$')
        if ($m.Success) {
            $entry.body = $m.Groups[2].Value.Trim()
            foreach ($line in ($m.Groups[1].Value -split '\r?\n')) {
                if ($line -match '^description:\s*(.*)$') { $entry.description = $Matches[1].Trim() }
                elseif ($line -match '^argument-hint:\s*(.*)$') { $entry.hint = $Matches[1].Trim() }
            }
        }
        $commands[$f.BaseName.ToLowerInvariant()] = $entry
    }
    return $commands
}

function Expand-AgentCommand($Command, [string]$Arguments) {
    # The text of a command with its arguments in place of $ARGUMENTS.
    $body = [string]$Command.body
    if ($body.Contains('$ARGUMENTS')) { return $body.Replace('$ARGUMENTS', $Arguments) }
    if ($Arguments) { return $body + "`n`n" + $Arguments }
    return $body
}

# --- commands with a slash --------------------------------------------------------------------------

function Get-AgentUiInfo($Session) {
    # What the welcome and /status tell about the session beyond the session object.
    $cfg = Get-AgentSettings
    $row = @(@((Get-AgentConfig).picker) | Where-Object { $_ -and [string]$_.model -eq $Session.model }) | Select-Object -First 1
    $desc = ''
    if ($row) { $desc = [string]$row.description -replace ('^' + [regex]::Escape($Session.model) + ':\s*'), '' }
    else { try { $desc = [string](Get-ModelProfile $Session.model).description } catch {} }
    return @{
        version = (Get-ProgramVersion); server = [string](Get-ServerConfig).baseUrl; serverUp = $false
        compactAt = [double]$cfg.compactAt; description = $desc; continued = ''
    }
}

function Show-AgentHelp {
    Show-UiHelp (Get-AgentCommands)
}

function Switch-AgentModel($Session, [string]$Choice) {
    # /model: the installed models of the picker in config\agent.json, by number or name.
    $rows = @(@((Get-AgentConfig).picker) | Where-Object { $_ -and (Test-ModelInstalled ([string]$_.model)) })
    if (-not $Choice) {
        Show-UiModelList $rows $Session.model
        $Choice = Read-UiLine (Get-UiText 'notes.chooseModel')
        if (-not $Choice) { return }
    }
    $target = ''
    $n = 0
    if ([int]::TryParse($Choice, [ref]$n) -and $n -ge 1 -and $n -le $rows.Count) { $target = [string]$rows[$n - 1].model }
    else {
        $target = Resolve-ModelName $Choice
        $row = @($rows | Where-Object { $_.label -eq $Choice }) | Select-Object -First 1
        if ($row) { $target = [string]$row.model }
    }
    if (-not $target -or -not (Test-ModelInstalled $target)) { Write-UiNote (Get-UiText 'notes.unknownModel' $Choice) 'warn'; return }
    $Session.model = $target
    $Session.promptTokens = 0
    $Session.charsAtPrompt = 0
    Write-UiNote (Get-UiText 'notes.modelSwitched' $target (Format-Number (Get-SessionContextSize $Session) 0)) 'ok'
    Invoke-AutoCompact $Session
}

function Invoke-PlannerProcess([string[]]$Arguments) {
    # Runs the planner (Plan-Models.ps1) in a process of its own and shows its lines as they
    # come. Esc or Ctrl+C stops it with its child processes (llama-bench, llama-server);
    # machine.json is never left half written (Save-MachineConfig). Returns the exit code,
    # -1 = stopped.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-SystemProgram 'powershell'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $script:PlannerScript + '" ' + (@($Arguments) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $proc = Start-ChildProcess $psi
    $proc.StandardInput.Close()
    $errors = $proc.StandardError.ReadToEndAsync()
    $next = $proc.StandardOutput.ReadLineAsync()
    $stopped = $false
    while ($true) {
        if ($next.Wait(100)) {
            $line = $next.Result
            if ($null -eq $line) { break }
            if ($line.Trim()) { Write-UiDimLine $line }
            $next = $proc.StandardOutput.ReadLineAsync()
        }
        if (Test-UiStop) { $stopped = $true; break }
    }
    if ($stopped) {
        Stop-ProcessTree $proc.Id
        $null = $proc.WaitForExit(5000)
        return -1
    }
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0 -and $errors.Wait(5000)) {
        # the message of a PowerShell error comes first, its position after it
        foreach ($l in @(([string]$errors.Result) -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 3)) { Write-UiDimLine $l }
    }
    return $proc.ExitCode
}

function Invoke-AgentPlanner($Session) {
    # Spreads the models over the chosen cards again: every installed agent model and the
    # model of this session, each with Plan-Models.ps1 (the default model first, the others
    # of /model get at least its context). The model of this session is loaded and tested
    # as well (-Verify). A model that cannot be planned loses its plan, so llama.cpp places
    # it on the chosen cards by itself (lib\Server.ps1). Returns $false if Esc stopped it.
    $targets = @(Get-PlannerTargets)
    if ($targets -notcontains $Session.model -and (Test-ModelInstalled $Session.model)) { $targets += $Session.model }
    $saved = $false
    try { $saved = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch {}
    try {
        foreach ($name in $targets) {
            $a = @('-Model', $name)
            if ($name -eq $Session.model) { $a += '-Verify' }
            Start-UiActivity 'plan' $name
            $code = Invoke-PlannerProcess $a
            Stop-UiActivity
            if ($code -lt 0) { return $false }
            if ($code -ne 0) { Clear-ModelPlan $name; Write-UiNote (Get-UiText 'notes.gpuPlanFailed' $name) 'warn' }
        }
    } finally {
        try { [Console]::TreatControlCAsInput = $saved } catch {}
        Stop-UiActivity
    }
    return $true
}

function Select-AgentGpus($Session, [string]$Choice) {
    # /gpu: which graphics cards llama.cpp may use, by number of the list, id or "all". The
    # choice goes into config\machine.json (Set-DeviceChoice); how much of a model goes on
    # which card the planner decides again (Invoke-AgentPlanner).
    $devices = @(Get-UsableDevices (Get-LlamaDevices))
    if ($devices.Count -eq 0) { Write-UiNote (Get-UiText 'notes.noGpus') 'warn'; return }
    if (-not $Choice) {
        $used = @((Resolve-DeviceChoice $devices @(Get-DeviceChoice)).devices | ForEach-Object { [string]$_.id })
        Show-UiGpuList $devices $used
        $Choice = Read-UiLine (Get-UiText 'notes.chooseGpus')
        if (-not $Choice) { return }
    }
    $sel = ConvertFrom-DeviceSelection $Choice $devices
    if ($sel.bad -or @($sel.ids).Count -eq 0) {
        $bad = [string]$sel.bad
        if (-not $bad) { $bad = $Choice }
        Write-UiNote (Get-UiText 'notes.unknownGpu' $bad) 'warn'
        return
    }
    if ($sel.all) { Set-DeviceChoice @() } else { Set-DeviceChoice @($sel.ids) }
    $names = @($devices | Where-Object { @($sel.ids) -contains [string]$_.id } | ForEach-Object { '{0} {1}' -f $_.id, (ConvertTo-ShortGpuName ([string]$_.name)) }) -join ', '
    Write-UiNote (Get-UiText 'notes.gpusChosen' $names) 'ok'
    if (-not (Invoke-AgentPlanner $Session)) { Write-UiNote (Get-UiText 'notes.gpusStopped') 'warn'; return }
    # the plan may have changed the context of the session model
    $Session.ctxModel = ''
    Write-UiNote (Get-UiText 'notes.gpusPlanned' $names $Session.model (Format-Number (Get-SessionContextSize $Session) 0)) 'ok'
    Invoke-AutoCompact $Session
}

function Set-AgentMode($Session, [string]$Choice) {
    if ($Choice) {
        $mode = ConvertTo-PermissionMode $Choice
        if (-not $mode) { Write-UiNote (Get-UiText 'modes.unknown' $Choice) 'warn'; return }
    } else {
        $i = [array]::IndexOf($script:ModeOrder, $Session.mode)
        $mode = $script:ModeOrder[($i + 1) % $script:ModeOrder.Count]
    }
    # an approved plan returns to the mode the user had before plan mode
    if ($mode -eq 'plan' -and $Session.mode -ne 'plan') { $Session.modeBeforePlan = $Session.mode }
    $Session.mode = $mode
    $kind = 'ok'
    if ($mode -eq 'all') { $kind = 'warn' }
    Write-UiNote (Get-UiText 'modes.switched' $mode (Get-UiText "modes.$mode")) $kind
}

function Show-AgentStatus($Session) {
    Show-UiStatus $Session (Get-AgentUiInfo $Session)
}

function Invoke-ForgetCommand($Session) {
    # /forget: the saved copy of this conversation goes now (the conversation, the transcript of
    # the closing check, what /undo kept of its requests), and nothing more of it is saved; the
    # transcript the closing check needs for later requests is removed at the end of the session
    # (Remove-ForgottenSession). What the model knows of it stays until /clear.
    $gone = @()
    if ($Session.file -and [System.IO.File]::Exists($Session.file)) { Remove-Item -Force -LiteralPath $Session.file; $gone += 'the conversation' }
    if ($Session.hookTranscript -and [System.IO.File]::Exists($Session.hookTranscript)) { Remove-Item -Force -LiteralPath $Session.hookTranscript; $gone += 'the transcript of the closing check' }
    try { if (Remove-UndoConversation $Session) { $gone += 'what /undo kept of it' } } catch {}
    $Session.noStore = $true
    if ($gone.Count -gt 0) { Write-UiNote (Get-UiText 'notes.forgotten' ($gone -join ', ')) 'ok' }
    else { Write-UiNote (Get-UiText 'notes.forgottenNothing') 'ok' }
}

function Remove-ForgottenSession($Session) {
    # At the end of a session after /forget: the transcript the closing check wrote since.
    if ($Session -and $Session.noStore -and $Session.hookTranscript) { Remove-Item -Force -LiteralPath $Session.hookTranscript -ErrorAction SilentlyContinue }
}

function Write-UpdateNote([string]$Text, [string]$Kind = 'dim') {
    # A line of /update: a note of the terminal look, or a plain line without it.
    if ($script:Ui.on) { Write-UiNote $Text $Kind } else { [Console]::Out.WriteLine("unzensiert: $Text") }
}

function Invoke-UpdateCommand($Session) {
    # /update: looks for a new release now and installs it (lib\Update.ps1, Invoke-UpdateCheck
    # -Force), also when the automatic updates are off. Returns whether the program files
    # changed; then the session ends and scripts\unzensiert.ps1 starts the new version with
    # this conversation ($Session.restartAfterUpdate).
    Write-UpdateNote (Get-UiText 'notes.updateLooking') 'warn'
    foreach ($line in @(Invoke-UpdateCheck -Force)) {
        $text = ([string]$line) -replace '^unzensiert: ', ''
        if ($text.Trim()) { Write-UpdateNote $text }
    }
    if (-not $script:ProgramUpdated) { return $false }
    $Session.restartAfterUpdate = $true
    Write-UpdateNote (Get-UiText 'notes.updateRestart') 'ok'
    return $true
}

function Get-UpdateRestartArguments($Session, $Options) {
    # The arguments for the new version after /update: the same conversation (when it was
    # saved), model, rights and options of this run.
    $list = @()
    if (-not $Session.noStore -and $Session.file -and (Test-Path -LiteralPath $Session.file)) { $list += @('--resume', [string]$Session.id) }
    $list += @('-Model', [string]$Session.model, '--permission-mode', [string]$Session.mode)
    if ($Options.onExit) { $list += @('-OnExit', [string]$Options.onExit) }
    if ($Session.trustOnce) { $list += '--trust' }
    if ([int]$Options.maxTurns -gt 0) { $list += @('--max-turns', [string]$Options.maxTurns) }
    if (@($Options.allowed).Count -gt 0) { $list += '--allowedTools'; $list += @($Options.allowed | ForEach-Object { [string]$_ }) }
    # call it with @(...)
    return $list
}

function Invoke-SlashCommand($Session, [string]$Line) {
    # Returns @{ exit; prompt }: prompt is the text for the model ('' = nothing to send).
    $m = [regex]::Match($Line, '(?s)^/(\S+)\s*(.*)$')
    $name = $m.Groups[1].Value.ToLowerInvariant()
    $rest = $m.Groups[2].Value.Trim()
    $result = @{ exit = $false; prompt = '' }
    if ($name -match '^(local|lokal):') { $name = $name.Substring(6) }
    switch ($name) {
        { $_ -in 'exit', 'quit' } { $result.exit = $true }
        { $_ -in 'help', '?' } { Show-AgentHelp }
        { $_ -in 'clear', 'new' } { Reset-AgentSession $Session; Write-UiNote (Get-UiText 'notes.newConversation') 'ok' }
        'compact' { $null = Invoke-Compaction $Session $rest }
        'model' { Switch-AgentModel $Session $rest }
        { $_ -in 'gpu', 'gpus' } { Select-AgentGpus $Session $rest }
        'mode' { Set-AgentMode $Session $rest }
        'plan' {
            # plan mode, and with a task after it that task goes to the model right away
            if ($Session.mode -ne 'plan') { Set-AgentMode $Session 'plan' }
            $result.prompt = $rest
        }
        'resume' {
            $file = Select-SessionFile $Session $rest
            if ($file) {
                Reset-AgentSession $Session $file
                Write-UiNote (Get-UiText 'notes.continuing' ((Get-Item $file).LastWriteTime.ToString('MMM d, HH:mm', $script:StyleCulture)) (Get-UiCount ($Session.messages.Count - 1) 'messages')) 'ok'
            }
        }
        'status' { Show-AgentStatus $Session }
        'undo' { Invoke-UndoCommand $Session }
        'forget' { Invoke-ForgetCommand $Session }
        'think' {
            $Session.showThinking = -not $Session.showThinking
            $script:Ui.showThinking = $Session.showThinking
            if ($Session.showThinking) { Write-UiNote (Get-UiText 'notes.thinkingShown') 'ok' } else { Write-UiNote (Get-UiText 'notes.thinkingHidden') 'ok' }
        }
        'init' { $result.prompt = $script:InitPrompt }
        'update' { if (Invoke-UpdateCommand $Session) { $result.exit = $true } }
        default {
            $commands = Get-AgentCommands
            if ($commands.ContainsKey($name)) { $result.prompt = Expand-AgentCommand $commands[$name] $rest }
            else { Write-UiNote (Get-UiText 'notes.unknownCommand' $name) 'warn' }
        }
    }
    return $result
}

# --- the two loops ----------------------------------------------------------------------------------

function Invoke-InteractiveTurn($Session, $Content) {
    # One request at the terminal, with the line after it (how it ended, time, rounds, files).
    # Ctrl+C stops the request like Esc instead of ending the program.
    $saved = $false
    $snap = Start-UiTurn $Session
    $status = 'error'
    try { $saved = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch {}
    try { $status = Invoke-AgentTurn $Session $Content }
    finally {
        try { [Console]::TreatControlCAsInput = $saved } catch {}
        Complete-UiTurn $Session $snap ([string]$status)
    }
}

function Start-AgentRepl($Session, [string]$FirstPrompt = '') {
    # The conversation at the terminal, until /exit, Ctrl+D or the end of the input.
    $cfg = Get-AgentSettings
    $history = Join-Path (Get-ServerConfig).installRoot ([string]$cfg.historyFile)
    Initialize-UiInput $history
    if ($FirstPrompt) { Invoke-InteractiveTurn $Session (ConvertTo-UserContent $FirstPrompt) }
    while ($true) {
        $line = Read-UiPrompt $Session
        if ($null -eq $line) { break }
        $text = $line.Trim()
        if (-not $text) { continue }
        if ($text -eq 'exit' -or $text -eq 'quit') { break }
        if ($text.StartsWith('!')) { Invoke-UserCommand $Session $text.Substring(1).Trim(); continue }
        $content = $null
        if ($text.StartsWith('/') -and $text -notmatch '^/[^\s/]*/') {
            $r = Invoke-SlashCommand $Session $text
            if ($r.exit) { break }
            if (-not $r.prompt) { continue }
            $content = $r.prompt
        } else {
            $content = ConvertTo-UserContent $text
        }
        Invoke-InteractiveTurn $Session $content
    }
}

function Write-AgentStdout([string]$Text) {
    # into a file or pipe as it is; on a terminal nothing that would steer it
    if (-not [Console]::IsOutputRedirected) { $Text = ConvertTo-UiSafe $Text }
    [Console]::Out.WriteLine($Text)
    [Console]::Out.Flush()
}

function Invoke-AgentPrint($Session, [string]$Prompt, [string]$Format) {
    # One request without a terminal (-p): the answer as text, or as one JSON line in the
    # form of Claude Code (num_turns, modelUsage ...), which the benchmark reads. Returns
    # the exit code.
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $status = 'error'
    $failure = ''
    try { $status = Invoke-AgentTurn $Session $Prompt } catch { $failure = $_.Exception.Message; [Console]::Error.WriteLine("unzensiert: $failure") }
    $isError = ($status -eq 'error')
    if ($Format -eq 'json') {
        $usage = @{ inputTokens = $Session.inputTokens; outputTokens = $Session.outputTokens; cacheReadInputTokens = $Session.cachedTokens; costUSD = 0 }
        $subtype = 'success'
        if ($isError) { $subtype = 'error_during_execution' }
        elseif ($status -eq 'limit') { $subtype = 'error_max_turns' }
        $line = @{
            type = 'result'; subtype = $subtype; is_error = $isError; result = [string]$Session.lastAnswer
            duration_ms = [int]$watch.Elapsed.TotalMilliseconds; num_turns = $Session.turns; session_id = $Session.id
            total_cost_usd = 0; stop_reason = $status; agent = 'unzensiert'; version = (Get-ProgramVersion)
            usage = @{ input_tokens = $Session.inputTokens; output_tokens = $Session.outputTokens; cache_read_input_tokens = $Session.cachedTokens }
            modelUsage = @{ ([string]$Session.model) = $usage }
            changed_files = @($Session.changed | ForEach-Object { [string]$_ })
        }
        if ($failure) { $line['error'] = $failure }
        Write-AgentStdout (ConvertTo-AgentJson $line)
    } else {
        Write-AgentStdout ([string]$Session.lastAnswer)
    }
    if ($isError) { return 1 }
    return 0
}

# --- arguments of unzensiert ---------------------------------------------------------------------

function Split-ToolList([string]$Text) {
    # "Bash(git log:*) Edit,Read" -> three rules; separators inside parentheses stay.
    $rules = @()
    $sb = [System.Text.StringBuilder]::new()
    $depth = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ($ch -eq '(') { $depth++ } elseif ($ch -eq ')') { $depth-- }
        if ($depth -eq 0 -and ($ch -eq ',' -or $ch -eq ' ')) {
            if ($sb.Length -gt 0) { $rules += $sb.ToString(); $null = $sb.Clear() }
            continue
        }
        $null = $sb.Append($ch)
    }
    if ($sb.Length -gt 0) { $rules += $sb.ToString() }
    return $rules
}

function ConvertFrom-AgentArgs($Arguments) {
    # The command line of unzensiert (see the header of scripts\unzensiert.ps1); the flags of
    # Claude Code that the benchmark and scripts use work the same. Returns the options plus
    # positional (the words of a request) and unknown (flags that are ignored).
    $opt = @{
        model = ''; onExit = ''; print = $false; format = 'text'; mode = ''; allowed = @(); maxTurns = 0
        continue = $false; resume = $null; version = $false; help = $false; update = $false; updates = ''; trust = $false
        positional = @(); unknown = @()
    }
    $list = @($Arguments)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = [string]$list[$i]
        $next = ''
        if ($i + 1 -lt $list.Count) { $next = [string]$list[$i + 1] }
        if ($a -eq '-Model' -or $a -eq '--model') { $opt.model = $next; $i++ }
        elseif ($a -eq '-OnExit') { $opt.onExit = $next; $i++ }
        elseif ($a -eq '-p' -or $a -eq '--print') { $opt.print = $true }
        elseif ($a -eq '--output-format') { $opt.format = $next; $i++ }
        elseif ($a -eq '--permission-mode') { $opt.mode = $next; $i++ }
        elseif ($a -eq '--dangerously-skip-permissions') { $opt.mode = 'all' }
        elseif ($a -eq '--allowedTools' -or $a -eq '--allowed-tools') {
            while ($i + 1 -lt $list.Count -and -not ([string]$list[$i + 1]).StartsWith('-')) { $i++; $opt.allowed += @(Split-ToolList ([string]$list[$i])) }
        }
        elseif ($a -eq '--max-turns') { $opt.maxTurns = [int]$next; $i++ }
        elseif ($a -eq '-c' -or $a -eq '--continue') { $opt.continue = $true }
        elseif ($a -eq '-r' -or $a -eq '--resume') {
            $opt.resume = ''
            if ($next -and -not $next.StartsWith('-')) { $opt.resume = $next; $i++ }
        }
        elseif ($a -eq '-v' -or $a -eq '--version') { $opt.version = $true }
        elseif ($a -eq '-h' -or $a -eq '--help') { $opt.help = $true }
        elseif ($a -eq '--update') { $opt.update = $true }
        elseif ($a -eq '--trust') { $opt.trust = $true }
        elseif ($a -eq '--updates') { $opt.updates = $next; $i++ }
        elseif ($a -eq '--verbose' -or $a -eq '--debug') { }
        elseif ($a.StartsWith('-') -and $a.Length -gt 1) { $opt.unknown += $a }
        else { $opt.positional += $a }
    }
    return $opt
}
