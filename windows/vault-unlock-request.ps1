# Monitor-based Bitwarden unlock requester (device half, relay model) -- laptop.
#
# The device needs an unlock -> this script asks the monitor engine for one,
# the user approves in the monitor (or on the phone, while the phase-out flag
# is on), the engine hands back ONLY an RSA-OAEP ciphertext, this script
# decrypts it locally and runs `bw unlock`.
#
# Home: this file lives in the mainframe repo (windows/) next to mainframe.ps1
# and dot-sources it, the same pattern backup.ps1 and the Pester tests use --
# so Get-VaultApprovalUrl / Send-VaultApprovalNotification /
# Wait-VaultApprovalCiphertext / Decrypt-VaultApprovalCiphertext /
# Set-VaultSessionKey / the approval.lock primitives are REUSED, not forked.
# A standalone script would have to duplicate all of that and would drift.
# Do not commit this file without the repo owner's say-so.
#
# Security, non-negotiable (same as the VM python requester):
#   * the master password, the session key and the device key are NEVER
#     printed or logged. the device key lives in an owner-only file and is
#     only ever sent as an Authorization header to the engine.
#   * the engine never sees the master password -- only the opaque RSA-OAEP
#     ciphertext the user produces in the monitor. the RSA private key is
#     ephemeral: generated here per request, kept in memory, never written
#     to disk except as a 0600 temp PEM the phone-wait job needs (deleted
#     in finally). it never leaves the device.
#   * no `data.json`, no session key, no password leaves the device.
#
# Phone approval (phase-out): while $env:VAULT_PHONE_APPROVAL is not '0'
# (the default), the ntfy push fires in parallel via
# Send-VaultApprovalNotification and the phone wait runs in a background job
# (one long Wait-VaultApprovalCiphertext call, so its tested-ciphertext set
# survives across polls -- the flood behaviour of the existing flow).
# First approval wins. -NoPhone disables the phone leg with no rebuild --
# that is how the phone approval gets phased out.
#
# Single-flight: one live request per device. A live local approval.lock
# (the same file + JSON shape the phone flow uses) refuses loudly; the
# engine's 409 does the same server-side. This requester does NOT queue
# behind the lock the way the phone flow does -- a second pending request
# for the same device is a duplicate approval, not a queue.
#
# Session write reuses Set-VaultSessionKey: session.key + session.ttl +
# expiry.json, all atomic owner-only writes. TTL is 720 minutes for a
# monitor/phone approval, same as the current flow.
#
# Exit codes: 0 unlocked (or already unlocked), 1 configuration / approval /
# engine error (message on stderr, LOUD, with the fix when the engine gave
# one), 2 approval timed out.
#
# Usage (from the mainframe checkout):
#   pwsh -NoProfile -File windows\vault-unlock-request.ps1 [-Context "..."]
#       [-Agent NAME] [-Model NAME] [-TimeoutSeconds 300] [-TtlMinutes 720]
#       [-EngineBase https://wopr.onrender.com]
#       [-DeviceKeyFile %APPDATA%\mainframe\accounts\bitwarden\monitor-device.key]
#       [-NoPhone] [-BwPath bw]
# Prints VAULT-UNLOCKED on success, never prints any secret.
[CmdletBinding()]
param(
    [string]$Context = 'no reason specified',
    [string]$Agent = $null,
    [string]$Model = $null,
    [int]$TimeoutSeconds = 300,
    [int]$TtlMinutes = 720,
    [string]$EngineBase = $null,
    [string]$DeviceKeyFile = $null,
    [switch]$NoPhone,
    [string]$BwPath = 'bw'
)

$ErrorActionPreference = 'Stop'
$InformationPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'mainframe.ps1')

$script:EngineBaseDefault = 'https://wopr.onrender.com'
$script:EnginePollSeconds = 5

function Write-RequestError {
    param([Parameter(Mandatory = $true)][string]$Message)
    [Console]::Error.WriteLine("ERROR: $Message")
}

function Get-EngineErrorDetail {
    # The engine answers {error, fix} JSON. Pull both out of a failed
    # Invoke-RestMethod call; $_.ErrorDetails.Message carries the body.
    param($ErrorRecord)
    $status = 0
    try { $status = [int]$ErrorRecord.Exception.Response.StatusCode } catch { $status = 0 }
    $body = $null
    try { $body = $ErrorRecord.ErrorDetails.Message } catch { $body = $null }
    $parsed = $null
    if ($body) {
        try { $parsed = $body | ConvertFrom-Json } catch { $parsed = $null }
    }
    return [PSCustomObject]@{
        Status = $status
        Error  = if ($parsed -and $parsed.error) { [string]$parsed.error } else { $null }
        Fix    = if ($parsed -and $parsed.fix) { [string]$parsed.fix } else { $null }
        Raw    = $body
    }
}

function Test-EngineTransient {
    # Transport failure (no HTTP response at all) or a 5xx: retryable until
    # the budget ends -- a sleeping Render service needs one cold start.
    param($ErrorRecord, $Detail)
    if ($Detail.Status -eq 0) { return $true }
    if ($Detail.Status -ge 500) { return $true }
    return $false
}

function Invoke-EngineCreate {
    param(
        [Parameter(Mandatory = $true)][string]$Base,
        [Parameter(Mandatory = $true)][string]$DeviceKey,
        [Parameter(Mandatory = $true)][hashtable]$Payload
    )
    $url = "$($Base.TrimEnd('/'))/api/vault/unlock-requests"
    $headers = @{ Authorization = "Bearer $DeviceKey" }
    $body = ($Payload | ConvertTo-Json -Compress -Depth 4)
    # Retry transient errors for up to 90 s (a sleeping Render service
    # needs one cold start). A 409 is NOT transient -- it is the engine's
    # single-flight verdict and fails immediately.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while ($true) {
        try {
            $null = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                -Body $body -ContentType 'application/json' -TimeoutSec 10 -ErrorAction Stop
            return
        } catch {
            $detail = Get-EngineErrorDetail -ErrorRecord $_
            if ($detail.Status -eq 409) {
                $err = if ($detail.Error) { $detail.Error } else { 'this device already has a pending unexpired unlock request' }
                $fix = if ($detail.Fix) { $detail.Fix } else { 'wait for it to expire (5 min) or approve/deny it in the monitor, then retry.' }
                throw "engine refused the request (409): $err -- $fix"
            }
            if ((Test-EngineTransient -ErrorRecord $_ -Detail $detail) -and ([DateTime]::UtcNow -lt $deadline)) {
                Write-MainframeWarning "engine create failed transiently (HTTP $($detail.Status)) -- retrying for up to 90 s ..."
                Start-Sleep -Seconds 10
                continue
            }
            if ($detail.Error) {
                throw "engine refused the request (HTTP $($detail.Status)): $($detail.Error) -- $(if ($detail.Fix) { $detail.Fix } else { 'no fix given' })"
            }
            throw "engine refused the request (HTTP $($detail.Status)) with an unreadable error body -- the engine is misbehaving, not your approval."
        }
    }
}

function Invoke-EnginePollOnce {
    param(
        [Parameter(Mandatory = $true)][string]$Base,
        [Parameter(Mandatory = $true)][string]$DeviceKey,
        [Parameter(Mandatory = $true)][string]$Sid
    )
    # Returns 'pending' | 'got:<ciphertext>' | 'gone:<error> || <fix>',
    # or throws on a hard engine error. Transient errors are thrown as
    # well -- the caller retries those until the budget ends.
    # 410 has two meanings and the body tells them apart: denied/expired
    # ("no ciphertext will ever arrive for it") vs already-fetched
    # ("already fetched once -- it is single-use").
    $url = "$($Base.TrimEnd('/'))/api/vault/unlock-requests/$Sid/ciphertext"
    $headers = @{ Authorization = "Bearer $DeviceKey" }
    try {
        $resp = Invoke-RestMethod -Uri $url -Method Get -Headers $headers -TimeoutSec 10 -ErrorAction Stop
        if (-not $resp.ciphertext) {
            throw 'engine answered 200 but returned no ciphertext -- the engine is misbehaving, not your approval.'
        }
        return "got:$($resp.ciphertext)"
    } catch {
        $detail = Get-EngineErrorDetail -ErrorRecord $_
        if ($detail.Status -eq 409) { return 'pending' }
        if ($detail.Status -eq 410) {
            $err = if ($detail.Error) { $detail.Error } else { 'request is gone' }
            $fix = if ($detail.Fix) { $detail.Fix } else { 'post a new unlock request.' }
            return "gone:$err || $fix"
        }
        if (Test-EngineTransient -ErrorRecord $_ -Detail $detail) {
            throw "TRANSIENT: engine ciphertext poll failed (HTTP $($detail.Status)) -- the engine is erroring, not your approval."
        }
        if ($detail.Error) {
            throw "engine ciphertext poll failed (HTTP $($detail.Status)): $($detail.Error) -- $(if ($detail.Fix) { $detail.Fix } else { 'no fix given' })"
        }
        throw "engine ciphertext poll failed (HTTP $($detail.Status)) with an unreadable error body -- the engine is misbehaving."
    }
}

function Read-DeviceKey {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "device key file is missing: $Path -- mint a per-device API key with scope vault:request (see vault-unlock-request-README.md) and store its raw value in that file, owner-only."
    }
    $key = (Get-Content -LiteralPath $Path -Raw).Trim()
    if (-not $key -or ($key -split '\s').Count -ne 1) {
        throw "device key file $Path does not hold exactly one token -- it must hold the raw per-device API key and nothing else."
    }
    if ($key -notmatch '^(mchk|monitor)_(live|test)_[A-Za-z0-9_-]{43}$') {
        throw "device key in $Path does not look like a monitor API key (expected monitor_live_<43 base64url chars> or monitor_test_<...>) -- it was probably pasted wrong or is a different secret. mint a fresh per-device key with scope vault:request and store its raw value in that file."
    }
    return $key
}

$exitCode = 0
$rsa = $null
$lockPath = $null
$lockToken = $null
$phoneJob = $null
$phoneKeyFile = $null
$pwFile = $null
try {
    if ($TtlMinutes -le 0 -or $TtlMinutes -gt 720) {
        throw "-TtlMinutes must be 1..720 (got $TtlMinutes) -- a session longer than 12 hours is never what was asked for."
    }
    if ($TimeoutSeconds -le 0) {
        throw "-TimeoutSeconds must be positive (got $TimeoutSeconds)."
    }
    $phoneEnabled = -not $NoPhone.IsPresent -and ($env:VAULT_PHONE_APPROVAL -ne '0')
    $engineBase = $EngineBase
    if (-not $engineBase) { $engineBase = $env:MONITOR_ENGINE_BASE }
    if (-not $engineBase) { $engineBase = $script:EngineBaseDefault }
    if (-not $DeviceKeyFile) { $DeviceKeyFile = $env:MONITOR_DEVICE_KEY_FILE }
    if (-not $DeviceKeyFile) {
        $DeviceKeyFile = Join-Path (Join-Path (Get-MainframeAccountsDir) 'bitwarden') 'monitor-device.key'
    }
    $deviceKey = Read-DeviceKey -Path $DeviceKeyFile
    $hostName = $env:COMPUTERNAME
    if (-not $hostName) { $hostName = [System.Environment]::MachineName }

    # A fresh cached session means no approval at all, exactly like the
    # phone flow's first check.
    if (Test-VaultSession) {
        Write-Host 'vault session is already fresh -- no approval needed.' -ForegroundColor Green
        Write-Host 'VAULT-UNLOCKED'
        exit 0
    }

    $startUtc = [DateTime]::UtcNow
    $deadline = $startUtc.AddSeconds($TimeoutSeconds)

    # Single-flight: refuse loudly on a live lock (same file + JSON shape
    # as the phone flow). An expired lock is taken over and the takeover
    # is said out loud.
    $lockPath = Get-VaultApprovalLockPath
    $existing = Read-VaultApprovalLock -Path $lockPath
    if ($existing) {
        if ($existing.ExpiresAtUnix -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
            throw "another vault approval is already pending for this device (lock held since $($existing.StartedAtLocal) by $($existing.Host) / $($existing.Agent), context: '$($existing.Context)', sid $($existing.Sid)) -- refusing to send a second approval. approve or deny the pending one in the monitor, or wait for it to expire, then retry."
        }
        Write-MainframeWarning "taking over an expired approval lock -- the previous requester is gone."
        $null = Remove-VaultApprovalLock -Path $lockPath -Token $existing.Token
    }
    $lockToken = [guid]::NewGuid().ToString('N')
    $lockData = [ordered]@{
        token     = $lockToken
        pid       = $PID
        host      = $hostName
        context   = $Context
        agent     = $Agent
        model     = $Model
        startedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        expiresAt = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds).ToUnixTimeSeconds()
        state     = 'waiting'
        code      = $null
        sid       = $null
    }
    if (-not (Write-VaultApprovalLockFile -Path $lockPath -Data $lockData)) {
        throw 'another vault approval was started while this one was taking the lock -- refusing to send a second approval. approve or deny the pending one in the monitor, then retry.'
    }

    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $session = Get-VaultApprovalUrl -Rsa $rsa -PromptContext $Context -HostName $hostName `
        -Agent $Agent -Model $Model -ExpiresInSeconds $TimeoutSeconds
    $sid = $session.Sid
    $code = $session.Code
    $resolvedAgent = $session.Agent
    $resolvedModel = $session.Model
    $null = Set-VaultApprovalRequestDetails -Path $lockPath -Token $lockToken -Code $code -Sid $sid

    $resolvedServer = $null
    if ($phoneEnabled) {
        $topic = Get-VaultNtfyTopic
        $resolvedServer = Get-VaultNtfyServer
        $sent = Send-VaultApprovalNotification -Topic $topic -Url $session.Url -Code $code `
            -PromptContext $Context -HostName $hostName -Agent $resolvedAgent -Model $resolvedModel -Server $resolvedServer
        if (-not $sent) {
            # rule 8: no silent degradation. without the push the phone
            # never hears about this request.
            throw 'phone approval push failed, so the phone was never notified. the request was NOT sent to the engine. check the relay (a 429 here means the ntfy rate limit is tripped). no approval can arrive from the phone now.'
        }
        Write-Host "phone push sent -- verification code: [ $code ] (match the number on your phone)" -ForegroundColor Green
        # The phone wait runs in a background job as ONE long
        # Wait-VaultApprovalCiphertext call, so its tested-ciphertext set
        # survives across polls (a flood of fakes is worked through poll
        # by poll). The job needs the private key: a 0600 temp PEM,
        # deleted in finally.
        $phoneKeyFile = Join-Path ([IO.Path]::GetTempPath()) ("vault-req-key-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8)).pem")
        $pemBytes = [System.Text.Encoding]::ASCII.GetBytes(
            "-----BEGIN PRIVATE KEY-----`n" +
            [Convert]::ToBase64String($rsa.ExportPkcs8PrivateKey(), 'InsertLineBreaks') +
            "`n-----END PRIVATE KEY-----`n")
        [IO.File]::WriteAllBytes($phoneKeyFile, $pemBytes)
        Set-MainframeFileOwnerOnly -Path $phoneKeyFile
        $mainframePs1 = Join-Path $PSScriptRoot 'mainframe.ps1'
        $phoneJob = Start-Job -ScriptBlock {
            param($Ps1Path, $KeyFile, $Sid, $Timeout, $Server, $StartUtc)
            $ErrorActionPreference = 'Stop'
            $InformationPreference = 'SilentlyContinue'
            . $Ps1Path
            $jobRsa = [System.Security.Cryptography.RSA]::Create()
            $jobRsa.ImportFromPem([IO.File]::ReadAllText($KeyFile))
            try {
                $ct = Wait-VaultApprovalCiphertext -Sid $Sid -TimeoutSeconds $Timeout `
                    -StartTimeUtc $StartUtc -Rsa $jobRsa -Server $Server
                if ($ct) { Write-Output $ct }
            } finally {
                $jobRsa.Dispose()
            }
        } -ArgumentList $mainframePs1, $phoneKeyFile, $sid, $TimeoutSeconds, $resolvedServer, $startUtc
    }

    # ttlMinutes in the create payload is the REQUEST window (the engine
    # sets expires_at = now + ttlMinutes; 300 s budget -> 5), NOT the
    # session TTL -- that is applied locally at unlock time via
    # Set-VaultSessionKey, and the monitor approval page encrypts the
    # plain password, so no session TTL ever travels to the engine.
    $requestWindowMinutes = [Math]::Max(1, [Math]::Ceiling($TimeoutSeconds / 60))
    $payload = @{
        sid        = $sid
        code       = $code
        publicKey  = $session.Key
        host       = $hostName
        agent      = $resolvedAgent
        model      = $resolvedModel
        ctx        = $Context
        ttlMinutes = $requestWindowMinutes
        deviceId   = $hostName
    }
    try {
        Invoke-EngineCreate -Base $engineBase -DeviceKey $deviceKey -Payload $payload
    } catch {
        # the phone push already went out but the engine has no request --
        # stop the phone card offering a tap nobody hears.
        if ($phoneEnabled) {
            try { $null = Send-VaultRequestExpired -Sid $sid -HostName $hostName -Code $code -Server $resolvedServer } catch {}
        }
        throw
    }
    Write-Host "unlock requested in the monitor -- code [ $code ] (approve it there; expires in ${TimeoutSeconds}s)" -ForegroundColor Cyan

    $plain = $null
    $channel = $null
    $timedOut = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        # 1. engine poll (transient errors retry until the budget ends)
        try {
            $polled = Invoke-EnginePollOnce -Base $engineBase -DeviceKey $deviceKey -Sid $sid
            if ($polled.StartsWith('gone:')) {
                $gone = $polled.Substring(5) -split ' \|\| ', 2
                $goneErr = $gone[0]
                $goneFix = if ($gone.Count -gt 1) { $gone[1] } else { 'post a new unlock request.' }
                if ($goneErr -like '*denied*' -or $goneErr -like '*expired*') {
                    throw "engine says the request is gone: $goneErr -- $goneFix"
                }
                # already-fetched: only a fresh local session means
                # another agent completed the unlock; anything else is
                # a loud failure, never a silent reuse.
                if (Test-VaultSession) {
                    $channel = 'already-unlocked'
                    break
                }
                throw "engine says the request is gone: $goneErr -- $goneFix"
            }
            if ($polled.StartsWith('got:')) {
                $ct = $polled.Substring(4)
                $plain = Decrypt-VaultApprovalCiphertext -Rsa $rsa -Ciphertext $ct
                $channel = 'monitor'
                break
            }
        } catch {
            $msg = ''
            try { $msg = $_.Exception.Message } catch { $msg = '' }
            if ($msg -like 'TRANSIENT:*') {
                Write-MainframeWarning "$msg retrying until the budget ends."
            } else {
                throw
            }
        }

        # 2. phone job: has the one long wait finished?
        if ($phoneJob) {
            $jobState = (Get-Job -Id $phoneJob.Id -ErrorAction SilentlyContinue).State
            if ($jobState -eq 'Completed') {
                $out = Receive-Job -Id $phoneJob.Id -ErrorAction SilentlyContinue
                if ($out -eq '__SESSION_ALREADY_UNLOCKED__') {
                    $channel = 'already-unlocked'
                    break
                }
                if ($out) {
                    $plain = Decrypt-VaultApprovalCiphertext -Rsa $rsa -Ciphertext ([string]$out)
                    $channel = 'phone'
                    break
                }
                # job finished with no output: the phone wait timed out on
                # its side; the engine leg keeps running to the deadline.
                $phoneJob = $null
            } elseif ($jobState -eq 'Failed') {
                Write-MainframeWarning 'the phone wait job failed -- the phone approval will not be heard. approve in the monitor instead.'
                $phoneJob = $null
            }
        }

        # 3. another agent unlocked while we waited
        if (Test-VaultSession) {
            $channel = 'already-unlocked'
            break
        }
        Start-Sleep -Seconds $script:EnginePollSeconds
    }
    if (-not $channel) { $timedOut = $true }
    if ($timedOut) {
        if ($phoneEnabled) {
            try { $null = Send-VaultRequestExpired -Sid $sid -HostName $hostName -Code $code -Server $resolvedServer } catch {}
        }
        Write-RequestError "approval timed out after $TimeoutSeconds seconds -- no approval arrived from the monitor or the phone. the engine request has expired; request a new unlock."
        exit 2
    }
    if ($channel -eq 'already-unlocked') {
        Write-Host 'vault was unlocked by another agent -- reusing the fresh session.' -ForegroundColor Green
        Write-Host 'VAULT-UNLOCKED'
        exit 0
    }

    # $plain is the master password (Decrypt- already handled the JSON
    # {pw, ttl} shape and clamped the TTL). bw unlock mirrors the block in
    # mainframe.ps1: status check, --passwordfile, Set-VaultSessionKey.
    Write-Host "approval received via $channel -- unlocking." -ForegroundColor Green
    $statusVal = $null
    try {
        $statusRaw = & $BwPath status 2>$null | Out-String
        if ($statusRaw) { $statusVal = ($statusRaw | ConvertFrom-Json).status }
    } catch {}
    if ($statusVal -eq 'unauthenticated') {
        throw 'bw is logged out (it wiped its own state) -- an unlock cannot fix that, a full login is needed. run mainframe.ps1 vault unlock once to log in again, then retry.'
    }
    $pwFile = New-VaultPasswordFile -Password $plain
    try {
        $unlockOut = @(& $BwPath unlock --raw --passwordfile $pwFile 2>&1)
        $rawKey = $unlockOut | Where-Object { $_ -is [string] -and $_ -match '^[A-Za-z0-9+/=]{20,}$' } | Select-Object -Last 1
        if (-not $rawKey) {
            throw "bw unlock did not return a valid session key: $($unlockOut -join ' ') -- the approval may have carried the wrong password, or the vault is in an unexpected state. the session was NOT written."
        }
        $ttl = Get-VaultApprovedTtlMinutes
        if ($ttl -le 0) { $ttl = $TtlMinutes }
        $null = Set-VaultSessionKey -SessionKey $rawKey -TtlMinutes $ttl
        $env:BW_SESSION = $rawKey.Trim()
        # last-approval record, same shape as the phone flow + channel.
        try {
            $accountsDir = Join-Path (Get-MainframeAccountsDir) 'bitwarden'
            if (-not (Test-Path -LiteralPath $accountsDir)) {
                $null = New-Item -ItemType Directory -Force -Path $accountsDir -ErrorAction SilentlyContinue
            }
            $lastApprovalFile = Join-Path $accountsDir 'last-approval.json'
            $lastApproval = [ordered]@{
                at      = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
                agent   = $resolvedAgent
                model   = $resolvedModel
                context = $Context
                host    = $hostName
                code    = $code
                state   = 'approved'
                channel = $channel
            }
            Write-MainframePrivateFile -Path $lastApprovalFile -Content ($lastApproval | ConvertTo-Json -Compress) | Out-Null
        } catch {}
    } finally {
        Remove-VaultPasswordFile -Path $pwFile
        $plain = $null
    }
    Write-Host 'vault unlocked successfully.' -ForegroundColor Green
    Write-Host 'VAULT-UNLOCKED'
    exit 0
} catch {
    Write-RequestError "$_"
    $exitCode = 1
} finally {
    if ($phoneJob) {
        try { Stop-Job -Id $phoneJob.Id -ErrorAction SilentlyContinue | Out-Null } catch {}
        try { Remove-Job -Id $phoneJob.Id -Force -ErrorAction SilentlyContinue | Out-Null } catch {}
    }
    if ($phoneKeyFile -and (Test-Path -LiteralPath $phoneKeyFile)) {
        try {
            $bytes = [IO.File]::ReadAllBytes($phoneKeyFile)
            [Array]::Clear($bytes, 0, $bytes.Length)
            [IO.File]::WriteAllBytes($phoneKeyFile, $bytes)
        } catch {}
        Remove-Item -LiteralPath $phoneKeyFile -Force -ErrorAction SilentlyContinue
    }
    if ($rsa) { $rsa.Dispose() }
    if ($lockPath -and $lockToken) {
        # only our own lock is removed; a takeover is left alone.
        $null = Remove-VaultApprovalLock -Path $lockPath -Token $lockToken
    }
}
exit $exitCode
