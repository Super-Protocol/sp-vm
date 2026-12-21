#!/usr/bin/env python3

import argparse
import base64
import json
import os
import re
import shutil
import sys
import time
from typing import List
from sqlalchemy import create_engine, text
from sqlalchemy.engine import Engine
from re import search as re_search
import pymysql

def require_cmd(cmd_name: str) -> None:
  if shutil.which(cmd_name) is None:
    print(f"Missing required command: {cmd_name}", file=sys.stderr)
    sys.exit(1)

def patch_pymysql_dev_server_version() -> None:
  """
  Some dev/test MySQL-compatible servers report a server_version starting with
  a non-numeric string like 'dev...', which causes PyMySQL to fail when it tries
  to parse the major version as int. Patch the authentication routine to coerce
  such versions to a sane default (e.g., '5.7.0') before the check.
  """
  try:
    original = pymysql.connections.Connection._request_authentication
  except Exception:
    return

  def _patched_request_authentication(self, *args, **kwargs):  # type: ignore[no-redef]
    try:
      raw = getattr(self, "server_version", "")
      head = str(raw).split(".", 1)[0]
      if not head.isdigit():
        setattr(self, "server_version", "5.7.0")
        if os.environ.get("SWARM_CLI_DEBUG", "0").lower() in ("1", "true", "yes"):
          print(f"[DEBUG] Patched PyMySQL server_version '{raw}' -> '5.7.0'")
    except Exception:
      pass
    return original(self, *args, **kwargs)

  pymysql.connections.Connection._request_authentication = _patched_request_authentication  # type: ignore[assignment]

def sql_quote(value: str) -> str:
  # Escape single quotes for SQL and wrap with quotes
  return "'" + value.replace("'", "''") + "'"

def filter_manifest_remove_init(manifest_text: str) -> str:
  lines = manifest_text.splitlines()
  result: List[str] = []
  inside_commands = False
  for line in lines:
    if not inside_commands and re.match(r'^commands:\s*$', line):
      inside_commands = True
      result.append(line)
      continue
    if inside_commands:
      if re.match(r'^[^\s]', line):
        inside_commands = False
      else:
        if re.match(r'^\s*-\s*init\s*$', line):
          continue
    result.append(line)
  return "\n".join(result) + ("\n" if manifest_text.endswith("\n") else "")

def create_engine_from_env(db: dict) -> Engine:
  user = db["user"]
  password = db.get("password") or ""
  pw_part = f":{password}" if password else ""
  host = db["host"]
  port = db["port"]
  name = db["name"]
  dsn = f"mysql+pymysql://{user}{pw_part}@{host}:{port}/{name}?charset=utf8mb4"
  return create_engine(dsn, pool_pre_ping=True, future=True)

def run_sql_statements(engine: Engine, statements: List[str]) -> None:
  try:
    with engine.begin() as conn:
      for stmt in statements:
        if stmt.strip():
          conn.execute(text(stmt))
  except Exception as exc:
    print(f"MySQL execution failed: {exc}", file=sys.stderr)
    sys.exit(1)

def run_sql(engine: Engine, sql: str, params: dict | None = None) -> None:
  try:
    with engine.begin() as conn:
      conn.execute(text(sql), params or {})
  except Exception as exc:
    print(f"MySQL execution failed: {exc}", file=sys.stderr)
    sys.exit(1)

def insert_keyed_value_if_absent(engine: Engine, table: str, id_value: str, value: str, label: str) -> None:
  """
  Insert an (id, value) row, keeping whatever the table already holds.

  SwarmDB speaks the MySQL wire protocol but does not implement MySQL's
  conflict idioms: both `INSERT IGNORE` and `ON DUPLICATE KEY UPDATE
  value = value` land there as a last-writer-wins upsert. Relying on either
  rotated the RKE2 join token on every boot of the swarm-init node and locked
  a live cluster out of ever growing again (SUP-700). Read the row first and
  skip the write instead, so the "do not overwrite" semantics hold on the
  platform these rows actually live on.

  `table` is a literal from this module, never user input.
  """
  select_sql = f"SELECT id FROM {table} WHERE id = :id LIMIT 1"
  insert_sql = f"INSERT INTO {table} (id, value) VALUES (:id, :value)"
  try:
    with engine.begin() as conn:
      existing = conn.execute(text(select_sql), {"id": id_value}).first()
      if existing is not None:
        print(f"{label} '{id_value}' already exists, existing value preserved.")
        return
      conn.execute(text(insert_sql), {"id": id_value, "value": value})
  except Exception as exc:
    print(f"MySQL execution failed: {exc}", file=sys.stderr)
    sys.exit(1)
  print(f"{label} '{id_value}' created.")

def create_cluster_policies(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  id_value = args.id or ""
  if not id_value:
    print("ClusterPolicies id is required.", file=sys.stderr)
    sys.exit(1)

  fields = ["id"]
  values = [id_value]
  updates = ["id=VALUES(id)"]

  if args.minSize is not None:
    fields.append("minSize")
    values.append(str(args.minSize))
    updates.append("minSize=VALUES(minSize)")
  if args.maxSize is not None:
    fields.append("maxSize")
    values.append(str(args.maxSize))
    updates.append("maxSize=VALUES(maxSize)")
  if args.maxClusters is not None:
    fields.append("maxClusters")
    values.append(str(args.maxClusters))
    updates.append("maxClusters=VALUES(maxClusters)")
  if args.preferenceAlpha is not None:
    fields.append("preferenceAlpha")
    values.append(str(args.preferenceAlpha))
    updates.append("preferenceAlpha=VALUES(preferenceAlpha)")
  if args.preferenceBeta is not None:
    fields.append("preferenceBeta")
    values.append(str(args.preferenceBeta))
    updates.append("preferenceBeta=VALUES(preferenceBeta)")

  # Build parameterized SQL
  fields_csv = ",".join(fields)
  placeholders = ",".join([f":{f}" for f in fields])
  params: dict = {}
  for i, field in enumerate(fields):
    raw = values[i]
    if field in ("preferenceAlpha", "preferenceBeta"):
      params[field] = float(raw)
    elif field in ("minSize", "maxSize", "maxClusters"):
      params[field] = int(raw) if str(raw).isdigit() else int(float(raw))
    else:
      params[field] = raw
  updates_csv = ",".join(updates)

  # No debug output; keep script quiet by default

  sql = (
    f"INSERT INTO ClusterPolicies ({fields_csv}) VALUES ({placeholders})\n"
    f"ON DUPLICATE KEY UPDATE {updates_csv};\n"
  )
  run_sql(engine, sql, params)
  print(f"ClusterPolicies '{id_value}' upserted.")

def create_cluster_services(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  name = args.name
  cluster_policy = args.cluster_policy
  version_raw = args.version or "1.0.0"
  location = args.location
  id_value = args.id

  if not name or not cluster_policy:
    print("ClusterServices requires --name and --cluster_policy.", file=sys.stderr)
    sys.exit(1)

  if not location:
    location = f"/etc/swarm-cloud/services/{name}"
  if not id_value:
    id_value = f"{cluster_policy}:{name}"

  manifest_content = None
  manifest_path = os.path.join(location.rstrip("/"), "manifest.yaml")
  if os.path.isfile(manifest_path):
    with open(manifest_path, "r", encoding="utf-8") as f:
      content = f.read()
    if args.omit_command_init:
      content = filter_manifest_remove_init(content)
    manifest_content = content

  # Parameterize everything; store plain YAML in 'manifest'
  # Normalize version to an integer to be compatible with INT columns.
  # - If version contains digits (e.g. 'dev', '1.0.0'), extract the first number
  # - Fallback to 0 if nothing numeric is present
  version_match = re_search(r"\d+", str(version_raw))
  version_normalized = int(version_match.group(0)) if version_match else 0
  # No debug output; keep script quiet by default

  insert_sql = (
    "INSERT INTO ClusterServices (id, cluster_policy, name, version, location, hash, manifest, updated_ts)\n"
    "VALUES (\n"
    "  :id,\n"
    "  :cluster_policy,\n"
    "  :name,\n"
    "  :version,\n"
    "  :location,\n"
    "  NULL,\n"
    "  :manifest,\n"
    "  UNIX_TIMESTAMP()*1000\n"
    ")\n"
    "ON DUPLICATE KEY UPDATE\n"
    "  version=VALUES(version),\n"
    "  location=VALUES(location),\n"
    "  manifest=VALUES(manifest),\n"
    "  updated_ts=VALUES(updated_ts);\n"
  )
  params = {
    "id": id_value,
    "cluster_policy": cluster_policy,
    "name": name,
    "version": version_normalized,
    "location": f"dir://{location}",
    "manifest": manifest_content,
  }
  run_sql(engine, insert_sql, params)
  print(f"ClusterServices '{id_value}' upserted.")


def create_cluster_policy_affinity_rules(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  id_value = args.id or args.positional_id
  name = args.name
  cluster_policy = args.cluster_policy
  target_cluster_policy = args.target_cluster_policy
  affinity_type = args.affinity_type

  if not id_value or not name or not cluster_policy or not target_cluster_policy or not affinity_type:
    print(
      "ClusterPolicyAffinityRules requires id, --name, --cluster_policy, "
      "--target_cluster_policy, --affinity_type.",
      file=sys.stderr,
    )
    sys.exit(1)

  sql = (
    "INSERT INTO ClusterPolicyAffinityRules "
    "(id, name, cluster_policy, target_cluster_policy, affinity_type)\n"
    "VALUES (:id, :name, :cluster_policy, :target_cluster_policy, :affinity_type)\n"
    "ON DUPLICATE KEY UPDATE\n"
    "  name=VALUES(name), target_cluster_policy=VALUES(target_cluster_policy),\n"
    "  affinity_type=VALUES(affinity_type);\n"
  )
  params = {
    "id": id_value,
    "name": name,
    "cluster_policy": cluster_policy,
    "target_cluster_policy": target_cluster_policy,
    "affinity_type": affinity_type,
  }
  run_sql(engine, sql, params)
  print(f"ClusterPolicyAffinityRules '{id_value}' upserted.")


def get_cluster_policy_affinity_rules(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  rule_id = args.id or args.positional_id
  if not rule_id:
    print("ClusterPolicyAffinityRules get requires id.", file=sys.stderr)
    sys.exit(2)

  sql = (
    "SELECT id, name, cluster_policy, target_cluster_policy, affinity_type "
    "FROM ClusterPolicyAffinityRules WHERE id = :id LIMIT 1"
  )
  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), {"id": rule_id}).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    sys.exit(1)

  print(json.dumps(dict(row)))


def create_cluster_policy_measurement_rules(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  id_value = args.id or args.positional_id
  name = args.name
  cluster_policy = args.cluster_policy
  measurement_type = args.measurement_type
  condition = args.condition
  value = args.value
  jitter = args.jitter

  if not id_value or not name or not cluster_policy or not measurement_type or not condition or value is None:
    print(
      "ClusterPolicyMeasurementRules requires id, --name, --cluster_policy, "
      "--measurement_type, --condition, --value.",
      file=sys.stderr,
    )
    sys.exit(1)

  sql = (
    "INSERT INTO ClusterPolicyMeasurementRules "
    "(id, name, cluster_policy, measurement_type, `condition`, value, jitter, created_ts, updated_ts)\n"
    "VALUES (:id, :name, :cluster_policy, :measurement_type, :condition, :value, :jitter,\n"
    "  UNIX_TIMESTAMP()*1000, UNIX_TIMESTAMP()*1000)\n"
    "ON DUPLICATE KEY UPDATE\n"
    "  name=VALUES(name), measurement_type=VALUES(measurement_type),\n"
    "  `condition`=VALUES(`condition`), value=VALUES(value),\n"
    "  jitter=VALUES(jitter), updated_ts=VALUES(updated_ts);\n"
  )
  params = {
    "id": id_value,
    "name": name,
    "cluster_policy": cluster_policy,
    "measurement_type": measurement_type,
    "condition": condition,
    "value": value,
    "jitter": int(jitter) if jitter is not None else 0,
  }
  run_sql(engine, sql, params)
  print(f"ClusterPolicyMeasurementRules '{id_value}' upserted.")


def get_cluster_policy_measurement_rules(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  rule_id = args.id or args.positional_id
  if not rule_id:
    print("ClusterPolicyMeasurementRules get requires id.", file=sys.stderr)
    sys.exit(2)

  sql = (
    "SELECT id, name, cluster_policy, measurement_type, `condition`, value, jitter "
    "FROM ClusterPolicyMeasurementRules WHERE id = :id LIMIT 1"
  )
  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), {"id": rule_id}).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    sys.exit(1)

  print(json.dumps(dict(row)))


def create_cluster_policy_preference_rules(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  id_value = args.id or args.positional_id
  name = args.name
  cluster_policy = args.cluster_policy
  measurement_type = args.measurement_type
  condition = args.condition
  value = args.value
  weight = args.weight

  if (
    not id_value
    or not name
    or not cluster_policy
    or not measurement_type
    or not condition
    or value is None
    or weight is None
  ):
    print(
      "ClusterPolicyPreferenceRules requires id, --name, --cluster_policy, "
      "--measurement_type, --condition, --value, --weight.",
      file=sys.stderr,
    )
    sys.exit(1)

  sql = (
    "INSERT INTO ClusterPolicyPreferenceRules "
    "(id, name, cluster_policy, measurement_type, `condition`, value, weight, created_ts, updated_ts)\n"
    "VALUES (:id, :name, :cluster_policy, :measurement_type, :condition, :value, :weight,\n"
    "  UNIX_TIMESTAMP()*1000, UNIX_TIMESTAMP()*1000)\n"
    "ON DUPLICATE KEY UPDATE\n"
    "  name=VALUES(name), measurement_type=VALUES(measurement_type),\n"
    "  `condition`=VALUES(`condition`), value=VALUES(value),\n"
    "  weight=VALUES(weight), updated_ts=VALUES(updated_ts);\n"
  )
  params = {
    "id": id_value,
    "name": name,
    "cluster_policy": cluster_policy,
    "measurement_type": measurement_type,
    "condition": condition,
    "value": value,
    "weight": float(weight),
  }
  run_sql(engine, sql, params)
  print(f"ClusterPolicyPreferenceRules '{id_value}' upserted.")


def get_cluster_policy_preference_rules(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  rule_id = args.id or args.positional_id
  if not rule_id:
    print("ClusterPolicyPreferenceRules get requires id.", file=sys.stderr)
    sys.exit(2)

  sql = (
    "SELECT id, name, cluster_policy, measurement_type, `condition`, value, weight "
    "FROM ClusterPolicyPreferenceRules WHERE id = :id LIMIT 1"
  )
  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), {"id": rule_id}).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    sys.exit(1)

  print(json.dumps(dict(row)))


def create_swarm_id_pointer(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Insert or keep a SwarmIdPointer: an existing pointer is never overwritten.
  """
  id_value = args.id or args.positional_id
  value = args.value

  if not id_value or value is None:
    print("SwarmIdPointer requires id (positional or --id) and --value.", file=sys.stderr)
    sys.exit(1)

  insert_keyed_value_if_absent(engine, "SwarmIdPointer", id_value, value, "SwarmIdPointer")


def get_swarm_id_pointer(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Fetch a SwarmIdPointer by id.
  - Exit code 0: pointer exists, JSON is printed to stdout.
  - Exit code 1: pointer not found.
  - Exit code 2: query failed.
  """
  pointer_id = args.id or args.positional_id
  if not pointer_id:
    print("SwarmIdPointer get requires id (positional or --id).", file=sys.stderr)
    sys.exit(2)

  sql = "SELECT id, value FROM SwarmIdPointer WHERE id = :id LIMIT 1"
  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), {"id": pointer_id}).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    sys.exit(1)

  print(json.dumps(dict(row)))


def insert_row_if_absent(engine: Engine, table: str, id_value: str, columns: dict, label: str) -> None:
  """
  insert_keyed_value_if_absent for a table that is wider than (id, value).

  Same contract and the same reason for it: read the row first, keep whatever
  the table already holds, and never ask SwarmDB to arbitrate a conflict,
  because both of MySQL's conflict idioms land there as a last-writer-wins
  upsert (SUP-700).

  `table` and every key of `columns` are literals from this module, never user
  input.
  """
  names = ", ".join(columns.keys())
  placeholders = ", ".join(f":{name}" for name in columns)
  select_sql = f"SELECT id FROM {table} WHERE id = :id LIMIT 1"
  insert_sql = f"INSERT INTO {table} (id, {names}) VALUES (:id, {placeholders})"
  try:
    with engine.begin() as conn:
      existing = conn.execute(text(select_sql), {"id": id_value}).first()
      if existing is not None:
        print(f"{label} '{id_value}' already exists, existing value preserved.")
        return
      conn.execute(text(insert_sql), {"id": id_value, **columns})
  except Exception as exc:
    print(f"MySQL execution failed: {exc}", file=sys.stderr)
    sys.exit(1)
  print(f"{label} '{id_value}' created.")


def create_node_properties(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Seed one cluster-wide node property, create-only.

  SUP-1186: the restore path is the only caller. A restoring node has no
  swarm-node worker yet - the restore happens before any plugin runs - so the
  property channel that normally carries these values does not exist at that
  point, and phase C of the restore is the earliest anything can be published at
  all. Create-only, because this CLI's whole purpose is that it never overwrites
  shared state; the worker's own channel keeps the value current afterwards.
  """
  node = args.node
  name = args.name
  value = args.value

  if not node or not name or value is None:
    print("NodeProperties requires --node, --name and --value.", file=sys.stderr)
    sys.exit(1)

  # The primary key convention of the entity (libs/swarm-db NodeProperty).
  id_value = f"{node}:{name}"
  now_ms = args.ts or str(int(time.time() * 1000))
  insert_row_if_absent(
    engine,
    "NodeProperties",
    id_value,
    {"node": node, "name": name, "value": value, "created_ts": now_ms, "updated_ts": now_ms},
    "NodeProperties",
  )


def create_sealed_backup_events(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Append one sealed-backup event, create-only.

  SUP-1186: the audit half of R10. `NodeProperties` and `Measurements` are both
  last-writer-wins, so they carry a status and not a history - and "how are
  cluster keys recovered after a complete shutdown" is not a question a status
  answers. This table is the history.

  The timestamp is part of the id, which is what makes an append-only log work
  on a CRDT store with no sequencer: `<node>:<ts>:<kind>` is unique per event,
  so last-writer-wins never fires because no id is ever written twice, and the
  rows merge across peers in any order.

  Two writers, and this is the one that cannot be the plugin: the restore event
  happens on a node that has no SwarmDB until phase C creates one, long before
  any plugin runs.
  """
  node = args.node
  kind = args.kind
  result = args.result

  if not node or not kind or not result:
    print("SealedBackupEvents requires --node, --kind and --result.", file=sys.stderr)
    sys.exit(1)

  now_ms = args.ts or str(int(time.time() * 1000))
  # The primary key convention of the entity (libs/swarm-db SealedBackupEvent).
  id_value = f"{node}:{now_ms}:{kind}"
  insert_row_if_absent(
    engine,
    "SealedBackupEvents",
    id_value,
    {
      "node": node,
      "kind": kind,
      "swarm_id": args.swarm_id or None,
      "payload_version": args.payload_version,
      "mrenclave": args.mrenclave or None,
      "custodians": args.custodians or None,
      "result": result,
      "ts": now_ms,
    },
    "SealedBackupEvents",
  )


def create_swarm_secrets(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Insert or keep a SwarmSecret: an existing secret is never overwritten.

  Every caller of this command is a bootstrap script that runs again on every
  boot, and some of them pass freshly generated material (`openssl rand`), so
  overwriting here rotates a key the swarm is already using (SUP-700).
  """
  id_value = args.id or args.positional_id
  value = args.value

  if not id_value or value is None:
    print("SwarmSecrets requires id (positional or --id) and --value.", file=sys.stderr)
    sys.exit(1)

  insert_keyed_value_if_absent(engine, "SwarmSecrets", id_value, value, "SwarmSecrets")


def get_swarm_secrets(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Check whether a SwarmSecret exists.
  - Exit code 0: secret exists, its id is printed to stdout.
  - Exit code 1: secret not found.
  - Exit code 2: query failed.

  The value is deliberately withheld. The only caller is the existence guard
  in 00-initialize-secrets.sh, and a CLI that echoes secrets to stdout puts
  them in the journal of every boot that runs with `set -x`.
  """
  secret_id = args.id or args.positional_id
  if not secret_id:
    print("SwarmSecrets get requires id (positional or --id).", file=sys.stderr)
    sys.exit(2)

  sql = "SELECT id FROM SwarmSecrets WHERE id = :id LIMIT 1"
  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), {"id": secret_id}).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    sys.exit(1)

  print(json.dumps(dict(row)))


def get_cluster_policies(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Fetch a ClusterPolicy by id.
  - Exit code 0: policy exists, JSON is printed to stdout.
  - Exit code 1: policy not found.
  - Exit code 2: query failed.
  """
  policy_id = args.id or args.positional_id
  if not policy_id:
    print("ClusterPolicies get requires id (positional or --id).", file=sys.stderr)
    sys.exit(2)

  sql = (
    "SELECT id, minSize, maxSize, maxClusters, preferenceAlpha, preferenceBeta "
    "FROM ClusterPolicies WHERE id = :id LIMIT 1"
  )
  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), {"id": policy_id}).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    # Not found — suitable for 'existence' checks in shell scripts.
    sys.exit(1)

  print(json.dumps(dict(row)))


def get_cluster_services(args: argparse.Namespace, db: dict, engine: Engine) -> None:
  """
  Fetch a ClusterService.
  Lookup order:
    - if id/positional_id is provided, search by id;
    - else, if both --cluster_policy and --name are provided, search by them.
  - Exit code 0: service exists, JSON is printed to stdout.
  - Exit code 1: service not found.
  - Exit code 2: query failed / invalid arguments.
  """
  service_id = args.id or args.positional_id
  cluster_policy = args.cluster_policy
  name = args.name

  if service_id:
    sql = (
      "SELECT id, cluster_policy, name, version, location "
      "FROM ClusterServices WHERE id = :id LIMIT 1"
    )
    params = {"id": service_id}
  elif cluster_policy and name:
    sql = (
      "SELECT id, cluster_policy, name, version, location "
      "FROM ClusterServices "
      "WHERE cluster_policy = :cluster_policy AND name = :name "
      "LIMIT 1"
    )
    params = {"cluster_policy": cluster_policy, "name": name}
  else:
    print(
      "ClusterServices get requires either id (positional/--id) "
      "or both --cluster_policy and --name.",
      file=sys.stderr,
    )
    sys.exit(2)

  try:
    with engine.connect() as conn:
      row = conn.execute(text(sql), params).mappings().first()
  except Exception as exc:
    print(f"MySQL query failed: {exc}", file=sys.stderr)
    sys.exit(2)

  if row is None:
    sys.exit(1)

  print(json.dumps(dict(row)))


# Every command this CLI answers, keyed by "<action>:<entity>". Keeping it as
# data rather than an if/elif chain is what lets a test assert that each
# command the bootstrap scripts issue is actually wired up: `get SwarmSecrets`
# was not, so the existence guard it backs silently failed open (SUP-700).
COMMANDS = {
  "create:ClusterPolicies": create_cluster_policies,
  "create:ClusterServices": create_cluster_services,
  "create:SwarmSecrets": create_swarm_secrets,
  "get:SwarmSecrets": get_swarm_secrets,
  "create:SwarmIdPointer": create_swarm_id_pointer,
  "get:SwarmIdPointer": get_swarm_id_pointer,
  "get:ClusterPolicies": get_cluster_policies,
  "get:ClusterServices": get_cluster_services,
  "create:ClusterPolicyAffinityRules": create_cluster_policy_affinity_rules,
  "get:ClusterPolicyAffinityRules": get_cluster_policy_affinity_rules,
  "create:ClusterPolicyMeasurementRules": create_cluster_policy_measurement_rules,
  "get:ClusterPolicyMeasurementRules": get_cluster_policy_measurement_rules,
  "create:ClusterPolicyPreferenceRules": create_cluster_policy_preference_rules,
  "get:ClusterPolicyPreferenceRules": get_cluster_policy_preference_rules,
  "create:NodeProperties": create_node_properties,
  "create:SealedBackupEvents": create_sealed_backup_events,
}


def parse_args(argv: List[str]) -> argparse.Namespace:
  parser = argparse.ArgumentParser(
    description="Simple CLI to manage Swarm DB entities."
  )
  parser.add_argument("action", choices=["create", "get"])
  parser.add_argument(
    "entity",
    choices=[
      "ClusterPolicies",
      "ClusterServices",
      "ClusterPolicyAffinityRules",
      "ClusterPolicyMeasurementRules",
      "ClusterPolicyPreferenceRules",
      "SwarmSecrets",
      "SwarmIdPointer",
      "NodeProperties",
      "SealedBackupEvents",
    ],
  )
  # Positional optional id (first non-key=value), like the original script
  parser.add_argument("positional_id", nargs="?", help="Optional positional id")

  # Common optional explicit --id
  parser.add_argument("--id", dest="id")

  # ClusterPolicies options
  parser.add_argument("--minSize", type=int)
  parser.add_argument("--maxSize", type=int)
  parser.add_argument("--maxClusters", type=int)
  parser.add_argument("--preferenceAlpha", type=float, default=None)
  parser.add_argument("--preferenceBeta", type=float, default=None)

  # ClusterServices options
  parser.add_argument("--name")
  parser.add_argument("--cluster_policy")
  parser.add_argument("--version", default=None)
  parser.add_argument("--location")
  parser.add_argument("--omit-command-init", dest="omit_command_init", action="store_true")

  # ClusterPolicyAffinityRules options
  parser.add_argument("--target_cluster_policy")
  parser.add_argument("--affinity_type")

  # ClusterPolicyMeasurementRules options
  parser.add_argument("--measurement_type")
  parser.add_argument("--condition")
  parser.add_argument("--jitter", type=int)

  # ClusterPolicyPreferenceRules options
  parser.add_argument("--weight", type=float)

  # SwarmSecrets options
  parser.add_argument("--value")

  # NodeProperties / SealedBackupEvents options (SUP-1186). --ts is injectable so
  # a caller can put the same instant in the property value and the row id, and
  # so a test does not have to race the clock.
  parser.add_argument("--node")
  parser.add_argument("--ts")
  parser.add_argument("--kind", choices=["seal", "unseal", "restore", "advance"])
  parser.add_argument("--swarm_id")
  parser.add_argument("--payload_version", type=int)
  parser.add_argument("--mrenclave")
  parser.add_argument("--custodians")
  parser.add_argument("--result")

  ns = parser.parse_args(argv)
  # If a positional id was provided, prefer it unless --id was set
  if ns.positional_id and not ns.id:
    ns.id = ns.positional_id
  return ns

def main(argv: List[str]) -> None:
  # Apply PyMySQL compatibility patch for non-numeric server versions
  patch_pymysql_dev_server_version()
  # Be resilient to environments where DB_PORT is set to non-numeric values (e.g. 'dev')
  port_env_raw = os.environ.get("DB_PORT", "3306")
  if not str(port_env_raw).isdigit():
    alt_port = os.environ.get("SWARM_DB_PORT") or os.environ.get("MYSQL_PORT") or "3306"
    port_env = alt_port if str(alt_port).isdigit() else "3306"
  else:
    port_env = port_env_raw

  db = {
    "host": os.environ.get("DB_HOST", "127.0.0.1"),
    "port": int(port_env),
    "user": os.environ.get("DB_USER", "root"),
    "name": os.environ.get("DB_NAME", "swarmdb"),
    "password": os.environ.get("DB_PASSWORD", ""),
  }

  engine = create_engine_from_env(db)

  args = parse_args(argv)
  key = f"{args.action}:{args.entity}"

  handler = COMMANDS.get(key)
  if handler is None:
    print(f"Unsupported command: {args.action} {args.entity}", file=sys.stderr)
    sys.exit(1)

  handler(args, db, engine)

if __name__ == "__main__":
  main(sys.argv[1:])
