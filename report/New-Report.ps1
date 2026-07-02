<#
.SYNOPSIS
    Rendert aus einem Snapshot (+ optionalem Vor-Snapshot) den selbstenthaltenden
    HTML-Report "Lagebild".
.DESCRIPTION
    Read-only. Ruft bei Bedarf den Analyzer auf (oder liest ein fertiges Analyse-JSON)
    und fuellt report/template.html. Das Ergebnis ist EINE HTML-Datei ohne externe
    Ressourcen – offline im Browser lauffaehig und sauber als PDF druckbar.
.PARAMETER SnapshotPath
    Aktueller Snapshot (JSON).
.PARAMETER PreviousPath
    Optional: Vor-Snapshot fuer die Delta-Sektion.
.PARAMETER AnalysisPath
    Optional: bereits erzeugtes Analyse-JSON. Ohne Angabe wird der Analyzer aufgerufen.
.PARAMETER OutFile
    Zieldatei (HTML). Standard: ./lagebild-report.html
.PARAMETER FirmenName
    Firmenname fuer Deckblatt/Kopf.
.EXAMPLE
    pwsh ./report/New-Report.ps1 -SnapshotPath ./samples/snapshot-beispiel-2.json -PreviousPath ./samples/snapshot-beispiel-1.json -OutFile ./report.html -FirmenName "Muster Maschinenbau GmbH"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SnapshotPath,
    [string]$PreviousPath,
    [string]$AnalysisPath,
    [string]$OutFile = './lagebild-report.html',
    [string]$FirmenName = 'Beispiel GmbH'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot   = Split-Path $PSScriptRoot -Parent
$EngineDir  = Join-Path $RepoRoot 'engine'
$TemplateP  = Join-Path $PSScriptRoot 'template.html'

function Read-Json([string]$p) { Get-Content -Path $p -Raw -Encoding UTF8 | ConvertFrom-Json }
function Get-Prop($o, [string]$n, $d = $null) { if ($null -eq $o) { return $d }; $p = $o.PSObject.Properties[$n]; if ($null -eq $p -or $null -eq $p.Value) { return $d }; $p.Value }
function AsArray($v) { if ($null -eq $v) { $o = @() } else { $o = @($v) }; return , $o }
# Baut HTML-Zeilen robust per foreach (vermeidet fragile AsArray|ForEach-Pipelines).
function Rows($items, [scriptblock]$fmt) {
    $sb = [System.Text.StringBuilder]::new()
    foreach ($it in @($items)) { [void]$sb.Append([string](& $fmt $it)) }
    $sb.ToString()
}
function E([string]$s) { if ($null -eq $s) { return '' }; $s.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;') }
function Eur([double]$v) { ('{0:N2}' -f $v).Replace(',', 'X').Replace('.', ',').Replace('X', '.') + ' €' }
function DeDate([string]$iso) {
    if ([string]::IsNullOrWhiteSpace($iso)) { return '—' }
    try { return ([datetimeoffset]::Parse($iso)).ToString('dd.MM.yyyy, HH:mm') + ' Uhr' } catch { return $iso }
}
function DeDateShort([string]$iso) {
    if ([string]::IsNullOrWhiteSpace($iso)) { return '—' }
    try { return ([datetimeoffset]::Parse($iso)).ToString('dd.MM.yyyy') } catch { return $iso }
}

# --- Analyse beschaffen ----------------------------------------------------
if ($AnalysisPath) { $analysis = Read-Json $AnalysisPath }
else {
    $analyzer = Join-Path $EngineDir 'Invoke-Analysis.ps1'
    if ($PreviousPath) { $analysis = & $analyzer -SnapshotPath $SnapshotPath -PreviousPath $PreviousPath }
    else { $analysis = & $analyzer -SnapshotPath $SnapshotPath }
}
# Einheitliche Objektform (der Analyzer liefert in-process OrderedDictionaries,
# aus Datei PSCustomObjects) – per JSON-Roundtrip normalisieren.
$analysis = $analysis | ConvertTo-Json -Depth 15 | ConvertFrom-Json

$snap    = Read-Json $SnapshotPath
$pricing = Read-Json (Join-Path $EngineDir 'pricing.json')

$k  = $analysis.kennzahlen
$hy = $analysis.hybrid
$findings = AsArray $analysis.findings
$sevRank = @{ rot = 0; gelb = 1; info = 2 }
$sevLabel = @{ rot = 'Kritisch'; gelb = 'Warnung'; info = 'Hinweis' }

# --- Deckblatt-Bausteine ---------------------------------------------------
$erhebung = DeDate $snap.meta.collectedAt
$objKennzahlen = ('<strong>{0}</strong> Benutzer · <strong>{1}</strong> Computer · <strong>{2}</strong> Domain Controller · <strong>{3}</strong> Cloud-Konten · <strong>{4}</strong> Lizenzpakete' -f `
        $k.adUsers, $k.adComputers, $k.domainControllers, $k.entraUsers, (AsArray $snap.entra.licenses).Count)

# --- Warn-Hinweis (Datenluecken) -------------------------------------------
$warnHtml = ''
$warnings = AsArray (Get-Prop $snap.meta 'warnings')
if ($warnings.Count -gt 0) {
    $items = ($warnings | ForEach-Object { '<li>{0}: {1}</li>' -f (E $_.scope), (E $_.message) }) -join ''
    $warnHtml = "<div class=""warnung""><strong>Hinweis auf Datenlücken:</strong> Einzelne Abfragen konnten nicht vollständig ausgeführt werden. Betroffene Bereiche sind im Report als „—“ gekennzeichnet.<ul>$items</ul></div>"
}

# --- Ampel-Kacheln ---------------------------------------------------------
$regelnMitBefund = @($findings | Select-Object -ExpandProperty ruleId -Unique).Count
$gruen = 15 - $regelnMitBefund
$euroJahr = [double](Get-Prop $k 'lizenzVerschwendungEurJahr' 0)
$kacheln = @"
<div class="kachel rot"><div class="zahl">$($k.rot)</div><div class="label">Kritische Findings</div></div>
<div class="kachel gelb"><div class="zahl">$($k.gelb)</div><div class="label">Warnungen</div></div>
<div class="kachel gruen"><div class="zahl">$gruen</div><div class="label">Unauffällige Prüfpunkte (von 15)</div></div>
<div class="kachel euro"><div class="zahl">$(Eur $euroJahr)</div><div class="label">Vermeidbare Lizenzkosten / Jahr</div></div>
"@

# --- Top-5-Findings --------------------------------------------------------
$top = $findings | Sort-Object @{ e = { $sevRank[$_.severity] } }, @{ e = { - [int]$_.count } } | Select-Object -First 5
$topHtml = ($top | ForEach-Object {
        '<li><span class="pill {0}">{1}</span>{2}</li>' -f $_.severity, $sevLabel[$_.severity], (E $_.summary)
    }) -join "`n"

# --- Hybrid-Sektion --------------------------------------------------------
$cs = $snap.entra.connectSync
$syncStatus = if (-not (Get-Prop $cs 'syncEnabled' $true)) { '<span class="del-weg">deaktiviert</span>' }
elseif ($null -eq (Get-Prop $cs 'lastSyncDateTime')) { '<span class="del-weg">unbekannt</span>' }
else { 'zuletzt ' + (DeDate $cs.lastSyncDateTime) }
$hybridFindings = $findings | Where-Object { $_.quelle -eq 'hybrid' }
$hybridFindHtml = if (@($hybridFindings).Count -gt 0) {
    '<table><thead><tr><th>Schweregrad</th><th>Befund</th></tr></thead><tbody>' +
    (($hybridFindings | ForEach-Object { '<tr><td><span class="pill {0}">{1}</span></td><td>{2}</td></tr>' -f $_.severity, $sevLabel[$_.severity], (E $_.summary) }) -join '') +
    '</tbody></table>'
}
else { '<p class="grau">Keine Hybrid-Auffälligkeiten.</p>' }
$hybridHtml = @"
<dl class="kv">
  <dt>Synchronisierte Konten (AD ↔ Cloud)</dt><dd>$($hy.matchedUsers)</dd>
  <dt>Nur lokal (kein Cloud-Pendant)</dt><dd>$($hy.adOnlyUsers.Count)</dd>
  <dt>Nur Cloud (kein lokales Pendant)</dt><dd>$($hy.cloudOnlyUsers.Count)</dd>
  <dt>Entra-Connect-Synchronisation</dt><dd>$syncStatus</dd>
  <dt>Entra-Connect-Server</dt><dd class="mono">$(E (Get-Prop $cs 'syncServer' '—'))</dd>
</dl>
$hybridFindHtml
"@

# --- Delta-Sektion ---------------------------------------------------------
function Delta-Tabelle($titel, $obj, $labelNeu = 'Neu', $labelWeg = 'Entfernt') {
    $neu = AsArray (Get-Prop $obj 'neu'); $weg = AsArray (Get-Prop $obj 'entfernt')
    if ($neu.Count -eq 0 -and $weg.Count -eq 0) { return '' }
    $rows = ''
    foreach ($n in $neu) { $rows += '<tr><td><span class="del-neu">+ ' + (E ([string]$n)) + '</span></td></tr>' }
    foreach ($w in $weg) { $rows += '<tr><td><span class="del-weg">' + (E ([string]$w)) + '</span></td></tr>' }
    return "<h3>$titel</h3><table><thead><tr><th>$labelNeu / $labelWeg</th></tr></thead><tbody>$rows</tbody></table>"
}

$d = $analysis.delta
if (Get-Prop $d 'present' $false) {
    $sh = AsArray (Get-Prop $d 'securityHighlights')
    $shHtml = ''
    if ($sh.Count -gt 0) {
        $lis = ($sh | ForEach-Object { '<li><span class="pill rot">{0}</span>{1}</li>' -f (E $_.typ), (E $_.text) }) -join ''
        $shHtml = "<div class=""highlight-box""><strong>Sicherheitsrelevante Veränderungen</strong><ul class=""top"">$lis</ul></div>"
    }
    $pgHtml = ''
    foreach ($pg in (AsArray (Get-Prop $d 'privilegedGroups'))) {
        $chg = @()
        foreach ($m in (AsArray $pg.neu)) { $chg += '<span class="del-neu">+ ' + (E $m) + '</span>' }
        foreach ($m in (AsArray $pg.entfernt)) { $chg += '<span class="del-weg">' + (E $m) + '</span>' }
        $pgHtml += '<tr><td>' + (E $pg.gruppe) + '</td><td>' + ($chg -join '<br>') + '</td></tr>'
    }
    if ($pgHtml) { $pgHtml = "<h3>Privilegierte Gruppen</h3><table><thead><tr><th>Gruppe</th><th>Mitglieder-Änderung</th></tr></thead><tbody>$pgHtml</tbody></table>" }
    $pwHtml = ''
    foreach ($c in (AsArray (Get-Prop $d 'passwordPolicy'))) {
        $pwHtml += '<tr><td>' + (E $c.feld) + '</td><td><span class="del-weg">' + (E $c.vorher) + '</span> → <span class="del-neu">' + (E $c.nachher) + '</span></td></tr>'
    }
    if ($pwHtml) { $pwHtml = "<h3>Passwortrichtlinie</h3><table><thead><tr><th>Einstellung</th><th>Änderung</th></tr></thead><tbody>$pwHtml</tbody></table>" }

    $deltaHtml = @"
<p class="grau klein">Vergleich $(DeDateShort $d.vonStand) → $(DeDateShort $d.bisStand)</p>
$shHtml
$(Delta-Tabelle 'Benutzerkonten (lokal)' $d.adUsers)
$(Delta-Tabelle 'Computerkonten' $d.adComputers)
$(Delta-Tabelle 'Cloud-Konten' $d.entraUsers)
$(Delta-Tabelle 'Enterprise Apps' $d.enterpriseApps)
$(Delta-Tabelle 'Conditional-Access-Policies' $d.caPolicies)
$pgHtml
$pwHtml
"@
}
else {
    $deltaHtml = @"
<p>Dies ist der <strong>erste erfasste Lauf</strong> – es liegt noch kein Vergleichsstand vor. Ab dem nächsten Lauf werden hier alle Veränderungen (neue, entfernte und geänderte Objekte) objektgenau ausgewiesen, sicherheitsrelevante Änderungen hervorgehoben.</p>
<div class="beispiel-wz">
  <span class="beispiel-tag">Beispiel-Darstellung</span>
  <div class="highlight-box"><strong>Sicherheitsrelevante Veränderungen</strong>
    <ul class="top">
      <li><span class="pill rot">Neues Mitglied in privilegierter Gruppe</span>max.muster@firma.de → Domain Admins</li>
      <li><span class="pill rot">Neue Admin-Rolle</span>Erika Beispiel: User Administrator</li>
      <li><span class="pill rot">Konto reaktiviert</span>alt.konto@firma.de</li>
    </ul>
  </div>
  <h3>Benutzerkonten (lokal)</h3>
  <table><thead><tr><th>Neu / Entfernt</th></tr></thead>
    <tbody><tr><td><span class="del-neu">+ neuer.mitarbeiter@firma.de</span></td></tr>
    <tr><td><span class="del-weg">ausgeschieden@firma.de</span></td></tr></tbody></table>
</div>
"@
}

# --- Notfall-Steckbrief ----------------------------------------------------
$dcRows = Rows $snap.ad.domainControllers {
    param($x)
    $roles = (@(Get-Prop $x 'roles') -join ', '); if (-not $roles) { $roles = '—' }
    '<tr><td class="mono">{0}</td><td>{1}</td><td class="mono">{2}</td><td>{3}</td><td>{4}</td><td>{5}</td></tr>' -f `
    (E $x.name), (E $x.os), (E (Get-Prop $x 'ipv4' '—')), (E (Get-Prop $x 'site' '—')), (E $roles), (DeDateShort (Get-Prop $x 'lastBootTime'))
}
$adAdmins = New-Object System.Collections.Generic.List[string]
foreach ($g in (AsArray $snap.ad.privilegedGroups)) {
    if (@('Domain Admins', 'Enterprise Admins') -contains $g.name) {
        foreach ($m in (AsArray $g.members)) { if ($adAdmins -notcontains $m) { $adAdmins.Add($m) } }
    }
}
$cloudAdmins = @($snap.entra.users | Where-Object { (AsArray (Get-Prop $_ 'adminRoles')).Count -gt 0 } | ForEach-Object { '{0} ({1})' -f $_.upn, ((AsArray $_.adminRoles) -join ', ') })
$licRows = Rows $snap.entra.licenses {
    param($x)
    $pi = Get-Prop $pricing.preiseProNutzerProMonat ([string]$x.skuPartNumber)
    $preis = if ($pi) { Eur ([double]$pi.eur) } else { '—' }
    '<tr><td>{0}</td><td class="num">{1}</td><td class="num">{2}</td><td class="num">{3}</td></tr>' -f `
    (E $x.friendlyName), (Get-Prop $x 'purchased' '—'), (Get-Prop $x 'assigned' '—'), $preis
}
$notfallHtml = @"
<h3>Domain Controller &amp; Rollen</h3>
<table><thead><tr><th>Name</th><th>Betriebssystem</th><th>IPv4</th><th>Standort</th><th>FSMO-Rollen</th><th>Letzter Neustart</th></tr></thead><tbody>$dcRows</tbody></table>
<div class="kv">
  <dt>Domäne</dt><dd class="mono">$(E $snap.meta.domain)</dd>
  <dt>Tenant-ID</dt><dd class="mono">$(E $snap.meta.tenantId)</dd>
  <dt>Entra-Connect-Server</dt><dd class="mono">$(E (Get-Prop $cs 'syncServer' '—'))</dd>
</div>
<h3>Privilegierte Konten – lokal (Domain/Enterprise Admins)</h3>
<div class="objekte">$(( $adAdmins | ForEach-Object { '<div class="mono">' + (E $_) + '</div>' }) -join '')</div>
<h3>Privilegierte Konten – Cloud (Entra-Admin-Rollen)</h3>
<div class="objekte">$(( $cloudAdmins | ForEach-Object { '<div class="mono">' + (E $_) + '</div>' }) -join '')</div>
<h3>Lizenzübersicht</h3>
<table><thead><tr><th>Paket</th><th class="num">Gekauft</th><th class="num">Zugewiesen</th><th class="num">Preis/Nutzer/Monat</th></tr></thead><tbody>$licRows</tbody></table>
"@

# --- Findings im Detail ----------------------------------------------------
$findSorted = $findings | Sort-Object @{ e = { $sevRank[$_.severity] } }, @{ e = { - [int]$_.count } }
$findHtml = ($findSorted | ForEach-Object {
        $objs = AsArray $_.objekte
        $objHtml = if ($objs.Count -gt 0) {
            '<div class="objekte">' + (($objs | ForEach-Object { '<div>• ' + (E ([string]$_)) + '</div>' }) -join '') + '</div>'
        }
        else { '' }
        @"
<details class="finding $($_.severity)" open>
  <summary><span class="pill $($_.severity)">$($sevLabel[$_.severity])</span> <span class="titel">$(E $_.titel)</span> <span class="meta">· $($_.kategorie) · $($_.count) betroffen</span></summary>
  <div class="inhalt">
    <p>$(E $_.beschreibung)</p>
    $objHtml
    <div class="empfehlung"><strong>Empfehlung:</strong> $(E $_.empfehlung)</div>
  </div>
</details>
"@
    }) -join "`n"

# --- Anhang: Rohtabellen ---------------------------------------------------
function Anhang-Tabelle($titel, $kopf, $zeilen) {
    if (-not $zeilen) { $zeilen = '<tr><td colspan="9" class="grau">Keine Daten.</td></tr>' }
    $th = ($kopf | ForEach-Object { '<th>' + $_ + '</th>' }) -join ''
    "<details class=""anhang""><summary>$titel</summary><table><thead><tr>$th</tr></thead><tbody>$zeilen</tbody></table></details>"
}
$uRows = Rows $snap.ad.users {
    param($x)
    '<tr><td class="mono">{0}</td><td>{1}</td><td>{2}</td><td>{3}</td></tr>' -f `
    (E $x.upn), (E $x.displayName), $(if ($x.enabled) { 'aktiv' } else { 'deaktiviert' }), (DeDateShort (Get-Prop $x 'lastLogon'))
}
$cRows = Rows $snap.ad.computers {
    param($x)
    '<tr><td class="mono">{0}</td><td>{1}</td><td>{2}</td><td>{3}</td></tr>' -f `
    (E $x.name), (E $x.os), $(if ($x.enabled) { 'aktiv' } else { 'deaktiviert' }), (DeDateShort (Get-Prop $x 'lastLogon'))
}
$lRows = Rows $snap.entra.licenses {
    param($x)
    '<tr><td>{0}</td><td class="mono">{1}</td><td class="num">{2}</td><td class="num">{3}</td></tr>' -f `
    (E $x.friendlyName), (E $x.skuPartNumber), (Get-Prop $x 'purchased' '—'), (Get-Prop $x 'assigned' '—')
}
$caRows = Rows $snap.entra.conditionalAccessPolicies {
    param($x)
    '<tr><td>{0}</td><td>{1}</td><td>{2}</td></tr>' -f (E $x.name), (E $x.state), (E (Get-Prop $x 'summary' ''))
}
$appRows = Rows $snap.entra.enterpriseApps {
    param($x)
    '<tr><td>{0}</td><td>{1}</td></tr>' -f (E $x.name), (E (@(Get-Prop $x 'highPrivilegePermissions') -join ', '))
}
$anhangHtml = @"
$(Anhang-Tabelle "Benutzer ($($k.adUsers))" @('UPN','Name','Status','Letzte Anmeldung') $uRows)
$(Anhang-Tabelle "Computer ($($k.adComputers))" @('Name','Betriebssystem','Status','Letzte Anmeldung') $cRows)
$(Anhang-Tabelle "Lizenzen" @('Paket','SKU','Gekauft','Zugewiesen') $lRows)
$(Anhang-Tabelle "Conditional-Access-Policies" @('Name','Status','Beschreibung') $caRows)
$(Anhang-Tabelle "Enterprise Apps" @('Name','Hochprivilegierte Berechtigungen') $appRows)
"@

# --- Template fuellen ------------------------------------------------------
$html = Get-Content -Path $TemplateP -Raw -Encoding UTF8
$map = [ordered]@{
    '{{PRODUKT_VERSION}}'   = $analysis.meta.analyzerVersion
    '{{PRODUKT}}'           = 'Lagebild'
    '{{FIRMENNAME}}'        = (E $FirmenName)
    '{{ERHEBUNG_DATUM}}'    = $erhebung
    '{{OBJEKT_KENNZAHLEN}}' = $objKennzahlen
    '{{WARN_HINWEIS}}'      = $warnHtml
    '{{AMPEL_KACHELN}}'     = $kacheln
    '{{TOP_FINDINGS}}'      = $topHtml
    '{{HYBRID_INHALT}}'     = $hybridHtml
    '{{DELTA_INHALT}}'      = $deltaHtml
    '{{NOTFALL_INHALT}}'    = $notfallHtml
    '{{FINDINGS_INHALT}}'   = $findHtml
    '{{ANHANG_INHALT}}'     = $anhangHtml
    '{{ANALYSE_DATUM}}'     = (DeDate $analysis.meta.analysiertAm)
    '{{DOMAIN}}'            = (E $snap.meta.domain)
    '{{TENANT}}'            = (E $snap.meta.tenantId)
}
foreach ($key in $map.Keys) { $html = $html.Replace($key, [string]$map[$key]) }

$outDir = Split-Path -Parent $OutFile
if ($outDir -and -not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$html | Set-Content -Path $OutFile -Encoding UTF8
Write-Host ("Report geschrieben: {0}  ({1} Zeichen)" -f $OutFile, $html.Length)
