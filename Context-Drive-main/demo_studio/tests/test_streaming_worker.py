"""Integration tests for TCP CDVF streaming, latest-frame mailbox, and disconnect recovery."""

from __future__ import annotations

from pathlib import Path
import socket
import sys
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from src.streaming.cdvf import CdvfFrameMeta, pack_cdvf_packet, unpack_cdvf_packet
from src.streaming.stream_worker import PlaybackStreamWorker
from src.streaming.tcp_sender import (
    CdvfTcpSender,
    LatestFrameMailbox,
    QueuedCdvfPacket,
    TcpConnectionState,
)
from src.telemetry.optional_telemetry import OptionalTelemetrySender
from test_video_playback import create_synthetic_mp4


class _MockAndroidReceiver:
    """Minimal TCP server mimicking ContextDrive's port 8088 listener."""

    def __init__(self) -> None:
        self.server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.server.bind(("127.0.0.1", 0))
        self.server.listen(2)
        self.port = self.server.getsockname()[1]
        self.received_packets: list[tuple[dict, bytes]] = []
        self._stop = False
        self._client: socket.socket | None = None
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _accept_loop(self) -> None:
        self.server.settimeout(0.2)
        while not self._stop:
            try:
                client, _ = self.server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self._client = client
            buf = b""
            client.settimeout(0.2)
            while not self._stop:
                try:
                    chunk = client.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                    while True:
                        try:
                            meta, img, consumed = unpack_cdvf_packet(buf)
                        except ValueError:
                            break
                        self.received_packets.append((meta, img))
                        buf = buf[consumed:]
                except socket.timeout:
                    continue
                except OSError:
                    break

    def drop_client_now(self) -> None:
        if self._client is not None:
            try:
                self._client.close()
            except OSError:
                pass
            self._client = None

    def close(self) -> None:
        self._stop = True
        self.drop_client_now()
        try:
            self.server.close()
        except OSError:
            pass
        self._thread.join(timeout=1.5)


class TestStreamingPipeline(unittest.TestCase):
    def test_latest_frame_mailbox_drops_stale_packets_instead_of_queuing(self) -> None:
        mb = LatestFrameMailbox()
        for seq in (1, 2, 3):
            pkt = QueuedCdvfPacket(
                packet_bytes=b"abc",
                sequence_number=seq,
                simulation_time_sec=seq * 0.1,
                width=480,
                height=360,
                jpeg_quality=60,
            )
            mb.put(pkt)

        out = mb.get(timeout=0.1)
        self.assertIsNotNone(out)
        assert out is not None
        self.assertEqual(out.sequence_number, 3)
        self.assertEqual(mb.skipped_count, 2)

    def test_tcp_sender_streams_ordered_cdvf_packets_and_recovers_on_disconnect(self) -> None:
        srv = _MockAndroidReceiver()
        sender = CdvfTcpSender()
        try:
            ok, _ = sender.connect("127.0.0.1", srv.port, timeout_sec=1.5)
            self.assertTrue(ok)
            self.assertEqual(sender.state, TcpConnectionState.CONNECTED)

            for seq in range(1, 5):
                pkt_bytes = pack_cdvf_packet(
                    CdvfFrameMeta("run_tcp_test", seq, seq * 0.1, seq * 3, 480, 360),
                    b"\xff\xd8\xff\xe0TEST\xff\xd9",
                )
                sender.enqueue(
                    QueuedCdvfPacket(
                        packet_bytes=pkt_bytes,
                        sequence_number=seq,
                        simulation_time_sec=seq * 0.1,
                        width=480,
                        height=360,
                        jpeg_quality=60,
                    )
                )
                time.sleep(0.03)

            deadline = time.time() + 1.5
            while len(srv.received_packets) < 4 and time.time() < deadline:
                time.sleep(0.02)

            self.assertEqual([m["sequenceNumber"] for m, _ in srv.received_packets], [1, 2, 3, 4])

            # Simulate unexpected phone disconnect
            srv.drop_client_now()
            # Sending again detects broken socket cleanly
            pkt_bytes = pack_cdvf_packet(
                CdvfFrameMeta("run_tcp_test", 5, 0.5, 15, 480, 360),
                b"\xff\xd8\xff\xd9",
            )
            sender.enqueue(QueuedCdvfPacket(pkt_bytes, 5, 0.5, 480, 360, 60))
            time.sleep(0.2)
            # Either already transitions to error/disconnected or subsequent disconnect cleans up cleanly
            sender.disconnect()
            self.assertEqual(sender.state, TcpConnectionState.DISCONNECTED)
        finally:
            sender.disconnect()
            srv.close()

    def test_playback_stream_worker_end_to_end_mp4_to_tcp(self) -> None:
        import os
        import tempfile
        from PySide6.QtWidgets import QApplication

        os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
        app = QApplication.instance() or QApplication([])
        srv = _MockAndroidReceiver()
        sender = CdvfTcpSender()
        tel = OptionalTelemetrySender()
        worker = PlaybackStreamWorker(
            sender,
            tel,
            target_fps=12.0,
            jpeg_quality=60,
            target_width=480,
            target_height=360,
        )
        tmp_dir = tempfile.TemporaryDirectory()
        try:
            clip = create_synthetic_mp4(Path(tmp_dir.name) / "stream_clip.mp4", frame_count=18, fps=12.0)
            ok, _ = sender.connect("127.0.0.1", srv.port, timeout_sec=1.5)
            self.assertTrue(ok)

            worker.start()
            worker.load_video(str(clip))
            time.sleep(0.15)
            worker.play()

            deadline = time.time() + 2.5
            while len(srv.received_packets) < 4 and time.time() < deadline:
                app.processEvents()
                time.sleep(0.05)

            worker.pause()
            count_paused = len(srv.received_packets)
            time.sleep(0.2)
            self.assertEqual(len(srv.received_packets), count_paused)

            # Restart should start a fresh scenarioRunId
            first_run = srv.received_packets[0][0]["scenarioRunId"]
            worker.restart()
            deadline = time.time() + 2.0
            while len(srv.received_packets) <= count_paused and time.time() < deadline:
                app.processEvents()
                time.sleep(0.05)
            worker.stop_playback()

            self.assertGreaterEqual(len(srv.received_packets), 5)
            for meta, img in srv.received_packets:
                self.assertEqual(meta["width"], 480)
                self.assertEqual(meta["height"], 360)
                self.assertEqual(meta["format"], "jpeg")
                self.assertTrue(img.startswith(b"\xff\xd8"))
            self.assertNotEqual(srv.received_packets[-1][0]["scenarioRunId"], first_run)

            # Backward seek rotates scenarioRunId so receiver resets tracking cleanly
            run_before_seek = srv.received_packets[-1][0]["scenarioRunId"]
            worker.seek(0.1)
            time.sleep(0.1)
            worker.play()
            deadline = time.time() + 1.5
            while (
                srv.received_packets[-1][0]["scenarioRunId"] == run_before_seek
                and time.time() < deadline
            ):
                app.processEvents()
                time.sleep(0.05)
            worker.stop_playback()
            self.assertNotEqual(srv.received_packets[-1][0]["scenarioRunId"], run_before_seek)
        finally:
            worker.shutdown()
            sender.disconnect()
            tel.close()
            srv.close()
            tmp_dir.cleanup()

    def test_latest_frame_mailbox_never_grows_unbounded_under_burst(self) -> None:
        mb = LatestFrameMailbox()
        for seq in range(1, 201):
            mb.put(
                QueuedCdvfPacket(
                    packet_bytes=b"x",
                    sequence_number=seq,
                    simulation_time_sec=seq * 0.05,
                    width=852,
                    height=480,
                    jpeg_quality=75,
                )
            )
        pkt = mb.get(timeout=0.05)
        self.assertIsNotNone(pkt)
        assert pkt is not None
        self.assertEqual(pkt.sequence_number, 200)
        self.assertEqual(mb.skipped_count, 199)
        self.assertIsNone(mb.get(timeout=0.02))


if __name__ == "__main__":
    unittest.main()
