#!/usr/bin/env python3
"""Explicit bounded tasks in an already authenticated EZVM guest.

A systemd service owns the task deadline and descendants independently of SSH.
Recorded jobs are never automatically dispatched twice. This is not an agent or
model launcher, and it does not attest against a compromised guest kernel/root.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import selectors
import stat
import subprocess
import sys
import time
import zipfile

SCHEMA = 1
MAX_FILES = 10000
MAX_JSON = 131072
RUN_ID = re.compile(r"^[a-f0-9]{32}$")
RESERVED = re.compile(r"^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\..*)?$", re.I)
LIMIT_RANGES = {
    "wallSeconds": (1, 3500), "memoryMiB": (128, 32768),
    "processes": (4, 512), "outputBytes": (1024, 8388608),
    "inputBytes": (1024, 268435456), "artifactBytes": (1024, 134217728),
    "fileBytes": (1024, 134217728), "cpuPercent": (1, 1600),
}


def fail(message: str) -> None:
    raise ValueError(message)


def canonical_json(value: object) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode("utf-8")


def checked_path(path: Path, *, require: bool = False) -> Path:
    path = Path(os.path.abspath(path))
    for candidate in [*reversed(path.parents), path]:
        try:
            info = candidate.lstat()
        except FileNotFoundError:
            if require:
                fail("Required managed path is missing.")
            continue
        if stat.S_ISLNK(info.st_mode):
            fail("Managed path traverses a symlink.")
    return path


def safe_open(path: Path):
    checked_path(path, require=True)
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        os.close(fd)
        fail("A regular file with one link is required.")
    return os.fdopen(fd, "rb")


def digest(path: Path) -> str:
    with safe_open(path) as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def read_json(path: Path) -> dict:
    with safe_open(path) as source:
        raw = source.read(MAX_JSON + 1)
    if len(raw) > MAX_JSON:
        fail("Job metadata exceeds the bounded JSON limit.")
    value = json.loads(raw)
    if not isinstance(value, dict) or type(value.get("schemaVersion")) is not int or value["schemaVersion"] != SCHEMA:
        fail("Unsupported job metadata schema.")
    return value


def write_json_new(path: Path, value: dict) -> None:
    checked_path(path)
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "wb") as destination:
        destination.write(canonical_json(value))
        destination.flush()
        os.fsync(destination.fileno())


def relative_name(value: object, *, dot: bool = False) -> str:
    if dot and value == ".":
        return "."
    if not isinstance(value, str) or not value or len(value) > 240:
        fail("Workspace paths must be nonempty bounded relative paths.")
    if "\\" in value or any(ord(ch) < 32 for ch in value) or value.startswith("/"):
        fail("Workspace path must use relative forward-slash spelling.")
    for piece in value.split("/"):
        if piece in ("", ".", "..") or piece.casefold() == ".git" or piece[-1:] in (".", " "):
            fail("Unsafe workspace path component.")
        if any(ch in piece for ch in ':<>"|?*') or RESERVED.fullmatch(piece):
            fail("Workspace path is not portable to Windows.")
    return value


def validate_job(job: dict) -> dict:
    required = {"schemaVersion", "runId", "instanceName", "cloudInstanceId", "sourceCommit", "inputSha256", "inputArchiveBytes", "argv", "workingDirectory", "networkPolicy", "limits", "artifacts"}
    if set(job) != required or type(job.get("schemaVersion")) is not int or job["schemaVersion"] != SCHEMA:
        fail("Job has missing or unknown fields.")
    if not isinstance(job["runId"], str) or not RUN_ID.fullmatch(job["runId"]):
        fail("Invalid job identity.")
    if not isinstance(job["sourceCommit"], str) or not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", job["sourceCommit"]):
        fail("Job requires an exact source commit.")
    if not isinstance(job["inputSha256"], str) or not re.fullmatch(r"[a-f0-9]{64}", job["inputSha256"]):
        fail("Job requires an input SHA-256.")
    if not isinstance(job["instanceName"], str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", job["instanceName"]) or job["instanceName"].endswith(".") or RESERVED.fullmatch(job["instanceName"]):
        fail("Invalid instance name.")
    if not isinstance(job["cloudInstanceId"], str) or not re.fullmatch(r"ezvm-" + re.escape(job["instanceName"].lower()) + r"-[a-f0-9]{12}", job["cloudInstanceId"]):
        fail("Invalid cloud instance identity.")
    if job["networkPolicy"] not in ("offline", "nat"):
        fail("Explicit offline or nat task networking is required.")
    argv = job["argv"]
    if not isinstance(argv, list) or not 1 <= len(argv) <= 128 or not argv[0]:
        fail("An explicit argv array is required.")
    if any(not isinstance(arg, str) or "\0" in arg or len(arg) > 8192 for arg in argv):
        fail("Invalid command argument.")
    relative_name(job["workingDirectory"], dot=True)
    limits = job["limits"]
    if not isinstance(limits, dict) or set(limits) != set(LIMIT_RANGES):
        fail("Missing or unknown resource limit.")
    for key, (low, high) in LIMIT_RANGES.items():
        if type(limits[key]) is not int or not low <= limits[key] <= high:
            fail("Invalid resource limit: " + key)
    if type(job["inputArchiveBytes"]) is not int or not 1 <= job["inputArchiveBytes"] <= limits["inputBytes"] + 4194304:
        fail("Invalid input archive size.")
    if not isinstance(job["artifacts"], list) or len(job["artifacts"]) > 32:
        fail("At most 32 explicit artifact files are supported.")
    folded = set()
    for artifact in job["artifacts"]:
        name = relative_name(artifact)
        if name.casefold() in folded:
            fail("Duplicate artifact path.")
        folded.add(name.casefold())
    return job


def state_root() -> Path:
    return checked_path(Path.home() / ".local" / "state" / "ezvm-workstation")


def job_root(run_id: str, root: Path | None = None) -> Path:
    if not RUN_ID.fullmatch(run_id):
        fail("Invalid run identity.")
    return checked_path((state_root() if root is None else root) / run_id)


def verify_identity(job: dict, identity_path: Path = Path("/etc/ezvm/identity.json")) -> None:
    with safe_open(identity_path) as source:
        raw = source.read(MAX_JSON + 1)
    if len(raw) > MAX_JSON:
        fail("Guest identity is oversized.")
    identity = json.loads(raw)
    if identity.get("schemaVersion") != 2 or identity.get("instanceName") != job["instanceName"] or identity.get("cloudInstanceId") != job["cloudInstanceId"]:
        fail("Authenticated instance identity changed; refusing the job.")


def archive_entries(archive: zipfile.ZipFile, maximum_bytes: int) -> list[tuple[zipfile.ZipInfo, str]]:
    entries = archive.infolist()
    if len(entries) > MAX_FILES:
        fail("Input archive exceeds the file-count limit.")
    total = 0
    seen: set[str] = set()
    files: set[str] = set()
    result = []
    for entry in entries:
        name = relative_name(entry.filename.rstrip("/") if entry.is_dir() else entry.filename)
        folded = name.casefold()
        if folded in seen:
            fail("Archive has duplicate or case-colliding paths.")
        seen.add(folded)
        mode = entry.external_attr >> 16
        kind = stat.S_IFMT(mode)
        if kind not in (0, stat.S_IFREG, stat.S_IFDIR) or (kind != 0 and (kind == stat.S_IFDIR) != entry.is_dir()):
            fail("Archive contains a link or nonregular file.")
        if entry.flag_bits & 1 or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            fail("Unsupported archive encryption or compression.")
        total += entry.file_size
        if total > maximum_bytes or entry.file_size < 0:
            fail("Input archive exceeds the uncompressed byte limit.")
        if not entry.is_dir():
            files.add(folded)
        result.append((entry, name))
    for _, name in result:
        if any(str(parent).casefold() in files for parent in PurePosixPath(name).parents if str(parent) != "."):
            fail("Archive file/directory collision.")
    return result


def prepare(input_path: Path, job_path: Path, *, root: Path | None = None, identity_path: Path = Path("/etc/ezvm/identity.json")) -> dict:
    job = validate_job(read_json(job_path))
    verify_identity(job, identity_path)
    checked_path(input_path, require=True)
    if input_path.stat().st_size != job["inputArchiveBytes"] or digest(input_path) != job["inputSha256"]:
        fail("Input archive size or digest mismatch.")
    destination = job_root(job["runId"], root)
    checked_path(destination.parent)
    destination.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    destination.mkdir(mode=0o700)
    workspace = destination / "workspace"
    workspace.mkdir(mode=0o700)
    try:
        with zipfile.ZipFile(input_path) as archive:
            entries = archive_entries(archive, job["limits"]["inputBytes"])
            for entry, name in entries:
                target = checked_path(workspace / name)
                if entry.is_dir():
                    target.mkdir(parents=True, exist_ok=True, mode=0o700)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
                with archive.open(entry) as source, os.fdopen(fd, "wb") as output:
                    remaining = entry.file_size
                    while remaining:
                        block = source.read(min(65536, remaining))
                        if not block:
                            fail("Input archive is truncated.")
                        output.write(block)
                        remaining -= len(block)
                    if source.read(1):
                        fail("Archive entry exceeds its declared length.")
                os.chmod(target, 0o700 if (entry.external_attr >> 16) & 0o111 else 0o600)
        cwd = checked_path(workspace / job["workingDirectory"], require=True)
        if not cwd.is_dir():
            fail("Task working directory is not a directory in this snapshot.")
        write_json_new(destination / "job.json", job)
    except Exception:
        write_json_new(destination / "prepare-failed.json", {"schemaVersion": 1, "runId": job["runId"], "state": "prepare-failed"})
        raise
    return {"schemaVersion": 1, "runId": job["runId"], "state": "prepared", "inputSha256": job["inputSha256"], "jobSha256": digest(destination / "job.json")}


def unit_name(run_id: str) -> str:
    if not RUN_ID.fullmatch(run_id):
        fail("Invalid unit identity.")
    return "ezvm-workstation-" + run_id + ".service"


def workspace_inventory(workspace: Path) -> list[Path]:
    """Bound a privileged ownership pass before changing any file ownership."""
    checked_path(workspace, require=True)
    pending = [workspace]
    inventory = []
    while pending:
        directory = pending.pop()
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode):
            fail("Workspace ownership root is not a directory.")
        with os.scandir(directory) as entries:
            for entry in entries:
                if len(inventory) >= MAX_FILES:
                    fail("Workspace ownership inventory exceeds the file-count limit; retain the guest.")
                path = Path(entry.path)
                info = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(info.st_mode):
                    pending.append(path)
                elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                    fail("Workspace ownership refuses links or nonregular files; retain the guest.")
                inventory.append(path)
    return [workspace, *inventory]


def create_task_identity() -> None:
    import pwd
    try:
        pwd.getpwnam("ezvm-task")
    except KeyError:
        pass
    else:
        fail("Reserved task UID already exists in this base; use a clean prepared base.")
    result = subprocess.run(
        ["/usr/bin/sudo", "-n", "--", "/usr/sbin/useradd", "--system",
         "--user-group", "--no-create-home", "--home-dir", "/nonexistent",
         "--shell", "/usr/sbin/nologin", "--password", "!", "ezvm-task"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, timeout=15, check=False)
    if result.returncode != 0:
        fail("Could not create the dedicated locked guest task UID.")
    task = pwd.getpwnam("ezvm-task")
    controller = pwd.getpwnam("coder")
    if task.pw_uid in (0, controller.pw_uid) or task.pw_gid == controller.pw_gid:
        fail("Dedicated task UID/group is not separate from the controller.")


def change_workspace_owner(run_id: str, target: str) -> dict:
    import pwd
    if os.geteuid() != 0 or target not in ("task", "controller"):
        fail("Workspace ownership requires the fixed privileged helper operation.")
    controller = pwd.getpwnam("coder")
    task = pwd.getpwnam("ezvm-task")
    if task.pw_uid in (0, controller.pw_uid) or task.pw_gid == controller.pw_gid:
        fail("Task ownership identity is not separate from the controller.")
    directory = job_root(run_id, Path(controller.pw_dir) / ".local/state/ezvm-workstation")
    job = validate_job(read_json(directory / "job.json"))
    if job["runId"] != run_id:
        fail("Ownership job identity mismatch.")
    verify_identity(job)
    if not service_status(run_id)["cleanupVerified"]:
        fail("Workspace ownership is held while task descendants may be active.")
    inventory = workspace_inventory(directory / "workspace")
    owner = task if target == "task" else controller
    for path in inventory:
        os.chown(path, owner.pw_uid, owner.pw_gid, follow_symlinks=False)
    return {"schemaVersion": 1, "runId": run_id, "state": "ownership-" + target}


def transfer_workspace_owner(run_id: str, target: str) -> None:
    result = subprocess.run(
        ["/usr/bin/sudo", "-n", "--", sys.executable, str(Path(__file__).resolve()),
         "ownership", run_id, target], stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False)
    if result.returncode != 0:
        fail("Bounded workspace ownership transfer failed; retain the VM for inspection.")


def systemd_command(job: dict, directory: Path) -> list[str]:
    workspace = "/workspace"
    limits = job["limits"]
    properties = [
        "User=ezvm-task", "Group=ezvm-task", "WorkingDirectory=" + str(Path(workspace) / job["workingDirectory"]),
        "RuntimeMaxSec=" + str(limits["wallSeconds"]), "TimeoutStartSec=10", "TimeoutStopSec=5", "KillMode=control-group", "SendSIGKILL=yes",
        "MemoryMax=" + str(limits["memoryMiB"]) + "M", "MemorySwapMax=0", "TasksMax=" + str(limits["processes"]),
        "CPUQuota=" + str(limits["cpuPercent"]) + "%", "LimitFSIZE=" + str(limits["fileBytes"]), "LimitCORE=0",
        "NoNewPrivileges=yes", "CapabilityBoundingSet=", "AmbientCapabilities=", "ProtectSystem=strict",
        "ProtectHome=yes", "ProtectProc=invisible", "BindPaths=" + str(directory / "workspace") + ":" + workspace,
        "ReadWritePaths=" + workspace, "PrivateTmp=yes", "PrivateDevices=yes",
        "ProtectKernelTunables=yes", "ProtectKernelModules=yes", "ProtectKernelLogs=yes", "ProtectControlGroups=yes",
        "ProtectHostname=yes", "RestrictSUIDSGID=yes", "RestrictRealtime=yes", "RestrictNamespaces=yes", "LockPersonality=yes",
        "InaccessiblePaths=-/home/coder/.ssh -/home/coder/.config -/run/dbus/system_bus_socket -/run/systemd/private -/run/user",
        "SystemCallFilter=~@mount @reboot @swap @raw-io @debug", "UMask=0077",
        "Environment=HOME=" + workspace + " PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8",
        "PrivateNetwork=" + ("yes" if job["networkPolicy"] == "offline" else "no"),
    ]
    command = ["/usr/bin/sudo", "-n", "--", "/usr/bin/systemd-run", "--unit=" + unit_name(job["runId"]), "--description=EZVM explicit workstation task", "--service-type=exec", "--expand-environment=no", "--no-ask-password", "--wait", "--pipe", "--quiet"]
    for prop in properties:
        command.extend(["--property", prop])
    return [*command, "--", *job["argv"]]


def service_status(run_id: str) -> dict:
    process = subprocess.run(["/usr/bin/systemctl", "show", unit_name(run_id), "--property=LoadState,ActiveState,SubState,Result,ExecMainCode,ExecMainStatus"], stdin=subprocess.DEVNULL, capture_output=True, timeout=8, check=False)
    if len(process.stdout) > 4096 or len(process.stderr) > 4096 or process.returncode not in (0, 1, 4):
        fail("Unable to inspect the exact task service.")
    values = dict(line.split("=", 1) for line in process.stdout.decode("utf-8", "strict").splitlines() if "=" in line)
    if values.get("LoadState") == "not-found":
        values["ActiveState"] = "inactive"
    if values.get("ActiveState") not in ("inactive", "failed", "active", "activating", "deactivating"):
        fail("Task service state is unknown.")
    cgroup = Path("/sys/fs/cgroup/system.slice") / unit_name(run_id) / "cgroup.events"
    populated = False
    if cgroup.exists():
        populated = "populated 1" in cgroup.read_text(encoding="ascii")
    values["cleanupVerified"] = values["ActiveState"] in ("inactive", "failed") and not populated
    return values


def stop_service(run_id: str) -> None:
    result = subprocess.run(["/usr/bin/sudo", "-n", "--", "/usr/bin/systemctl", "stop", unit_name(run_id)], stdin=subprocess.DEVNULL, capture_output=True, timeout=12, check=False)
    if result.returncode != 0:
        fail("Stopping the exact task service failed; retain the VM for reconciliation.")


def capture_bounded(command: list[str], directory: Path, maximum: int, deadline_seconds: int, stop) -> tuple[int, bool, float]:
    started = time.monotonic()
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, close_fds=True)
    exceeded = False
    total = 0
    stopped = False
    selector = selectors.DefaultSelector()
    files = []
    try:
        for pipe, name in ((process.stdout, "stdout.txt"), (process.stderr, "stderr.txt")):
            fd = os.open(directory / name, os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o600)
            output = os.fdopen(fd, "wb")
            files.append(output)
            selector.register(pipe, selectors.EVENT_READ, output)
        while selector.get_map():
            elapsed = time.monotonic() - started
            if elapsed > deadline_seconds and not stopped:
                stop()
                stopped = True
            if elapsed > deadline_seconds + 15:
                fail("Task supervisor could not confirm closed output pipes after the hard deadline.")
            for key, _ in selector.select(timeout=0.1):
                chunk = os.read(key.fileobj.fileno(), 65536)
                if not chunk:
                    selector.unregister(key.fileobj)
                    key.fileobj.close()
                    continue
                available = max(0, maximum - total)
                key.data.write(chunk[:available])
                total += min(available, len(chunk))
                if len(chunk) > available:
                    exceeded = True
                    if not stopped:
                        stop()
                        stopped = True
        return process.wait(timeout=5), exceeded, time.monotonic() - started
    finally:
        selector.close()
        for output in files:
            output.close()
        if process.poll() is None:
            # This kills only the local transport. The service remains bounded
            # by systemd even if the SSH controller itself disappears.
            process.kill()
            process.wait(timeout=5)
        for pipe in (process.stdout, process.stderr):
            if pipe is not None and not pipe.closed:
                pipe.close()


def collect(job: dict, directory: Path, receipt: dict) -> dict:
    output = directory / "artifacts.zip"
    temporary = directory / "artifacts.partial.zip"
    if output.exists() or temporary.exists():
        fail("Artifact publication already exists; inspect instead of overwriting it.")
    items = []
    errors = []
    total = 0
    with zipfile.ZipFile(temporary, "x", compression=zipfile.ZIP_STORED) as archive:
        for name in job["artifacts"]:
            try:
                source = checked_path(directory / "workspace" / name, require=True)
                with safe_open(source) as stream:
                    info = os.fstat(stream.fileno())
                    if total + info.st_size > job["limits"]["artifactBytes"] or info.st_size > job["limits"]["fileBytes"]:
                        fail("Requested artifact exceeds the byte limit.")
                    payload = stream.read(info.st_size + 1)
                    if len(payload) != info.st_size or os.fstat(stream.fileno()).st_mtime_ns != info.st_mtime_ns:
                        fail("Artifact changed while being read.")
                    # Validate before opening its ZIP entry: refused data must
                    # not leave a partial, undeclared entry in a valid bundle.
                    archive.writestr("files/" + name, payload)
                    total += info.st_size
                    items.append({"path": name, "bytes": info.st_size, "sha256": hashlib.sha256(payload).hexdigest()})
            except (OSError, ValueError):
                errors.append(name)
        receipt["artifactFiles"] = items
        receipt["artifactErrors"] = errors
        if errors and receipt["outcome"] == "succeeded":
            receipt["outcome"] = "artifact-failed"
        log_total = 0
        for name in ("stdout.txt", "stderr.txt"):
            path = directory / name
            raw = b""
            if path.exists():
                with safe_open(path) as stream:
                    raw = stream.read(job["limits"]["outputBytes"] + 1)
            log_total += len(raw)
            if log_total > job["limits"]["outputBytes"]:
                fail("Captured task output exceeds its shared byte bound.")
            archive.writestr(name, raw)
        archive.writestr("receipt.json", canonical_json(receipt))
    os.chmod(temporary, 0o600)
    os.rename(temporary, output)
    packet = {"schemaVersion": 1, "runId": job["runId"], "state": "finished", "receipt": receipt, "archiveBytes": output.stat().st_size, "archiveSha256": digest(output)}
    write_json_new(directory / "result.json", packet)
    return packet


def require_systemd() -> None:
    if not Path("/run/systemd/system").is_dir() or not Path("/sys/fs/cgroup/cgroup.controllers").is_file():
        fail("A booted systemd guest with cgroup v2 is required; there is no unbounded fallback.")
    controllers = Path("/sys/fs/cgroup/cgroup.controllers").read_text(encoding="ascii").split()
    if not {"memory", "pids", "cpu"}.issubset(controllers):
        fail("Required guest cgroup memory/process/CPU controllers are unavailable.")


def execute(run_id: str) -> dict:
    directory = job_root(run_id)
    job = validate_job(read_json(directory / "job.json"))
    verify_identity(job)
    if (directory / "result.json").exists():
        return read_json(directory / "result.json")
    require_systemd()
    if (directory / "started.json").exists():
        fail("Job dispatch was already recorded. Use recover; never dispatch it again.")
    create_task_identity()
    transfer_workspace_owner(run_id, "task")
    write_json_new(directory / "started.json", {"schemaVersion": 1, "runId": run_id, "jobSha256": digest(directory / "job.json"), "startedUnixSeconds": time.time(), "unit": unit_name(run_id)})
    code, exceeded, elapsed = capture_bounded(systemd_command(job, directory), directory, job["limits"]["outputBytes"], job["limits"]["wallSeconds"] + 15, lambda: stop_service(run_id))
    state = service_status(run_id)
    if not state["cleanupVerified"]:
        stop_service(run_id)
        state = service_status(run_id)
    if not state["cleanupVerified"]:
        fail("Task descendants may still be active; artifact collection is held.")
    transfer_workspace_owner(run_id, "controller")
    receipt = {"schemaVersion": 1, "runId": run_id, "instanceName": job["instanceName"], "cloudInstanceId": job["cloudInstanceId"], "sourceCommit": job["sourceCommit"], "inputSha256": job["inputSha256"], "jobSha256": digest(directory / "job.json"), "outcome": "succeeded" if code == 0 and not exceeded else "failed", "exitCode": code, "elapsedSeconds": round(elapsed, 3), "outputLimitExceeded": exceeded, "cleanupVerified": True, "service": state, "networkPolicy": job["networkPolicy"]}
    return collect(job, directory, receipt)


def recover(run_id: str) -> dict:
    directory = job_root(run_id)
    job = validate_job(read_json(directory / "job.json"))
    verify_identity(job)
    if (directory / "result.json").exists():
        return read_json(directory / "result.json")
    if not (directory / "started.json").exists():
        return {"schemaVersion": 1, "runId": run_id, "state": "not-dispatched", "redispatchAllowed": False}
    require_systemd()
    state = service_status(run_id)
    if not state["cleanupVerified"]:
        return {"schemaVersion": 1, "runId": run_id, "state": "running-or-stopping", "redispatchAllowed": False, "service": state}
    transfer_workspace_owner(run_id, "controller")
    # Losing the supervisor result is indeterminate even if the service exited.
    receipt = {"schemaVersion": 1, "runId": run_id, "instanceName": job["instanceName"], "cloudInstanceId": job["cloudInstanceId"], "sourceCommit": job["sourceCommit"], "inputSha256": job["inputSha256"], "jobSha256": digest(directory / "job.json"), "outcome": "indeterminate", "exitCode": 125, "elapsedSeconds": None, "outputLimitExceeded": None, "cleanupVerified": True, "service": state, "networkPolicy": job["networkPolicy"]}
    return collect(job, directory, receipt)


def emit(run_id: str) -> None:
    directory = job_root(run_id)
    job = validate_job(read_json(directory / "job.json"))
    verify_identity(job)
    packet = read_json(directory / "result.json")
    archive = directory / "artifacts.zip"
    if packet.get("runId") != run_id or archive.stat().st_size != packet.get("archiveBytes") or digest(archive) != packet.get("archiveSha256"):
        fail("Artifact publication no longer matches its receipt.")
    with safe_open(archive) as source:
        while block := source.read(65536):
            sys.stdout.buffer.write(block)
    sys.stdout.buffer.flush()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="operation", required=True)
    preparation = sub.add_parser("prepare")
    preparation.add_argument("input", type=Path)
    preparation.add_argument("job", type=Path)
    for operation in ("run", "recover", "emit"):
        sub.add_parser(operation).add_argument("run_id")
    ownership = sub.add_parser("ownership")
    ownership.add_argument("run_id")
    ownership.add_argument("target", choices=("task", "controller"))
    args = parser.parse_args(argv)
    os.umask(0o077)
    try:
        if args.operation == "prepare":
            result = prepare(args.input, args.job)
        elif args.operation == "run":
            result = execute(args.run_id)
        elif args.operation == "recover":
            result = recover(args.run_id)
        elif args.operation == "ownership":
            result = change_workspace_owner(args.run_id, args.target)
        else:
            emit(args.run_id)
            return 0
        sys.stdout.buffer.write(canonical_json(result))
        return 0
    except Exception as error:
        sys.stderr.write("EZVM workstation operation refused: " + str(error)[:512] + "\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
