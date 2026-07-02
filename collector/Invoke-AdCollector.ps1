<#
.SYNOPSIS
    Read-only-Kollektor für das lokale Active Directory.
.DESCRIPTION
    Liest ausschließlich lesend (Get-*). Verändert nichts. Benötigt das
    RSAT-Modul "ActiveDirectory" (und optional "GroupPolicy").
    Jede Einzelabfrage ist gekapselt: schlägt sie fehl (fehlende Rechte,
    Zeitüberschreitung), wird das Feld auf $null gesetzt und eine Warnung
    in die zurückgegebene Warnliste geschrieben – der Lauf bricht nicht ab.

    Gibt ein Objekt mit { section = 'ad'; data = <ad-Teilbaum>; warnings = @() }
    zurück (siehe schema.md).
.PARAMETER StaleReferenceDate
    Bezugsdatum – wird vom Analyzer ohnehin gegen meta.collectedAt gerechnet;
    hier nur zur optionalen Vorfilterung. Standard: jetzt.
.NOTES
    Read-only-Cmdlets: Get-ADDomain, Get-ADForest, Get-ADDomainController,
    Get-ADUser, Get-ADComputer, Get-ADGroup, Get-ADGroupMember,
    Get-ADDefaultDomainPasswordPolicy, Get-GPO.
#>
[CmdletBinding()]
param(
    [datetime]$StaleReferenceDate = (Get-Date)
)

$ErrorActionPreference = 'Stop'

$warnings = [System.Collections.Generic.List[object]]::new()
function Add-Warn([string]$scope, [string]$message) {
    $warnings.Add([ordered]@{ source = 'ad'; scope = $scope; message = $message })
    Write-Warning "[AD/$scope] $message"
}
function Invoke-Safe([string]$scope, [scriptblock]$block, $fallback = $null) {
    try { return & $block }
    catch { Add-Warn $scope $_.Exception.Message; return $fallback }
}
function Iso($dt) { if ($null -eq $dt) { return $null }; ([datetimeoffset]$dt).ToString('yyyy-MM-ddTHH:mm:sszzz') }

# Modulpflicht --------------------------------------------------------------
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Add-Warn 'module' 'Modul "ActiveDirectory" (RSAT) nicht verfügbar – AD-Sektion bleibt leer.'
    return [ordered]@{ section = 'ad'; data = $null; warnings = $warnings.ToArray() }
}
Import-Module ActiveDirectory -ErrorAction SilentlyContinue

# Domäne / Forest -----------------------------------------------------------
$domain = Invoke-Safe 'domain' { Get-ADDomain }
$forest = Invoke-Safe 'forest' { Get-ADForest }
$domainDns = if ($domain) { $domain.DNSRoot } else { $null }

# FSMO-Rollen den DCs zuordnen
$fsmo = @{}
if ($domain) {
    foreach ($p in 'PDCEmulator', 'RIDMaster', 'InfrastructureMaster') {
        $h = $domain.$p; if ($h) { $fsmo[$h] = @($fsmo[$h]) + $p }
    }
}
if ($forest) {
    foreach ($p in 'SchemaMaster', 'DomainNamingMaster') {
        $h = $forest.$p; if ($h) { $fsmo[$h] = @($fsmo[$h]) + $p }
    }
}

# Domain Controller ---------------------------------------------------------
$dcs = Invoke-Safe 'domainControllers' {
    Get-ADDomainController -Filter * | ForEach-Object {
        $dc = $_
        $boot = Invoke-Safe "boot:$($dc.HostName)" {
            (Get-CimInstance -ClassName Win32_OperatingSystem -ComputerName $dc.HostName -ErrorAction Stop).LastBootUpTime
        }
        $roles = @()
        foreach ($key in $fsmo.Keys) { if ($key -like "$($dc.HostName)*" -or $key -eq $dc.Name) { $roles += $fsmo[$key] } }
        [ordered]@{
            key = $dc.Name; name = $dc.Name; os = $dc.OperatingSystem
            osVersion = $dc.OperatingSystemVersion; roles = @($roles | Select-Object -Unique)
            ipv4 = $dc.IPv4Address; site = $dc.Site; lastBootTime = (Iso $boot)
        }
    }
} @()

# Privilegierte Gruppen -----------------------------------------------------
$privGroupNames = @('Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators',
    'Account Operators', 'Backup Operators', 'Server Operators', 'Print Operators')
$privilegedGroups = @()
$userPrivMap = @{}   # sAMAccountName(lower) -> Liste privilegierter Gruppen
foreach ($gn in $privGroupNames) {
    $members = Invoke-Safe "group:$gn" {
        $g = Get-ADGroup -Filter "Name -eq '$gn'" -ErrorAction Stop
        if (-not $g) { return $null }
        Get-ADGroupMember -Identity $g -Recursive -ErrorAction Stop |
            Where-Object { $_.objectClass -eq 'user' } |
            ForEach-Object {
                $u = Get-ADUser -Identity $_.SID -Properties UserPrincipalName -ErrorAction SilentlyContinue
                if ($u) {
                    $upn = if ($u.UserPrincipalName) { $u.UserPrincipalName } else { $u.SamAccountName }
                    $userPrivMap[$u.SamAccountName.ToLower()] = @($userPrivMap[$u.SamAccountName.ToLower()]) + $gn
                    $upn
                }
            }
    }
    if ($null -ne $members) {
        $privilegedGroups += [ordered]@{ key = $gn; name = $gn; members = @($members) }
    }
}

# Benutzer ------------------------------------------------------------------
$users = Invoke-Safe 'users' {
    $props = 'UserPrincipalName', 'DisplayName', 'Enabled', 'LastLogonDate', 'PasswordLastSet',
    'PasswordNeverExpires', 'adminCount', 'DistinguishedName'
    Get-ADUser -Filter * -Properties $props | ForEach-Object {
        $u = $_
        $sam = $u.SamAccountName
        $ou = ($u.DistinguishedName -replace '^CN=[^,]+,', '')
        [ordered]@{
            key = $(if ($u.UserPrincipalName) { $u.UserPrincipalName } else { $sam })
            sam = $sam; upn = $u.UserPrincipalName; displayName = $u.DisplayName
            enabled = [bool]$u.Enabled; lastLogon = (Iso $u.LastLogonDate)
            pwdLastSet = (Iso $u.PasswordLastSet); pwdNeverExpires = [bool]$u.PasswordNeverExpires
            adminCount = [int]($u.adminCount); groups = @($userPrivMap[$sam.ToLower()]); ou = $ou
        }
    }
} @()

# Computer ------------------------------------------------------------------
$computers = Invoke-Safe 'computers' {
    $props = 'OperatingSystem', 'OperatingSystemVersion', 'Enabled', 'LastLogonDate', 'DistinguishedName'
    Get-ADComputer -Filter * -Properties $props | ForEach-Object {
        $c = $_
        [ordered]@{
            key = $c.Name; name = $c.Name; os = $c.OperatingSystem; osVersion = $c.OperatingSystemVersion
            enabled = [bool]$c.Enabled; lastLogon = (Iso $c.LastLogonDate)
            ou = ($c.DistinguishedName -replace '^CN=[^,]+,', '')
        }
    }
} @()

# Passwortrichtlinie --------------------------------------------------------
$pwPolicy = Invoke-Safe 'passwordPolicy' {
    $p = Get-ADDefaultDomainPasswordPolicy
    [ordered]@{
        minPasswordLength = [int]$p.MinPasswordLength
        passwordHistoryCount = [int]$p.PasswordHistoryCount
        maxPasswordAgeDays = [int]$p.MaxPasswordAge.TotalDays
        lockoutThreshold = [int]$p.LockoutThreshold
        complexityEnabled = [bool]$p.ComplexityEnabled
    }
}

# GPOs (Verknüpfungen vereinfacht – volle Link-Auswertung würde GPO-Reports erfordern)
$gpos = Invoke-Safe 'gpos' {
    if (-not (Get-Module -ListAvailable -Name GroupPolicy)) { Add-Warn 'gpos' 'Modul "GroupPolicy" fehlt.'; return @() }
    Import-Module GroupPolicy -ErrorAction SilentlyContinue
    Get-GPO -All | ForEach-Object {
        [ordered]@{ key = $_.DisplayName; name = $_.DisplayName; linked = @(); modified = (Iso $_.ModificationTime) }
    }
} @()

$data = [ordered]@{
    domainControllers = @($dcs)
    users = @($users)
    computers = @($computers)
    privilegedGroups = @($privilegedGroups)
    passwordPolicy = $pwPolicy
    gpos = @($gpos)
    _domain = $domainDns
}

return [ordered]@{ section = 'ad'; data = $data; warnings = $warnings.ToArray() }
