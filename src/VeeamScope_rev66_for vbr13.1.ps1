#Requires -Version 5.1
<#
.SYNOPSIS
    VeeamScope - Backup Infrastructure Intelligence
    Runs a local web server on http://localhost:8088 that proxies
    requests to VBR REST API (bypassing CORS and self-signed cert issues).

.USAGE
    Right-click > Run with PowerShell   (or in PS console: .\VeeamHealthCheck.ps1)
    Then open:  http://localhost:8088
#>

param(
    [int]$ListenPort = 8088,
    # Walk every NAS share file by file to count files and folders. This can take a long time on
    # large shares; without it the share size is taken from the latest backup task in VBR.
    [switch]$BrowseNasShares
)

# REST API revision sent in the x-api-version header of every request
$script:ApiVersion = '1.3-rev2'

# ── SSL bypass — works on both PS 5.1 (.NET Framework) and PS 7+ (.NET Core) ──
$vbrHttpSource = @"
using System;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;

public class VbrHttp {
    private static readonly HttpClient _client;

    static VbrHttp() {
        var handler = new HttpClientHandler();
        handler.ServerCertificateCustomValidationCallback =
            (HttpRequestMessage msg, X509Certificate2 cert, X509Chain chain, SslPolicyErrors errors) => true;
        _client = new HttpClient(handler);
        _client.Timeout = TimeSpan.FromSeconds(60);
    }

    public static string Post(string url, string body, string contentType, string apiVersion) {
        var req = new HttpRequestMessage(HttpMethod.Post, url);
        req.Content = new StringContent(body, System.Text.Encoding.UTF8, contentType);
        req.Headers.TryAddWithoutValidation("x-api-version", apiVersion);
        var resp = _client.SendAsync(req).Result;
        return resp.Content.ReadAsStringAsync().Result;
    }

    public static string Get(string url, string token, string apiVersion) {
        var req = new HttpRequestMessage(HttpMethod.Get, url);
        req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
        req.Headers.TryAddWithoutValidation("x-api-version", apiVersion);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        var resp = _client.SendAsync(req).Result;
        resp.EnsureSuccessStatusCode();
        return resp.Content.ReadAsStringAsync().Result;
    }

    public static string PostApi(string url, string body, string token, string apiVersion) {
        var req = new HttpRequestMessage(HttpMethod.Post, url);
        req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
        req.Headers.TryAddWithoutValidation("x-api-version", apiVersion);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        if (!String.IsNullOrEmpty(body))
            req.Content = new StringContent(body, System.Text.Encoding.UTF8, "application/json");
        var resp = _client.SendAsync(req).Result;
        resp.EnsureSuccessStatusCode();
        return resp.Content.ReadAsStringAsync().Result;
    }
}
"@
if (-not ('VbrHttp' -as [type])) {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    try {
        Add-Type -TypeDefinition $vbrHttpSource -ErrorAction Stop
    } catch {
        # Windows PowerShell 5.1 (.NET Framework) does not reference System.Net.Http by default.
        Add-Type -AssemblyName System.Net.Http
        Add-Type -TypeDefinition $vbrHttpSource -ReferencedAssemblies ([System.Net.Http.HttpClient].Assembly.Location)
    }
}
####
insert html 
###
'@

# ── Headless browser for direct PDF save (Edge first, then Chrome/Chromium) ──
function Find-PdfBrowser {
    $candidates = @()
    foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:LOCALAPPDATA)) {
        if (-not $base) { continue }
        $candidates += (Join-Path $base 'Microsoft\Edge\Application\msedge.exe')
    }
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if (-not $base) { continue }
        $candidates += (Join-Path $base 'Google\Chrome\Application\chrome.exe')
    }
    foreach ($exe in @('msedge.exe', 'chrome.exe')) {
        foreach ($hive in @('HKLM:', 'HKCU:')) {
            try {
                $v = (Get-ItemProperty -Path "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe" -ErrorAction Stop).'(default)'
                if ($v) { $candidates += $v.Trim('"') }
            } catch { }
        }
    }
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    foreach ($name in @('msedge', 'microsoft-edge', 'google-chrome', 'chromium', 'chromium-browser')) {
        $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
    }
    return $null
}

# ── HTTP Listener / Proxy ────────────────────────────────────────────────────
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$ListenPort/")
try {
    $listener.Start()
} catch {
    Write-Host ""
    Write-Host "  Could not start the local web server on port $ListenPort." -ForegroundColor Red
    Write-Host "  $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "  If another program (or another VeeamScope window) uses this port, close it or run:" -ForegroundColor Yellow
    Write-Host "      .\$(Split-Path -Leaf $PSCommandPath) -ListenPort 8089" -ForegroundColor Yellow
    Write-Host ""
    return
}

Write-Host ""
Write-Host "  ╔══════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "  ║   Veeam Health Check — REST API Dashboard   ║" -ForegroundColor Cyan
Write-Host "  ╠══════════════════════════════════════════════╣" -ForegroundColor Cyan
Write-Host ("  ║  Open:  {0,-37}║" -f "http://localhost:$ListenPort") -ForegroundColor Green
Write-Host "  ║  Stop:  Press Ctrl+C in this window         ║" -ForegroundColor Yellow
Write-Host "  ╚══════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""

# Auto-open browser
Start-Process "http://localhost:$ListenPort"


function Invoke-VbrApiPost {
    param($BaseUrl, $Token, $Path, $Body)
    try {
        $bodyJson = if ($null -ne $Body) { ConvertTo-Json -InputObject $Body -Depth 20 -Compress } else { '' }
        $json = [VbrHttp]::PostApi("$BaseUrl$Path", $bodyJson, $Token, $script:ApiVersion)
        $obj = $json | ConvertFrom-Json
        if ($obj -and $obj.PSObject.Properties['errorCode']) {
            return @{ _error = "$($obj.errorCode): $($obj.message)" }
        }
        return $obj
    } catch {
        return @{ _error = $_.Exception.Message }
    }
}

function Get-VbrUnstructuredShareStats {
    param([string]$BaseUrl, [string]$Token, $Share)

    $stat = [ordered]@{
        id = [string]$Share.id
        name = [string]$Share.name
        path = [string]$Share.path
        type = [string]$Share.type
        totalSizeBytes = [long]0
        filesCount = [long]0
        foldersCount = [long]0
        browseStatus = 'Unable to Check'
        error = $null
    }

    $browse = $null
    try {
        $browse = Invoke-VbrApiPost -BaseUrl $BaseUrl -Token $Token `
            -Path "/api/v1/inventory/unstructuredDataServers/$($Share.id)/startBrowse?timeout=10" -Body $null
        if ($browse -is [hashtable] -and $browse.ContainsKey('_error')) { throw $browse._error }
        if (-not $browse.sessionId -or -not $browse.rootPath) {
            throw 'startBrowse response did not contain sessionId/rootPath.'
        }

        $sessionId = [string]$browse.sessionId
        $visited = New-Object 'System.Collections.Generic.HashSet[string]'
        $pageSize = 200

        function Visit-VbrShareFolder {
            param([string]$FolderPath, [int]$Depth)
            if ($Depth -gt 64) { return }
            if (-not $visited.Add($FolderPath.ToLowerInvariant())) { return }

            $skip = 0
            $total = $null
            do {
                $body = @{
                    path = $FolderPath
                    pagination = @{ skip = $skip; limit = $pageSize }
                }
                $page = Invoke-VbrApiPost -BaseUrl $BaseUrl -Token $Token `
                    -Path "/api/v1/inventory/unstructuredDataServers/sessions/$sessionId/browse" -Body $body
                if ($page -is [hashtable] -and $page.ContainsKey('_error')) { throw $page._error }

                $entries = @($page.items)
                foreach ($entry in $entries) {
                    $itemType = [string]$entry.itemType
                    if (-not $itemType) { $itemType = [string]$entry.type }

                    if ($itemType -ieq 'File') {
                        $stat.filesCount++
                        if ($null -ne $entry.size) { $stat.totalSizeBytes += [long]$entry.size }
                    }
                    elseif ($itemType -ieq 'Folder') {
                        $stat.foldersCount++
                        if ($entry.fullName) {
                            Visit-VbrShareFolder -FolderPath ([string]$entry.fullName) -Depth ($Depth + 1)
                        }
                    }
                }

                if ($null -eq $total) {
                    $total = if ($page.pagination -and $null -ne $page.pagination.total) {
                        [int]$page.pagination.total
                    } else { $entries.Count }
                }
                $skip += $entries.Count
                if ($entries.Count -eq 0) { break }
            } while ($skip -lt $total)
        }

        Visit-VbrShareFolder -FolderPath ([string]$browse.rootPath) -Depth 0
        $stat.browseStatus = 'Success'
    }
    catch {
        $stat.error = $_.Exception.Message
        $stat.browseStatus = 'Unable to Check'
        $stat.totalSizeBytes = $null
        $stat.filesCount = $null
        $stat.foldersCount = $null
    }
    finally {
        if ($browse -and $browse.sessionId) {
            try {
                $null = Invoke-VbrApiPost -BaseUrl $BaseUrl -Token $Token `
                    -Path "/api/v1/inventory/unstructuredDataServers/sessions/$($browse.sessionId)/stop" -Body $null
            } catch { }
        }
    }
    return [PSCustomObject]$stat
}

function Invoke-VbrApi {
    param($BaseUrl, $Token, $Path)
    try {
        $json = [VbrHttp]::Get("$BaseUrl$Path", $Token, $script:ApiVersion)
        $obj = $json | ConvertFrom-Json
        if ($obj -and $obj.PSObject.Properties['errorCode']) {
            return @{ _error = "$($obj.errorCode): $($obj.message)" }
        }
        return $obj
    } catch {
        return @{ _error = $_.Exception.Message }
    }
}

while ($listener.IsListening) {
    try { $ctx = $listener.GetContext() } catch { break }
    $req  = $ctx.Request
    $resp = $ctx.Response
    try {

    $path = $req.Url.LocalPath

    # ── Serve dashboard HTML ────────────────────────────────────────────────
    if ($path -eq '/' -or $path -eq '/index.html') {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($HTML)
        $resp.ContentType     = 'text/html; charset=utf-8'
        $resp.ContentLength64 = $bytes.Length
        $resp.OutputStream.Write($bytes, 0, $bytes.Length)
        $resp.OutputStream.Close()
        continue
    }

    # ── Proxy API connect call ──────────────────────────────────────────────
    if ($path -eq '/api/connect' -and $req.HttpMethod -eq 'POST') {
        try {
            $body = New-Object System.IO.StreamReader($req.InputStream)
            $json = $body.ReadToEnd() | ConvertFrom-Json

            $host2 = $json.host
            $port2 = $json.port
            $user2 = $json.user
            $pass2 = $json.pass

            $baseUrl = "https://${host2}:${port2}"

            # Auth
            $authBody = "grant_type=password&username=$([Uri]::EscapeDataString($user2))&password=$([Uri]::EscapeDataString($pass2))"
            $authJson = [VbrHttp]::Post("$baseUrl/api/oauth2/token", $authBody, "application/x-www-form-urlencoded", $script:ApiVersion)
            $authResp = $authJson | ConvertFrom-Json
            if (-not $authResp.access_token) { throw "Auth failed: $authJson" }
            $token = $authResp.access_token

            $script:vbrToken   = $token
            $script:vbrBaseUrl = $baseUrl
            $script:vbrUser    = $user2
            $script:vbrPass    = $pass2
            Write-Host "  [OK] Authenticated to ${host2}:${port2} as $user2" -ForegroundColor Green

            # Fetch all endpoints
            $endpoints = @{
                license      = '/api/v1/license'
                licenseInstances = '/api/v1/license/instances?limit=200'
                licenseCapacity  = '/api/v1/license/capacity'
                licenseSockets   = '/api/v1/license/sockets?limit=200'
                serverInfo   = '/api/v1/serverInfo'
                serverTime   = '/api/v1/serverTime'
                configBackup = '/api/v1/configBackup'
                proxies      = '/api/v1/backupInfrastructure/proxies?limit=200'
                repos        = '/api/v1/backupInfrastructure/repositories?limit=200&excludeExtents=false'
                sobr         = '/api/v1/backupInfrastructure/scaleOutRepositories?limit=200'
                managed      = '/api/v1/backupInfrastructure/managedServers?limit=200'
                sessions     = '/api/v1/sessions?limit=500&orderAsc=false'
                malware          = '/api/v1/malwareDetection/events?limit=200'
                backupObjects    = '/api/v1/backupObjects?limit=200'
                repoStates       = '/api/v1/backupInfrastructure/repositories/states?limit=200'
                taskSessions     = '/api/v1/taskSessions?limit=200&orderAsc=false'
                jobStates             = '/api/v1/jobs/states?limit=200'
                trafficRules          = '/api/v1/trafficRules'
                inventoryVmware       = '/api/v1/inventory/vmware/hosts'
                inventoryUnstructured = '/api/v1/inventory/unstructuredDataServers'
                inventoryEntra        = '/api/v1/inventory/entraId/tenants'
                # ── Additional REST-only inventory and configuration endpoints ──
                backups               = '/api/v1/backups?limit=200'
                restorePoints         = '/api/v1/restorePoints?limit=200&orderAsc=false'
                replicas              = '/api/v1/replicas?limit=200'
                credentials           = '/api/v1/credentials?limit=200'
                cloudCredentials      = '/api/v1/cloudCredentials?limit=200'
                encryptionPasswords   = '/api/v1/encryptionPasswords?limit=200'
                globalExclusions      = '/api/v1/globalExclusions/vm?limit=200'
                generalOptions        = '/api/v1/generalOptions'
                emailSettings         = '/api/v1/generalOptions/emailSettings'
                notifications         = '/api/v1/generalOptions/notifications'
                eventForwarding       = '/api/v1/generalOptions/eventForwarding'
                jobInventory          = '/api/v1/jobs?limit=200'
                # ── Malware Detection endpoints verified against VBR REST API 1.3-rev2 documentation ──
                malwareFileMasks      = '/api/v1/malwareDetection/settings/fileDetection/suspiciousFileMasks'
                malwareTrustedExt     = '/api/v1/malwareDetection/settings/fileDetection/allowedTrustedExtensions'
                malwareIoc            = '/api/v1/malwareDetection/settings/fileDetection/indicatorsOfCompromise'
                malwareYara           = '/api/v1/malwareDetection/yaraRules'
                malwareObjects        = '/api/v1/malwareDetection/backupObjects'
                securityUsers        = '/api/v1/security/users?limit=200'
                securitySettings     = '/api/v1/security/settings'
                mfa                   = '/api/v1/security/settings'
                malwareSettings       = '/api/v1/malwareDetection/settings/general'
                securityAnalyzer      = '/api/v1/securityAnalyzer/bestPractices'
                securityLastRun       = '/api/v1/securityAnalyzer/lastRun'
                # ── Health-check additions (VBR REST API 1.3-rev2, read-only GET operations) ──
                serverCertificate     = '/api/v1/serverCertificate'
                mountServers          = '/api/v1/backupInfrastructure/mountServers?limit=200'
                agentProtectionGroups = '/api/v1/agents/protectionGroups?limit=200'
                agentEntities         = '/api/v1/agents/discoveredEntities?limit=1000'
            }

            # Endpoints whose path differs between revisions: used only if the primary path above fails
            $fallbackEndpoints = @{
                inventoryUnstructured = '/api/v1/inventory/unstructureddata'
                inventoryEntra        = '/api/v1/inventory/entra'
            }

            $result = @{}
            foreach ($k in $endpoints.Keys) {
                Write-Host "  [..] Fetching $k" -ForegroundColor DarkGray
                $result[$k] = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $endpoints[$k]
            }

            # Linux Software Appliance HA inventory. Windows VBR deliberately skips this request.
            # Read-only operation: Get High Availability Cluster (VBR REST API 1.3-rev2).
            if ($result['serverInfo'] -and $result['serverInfo'].platform -eq 'Linux') {
                Write-Host "  [..] Fetching Linux appliance HA cluster" -ForegroundColor DarkGray
                $haResponse = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path '/api/v1/highAvailabilityCluster'
                $result['haCluster'] = $haResponse
            }

            # Restore point age (RPO): page through the newest restore points until the
            # page reaches points older than 8 days (max 5000). Only the fields needed for
            # the RPO check are kept, so the HTML snapshot stays small.
            $rpCutoff = (Get-Date).ToUniversalTime().AddDays(-8)
            $rpRows = @(); $rpSkip = 0; $rpFailed = $false
            do {
                $rpPage = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path ('/api/v1/restorePoints?skip={0}&limit=500&orderAsc=false' -f $rpSkip)
                if ($rpPage -is [hashtable] -and $rpPage.ContainsKey('_error')) { $rpFailed = $true; break }
                $rpPageRows = @($rpPage.data)
                $rpRows += @($rpPageRows | ForEach-Object {
                    [pscustomobject]@{ id = $_.id; name = $_.name; creationTime = $_.creationTime; backupObjectId = $_.backupObjectId; backupId = $_.backupId; platformName = $_.platformName; type = $_.type; malwareStatus = $_.malwareStatus }
                })
                $rpSkip += 500
                $oldest = $null
                if ($rpPageRows.Count -gt 0) { try { $oldest = ([datetime]$rpPageRows[-1].creationTime).ToUniversalTime() } catch { $oldest = $null } }
            } while ($rpPageRows.Count -eq 500 -and $rpRows.Count -lt 5000 -and ($null -eq $oldest -or $oldest -gt $rpCutoff))
            if ($rpFailed -and $rpRows.Count -eq 0) { $result['restorePointsRecent'] = $rpPage }
            else { $result['restorePointsRecent'] = @{ data = @($rpRows); cutoffUtc = $rpCutoff.ToString('o') } }

            # Backup session summary (last 30 days, data-protection sessions only).
            # System tasks (configuration resynchronize, discovery, retention, ...) are excluded so the
            # success rate reflects backups. Sessions are paged in batches of 1000 (max 20000) and
            # summarised here, so the browser only receives daily/per-job totals and the latest problems.
            $protTypes = @('BackupJob','BackupCopyJob','ReplicaJob','AgentBackup','AgentPolicy','EndpointBackup','SqlLogBackup','OracleLogBackup','PostgreSqlLogBackup','CopyBackup','UnstructuredDataBackupCopy','PlatformBackupJob','PlatformSnapshotJob','PlatformSnapshotCopyJob','ArchiveBackup')
            $sumSinceUtc = (Get-Date).ToUniversalTime().AddDays(-30)
            $sumSince = [Uri]::EscapeDataString($sumSinceUtc.ToString('yyyy-MM-ddTHH:mm:ssZ'))
            $typeQs = ($protTypes | ForEach-Object { 'typeFilter=' + $_ }) -join '&'
            $sumMax = 20000; $sumPage = 1000
            $daily = @{}; $perJob = @{}; $problems = New-Object System.Collections.ArrayList
            $bkList = New-Object System.Collections.ArrayList
            $sumCount = 0; $sumOk = 0; $sumWarn = 0; $sumFail = 0; $sumOther = 0
            $oldestSeen = $null; $newestSeen = $null; $sumMode = 'server-filtered'; $sumError = $null
            $toDate = {
                param($v)
                if ($v -is [datetime]) { return $v.ToUniversalTime() }
                try { return ([datetimeoffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime } catch { return $null }
            }
            foreach ($attempt in 1..2) {
                $skip = 0; $pagesOk = $true
                do {
                    $q = if ($attempt -eq 1) { "/api/v1/sessions?skip=$skip&limit=$sumPage&orderColumn=CreationTime&orderAsc=false&createdAfterFilter=$sumSince&$typeQs" }
                         else { "/api/v1/sessions?skip=$skip&limit=$sumPage&orderColumn=CreationTime&orderAsc=false&createdAfterFilter=$sumSince" }
                    $pg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $q
                    if ($pg -is [hashtable] -and $pg.ContainsKey('_error')) { $pagesOk = $false; $sumError = $pg._error; break }
                    $rows = @($pg.data)
                    foreach ($s in $rows) {
                        $stype = [string]$s.sessionType
                        if ($protTypes -notcontains $stype) { continue }
                        if ($bkList.Count -lt 500) { [void]$bkList.Add($s) }
                        $res = if ($s.result -and $s.result.PSObject.Properties['result']) { [string]$s.result.result } else { [string]$s.result }
                        $t = & $toDate $s.creationTime
                        $sumCount++
                        if ($t) {
                            if ($null -eq $oldestSeen -or $t -lt $oldestSeen) { $oldestSeen = $t }
                            if ($null -eq $newestSeen -or $t -gt $newestSeen) { $newestSeen = $t }
                            $dk = $t.ToLocalTime().ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                            if (-not $daily.ContainsKey($dk)) { $daily[$dk] = @{ ok = 0; warn = 0; fail = 0 } }
                        }
                        $jobName = ([string]$s.name) -replace '\s*\((Incremental|Full|Synthetic Full|Active Full|Transform|Retry\s*\d*)\)\s*$', ''
                        $jk = $jobName.Trim().ToLowerInvariant()
                        if (-not $perJob.ContainsKey($jk)) { $perJob[$jk] = @{ name = $jobName.Trim(); type = $stype; total = 0; ok = 0; warn = 0; fail = 0; last = $null; lastResult = $null; durSum = 0.0; durN = 0; lastDur = $null } }
                        $e = $perJob[$jk]; $e.total++
                        $dur = $null; $te = & $toDate $s.endTime
                        if ($t -and $te -and $te -gt $t -and $res -match '^(Success|Warning|Failed)$') { $dur = ($te - $t).TotalSeconds; $e.durSum += $dur; $e.durN++ }
                        switch -Regex ($res) {
                            '^Success$' { $sumOk++; $e.ok++; if ($t) { $daily[$dk].ok++ } }
                            '^Warning$' { $sumWarn++; $e.warn++; if ($t) { $daily[$dk].warn++ } }
                            '^Failed$'  { $sumFail++; $e.fail++; if ($t) { $daily[$dk].fail++ } }
                            default     { $sumOther++ }
                        }
                        if ($t -and ($null -eq $e.last -or $t -gt $e.last)) { $e.last = $t; $e.lastResult = $res; $e.lastDur = $dur }
                        if ($res -match '^(Warning|Failed)$' -and $problems.Count -lt 100) {
                            [void]$problems.Add([ordered]@{ id = [string]$s.id; name = [string]$s.name; sessionType = $stype; creationTime = $s.creationTime; endTime = $s.endTime; result = @{ result = $res; message = [string]$s.result.message } })
                        }
                    }
                    $skip += $sumPage
                    Write-Host "  [..] Backup sessions (last 30 days): $sumCount collected" -ForegroundColor DarkGray
                } while ($rows.Count -eq $sumPage -and $skip -lt $sumMax)
                if ($pagesOk) { if ($attempt -eq 2) { $sumMode = 'client-filtered' }; break }
                Write-Host "  [..] Session type filter not accepted ($sumError) - retrying without it" -ForegroundColor DarkGray
                $daily = @{}; $perJob = @{}; $problems.Clear(); $bkList.Clear(); $sumCount = 0; $sumOk = 0; $sumWarn = 0; $sumFail = 0; $sumOther = 0; $oldestSeen = $null; $newestSeen = $null
            }
            if ($pagesOk) {
                Write-Host "  [OK] Backup sessions (last 30 days): $sumCount ($sumOk success, $sumWarn warning, $sumFail failed)" -ForegroundColor Green
                $result['sessionSummary'] = [ordered]@{
                    mode = $sumMode
                    sinceUtc = $sumSinceUtc.ToString('o')
                    truncated = ($skip -ge $sumMax)
                    count = $sumCount; success = $sumOk; warning = $sumWarn; failed = $sumFail; other = $sumOther
                    oldestUtc = if ($oldestSeen) { $oldestSeen.ToString('o') } else { $null }
                    newestUtc = if ($newestSeen) { $newestSeen.ToString('o') } else { $null }
                    daily = @($daily.GetEnumerator() | Sort-Object Name | ForEach-Object { [ordered]@{ date = $_.Name; ok = $_.Value.ok; warn = $_.Value.warn; fail = $_.Value.fail } })
                    perJob = @($perJob.Values | ForEach-Object { [ordered]@{ name = $_.name; type = $_.type; total = $_.total; ok = $_.ok; warn = $_.warn; fail = $_.fail; last = if ($_.last) { $_.last.ToString('o') } else { $null }; lastResult = $_.lastResult; avgDur = if ($_.durN -gt 0) { [math]::Round($_.durSum / $_.durN) } else { $null }; runs = $_.durN; lastDur = if ($null -ne $_.lastDur) { [math]::Round($_.lastDur) } else { $null } } })
                    problems = @($problems)
                }
                # Sessions page: show the newest 500 backup sessions instead of the newest 500 sessions of all
                # types (system resync/discovery tasks would otherwise push most backup sessions out of the list).
                $curSess = $result['sessions']
                $curBk = 0
                if ($curSess -and -not ($curSess -is [hashtable] -and $curSess.ContainsKey('_error'))) { $curBk = @($curSess.data | Where-Object { $protTypes -contains [string]$_.sessionType }).Count }
                if ($bkList.Count -gt 0 -and $bkList.Count -ge $curBk) {
                    $result['sessions'] = @{ data = @($bkList); pagination = @{ total = $bkList.Count; count = $bkList.Count }; backupOnly = $true }
                    Write-Host "  [OK] Sessions list: newest $($bkList.Count) backup sessions" -ForegroundColor Green
                }
            } else {
                $result['sessionSummary'] = @{ _error = $sumError }
            }

            # Session logs for the most recent warning/failed sessions only (max 8),
            # so the report can show the failing step instead of a one-line message.
            # Read-only operation: Get Session Logs (GET /api/v1/sessions/{id}/logs).
            $sessionLogRows = @()
            $sessResp = $result['sessions']
            if ($sessResp -and -not ($sessResp -is [hashtable] -and $sessResp.ContainsKey('_error'))) {
                $problemSessions = @(@($sessResp.data) | Where-Object {
                    $r = if ($_.result -and $_.result.result) { [string]$_.result.result } else { [string]$_.result }
                    $r -match '^(Warning|Failed)$'
                } | Select-Object -First 8)
                foreach ($ps in $problemSessions) {
                    if (-not $ps.id) { continue }
                    Write-Host "  [..] Fetching log for session $($ps.name)" -ForegroundColor DarkGray
                    $logResp = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path ('/api/v1/sessions/{0}/logs' -f [Uri]::EscapeDataString([string]$ps.id))
                    if ($logResp -is [hashtable] -and $logResp.ContainsKey('_error')) { continue }
                    $records = @($logResp.records)
                    if ($records.Count -eq 0) { $records = @($logResp.data) }
                    $bad = @($records | Where-Object { [string]$_.status -match 'Fail|Warn|Error' } | Select-Object -First 5 | ForEach-Object {
                        @{ status = [string]$_.status; title = [string]$_.title; description = [string]$_.description; time = $_.updateTime }
                    })
                    $sessionLogRows += @{ sessionId = [string]$ps.id; name = [string]$ps.name; records = @($bad) }
                }
            }
            $result['sessionLogs'] = @{ data = @($sessionLogRows) }

            # RBAC role enrichment: VBR 13 REST API returns assigned roles in
            # /api/v1/security/users as roles[].name. If a particular object
            # has no embedded role data, query its documented per-object roles endpoint.
            $securityUsersResponse = $result['securityUsers']
            if ($securityUsersResponse -is [hashtable] -and -not $securityUsersResponse.ContainsKey('_error')) {
                $securityUserRows = @($securityUsersResponse.data)
                if ($securityUserRows.Count -eq 0 -and $securityUsersResponse -is [System.Array]) {
                    $securityUserRows = @($securityUsersResponse)
                }
                foreach ($securityUser in $securityUserRows) {
                    $assignedRoles = @($securityUser.roles)
                    if ($assignedRoles.Count -eq 0 -and $securityUser.id) {
                        $rolePath = '/api/v1/security/users/{0}/roles' -f [Uri]::EscapeDataString([string]$securityUser.id)
                        $roleResponse = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $rolePath
                        if ($roleResponse -isnot [hashtable] -or -not $roleResponse.ContainsKey('_error')) {
                            $assignedRoles = @($roleResponse.roles)
                        }
                    }
                    $roleNames = @($assignedRoles | ForEach-Object { $_.name } | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                    $roleDescriptions = @($assignedRoles | ForEach-Object { $_.description } | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                    $securityUser | Add-Member -NotePropertyName role -NotePropertyValue ($roleNames -join ', ') -Force
                    $securityUser | Add-Member -NotePropertyName roleDescription -NotePropertyValue ($roleDescriptions -join '; ') -Force
                    $securityUser | Add-Member -NotePropertyName roleSource -NotePropertyValue $(if (@($securityUser.roles).Count -gt 0) { 'Users endpoint' } elseif ($roleNames.Count -gt 0) { 'User roles endpoint' } else { 'Not returned by API' }) -Force
                }
                if ($securityUsersResponse -is [hashtable]) {
                    $securityUsersResponse['data'] = @($securityUserRows)
                    $result['securityUsers'] = $securityUsersResponse
                }
            }

            # Retrieve every page of WAN Accelerator inventory. Keep an API error distinct
            # from an empty successful collection so the UI never reports false absence.
            $wanRows = @()
            $wanSkip = 0
            $wanFailed = $false
            do {
                $wanPage = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path ("/api/v1/backupInfrastructure/wanAccelerators?skip={0}&limit=200" -f $wanSkip)
                if ($wanPage -is [hashtable] -and $wanPage.ContainsKey('_error')) {
                    $result['wanAccelerators'] = $wanPage
                    $wanFailed = $true
                    break
                }
                $wanPageRows = @($wanPage.data)
                if ($wanPage -is [System.Array]) { $wanPageRows = @($wanPage) }
                $wanRows += $wanPageRows
                $wanSkip += 200
            } while ($wanPageRows.Count -eq 200)
            if (-not $wanFailed) { $result['wanAccelerators'] = @{ data = @($wanRows) } }

            # Retrieve all pages for license instance and socket inventories.
            # Each optional collection is isolated so one endpoint failure does not
            # interrupt the remaining VBR data collection.
            foreach ($licenseCollection in @(
                @{ Key = 'licenseInstances'; Path = '/api/v1/license/instances' },
                @{ Key = 'licenseSockets'; Path = '/api/v1/license/sockets' }
            )) {
                $allLicenseRows = @()
                $skip = 0
                do {
                    $pagePath = '{0}?skip={1}&limit=200' -f $licenseCollection.Path, $skip
                    $page = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $pagePath
                    if ($page -is [hashtable] -and $page.ContainsKey('_error')) {
                        if ($skip -eq 0) { $result[$licenseCollection.Key] = $page }
                        break
                    }
                    $pageRows = @($page.data)
                    if ($page -is [System.Array]) { $pageRows = @($page) }
                    $allLicenseRows += $pageRows
                    $skip += 200
                } while ($pageRows.Count -eq 200)
                if ($allLicenseRows.Count -gt 0) {
                    $result[$licenseCollection.Key] = @{ data = @($allLicenseRows) }
                }
            }

            foreach ($k in $fallbackEndpoints.Keys) {
                $r = $result[$k]
                if ($r -is [hashtable] -and $r.ContainsKey('_error')) {
                    Write-Host "  [..] $k failed on primary path - trying legacy path" -ForegroundColor DarkGray
                    $alt = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $fallbackEndpoints[$k]
                    if (-not ($alt -is [hashtable] -and $alt.ContainsKey('_error'))) { $result[$k] = $alt }
                }
            }

            # Inventory source records only describe configured shares. Browse each
            # share to calculate recursive file/folder counts and logical data size.
            $nasStats = @()
            $nasSources = @()
            if ($result['inventoryUnstructured'] -and $result['inventoryUnstructured'].data) {
                $nasSources = @($result['inventoryUnstructured'].data | Where-Object {
                    $_.type -in @('SMBShare','NFSShare','NASFiler','SANSMBShare','SANNFSShare')
                })
            }
            if ($BrowseNasShares) {
                foreach ($share in $nasSources) {
                    Write-Host "  [..] Browsing NAS share $($share.name) (full file count - can take a while)" -ForegroundColor DarkGray
                    $nasStats += Get-VbrUnstructuredShareStats -BaseUrl $baseUrl -Token $token -Share $share
                }
            } elseif ($nasSources.Count) {
                # Fast path: VBR already records the data size each share task processed during its
                # last backup (progress.processedSize). Read the recent task sessions (newest first,
                # last 14 days, max 5000) and take the latest file-backup task of every path under
                # each share. File and folder counts are only available with -BrowseNasShares.
                Write-Host "  [..] NAS share sizes from the latest backup tasks" -ForegroundColor DarkGray
                $nasTasks = New-Object System.Collections.ArrayList
                $nasSince = (Get-Date).ToUniversalTime().AddDays(-14)
                $parseUtc = {
                    param($v)
                    if ($v -is [datetime]) { return $v.ToUniversalTime() }
                    try { return ([datetimeoffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime } catch { return $null }
                }
                for ($tskip = 0; $tskip -lt 5000; $tskip += 1000) {
                    $tpg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path "/api/v1/taskSessions?skip=$tskip&limit=1000&orderAsc=false"
                    if ($tpg -is [hashtable] -and $tpg.ContainsKey('_error')) { break }
                    $trows = @($tpg.data)
                    foreach ($t in $trows) {
                        if ([string]$t.platformType -eq 'UnstructuredData' -and [string]$t.sessionType -eq 'BackupJob' -and
                            $t.progress -and [double]$t.progress.processedSize -gt 0) { [void]$nasTasks.Add($t) }
                    }
                    if ($trows.Count -lt 1000) { break }
                    $oldestTask = $trows | ForEach-Object { & $parseUtc $_.creationTime } | Where-Object { $_ } | Sort-Object | Select-Object -First 1
                    if ($oldestTask -and $oldestTask -lt $nasSince) { break }
                }
                foreach ($share in $nasSources) {
                    $sp = ([string]$share.path).TrimEnd('\', '/').ToLowerInvariant()
                    $latest = @{}
                    foreach ($t in $nasTasks) {
                        $tn = ([string]$t.name).TrimEnd('\', '/').ToLowerInvariant()
                        if (-not ($tn -eq $sp -or $tn.StartsWith($sp + '\') -or $tn.StartsWith($sp + '/'))) { continue }
                        $tt = & $parseUtc $t.creationTime
                        if (-not $latest.ContainsKey($tn) -or ($tt -and $tt -gt $latest[$tn].time)) { $latest[$tn] = @{ time = $tt; size = [long]$t.progress.processedSize } }
                    }
                    $found = @($latest.Values)
                    $lastTime = $found | ForEach-Object { $_.time } | Where-Object { $_ } | Sort-Object | Select-Object -Last 1
                    $nasStats += [pscustomobject][ordered]@{
                        id = [string]$share.id; name = [string]$share.name; path = [string]$share.path; type = [string]$share.type
                        totalSizeBytes = if ($found.Count) { [long](($found | ForEach-Object { $_.size } | Measure-Object -Sum).Sum) } else { $null }
                        filesCount = $null; foldersCount = $null
                        browseStatus = if ($found.Count) { 'From last backup' } else { 'No recent backup' }
                        sizeSource = 'lastBackupTask'
                        lastBackupUtc = if ($lastTime) { $lastTime.ToString('o') } else { $null }
                        error = $null
                    }
                }
            }
            $result['inventoryUnstructuredStats'] = @{ data = @($nasStats) }

            # ── Complete backup-object list (the first request returns at most 200) ──
            if ($result['backupObjects'] -and $result['backupObjects'].pagination -and
                [int]$result['backupObjects'].pagination.total -gt @($result['backupObjects'].data).Count) {
                $boAll = New-Object System.Collections.ArrayList
                foreach ($o in @($result['backupObjects'].data)) { [void]$boAll.Add($o) }
                $boTotal = [int]$result['backupObjects'].pagination.total
                for ($bskip = $boAll.Count; $bskip -lt [math]::Min($boTotal, 20000); $bskip += 1000) {
                    Write-Host "  [..] Backup objects: $bskip of $boTotal" -ForegroundColor DarkGray
                    $bpg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path "/api/v1/backupObjects?skip=$bskip&limit=1000"
                    if ($bpg -is [hashtable] -and $bpg.ContainsKey('_error')) { break }
                    $brows = @($bpg.data); foreach ($o in $brows) { [void]$boAll.Add($o) }
                    if ($brows.Count -eq 0) { break }
                }
                $result['backupObjects'] = @{ data = @($boAll); pagination = @{ total = $boTotal; count = $boAll.Count; skip = 0; limit = $boAll.Count } }
            }

            # ── Virtual machine inventory (for protected vs unprotected counts) ──
            # VMware: GET inventory objects of each vCenter / standalone host, VirtualMachine type only.
            # Hyper-V: inventory query (read-only POST) of each SCVMM, cluster or standalone host.
            # Only name, ID, host and power state are kept; max 20000 VMs per platform.
            $vmList = New-Object System.Collections.ArrayList
            $vmSeen = New-Object 'System.Collections.Generic.HashSet[string]'
            $vmErrors = New-Object System.Collections.ArrayList
            $addVm = {
                param($o, $plat, $src)
                $key = $plat + '|' + ([string]$(if ($o.objectId) { $o.objectId } elseif ($o.urn) { $o.urn } else { $o.name })).ToLowerInvariant()
                if ($vmSeen.Add($key)) {
                    [void]$vmList.Add([pscustomobject]@{ platform = $plat; name = [string]$o.name; objectId = [string]$o.objectId; hostName = [string]$o.hostName; powerState = [string]$o.powerState; source = $src })
                }
            }
            $viRoots = @()
            if ($result['inventoryVmware'] -and $result['inventoryVmware'].data) {
                $viRoots = @($result['inventoryVmware'].data | Where-Object { $_.type -in @('vCenterServer', 'Host') } | ForEach-Object { [string]$_.name } | Where-Object { $_ } | Select-Object -Unique)
            }
            foreach ($vc in $viRoots) {
                Write-Host "  [..] Listing VMs on $vc" -ForegroundColor DarkGray
                $vskip = 0
                do {
                    $vpg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path "/api/v1/inventory/vmware/hosts/$([Uri]::EscapeDataString($vc))?typeFilter=VirtualMachine&skip=$vskip&limit=1000"
                    if ($vpg -is [hashtable] -and $vpg.ContainsKey('_error')) { [void]$vmErrors.Add("VMware $vc - $($vpg._error)"); break }
                    $vrows = @($vpg.data)
                    foreach ($o in $vrows) { if ([string]$o.type -eq 'VirtualMachine') { & $addVm $o 'VMware' $vc } }
                    $vskip += 1000
                } while ($vrows.Count -eq 1000 -and $vskip -lt 20000)
            }
            $hvRoots = @()
            if ($result['managed'] -and $result['managed'].data) {
                # Query SCVMM and clusters first; standalone hosts after (duplicates are skipped).
                $hvRoots = @($result['managed'].data | Where-Object { [string]$_.type -match '^(Scvmm|HvCluster|HvServer)$' } |
                    Sort-Object @{ Expression = { switch -Regex ([string]$_.type) { '^Scvmm$' { 0 } '^HvCluster$' { 1 } default { 2 } } } } |
                    ForEach-Object { [string]$_.name } | Where-Object { $_ } | Select-Object -Unique)
            }
            foreach ($hv in $hvRoots) {
                Write-Host "  [..] Listing VMs on $hv" -ForegroundColor DarkGray
                $hskip = 0
                do {
                    $body = @{ pagination = @{ skip = $hskip; limit = 1000 }; hierarchyType = 'HostsAndVms' }
                    $hpg = Invoke-VbrApiPost -BaseUrl $baseUrl -Token $token -Path "/api/v1/inventory/$([Uri]::EscapeDataString($hv))" -Body $body
                    if ($hpg -is [hashtable] -and $hpg.ContainsKey('_error')) { [void]$vmErrors.Add("Hyper-V $hv - $($hpg._error)"); break }
                    $hrows = @($hpg.data)
                    foreach ($o in $hrows) { if ([string]$o.type -match '^(VirtualMachine|VM)$') { & $addVm $o 'HyperV' $hv } }
                    $hskip += 1000
                } while ($hrows.Count -eq 1000 -and $hskip -lt 20000)
            }
            $result['vmInventory'] = @{ data = @($vmList); roots = @($viRoots + $hvRoots); errors = @($vmErrors) }
            if ($viRoots.Count + $hvRoots.Count) {
                Write-Host "  [OK] Virtual machines found: $($vmList.Count)$(if ($vmErrors.Count) { " ($($vmErrors.Count) host(s) could not be listed)" })" -ForegroundColor Green
            }

            # Repository detail responses can contain provider-specific gateway
            # selection fields omitted from the collection endpoint. Fetch each
            # repository independently so one unsupported detail does not stop others.
            $repoDetails = @()
            foreach ($repository in @($result['repos'].data)) {
                if ($repository.id) {
                    $detailPath = '/api/v1/backupInfrastructure/repositories/{0}' -f [Uri]::EscapeDataString([string]$repository.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $repoDetails += $detail
                    }
                }
            }
            $result['repoDetails'] = @{ data = @($repoDetails) }

            # Job inventory is an optional REST request. This endpoint previously
            # timed out in this environment, so failures are isolated and the
            # dashboard continues to use job states/session history as its fallback.
            $result['jobs'] = $result['jobInventory']

            # Supplement job discovery for platform/job types that may not be
            # included consistently in the unfiltered collection response.
            # Both requests use documented /api/v1/jobs typeFilter values.
            $jobTypeSupplement = @()
            foreach ($jobType in @('ProxmoxBackupJob','IrisBackup')) {
                $supplement = Invoke-VbrApi -BaseUrl $baseUrl -Token $token `
                    -Path ("/api/v1/jobs?typeFilter={0}&limit=200" -f $jobType)
                if ($supplement -and -not ($supplement -is [hashtable] -and $supplement.ContainsKey('_error'))) {
                    $jobTypeSupplement += @($supplement.data)
                }
            }
            $result['jobTypeSupplement'] = @{ data = @($jobTypeSupplement) }

            # Fetch details for jobs from both the primary and supplemental lists.
            $allJobRecords = @($result['jobInventory'].data) + @($jobTypeSupplement)
            $uniqueJobRecords = @($allJobRecords | Where-Object { $_.id } |
                Group-Object { [string]$_.id } | ForEach-Object { $_.Group[0] })
            $jobDetails = @()
            foreach ($job in $uniqueJobRecords) {
                if ($job.id) {
                    $detailPath = '/api/v1/jobs/{0}' -f [Uri]::EscapeDataString([string]$job.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $jobDetails += $detail
                    }
                }
            }
            $result['jobDetails'] = @{ data = @($jobDetails) }

            # The documented VBR REST job detail model does not include the
            # VMware backup proxy assignment. Export VMware job configuration
            # through the documented Automation REST endpoint, which includes
            # storage.backupProxies. This is read-only and isolated from other data.
            $vmwareJobIds = @($result['jobInventory'].data | Where-Object {
                $_.id -and $_.type -eq 'VSphereBackup'
            } | ForEach-Object { [string]$_.id })
            $jobExports = @()
            if ($vmwareJobIds.Count -gt 0) {
                $exportResponse = Invoke-VbrApiPost -BaseUrl $baseUrl -Token $token `
                    -Path '/api/v1/automation/jobs/export' -Body @{ ids = $vmwareJobIds }
                if ($exportResponse -and -not ($exportResponse -is [hashtable] -and $exportResponse.ContainsKey('_error'))) {
                    if ($exportResponse.jobs) { $jobExports = @($exportResponse.jobs) }
                    elseif ($exportResponse.data) { $jobExports = @($exportResponse.data) }
                }
                else {
                    Write-Host '  [..] VMware job export unavailable; backup proxy settings will show as unavailable.' -ForegroundColor DarkGray
                }
            }
            $result['jobExports'] = @{ data = @($jobExports) }

            # Replica restore points are fetched per replica (maximum 200 each).
            $replicaPoints = @()
            foreach ($replica in @($result['replicas'].data)) {
                if ($replica.id) {
                    $rpPath = '/api/v1/replicas/{0}/replicaPoints?limit=200&orderAsc=false' -f [Uri]::EscapeDataString([string]$replica.id)
                    $rp = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $rpPath
                    if (-not ($rp -is [hashtable] -and $rp.ContainsKey('_error'))) {
                        $replicaPoints += @($rp.data)
                    }
                }
            }
            $result['replicaPoints'] = @{ data = @($replicaPoints) }

            $managedDetails = @()
            foreach ($server in @($result['managed'].data)) {
                if ($server.id) {
                    $detailPath = '/api/v1/backupInfrastructure/managedServers/{0}' -f [Uri]::EscapeDataString([string]$server.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $managedDetails += $detail
                    }
                }
            }
            $result['managedDetails'] = @{ data = @($managedDetails) }

            $sobrDetails = @()
            foreach ($sobrItem in @($result['sobr'].data)) {
                if ($sobrItem.id) {
                    $detailPath = '/api/v1/backupInfrastructure/scaleOutRepositories/{0}' -f [Uri]::EscapeDataString([string]$sobrItem.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $sobrDetails += $detail
                    }
                }
            }
            $result['sobrDetails'] = @{ data = @($sobrDetails) }

            $result['_apiVersion'] = $script:ApiVersion

            $outJson  = $result | ConvertTo-Json -Depth 20 -Compress
            $outBytes = [System.Text.Encoding]::UTF8.GetBytes($outJson)
            $resp.ContentType     = 'application/json; charset=utf-8'
            $resp.ContentLength64 = $outBytes.Length
            $resp.OutputStream.Write($outBytes, 0, $outBytes.Length)
            Write-Host "  [OK] All data sent to browser." -ForegroundColor Green

        } catch {
            $errObj   = @{ error = $_.Exception.Message } | ConvertTo-Json
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errObj)
            $resp.StatusCode      = 500
            $resp.ContentType     = 'application/json'
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
            Write-Host "  [ERR] $($_.Exception.Message)" -ForegroundColor Red
        }

        $resp.OutputStream.Close()
        continue
    }

    # ── Direct PDF save: render the report HTML with headless Edge/Chrome ───
    if ($path -eq '/api/pdf' -and $req.HttpMethod -eq 'POST') {
        $pdfTmp = $null
        try {
            # Only the dashboard itself may call this (custom header forces a CORS preflight for other sites).
            $origin = [string]$req.Headers['Origin']
            if ($req.Headers['X-VeeamScope'] -ne '1' -or ($origin -and $origin -notmatch "^http://(localhost|127\.0\.0\.1):$ListenPort$")) {
                $resp.StatusCode = 403; $resp.OutputStream.Close(); continue
            }
            $browserExe = Find-PdfBrowser
            if (-not $browserExe) { throw 'Microsoft Edge or Google Chrome was not found, so the PDF cannot be created directly.' }
            $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $reportHtml = $reader.ReadToEnd(); $reader.Close()
            if ($reportHtml.Length -lt 100) { throw 'Empty report.' }
            $pdfTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('VeeamScope_pdf_' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $pdfTmp -Force | Out-Null
            $htmlFile = Join-Path $pdfTmp 'report.html'
            $pdfFile  = Join-Path $pdfTmp 'report.pdf'
            [System.IO.File]::WriteAllText($htmlFile, $reportHtml, (New-Object System.Text.UTF8Encoding($false)))
            $fileUri = ([Uri]$htmlFile).AbsoluteUri
            $profileDir = Join-Path $pdfTmp 'profile'
            $argLine = ('--headless --disable-gpu --disable-logging --log-level=3 --no-first-run --no-default-browser-check --disable-extensions --disable-sync ' +
                        '--run-all-compositor-stages-before-draw --no-pdf-header-footer --print-to-pdf-no-header ' +
                        '"--user-data-dir={0}" "--print-to-pdf={1}" "{2}"') -f $profileDir, $pdfFile, $fileUri
            Write-Host "  [..] Creating PDF report" -ForegroundColor DarkGray
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $browserExe; $psi.Arguments = $argLine
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            # Capture the browser's own console chatter (Edge prints harmless internal errors) instead of
            # letting it appear in the VeeamScope window. Both streams are drained asynchronously.
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $null = $proc.StandardOutput.ReadToEndAsync(); $null = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit(90000)) { try { $proc.Kill() } catch { }; throw 'The browser did not finish the PDF within 90 seconds.' }
            # Edge can hand the job to a child process; wait briefly for the file to appear.
            for ($w = 0; $w -lt 40 -and -not ((Test-Path $pdfFile) -and (Get-Item $pdfFile).Length -gt 0); $w++) { Start-Sleep -Milliseconds 250 }
            if (-not (Test-Path $pdfFile) -or (Get-Item $pdfFile).Length -eq 0) { throw 'The browser did not produce a PDF file.' }
            $pdfBytes = [System.IO.File]::ReadAllBytes($pdfFile)
            $resp.ContentType     = 'application/pdf'
            $resp.ContentLength64 = $pdfBytes.Length
            $resp.OutputStream.Write($pdfBytes, 0, $pdfBytes.Length)
            Write-Host "  [OK] PDF report created ($([math]::Round($pdfBytes.Length / 1KB)) KB)" -ForegroundColor Green
        } catch {
            Write-Host "  [!] PDF: $($_.Exception.Message) - falling back to the print dialog" -ForegroundColor DarkYellow
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes((@{ error = $_.Exception.Message } | ConvertTo-Json -Compress))
            $resp.StatusCode      = 500
            $resp.ContentType     = 'application/json'
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
        } finally {
            if ($pdfTmp) { Start-Sleep -Milliseconds 300; Remove-Item -LiteralPath $pdfTmp -Recurse -Force -ErrorAction SilentlyContinue }
        }
        $resp.OutputStream.Close()
        continue
    }

    # ── Lazy-load endpoint for on-demand data (restore points, etc.) ────────
    if ($path -eq '/api/fetch' -and $req.HttpMethod -eq 'GET') {
        try {
            $apiPath = $req.QueryString['path']
            if (-not $apiPath)         { throw "Missing ?path= parameter" }
            if (-not $script:vbrToken) { throw "Not connected — call /api/connect first" }
            try {
                $raw = [VbrHttp]::Get("$script:vbrBaseUrl$apiPath", $script:vbrToken, $script:ApiVersion)
            } catch {
                if ($_.Exception.Message -notmatch '401|Unauthorized') { throw }
                # VBR access tokens expire. Re-authenticate with the credentials held
                # in process memory from the successful Connect operation, then retry once.
                $authBody = "grant_type=password&username=$([Uri]::EscapeDataString($script:vbrUser))&password=$([Uri]::EscapeDataString($script:vbrPass))"
                $authJson = [VbrHttp]::Post("$script:vbrBaseUrl/api/oauth2/token", $authBody, "application/x-www-form-urlencoded", $script:ApiVersion)
                $authResp = $authJson | ConvertFrom-Json
                if (-not $authResp.access_token) { throw "Re-authentication failed: $authJson" }
                $script:vbrToken = $authResp.access_token
                $raw = [VbrHttp]::Get("$script:vbrBaseUrl$apiPath", $script:vbrToken, $script:ApiVersion)
            }
            $outBytes = [System.Text.Encoding]::UTF8.GetBytes($raw)
            $resp.ContentType     = 'application/json; charset=utf-8'
            $resp.ContentLength64 = $outBytes.Length
            $resp.OutputStream.Write($outBytes, 0, $outBytes.Length)
        } catch {
            $errObj   = @{ error = $_.Exception.Message } | ConvertTo-Json
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errObj)
            $resp.StatusCode      = 500
            $resp.ContentType     = 'application/json'
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
        }
        $resp.OutputStream.Close()
        continue
    }

    # ── 404 ─────────────────────────────────────────────────────────────────
    $resp.StatusCode = 404
    $resp.OutputStream.Close()
    } catch {
        # One failed request (for example the browser closed the connection) must never stop the server.
        Write-Host "  [!] Request $($req.HttpMethod) $($req.Url.LocalPath) failed: $($_.Exception.Message)" -ForegroundColor DarkYellow
        try { $resp.Abort() } catch { }
    }
}
