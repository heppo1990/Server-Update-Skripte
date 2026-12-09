# Offene Praxistests

Ein erfolgreicher Praxistest an einem beliebigen System reicht je Funktion. Bestätigte Punkte werden gelöscht; bei teilweise bestätigten Sammelpunkten nur den offenen Rest behalten. Keine Kundendaten oder konkreten Servernamen eintragen. Die Tests begleiten die normalen Läufe und sind keine Voraussetzung für weitere Fehlerkorrekturen.

## In normalen Läufen beobachten


- [ ] **PowerShell-Vorabupdate:** Noch erfolgreichen MSIX-/MSI-Wechsel mit versionsgeprüfter Fortsetzung bestätigen. Übernahme durch PS5.1, Ende der alten Shell und Fortsetzung nach fehlgeschlagenem Update ohne doppelten Lauf sind bestätigt.


Diese Punkte brauchen keinen gesonderten Test, sobald der passende Fall in einem Lauf vorkommt. Ein Lauf ohne diesen Fall bestätigt den Punkt nicht.

- [ ] **Modulbereitstellung:** Eine tatsächlich neuere Modul-/NuGet-Version bereitstellen, ohne Passwortbestätigung oder dauerhafte Änderung des PSGallery-Vertrauens.
- [ ] **Portable SYSTEM-CLI:** Vorhandene AppX-CLI ohne geschützte portable Kopie wird beim Installieren über JEA ergänzt; einmalige Wiederholung vor dem Installerstart und vollständige Ergebnisrückgabe bestätigen.
- [ ] **Zentraler Reparaturablauf:** Im vollständigen Lauf Fehler- und 30-Tage-Wartung, Reset bei leeren Ergebnissen und frische Abschlussverbindung bestätigen. 24-Stunden-Schutz, Fehlerweitergabe der Quellenaktualisierung und gemeinsames 180-Sekunden-Budget der JEA-Resetsequenz sind lokal geprüft.
- [ ] **AppX-Reparatur:** Registrierung und Provisionierung im echten Benutzerprofil bestätigen; ohne erforderlichen angemeldeten Benutzer als ausstehend melden.

## Gezielt händisch prüfen

Diese Fälle benötigen eine bewusst hergestellte Ausgangslage oder einen Vorher-/Nachher-Vergleich. Fehlerfälle nur auf einem geeigneten Testsystem auslösen.

- [ ] **JEA-Grenzen:** Paketinstallation/-deinstallation, Modulimport und freie Schreibbefehle müssen abgewiesen werden. Cacheempfang gegen freie Zielpfade und Skriptausführung absichern.
- [ ] **WinRM-Baseline:** Vorhandene Listener, Zertifikatszuordnungen, Firewallregeln und Remote-UAC unverändert lassen. Nur neue HTTPS-Regeln auf Verwaltungsserver-Adressen beschränken; mehrere Adressen berücksichtigen.
- [ ] **Frische Zertifikatseinrichtung:** Nicht-AD-Bootstrap, Servernamenprüfung und neuen Zertifikatszugang am Ziel bestätigen. Der lokale CER-Export wurde ohne privaten Schlüssel bestätigt.
- [ ] **SSH-Diagnosen:** Fehlerausgabe im regulären Lauf bestätigen. Zuordnung, Logtext und HTML-Ausgabe wurden lokal geprüft.
- [ ] **WinGet bei TLS-Ausfall:** Nach erfolgreichem Abruf der offiziellen Release-Metadaten die Offline-Reparatur im JEA-Lauf mit echten Archiven bis zum CLI-Start bestätigen. Lokale Simulation bis zum Entpacken ist bestanden.

## Arbeitsregeln

Baseline nur ergänzen. Fachmodule importieren einander nicht; Common bindet sie ein. Updater bleibt eigenständig. Skriptversion und erforderliche Verteilungsversion getrennt pflegen; Neuverteilung nur bei technisch nötiger Zieländerung. Checklistenänderungen ausschließlich zusammen mit Skriptänderungen committen und pushen.
