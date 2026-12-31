"""Offline checks for the interruption runner. No OpenSSH server or signal delivery."""
from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import tempfile
import unittest
from unittest.mock import Mock, patch
import uuid

import avalanche_fixtures as fixtures
import avalanche_interruption as probe


def identifier():
    return str(uuid.uuid4()).upper()


class InterruptionControlTests(unittest.TestCase):
    def test_review_needs_an_explicit_upload_direction(self):
        for flags in ([], ["--direction", "download"]):
            argv = ["probe", "--arm", "a=/test", "--output", "unused", "--review-upload", *flags]
            with patch.object(probe.sys, "argv", argv), patch.object(probe.sys, "stderr"), \
                    patch.object(probe, "arm") as arm, self.assertRaises(SystemExit) as stopped:
                probe.main()
            self.assertEqual(stopped.exception.code, 2)
            arm.assert_not_called()

    def test_strict_control_failure_is_written_unverified_and_exits_nonzero(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "evidence.jsonl"
            argv = ["probe", "--arm", "a=/test", "--output", str(output), "--direction", "upload", "--fault", "crash"]
            result = dict(errors=["strict retry cannot resolve upload intents"], final=dict(strictRefusal=dict(reported=True)))
            with patch.object(probe.sys, "argv", argv), patch.object(probe.sys, "stdout"), \
                    patch.object(probe, "arm", return_value=(Path("/test/bundle"), {})), \
                    patch.object(probe, "check_receipt"), patch.object(probe, "runner_digest", return_value="runner"), \
                    patch.object(probe, "launch", return_value=result) as launch, self.assertRaises(SystemExit) as stopped:
                probe.main()
            self.assertEqual(stopped.exception.code, 1)
            self.assertNotIn("reviewUpload", launch.call_args.args[0])
            row = json.loads(output.read_text())
            self.assertTrue(row["final"]["strictRefusal"]["reported"])
            self.assertFalse(row["verified"])

    def test_only_the_child_can_report_a_measured_midpoint(self):
        event = f"{probe.PREFIX}51 CUT {identifier()} "
        for count in (5000, 9999):
            self.assertEqual(probe.parse_event(event + str(count), 51)["completedFiles"], count)
        for count, child in ((4999, 51), (10000, 51), (5000, 12)):
            with self.subTest(count=count, child=child), self.assertRaises(ValueError):
                probe.parse_event(event + str(count), child)

    def test_only_the_designated_child_is_interrupted(self):
        for fault in probe.FAULTS:
            with self.subTest(fault=fault):
                job = identifier()
                config = dict(direction="upload", fault=fault, timeout=5, reviewUpload=True)
                proxy = Mock()
                proxy.poll.return_value = None
                proxy.wait.return_value = -signal.SIGKILL
                output = [f"{probe.PREFIX}51 CUT {job} 5001"]
                if fault == "disconnect":
                    output.extend([f"{probe.PREFIX}51 DRAINED {job} 5010", "testFolderRecovery passed (2 seconds)"])
                with patch.object(probe, "check_receipt", return_value=Path("arm")), \
                        patch.object(probe.bench, "output", return_value="xctest"), \
                        patch.object(probe, "lines", return_value=output), patch.object(probe.subprocess, "Popen") as launch:
                    test = launch.return_value.__enter__.return_value
                    test.pid = 51
                    test.wait.return_value = -signal.SIGKILL if fault == "crash" else 0
                    test.poll.side_effect = [None, -signal.SIGKILL] if fault == "crash" else [0]
                    self.assertEqual(probe.run_phase(config, (proxy, 4567, None), {}), job)
                    env = launch.call_args.kwargs["env"]
                    self.assertNotIn("reviewUpload", json.loads(env["REMOTEFILES_AVALANCHE_INTERRUPTION"]))
                if fault == "crash":
                    test.kill.assert_called_once_with()
                    proxy.kill.assert_not_called()
                    test.stdin.write.assert_not_called()
                else:
                    proxy.kill.assert_called_once_with()
                    test.kill.assert_not_called()
                    test.stdin.write.assert_called_once_with(b"\x01")

    def test_only_a_review_retry_receives_the_nonempty_intents_and_reports_them_before_progress(self):
        job, member = identifier(), identifier()
        entry = dict(id=member, path="東京 notes.bin", temporaryPath=f".rf-upload-{member.lower()}.part", size=1024,
                     canAcceptFinal=True)
        private = dict(entry, canAcceptFinal=False)
        for enabled, publishing, writing in ((True, [entry], []), (True, [], [private]), (True, [], []),
                                              (False, [entry], []), (False, [], [private])):
            intents = publishing + writing
            config = dict(direction="upload", fault="crash", timeout=5, reviewUpload=enabled)
            record = dict(interrupted=dict(job=dict(id=job, awaitingConfirmation=0), publishing=publishing, writing=writing))
            output = [f"{probe.PREFIX}51 RESUMED {job} 5001 {5001 * 1024}",
                      f"{probe.PREFIX}51 DRAINED {job} 10000", "testFolderRecovery passed (2 seconds)"]
            if enabled and intents:
                maximum = 1025 if writing else 2050
                output.insert(0, f"{probe.PREFIX}51 REVIEW {job} {maximum} {json.dumps(intents, ensure_ascii=False)}")
            with patch.object(probe, "check_receipt", return_value=Path("arm")), \
                    patch.object(probe.bench, "output", return_value="xctest"), \
                    patch.object(probe, "lines", return_value=output), patch.object(probe.subprocess, "Popen") as launch:
                test = launch.return_value.__enter__.return_value
                test.pid = 51
                test.wait.return_value = test.poll.return_value = 0
                probe.run_phase(config, (Mock(), 4567, None), record, job)
            request = json.loads(launch.call_args.kwargs["env"]["REMOTEFILES_AVALANCHE_INTERRUPTION"])
            self.assertEqual(record["retry"]["events"][0]["event"], "RESUMED")
            if enabled and intents:
                self.assertEqual(request["reviewUpload"], intents)
                self.assertEqual(record["retry"]["review"]["entries"], intents)
            else:
                self.assertNotIn("reviewUpload", request)
                self.assertNotIn("review", record["retry"])

    def test_review_bound_is_shared_and_permissions_are_booleans(self):
        with self.assertRaisesRegex(ValueError, "Oversized combined"):
            probe.unresolved(dict(writing=[{}] * 81, publishing=[{}] * 80))
        invalid = json.dumps([dict(canAcceptFinal=0, size=1024)])
        with self.assertRaisesRegex(ValueError, "Malformed review"):
            probe.parse_event(f"{probe.PREFIX}51 REVIEW {identifier()} 1024 {invalid}", 51)


class InterruptionEvidenceTests(unittest.TestCase):
    """Small independent saved queues with the same paths, types and lag as the product."""

    def prepare(self, direction, fault, files=2):
        count = patch.object(probe, "COUNT", files)
        count.start()
        self.addCleanup(count.stop)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        tree = self.root / "files/avalanche"
        self.output = tree / "output"
        self.output.mkdir(parents=True)
        self.source = tree / "source"
        fixtures.generate(self.source, files, str(probe.SIZE), "wide")
        self.expected = fixtures.manifest(self.source)
        self.first, self.second, *self.extra = sorted(self.expected)
        self.ids = {name: identifier() for name in self.expected}
        job_id, root_id, self.member_id = identifier(), identifier(), self.ids[self.first]
        self.queue = self.root / "client/queue"
        job_dir = self.queue / job_id
        self.partials = job_dir / "Partials"
        self.partials.mkdir(parents=True)
        self.database = job_dir / "Ledger/members.sqlite"
        self.database.parent.mkdir()
        self.local = job_dir / "Contents/source"
        self.local.parent.mkdir()
        self.destination = self.output / "source" if direction == "upload" else self.local
        self.destination.mkdir()
        if direction == "upload":
            shutil.copytree(self.source, self.local)
        for name in ("trust.json", "metadata.json"):
            (self.queue.parent / name).write_text("{}")
        self.copy_member(self.first)
        self.marker = self.destination / f".rf-upload-{root_id.lower()}.part.folder"
        if direction == "upload":
            self.marker.mkdir()
        self.sql("CREATE TABLE members(path TEXT, id TEXT, kind TEXT, state TEXT, size TEXT, bytes TEXT, problem TEXT,"
                 " modified REAL, versionSize TEXT, versionDate REAL)")
        self.sql("INSERT INTO members VALUES('',?,'directory','complete',NULL,'0',NULL,NULL,NULL,NULL)", (root_id,))
        for name, member in self.ids.items():
            state, size = ("complete", str(probe.SIZE)) if name == self.first else ("started", "0")
            self.sql("INSERT INTO members VALUES(?,?,'file',?,?,?,NULL,123,?,123)",
                     (name, member, state, str(probe.SIZE), size, str(probe.SIZE)))
        self.job = dict(id=job_id, name="source", direction=direction, profile={"id": identifier(), "identityID": identifier()},
                        trusted={"pin": "a"},
                        remotePath=str(self.output / "source" if direction == "upload" else self.source),
                        prepared=True, state="running", files=files, completedFiles=0, failed=0, skipped=0, bytes=0,
                        totalBytes=files * probe.SIZE, discoveryComplete=True)
        if fault == "disconnect":
            self.job.update(state="failed", message="Connection closed", completedFiles=1, bytes=probe.SIZE)
        self.save(2)
        events = [dict(event="CUT", id=job_id, completedFiles=1)]
        if fault == "disconnect":
            events.append(dict(event="DRAINED", id=job_id, completedFiles=1))
        self.record = dict(direction=direction, fault=fault, errors=[], initial=dict(events=events))

    def sql(self, query, args=()):
        with closing(sqlite3.connect(self.database)) as db:
            db.execute(query, args)
            db.commit()

    def save(self, revision):
        (self.queue / "folders.json").write_text(json.dumps(dict(revision=revision, items=[self.job])))

    def copy_member(self, name):
        shutil.copyfile(self.source / name, self.destination / name)

    def checkpoint(self, before=None):
        return probe.checkpoint(self.root, self.expected, self.record, before)

    def intent(self, name, *, published, writing=False):
        self.sql("UPDATE members SET state=? WHERE path=?", ("writing" if writing else "publishing", name))
        if published:
            self.copy_member(name)
        if self.record["fault"] == "disconnect":
            self.job["unacknowledged"] = self.job.get("unacknowledged", 0) + 1
            self.save(2)
        return dict(id=self.ids[name], path=name, size=probe.SIZE, canAcceptFinal=not writing,
                    temporaryPath=f".rf-upload-{self.ids[name].lower()}.part")

    def complete(self, confirmed=()):
        for name in self.expected:
            if not (self.destination / name).exists():
                self.copy_member(name)
        if self.marker.exists():
            self.marker.rmdir()
        self.job.update(state="completed", message=None, completedFiles=probe.COUNT, bytes=probe.COUNT * probe.SIZE)
        self.job.pop("unacknowledged", None)
        if confirmed:
            self.job["matching"] = len(confirmed)
        self.save(4)
        self.sql("UPDATE members SET state='complete', bytes=size WHERE kind='file'")
        for name in confirmed:
            self.sql("UPDATE members SET state='confirmed' WHERE path=?", (name,))
        self.record["retry"] = dict(events=[dict(event="RESUMED", completedFiles=1, bytes=probe.SIZE),
                                             dict(event="DRAINED", completedFiles=probe.COUNT)])

    def review(self, *entries):
        maximum = sum((probe.SIZE + 1) * (2 if entry["canAcceptFinal"] else 1) for entry in entries)
        self.record["retry"]["review"] = dict(event="REVIEW", id=self.job["id"],
                                               maximumReadBytes=maximum,
                                               entries=sorted(entries, key=lambda entry: entry["id"]))

    def test_review_confirms_only_the_existing_final_and_uploads_the_absent_name(self):
        for fault in probe.FAULTS:
            with self.subTest(fault=fault):
                self.prepare("upload", fault, files=3)
                self.record["reviewUpload"] = True
                matched = self.intent(self.second, published=True)
                missing = self.intent(self.extra[0], published=False)
                linked_part = self.destination / matched["temporaryPath"]
                os.link(self.destination / self.second, linked_part)
                part = self.destination / missing["temporaryPath"]
                shutil.copyfile(self.source / self.extra[0], part)
                before = self.checkpoint()
                cut = self.record["interrupted"]
                self.assertEqual(cut["job"]["awaitingConfirmation"], 0 if fault == "crash" else 2)
                self.assertEqual(cut["matchedBeforeRetry"], [matched])
                self.assertEqual(cut["missingBeforeRetry"], [missing])
                self.assertEqual(cut["remoteWork"][part.name]["sha256"], self.expected[self.extra[0]][1])
                linked_part.unlink()
                self.copy_member(self.extra[0])
                part.unlink()
                self.complete([self.second])
                self.review(matched, missing)
                self.checkpoint(before)
                self.assertEqual(self.record["errors"], [])
                final = self.record["final"]
                self.assertEqual(final["ledger"], {"complete": 2, "confirmed": 1})
                self.assertEqual(final["confirmed"], [matched])
                self.assertEqual(final["uploadedAfterReview"], [missing])
                self.assertEqual(final["job"]["acceptedMatches"], 1)
                self.assertEqual(final["replacedPublications"], [])

    def test_review_with_no_intents_is_a_strict_retry(self):
        self.prepare("upload", "crash")
        self.record["reviewUpload"] = True
        before = self.checkpoint()
        self.complete()
        self.checkpoint(before)
        self.assertEqual(self.record["errors"], [])
        self.assertEqual(self.record["final"]["confirmed"], [])
        self.assertNotIn("review", self.record["retry"])

    def test_writing_accepts_only_absence_or_a_source_prefix_and_requires_a_new_upload(self):
        for length in (None, 0, 137, probe.SIZE):
            with self.subTest(length=length):
                self.prepare("upload", "disconnect", files=3)
                self.record["reviewUpload"] = True
                matched = self.intent(self.second, published=True)
                name = self.extra[0]
                private = self.intent(name, published=False, writing=True)
                part = self.destination / private["temporaryPath"]
                if length is not None:
                    part.write_bytes((self.source / name).read_bytes()[:length])
                before = self.checkpoint()
                cut = self.record["interrupted"]
                self.assertEqual(cut["writing"], [private])
                self.assertEqual(cut["matchedBeforeRetry"], [matched])
                self.assertEqual(cut["missingBeforeRetry"], [private])
                self.copy_member(name)
                if part.exists():
                    part.unlink()
                self.complete([self.second])
                self.review(private, matched)
                self.checkpoint(before)
                self.assertEqual(self.record["errors"], [])
                self.assertEqual(self.record["retry"]["review"]["maximumReadBytes"], 3 * (probe.SIZE + 1))
                self.assertEqual(self.record["final"]["confirmed"], [matched])
                self.assertEqual(self.record["final"]["uploadedAfterReview"], [private])

    def test_private_only_review_rejects_a_matching_final_and_cannot_confirm_it(self):
        self.prepare("upload", "crash")
        self.record["reviewUpload"] = True
        private = self.intent(self.second, published=True, writing=True)
        before = self.checkpoint()
        self.assertIn("interrupted: private writing intent has an unexpected final", self.record["errors"])
        self.assertEqual(self.record["interrupted"]["matchedBeforeRetry"], [])
        self.complete([self.second])
        self.review(private)
        self.checkpoint(before)
        self.assertIn("final: confirmed publications differ from the matched review subset", self.record["errors"])

    def test_corrupt_prefix_extra_byte_and_short_publication_are_rejected_before_review(self):
        for issue in ("corrupt", "extra", "short publication"):
            with self.subTest(issue=issue):
                self.prepare("upload", "crash")
                self.record["reviewUpload"] = True
                entry = self.intent(self.second, published=False, writing=issue != "short publication")
                part = self.destination / entry["temporaryPath"]
                data = (self.source / self.second).read_bytes()
                if issue == "extra":
                    part.write_bytes(data + b"x")
                    with self.assertRaisesRegex(ValueError, "Invalid remote work file"):
                        self.checkpoint()
                else:
                    part.write_bytes(bytes([data[0] ^ 1]) if issue == "corrupt" else data[:137])
                    self.checkpoint()
                    self.assertIn(f"interrupted: wrong private part for {self.second!r}", self.record["errors"])

    def test_private_write_cannot_gain_permission_or_reuse_the_old_inode(self):
        self.prepare("upload", "crash")
        self.record["reviewUpload"] = True
        private = self.intent(self.second, published=False, writing=True)
        part = self.destination / private["temporaryPath"]
        data = (self.source / self.second).read_bytes()
        part.write_bytes(data[:137])
        before = self.checkpoint()
        part.write_bytes(data)
        part.rename(self.destination / self.second)
        self.complete()
        self.review(dict(private, canAcceptFinal=True))
        self.record["retry"]["review"]["maximumReadBytes"] = probe.SIZE
        self.checkpoint(before)
        self.assertIn("final: public review differs from durable publication intents", self.record["errors"])
        self.assertEqual(self.record["final"]["reusedPublicationParts"], [self.second])
        self.assertIn("final: missing reviewed names were not uploaded normally", self.record["errors"])

    def test_equal_totals_and_hashes_do_not_excuse_confirming_the_wrong_name(self):
        self.prepare("upload", "crash", files=3)
        self.record["reviewUpload"] = True
        matched = self.intent(self.second, published=True)
        absent = self.intent(self.extra[0], published=False)
        before = self.checkpoint()
        self.complete([self.extra[0]])
        self.review(matched, absent)
        self.checkpoint(before)
        self.assertEqual(self.record["final"]["destination"]["manifestSHA256"], probe.digest(self.expected))
        self.assertIn("final: confirmed publications differ from the matched review subset", self.record["errors"])
        self.assertIn("final: missing reviewed names were not uploaded normally", self.record["errors"])

    def test_moving_an_old_part_to_a_missing_name_is_not_a_fresh_upload(self):
        self.prepare("upload", "crash")
        self.record["reviewUpload"] = True
        entry = self.intent(self.second, published=False)
        part = self.destination / entry["temporaryPath"]
        shutil.copyfile(self.source / self.second, part)
        before = self.checkpoint()
        part.rename(self.destination / self.second)
        self.complete()
        self.review(entry)
        self.checkpoint(before)
        self.assertEqual(self.record["final"]["reusedPublicationParts"], [self.second])
        self.assertIn("final: missing reviewed names were not uploaded normally", self.record["errors"])

    def test_a_positive_refusal_cannot_enter_the_review_even_if_its_bytes_match(self):
        self.prepare("upload", "crash", files=3)
        self.record["reviewUpload"] = True
        allowed = self.intent(self.second, published=True)
        declined = self.extra[0]
        self.copy_member(declined)
        self.sql("UPDATE members SET state='failed', problem='conflict' WHERE path=?", (declined,))
        before = self.checkpoint()
        self.assertEqual(self.record["interrupted"]["publishing"], [allowed])
        self.complete([self.second, declined])
        self.sql("UPDATE members SET problem=NULL WHERE path=?", (declined,))
        self.review(allowed, dict(allowed, id=self.ids[declined], path=declined))
        self.checkpoint(before)
        self.assertIn("final: public review differs from durable publication intents", self.record["errors"])
        self.assertIn("final: published name lacks an authorised matching intent", self.record["errors"])
        self.assertIn("final: confirmed publications differ from the matched review subset", self.record["errors"])

    def test_review_must_prove_every_identity_and_the_saved_confirmation_count(self):
        for field, value in (("size", 0), ("path", "other"), ("temporaryPath", "other.part"), ("id", identifier())):
            with self.subTest(field=field):
                self.prepare("upload", "disconnect")
                self.record["reviewUpload"] = True
                entry = self.intent(self.second, published=True)
                before = self.checkpoint()
                self.complete([self.second])
                self.review({**entry, field: value})
                self.job.pop("matching")
                self.save(4)
                self.checkpoint(before)
                self.assertIn("final: public review differs from durable publication intents", self.record["errors"])
                self.assertIn("final: confirmed publications differ from the matched review subset", self.record["errors"])

    def test_review_never_excuses_republication_or_post_classification_resume_counts(self):
        self.prepare("upload", "crash")
        self.record["reviewUpload"] = True
        entry = self.intent(self.second, published=True)
        before = self.checkpoint()
        self.complete([self.second])
        self.review(entry)
        self.record["retry"]["events"][0].update(completedFiles=2, bytes=2 * probe.SIZE)
        replacement = self.root / "new"
        shutil.copyfile(self.source / self.second, replacement)
        replacement.replace(self.destination / self.second)
        self.checkpoint(before)
        self.assertEqual(self.record["final"]["replacedPublications"], [self.second])
        self.assertIn("final: retry did not recover the committed progress", self.record["errors"])

    def test_strict_refusal_preserves_the_ledger_and_work_names_but_still_fails_completion(self):
        for changed in (False, True):
            with self.subTest(changed=changed):
                self.prepare("upload", "disconnect", files=3)
                entry = self.intent(self.second, published=False)
                self.intent(self.extra[0], published=False, writing=True)
                part = self.destination / entry["temporaryPath"]
                shutil.copyfile(self.source / self.second, part)
                before = self.checkpoint()
                self.assertEqual(self.record["errors"], [])
                if changed:
                    part.write_bytes(b"x" * probe.SIZE)
                self.job["message"] = "Review required"
                self.save(4)
                self.record["retry"] = dict(events=[dict(event="RESUMED", completedFiles=1, bytes=probe.SIZE)],
                                            refusal=dict(event="REFUSED", id=self.job["id"], awaitingConfirmation=2))
                self.checkpoint(before)
                refusal = self.record["final"]["strictRefusal"]
                self.assertTrue(refusal["reported"])
                self.assertTrue(refusal["unchangedLedger"])
                self.assertEqual(refusal["unchangedOutput"], not changed)
                self.assertIn("final: incomplete saved result", self.record["errors"])

    def test_silent_strict_adoption_is_invalid_even_with_an_apparently_complete_result(self):
        self.prepare("upload", "crash")
        self.intent(self.second, published=True)
        before = self.checkpoint()
        self.complete()
        self.checkpoint(before)
        self.assertFalse(self.record["final"]["strictRefusal"]["reported"])
        self.assertIn("final: strict retry cannot resolve upload intents", self.record["errors"])

    def test_lagging_parent_and_owned_download_link_survive_crash(self):
        self.prepare("download", "crash")
        link = self.partials / self.member_id
        os.link(self.destination / self.first, link)
        before = self.checkpoint()
        self.assertEqual(self.record["interrupted"]["job"]["completedFiles"], 0)
        self.assertEqual(self.record["interrupted"]["ledger"]["complete"], 1)
        link.unlink()
        self.complete()
        self.checkpoint(before)
        self.assertEqual(self.record["errors"], [])

    def test_reported_midpoint_requires_a_durable_commit(self):
        self.prepare("download", "crash")
        self.sql("UPDATE members SET state='started', bytes='0' WHERE path=?", (self.first,))
        self.checkpoint()
        self.assertEqual(self.record["interrupted"]["publishedAheadOfLedger"], [self.first])
        self.assertIn("interrupted: ledger does not substantiate the cut", self.record["errors"])

    def test_disconnected_upload_can_resume_without_replaying_or_leaving_a_marker(self):
        self.prepare("upload", "disconnect")
        before = self.checkpoint()
        self.assertEqual(self.record["interrupted"]["remoteWorkFiles"], [self.marker.name])
        self.complete()
        self.checkpoint(before)
        self.assertEqual(self.record["errors"], [])
        self.assertEqual(self.record["interrupted"]["connection"], self.record["final"]["connection"])

    def test_only_the_exact_publication_pair_is_valid_and_only_at_interruption(self):
        self.prepare("upload", "crash")
        part = self.destination / f".rf-upload-{self.member_id.lower()}.part"
        os.link(self.destination / self.first, part)
        before = self.checkpoint()
        self.assertEqual(self.record["errors"], [])
        self.assertEqual(self.record["interrupted"]["publicationAliases"], {self.first: part.name})
        self.complete()
        self.checkpoint(before)
        self.assertIn("Hard-linked", self.record["final"]["destination"]["error"])
        self.assertTrue(self.record["errors"])

    def test_publication_link_must_belong_to_the_same_member(self):
        self.prepare("upload", "crash")
        self.copy_member(self.second)
        part = self.destination / f".rf-upload-{self.member_id.lower()}.part"
        os.link(self.destination / self.second, part)
        with self.assertRaisesRegex(ValueError, "Unrelated remote work file"):
            self.checkpoint()

    def test_publication_may_not_have_an_unattributed_external_name(self):
        self.prepare("upload", "crash")
        self.copy_member(self.second)
        os.link(self.destination / self.second, self.root / "external")
        with self.assertRaisesRegex(ValueError, "Unrelated or invalid remote publication"):
            self.checkpoint()

    def test_matching_payload_cannot_mask_unacknowledged_upload_conflict(self):
        self.prepare("upload", "disconnect")
        self.copy_member(self.second)
        before = self.checkpoint()
        self.assertEqual(self.record["errors"], [])
        self.assertEqual(self.record["interrupted"]["publishedAheadOfLedger"], [self.second])
        self.marker.rmdir()
        self.job.update(failed=1, message="Publication conflict")
        self.save(4)
        self.sql("UPDATE members SET state='failed', problem='conflict' WHERE path=?", (self.second,))
        self.record["retry"] = dict(events=[dict(event="RESUMED", completedFiles=1, bytes=probe.SIZE)])
        self.checkpoint(before)
        final = self.record["final"]
        self.assertEqual(final["destination"]["manifestSHA256"], probe.digest(self.expected))
        self.assertEqual(final["memberProblems"], {self.second: "conflict"})
        self.assertIn("final: incomplete saved result", self.record["errors"])

    def test_complete_bytes_cannot_hide_a_restart_or_republication(self):
        self.prepare("download", "crash")
        before = self.checkpoint()
        self.complete()
        self.record["retry"]["events"][0].update(completedFiles=0, bytes=0)
        self.sql("UPDATE members SET id=? WHERE path=?", (identifier(), self.first))
        replacement = self.root / "replacement"
        shutil.copyfile(self.source / self.first, replacement)
        replacement.replace(self.destination / self.first)
        (self.queue.parent / "trust.json").write_text('{"changed": true}')
        self.checkpoint(before)
        final = self.record["final"]
        self.assertEqual(final["changedMemberIDs"], [self.first])
        self.assertEqual(final["replacedPublications"], [self.first])
        self.assertIn("final: retry did not recover the committed progress", self.record["errors"])
        self.assertIn("final: saved connection or job changed", self.record["errors"])

    def test_independent_mismatch_and_partial_reports(self):
        self.prepare("upload", "crash")
        before = self.checkpoint()
        self.complete()
        (self.source / self.first).write_bytes(b"x" * probe.SIZE)
        (self.local / self.second).rename(self.local / ".unexpected")
        (self.destination / self.second).write_bytes(b"y" * probe.SIZE)
        (self.destination / ".rf-upload-unexpected.part").touch()
        (self.output / ".sibling").touch()
        (self.partials / self.member_id).touch()
        self.checkpoint(before)
        final = self.record["final"]
        self.assertIn(self.first, final["source"]["mismatched"])
        self.assertEqual(final["staged"]["missing"], [self.second])
        self.assertEqual(final["staged"]["unexpected"], [".unexpected"])
        self.assertIn(self.second, final["destination"]["mismatched"])
        self.assertEqual(final["destination"]["unexpected"], [".rf-upload-unexpected.part"])
        self.assertEqual(final["layout"]["files/avalanche/output"]["unexpected"], [".sibling"])
        self.assertEqual(final["privatePartials"], [self.member_id])
        self.assertTrue(self.record["errors"])
