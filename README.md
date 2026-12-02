# Fokus-Wächter

Prüft alle 10 Minuten von außen, ob `fokus-astrid.astridbruggemann.com` und
`fokus-robin.astridbruggemann.com` erreichbar sind (`/api/health`, geprüftes Zertifikat),
und meldet per Telegram:

- 🔴 nach zwei Fehlschlägen in Folge (ein einzelner Aussetzer meldet nichts)
- 🟢 wenn die Instanz wieder erreichbar ist
- 🟠 wenn das Zertifikat nur noch 14, 7, 3 oder 1 Tage gültig ist (je Schwelle eine Meldung)

Ist auch ein Fremdziel (api.github.com) nicht erreichbar, liegt es am GitHub-Runner: Der Lauf
zählt dann nicht und es gibt keine Meldung.

## Warum das Repo öffentlich sein darf

- Es enthält keine Zugangsdaten zum Server, nur die zwei öffentlichen Hostnamen.
- Telegram-Token und Chat-ID liegen als verschlüsselte GitHub-Secrets und werden nie ins Log geschrieben.
- Der Workflow hat nur die Auslöser Zeitplan und manueller Start. Fremde Pull Requests lösen ihn nicht aus.

## Testmeldungen auslösen

Actions, "Fokus-Wächter", "Run workflow", bei `test` die Art wählen (ausfall, wieder-da,
zertifikat, alle). Die Meldungen tragen "TEST:" und ändern den Zustand nicht.

## Quelle der Wahrheit

Das private Repo `astrid-fokus`, Ordner `waechter/` (dort liegen auch die Tests in
`tests/waechter.test.js`). Dieses Repo ist eine 1:1-Kopie dieses Ordners.
