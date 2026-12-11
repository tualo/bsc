#!/bin/sh
set -eu

exec python3 - "$@" <<'PY'
import argparse
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

CHARSET = "utf8mb4"
COLLATION = "utf8mb4_general_ci"

parser = argparse.ArgumentParser(prog="convert-session-db-utf8mb4.sh",
                                 description="Convert a Tualo MariaDB session database.")
parser.add_argument("database", help="session database name from [database] db_name")
parser.add_argument("--user", required=True, help="MariaDB user")
parser.add_argument("--port", type=int, default=3306)
parser.add_argument("--defaults-extra-file", type=Path, help="MariaDB option file for credentials")
parser.add_argument("--apply", action="store_true", help="apply the conversion (default: preview)")
parser.add_argument("--backup", type=Path, help="new path for the SQL backup (required with --apply)")
args = parser.parse_args()
if args.apply != (args.backup is not None):
    parser.error("--apply and --backup must be used together")
if not 1 <= args.port <= 65535:
    parser.error("--port must be between 1 and 65535")

os.umask(0o077)
options = []
if args.defaults_extra_file:
    options.append(f"--defaults-extra-file={args.defaults_extra_file.resolve(strict=True)}")
options.extend(["--protocol=tcp", "--host=127.0.0.1", f"--port={args.port}", f"--user={args.user}"])
client = ["mariadb", *options, f"--database={args.database}", f"--default-character-set={CHARSET}",
          "--skip-force", "--binary-mode", "--batch"]


def query(sql):
    result = subprocess.run([*client, "--xml", "--execute", sql], check=True, stdout=subprocess.PIPE)
    return [{field.attrib["name"]: field.text for field in row}
            for row in ET.fromstring(result.stdout).findall("row")]


def ident(name):
    return "`" + name.replace("`", "``") + "`"


def literal(value):
    return "X'" + value.encode("utf-8").hex() + "'"


OBJECTS = [
    ("VIEW", "VIEWS", "TABLE", "Create View", "TABLE_NAME"),
    ("PROCEDURE", "ROUTINES", "ROUTINE", "Create Procedure", "ROUTINE_NAME"),
    ("FUNCTION", "ROUTINES", "ROUTINE", "Create Function", "ROUTINE_NAME"),
    ("TRIGGER", "TRIGGERS", "TRIGGER", "SQL Original Statement", "EVENT_OBJECT_TABLE, ACTION_ORDER"),
    ("EVENT", "EVENTS", "EVENT", "Create Event", "EVENT_NAME"),
]


def stored_objects():
    for kind, source, prefix, definition_column, order in OBJECTS:
        schema_key = "EVENT_OBJECT_SCHEMA" if kind == "TRIGGER" else prefix + "_SCHEMA"
        condition = f" AND ROUTINE_TYPE = '{kind}'" if source == "ROUTINES" else ""
        names = query(f"SELECT {prefix}_NAME AS name FROM information_schema.{source} "
                      f"WHERE {schema_key} = DATABASE(){condition} ORDER BY {order}")
        for row in names:
            name = row["name"]
            ddl = query(f"SHOW CREATE {kind} {ident(name)}")[0]
            definition = ddl.get(definition_column)
            if not definition or not re.match(r"^CREATE\s", definition, re.IGNORECASE):
                raise ValueError(f"Cannot read CREATE statement for {kind} {name!r}")
            yield kind, name, ddl, definition


def affected_foreign_keys(tables):
    keys = {}
    for row in query("""
SELECT k.TABLE_NAME AS child, k.REFERENCED_TABLE_NAME AS parent, k.CONSTRAINT_NAME AS name,
       k.COLUMN_NAME AS child_column, k.REFERENCED_COLUMN_NAME AS parent_column,
       r.UPDATE_RULE AS update_rule, r.DELETE_RULE AS delete_rule
  FROM information_schema.KEY_COLUMN_USAGE k JOIN information_schema.REFERENTIAL_CONSTRAINTS r
    ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
   AND r.TABLE_NAME = k.TABLE_NAME
 WHERE k.TABLE_SCHEMA = DATABASE() AND k.REFERENCED_TABLE_SCHEMA = DATABASE()
 ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
"""):
        if row["child"] in tables or row["parent"] in tables:
            keys.setdefault((row["child"], row["name"]), []).append(row)
    return keys


def function_return(definition, row):
    # SHOW CREATE FUNCTION can make the old implicit return charset explicit.
    datatype = re.split(r"\s+(?:CHARSET|CHARACTER SET|COLLATE)\b", row["datatype"],
                        maxsplit=1, flags=re.IGNORECASE)[0]
    quoted = r"""'(?:''|\\.|[^'\\])*'|"(?:\"\"|\\.|[^"\\])*"|`(?:``|[^`])*`"""
    pattern = (quoted + r"|(?P<returns>\bRETURNS\s+" + re.escape(datatype)
               + r")(?:\s+(?:CHARSET|CHARACTER SET)\s+`?\w+`?)?(?:\s+COLLATE\s+`?\w+`?)?")
    for match in re.finditer(pattern, definition, re.IGNORECASE | re.DOTALL):
        if match.group("returns"):
            return (definition[:match.start()] + match.group("returns")
                    + f" CHARACTER SET {CHARSET} COLLATE {COLLATION}" + definition[match.end():])
    raise ValueError(f"Cannot identify return type for FUNCTION {row['name']!r}")


def mismatches():
    return query(f"""
SELECT 'DATABASE' AS kind, SCHEMA_NAME AS name, DEFAULT_COLLATION_NAME AS collation_name
  FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = DATABASE() AND DEFAULT_COLLATION_NAME <> '{COLLATION}'
UNION ALL
SELECT 'TABLE', TABLE_NAME, TABLE_COLLATION FROM information_schema.TABLES
  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE' AND TABLE_COLLATION <> '{COLLATION}'
UNION ALL
SELECT 'COLUMN', CONCAT(c.TABLE_NAME, '.', c.COLUMN_NAME), c.COLLATION_NAME
  FROM information_schema.COLUMNS c JOIN information_schema.TABLES t USING (TABLE_SCHEMA, TABLE_NAME)
  WHERE c.TABLE_SCHEMA = DATABASE() AND t.TABLE_TYPE = 'BASE TABLE' AND c.COLLATION_NAME <> '{COLLATION}'
UNION ALL
SELECT 'ROUTINE PARAMETER', CONCAT(SPECIFIC_NAME, '.', COALESCE(PARAMETER_NAME, '(return)')), COLLATION_NAME
  FROM information_schema.PARAMETERS WHERE SPECIFIC_SCHEMA = DATABASE() AND COLLATION_NAME <> '{COLLATION}'
""")


def main():
    tables = [row["name"] for row in query(f"""
SELECT t.TABLE_NAME AS name
  FROM information_schema.TABLES t
  WHERE t.TABLE_SCHEMA = DATABASE() AND t.TABLE_TYPE = 'BASE TABLE'
    AND (t.TABLE_COLLATION <> '{COLLATION}' OR EXISTS (
      SELECT 1 FROM information_schema.COLUMNS c
      WHERE c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
        AND c.COLLATION_NAME <> '{COLLATION}'))
  ORDER BY t.TABLE_NAME
""")]
    markers = query("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() "
                    "AND TABLE_TYPE = 'BASE TABLE' AND TABLE_NAME IN ('macc_clients', 'macc_users')")
    if len(markers) != 2:
        raise ValueError("Target does not look like a Tualo session database (macc_clients/macc_users missing)")
    foreign_keys = query("""
SELECT DISTINCT CONSTRAINT_NAME FROM information_schema.KEY_COLUMN_USAGE
 WHERE REFERENCED_TABLE_SCHEMA IS NOT NULL AND REFERENCED_TABLE_SCHEMA <> TABLE_SCHEMA
   AND DATABASE() IN (TABLE_SCHEMA, REFERENCED_TABLE_SCHEMA)
""")
    if foreign_keys:
        raise ValueError("Cross-database foreign keys require a separate migration plan")

    keys = affected_foreign_keys(set(tables))
    objects = list(stored_objects())
    returns = {row["name"]: row for row in query(f"""
SELECT SPECIFIC_NAME AS name, DTD_IDENTIFIER AS datatype FROM information_schema.PARAMETERS
 WHERE SPECIFIC_SCHEMA = DATABASE() AND ORDINAL_POSITION = 0 AND COLLATION_NAME <> '{COLLATION}'
""")}
    objects = [(kind, name, ddl, function_return(definition, returns[name])
                if kind == "FUNCTION" and name in returns else definition)
               for kind, name, ddl, definition in objects]
    print(f"{args.database}: {len(tables)} table(s) to convert, {len(keys)} foreign key(s) to restore, "
          f"{len(objects)} stored object(s) to recreate", flush=True)
    if not args.apply:
        print("Preview only; no changes made.")
        return

    statements = [f"SET NAMES {CHARSET} COLLATE {COLLATION};",
                  f"ALTER DATABASE {ident(args.database)} CHARACTER SET {CHARSET} COLLATE {COLLATION};",
                  "SET SESSION foreign_key_checks = 1;"]
    # MariaDB can reject character set changes on FK columns even with checks disabled.
    for child, name in keys:
        statements.append(f"ALTER TABLE {ident(child)} DROP FOREIGN KEY {ident(name)};")
    for table in tables:
        statements.append(f"ALTER TABLE {ident(table)} CONVERT TO CHARACTER SET {CHARSET} COLLATE {COLLATION};")
    for (child, name), rows in keys.items():
        key = rows[0]
        columns = ", ".join(ident(row["child_column"]) for row in rows)
        referenced = ", ".join(ident(row["parent_column"]) for row in rows)
        statements.append(f"ALTER TABLE {ident(child)} ADD CONSTRAINT {ident(name)} FOREIGN KEY ({columns}) "
                          f"REFERENCES {ident(key['parent'])} ({referenced}) "
                          f"ON DELETE {key['delete_rule']} ON UPDATE {key['update_rule']};")
    for kind, _, ddl, definition in objects:
        if "sql_mode" in ddl:
            statements.append(f"SET SESSION sql_mode = {literal(ddl['sql_mode'] or '')};")
        if kind == "EVENT":
            statements.append(f"SET SESSION time_zone = {literal(ddl['time_zone'])};")
        definition = re.sub(r"^CREATE(?:\s+OR\s+REPLACE)?\s+", "CREATE OR REPLACE ", definition,
                            count=1, flags=re.IGNORECASE)
        delimiter = "$TUALO$"
        while delimiter in definition:
            delimiter += "$"
        statements.extend([f"DELIMITER {delimiter}", definition + "\n" + delimiter, "DELIMITER ;"])

    with args.backup.open("xb") as backup:
        try:
            subprocess.run(["mariadb-dump", *options, "--single-transaction", "--routines", "--events",
                            "--triggers", "--hex-blob", f"--default-character-set={CHARSET}",
                            "--databases", "--", args.database], stdout=backup, check=True)
        except (OSError, subprocess.SubprocessError):
            args.backup.unlink()
            raise
    print(f"Backup: {args.backup}", flush=True)
    subprocess.run(client, input=("\n".join(statements) + "\n").encode("utf-8"), check=True)

    remaining = [f"{row['kind']} {row['name']!r}: {row['collation_name']}" for row in mismatches()]
    for kind, name, ddl, _ in stored_objects():
        if ddl.get("character_set_client") != CHARSET or ddl.get("collation_connection") != COLLATION:
            remaining.append(f"{kind} {name!r}: {ddl.get('character_set_client')}/{ddl.get('collation_connection')}")
    if remaining:
        raise ValueError("Remaining collation differences:\n" + "\n".join(remaining))
    print(f"Verified: {CHARSET}/{COLLATION}")


try:
    main()
except (OSError, subprocess.SubprocessError, ET.ParseError, ValueError) as error:
    sys.exit(f"Conversion stopped: {error}")
PY
