# Lagebild

**IT-Bestands- und Veränderungsreport für hybride Windows-/Microsoft-365-Umgebungen**

Lagebild inventarisiert die IT eines KMU (lokales Active Directory + Microsoft 365 /
Entra ID) **automatisch, streng lesend und vollständig lokal**, erzeugt daraus einen
managementtauglichen deutschen Report und macht **Veränderungen zwischen zwei Läufen**
sichtbar (Delta).

Der Report richtet sich an drei Leserschichten zugleich:

- **IT-Leitung** – Findings mit betroffenen Objekten und Empfehlungen,
- **Geschäftsführung** – eine Seite Ampeln und Euro-Beträge,
- **Auditor / Cyberversicherer** – belegbare Ist-Zustände mit Zeitstempel.

> **Produktversprechen Datenschutz:** Alles läuft lokal beim Kunden. Keine Telemetrie,
> keine externen Aufrufe außer Microsoft Graph. Der Snapshot (eine JSON-Datei) *ist* die
> Datenhaltung – keine Datenbank, kein Backend, kein Cloud-Dienst.

---

## Prinzipien

- **Reine PowerShell-Lösung** (PowerShell 7 empfohlen; wo einfach möglich 5.1-kompatibel).
- **Strikt read-only.** Ausschließlich `Get-*`-Cmdlets, Graph nur mit `*.Read.All`.
- **Kollektor und Report sind entkoppelt.** Das JSON-Schema (`schema.md`) ist der Vertrag.
  Der Report ist allein aus einem Snapshot erzeugbar – **ohne AD-/Graph-Zugang**.
- **Report = eine einzige selbstenthaltende HTML-Datei.** Kein CDN, keine externen
  Fonts/Skripte. Offline im Browser lauffähig und sauber als PDF druckbar.

## Aufbau

```
/collector   Invoke-AdCollector.ps1      liest lokales AD (read-only)
             Invoke-GraphCollector.ps1   liest Entra ID / M365 via Graph (read-only)
             Invoke-Collection.ps1       Orchestrator -> snapshot-<datum>.json
/engine      rules.json                  15 Findings-Regeln (deklarativ)
             texts.de.json               deutsche Textbausteine je Regel
             pricing.json                anpassbare SKU-Preistabelle (Regel 7)
             Invoke-Analysis.ps1         wendet Regeln an, berechnet Hybrid + Delta
/report      template.html               HTML-Template (Platzhalter, Inline-CSS/JS)
             New-Report.ps1              rendert Analyse + Snapshot in eine HTML-Datei
/samples     New-MockData.ps1            erzeugt die beiden Beispiel-Snapshots
             snapshot-beispiel-1.json    Mock-Lauf 1 (fiktive Firma)
             snapshot-beispiel-2.json    Mock-Lauf 2 (~15 Änderungen)
/tests       smoke.ps1                   Pester-Smoketests
schema.md    JSON-Schema (Vertrag)
```

---

## Schnellstart im Mock-Modus (ohne AD/Graph)

Der komplette Analyse- und Report-Pfad läuft allein aus den mitgelieferten
Sample-Snapshots – ideal zum Ausprobieren und Entwickeln:

```powershell
# 1) (optional) Beispieldaten neu erzeugen
pwsh ./samples/New-MockData.ps1

# 2) Analysieren – Lauf 2 gegen Lauf 1 (mit Delta)
pwsh ./engine/Invoke-Analysis.ps1 `
     -SnapshotPath ./samples/snapshot-beispiel-2.json `
     -PreviousPath ./samples/snapshot-beispiel-1.json `
     -OutFile ./analyse.json

# 3) Report erzeugen (ruft den Analyzer bei Bedarf selbst auf)
pwsh ./report/New-Report.ps1 `
     -SnapshotPath ./samples/snapshot-beispiel-2.json `
     -PreviousPath ./samples/snapshot-beispiel-1.json `
     -OutFile ./lagebild-report.html `
     -FirmenName "Muster Maschinenbau GmbH"
```

Die entstandene `lagebild-report.html` im Browser öffnen und über **Drucken → Als PDF
speichern** exportieren.

---

## Produktiver Durchlauf (echte Umgebung) – drei Befehle

```powershell
# 1) ERFASSEN – schreibt ./snapshots/snapshot-<datum>.json
pwsh ./collector/Invoke-Collection.ps1 `
     -TenantId  <tenant-guid> `
     -ClientId  <app-client-id> `
     -CertificateThumbprint <cert-thumbprint>

# 2) ANALYSIEREN – neuester Snapshot gegen den vorherigen
pwsh ./engine/Invoke-Analysis.ps1 `
     -SnapshotPath ./snapshots/<neu>.json `
     -PreviousPath ./snapshots/<vorher>.json `
     -OutFile ./analyse.json

# 3) BERICHTEN
pwsh ./report/New-Report.ps1 `
     -SnapshotPath ./snapshots/<neu>.json `
     -PreviousPath ./snapshots/<vorher>.json `
     -OutFile ./lagebild-report.html `
     -FirmenName "<Firmenname>"
```

Beim **ersten Lauf** ohne Vor-Snapshot einfach `-PreviousPath` weglassen – der Report
zeigt die Delta-Sektion dann mit einem Hinweis und einer als „Beispiel" gekennzeichneten
Musterdarstellung.

---

## Voraussetzungen

| Komponente | Zweck | Installation |
| --- | --- | --- |
| **PowerShell 7+** | Ausführung | <https://aka.ms/powershell> |
| **RSAT: ActiveDirectory** | AD-Kollektor | `Add-WindowsCapability -Online -Name Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0` |
| **RSAT: GroupPolicy** (optional) | GPO-Erfassung | Windows-Feature „Gruppenrichtlinienverwaltung" |
| **Microsoft.Graph SDK** | Graph-Kollektor | `Install-Module Microsoft.Graph -Scope CurrentUser` |
| **Pester 5+** (nur Tests) | Smoketests | `Install-Module Pester -Scope CurrentUser` |

Der AD-Kollektor sollte mit einem Konto laufen, das die Verzeichnisobjekte **lesen**
darf (ein normales Domänen-Benutzerkonto genügt in der Regel). `LastBootTime` der DCs
wird über WMI/CIM ermittelt und benötigt ggf. lokale Leserechte auf den DCs; schlägt das
fehl, bleibt das Feld leer (Warnung im Snapshot).

---

## App-Registrierung für Microsoft Graph (App-Only, read-only)

Der Graph-Kollektor läuft **unbeaufsichtigt** mit Application Permissions. Einrichtung:

1. **Entra Admin Center** → **Identität → Anwendungen → App-Registrierungen** → **Neue Registrierung**.
   Name z. B. `Lagebild-Collector`, Kontotyp „Nur dieses Verzeichnis". Registrieren.
2. **Zertifikat hinterlegen** (empfohlen statt Secret):
   ```powershell
   $cert = New-SelfSignedCertificate -Subject "CN=Lagebild-Collector" `
           -CertStoreLocation Cert:\CurrentUser\My -KeyExportPolicy Exportable -KeySpec Signature
   Export-Certificate -Cert $cert -FilePath .\lagebild.cer   # diese .cer hochladen
   $cert.Thumbprint                                            # Thumbprint notieren
   ```
   In der App unter **Zertifikate & Geheimnisse → Zertifikate** die `.cer` hochladen.
   (Alternativ ein Client-Secret erstellen und `-ClientSecret` verwenden – weniger empfohlen.)
3. **API-Berechtigungen → Berechtigung hinzufügen → Microsoft Graph → Anwendungsberechtigungen**.
   Genau diese **read-only**-Berechtigungen hinzufügen:

   | Berechtigung | Wofür |
   | --- | --- |
   | `User.Read.All` | Benutzer, Anmeldeaktivität, Lizenzen |
   | `Directory.Read.All` | Verzeichnisobjekte, Sync-Status |
   | `AuditLog.Read.All` | letzte Anmeldung (`signInActivity`) |
   | `Reports.Read.All` | MFA-Registrierungsstatus |
   | `Policy.Read.All` | Conditional-Access-Richtlinien |
   | `Application.Read.All` | Enterprise Apps / Berechtigungen |
   | `RoleManagement.Read.Directory` | Admin-Rollen-Zuordnungen |
   | `Organization.Read.All` | Entra-Connect-Sync-Status |

4. **Adminkonsens erteilen** (Schaltfläche „Administratorzustimmung erteilen für …").
5. **Werte notieren:** Verzeichnis-(Tenant-)ID, Anwendungs-(Client-)ID, Zertifikat-Thumbprint.
   Diese werden an `Invoke-Collection.ps1` übergeben.

> Alle Berechtigungen sind Leseberechtigungen. Es wird zu keinem Zeitpunkt etwas verändert.

---

## Preistabelle anpassen (Regel 7)

`engine/pricing.json` enthält Richt-Monatspreise gängiger SKUs (E3, E5, Business
Basic/Standard/Premium …). Passe die `eur`-Werte an deinen tatsächlichen Vertrag an –
Regel 7 (ungenutzte Bezahllizenzen) rechnet damit den ausgewiesenen Euro-Betrag.
Unbekannte SKUs werden nicht in die Kostenrechnung einbezogen.

## Regelwerk (V1: 15 Regeln)

Die 15 Regeln liegen deklarativ in `engine/rules.json` (mit Schwellwerten), die Texte in
`engine/texts.de.json`. Abgedeckt sind lokale AD-Hygiene (verwaiste Konten/Computer,
Kennwort-Ablauf, privilegierte Gruppen, veraltete Betriebssysteme), Entra/M365
(ungenutzte Lizenzen mit Euro-Ausweis, Admins ohne MFA, Global-Admin-Anzahl, veraltete
Gäste, MFA-Durchsetzung, Enterprise Apps) sowie – als Herzstück – die Hybrid-Sicht
(Sync-Status, Admin-Konten ohne Gegenstück, UPN-Abweichungen).

## Tests

```powershell
Install-Module Pester -Scope CurrentUser -Force   # einmalig
Invoke-Pester -Path ./tests/smoke.ps1
```

Die Smoketests prüfen: erwartete Finding-Zahlen je Regel (Sample 1), die Delta-Liste
(Sample 1 → 2), das Report-Rendering (Marker vorhanden, keine offenen Platzhalter,
selbstenthaltend) sowie die Konsistenz von `rules.json`/`texts.de.json`.

## Was V1 bewusst NICHT enthält

Kein Webserver/UI, keine Datenbank, kein Scheduling, kein Multi-Tenant, kein
Hyper-V/VMware/SNMP, keine Benachrichtigungen, keine PDF-Engine (Druck über Browser),
keine generische Regel-Engine, keine Lokalisierung außer Deutsch.
