<#
.SYNOPSIS
    Lagebild-Analyzer: wendet das Regelwerk auf einen Snapshot an, berechnet die
    Hybrid-Sicht und – falls ein Vor-Snapshot angegeben ist – das objektgenaue Delta.
.DESCRIPTION
    Read-only. Arbeitet ausschliesslich auf JSON-Dateien. Benoetigt weder AD- noch
    Graph-Zugang und ist damit allein gegen die Sample-Snapshots lauffaehig.
    Altersberechnungen laufen gegen meta.collectedAt (nicht gegen die reale Uhr),
    damit Mock-Daten reproduzierbare Ergebnisse liefern.
.PARAMETER SnapshotPath
    Pfad zum aktuellen Snapshot (JSON).
.PARAMETER PreviousPath
    Optional: Pfad zum Vor-Snapshot fuer die Delta-Berechnung.
.PARAMETER OutFile
    Optional: Zieldatei fuer das Analyse-Ergebnis (JSON). Ohne Angabe wird das
    Objekt auf die Pipeline geschrieben.
.PARAMETER EngineDir
    Verzeichnis mit rules.json, texts.de.json, pricing.json (Standard: Skriptordner).
.EXAMPLE
    pwsh ./engine/Invoke-Analysis.ps1 -SnapshotPath ./samples/snapshot-beispiel-1.json -OutFile ./analyse-1.json
.EXAMPLE
    pwsh ./engine/Invoke-Analysis.ps1 -SnapshotPath ./samples/snapshot-beispiel-2.json -PreviousPath ./samples/snapshot-beispiel-1.json -OutFile ./analyse-2.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SnapshotPath,
    [string]$PreviousPath,
    [string]$OutFile,
    [string]$EngineDir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------
function Read-Json([string]$path) {
    if (-not (Test-Path $path)) { throw "Datei nicht gefunden: $path" }
    Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-Prop($obj, [string]$name, $default = $null) {
    if ($null -eq $obj) { return $default }
    $p = $obj.PSObject.Properties[$name]
    if ($null -eq $p -or $null -eq $p.Value) { return $default }
    return $p.Value
}

function AsArray($v) { if ($null -eq $v) { $o = @() } else { $o = @($v) }; return , $o }

function Age-Days($value, [datetimeoffset]$now) {
    if ([string]::IsNullOrWhiteSpace([string]$value)) { return [double]::PositiveInfinity }
    try { return ($now - [datetimeoffset]::Parse($value)).TotalDays }
    catch { return [double]::PositiveInfinity }
}
function Age-Hours($value, [datetimeoffset]$now) {
    if ([string]::IsNullOrWhiteSpace([string]$value)) { return [double]::PositiveInfinity }
    try { return ($now - [datetimeoffset]::Parse($value)).TotalHours }
    catch { return [double]::PositiveInfinity }
}

function Format-Eur([double]$v) {
    return ('{0:N2} €' -f $v).Replace(',', 'X').Replace('.', ',').Replace('X', '.')
}

function Join-Namen([string[]]$namen, [int]$max = 6) {
    $namen = @($namen | Where-Object { $_ })
    if ($namen.Count -eq 0) { return '—' }
    if ($namen.Count -le $max) { return ($namen -join ', ') }
    return (($namen[0..($max - 1)] -join ', ') + (' … (+{0} weitere)' -f ($namen.Count - $max)))
}

# ---------------------------------------------------------------------------
# Laden
# ---------------------------------------------------------------------------
$snapshot = Read-Json $SnapshotPath
$rulesDoc = Read-Json (Join-Path $EngineDir 'rules.json')
$texts    = Read-Json (Join-Path $EngineDir 'texts.de.json')
$pricing  = Read-Json (Join-Path $EngineDir 'pricing.json')

$prev = $null
if ($PreviousPath) { $prev = Read-Json $PreviousPath }

$ruleById = @{}
foreach ($r in $rulesDoc.regeln) { $ruleById[$r.id] = $r }

$now = [datetimeoffset]::Parse($snapshot.meta.collectedAt)

$ad    = $snapshot.ad
$entra = $snapshot.entra
$adUsers     = AsArray (Get-Prop $ad 'users')
$adComputers = AsArray (Get-Prop $ad 'computers')
$adDcs       = AsArray (Get-Prop $ad 'domainControllers')
$privGroups  = AsArray (Get-Prop $ad 'privilegedGroups')
$entraUsers  = AsArray (Get-Prop $entra 'users')
$licenses    = AsArray (Get-Prop $entra 'licenses')
$caPolicies  = AsArray (Get-Prop $entra 'conditionalAccessPolicies')
$entApps     = AsArray (Get-Prop $entra 'enterpriseApps')
$connectSync = Get-Prop $entra 'connectSync'

# Menge privilegierter Konten (UPNs) aus den privilegierten Gruppen
$privMembers = @{}
foreach ($g in $privGroups) {
    foreach ($m in (AsArray (Get-Prop $g 'members'))) { $privMembers[[string]$m.ToLower()] = $g.name }
}
$adByUpn = @{}; foreach ($u in $adUsers) { $adByUpn[[string]$u.upn.ToLower()] = $u }
$adBySam = @{}; foreach ($u in $adUsers) { if (Get-Prop $u 'sam') { $adBySam[[string]$u.sam.ToLower()] = $u } }

# ---------------------------------------------------------------------------
# Hybrid-Sicht berechnen
# ---------------------------------------------------------------------------
$matchedAdKeys = @{}
$cloudOnly = New-Object System.Collections.Generic.List[string]
$cloudOnlyAdmins = New-Object System.Collections.Generic.List[string]
$mismatches = New-Object System.Collections.Generic.List[object]
$matched = 0

foreach ($e in $entraUsers) {
    if ((Get-Prop $e 'userType' 'Member') -eq 'Guest') { continue }
    $adMatch = $null
    $immut = Get-Prop $e 'onPremisesImmutableId'
    if ($immut -and $adBySam.ContainsKey([string]$immut.ToLower())) { $adMatch = $adBySam[[string]$immut.ToLower()] }
    elseif ($adByUpn.ContainsKey([string]$e.upn.ToLower())) { $adMatch = $adByUpn[[string]$e.upn.ToLower()] }

    if ($adMatch) {
        $matched++
        $matchedAdKeys[$adMatch.key] = $true
        if ([string]$adMatch.upn.ToLower() -ne [string]$e.upn.ToLower()) {
            $mismatches.Add([ordered]@{ key = $adMatch.sam; adUpn = $adMatch.upn; entraUpn = $e.upn; field = 'upn' })
        }
    }
    else {
        $cloudOnly.Add($e.upn)
        if ((AsArray (Get-Prop $e 'adminRoles')).Count -gt 0) { $cloudOnlyAdmins.Add($e.upn) }
    }
}

$adOnly = New-Object System.Collections.Generic.List[string]
$localOnlyAdmins = New-Object System.Collections.Generic.List[string]
foreach ($u in $adUsers) {
    if (-not $matchedAdKeys.ContainsKey($u.key)) {
        $adOnly.Add($u.upn)
        if ($privMembers.ContainsKey([string]$u.upn.ToLower())) { $localOnlyAdmins.Add($u.upn) }
    }
}

$hybrid = [ordered]@{
    matchedUsers        = $matched
    adOnlyUsers         = $adOnly.ToArray()
    cloudOnlyUsers      = $cloudOnly.ToArray()
    cloudOnlyAdmins     = $cloudOnlyAdmins.ToArray()
    localOnlyAdmins     = $localOnlyAdmins.ToArray()
    attributeMismatches = $mismatches.ToArray()
}

# ---------------------------------------------------------------------------
# Findings-Erzeugung
# ---------------------------------------------------------------------------
$findings = New-Object System.Collections.Generic.List[object]

function New-Finding {
    param(
        [string]$RuleId, [string]$TextKey, [string]$Severity,
        [int]$Count, [hashtable]$Tokens = @{},
        [string[]]$Objekte = @(), [hashtable]$Extra = @{}
    )
    $t = $texts.$TextKey
    if (-not $t) { throw "Kein Textbaustein fuer Key '$TextKey'" }
    $rule = $ruleById[$RuleId]
    $tok = @{ '{count}' = [string]$Count; '{namen}' = (Join-Namen $Objekte); '{details}' = ''; '{eur}' = ''; '{eurJahr}' = '' }
    foreach ($k in $Tokens.Keys) { $tok[$k] = [string]$Tokens[$k] }
    $expand = { param($s) $out = $s; foreach ($k in $tok.Keys) { $out = $out.Replace($k, $tok[$k]) }; $out }

    $f = [ordered]@{
        ruleId      = $RuleId
        textKey     = $TextKey
        severity    = $Severity
        kategorie   = $rule.kategorie
        quelle      = $rule.quelle
        titel       = $t.titel
        summary     = (& $expand $t.summary)
        beschreibung= (& $expand $t.beschreibung)
        empfehlung  = (& $expand $t.empfehlung)
        count       = $Count
        objekte     = @($Objekte)
    }
    foreach ($k in $Extra.Keys) { $f[$k] = $Extra[$k] }
    $findings.Add($f)
}

$P = { param($id) $ruleById[$id].params }

# --- Regel 1: verwaiste Benutzerkonten -------------------------------------
$p1 = & $P '1'
$r1 = @($adUsers | Where-Object { $_.enabled -and (Age-Days $_.lastLogon $now) -gt $p1.staleDays })
if ($r1.Count -gt 0) {
    $sev = if ($r1.Count -ge $p1.redAtCount) { 'rot' } else { 'gelb' }
    New-Finding -RuleId '1' -TextKey '1' -Severity $sev -Count $r1.Count -Objekte ($r1 | ForEach-Object { $_.displayName })
}

# --- Regel 2: verwaiste Computerkonten -------------------------------------
$p2 = & $P '2'
$r2 = @($adComputers | Where-Object { $_.enabled -and (Age-Days $_.lastLogon $now) -gt $p2.staleDays })
if ($r2.Count -gt 0) {
    New-Finding -RuleId '2' -TextKey '2' -Severity 'gelb' -Count $r2.Count -Objekte ($r2 | ForEach-Object { $_.name })
}

# --- Regel 3: pwdNeverExpires ausserhalb Service-OU -------------------------
$p3 = & $P '3'
$r3 = @($adUsers | Where-Object { $_.pwdNeverExpires -and ([string]$_.ou -notlike "*$($p3.serviceAccountOuPattern)*") })
if ($r3.Count -gt 0) {
    $anyPriv = @($r3 | Where-Object { $privMembers.ContainsKey([string]$_.upn.ToLower()) }).Count -gt 0
    $sev = if ($anyPriv) { 'rot' } else { 'gelb' }
    New-Finding -RuleId '3' -TextKey '3' -Severity $sev -Count $r3.Count -Objekte ($r3 | ForEach-Object { $_.displayName })
}

# --- Regel 4: Domain/Enterprise Admins -------------------------------------
$p4 = & $P '4'
$critGroups = @('Domain Admins', 'Enterprise Admins')
foreach ($g in ($privGroups | Where-Object { $critGroups -contains $_.name })) {
    $members = AsArray (Get-Prop $g 'members')
    if ($members.Count -gt $p4.maxMembers) {
        New-Finding -RuleId '4' -TextKey '4a' -Severity 'gelb' -Count $members.Count `
            -Tokens @{ '{details}' = $g.name } -Objekte $members
    }
}
$staleOrDisabled = New-Object System.Collections.Generic.List[string]
foreach ($g in ($privGroups | Where-Object { $critGroups -contains $_.name })) {
    foreach ($m in (AsArray (Get-Prop $g 'members'))) {
        $u = $adByUpn[[string]$m.ToLower()]
        if ($u -and (-not $u.enabled -or (Age-Days $u.lastLogon $now) -gt $p4.staleDays)) {
            if ($staleOrDisabled -notcontains $u.displayName) { $staleOrDisabled.Add($u.displayName) }
        }
    }
}
if ($staleOrDisabled.Count -gt 0) {
    New-Finding -RuleId '4' -TextKey '4b' -Severity 'rot' -Count $staleOrDisabled.Count -Objekte $staleOrDisabled.ToArray()
}

# --- Regel 5: nicht unterstuetzte Betriebssysteme -------------------------
function Is-UnsupportedOs($os, $osVersion) {
    $major = $null
    if ($osVersion -and ([string]$osVersion) -match '^(\d+)\.') { $major = [int]$Matches[1] }
    if ($null -ne $major -and $major -lt 10) { return $true }
    return ([string]$os -match '(?i)(Windows 7|Windows 8|Windows Vista|Windows XP|Server 2003|Server 2008|Server 2012)')
}
$r5 = New-Object System.Collections.Generic.List[string]
foreach ($c in ($adComputers + $adDcs)) {
    if (Is-UnsupportedOs $c.os (Get-Prop $c 'osVersion')) { $r5.Add(('{0} ({1})' -f $c.name, $c.os)) }
}
if ($r5.Count -gt 0) {
    New-Finding -RuleId '5' -TextKey '5' -Severity 'rot' -Count $r5.Count -Objekte $r5.ToArray()
}

# --- Regel 6: DC lange nicht neu gestartet ---------------------------------
$p6 = & $P '6'
$r6 = @($adDcs | Where-Object { (Age-Days (Get-Prop $_ 'lastBootTime') $now) -gt $p6.bootWarnDays })
if ($r6.Count -gt 0) {
    New-Finding -RuleId '6' -TextKey '6' -Severity 'info' -Count $r6.Count -Objekte ($r6 | ForEach-Object { $_.name })
}

# --- Regel 7: Bezahllizenzen auf inaktiven Konten --------------------------
$p7 = & $P '7'
$priceMap = $pricing.preiseProNutzerProMonat
$monthly = 0.0
$wasteObjs = New-Object System.Collections.Generic.List[string]
foreach ($e in $entraUsers) {
    if ((Age-Days (Get-Prop $e 'lastSignIn') $now) -le $p7.staleDays) { continue }
    $userMonthly = 0.0; $paidHit = $false
    foreach ($sku in (AsArray (Get-Prop $e 'assignedLicenses'))) {
        $pi = Get-Prop $priceMap ([string]$sku)
        if ($pi -and $pi.paid) { $userMonthly += [double]$pi.eur; $paidHit = $true }
    }
    if ($paidHit) { $monthly += $userMonthly; $wasteObjs.Add($e.displayName) }
}
if ($wasteObjs.Count -gt 0) {
    $yearly = $monthly * 12
    $sev = if ($yearly -ge $p7.redAtEurPerYear) { 'rot' } else { 'gelb' }
    New-Finding -RuleId '7' -TextKey '7' -Severity $sev -Count $wasteObjs.Count -Objekte $wasteObjs.ToArray() `
        -Tokens @{ '{eur}' = (Format-Eur $monthly); '{eurJahr}' = (Format-Eur $yearly) } `
        -Extra @{ eurMonat = [math]::Round($monthly, 2); eurJahr = [math]::Round($yearly, 2) }
}

# --- Regel 8: Admin-Rollen ohne MFA ----------------------------------------
$r8 = @($entraUsers | Where-Object { (AsArray (Get-Prop $_ 'adminRoles')).Count -gt 0 -and -not (Get-Prop $_ 'mfaCapable' $true) })
if ($r8.Count -gt 0) {
    New-Finding -RuleId '8' -TextKey '8' -Severity 'rot' -Count $r8.Count -Objekte ($r8 | ForEach-Object { $_.displayName })
}

# --- Regel 9: Anzahl Global Admins -----------------------------------------
$p9 = & $P '9'
$gas = @($entraUsers | Where-Object { (AsArray (Get-Prop $_ 'adminRoles')) -contains 'Global Administrator' })
if ($gas.Count -gt $p9.gaMax -or $gas.Count -lt $p9.gaMin) {
    New-Finding -RuleId '9' -TextKey '9' -Severity 'gelb' -Count $gas.Count -Objekte ($gas | ForEach-Object { $_.displayName })
}

# --- Regel 10: veraltete Gaeste --------------------------------------------
$p10 = & $P '10'
$r10 = @($entraUsers | Where-Object { (Get-Prop $_ 'userType' 'Member') -eq 'Guest' -and (Age-Days (Get-Prop $_ 'lastSignIn') $now) -gt $p10.staleDays })
if ($r10.Count -gt 0) {
    New-Finding -RuleId '10' -TextKey '10' -Severity 'gelb' -Count $r10.Count -Objekte ($r10 | ForEach-Object { $_.displayName })
}

# --- Regel 11: MFA-Durchsetzung / Report-Only ------------------------------
$p11 = & $P '11'
$broad = @($caPolicies | Where-Object { (Get-Prop $_ 'state') -eq 'enabled' -and (Get-Prop $_ 'enforcesBroadMfa' $false) })
if ($broad.Count -eq 0) {
    New-Finding -RuleId '11' -TextKey '11a' -Severity 'rot' -Count 1
}
$reportOnlyStale = @($caPolicies | Where-Object {
        (Get-Prop $_ 'state') -eq 'enabledForReportingButNotEnforced' -and
        (Age-Days (Get-Prop $_ 'modifiedDateTime') $now) -gt $p11.reportOnlyStaleDays })
if ($reportOnlyStale.Count -gt 0) {
    New-Finding -RuleId '11' -TextKey '11b' -Severity 'info' -Count $reportOnlyStale.Count -Objekte ($reportOnlyStale | ForEach-Object { $_.name })
}

# --- Regel 12: Enterprise Apps mit hohen Rechten ---------------------------
$r12 = @($entApps | Where-Object { (AsArray (Get-Prop $_ 'highPrivilegePermissions')).Count -gt 0 })
if ($r12.Count -gt 0) {
    New-Finding -RuleId '12' -TextKey '12' -Severity 'gelb' -Count $r12.Count `
        -Objekte ($r12 | ForEach-Object { '{0} ({1})' -f $_.name, ((AsArray $_.highPrivilegePermissions) -join ', ') })
}

# --- Regel 13: Entra-Connect-Sync ------------------------------------------
$p13 = & $P '13'
$hasSyncAccounts = @($entraUsers | Where-Object { Get-Prop $_ 'onPremisesSyncEnabled' $false }).Count -gt 0
if ($hasSyncAccounts -and $connectSync) {
    $syncAgeH = Age-Hours (Get-Prop $connectSync 'lastSyncDateTime') $now
    $disabled = -not (Get-Prop $connectSync 'syncEnabled' $true)
    if ($disabled -or $syncAgeH -gt $p13.syncStaleHours) {
        $detail = if ($disabled) { 'Synchronisation ist deaktiviert' }
        elseif ([double]::IsPositiveInfinity($syncAgeH)) { 'kein Synchronisationszeitpunkt bekannt' }
        else { 'letzte Synchronisierung vor {0:N0} Stunden' -f $syncAgeH }
        New-Finding -RuleId '13' -TextKey '13' -Severity 'rot' -Count 1 -Tokens @{ '{details}' = $detail }
    }
}

# --- Regel 14: Admin-Konten ohne Gegenstueck -------------------------------
$r14 = @($hybrid.cloudOnlyAdmins) + @($hybrid.localOnlyAdmins)
if ($r14.Count -gt 0) {
    New-Finding -RuleId '14' -TextKey '14' -Severity 'gelb' -Count $r14.Count -Objekte $r14 `
        -Extra @{ nurCloud = @($hybrid.cloudOnlyAdmins); nurLokal = @($hybrid.localOnlyAdmins) }
}

# --- Regel 15: UPN-/Attributabweichungen -----------------------------------
if ($hybrid.attributeMismatches.Count -gt 0) {
    $bsp = $hybrid.attributeMismatches | ForEach-Object { '{0} → {1}' -f $_.adUpn, $_.entraUpn }
    New-Finding -RuleId '15' -TextKey '15' -Severity 'info' -Count $hybrid.attributeMismatches.Count -Objekte $bsp
}

# ---------------------------------------------------------------------------
# Delta zum Vor-Snapshot
# ---------------------------------------------------------------------------
function Key-Set($items, [string]$keyProp) {
    $h = @{}; foreach ($i in (AsArray $items)) { $h[[string]$i.$keyProp] = $i }; return $h
}
function Diff-ByKey($curr, $prev, [string]$keyProp, [string[]]$fields) {
    $c = Key-Set $curr $keyProp; $p = Key-Set $prev $keyProp
    $neu = @(); $entfernt = @(); $geaendert = @()
    foreach ($k in $c.Keys) { if (-not $p.ContainsKey($k)) { $neu += $k } }
    foreach ($k in $p.Keys) { if (-not $c.ContainsKey($k)) { $entfernt += $k } }
    foreach ($k in $c.Keys) {
        if ($p.ContainsKey($k)) {
            $felder = @()
            foreach ($f in $fields) {
                $cv = Get-Prop $c[$k] $f; $pv = Get-Prop $p[$k] $f
                $cs = if ($cv -is [System.Array]) { ($cv -join '|') } else { [string]$cv }
                $ps = if ($pv -is [System.Array]) { ($pv -join '|') } else { [string]$pv }
                if ($cs -ne $ps) { $felder += [ordered]@{ feld = $f; vorher = $ps; nachher = $cs } }
            }
            if ($felder.Count -gt 0) { $geaendert += [ordered]@{ key = $k; felder = $felder } }
        }
    }
    return [ordered]@{ neu = $neu; entfernt = $entfernt; geaendert = $geaendert }
}

$delta = [ordered]@{ present = $false; isExample = $true }
if ($prev) {
    $pAd = $prev.ad; $pEntra = $prev.entra
    $secHighlights = New-Object System.Collections.Generic.List[object]

    $dUsers = Diff-ByKey $adUsers (AsArray (Get-Prop $pAd 'users')) 'key' @('enabled', 'pwdNeverExpires', 'adminCount', 'lastLogon')
    $dComp  = Diff-ByKey $adComputers (AsArray (Get-Prop $pAd 'computers')) 'key' @('enabled', 'os', 'lastLogon')
    $dEntra = Diff-ByKey $entraUsers (AsArray (Get-Prop $pEntra 'users')) 'id' @('accountEnabled', 'adminRoles', 'assignedLicenses', 'upn')
    $dApps  = Diff-ByKey $entApps (AsArray (Get-Prop $pEntra 'enterpriseApps')) 'appId' @('highPrivilegePermissions')
    $dCa    = Diff-ByKey $caPolicies (AsArray (Get-Prop $pEntra 'conditionalAccessPolicies')) 'id' @('state')
    $dLic   = Diff-ByKey $licenses (AsArray (Get-Prop $pEntra 'licenses')) 'skuId' @('purchased', 'assigned')

    # Passwortrichtlinie (Einzelobjekt)
    $pwChanges = @()
    $cpw = Get-Prop $ad 'passwordPolicy'; $ppw = Get-Prop $pAd 'passwordPolicy'
    if ($cpw -and $ppw) {
        foreach ($f in @('minPasswordLength', 'passwordHistoryCount', 'maxPasswordAgeDays', 'lockoutThreshold', 'complexityEnabled')) {
            $cv = [string](Get-Prop $cpw $f); $pv = [string](Get-Prop $ppw $f)
            if ($cv -ne $pv) { $pwChanges += [ordered]@{ feld = $f; vorher = $pv; nachher = $cv } }
        }
    }

    # Privilegierte Gruppen: Mitglieder-Diff + Sicherheits-Highlights
    $pgCurr = Key-Set $privGroups 'name'; $pgPrev = Key-Set (AsArray (Get-Prop $pAd 'privilegedGroups')) 'name'
    $pgChanges = @()
    foreach ($name in $pgCurr.Keys) {
        if ($pgPrev.ContainsKey($name)) {
            $cm = AsArray (Get-Prop $pgCurr[$name] 'members'); $pm = AsArray (Get-Prop $pgPrev[$name] 'members')
            $addM = @($cm | Where-Object { $pm -notcontains $_ })
            $delM = @($pm | Where-Object { $cm -notcontains $_ })
            if ($addM.Count -gt 0 -or $delM.Count -gt 0) {
                $pgChanges += [ordered]@{ gruppe = $name; neu = $addM; entfernt = $delM }
                foreach ($m in $addM) { $secHighlights.Add([ordered]@{ typ = 'Neues Mitglied in privilegierter Gruppe'; text = ('{0} → {1}' -f $m, $name) }) }
            }
        }
    }

    # Sicherheits-Highlights aus den uebrigen Diffs
    foreach ($k in $dApps.neu) { $secHighlights.Add([ordered]@{ typ = 'Neue Enterprise App'; text = (($entApps | Where-Object { $_.appId -eq $k } | Select-Object -First 1).name) }) }
    foreach ($k in $dCa.neu) { $secHighlights.Add([ordered]@{ typ = 'Neue Conditional-Access-Policy'; text = (($caPolicies | Where-Object { $_.id -eq $k } | Select-Object -First 1).name) }) }
    foreach ($ch in $dEntra.geaendert) {
        $roleChange = $ch.felder | Where-Object { $_.feld -eq 'adminRoles' }
        if ($roleChange) {
            $before = @($roleChange.vorher -split '\|' | Where-Object { $_ }); $after = @($roleChange.nachher -split '\|' | Where-Object { $_ })
            $added = @($after | Where-Object { $before -notcontains $_ })
            if ($added.Count -gt 0) {
                $nm = ($entraUsers | Where-Object { $_.id -eq $ch.key } | Select-Object -First 1).displayName
                $secHighlights.Add([ordered]@{ typ = 'Neue Admin-Rolle'; text = ('{0}: {1}' -f $nm, ($added -join ', ')) })
            }
        }
        $enabledChange = $ch.felder | Where-Object { $_.feld -eq 'accountEnabled' -and $_.vorher -eq 'False' -and $_.nachher -eq 'True' }
        if ($enabledChange) {
            $nm = ($entraUsers | Where-Object { $_.id -eq $ch.key } | Select-Object -First 1).displayName
            $secHighlights.Add([ordered]@{ typ = 'Konto reaktiviert'; text = $nm })
        }
    }
    foreach ($ch in $dUsers.geaendert) {
        $enabledChange = $ch.felder | Where-Object { $_.feld -eq 'enabled' -and $_.vorher -eq 'False' -and $_.nachher -eq 'True' }
        if ($enabledChange) {
            $nm = ($adUsers | Where-Object { $_.key -eq $ch.key } | Select-Object -First 1).displayName
            $secHighlights.Add([ordered]@{ typ = 'Konto reaktiviert'; text = ('{0} (lokal)' -f $nm) })
        }
    }

    $delta = [ordered]@{
        present    = $true
        isExample  = $false
        vonStand   = $prev.meta.collectedAt
        bisStand   = $snapshot.meta.collectedAt
        adUsers    = $dUsers
        adComputers= $dComp
        entraUsers = $dEntra
        enterpriseApps = $dApps
        caPolicies = $dCa
        licenses   = $dLic
        privilegedGroups = $pgChanges
        passwordPolicy = $pwChanges
        securityHighlights = $secHighlights.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Kennzahlen & Ergebnisobjekt
# ---------------------------------------------------------------------------
$rot  = @($findings | Where-Object { $_.severity -eq 'rot' }).Count
$gelb = @($findings | Where-Object { $_.severity -eq 'gelb' }).Count
$info = @($findings | Where-Object { $_.severity -eq 'info' }).Count

$assignedTotal = 0; foreach ($l in $licenses) { $assignedTotal += [int](Get-Prop $l 'assigned' 0) }
$guests = @($entraUsers | Where-Object { (Get-Prop $_ 'userType' 'Member') -eq 'Guest' }).Count

$lizenzFinding = $findings | Where-Object { $_.ruleId -eq '7' } | Select-Object -First 1
$lizenzEurJahr = if ($lizenzFinding) { $lizenzFinding.eurJahr } else { 0 }

$result = [ordered]@{
    meta = [ordered]@{
        produkt            = 'Lagebild'
        analyzerVersion    = '1.0'
        regelwerkVersion   = $rulesDoc.regelwerkVersion
        analysiertAm       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        snapshotCollectedAt= $snapshot.meta.collectedAt
        previousCollectedAt= if ($prev) { $prev.meta.collectedAt } else { $null }
        domain             = $snapshot.meta.domain
        tenantId           = $snapshot.meta.tenantId
        warnings           = AsArray (Get-Prop $snapshot.meta 'warnings')
    }
    kennzahlen = [ordered]@{
        rot = $rot; gelb = $gelb; info = $info; findingsGesamt = $findings.Count
        adUsers = $adUsers.Count; adComputers = $adComputers.Count; domainControllers = $adDcs.Count
        entraUsers = $entraUsers.Count; gaeste = $guests
        lizenzenZugewiesen = $assignedTotal; lizenzVerschwendungEurJahr = $lizenzEurJahr
    }
    hybrid   = $hybrid
    findings = $findings.ToArray()
    delta    = $delta
}

if ($OutFile) {
    $result | ConvertTo-Json -Depth 12 | Set-Content -Path $OutFile -Encoding UTF8
    Write-Host ("Analyse geschrieben: {0}  (rot={1}, gelb={2}, info={3}, Findings={4})" -f $OutFile, $rot, $gelb, $info, $findings.Count)
}
else {
    $result
}
