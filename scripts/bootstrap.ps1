$ErrorActionPreference = "Continue"

$slot = $env:ROOKIE_AI_SLOT
$initialCli = $env:ROOKIE_AI_CLI
$knownRaw = $env:ROOKIE_AI_KNOWN_CLIS
$stateFile = $env:ROOKIE_AI_STATE_FILE

# Clear immediately so nested subshells do not re-launch the initial CLI.
$env:ROOKIE_AI_CLI = $null

$known = @()
if ($knownRaw) {
    $known = @(
        $knownRaw -split ',' |
            ForEach-Object { $_.Trim().ToLowerInvariant() } |
            Where-Object { $_ }
    )
}

$saveCli = {
    param([string]$cliName)
    if (-not $slot -or -not $stateFile -or -not $cliName) {
        return
    }
    try {
        $slots = @{}
        if (Test-Path -LiteralPath $stateFile) {
            $raw = [System.IO.File]::ReadAllText($stateFile, [System.Text.Encoding]::UTF8)
            if ($raw -and $raw.Trim()) {
                $parsed = $raw | ConvertFrom-Json
                if ($parsed -and $parsed.slots) {
                    foreach ($prop in $parsed.slots.PSObject.Properties) {
                        if ($prop.Value -is [string] -and $prop.Value.Trim()) {
                            $slots[$prop.Name] = $prop.Value
                        }
                    }
                }
            }
        }

        if ($slots.ContainsKey($slot) -and $slots[$slot] -eq $cliName) {
            return
        }

        $slots[$slot] = $cliName
        $parent = Split-Path -Parent $stateFile
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }

        $payload = @{ slots = $slots } | ConvertTo-Json -Depth 4
        $tmpFile = "$stateFile.$PID.tmp"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tmpFile, $payload, $utf8NoBom)
        Move-Item -LiteralPath $tmpFile -Destination $stateFile -Force
    } catch {
        # Never let persistence errors break the interactive terminal.
    }
}.GetNewClosure()

if ($initialCli -and $initialCli.Trim()) {
    $parts = @($initialCli.Trim() -split '\s+' | Where-Object { $_ })
    if ($parts.Count -gt 0) {
        $exe = $parts[0]
        $cliArgs = @()
        if ($parts.Count -gt 1) {
            $cliArgs = @($parts[1..($parts.Count - 1)])
        }

        if (Get-Command -Name $exe -ErrorAction SilentlyContinue) {
            & $exe @cliArgs
        } else {
            Write-Host "Rookie AI: '$exe' not found in PATH." -ForegroundColor Yellow
        }
    }
}

$prevPostAction = $ExecutionContext.InvokeCommand.PostCommandLookupAction
$ExecutionContext.InvokeCommand.PostCommandLookupAction = {
    param($commandName, $commandLookupEventArgs)
    try {
        $cmd = $commandLookupEventArgs.Command
        if ($commandName -and $cmd) {
            $target = $commandName
            if ($cmd.CommandType -eq 'Alias' -and $cmd.ResolvedCommandName) {
                $target = $cmd.ResolvedCommandName
            }
            $base = [System.IO.Path]::GetFileNameWithoutExtension($target).ToLowerInvariant()
            if ($known -contains $base) {
                & $saveCli $base
            }
        }
    } catch {
        # Never interrupt command lookup.
    }

    if ($prevPostAction) {
        & $prevPostAction $commandName $commandLookupEventArgs
    }
}.GetNewClosure()
