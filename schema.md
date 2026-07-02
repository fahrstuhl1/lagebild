# Snapshot-Schema (Vertrag zwischen Kollektor und Report)

Version **1.0**. Der Snapshot ist eine einzelne JSON-Datei und **die** Datenhaltung
des Produkts „Lagebild". Kollektor und Report sind über dieses Schema entkoppelt:
Der Report muss allein aus einem Snapshot (auch aus den Mock-Samples) erzeugbar sein,
ohne AD- oder Graph-Zugang.

Leitprinzipien:

- **Flach und diffbar.** Jedes Objekt trägt einen stabilen Schlüssel (`key`), damit
  das Delta zwischen zwei Läufen objektgenau wird (Neu / Entfernt / Geändert).
- **Read-only.** Der Kollektor schreibt nur, was er lesend ermittelt hat.
- **Fehlertolerant.** Nicht ermittelbare Felder sind `null`; jede Lücke erzeugt einen
  Eintrag in `meta.warnings`. Der Report weist Lücken transparent aus.
- **`hybrid` wird nicht vom Kollektor gefüllt**, sondern vom Analyzer berechnet und in
  den analysierten Datensatz geschrieben. Ein reiner Kollektor-Snapshot darf `hybrid`
  weglassen oder `null` setzen.

## Stabile Schlüssel (`key`)

| Objekttyp            | `key` bildet sich aus            |
| -------------------- | -------------------------------- |
| AD-User              | `upn` (fallback `sam`)           |
| AD-Computer          | `name`                           |
| AD-DomainController  | `name`                           |
| AD-privilegierte Gr. | `name`                           |
| AD-GPO               | `name`                           |
| Entra-User           | `id` (Objekt-ID, stabil)         |
| Entra-Lizenz         | `skuId`                          |
| Entra-CA-Policy      | `id` (fallback `name`)           |
| Entra-Enterprise-App | `appId` (fallback `name`)        |

Der Analyzer verlässt sich ausschließlich auf `key`. Fehlt er, wird er defensiv aus
den obigen Feldern abgeleitet.

## Struktur

```jsonc
{
  "meta": {
    "version": "1.0",
    "collectedAt": "2026-06-30T02:00:00+02:00", // ISO 8601 mit Offset
    "collector": "Lagebild-Collector/1.0",
    "tenantId": "8f4b...-...-...",              // Entra Tenant-ID oder null
    "domain": "muster-maschinenbau.local",       // AD-Domäne (FQDN) oder null
    "durationSeconds": 42,
    "sources": { "ad": true, "graph": true },     // welche Quellen liefen erfolgreich
    "warnings": [                                  // transparente Lücken/Teilfehler
      { "source": "graph", "scope": "conditionalAccessPolicies", "message": "..." }
    ]
  },

  "ad": {
    "domainControllers": [
      { "key": "DC01", "name": "DC01", "os": "Windows Server 2022", "osVersion": "10.0.20348",
        "roles": ["PDCEmulator","RIDMaster","InfrastructureMaster","SchemaMaster","DomainNamingMaster"],
        "ipv4": "10.10.0.10", "site": "Zentrale",
        "lastBootTime": "2026-05-01T03:11:00+02:00" }
    ],
    "users": [
      { "key": "m.becker@muster-maschinenbau.de", "sam": "m.becker",
        "upn": "m.becker@muster-maschinenbau.de", "displayName": "Martina Becker",
        "enabled": true,
        "lastLogon": "2026-06-28T18:02:00+02:00",   // oder null (nie / unbekannt)
        "pwdLastSet": "2025-11-03T09:00:00+01:00",
        "pwdNeverExpires": false,
        "adminCount": 0,                              // AD adminCount-Attribut
        "groups": ["Domain Admins"],                  // NUR privilegierte Gruppen
        "ou": "OU=Mitarbeiter,DC=muster-maschinenbau,DC=local" }
    ],
    "computers": [
      { "key": "WS-INNEN-014", "name": "WS-INNEN-014", "os": "Windows 11 Pro",
        "osVersion": "10.0.22631", "enabled": true,
        "lastLogon": "2026-06-29T07:44:00+02:00",     // oder null
        "ou": "OU=Clients,DC=muster-maschinenbau,DC=local" }
    ],
    "privilegedGroups": [
      { "key": "Domain Admins", "name": "Domain Admins",
        "members": ["m.becker@muster-maschinenbau.de", "svc-backup@muster-maschinenbau.de"] }
    ],
    "passwordPolicy": {
      "minPasswordLength": 8, "passwordHistoryCount": 12,
      "maxPasswordAgeDays": 0, "lockoutThreshold": 0, "complexityEnabled": true
    },
    "gpos": [
      { "key": "Default Domain Policy", "name": "Default Domain Policy",
        "linked": ["DC=muster-maschinenbau,DC=local"],
        "modified": "2024-02-11T14:00:00+01:00" }
    ]
  },

  "entra": {
    "users": [
      { "key": "3f2a...-...", "id": "3f2a...-...",
        "upn": "m.becker@muster-maschinenbau.de", "displayName": "Martina Becker",
        "accountEnabled": true,
        "lastSignIn": "2026-06-28T18:05:00+02:00",    // oder null
        "userType": "Member",                          // Member | Guest
        "onPremisesSyncEnabled": true,
        "onPremisesImmutableId": "aBcD...==",          // ImmutableId oder null
        "assignedLicenses": ["SPE_E3"],                // skuPartNumbers
        "mfaCapable": true,
        "adminRoles": ["Global Administrator"] }
    ],
    "licenses": [
      { "key": "06ebc4ee-...", "skuId": "06ebc4ee-...",
        "skuPartNumber": "SPE_E3", "friendlyName": "Microsoft 365 E3",
        "purchased": 160, "assigned": 154, "estMonthlyCostEur": 34.40 }
    ],
    "conditionalAccessPolicies": [
      { "key": "ca-01", "id": "ca-01", "name": "MFA für alle Nutzer",
        "state": "enabled",                            // enabled | disabled | enabledForReportingButNotEnforced
        "summary": "Erzwingt MFA für alle Cloud-Apps",
        "modifiedDateTime": "2025-09-01T10:00:00+02:00" }
    ],
    "enterpriseApps": [
      { "key": "a1b2...-app", "appId": "a1b2...-app", "name": "Backup Connector",
        "highPrivilegePermissions": ["Directory.ReadWrite.All"],
        "lastUsed": "2026-06-20T02:00:00+02:00" }
    ],
    "connectSync": {
      "lastSyncDateTime": "2026-06-30T01:30:00+02:00",  // oder null
      "syncEnabled": true,
      "syncServer": "AADCONNECT01"
    }
  },

  "hybrid": {           // vom Analyzer berechnet – im reinen Kollektor-Snapshot null
    "matchedUsers": 138,
    "adOnlyUsers": ["svc-legacy@muster-maschinenbau.de"],
    "cloudOnlyUsers": ["extern.audit@muster-maschinenbau.de"],
    "attributeMismatches": [
      { "key": "j.klein", "adUpn": "j.klein@muster-maschinenbau.de",
        "entraUpn": "jens.klein@muster-maschinenbau.de", "field": "upn" }
    ]
  }
}
```

## Matching-Regel AD ↔ Entra (Hybrid)

Der Analyzer matcht Konten in dieser Reihenfolge:

1. **ImmutableId**: AD-`objectGUID`(Base64) ⇔ Entra-`onPremisesImmutableId`.
   In den Mock-Daten wird der AD-`key` als Immutable-Anker verwendet.
2. **UPN** (case-insensitiv) als Fallback.

Konten, die nur in einer Welt existieren, landen in `adOnlyUsers` bzw. `cloudOnlyUsers`.
Gematchte Konten mit abweichendem UPN erzeugen `attributeMismatches` (Regel 15).

## Zeit- und Nullwert-Konventionen

- Alle Zeitstempel sind ISO 8601 **mit** Zeitzonen-Offset.
- „Nie angemeldet" / „unbekannt" wird als `null` kodiert, nicht als leeres Datum.
- Der Analyzer rechnet Alter gegen `meta.collectedAt` (nicht gegen die reale Uhrzeit),
  damit Mock-Daten reproduzierbare Ergebnisse liefern.
