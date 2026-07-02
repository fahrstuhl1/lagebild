<#
    Pester-Smoketests fuer Lagebild (Pester 5.x).
    Ausfuehren:  pwsh -NoProfile -Command "Invoke-Pester -Path ./tests/smoke.ps1"
    Laeuft vollstaendig gegen die Sample-Snapshots – ohne AD-/Graph-Zugang.
#>

BeforeAll {
    $script:Root    = Split-Path $PSScriptRoot -Parent
    $script:Engine  = Join-Path $Root 'engine'
    $script:Samples = Join-Path $Root 'samples'
    $script:Report  = Join-Path $Root 'report'
    $script:Analyze = Join-Path $Engine 'Invoke-Analysis.ps1'
    $script:Snap1   = Join-Path $Samples 'snapshot-beispiel-1.json'
    $script:Snap2   = Join-Path $Samples 'snapshot-beispiel-2.json'

    $script:A1 = & $Analyze -SnapshotPath $Snap1
    $script:A2 = & $Analyze -SnapshotPath $Snap2 -PreviousPath $Snap1

    function Get-ByTextKey($analysis, [string]$key) {
        $analysis.findings | Where-Object { $_.textKey -eq $key } | Select-Object -First 1
    }
}

Describe 'Analyzer: Findings ueber Sample 1' {
    # Erwartete Werte je Textbaustein-Key: Schweregrad + Objektanzahl
    $cases = @(
        @{ key = '1';  sev = 'rot';  count = 12 }
        @{ key = '2';  sev = 'gelb'; count = 8 }
        @{ key = '3';  sev = 'rot';  count = 3 }
        @{ key = '4a'; sev = 'gelb'; count = 6 }
        @{ key = '4b'; sev = 'rot';  count = 1 }
        @{ key = '5';  sev = 'rot';  count = 3 }
        @{ key = '6';  sev = 'info'; count = 1 }
        @{ key = '7';  sev = 'rot';  count = 6 }
        @{ key = '8';  sev = 'rot';  count = 2 }
        @{ key = '9';  sev = 'gelb'; count = 5 }
        @{ key = '10'; sev = 'gelb'; count = 4 }
        @{ key = '11a'; sev = 'rot';  count = 1 }
        @{ key = '11b'; sev = 'info'; count = 1 }
        @{ key = '12'; sev = 'gelb'; count = 2 }
        @{ key = '13'; sev = 'rot';  count = 1 }
        @{ key = '14'; sev = 'gelb'; count = 3 }
        @{ key = '15'; sev = 'info'; count = 2 }
    )

    It 'liefert Finding <key> mit Schweregrad <sev> und Anzahl <count>' -ForEach $cases {
        $f = Get-ByTextKey $A1 $key
        $f | Should -Not -BeNullOrEmpty -Because "Regel-Text $key muss ein Finding erzeugen"
        $f.severity | Should -Be $sev
        $f.count    | Should -Be $count
    }

    It 'erzeugt genau 17 Findings mit Ampelverteilung 8/6/3' {
        $A1.findings.Count       | Should -Be 17
        $A1.kennzahlen.rot       | Should -Be 8
        $A1.kennzahlen.gelb      | Should -Be 6
        $A1.kennzahlen.info      | Should -Be 3
    }

    It 'weist die Lizenzverschwendung in Euro pro Jahr aus (Regel 7)' {
        $f7 = Get-ByTextKey $A1 '7'
        $f7.eurJahr | Should -BeGreaterThan 500
        $f7.eurJahr | Should -Be 2476.8
        $f7.summary | Should -Match '2\.476,80'
    }

    It 'jedes Finding hat gefuellte Textbausteine ohne offene Platzhalter' {
        foreach ($f in $A1.findings) {
            $f.summary      | Should -Not -BeNullOrEmpty
            $f.beschreibung | Should -Not -Match '\{[a-zA-Z]+\}'
            $f.empfehlung   | Should -Not -Match '\{[a-zA-Z]+\}'
        }
    }
}

Describe 'Analyzer: Hybrid-Sicht ueber Sample 1' {
    It 'berechnet Matching- und Nur-Cloud/Nur-Lokal-Kennzahlen' {
        $A1.hybrid.matchedUsers            | Should -Be 147
        $A1.hybrid.adOnlyUsers.Count       | Should -Be 4
        $A1.hybrid.cloudOnlyUsers.Count    | Should -Be 2
        $A1.hybrid.cloudOnlyAdmins.Count   | Should -Be 1
        $A1.hybrid.localOnlyAdmins.Count   | Should -Be 2
        $A1.hybrid.attributeMismatches.Count | Should -Be 2
    }
}

Describe 'Analyzer: Delta Sample 1 -> Sample 2' {
    It 'markiert das Delta als real (nicht Beispiel)' {
        $A2.delta.present   | Should -BeTrue
        $A2.delta.isExample | Should -BeFalse
    }
    It 'erkennt Neu/Entfernt bei AD-Benutzern und -Computern' {
        $A2.delta.adUsers.neu.Count       | Should -Be 1
        $A2.delta.adUsers.entfernt.Count  | Should -Be 1
        $A2.delta.adComputers.entfernt.Count | Should -Be 1
    }
    It 'erkennt neue Enterprise App und neue CA-Policy' {
        $A2.delta.enterpriseApps.neu.Count | Should -Be 1
        $A2.delta.caPolicies.neu.Count     | Should -Be 1
    }
    It 'erkennt die verschaerfte Passwortrichtlinie' {
        $A2.delta.passwordPolicy.Count | Should -Be 1
        ($A2.delta.passwordPolicy | Where-Object { $_.feld -eq 'minPasswordLength' }).nachher | Should -Be '12'
    }
    It 'listet die erwarteten Sicherheits-Highlights' {
        $typen = $A2.delta.securityHighlights.typ | Sort-Object -Unique
        $typen | Should -Contain 'Neues Mitglied in privilegierter Gruppe'
        $typen | Should -Contain 'Neue Enterprise App'
        $typen | Should -Contain 'Neue Conditional-Access-Policy'
        $typen | Should -Contain 'Neue Admin-Rolle'
        $typen | Should -Contain 'Konto reaktiviert'
    }
    It 'zeigt die Wirkung der Massnahmen (weniger rote Findings als Lauf 1)' {
        $A2.kennzahlen.rot | Should -BeLessThan $A1.kennzahlen.rot
    }
}

Describe 'Konsistenz: rules.json und texts.de.json' {
    BeforeAll {
        $script:Rules = Get-Content (Join-Path $Engine 'rules.json') -Raw | ConvertFrom-Json
        $script:Texts = Get-Content (Join-Path $Engine 'texts.de.json') -Raw | ConvertFrom-Json
    }
    It 'enthaelt genau 15 Regeln' {
        $Rules.regeln.Count | Should -Be 15
    }
    It 'jeder Text-Key jeder Regel existiert in texts.de.json mit vollstaendigen Feldern' {
        foreach ($r in $Rules.regeln) {
            foreach ($k in $r.textKeys) {
                $t = $Texts.$k
                $t | Should -Not -BeNullOrEmpty -Because "Regel $($r.id) referenziert Text-Key '$k'"
                $t.titel       | Should -Not -BeNullOrEmpty
                $t.beschreibung| Should -Not -BeNullOrEmpty
                $t.empfehlung  | Should -Not -BeNullOrEmpty
                $t.summary     | Should -Not -BeNullOrEmpty
            }
        }
    }
    It 'jede Preistabellen-SKU hat Name und Betrag' {
        $pricing = Get-Content (Join-Path $Engine 'pricing.json') -Raw | ConvertFrom-Json
        foreach ($p in $pricing.preiseProNutzerProMonat.PSObject.Properties) {
            $p.Value.name | Should -Not -BeNullOrEmpty
            $p.Value.eur  | Should -BeOfType [double]
        }
    }
}

Describe 'Report: Rendering aus Sample-Daten' {
    BeforeAll {
        $script:NewReport = Join-Path $Report 'New-Report.ps1'
        $script:OutHtml   = Join-Path ([System.IO.Path]::GetTempPath()) ('lagebild-test-{0}.html' -f ([guid]::NewGuid().ToString('N')))
        if (Test-Path $NewReport) {
            & $NewReport -SnapshotPath $Snap2 -PreviousPath $Snap1 -OutFile $OutHtml -FirmenName 'Muster Maschinenbau GmbH' | Out-Null
            $script:Html = Get-Content $OutHtml -Raw
        }
    }
    AfterAll { if ($OutHtml -and (Test-Path $OutHtml)) { Remove-Item $OutHtml -Force } }

    It 'erzeugt eine HTML-Datei' {
        Test-Path $NewReport | Should -BeTrue -Because 'report/New-Report.ps1 muss existieren'
        Test-Path $OutHtml   | Should -BeTrue
    }
    It 'enthaelt die erwarteten Marker-Strings' {
        $Html | Should -Match 'Management-Zusammenfassung'
        $Html | Should -Match 'Hybrid'
        $Html | Should -Match 'Ver.nderungen seit letztem Lauf'
        $Html | Should -Match 'Notfall-Steckbrief'
        $Html | Should -Match 'Muster Maschinenbau GmbH'
    }
    It 'hat keine ungefuellten Template-Platzhalter mehr' {
        $Html | Should -Not -Match '\{\{'
    }
    It 'ist selbstenthaltend (keine externen Ressourcen)' {
        $Html | Should -Not -Match 'https?://(?!www\.w3\.org)'
        $Html | Should -Not -Match '<script\s+src='
        $Html | Should -Not -Match '<link\s+[^>]*href='
    }
}
