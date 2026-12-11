# MariaDB: `Illegal mix of collations` im DBViewer

Diese Anleitung gilt für einen `IN`-Vergleich auf `role` in
`view_readtable_ds_access_all`, bei dem MariaDB `utf8mb4_uca1400_ai_ci` und
`utf8mb4_general_ci` meldet.

## 1. Verbindungskollation prüfen

Im DBViewer ausführen:

```sql
SELECT @@session.collation_connection AS verbindung,
       COLLATION('administration') AS literal;
```

Mit dieser Einstellung in der `.htconfig` sollten beide Werte
`utf8mb4_general_ci` sein:

```ini
[database]
set_names = "SET NAMES 'utf8mb4' COLLATE 'utf8mb4_general_ci'"
```

Weichen die Werte ab, zuerst die vom DBViewer verwendete Konfiguration prüfen.
`SET NAMES` gilt nur für die aktuelle Verbindung. Es ändert weder die
Kollation vorhandener Spalten noch die gespeicherte View-Definition.

## 2. Kollation der installierten View prüfen

Im DBViewer als separate Abfrage ausführen:

```sql
SHOW CREATE VIEW view_session_groups;
```

Im Ergebnis das Feld `collation_connection` prüfen. Steht dort
`utf8mb4_uca1400_ai_ci`, während Schritt 1 `utf8mb4_general_ci` liefert, wurde
die View unter einer anderen Verbindungskollation angelegt.

Die Spalte `role` der [Lese-View](../../ds/src/sql/install/ds/ds_access.view_readtable.sql)
stammt aus `view_session_groups.group`. Die
[Gruppen-View](../src/sql/install/session_views.sql) enthält das Literal
`'_default_'` in einem `UNION`-Zweig. Dessen Kollation kann beim Vergleich mit
den Literalen der aktuellen Abfrage den Konflikt auslösen.

## 3. View neu erstellen und Ergebnis prüfen

In der betroffenen Mandantendatenbank in einer SQL-Sitzung mit den nötigen
Berechtigungen zuerst `SET NAMES 'utf8mb4' COLLATE 'utf8mb4_general_ci';`
ausführen. In **derselben Sitzung** die installierte Definition von
`view_session_groups` mit `CREATE OR REPLACE VIEW` neu erstellen. Dabei
`DEFINER`, `SQL SECURITY` und die bestehende Abfragelogik beibehalten.
`CREATE VIEW IF NOT EXISTS` ersetzt eine vorhandene View nicht.

Danach im DBViewer erneut `SHOW CREATE VIEW view_session_groups` ausführen:
`collation_connection` sollte jetzt `utf8mb4_general_ci` sein. Abschließend
die ursprünglich fehlgeschlagene Abfrage **unverändert** erneut ausführen.

## Separate Aufgabe: gesamte Session-Datenbank umstellen

Das Skript [convert-session-db-utf8mb4.sh](./convert-session-db-utf8mb4.sh)
ist für die **Session-Datenbank** (`[database] db_name` in der `.htconfig`),
nicht für die Mandantendatenbank aus Schritt 3. Es benötigt `python3`, die
MariaDB-Programme `mariadb` und `mariadb-dump` sowie Rechte für Backup,
`ALTER` und das erneute Anlegen der gespeicherten Objekte samt `DEFINER`.
Die Verbindung geht per TCP an `127.0.0.1`.

```sh
# Vorschau, ohne Schreibzugriff auf die Datenbank
sh bsc/docs/convert-session-db-utf8mb4.sh SESSION_DB --user DB_USER

# Umstellung mit Backup; Backup-Datei darf noch nicht existieren
sh bsc/docs/convert-session-db-utf8mb4.sh SESSION_DB --user DB_USER \
  --apply --backup ./session-db-vor-umstellung.sql
```

Für Zugangsdaten eine nur für den Benutzer lesbare MariaDB-Optionsdatei
mit `[client]` verwenden, bei Bedarf mit `--defaults-extra-file /pfad/zur/datei`.
Einen abweichenden Port mit `--port` angeben.

Vor der Umstellung Schreibzugriffe (auch geplante Events) stoppen und
ein Wartungsfenster einplanen. `ALTER TABLE` kann Tabellen sperren und
bei kollidierenden eindeutigen Schlüsseln fehlschlagen. DDL ist nicht
transaktional: Nach einem Fehler können Teile bereits umgestellt sein.
Das Backup enthält sensible Session-Daten und darf nicht ins Repository.
Für die Wiederherstellung den Dump in eine leere Zielumgebung importieren.
Explizite Kollationsangaben in SQL-Ausdrücken werden nicht umgeschrieben;
abweichende Routinenparameter meldet die abschließende Prüfung.
Datenbankübergreifende Fremdschlüssel werden vor Änderungen abgelehnt.
