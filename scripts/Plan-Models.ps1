# Computes how each model is best spread over the graphics cards and the main memory of
# this machine and writes the result into config\machine.json (lib\Planner.ps1,
# docs\planner.md):
#   1. stops llama-server, so the cards are empty, and reads their free memory; only the
#      cards chosen with /gpu in unzensiert count ("devices", section server of machine.json)
#   2. calibration: measures every model once with llama-bench (about half a minute per
#      model); kept in machine.json and repeated only for other cards or with -Recalibrate
#   3. plan: context size, layers per card, experts in main memory, image encoder
#   4. with -Verify: loads every planned model and tests it (Test-Model.ps1); a model that
#      does not load is planned again with 1 GB more kept free per card
#
#   powershell -ExecutionPolicy Bypass -File scripts\Plan-Models.ps1              every installed agent model
#   ... -Model local-fast    only this profile (also a profile of another role)
#   ... -Recalibrate         measure again although a calibration is there
#   ... -Verify              load and test every planned model afterwards
#   ... -Show                only show the plans that are in machine.json
#
# Stops a running llama-server: sessions of claude-local lose their model for a moment.

param([string]$Model, [switch]$Recalibrate, [switch]$Verify, [switch]$Show)

. "$PSScriptRoot\_common.ps1"

function Format-GB([double]$MiB) { return ('{0:N1} GB' -f ($MiB / 1024.0)) }

function ConvertTo-Hashtable($Object) {
    $h = @{}
    if ($Object) { foreach ($p in $Object.PSObject.Properties) { $h[$p.Name] = $p.Value } }
    return $h
}

function Measure-ServedPlan([string]$Name, $Plan, [int]$Runs) {
    # Loads the model with this plan through the server and measures what llama-server reports:
    # writing (median of $Runs answers after one that warms up; the first answer of a model
    # just loaded was 4.8 instead of 71 tokens/s, and the expert cache fills while it writes)
    # and reading (about 26,000 tokens). Writes the plan into machine.json for it; the caller
    # writes the plan it takes afterwards.
    Set-MachineModelArgs $Name (ConvertTo-PlanArgs $Plan)
    Stop-Server
    try {
        $null = Start-Server
        $null = Wait-ModelLoaded $Name
        $writing = @()
        for ($i = 0; $i -le [math]::Max(1, $Runs); $i++) { $writing += [double](Measure-Generation $Name).genTps }
        $sorted = @($writing[1..($writing.Count - 1)] | Sort-Object)
        $median = $sorted[[int][math]::Floor(($sorted.Count - 1) / 2.0)]
        if ($sorted.Count % 2 -eq 0) { $median = ($sorted[$sorted.Count / 2 - 1] + $sorted[$sorted.Count / 2]) / 2.0 }
        $read = Measure-PromptSpeed $Name
        return [pscustomobject]@{ tg = $median; pp = [double]$read.promptTps }
    } finally {
        Stop-Server
    }
}

function Write-Plan([string]$Name, $Plan, $Cards, $Model) {
    # One block per model: context, every card with its layers and memory, the host.
    $tps = [math]::Round(1000.0 / [math]::Max(0.001, $Plan.ms), 1)
    "$Name`: context $($Plan.ctx) tokens, predicted $tps tokens/s (generation without MTP)"
    $needs = Get-PlanNeeds $Model $Plan
    $last = Get-LastCardIndex $Plan.counts
    $draftAt = $last
    if ($Model.draftMiB -gt 0 -and $Plan.draftIndex -ge 0) { $draftAt = $Plan.draftIndex }
    if ($Plan.fastFirst) { '  device order: fastest card first (it takes the layers whose experts are in main memory)' }
    if ($Plan.ubatch -gt 0) { "  batch size for reading: $($Plan.ubatch)" }
    if ($Plan.PSObject.Properties['slots'] -and [int]$Plan.slots -gt 1) { "  slots: $($Plan.slots) requests at the same time, one context shared by all" }
    for ($j = $Plan.order.Count - 1; $j -ge 0; $j--) {
        $card = @($Cards | Where-Object { $_.id -eq $Plan.order[$j] })[0]
        $note = ''
        if ($j -eq $last -and $Plan.allOnCards) { $note += ' + output layer' }
        if ($j -eq $draftAt -and $Model.mtpMiB -gt 0) { $note += ' + MTP draft' }
        if ($Plan.mmproj -eq $card.id) { $note += ' + image encoder' }
        '  {0,-7} {1,-30} {2,3} units  {3,8} of {4,8}{5}' -f $card.id, $card.name, $Plan.counts[$j], (Format-GB $needs[$card.id]), (Format-GB $card.capMiB), $note
    }
    $layout = Get-PlacementLayout $Model $Plan.counts $Plan.ncmoe
    $hostNote = "$($layout.cpuLayers) layers"
    if (-not $Plan.allOnCards) { $hostNote += ' + output layer' }
    if ($Plan.ncmoe -gt 0) { $hostNote += ", experts of $($Plan.ncmoe) layers" }
    if ($Plan.PSObject.Properties['moeCacheMiB'] -and $Plan.moeCacheMiB -gt 0) { "  expert cache on the cards: $(Format-GB $Plan.moeCacheMiB) (the processor computes $($Plan.moeCacheShare) of what is not cached)" }
    if ($Plan.mmproj -eq 'cpu') { $hostNote += ', image encoder' }
    '  {0,-7} {1,-30} {2}  {3,8}' -f 'host', 'main memory', $hostNote, (Format-GB (Get-EstimateTotal $Plan.estimate 'Host'))
    $others = @($Plan.candidates | Where-Object { $_.ctx -ne $Plan.ctx } | ForEach-Object { '{0}: {1} t/s' -f $_.ctx, [math]::Round(1000.0 / [math]::Max(0.001, $_.ms), 1) })
    if ($others) { "  other context sizes: $($others -join ', ')" }
    if ($Plan.cacheRamMiB -gt 0) { "  cache of earlier conversations in main memory: up to $(Format-GB $Plan.cacheRamMiB)" }
    else { '  cache of earlier conversations in main memory: llama.cpp default (8 GB)' }
}

$cfg = Get-PlannerConfig
# The models of the /model picker share one context window per session: claude-local takes
# the smallest of them, so that switching cannot overflow a model. The default model is
# therefore planned first (Get-PlannerTargets), and the other picker models get at least its
# context if they can (docs\planner.md).
if ($Model) { $targets = @(Resolve-ModelName $Model) }
else { $targets = @(Get-PlannerTargets) }
if ($targets.Count -eq 0) { throw 'No agent model is installed. Download one first: scripts\Get-Model.ps1' }
$defaultModel = Get-DefaultAgentModel
$pickerModels = @(@((Get-AgentConfig).picker) | ForEach-Object { [string]$_.model })

function Get-SessionContext {
    # Context of the default model's plan, 0 if there is none.
    $plans = (Get-MachineConfig).PSObject.Properties['plans']
    if ($defaultModel -and $plans -and $plans.Value.PSObject.Properties[$defaultModel]) { return [int]$plans.Value.$defaultModel.ctx }
    return 0
}

if ($Show) {
    $plans = (Get-MachineConfig).PSObject.Properties['plans']
    foreach ($name in $targets) {
        if ($plans -and $plans.Value.PSObject.Properties[$name]) { "$name`: $($plans.Value.$name | ConvertTo-Json -Compress)" }
        else { "$name`: no plan yet" }
    }
    exit 0
}

$server = Get-ServerConfig
if (-not (Test-Path $server.exe)) { throw 'llama.cpp is not installed (scripts\Install-LlamaCpp.ps1).' }
if (Get-ServerProcess) { 'stopping llama-server, so that the cards are empty ...'; Stop-Server }

# only the cards chosen with /gpu ("devices" in config\machine.json, section server)
$listed = @(Get-LlamaDevices)
$choice = Resolve-DeviceChoice (Get-UsableDevices $listed) @(Get-DeviceChoice)
$devices = @($choice.devices)
$ramGiB = Get-SystemMemoryGiB
$hostCap = ($ramGiB - [double]$cfg.ramReserveGiB) * 1024.0
foreach ($d in $devices) { "card $($d.id): $($d.name), $($d.freeMiB) MiB free of $($d.memoryMiB)" }
foreach ($d in $choice.left) { "card $($d.id): $($d.name), not used (chosen with /gpu)" }
if ($choice.missing.Count -gt 0) { Write-Warning "chosen cards not found: $($choice.missing -join ', '); planning for: $(@($devices | ForEach-Object { $_.id }) -join ', ')" }
if ($devices.Count -eq 0) { 'no graphics card llama.cpp can use: the models run on the processor' }
"main memory: $ramGiB GB, of which the planner uses at most $(Format-GB $hostCap)"
# models this run does not plan whose placement names a card that is gone: they load placed by
# llama.cpp itself (lib\Server.ps1) until they are planned
$knownIds = @($listed | ForEach-Object { [string]$_.id })
$stale = @(Get-InstalledModelNames | Where-Object { $targets -notcontains $_ -and @(Get-GoneDevices (Get-ModelProfile $_).args $knownIds).Count -gt 0 })
if ($stale.Count -gt 0) { "planned for cards that are gone, placed by llama.cpp itself until planned again (-Model <name>): $($stale -join ', ')" }
$signature = ($devices | ForEach-Object { "$($_.id)=$($_.name)" }) -join ';'

function Get-Cards($Speed, [double]$Reserve) {
    return @($devices | ForEach-Object {
            $us = 1.0
            if ($Speed -and $Speed.ContainsKey([string]$_.id)) { $us = [double]$Speed[[string]$_.id] }
            [pscustomobject]@{ id = [string]$_.id; name = [string]$_.name; capMiB = [double]$_.freeMiB - $Reserve; usPerMiB = $us }
        })
}

function Invoke-Planning([string]$Name, [double]$Reserve) {
    # Calibrates if needed, plans, writes machine.json, prints the plan. Sets
    # $script:PlanMade (printed lines would mix into a return value).
    $script:PlanMade = $false
    ''
    if (-not (Test-ModelInstalled $Name)) { Write-Warning "$Name is not installed, skipped."; return }
    $info = Get-PlannerModel $Name $devices
    $saved = (Get-MachineConfig).PSObject.Properties['calibration']
    $cal = $null
    # a calibration of more cards serves a choice of fewer of them (/gpu)
    if (-not $Recalibrate -and $saved -and $saved.Value.PSObject.Properties[$Name] -and (Test-DeviceSignature ([string]$saved.Value.$Name.devices) $signature)) { $cal = $saved.Value.$Name }
    if (-not $cal) {
        "$Name`: calibrating with llama-bench (about half a minute) ..."
        $c = New-SpeedCalibration $info (Get-Cards $null $Reserve) $cfg $hostCap
        $cal = [pscustomobject]@{ date = (Get-Date -Format 's'); devices = $signature; dense = ($info.nExpert -eq 0); speed = [pscustomobject]$c.speed; uncertain = @($c.uncertain); runs = @($c.runs) }
        Set-MachineValue 'calibration' $Name $cal
        foreach ($r in $c.runs) { "  measured: $($r.devices) $($r.counts) -> $($r.tokensPerSecond) tokens/s" }
        if ($c.uncertain.Count -gt 0) { Write-Warning "calibration of $($c.uncertain -join ', ') unclear, assumed a twelfth of the main memory time per MiB" }
    }
    $speed = ConvertTo-Hashtable $cal.speed
    # The speed of a card is a property of the card. A mixture-of-experts model measures it
    # badly (its runs are bound by computing more than by memory), so the values a dense
    # model measured on the same cards are used if there are any (docs\planner.md).
    if ($info.nExpert -gt 0) {
        $all = (Get-MachineConfig).PSObject.Properties['calibration']
        foreach ($p in @($all.Value.PSObject.Properties)) {
            $other = $p.Value
            if ($p.Name -eq $Name -or -not $other.dense -or -not (Test-DeviceSignature ([string]$other.devices) $signature)) { continue }
            foreach ($d in $devices) {
                if ($other.speed.PSObject.Properties[[string]$d.id] -and @($other.uncertain) -notcontains [string]$d.id) { $speed[[string]$d.id] = [double]$other.speed.([string]$d.id) }
            }
            "  card speeds from the calibration of $($p.Name) (dense model, same cards)"
            break
        }
    }
    $ids = @($devices | ForEach-Object { [string]$_.id })
    $speedText = @($speed.Keys | Where-Object { $_ -eq 'Host' -or $ids -contains $_ } | Sort-Object | ForEach-Object { '{0} {1:N2} us/MiB' -f $_, $speed[$_] }) -join ', '
    "  time per MiB read: $speedText"
    $cards = Get-Cards $speed $Reserve
    $planCfg = $cfg
    $session = Get-SessionContext
    if ($Name -ne $defaultModel -and $pickerModels -contains $Name -and $session -gt [int]$cfg.minCtx) {
        # at least the context of the default model, else every session would shrink to this one
        $planCfg = $cfg | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $planCfg.minCtx = $session
        "  context at least $session like $defaultModel (one window per session for all models of /model)"
    }
    $plan = New-ModelPlan $info $cards $speed $planCfg $hostCap
    if (-not $plan) { Write-Warning "$Name`: no placement fits into the graphics and main memory of this machine."; return }
    # Slots: an agent model serves its helpers (second look, tester, attempts) at the same
    # time, as long as that costs the author neither context nor more than slotSpeedTolerance
    # of speed (planner.json, agentSlots).
    $wantSlots = 1
    if ($cfg.PSObject.Properties['agentSlots'] -and (Get-ModelProfile $Name).role -eq 'agent') { $wantSlots = [int]$cfg.agentSlots }
    if ($wantSlots -gt 1) {
        $slotPlans = @()
        foreach ($s in $wantSlots..2) {
            $p = New-ModelPlan (Copy-PlannerModelSlots $info $s) $cards $speed $planCfg $hostCap
            if ($p) { $slotPlans += $p }
        }
        $chosen = Select-PlanSlots $plan $slotPlans ([double]$cfg.slotSpeedTolerance)
        foreach ($p in $slotPlans) { '  {0} slots: context {1}, predicted {2:N1} tokens/s' -f $p.slots, $p.ctx, (1000.0 / [math]::Max(0.001, $p.ms)) }
        if ($chosen.slots -gt 1) { $info = Copy-PlannerModelSlots $info ([int]$chosen.slots) }
        $plan = $chosen
        "  taken: $($plan.slots) slot(s) (one alone: context $($plan.ctx), the most of $wantSlots that keeps it and costs at most $([int](100 * [double]$cfg.slotSpeedTolerance)) % speed)"
    }
    # Weights in main memory: a larger batch for reading and the fastest card first can make
    # the model much faster in ways the formula above does not know (the cards fetch those
    # weights once per batch, and every token crosses to the processor and back at every
    # layer whose experts are there). So these variants are measured (docs\planner.md).
    $taken = $null
    if (($plan.ncmoe -gt 0 -or -not $plan.allOnCards) -and [int]$cfg.hostUbatch -gt 0) {
        $fixed = $planCfg | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $fixed.ctxCandidates = @($plan.ctx)
        $fixed.minCtx = $plan.ctx
        $withBatch = Copy-PlannerModel $info ([int]$cfg.hostUbatch)
        $variants = @([pscustomobject]@{ name = 'as computed'; plan = $plan; model = $info; tg = 0.0; pp = 0.0 })
        $other = New-ModelPlan $withBatch $cards $speed $fixed $hostCap
        if ($other) { $variants += [pscustomobject]@{ name = "batch $($cfg.hostUbatch)"; plan = $other; model = $withBatch; tg = 0.0; pp = 0.0 } }
        if (@($cards).Count -ge 2 -and $plan.ncmoe -gt 0) {
            $other = New-ModelPlan $withBatch $cards $speed $fixed $hostCap $true
            if ($other) { $variants += [pscustomobject]@{ name = "batch $($cfg.hostUbatch), fastest card first"; plan = $other; model = $withBatch; tg = 0.0; pp = 0.0 } }
        }
        "  weights in main memory: measuring $($variants.Count) variants with llama-bench (writing $($cfg.bench.tokens), reading $($cfg.bench.promptTokens) tokens) ..."
        foreach ($v in $variants) {
            try {
                $m = Invoke-BenchPair $v.model $v.plan.order $v.plan.counts $v.plan.ncmoe ([int]$cfg.bench.tokens) ([int]$cfg.bench.promptTokens) 1
                $v.tg = $m.tg
                $v.pp = $m.pp
                '    {0}: {1} on {2}, experts of {3} layers in main memory: writing {4:N1}, reading {5:N0} tokens/s' -f $v.name, ($v.plan.counts -join '/'), ($v.plan.order -join '/'), $v.plan.ncmoe, $v.tg, $v.pp
            } catch {
                "    $($v.name): not measured ($($_.Exception.Message))"
            }
        }
        $taken = Select-PlanVariant $variants ([double]$cfg.readPerWrittenToken)
        if ($taken) {
            $plan = $taken.plan
            $info = $taken.model
            "  taken: $($taken.name)"
        }
    }
    # Experts in main memory: the MoE cache of llama.cpp keeps the experts used most on the
    # cards. llama-bench has no option for it, so the plan so far and the variant with the
    # cache are measured through the server, with MTP, as the model runs later (planner.json,
    # moeCache).
    $served = $null
    $cachePlan = New-ExpertCachePlan $info $cards $speed $plan $cfg
    if ($cachePlan) {
        $pair = @(
            [pscustomobject]@{ name = 'as planned'; plan = $plan; tg = 0.0; pp = 0.0 },
            [pscustomobject]@{ name = "every expert in main memory, $(Format-GB $cachePlan.moeCacheMiB) of them cached on the cards"; plan = $cachePlan; tg = 0.0; pp = 0.0 })
        "  experts in main memory: measuring $($pair.Count) variants through the server (answers with MTP, reading about 26,000 tokens) ..."
        foreach ($v in $pair) {
            try {
                $m = Measure-ServedPlan $Name $v.plan ([int]$cfg.moeCache.measureRuns)
                $v.tg = $m.tg
                $v.pp = $m.pp
                '    {0}: writing {1:N1}, reading {2:N0} tokens/s' -f $v.name, $v.tg, $v.pp
            } catch {
                "    $($v.name): not measured ($($_.Exception.Message))"
            }
        }
        $served = Select-PlanVariant $pair ([double]$cfg.readPerWrittenToken)
        if ($served) {
            $plan = $served.plan
            "  taken: $($served.name)"
        }
    }
    $plan | Add-Member -NotePropertyName cacheRamMiB -NotePropertyValue (Get-CacheRamMiB $plan $cfg $hostCap ([int]$server.modelsMax))
    Set-MachineModelArgs $Name (ConvertTo-PlanArgs $plan)
    $record = [ordered]@{
        date = (Get-Date -Format 's'); ctx = $plan.ctx; devices = ($plan.order -join ','); counts = ($plan.counts -join ',')
        ncmoe = $plan.ncmoe; mmproj = $plan.mmproj; allOnCards = $plan.allOnCards; reserveMiB = $Reserve; cacheRamMiB = $plan.cacheRamMiB
        ubatch = $plan.ubatch; fastFirst = [bool]$plan.fastFirst; slots = [int]$plan.slots
        predictedTokensPerSecond = [math]::Round(1000.0 / [math]::Max(0.001, $plan.ms), 1)
    }
    if ($taken) { $record['variant'] = $taken.name; $record['benchWriting'] = [math]::Round($taken.tg, 1); $record['benchReading'] = [math]::Round($taken.pp, 0) }
    if ($plan.PSObject.Properties['moeCacheMiB']) { $record['moeCacheMiB'] = [int]$plan.moeCacheMiB }
    if ($served) { $record['servedWriting'] = [math]::Round($served.tg, 1); $record['servedReading'] = [math]::Round($served.pp, 0) }
    Set-MachineValue 'plans' $Name ([pscustomobject]$record)
    Write-Plan $Name $plan $cards $info
    $script:PlanMade = $true
}

$reserve = [double]$cfg.reserveMiB
$planned = @()
foreach ($name in $targets) {
    Invoke-Planning $name $reserve
    if ($script:PlanMade) { $planned += $name }
}

$failed = $targets.Count - $planned.Count
if ($Verify) {
    foreach ($name in $planned) {
        $myReserve = $reserve
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            ''
            "$name`: loading and testing the plan ..."
            Stop-Server
            $out = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Test-Model.ps1') -Model $name -NoLog 2>&1 | ForEach-Object { [string]$_ })
            $code = $LASTEXITCODE
            foreach ($line in $out) { "  $line" }
            $tps = @($out | Where-Object { $_ -match '^speed:\s*([\d.]+)' } | ForEach-Object { [double]$Matches[1] })
            if ($code -eq 0) {
                if ($tps) {
                    $plans = (Get-MachineConfig).plans
                    Set-ConfigValue $plans.$name 'measuredTokensPerSecond' $tps[0]
                    Set-MachineValue 'plans' $name $plans.$name
                }
                break
            }
            # A model that does not load, or whose process dies under a request (the server
            # answers 500), had too little memory: the estimate was too tight or something
            # else took memory at that moment. A wrong answer of the model is no memory matter.
            $memory = (@($out | Where-Object { $_ -match '^load:' }).Count -eq 0) -or (@($out | Where-Object { $_ -match '\(500\)' }).Count -gt 0)
            if (-not $memory -or $attempt -eq 3) { Write-Warning "$name`: the test failed (see above)."; $failed++; break }
            $myReserve += 1024
            Write-Warning "$name did not run stably; planning again with $myReserve MiB kept free per card."
            Stop-Server
            Set-MachineValue 'planner' 'reserveMiB' $myReserve
            Invoke-Planning $name $myReserve
        }
    }
    Stop-Server
}
if ($failed -gt 0) { exit 1 }
