<#
.SYNOPSIS
    Read-only-Kollektor für Entra ID / Microsoft 365 über Microsoft Graph.
.DESCRIPTION
    Verbindet sich unbeaufsichtigt per App-Registrierung (Application Permissions,
    ausschließlich *.Read.All) und liest rein lesend. Verändert nichts.
    Benötigt das Microsoft.Graph PowerShell SDK.

    Benötigte Application Permissions (Admin-Consent, alle read-only):
      User.Read.All, Directory.Read.All, AuditLog.Read.All, Reports.Read.All,
      Policy.Read.All, Application.Read.All, RoleManagement.Read.Directory,
      Organization.Read.All
    (Details und App-Registrierung siehe README.)

    Jede Einzelabfrage ist gekapselt: schlägt sie fehl, wird das Feld $null/leer
    und eine Warnung erzeugt – der Lauf bricht nicht ab.
.PARAMETER TenantId
    Entra-Tenant-ID (GUID) oder onmicrosoft-Domäne.
.PARAMETER ClientId
    Application (Client) ID der App-Registrierung.
.PARAMETER CertificateThumbprint
    Thumbprint des Zertifikats für die App-Authentifizierung (empfohlen).
.PARAMETER ClientSecret
    Alternativ: Client-Secret (weniger empfohlen als Zertifikat).
.PARAMETER AlreadyConnected
    Wenn gesetzt, wird eine bestehende Get-MgContext-Sitzung genutzt (kein Connect).
#>
[CmdletBinding(DefaultParameterSetName = 'Cert')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Cert')]
    [Parameter(Mandatory, ParameterSetName = 'Secret')]
    [string]$TenantId,
    [Parameter(Mandatory, ParameterSetName = 'Cert')]
    [Parameter(Mandatory, ParameterSetName = 'Secret')]
    [string]$ClientId,
    [Parameter(Mandatory, ParameterSetName = 'Cert')]
    [string]$CertificateThumbprint,
    [Parameter(Mandatory, ParameterSetName = 'Secret')]
    [string]$ClientSecret,
    [Parameter(ParameterSetName = 'Connected')]
    [switch]$AlreadyConnected
)

$ErrorActionPreference = 'Stop'

$warnings = [System.Collections.Generic.List[object]]::new()
function Add-Warn([string]$scope, [string]$message) {
    $warnings.Add([ordered]@{ source = 'graph'; scope = $scope; message = $message })
    Write-Warning "[Graph/$scope] $message"
}
function Invoke-Safe([string]$scope, [scriptblock]$block, $fallback = $null) {
    try { return & $block } catch { Add-Warn $scope $_.Exception.Message; return $fallback }
}
function Iso($dt) { if ($null -eq $dt) { return $null }; ([datetimeoffset]$dt).ToString('yyyy-MM-ddTHH:mm:sszzz') }

# Hochprivilegierte Graph-Berechtigungen, die wir als kritisch melden (Regel 12)
$HighPrivPerms = @(
    'Directory.ReadWrite.All', 'Application.ReadWrite.All', 'AppRoleAssignment.ReadWrite.All',
    'RoleManagement.ReadWrite.Directory', 'User.ReadWrite.All', 'Group.ReadWrite.All',
    'GroupMember.ReadWrite.All', 'Mail.Read', 'Mail.ReadWrite', 'Mail.Send',
    'Files.ReadWrite.All', 'Sites.ReadWrite.All', 'Exchange.ManageAsApp', 'PrivilegedAccess.ReadWrite.AzureAD'
)

if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    Add-Warn 'module' 'Microsoft.Graph SDK nicht verfügbar – Entra-Sektion bleibt leer.'
    return [ordered]@{ section = 'entra'; data = $null; warnings = $warnings.ToArray() }
}

# Verbinden (read-only, app-only) ------------------------------------------
if (-not $AlreadyConnected) {
    try {
        if ($PSCmdlet.ParameterSetName -eq 'Cert') {
            Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome -ErrorAction Stop
        }
        else {
            $sec = ConvertTo-SecureString $ClientSecret -AsPlainText -Force
            $cred = [System.Management.Automation.PSCredential]::new($ClientId, $sec)
            Connect-MgGraph -TenantId $TenantId -ClientSecretCredential $cred -NoWelcome -ErrorAction Stop
        }
    }
    catch {
        Add-Warn 'connect' "Anmeldung an Microsoft Graph fehlgeschlagen: $($_.Exception.Message)"
        return [ordered]@{ section = 'entra'; data = $null; warnings = $warnings.ToArray() }
    }
}
$ctx = Get-MgContext
$tenantId = if ($ctx) { $ctx.TenantId } else { $TenantId }

# Admin-Rollen: userId -> [Rollennamen] ------------------------------------
$roleMap = @{}
Invoke-Safe 'directoryRoles' {
    Get-MgDirectoryRole -All | ForEach-Object {
        $role = $_
        Get-MgDirectoryRoleMember -DirectoryRoleId $role.Id -All | ForEach-Object {
            $roleMap[$_.Id] = @($roleMap[$_.Id]) + $role.DisplayName
        }
    }
} | Out-Null

# MFA-Fähigkeit: userId -> bool --------------------------------------------
$mfaMap = @{}
Invoke-Safe 'mfaRegistration' {
    Get-MgReportAuthenticationMethodUserRegistrationDetail -All | ForEach-Object {
        $mfaMap[$_.Id] = [bool]$_.IsMfaCapable
    }
} | Out-Null

# Benutzer ------------------------------------------------------------------
$users = Invoke-Safe 'users' {
    $props = 'id', 'userPrincipalName', 'displayName', 'accountEnabled', 'signInActivity',
    'userType', 'onPremisesSyncEnabled', 'onPremisesImmutableId', 'assignedLicenses'
    Get-MgUser -All -Property $props | ForEach-Object {
        $u = $_
        $lastSignIn = if ($u.SignInActivity) { $u.SignInActivity.LastSignInDateTime } else { $null }
        $skus = @()   # SKU-PartNumbers werden nach dem Lizenz-Abruf aufgelöst
        [ordered]@{
            key = $u.Id; id = $u.Id; upn = $u.UserPrincipalName; displayName = $u.DisplayName
            accountEnabled = [bool]$u.AccountEnabled; lastSignIn = (Iso $lastSignIn)
            userType = $u.UserType; onPremisesSyncEnabled = [bool]$u.OnPremisesSyncEnabled
            onPremisesImmutableId = $u.OnPremisesImmutableId
            _skuIds = @($u.AssignedLicenses.SkuId)
            mfaCapable = $(if ($mfaMap.ContainsKey($u.Id)) { $mfaMap[$u.Id] } else { $null })
            adminRoles = @($roleMap[$u.Id])
        }
    }
} @()

# Lizenzen (SubscribedSku) --------------------------------------------------
$skuById = @{}
$licenses = Invoke-Safe 'licenses' {
    Get-MgSubscribedSku -All | ForEach-Object {
        $skuById[$_.SkuId] = $_.SkuPartNumber
        [ordered]@{
            key = $_.SkuId; skuId = $_.SkuId; skuPartNumber = $_.SkuPartNumber
            friendlyName = $_.SkuPartNumber; purchased = [int]$_.PrepaidUnits.Enabled
            assigned = [int]$_.ConsumedUnits; estMonthlyCostEur = $null
        }
    }
} @()

# Benutzer: SkuIds in PartNumbers auflösen und internes Feld entfernen
foreach ($u in $users) {
    $u.assignedLicenses = @($u._skuIds | ForEach-Object { if ($skuById.ContainsKey($_)) { $skuById[$_] } else { $_ } })
    $u.Remove('_skuIds')
}

# Conditional-Access-Policies ----------------------------------------------
$caPolicies = Invoke-Safe 'conditionalAccessPolicies' {
    Get-MgIdentityConditionalAccessPolicy -All | ForEach-Object {
        $p = $_
        $grants = @(); if ($p.GrantControls) { $grants = @($p.GrantControls.BuiltInControls) }
        $inclUsers = @(); $inclApps = @()
        if ($p.Conditions -and $p.Conditions.Users) { $inclUsers = @($p.Conditions.Users.IncludeUsers) }
        if ($p.Conditions -and $p.Conditions.Applications) { $inclApps = @($p.Conditions.Applications.IncludeApplications) }
        $broad = ($grants -contains 'mfa') -and ($inclUsers -contains 'All') -and ($inclApps -contains 'All')
        [ordered]@{
            key = $p.Id; id = $p.Id; name = $p.DisplayName; state = $p.State
            enforcesBroadMfa = [bool]$broad
            summary = ('Grant: {0}; Nutzer: {1}; Apps: {2}' -f ($grants -join '/'), ($inclUsers -join '/'), ($inclApps -join '/'))
            modifiedDateTime = (Iso $p.ModifiedDateTime)
        }
    }
} @()

# Enterprise Apps mit hochprivilegierten Berechtigungen --------------------
$enterpriseApps = Invoke-Safe 'enterpriseApps' {
    # Ressourcen-SP (z. B. Microsoft Graph) liefern die Namen der App-Rollen (Permissions)
    $resourceRoleNames = @{}   # "$resourceId|$appRoleId" -> permissionValue
    Get-MgServicePrincipal -All -Property 'id,appId,displayName,appRoles,servicePrincipalType' | ForEach-Object {
        foreach ($ar in @($_.AppRoles)) { $resourceRoleNames["$($_.Id)|$($ar.Id)"] = $ar.Value }
    }
    Get-MgServicePrincipal -All -Property 'id,appId,displayName' | ForEach-Object {
        $sp = $_
        $perms = Invoke-Safe "appRoles:$($sp.DisplayName)" {
            Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $sp.Id -All | ForEach-Object {
                $resourceRoleNames["$($_.ResourceId)|$($_.AppRoleId)"]
            }
        } @()
        $high = @($perms | Where-Object { $_ -and ($HighPrivPerms -contains $_) } | Select-Object -Unique)
        if ($high.Count -gt 0) {
            [ordered]@{ key = $sp.AppId; appId = $sp.AppId; name = $sp.DisplayName
                highPrivilegePermissions = $high; lastUsed = $null }
        }
    }
} @()

# Entra-Connect-Synchronisation --------------------------------------------
$connectSync = Invoke-Safe 'connectSync' {
    $org = Get-MgOrganization -ErrorAction Stop | Select-Object -First 1
    [ordered]@{
        lastSyncDateTime = (Iso $org.OnPremisesLastSyncDateTime)
        syncEnabled = [bool]$org.OnPremisesSyncEnabled
        syncServer = $null   # Server-Name ist über Graph nicht abrufbar
    }
}

$data = [ordered]@{
    users = @($users)
    licenses = @($licenses)
    conditionalAccessPolicies = @($caPolicies)
    enterpriseApps = @($enterpriseApps)
    connectSync = $connectSync
    _tenantId = $tenantId
}

return [ordered]@{ section = 'entra'; data = $data; warnings = $warnings.ToArray() }
