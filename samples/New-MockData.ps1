<#
.SYNOPSIS
    Erzeugt die beiden Mock-Snapshots der fiktiven "Muster Maschinenbau GmbH".
.DESCRIPTION
    Deterministisch (fester Seed). Snapshot 1 enthaelt absichtlich Findings fuer
    ALLE 15 Regeln. Snapshot 2 entsteht aus Snapshot 1 durch ~15 realistische
    Aenderungen (inkl. sicherheitsrelevanter Aenderungen fuer das Delta).

    Reines Entwickler-Werkzeug – im Produktivbetrieb liefern die Kollektoren die
    Snapshots. Der Report/Analyzer haengt NICHT von diesem Skript ab.
.EXAMPLE
    pwsh ./samples/New-MockData.ps1
#>
[CmdletBinding()]
param(
    [string]$OutDir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'

$DomainDns = 'muster-maschinenbau.local'
$MailDom   = 'muster-maschinenbau.de'
$TenantId  = '8f4b2c9a-7d31-4e55-9a01-3b6d2f1e77aa'

# Bezugszeitpunkt Lauf 1. Alle Altersberechnungen laufen gegen diesen Wert,
# damit Findings unabhaengig vom realen Datum reproduzierbar sind.
$Base1 = [datetime]'2026-06-30T02:00:00'
$Base2 = [datetime]'2026-07-01T02:00:00'   # Lauf 2: ein Tag spaeter

$OU = @{
    Staff    = "OU=Mitarbeiter,DC=muster-maschinenbau,DC=local"
    Clients  = "OU=Clients,DC=muster-maschinenbau,DC=local"
    Server   = "OU=Server,DC=muster-maschinenbau,DC=local"
    Service  = "OU=Service Accounts,DC=muster-maschinenbau,DC=local"
    Admins   = "OU=Administratoren,DC=muster-maschinenbau,DC=local"
}

$rng = [System.Random]::new(20260630)

function Iso([datetime]$d) { $d.ToString('yyyy-MM-ddTHH:mm:ss') + '+02:00' }
function DaysAgo([datetime]$base, [double]$days) { Iso($base.AddDays(-$days)) }
function Copy-Deep($o) { if ($null -eq $o) { return $null }; $o | ConvertTo-Json -Depth 20 | ConvertFrom-Json }

$FirstNames = @('Martina','Andreas','Sabine','Peter','Julia','Thomas','Nicole','Michael',
    'Claudia','Stefan','Petra','Markus','Susanne','Christian','Anja','Frank','Katrin','Jens',
    'Birgit','Dirk','Sandra','Uwe','Melanie','Ralf','Silke','Holger','Nadine','Bernd',
    'Kerstin','Oliver','Manuela','Torsten','Simone','Kai','Yvonne','Sven','Heike','Marco',
    'Daniela','Jan')
$LastNames = @('Becker','Wirth','Kraus','Ludwig','Schmidt','Mueller','Fischer','Weber',
    'Wagner','Hoffmann','Schulz','Koch','Richter','Klein','Wolf','Neumann','Schwarz','Braun',
    'Zimmermann','Krause','Hartmann','Lange','Werner','Krueger','Lehmann','Koehler','Herrmann',
    'Walter','Koenig','Mayer','Huber','Kaiser','Fuchs','Peters','Lang','Scholz','Moeller',
    'Weiss','Jung','Vogel','Friedrich','Keller','Guenther','Frank','Berger','Winkler','Roth',
    'Beck','Lorenz','Baumann')

# ---------------------------------------------------------------------------
# AD-Benutzer aufbauen
# ---------------------------------------------------------------------------
$usedSam = @{}
function New-Sam([string]$first, [string]$last) {
    $s = ('{0}.{1}' -f $first.Substring(0,1), $last).ToLower()
    $s = $s -replace '[^a-z.]', ''
    $base = $s; $i = 1
    while ($usedSam.ContainsKey($s)) { $i++; $s = "$base$i" }
    $usedSam[$s] = $true
    return $s
}

$adUsers = [System.Collections.Generic.List[object]]::new()

function Add-AdUser {
    param(
        [string]$First, [string]$Last, [string]$Sam,
        [bool]$Enabled = $true,
        [Nullable[double]]$LastLogonDaysAgo = 3,
        [double]$PwdLastSetDaysAgo = 120,
        [bool]$PwdNeverExpires = $false,
        [int]$AdminCount = 0,
        [string[]]$Groups = @(),
        [string]$Ou = $OU.Staff,
        # Hybrid/Entra-Steuerung (interne Felder, werden nicht serialisiert):
        [bool]$Sync = $true,
        [Nullable[double]]$EntraLastSignInDaysAgo,
        [bool]$MfaCapable = $true,
        [string[]]$AdminRoles = @(),
        [string[]]$Licenses = @('SPE_E3'),
        [string]$EntraUpnOverride,
        [bool]$EntraEnabled = $true
    )
    if (-not $Sam) { $Sam = New-Sam $First $Last }
    $upn = "$Sam@$MailDom"
    $u = [ordered]@{
        key             = $upn
        sam             = $Sam
        upn             = $upn
        displayName     = "$First $Last"
        enabled         = $Enabled
        lastLogon       = $(if ($null -eq $LastLogonDaysAgo) { $null } else { DaysAgo $Base1 $LastLogonDaysAgo })
        pwdLastSet      = DaysAgo $Base1 $PwdLastSetDaysAgo
        pwdNeverExpires = $PwdNeverExpires
        adminCount      = $AdminCount
        groups          = $Groups
        ou              = $Ou
        # interne Steuerfelder (Prefix _), vor Serialisierung entfernt:
        _sync           = $Sync
        _entraSignIn    = $EntraLastSignInDaysAgo
        _mfa            = $MfaCapable
        _adminRoles     = $AdminRoles
        _licenses       = $Licenses
        _entraUpn       = $(if ($EntraUpnOverride) { $EntraUpnOverride } else { $upn })
        _entraEnabled   = $EntraEnabled
        _first          = $First
        _last           = $Last
    }
    $adUsers.Add($u)
    return $u
}

# --- Gesunde Fueller-Benutzer (triggern KEINE Regel) -----------------------
$fillerCount = 120
for ($i = 0; $i -lt $fillerCount; $i++) {
    $f = $FirstNames[$rng.Next($FirstNames.Count)]
    $l = $LastNames[$rng.Next($LastNames.Count)]
    Add-AdUser -First $f -Last $l -LastLogonDaysAgo ($rng.Next(0,25)) `
        -PwdLastSetDaysAgo ($rng.Next(20,160)) -EntraLastSignInDaysAgo ($rng.Next(0,25)) | Out-Null
}

# --- R1: 12 aktive Benutzer ohne Anmeldung > 90 Tage -----------------------
# (synchronisiert, aber Entra-Twin unlizenziert -> keine R7-Wechselwirkung)
for ($i = 0; $i -lt 12; $i++) {
    $f = $FirstNames[$rng.Next($FirstNames.Count)]
    $l = $LastNames[$rng.Next($LastNames.Count)]
    Add-AdUser -First $f -Last $l -LastLogonDaysAgo ($rng.Next(95,400)) `
        -EntraLastSignInDaysAgo ($rng.Next(95,400)) -Licenses @() | Out-Null
}

# --- R3: "Kennwort laeuft nie ab" ausserhalb Service-Account-OU ------------
# 2 nicht-privilegierte (gelb-Anteil)
Add-AdUser -First 'Rainer' -Last 'Sommer' -PwdNeverExpires $true -Ou $OU.Staff -LastLogonDaysAgo 5 -EntraLastSignInDaysAgo 5 | Out-Null
Add-AdUser -First 'Gisela' -Last 'Vogt'   -PwdNeverExpires $true -Ou $OU.Staff -LastLogonDaysAgo 8 -EntraLastSignInDaysAgo 8 | Out-Null

# --- Admin-Konten / privilegierte Gruppen ----------------------------------
# a.wirth: gesunder Enterprise/Domain Admin mit MFA
Add-AdUser -First 'Andreas' -Last 'Wirth' -Sam 'a.wirth' -Ou $OU.Admins -AdminCount 1 `
    -Groups @('Domain Admins','Enterprise Admins') -AdminRoles @('Global Administrator') `
    -LastLogonDaysAgo 1 -EntraLastSignInDaysAgo 1 | Out-Null
# s.kraus: Domain Admin, GA, MFA
Add-AdUser -First 'Sabine' -Last 'Kraus' -Sam 's.kraus' -Ou $OU.Admins -AdminCount 1 `
    -Groups @('Domain Admins') -AdminRoles @('Global Administrator') `
    -LastLogonDaysAgo 2 -EntraLastSignInDaysAgo 2 | Out-Null
# m.becker: Domain Admin + GA OHNE MFA (R8) + pwdNeverExpires ausserhalb Service-OU & privilegiert (R3 rot)
Add-AdUser -First 'Martina' -Last 'Becker' -Sam 'm.becker' -Ou $OU.Admins -AdminCount 1 `
    -Groups @('Domain Admins') -AdminRoles @('Global Administrator') -MfaCapable $false `
    -PwdNeverExpires $true -LastLogonDaysAgo 1 -EntraLastSignInDaysAgo 1 | Out-Null
# p.ludwig: Domain Admin + GA OHNE MFA (R8)
Add-AdUser -First 'Peter' -Last 'Ludwig' -Sam 'p.ludwig' -Ou $OU.Admins -AdminCount 1 `
    -Groups @('Domain Admins') -AdminRoles @('Global Administrator') -MfaCapable $false `
    -LastLogonDaysAgo 3 -EntraLastSignInDaysAgo 3 | Out-Null
# old.admin: Domain Admin, DEAKTIVIERT & veraltet (R4 rot)
Add-AdUser -First 'Werner' -Last 'Alt' -Sam 'old.admin' -Ou $OU.Admins -AdminCount 1 `
    -Groups @('Domain Admins') -Enabled $false -LastLogonDaysAgo 260 `
    -Sync $true -EntraEnabled $false -EntraLastSignInDaysAgo 260 -Licenses @() | Out-Null
# l.fischer: lokaler Admin (Backup Operators) OHNE Cloud-Pendant (R14 local-only)
Add-AdUser -First 'Lukas' -Last 'Fischer' -Sam 'l.fischer' -Ou $OU.Admins -AdminCount 1 `
    -Groups @('Backup Operators') -Sync $false -LastLogonDaysAgo 4 | Out-Null

# --- Service-Konten in Service-Account-OU (pwdNeverExpires legitim, KEIN R3) ---
Add-AdUser -First 'Dienst' -Last 'Backup' -Sam 'svc-backup' -Ou $OU.Service -PwdNeverExpires $true `
    -Groups @('Domain Admins') -Sync $false -LastLogonDaysAgo 1 | Out-Null
Add-AdUser -First 'Dienst' -Last 'SQL' -Sam 'svc-sql' -Ou $OU.Service -PwdNeverExpires $true `
    -Sync $false -LastLogonDaysAgo 1 | Out-Null
Add-AdUser -First 'Dienst' -Last 'Scan' -Sam 'svc-scan' -Ou $OU.Service -PwdNeverExpires $true `
    -Sync $false -LastLogonDaysAgo 2 | Out-Null

# --- R15: UPN-Abweichung AD <-> Entra bei gematchten Konten -----------------
Add-AdUser -First 'Jens' -Last 'Klein' -Sam 'j.klein' -LastLogonDaysAgo 3 `
    -EntraLastSignInDaysAgo 3 -EntraUpnOverride "jens.klein@$MailDom" | Out-Null
Add-AdUser -First 'Nicole' -Last 'Weber' -Sam 'n.weber' -LastLogonDaysAgo 6 `
    -EntraLastSignInDaysAgo 6 -EntraUpnOverride "nicole.weber@$MailDom" | Out-Null

# --- R7: 6 Konten mit bezahlter Lizenz, Cloud-Anmeldung > 60 Tage ----------
# AD-Anmeldung bewusst frisch -> keine R1-Wechselwirkung
for ($i = 0; $i -lt 6; $i++) {
    $f = $FirstNames[$rng.Next($FirstNames.Count)]
    $l = $LastNames[$rng.Next($LastNames.Count)]
    Add-AdUser -First $f -Last $l -LastLogonDaysAgo ($rng.Next(1,20)) `
        -EntraLastSignInDaysAgo ($rng.Next(65,150)) -Licenses @('SPE_E3') | Out-Null
}

# ---------------------------------------------------------------------------
# Entra-Benutzer aus AD ableiten + reine Cloud-Konten/Gaeste
# ---------------------------------------------------------------------------
$entraUsers = [System.Collections.Generic.List[object]]::new()
$guidIdx = 0
function New-EntraGuid { $script:guidIdx++; return ('3f2a{0:d4}-7d31-4e55-9a01-3b6d2f1e{1:d4}' -f $script:guidIdx, $script:guidIdx) }

foreach ($u in $adUsers) {
    if (-not $u._sync) { continue }
    $signIn = if ($null -eq $u._entraSignIn) { $null } else { DaysAgo $Base1 $u._entraSignIn }
    $entraUsers.Add([ordered]@{
        key                   = (New-EntraGuid)
        id                    = $null   # unten gleich key gesetzt
        upn                   = $u._entraUpn
        displayName           = $u.displayName
        accountEnabled        = $u._entraEnabled
        lastSignIn            = $signIn
        userType              = 'Member'
        onPremisesSyncEnabled = $true
        onPremisesImmutableId = $u.sam       # Mock-Konvention: Immutable-Anker = sAMAccountName
        assignedLicenses      = $u._licenses
        mfaCapable            = $u._mfa
        adminRoles            = $u._adminRoles
    })
}
foreach ($e in $entraUsers) { $e.id = $e.key }

# --- Break-Glass / reines Cloud-Admin-Konto (R14 cloud-only, zaehlt zu GA) --
$entraUsers.Add([ordered]@{
    key = (New-EntraGuid); id = $null; upn = "notfall.admin@$MailDom"
    displayName = 'Notfall Administrator'; accountEnabled = $true
    lastSignIn = (DaysAgo $Base1 40); userType = 'Member'
    onPremisesSyncEnabled = $false; onPremisesImmutableId = $null
    assignedLicenses = @('SPE_E5'); mfaCapable = $true; adminRoles = @('Global Administrator')
})
# --- Zwei weitere reine Cloud-Fachkonten (kein Admin) ----------------------
$entraUsers.Add([ordered]@{
    key = (New-EntraGuid); id = $null; upn = "cloud.marketing@$MailDom"
    displayName = 'Cloud Marketing'; accountEnabled = $true; lastSignIn = (DaysAgo $Base1 5)
    userType = 'Member'; onPremisesSyncEnabled = $false; onPremisesImmutableId = $null
    assignedLicenses = @('SPB'); mfaCapable = $true; adminRoles = @()
})

# --- Gaeste: 4 veraltet (R10) + 1 aktiv ------------------------------------
$guestDefs = @(
    @{ n='Extern Audit';    u='extern.audit';    days=210 },
    @{ n='Partner Vertrieb';u='partner.sales';   days=200 },
    @{ n='Berater Netzwerk';u='berater.netz';    days=365 },
    @{ n='Alt Lieferant';   u='alt.lieferant';   days=190 },
    @{ n='Aktiv Partner';   u='aktiv.partner';   days=10  }
)
foreach ($g in $guestDefs) {
    $entraUsers.Add([ordered]@{
        key = (New-EntraGuid); id = $null; upn = "$($g.u)_extern#EXT#@$MailDom"
        displayName = $g.n; accountEnabled = $true; lastSignIn = (DaysAgo $Base1 $g.days)
        userType = 'Guest'; onPremisesSyncEnabled = $false; onPremisesImmutableId = $null
        assignedLicenses = @(); mfaCapable = $true; adminRoles = @()
    })
}
foreach ($e in $entraUsers) { if (-not $e.id) { $e.id = $e.key } }

# ---------------------------------------------------------------------------
# Computer
# ---------------------------------------------------------------------------
$adComputers = [System.Collections.Generic.List[object]]::new()
function Add-Computer {
    param([string]$Name,[string]$Os='Windows 11 Pro',[string]$OsVersion='10.0.22631',
          [bool]$Enabled=$true,[Nullable[double]]$LastLogonDaysAgo=3,[string]$Ou=$OU.Clients)
    $adComputers.Add([ordered]@{
        key=$Name; name=$Name; os=$Os; osVersion=$OsVersion; enabled=$Enabled
        lastLogon=$(if($null -eq $LastLogonDaysAgo){$null}else{DaysAgo $Base1 $LastLogonDaysAgo}); ou=$Ou
    })
}
$clientOsPool = @(
    @{ os='Windows 11 Pro'; v='10.0.22631' },
    @{ os='Windows 11 Pro'; v='10.0.22000' },
    @{ os='Windows 10 Pro'; v='10.0.19045' }
)
for ($i = 1; $i -le 170; $i++) {
    $o = $clientOsPool[$rng.Next($clientOsPool.Count)]
    Add-Computer -Name ('WS-{0:d3}' -f $i) -Os $o.os -OsVersion $o.v -LastLogonDaysAgo ($rng.Next(0,25))
}
# R2: 8 aktive Computer ohne Anmeldung > 90 Tage
for ($i = 1; $i -le 8; $i++) {
    Add-Computer -Name ('WS-STALE-{0:d2}' -f $i) -LastLogonDaysAgo ($rng.Next(95,300))
}
# R5: 3 nicht mehr unterstuetzte Betriebssysteme
Add-Computer -Name 'WS-ALT-01' -Os 'Windows 7 Pro' -OsVersion '6.1.7601' -LastLogonDaysAgo 12
Add-Computer -Name 'WS-ALT-02' -Os 'Windows 8.1 Pro' -OsVersion '6.3.9600' -LastLogonDaysAgo 20
Add-Computer -Name 'SRV-ALT-01' -Os 'Windows Server 2012 R2' -OsVersion '6.3.9600' -LastLogonDaysAgo 4 -Ou $OU.Server

# ---------------------------------------------------------------------------
# Domain Controller (R6: DC02 sehr lange nicht neu gestartet)
# ---------------------------------------------------------------------------
$domainControllers = @(
    [ordered]@{ key='DC01'; name='DC01'; os='Windows Server 2022'; osVersion='10.0.20348'
        roles=@('PDCEmulator','RIDMaster','InfrastructureMaster','SchemaMaster','DomainNamingMaster')
        ipv4='10.10.0.10'; site='Zentrale'; lastBootTime=(DaysAgo $Base1 21) },
    [ordered]@{ key='DC02'; name='DC02'; os='Windows Server 2019'; osVersion='10.0.17763'
        roles=@(); ipv4='10.10.0.11'; site='Werk-Sued'; lastBootTime=(DaysAgo $Base1 214) }
)

# ---------------------------------------------------------------------------
# Privilegierte Gruppen (Mitglieder = UPNs)
# ---------------------------------------------------------------------------
function AdUpn([string]$sam){ ($adUsers | Where-Object { $_.sam -eq $sam }).upn }
$privilegedGroups = @(
    [ordered]@{ key='Domain Admins'; name='Domain Admins'; members=@(
        (AdUpn 'a.wirth'),(AdUpn 's.kraus'),(AdUpn 'm.becker'),(AdUpn 'p.ludwig'),(AdUpn 'old.admin'),(AdUpn 'svc-backup')) },
    [ordered]@{ key='Enterprise Admins'; name='Enterprise Admins'; members=@((AdUpn 'a.wirth')) },
    [ordered]@{ key='Backup Operators'; name='Backup Operators'; members=@((AdUpn 'l.fischer')) },
    [ordered]@{ key='Administrators'; name='Administrators'; members=@((AdUpn 'a.wirth'),(AdUpn 's.kraus')) }
)

$passwordPolicy = [ordered]@{
    minPasswordLength=8; passwordHistoryCount=12; maxPasswordAgeDays=0
    lockoutThreshold=0; complexityEnabled=$true
}

$gpos = @(
    [ordered]@{ key='Default Domain Policy'; name='Default Domain Policy'
        linked=@('DC=muster-maschinenbau,DC=local'); modified=(DaysAgo $Base1 500) },
    [ordered]@{ key='Client Haertung'; name='Client Haertung'
        linked=@($OU.Clients); modified=(DaysAgo $Base1 120) },
    [ordered]@{ key='Server Baseline'; name='Server Baseline'
        linked=@($OU.Server); modified=(DaysAgo $Base1 60) }
)

# ---------------------------------------------------------------------------
# Entra: Lizenzen, CA-Policies, Enterprise Apps, Connect Sync
# ---------------------------------------------------------------------------
function Count-License([string]$sku){
    ($entraUsers | Where-Object { $_.assignedLicenses -contains $sku }).Count
}
$licenses = @(
    [ordered]@{ key='sku-e3'; skuId='06ebc4ee-1bb5-47dd-8120-11324bc54e06'; skuPartNumber='SPE_E3'
        friendlyName='Microsoft 365 E3'; purchased=160; assigned=(Count-License 'SPE_E3'); estMonthlyCostEur=$null },
    [ordered]@{ key='sku-e5'; skuId='c7df2760-2c81-4ef7-b578-5b5392b571df'; skuPartNumber='SPE_E5'
        friendlyName='Microsoft 365 E5'; purchased=5; assigned=(Count-License 'SPE_E5'); estMonthlyCostEur=$null },
    [ordered]@{ key='sku-spb'; skuId='cbdc14ab-d96c-4c30-b9f4-6ada7cdc1d46'; skuPartNumber='SPB'
        friendlyName='Microsoft 365 Business Premium'; purchased=20; assigned=(Count-License 'SPB'); estMonthlyCostEur=$null }
)

# R11: KEINE aktiv erzwingende Broad-MFA-Policy; zusaetzlich Report-Only > 90 Tage (info)
$caPolicies = @(
    [ordered]@{ key='ca-legacy-block'; id='ca-legacy-block'; name='Legacy-Authentifizierung blockieren'
        state='enabled'; enforcesBroadMfa=$false; modifiedDateTime=(DaysAgo $Base1 300)
        summary='Blockiert veraltete Authentifizierungsprotokolle' },
    [ordered]@{ key='ca-mfa-report'; id='ca-mfa-report'; name='MFA fuer alle (Testphase)'
        state='enabledForReportingButNotEnforced'; enforcesBroadMfa=$true; modifiedDateTime=(DaysAgo $Base1 140)
        summary='Wuerde MFA breit erzwingen – laeuft seit >90 Tagen nur im Report-Only-Modus' }
)

# R12: 2 Enterprise Apps mit hochprivilegierten Graph-Berechtigungen
$enterpriseApps = @(
    [ordered]@{ key='app-backup'; appId='a1b2c3d4-0001-4e55-9a01-aaaaaaaaaaaa'; name='Backup Connector'
        highPrivilegePermissions=@('Directory.ReadWrite.All'); lastUsed=(DaysAgo $Base1 10) },
    [ordered]@{ key='app-mailarchiv'; appId='a1b2c3d4-0002-4e55-9a01-bbbbbbbbbbbb'; name='Mail Archiv Service'
        highPrivilegePermissions=@('Mail.Read','Mail.ReadWrite'); lastUsed=(DaysAgo $Base1 30) },
    [ordered]@{ key='app-teams-bot'; appId='a1b2c3d4-0003-4e55-9a01-cccccccccccc'; name='Teams Helfer Bot'
        highPrivilegePermissions=@(); lastUsed=(DaysAgo $Base1 2) }
)

# R13: Entra-Connect-Sync veraltet (> 24 h) bei vorhandenen Sync-Konten
$connectSync = [ordered]@{
    lastSyncDateTime=(DaysAgo $Base1 1.3); syncEnabled=$true; syncServer='AADCONNECT01'
}

# ---------------------------------------------------------------------------
# Snapshot 1 zusammensetzen
# ---------------------------------------------------------------------------
function Strip-Internal($users) {
    $users | ForEach-Object {
        $o = [ordered]@{}
        foreach ($k in $_.Keys) { if ($k -notlike '_*') { $o[$k] = $_[$k] } }
        $o
    }
}

function New-Snapshot($base, $adUserList, $entraUserList, $sync) {
    [ordered]@{
        meta = [ordered]@{
            version='1.0'; collectedAt=(Iso $base); collector='Lagebild-Collector/1.0'
            tenantId=$TenantId; domain=$DomainDns; durationSeconds=$rng.Next(30,90)
            sources=[ordered]@{ ad=$true; graph=$true }
            warnings=@()
        }
        ad = [ordered]@{
            domainControllers=$domainControllers
            users=(Strip-Internal $adUserList)
            computers=$adComputers
            privilegedGroups=$privilegedGroups
            passwordPolicy=$passwordPolicy
            gpos=$gpos
        }
        entra = [ordered]@{
            users=$entraUserList
            licenses=$licenses
            conditionalAccessPolicies=$caPolicies
            enterpriseApps=$enterpriseApps
            connectSync=$sync
        }
        hybrid = $null
    }
}

$snap1 = New-Snapshot $Base1 $adUsers $entraUsers $connectSync

# ---------------------------------------------------------------------------
# Snapshot 2: ~15 realistische Aenderungen
# ---------------------------------------------------------------------------
# Auf tiefen Kopien der bereits bereinigten Snapshot-1-Daten arbeiten
$adUsers2  = $snap1.ad.users | ForEach-Object { Copy-Deep $_ }
$adUsersList2 = [System.Collections.Generic.List[object]]::new(); $adUsers2 | ForEach-Object { $adUsersList2.Add($_) }

# 1) Neuer Mitarbeiter (Neu in AD + Entra)
$usedSam.Clear(); $adUsers | ForEach-Object { $usedSam[$_.sam] = $true }
$newHireSam = 'k.sommer.neu'
$newHire = [ordered]@{
    key="$newHireSam@$MailDom"; sam=$newHireSam; upn="$newHireSam@$MailDom"
    displayName='Kai Sommer'; enabled=$true; lastLogon=(DaysAgo $Base2 1)
    pwdLastSet=(DaysAgo $Base2 2); pwdNeverExpires=$false; adminCount=0; groups=@(); ou=$OU.Staff
}
$adUsersList2.Add($newHire)

# 2) Offboarding: gesunden Fueller entfernen (Entfernt in AD + Entra)
$removed = $adUsersList2[0]
$adUsersList2.RemoveAt(0)

# 3) SICHERHEIT: neues Mitglied in Domain Admins
$daGroup2 = $privilegedGroups | ForEach-Object { Copy-Deep $_ }
foreach ($g in $daGroup2) { $g.members = @($g.members) }
$promoted = ($adUsersList2 | Where-Object { $_.sam -eq 'n.weber' }).upn
($daGroup2 | Where-Object { $_.name -eq 'Domain Admins' }).members += $promoted

# 6/11) SICHERHEIT: neue aktiv erzwingende Broad-MFA-Policy (loest R11-rot auf)
$caPolicies2 = $caPolicies | ForEach-Object { Copy-Deep $_ }
$caPolicies2 = @($caPolicies2) + ,([ordered]@{
    key='ca-mfa-all'; id='ca-mfa-all'; name='MFA fuer alle Nutzer (aktiv)'
    state='enabled'; enforcesBroadMfa=$true; modifiedDateTime=(DaysAgo $Base2 0.5)
    summary='Erzwingt MFA fuer alle Cloud-Apps und Nutzer' })

# 5) SICHERHEIT: neue Enterprise App mit hoher Berechtigung
$apps2 = $enterpriseApps | ForEach-Object { Copy-Deep $_ }
$apps2 = @($apps2) + ,([ordered]@{
    key='app-neu-crm'; appId='a1b2c3d4-0009-4e55-9a01-999999999999'; name='CRM Sync (neu)'
    highPrivilegePermissions=@('Directory.ReadWrite.All','User.ReadWrite.All'); lastUsed=(DaysAgo $Base2 1) })

# 13) Entra-Connect-Sync wieder gesund (loest R13-rot auf)
$connectSync2 = [ordered]@{ lastSyncDateTime=(DaysAgo $Base2 0.02); syncEnabled=$true; syncServer='AADCONNECT01' }

# 4) SICHERHEIT: neue Admin-Rolle fuer bisher normalen Entra-Nutzer
# 7) reaktiviertes Konto: old.admin wieder aktiviert
# + Entra-Aenderungen (UPN-Korrektur, Lizenz eingesammelt)
$entraUsers2 = $entraUsers | ForEach-Object { Copy-Deep $_ }
foreach ($e in $entraUsers2) { $e.assignedLicenses=@($e.assignedLicenses); $e.adminRoles=@($e.adminRoles) }
$entraList2 = [System.Collections.Generic.List[object]]::new(); $entraUsers2 | ForEach-Object { $entraList2.Add($_) }

# Entra-Twin des entfernten Users loeschen
$rmImmut = $removed.sam
$toRemove = $entraList2 | Where-Object { $_.onPremisesImmutableId -eq $rmImmut }
foreach ($r in $toRemove) { [void]$entraList2.Remove($r) }
# Entra-Twin fuer Neuzugang
$entraList2.Add([ordered]@{
    key=(New-EntraGuid); id=$null; upn="$newHireSam@$MailDom"; displayName='Kai Sommer'
    accountEnabled=$true; lastSignIn=(DaysAgo $Base2 1); userType='Member'
    onPremisesSyncEnabled=$true; onPremisesImmutableId=$newHireSam; assignedLicenses=@('SPE_E3')
    mfaCapable=$true; adminRoles=@() })
foreach ($e in $entraList2) { if (-not $e.id) { $e.id = $e.key } }

# 4) neue Admin-Rolle: erster gesunder synchronisierter Member wird User Administrator
$adminTarget = $entraList2 | Where-Object { $_.onPremisesSyncEnabled -and $_.adminRoles.Count -eq 0 -and $_.userType -eq 'Member' } | Select-Object -First 1
$adminTarget.adminRoles = @('User Administrator')

# 7) old.admin (AD) reaktiviert
($adUsersList2 | Where-Object { $_.sam -eq 'old.admin' }).enabled = $true
($entraList2 | Where-Object { $_.onPremisesImmutableId -eq 'old.admin' }).accountEnabled = $true

# 8) R1-Bereinigung: 3 veraltete Konten sind wieder aktiv angemeldet (Regel entschaerft)
$staleActive = $adUsersList2 | Where-Object { $_.lastLogon -and ([datetime]::Parse($_.lastLogon) -lt $Base1.AddDays(-90)) -and $_.enabled -and $_.groups.Count -eq 0 } | Select-Object -First 3
foreach ($s in $staleActive) { $s.lastLogon = (DaysAgo $Base2 2) }

# 9) UPN-Korrektur fuer einen Mismatch (R15 sinkt)
($entraList2 | Where-Object { $_.onPremisesImmutableId -eq 'j.klein' }).upn = "j.klein@$MailDom"

# 10) Lizenz eines inaktiven R7-Kontos eingesammelt (R7 sinkt)
$wasteEntra = $entraList2 | Where-Object { $_.assignedLicenses -contains 'SPE_E3' -and $_.lastSignIn -and ([datetime]::Parse($_.lastSignIn) -lt $Base1.AddDays(-60)) -and $_.userType -eq 'Member' } | Select-Object -First 1
if ($wasteEntra) { $wasteEntra.assignedLicenses = @() }

# 11) Passwortrichtlinie verschaerft (Geaendert)
$passwordPolicy2 = Copy-Deep $passwordPolicy; $passwordPolicy2.minPasswordLength = 12

# 12) neuer veralteter Gast (R10 steigt)
$entraList2.Add([ordered]@{
    key=(New-EntraGuid); id=$null; upn="neu.gast_extern#EXT#@$MailDom"; displayName='Neu Gast'
    accountEnabled=$true; lastSignIn=(DaysAgo $Base2 220); userType='Guest'
    onPremisesSyncEnabled=$false; onPremisesImmutableId=$null; assignedLicenses=@(); mfaCapable=$true; adminRoles=@() })
foreach ($e in $entraList2) { if (-not $e.id) { $e.id = $e.key } }

# 14) unsupported OS: ein Windows-7-Client auf Windows 11 gehoben (R5 sinkt)
$computers2 = $adComputers | ForEach-Object { Copy-Deep $_ }
$upg = $computers2 | Where-Object { $_.name -eq 'WS-ALT-01' } | Select-Object -First 1
$upg.os='Windows 11 Pro'; $upg.osVersion='10.0.22631'; $upg.lastLogon=(DaysAgo $Base2 1)

# 15) ein veralteter Computer stillgelegt (Entfernt)
$decom = $computers2 | Where-Object { $_.name -eq 'WS-STALE-01' } | Select-Object -First 1
[void]($computers2 = $computers2 | Where-Object { $_.name -ne 'WS-STALE-01' })

# Lizenz-Zaehler fuer Snapshot 2 aktualisieren
$licenses2 = $licenses | ForEach-Object { Copy-Deep $_ }
foreach ($lic in $licenses2) {
    $lic.assigned = ($entraList2 | Where-Object { $_.assignedLicenses -contains $lic.skuPartNumber }).Count
}

$snap2 = [ordered]@{
    meta = [ordered]@{
        version='1.0'; collectedAt=(Iso $Base2); collector='Lagebild-Collector/1.0'
        tenantId=$TenantId; domain=$DomainDns; durationSeconds=$rng.Next(30,90)
        sources=[ordered]@{ ad=$true; graph=$true }; warnings=@()
    }
    ad = [ordered]@{
        domainControllers=$domainControllers
        users=$adUsersList2
        computers=$computers2
        privilegedGroups=$daGroup2
        passwordPolicy=$passwordPolicy2
        gpos=$gpos
    }
    entra = [ordered]@{
        users=$entraList2
        licenses=$licenses2
        conditionalAccessPolicies=$caPolicies2
        enterpriseApps=$apps2
        connectSync=$connectSync2
    }
    hybrid = $null
}

# ---------------------------------------------------------------------------
# Schreiben
# ---------------------------------------------------------------------------
$path1 = Join-Path $OutDir 'snapshot-beispiel-1.json'
$path2 = Join-Path $OutDir 'snapshot-beispiel-2.json'
$snap1 | ConvertTo-Json -Depth 12 | Set-Content -Path $path1 -Encoding UTF8
$snap2 | ConvertTo-Json -Depth 12 | Set-Content -Path $path2 -Encoding UTF8

Write-Host "Snapshot 1: $($adUsers.Count) AD-User, $($adComputers.Count) Computer, $($entraUsers.Count) Entra-User -> $path1"
Write-Host "Snapshot 2: $($adUsersList2.Count) AD-User, $($computers2.Count) Computer, $($entraList2.Count) Entra-User -> $path2"
