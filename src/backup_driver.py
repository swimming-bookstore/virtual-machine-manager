import datetime, glob, json, os, shutil, sqlite3, subprocess, sys, tempfile

SQLITE_MAGIC = b"SQLite format 3\x00"
PRESERVE_ENV = "--preserve-env=BORG_PASSPHRASE,BORG_RELOCATED_REPO_ACCESS_IS_OK,BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK"

req = json.loads(sys.stdin.read())
op = req["op"]
passphrase = req.get("passphrase", "")
repo_path = req.get("repoPath", "/var/backups/vmm/borg")
config_path = req.get("configPath", "/etc/borgmatic/config.yaml")

env = os.environ.copy()
if passphrase:
    env["BORG_PASSPHRASE"] = passphrase
env["BORG_RELOCATED_REPO_ACCESS_IS_OK"] = "yes"
env["BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK"] = "yes"

def fail(msg, code=1):
    sys.stderr.write(msg.strip() + "\n")
    sys.exit(code)

def run_sudo(args, check=True, cwd=None, stdin_text=None):
    cmd = ["sudo", "-n", PRESERVE_ENV] + args
    res = subprocess.run(cmd, env=env, cwd=cwd, input=stdin_text, capture_output=True, text=True)
    if check and res.returncode != 0:
        parts = [p.strip() for p in (res.stderr or "", res.stdout or "") if p and p.strip()]
        detail = "\n".join(parts) or f"command failed: {' '.join(args)}"
        fail(detail, res.returncode or 1)
    return res

def ensure_borg_and_borgmatic():
    if not (shutil.which("borg") or os.path.exists("/opt/vmm-tools/borg/bin/borg")):
        r = subprocess.run(["sh", "-c", req["installBorgSh"]], capture_output=True, text=True)
        if r.returncode != 0:
            fail("Failed to install borgbackup: " + ((r.stderr or r.stdout).strip()))
    if not (shutil.which("borgmatic") or os.path.exists("/opt/vmm-tools/borgmatic/bin/borgmatic")):
        r = subprocess.run(["sh", "-c", req["installBorgmaticSh"]], capture_output=True, text=True)
        if r.returncode != 0:
            fail("Failed to install borgmatic: " + ((r.stderr or r.stdout).strip()))

def borgmatic_python():
    venv_py = "/opt/vmm-tools/borgmatic/bin/python"
    return venv_py if os.path.exists(venv_py) else sys.executable

def read_guest_config():
    res = run_sudo(["cat", config_path], check=False)
    if res.returncode != 0:
        return None
    return res.stdout

def install_guest_config(yaml_text):
    parent = os.path.dirname(config_path) or "/etc/borgmatic"
    run_sudo(["mkdir", "-p", parent])
    tmp_path = write_temp_yaml(yaml_text)
    staged = f"{config_path}.vmm-new.{os.getpid()}"
    try:
        # Stage beside the target, then rename, so a failure never leaves a truncated config.
        run_sudo(["install", "-m", "600", tmp_path, staged])
        run_sudo(["mv", "-f", staged, config_path])
    finally:
        run_sudo(["rm", "-f", staged], check=False)
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

RUAMEL_PATCHER = r'''
import json, sys
from ruamel.yaml import YAML

payload = json.loads(sys.stdin.read())
yaml_text = payload["yaml"]
mode = payload["mode"]
repo_path = payload.get("repoPath", "/var/backups/vmm/borg")
patch = payload.get("patch") or {}

y = YAML()
y.preserve_quotes = True
y.indent(mapping=2, sequence=4, offset=2)
data = y.load(yaml_text)
if data is None or not isinstance(data, dict):
    data = {}

if mode == "init":
    # Clean example entries produced by `borgmatic config generate` and apply VMM defaults.
    for key in (
        "source_directories",
        "patterns",
        "exclude_patterns",
        "exclude_if_present",
        "sqlite_databases",
        "keep_daily",
        "keep_weekly",
        "keep_monthly",
        "keep_yearly",
    ):
        data.pop(key, None)
    data["repositories"] = [{"path": repo_path, "label": "vmm"}]
    data["archive_name_format"] = "vmm-{now:%Y-%m-%dT%H-%M-%S}"
    data["compression"] = "auto,zstd"
    data["relocated_repo_access_is_ok"] = True
    data["keep_secondly"] = 10

elif mode == "patch":
    if "paths" in patch:
        paths = patch["paths"]
        if paths:
            data["source_directories"] = list(paths)
            data.pop("patterns", None)
        else:
            data.pop("source_directories", None)

    if "patterns" in patch:
        pats = patch["patterns"]
        if pats:
            data["patterns"] = list(pats)
            data.pop("source_directories", None)
        else:
            data.pop("patterns", None)

    if "exclude_patterns" in patch:
        ex = patch["exclude_patterns"]
        if ex:
            data["exclude_patterns"] = list(ex)
        else:
            data.pop("exclude_patterns", None)

    if "exclude_caches" in patch:
        if patch["exclude_caches"]:
            data["exclude_caches"] = True
        else:
            data.pop("exclude_caches", None)

    if "exclude_if_present" in patch:
        eip = patch["exclude_if_present"]
        if eip:
            data["exclude_if_present"] = list(eip)
        else:
            data.pop("exclude_if_present", None)

    if "keep_exclude_tags" in patch:
        if patch["keep_exclude_tags"]:
            data["keep_exclude_tags"] = True
        else:
            data.pop("keep_exclude_tags", None)

    if "sqlite_databases" in patch:
        dbs = patch["sqlite_databases"]
        if dbs:
            cleaned_dbs = []
            for db in dbs:
                entry = {"name": db["name"], "path": db["path"]}
                for opt in ("label", "restore_path", "sqlite_command", "sqlite_restore_command"):
                    if db.get(opt):
                        entry[opt] = db[opt]
                cleaned_dbs.append(entry)
            data["sqlite_databases"] = cleaned_dbs
        else:
            data.pop("sqlite_databases", None)

    if "destination" in patch:
        dest = patch["destination"]
        data["repositories"] = [{"path": dest, "label": "vmm"}]

    if "keep" in patch:
        data["keep_secondly"] = int(patch["keep"])

    extra = patch.get("extra_config")
    if isinstance(extra, dict):
        for k, v in extra.items():
            if v is None:
                data.pop(k, None)
            else:
                data[k] = v

    if "repositories" not in data or not data["repositories"]:
        data["repositories"] = [{"path": repo_path, "label": "vmm"}]

from io import StringIO
buf = StringIO()
y.dump(data, buf)
sys.stdout.write(buf.getvalue())
'''

def run_ruamel_patch(yaml_text, mode, patch=None):
    py = borgmatic_python()
    inp = json.dumps({
        "yaml": yaml_text,
        "mode": mode,
        "repoPath": repo_path,
        "patch": patch or {},
    })
    res = subprocess.run([py, "-c", RUAMEL_PATCHER], input=inp, capture_output=True, text=True)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()
        fail("Failed to update borgmatic YAML: " + detail, res.returncode or 1)
    return res.stdout

def ensure_generated_config(overwrite=False):
    existing = read_guest_config()
    if existing is not None and not overwrite:
        return existing
    parent = os.path.dirname(config_path) or "/etc/borgmatic"
    run_sudo(["mkdir", "-p", parent])
    args = ["borgmatic", "config", "generate", "--destination", config_path]
    if overwrite:
        args.append("--overwrite")
    run_sudo(args)
    raw = read_guest_config() or ""
    patched = run_ruamel_patch(raw, "init")
    install_guest_config(patched)
    return patched

def validate_yaml_text(yaml_text):
    tmp_path = write_temp_yaml(yaml_text)
    try:
        res = run_sudo(["borgmatic", "config", "validate", "-c", tmp_path], check=False)
        out = "\n".join(p.strip() for p in (res.stdout or "", res.stderr or "") if p and p.strip())
        return (res.returncode == 0, out or ("All configuration files are valid." if res.returncode == 0 else "Validation failed"))
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

def ensure_repo_parent():
    parent = os.path.dirname(repo_path)
    if parent:
        run_sudo(["mkdir", "-p", parent])

def repo_disk_bytes():
    res = subprocess.run(
        ["sudo", "-n", "du", "-sb", repo_path],
        capture_output=True, text=True,
    )
    if res.returncode == 0:
        tok = (res.stdout or "").strip().split()
        if tok:
            try:
                return int(tok[0])
            except ValueError:
                pass
    total = 0
    for dp, _dns, fns in os.walk(repo_path):
        for fn in fns:
            try:
                total += os.lstat(os.path.join(dp, fn)).st_size
            except OSError:
                pass
    return total

def list_repo_archives():
    res = run_sudo(["borg", "list", "--json", repo_path], check=False)
    if res.returncode != 0:
        return []
    try:
        data = json.loads(res.stdout)
    except Exception:
        return []
    out = []
    for item in data.get("archives", []):
        name = item.get("name") or item.get("archive") or ""
        if not name:
            continue
        epoch = 0
        ts = item.get("start") or item.get("time") or ""
        if ts:
            try:
                dt = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=datetime.timezone.utc)
                epoch = int(dt.timestamp())
            except Exception:
                epoch = 0
        out.append({
            "name": name,
            "id": item.get("id") or "",
            "createdAtEpochSec": epoch,
        })
    return out

def write_temp_yaml(content):
    fd, path = tempfile.mkstemp(prefix="vmm-borgmatic-", suffix=".yaml")
    os.chmod(path, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(content)
    return path

def init_repo_if_needed(yaml_path):
    cfg_file = os.path.join(repo_path, "config")
    chk = subprocess.run(["sudo", "-n", "test", "-f", cfg_file])
    if chk.returncode == 0:
        return
    # borgmatic 2.0 uses `repo-create`, borgmatic 1.x uses `init`
    r = run_sudo(["borgmatic", "-c", yaml_path, "repo-create", "--encryption", "repokey"], check=False)
    if r.returncode == 0:
        return
    r2 = run_sudo(["borgmatic", "-c", yaml_path, "init", "--encryption", "repokey"], check=False)
    if r2.returncode == 0:
        return
    parts = [p.strip() for p in (r2.stderr or "", r2.stdout or "", r.stderr or "", r.stdout or "") if p and p.strip()]
    detail = "\n".join(dict.fromkeys(parts))
    fail("Failed to initialize Borg repository: " + detail)

def parse_borgmatic_create_json(stdout_text):
    text = stdout_text.strip()
    if not text:
        return {}
    try:
        parsed = json.loads(text)
    except Exception:
        idx = min([i for i in (text.find("["), text.find("{")) if i >= 0], default=-1)
        if idx < 0:
            return {}
        parsed = json.loads(text[idx:])
    if isinstance(parsed, list):
        return parsed[0] if parsed else {}
    return parsed if isinstance(parsed, dict) else {}

ensure_borg_and_borgmatic()

if op == "generate-config":
    yaml_text = ensure_generated_config(overwrite=bool(req.get("overwrite", False)))
    print(json.dumps({"exists": True, "yaml": yaml_text}))

elif op == "update-config":
    current = ensure_generated_config(overwrite=False)
    patch = req.get("patch") or {}
    updated = run_ruamel_patch(current, "patch", patch)
    if patch.get("extra_config"):
        ok, out = validate_yaml_text(updated)
        if not ok:
            fail("borgmatic config validate failed:\n" + out)
    install_guest_config(updated)
    print(json.dumps({"exists": True, "yaml": updated}))

elif op == "validate-yaml":
    ok, out = validate_yaml_text(req.get("yaml", ""))
    print(json.dumps({"valid": ok, "output": out}))

elif op == "save-yaml":
    yaml_text = req.get("yaml", "")
    ok, out = validate_yaml_text(yaml_text)
    if not ok:
        fail(out)
    install_guest_config(yaml_text)
    print(json.dumps({"saved": True, "yaml": yaml_text}))

elif op == "create":
    ensure_repo_parent()
    if read_guest_config() is None:
        fail(f"borgmatic config missing at {config_path}")
    init_repo_if_needed(config_path)
    create_res = run_sudo(["borgmatic", "-c", config_path, "create", "--stats", "--json"])
    payload = parse_borgmatic_create_json(create_res.stdout)
    archive = payload.get("archive", {}) if isinstance(payload, dict) else {}
    stats = archive.get("stats", {}) if isinstance(archive, dict) else {}

    if bool(req.get("prune", True)):
        run_sudo(["borgmatic", "-c", config_path, "prune"], check=False)
        run_sudo(["borgmatic", "-c", config_path, "compact"], check=False)

    archives = list_repo_archives()
    archive_name = archive.get("name") or (archives[-1]["name"] if archives else "")
    archive_id = archive.get("id") or (archives[-1]["id"] if archives else "")
    if not archive_name:
        fail("borgmatic create succeeded but no archive name was returned")

    print(json.dumps({
        "archiveName": archive_name,
        "archiveId": archive_id,
        "fileCount": int(stats.get("nfiles") or 0),
        "sqliteCount": int(req.get("sqliteCount") or 0),
        "originalSize": int(stats.get("original_size") or 0),
        "deduplicatedSize": int(stats.get("deduplicated_size") or 0),
        "durationMs": int(float(archive.get("duration") or 0.0) * 1000.0),
        "repoBytes": repo_disk_bytes(),
        "archives": archives,
    }))

elif op == "restore":
    archive_name = req["archiveName"]
    if not archive_name or archive_name.startswith("-") or "::" in archive_name or "/" in archive_name:
        fail(f"invalid archive name: {archive_name}")
    has_sources = bool(req.get("hasSources", True))
    has_sqlite = bool(req.get("hasSqlite", False))
    if has_sources:
        run_sudo(
            ["borgmatic", "-c", config_path, "extract", "--archive", archive_name, "--destination", "/"],
        )
    if has_sqlite:
        run_sudo(["borgmatic", "-c", config_path, "restore", "--archive", archive_name])
    print(json.dumps({"restored": True, "archiveName": archive_name}))

elif op == "delete":
    archive_name = req["archiveName"]
    run_sudo(["borg", "delete", repo_path + "::" + archive_name])
    run_sudo(["borg", "compact", repo_path], check=False)
    archives = list_repo_archives()
    print(json.dumps({
        "deleted": True,
        "archiveName": archive_name,
        "repoBytes": repo_disk_bytes(),
        "archives": archives,
    }))

else:
    fail("unsupported borgmatic driver op: " + op)
