import io
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from private_queue import Handler, Queue, RequestError


class PrivateQueueTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "jobs.sqlite3"
        self.submit = Mock(side_effect=lambda row: {"run_id": "remote_" + row["id"]})
        self.status = Mock(return_value={"status": "running"})
        self.ready = Mock(return_value=None)
        self.queue = self.reopen()

    def reopen(self):
        return Queue(self.path, 2, self.submit, self.status, self.ready)

    def test_pressure_and_restart_preserve_single_slot(self):
        first, _ = self.queue.enqueue("phone-a", "first")
        second, _ = self.queue.enqueue("phone-b", "second")
        self.ready.return_value = "Paused to protect Studio memory"
        self.queue.tick()
        self.submit.assert_not_called()
        self.assertEqual(self.queue.lookup(first)["reason"], self.ready.return_value)
        self.ready.return_value = None
        self.queue.tick()
        recovered = self.reopen()
        recovered.tick()
        self.submit.assert_called_once()
        self.assertEqual(recovered.lookup(second)["state"], "queued")
        self.status.return_value = {"status": "completed", "output": "done"}
        recovered.tick()
        self.assertEqual(recovered.lookup(first)["state"], "completed")
        recovered.tick()
        self.assertEqual(self.submit.call_count, 2)

    def test_ambiguous_submission_keeps_slot_and_reuses_identity(self):
        first, _ = self.queue.enqueue("phone-a", "first")
        second, _ = self.queue.enqueue("phone-b", "second")
        self.submit.side_effect = [TimeoutError(), {"run_id": "accepted"}]
        with self.assertRaises(TimeoutError):
            self.queue.tick()
        self.reopen().tick()
        self.assertEqual([call.args[0]["id"] for call in self.submit.call_args_list], [first, first])
        self.assertEqual(self.queue.lookup(second)["state"], "queued")

    def test_duplicate_capacity_and_queued_cancel(self):
        first = self.queue.enqueue("same", "first")
        self.queue.enqueue("other", "second")
        self.assertEqual(self.queue.enqueue("same", "first"), first)
        with self.assertRaises(RequestError) as mismatch:
            self.queue.enqueue("same", "changed")
        self.assertEqual(mismatch.exception.status, 409)
        with self.assertRaises(RequestError) as full:
            self.queue.enqueue("third", "third")
        self.assertEqual(full.exception.status, 429)
        self.assertTrue(self.queue.cancel_queued(first[0]))
        self.assertEqual(self.queue.lookup(first[0])["state"], "cancelled")


class InferenceGuardTests(unittest.TestCase):
    def setUp(self):
        self.handler = Handler.__new__(Handler)
        self.handler.studio = SimpleNamespace(input_bytes=128, output_tokens=64, model="inkling",
                                              inference_lock=Mock(), readiness=Mock())
        self.handler.studio.inference_lock.acquire.return_value = False

    def test_rejects_large_context_before_reading_request(self):
        self.handler.headers = {"Content-Length": "129"}
        self.handler.rfile = io.BytesIO(b"untouched")
        with self.assertRaises(RequestError) as error:
            self.handler.read_json()
        self.assertEqual(error.exception.status, 413)
        self.assertEqual(self.handler.rfile.tell(), 0)

    @patch("private_queue.upstream")
    def test_rejects_extra_completions_images_model_overrides_and_overlap(self, upstream):
        body = {"model": "inkling", "messages": [{"role": "user", "content": "hello"}]}
        for invalid in [
            dict(body, model="other-model"),
            dict(body, n=2),
            dict(body, max_completion_tokens=65),
            dict(body, messages=[{"content": [{"type": "image_url"}]}]),
        ]:
            with self.assertRaises(RequestError) as error:
                self.handler.forward_inference(invalid)
            self.assertEqual(error.exception.status, 422)
        with self.assertRaises(RequestError) as busy:
            self.handler.forward_inference(body)
        self.assertEqual(busy.exception.status, 429)
        upstream.assert_not_called()


if __name__ == "__main__":
    unittest.main()
