<#
.SYNOPSIS
    Orchestrator: ruft AD- und Graph-Kollektor auf und schreibt einen Snapshot.
.DESCRIPTION
    Read-only. Führt beide Kollektoren aus, setzt den meta-Block zusammen
    (inkl. gesammelter Warnungen aus Teilfehlern) und schreibt
    snapshot-<datum>.json gemäß schema.md.

    Der Report/Analyzer ist von diesem Skript unabhängig – er arbeitet allein
    aus dem erzeugten JSON (oder den Sample-Snapshots im Mock-Modus).
.PARAMETER OutDir
    Zielverzeichnis für den Snapshot. Standard: ./snapshots
.PARAMETER TenantId / ClientId / CertificateThumbprint / ClientSecret
    Durchgereichte App-Only-Anmeldedaten für den Graph-Kollektor.
.PARAMETER SkipAd / SkipGraph
    Einzelne Quelle überspringen (z. B. reine Cloud- oder reine AD-Umgebung).
.EXAMPLE
    pwsh ./collector/Invoke-Collection.ps1 -TenantId <guid> -ClientId <guid> -CertificateThumbprint <thumb>
#>
[CmdletBinding()]
param(
    [string]$OutDir = './snapshots',
    [string]$TenantId,
    [string]$ClientId,
    [string]$CertificateThumbprint,
    [string]$ClientSecret,
    [switch]$SkipAd,
    [switch]$SkipGraph
)

$ErrorActionPreference = 'Stop'
$start = Get-Date
$here = $PSScriptRoot

$warnings = [System.Collections.Generic.List[object]]::new()
$adData = $null; $entraData = $null; $domain = $null; $tenant = $TenantId
$adOk = $false; $graphOk = $false

# --- AD --------------------------------------------------------------------
if (-not $SkipAd) {
    Write-Host 'Sammle lokales Active Directory …'
    $ad = & (Join-Path $here 'Invoke-AdCollector.ps1')
    if ($ad.warnings) { $ad.warnings | ForEach-Object { $warnings.Add($_) } }
    if ($ad.data) {
        $domain = $ad.data._domain; $ad.data.Remove('_domain')
        $adData = $ad.data; $adOk = $true
    }
}
else { $warnings.Add([ordered]@{ source = 'ad'; scope = 'skipped'; message = 'AD-Erfassung übersprungen (-SkipAd).' }) }

# --- Graph -----------------------------------------------------------------
if (-not $SkipGraph) {
    Write-Host 'Sammle Entra ID / Microsoft 365 (Graph) …'
    $graphArgs = @{ TenantId = $TenantId; ClientId = $ClientId }
    if ($CertificateThumbprint) { $graphArgs.CertificateThumbprint = $CertificateThumbprint }
    elseif ($ClientSecret) { $graphArgs.ClientSecret = $ClientSecret }
    $entra = & (Join-Path $here 'Invoke-GraphCollector.ps1') @graphArgs
    if ($entra.warnings) { $entra.warnings | ForEach-Object { $warnings.Add($_) } }
    if ($entra.data) {
        $tenant = $entra.data._tenantId; $entra.data.Remove('_tenantId')
        $entraData = $entra.data; $graphOk = $true
    }
}
else { $warnings.Add([ordered]@{ source = 'graph'; scope = 'skipped'; message = 'Graph-Erfassung übersprungen (-SkipGraph).' }) }

# --- Leere Sektionen schemakonform auffüllen -------------------------------
if (-not $adData) {
    $adData = [ordered]@{ domainControllers = @(); users = @(); computers = @()
        privilegedGroups = @(); passwordPolicy = $null; gpos = @() }
}
if (-not $entraData) {
    $entraData = [ordered]@{ users = @(); licenses = @(); conditionalAccessPolicies = @()
        enterpriseApps = @(); connectSync = $null }
}

$duration = [int]((Get-Date) - $start).TotalSeconds
$snapshot = [ordered]@{
    meta = [ordered]@{
        version = '1.0'
        collectedAt = ([datetimeoffset](Get-Date)).ToString('yyyy-MM-ddTHH:mm:sszzz')
        collector = 'Lagebild-Collector/1.0'
        tenantId = $tenant
        domain = $domain
        durationSeconds = $duration
        sources = [ordered]@{ ad = $adOk; graph = $graphOk }
        warnings = $warnings.ToArray()
    }
    ad = $adData
    entra = $entraData
    hybrid = $null
}

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$stamp = (Get-Date).ToString('yyyy-MM-dd_HHmmss')
$outFile = Join-Path $OutDir "snapshot-$stamp.json"
$snapshot | ConvertTo-Json -Depth 12 | Set-Content -Path $outFile -Encoding UTF8

Write-Host ''
Write-Host ("Snapshot geschrieben: {0}" -f $outFile)
Write-Host ("  Benutzer: {0} | Computer: {1} | Cloud-Konten: {2} | Warnungen: {3} | Dauer: {4}s" -f `
        $adData.users.Count, $adData.computers.Count, $entraData.users.Count, $warnings.Count, $duration)
if ($warnings.Count -gt 0) {
    Write-Host 'Es traten Teilfehler auf (siehe meta.warnings im Snapshot). Der Report weist Lücken transparent aus.' -ForegroundColor Yellow
}
return $outFile
