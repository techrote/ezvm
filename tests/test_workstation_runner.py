"""Guest helper controls; fixture supervision is not systemd/WHPX acceptance."""
from copy import deepcopy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import stat
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

SOURCE = Path(__file__).resolve().parents[1] / "guest" / "workstation_runner.py"
SPEC = importlib.util.spec_from_file_location("workstation_runner", SOURCE)
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)


class WorkstationRunnerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="ezvm workstation controls ")
        self.root = Path(self.temporary.name)
        self.identity = self.root / "identity.json"
        self.identity.write_text(json.dumps({"schemaVersion": 2, "instanceName": "task-fixture", "cloudInstanceId": "ezvm-task-fixture-0123456789ab"}), encoding="utf-8")
        self.archive = self.root / "input.zip"
        with zipfile.ZipFile(self.archive, "w") as archive:
            archive.writestr("project/main.py", "print('snapshot')\n")
        self.job = {
            "schemaVersion": 1, "runId": "1" * 32, "instanceName": "task-fixture", "cloudInstanceId": "ezvm-task-fixture-0123456789ab",
            "sourceCommit": "a" * 40, "inputSha256": hashlib.sha256(self.archive.read_bytes()).hexdigest(), "inputArchiveBytes": self.archive.stat().st_size,
            "argv": ["python3", "project/main.py"], "workingDirectory": ".", "networkPolicy": "offline",
            "limits": {"wallSeconds": 5, "memoryMiB": 256, "processes": 16, "outputBytes": 4096, "inputBytes": 65536, "artifactBytes": 8192, "fileBytes": 4096, "cpuPercent": 100},
            "artifacts": ["result.txt"],
        }
        self.job_file = self.root / "job.json"

    def tearDown(self):
        self.temporary.cleanup()

    def prepare(self):
        self.job_file.write_text(json.dumps(self.job, indent=2), encoding="utf-8")
        return runner.prepare(self.archive, self.job_file, root=self.root / "jobs", identity_path=self.identity)

    def replace_archive(self, entries):
        with zipfile.ZipFile(self.archive, "w") as archive:
            for entry, data in entries:
                archive.writestr(entry, data)
        self.job["inputSha256"] = runner.digest(self.archive)
        self.job["inputArchiveBytes"] = self.archive.stat().st_size

    def test_preparation_binds_identity_and_canonical_job(self):
        prepared = self.prepare()
        directory = self.root / "jobs" / self.job["runId"]
        self.assertEqual(prepared["jobSha256"], runner.digest(directory / "job.json"))
        self.assertEqual((directory / "workspace/project/main.py").read_text(), "print('snapshot')\n")
        self.assertEqual(json.loads((directory / "job.json").read_text()), self.job)

    def test_duplicate_prepare_cannot_replace_workspace(self):
        self.prepare()
        original = self.root / "jobs" / self.job["runId"] / "workspace/project/main.py"
        original.write_text("valuable changes", encoding="utf-8")
        with self.assertRaises(FileExistsError):
            self.prepare()
        self.assertEqual(original.read_text(), "valuable changes")

    def test_identity_mismatch_refuses_before_workspace(self):
        self.job["cloudInstanceId"] = "ezvm-task-fixture-ffffffffffff"
        with self.assertRaisesRegex(ValueError, "identity changed"):
            self.prepare()
        self.assertFalse((self.root / "jobs").exists())

    def test_dotted_and_long_instance_names_match_host_contract(self):
        for name in ("agent.one", "a" * 64):
            candidate = deepcopy(self.job)
            candidate["instanceName"] = name
            candidate["cloudInstanceId"] = "ezvm-" + name.lower() + "-0123456789ab"
            self.assertEqual(runner.validate_job(candidate), candidate)
        for name in ("NUL", "con.txt", "agent.", "a" * 65):
            candidate = deepcopy(self.job)
            candidate["instanceName"] = name
            candidate["cloudInstanceId"] = "ezvm-" + name.lower() + "-0123456789ab"
            with self.assertRaises(ValueError):
                runner.validate_job(candidate)

    @unittest.skipIf(os.name == "nt", "FIFO requires Linux guest filesystem")
    def test_fifo_artifact_refused_without_blocking(self):
        directory = self.make_collectable()
        os.mkfifo(directory / "workspace/result.txt")
        receipt = {"schemaVersion": 1, "runId": self.job["runId"], "outcome": "succeeded"}
        def expired(signum, frame):
            raise TimeoutError("FIFO collection blocked")
        previous = signal.signal(signal.SIGALRM, expired)
        signal.alarm(2)
        try:
            runner.collect(self.job, directory, receipt)
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, previous)
        self.assertEqual(receipt["outcome"], "artifact-failed")
        self.assertEqual(receipt["artifactFiles"], [])

    def test_digest_mismatch_refuses_before_workspace(self):
        self.job["inputSha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            self.prepare()
        self.assertFalse((self.root / "jobs").exists())

    def test_unknown_field_boolean_limits_and_implicit_network_refused(self):
        for mutation in (lambda j: j.update(ignored=True), lambda j: j["limits"].update(processes=True), lambda j: j.update(networkPolicy="auto"), lambda j: j.update(schemaVersion=True)):
            candidate = deepcopy(self.job)
            mutation(candidate)
            with self.assertRaises(ValueError):
                runner.validate_job(candidate)

    def test_nonportable_relative_paths_refused(self):
        for name in ("../outside", "/absolute", "a\\b", "a/../b", "CON.txt", "a:b", ".git/config", "a/.Git/hooks/x", "a//b", "a./b", "a\nfile", "a/", "a/?"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                runner.relative_name(name)

    def test_zip_traversal_cannot_escape(self):
        self.replace_archive([("../../escaped", "bad")])
        with self.assertRaises(ValueError):
            self.prepare()
        self.assertFalse((self.root / "escaped").exists())

    def test_zip_symlink_refused(self):
        entry = zipfile.ZipInfo("redirect")
        entry.create_system = 3
        entry.external_attr = (stat.S_IFLNK | 0o777) << 16
        self.replace_archive([(entry, "/etc/passwd")])
        with self.assertRaisesRegex(ValueError, "link"):
            self.prepare()

    def test_zip_case_collision_refused(self):
        self.replace_archive([("Main.py", "one"), ("main.py", "two")])
        with self.assertRaisesRegex(ValueError, "colliding"):
            self.prepare()

    def test_zip_file_directory_conflict_refused(self):
        self.replace_archive([("a", "file"), ("a/b", "child")])
        with self.assertRaisesRegex(ValueError, "collision"):
            self.prepare()

    def test_zip_expansion_cap_refused(self):
        with zipfile.ZipFile(self.archive, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("large", b"a" * 100000)
        self.job["inputSha256"] = runner.digest(self.archive)
        self.job["inputArchiveBytes"] = self.archive.stat().st_size
        with self.assertRaisesRegex(ValueError, "byte limit"):
            self.prepare()

    def test_cwd_must_exist_and_be_directory(self):
        self.job["workingDirectory"] = "project/main.py"
        with self.assertRaisesRegex(ValueError, "working directory"):
            self.prepare()

    def test_systemd_contract_has_cgroup_deadline_no_privilege_and_literal_argv(self):
        self.job["argv"] = ["python3", "-c", "print('$HOME %n ; $(touch nope)')", "", "quote'\"\\"]
        command = runner.systemd_command(self.job, Path("/home/coder/.local/state/ezvm-workstation") / self.job["runId"])
        self.assertEqual(command[-len(self.job["argv"]):], self.job["argv"])
        for expected in ("--expand-environment=no", "--no-ask-password", "RuntimeMaxSec=5", "KillMode=control-group", "SendSIGKILL=yes", "NoNewPrivileges=yes", "MemoryMax=256M", "TasksMax=16", "PrivateNetwork=yes", "User=ezvm-task", "Group=ezvm-task", "ProtectHome=yes", "ProtectProc=invisible"):
            self.assertIn(expected, command)
        self.assertNotIn("--scope", command)
        self.job["networkPolicy"] = "nat"
        self.assertIn("PrivateNetwork=no", runner.systemd_command(self.job, self.root))

    def test_workspace_ownership_inventory_is_bounded_before_mutation(self):
        workspace = self.root / "workspace"
        workspace.mkdir()
        for index in range(4):
            (workspace / str(index)).write_text("small", encoding="utf-8")
        with mock.patch.object(runner, "MAX_FILES", 3):
            with self.assertRaisesRegex(ValueError, "file-count limit"):
                runner.workspace_inventory(workspace)

    @unittest.skipIf(os.name == "nt", "Linux task link ownership")
    def test_workspace_ownership_refuses_links_and_fifo(self):
        for kind in ("symlink", "fifo", "hardlink"):
            workspace = self.root / kind
            workspace.mkdir()
            candidate = workspace / "unsafe"
            if kind == "symlink":
                candidate.symlink_to(self.identity)
            elif kind == "fifo":
                os.mkfifo(candidate)
            else:
                os.link(self.identity, candidate)
            with self.assertRaisesRegex(ValueError, "links or nonregular"):
                runner.workspace_inventory(workspace)

    def test_no_systemd_has_no_unbounded_fallback(self):
        with mock.patch.object(runner.Path, "is_dir", return_value=False):
            with self.assertRaisesRegex(ValueError, "no unbounded fallback"):
                runner.require_systemd()

    def make_collectable(self):
        self.prepare()
        directory = self.root / "jobs" / self.job["runId"]
        (directory / "stdout.txt").write_bytes(b"ok\n")
        (directory / "stderr.txt").write_bytes(b"")
        return directory

    def test_artifact_hashes_and_receipt_round_trip(self):
        directory = self.make_collectable()
        (directory / "workspace/result.txt").write_bytes(b"artifact bytes")
        receipt = {"schemaVersion": 1, "runId": self.job["runId"], "outcome": "succeeded"}
        packet = runner.collect(self.job, directory, receipt)
        self.assertEqual(packet["archiveSha256"], runner.digest(directory / "artifacts.zip"))
        self.assertEqual(receipt["artifactFiles"][0]["sha256"], hashlib.sha256(b"artifact bytes").hexdigest())
        with zipfile.ZipFile(directory / "artifacts.zip") as archive:
            self.assertEqual(set(archive.namelist()), {"files/result.txt", "stdout.txt", "stderr.txt", "receipt.json"})
            self.assertEqual(json.loads(archive.read("receipt.json")), receipt)

    def test_oversized_artifact_fails_without_phantom_entries(self):
        directory = self.make_collectable()
        (directory / "workspace/result.txt").write_bytes(b"x" * 5000)
        receipt = {"schemaVersion": 1, "runId": self.job["runId"], "outcome": "succeeded"}
        runner.collect(self.job, directory, receipt)
        self.assertEqual(receipt["outcome"], "artifact-failed")
        self.assertEqual(receipt["artifactFiles"], [])
        self.assertEqual(receipt["artifactErrors"], ["result.txt"])
        with zipfile.ZipFile(directory / "artifacts.zip") as archive:
            self.assertNotIn("files/result.txt", archive.namelist())

    def test_missing_artifact_fails_but_keeps_diagnostics(self):
        directory = self.make_collectable()
        receipt = {"schemaVersion": 1, "runId": self.job["runId"], "outcome": "succeeded"}
        runner.collect(self.job, directory, receipt)
        self.assertEqual(receipt["outcome"], "artifact-failed")
        with zipfile.ZipFile(directory / "artifacts.zip") as archive:
            self.assertEqual(archive.read("stdout.txt"), b"ok\n")

    @unittest.skipIf(os.name == "nt", "Linux guest link semantics; host path controls run in PowerShell")
    def test_link_artifact_refused(self):
        directory = self.make_collectable()
        (directory / "workspace/result.txt").symlink_to(self.identity)
        receipt = {"schemaVersion": 1, "runId": self.job["runId"], "outcome": "succeeded"}
        runner.collect(self.job, directory, receipt)
        self.assertEqual(receipt["outcome"], "artifact-failed")
        self.assertEqual(receipt["artifactFiles"], [])

    @unittest.skipIf(os.name == "nt", "Linux guest pipe selector; Windows host transport controls run in PowerShell")
    def test_actual_output_drain_has_shared_cap_and_one_stop(self):
        pidfile = self.root / "pid.txt"
        command = [sys.executable, "-c", "import os,sys,pathlib,time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); sys.stdout.write('a'*20000);sys.stdout.flush();sys.stderr.write('b'*20000);sys.stderr.flush();time.sleep(10)", str(pidfile)]
        stopped = []

        def stop():
            stopped.append(True)
            try:
                os.kill(int(pidfile.read_text()), signal.SIGTERM)
            except ProcessLookupError:
                pass

        code, exceeded, elapsed = runner.capture_bounded(command, self.root, 4096, 3, stop)
        self.assertTrue(exceeded)
        self.assertNotEqual(code, 0)
        self.assertEqual(len(stopped), 1)
        self.assertLess(elapsed, 5)
        self.assertLessEqual((self.root / "stdout.txt").stat().st_size + (self.root / "stderr.txt").stat().st_size, 4096)

    @unittest.skipIf(os.name == "nt", "Linux guest pipe selector; Windows host transport controls run in PowerShell")
    def test_actual_supervisor_timeout_invokes_owned_stop(self):
        pidfile = self.root / "pid.txt"
        command = [sys.executable, "-c", "import os,sys,pathlib,time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)", str(pidfile)]
        stopped = []

        def stop():
            stopped.append(True)
            os.kill(int(pidfile.read_text()), signal.SIGTERM)

        code, exceeded, elapsed = runner.capture_bounded(command, self.root, 4096, 1, stop)
        self.assertEqual(len(stopped), 1)
        self.assertFalse(exceeded)
        self.assertNotEqual(code, 0)
        self.assertLess(elapsed, 3)

    def test_recorded_dispatch_is_never_replayed(self):
        self.prepare()
        directory = self.root / "jobs" / self.job["runId"]
        runner.write_json_new(directory / "started.json", {"schemaVersion": 1, "runId": self.job["runId"]})
        with mock.patch.object(runner, "job_root", return_value=directory), mock.patch.object(runner, "verify_identity"), mock.patch.object(runner, "require_systemd"), mock.patch.object(runner, "capture_bounded") as execute:
            with self.assertRaisesRegex(ValueError, "never dispatch"):
                runner.execute(self.job["runId"])
            execute.assert_not_called()

    def test_recovery_does_not_turn_lost_result_into_success(self):
        directory = self.make_collectable()
        (directory / "workspace/result.txt").write_bytes(b"partial work")
        runner.write_json_new(directory / "started.json", {"schemaVersion": 1, "runId": self.job["runId"]})
        with mock.patch.object(runner, "job_root", return_value=directory), mock.patch.object(runner, "verify_identity"), mock.patch.object(runner, "require_systemd"), mock.patch.object(runner, "service_status", return_value={"cleanupVerified": True, "ActiveState": "inactive"}), mock.patch.object(runner, "transfer_workspace_owner") as ownership, mock.patch.object(runner, "capture_bounded") as execute:
            packet = runner.recover(self.job["runId"])
            self.assertEqual(packet["receipt"]["outcome"], "indeterminate")
            self.assertEqual(packet["receipt"]["exitCode"], 125)
            ownership.assert_called_once_with(self.job["runId"], "controller")
            execute.assert_not_called()

    def test_active_recovery_does_not_collect_or_redispatch(self):
        directory = self.make_collectable()
        runner.write_json_new(directory / "started.json", {"schemaVersion": 1, "runId": self.job["runId"]})
        with mock.patch.object(runner, "job_root", return_value=directory), mock.patch.object(runner, "verify_identity"), mock.patch.object(runner, "require_systemd"), mock.patch.object(runner, "service_status", return_value={"cleanupVerified": False, "ActiveState": "active"}), mock.patch.object(runner, "collect") as collect:
            packet = runner.recover(self.job["runId"])
            self.assertFalse(packet["redispatchAllowed"])
            self.assertEqual(packet["state"], "running-or-stopping")
            collect.assert_not_called()


if __name__ == "__main__":
    unittest.main()
