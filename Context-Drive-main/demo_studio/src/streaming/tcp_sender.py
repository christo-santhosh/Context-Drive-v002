"""Non-blocking TCP CDVF client with 1-slot latest-frame mailbox."""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass
from enum import Enum
import socket
import threading
import time
from typing import Callable


class TcpConnectionState(str, Enum):
    DISCONNECTED = "disconnected"
    CONNECTING = "connecting"
    CONNECTED = "connected"
    ERROR = "error"


@dataclass(frozen=True)
class QueuedCdvfPacket:
    packet_bytes: bytes
    sequence_number: int
    simulation_time_sec: float
    width: int
    height: int
    jpeg_quality: int


class LatestFrameMailbox:
    """Thread-safe 1-slot buffer preventing unbounded memory growth or stale lag."""

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self._slot: QueuedCdvfPacket | None = None
        self._closed = False
        self.skipped_count = 0

    def put(self, item: QueuedCdvfPacket) -> bool:
        """Store latest packet; returns True if an older unsent packet was overwritten."""
        replaced = False
        with self._cond:
            if self._closed:
                return False
            if self._slot is not None:
                self.skipped_count += 1
                replaced = True
            self._slot = item
            self._cond.notify()
        return replaced

    def get(self, timeout: float = 0.25) -> QueuedCdvfPacket | None:
        with self._cond:
            if self._slot is None and not self._closed:
                self._cond.wait(timeout=timeout)
            item = self._slot
            self._slot = None
            return item

    def clear(self) -> None:
        with self._cond:
            self._slot = None

    def close(self) -> None:
        with self._cond:
            self._closed = True
            self._slot = None
            self._cond.notify_all()

    def reopen(self) -> None:
        with self._cond:
            self._closed = False
            self._slot = None


class CdvfTcpSender:
    """Connects as a TCP client to ContextDrive's CDVF server (`:8088`)."""

    def __init__(
        self,
        on_state_changed: Callable[[TcpConnectionState, str], None] | None = None,
    ) -> None:
        self._on_state_changed = on_state_changed
        self._lock = threading.Lock()
        self._sock: socket.socket | None = None
        self._host: str = "127.0.0.1"
        self._port: int = 8088
        self._socket_timeout: float = 2.0
        self._state: TcpConnectionState = TcpConnectionState.DISCONNECTED
        self._last_error: str = ""

        self._mailbox = LatestFrameMailbox()
        self._thread: threading.Thread | None = None
        self._stop_event = threading.Event()

        self.frames_sent: int = 0
        self.send_errors: int = 0
        self.bytes_sent: int = 0
        self._send_timestamps: deque[float] = deque()

    @property
    def state(self) -> TcpConnectionState:
        return self._state

    @property
    def last_error(self) -> str:
        return self._last_error

    @property
    def frames_skipped(self) -> int:
        return self._mailbox.skipped_count

    @property
    def is_connected(self) -> bool:
        return self._state == TcpConnectionState.CONNECTED

    @property
    def current_send_fps(self) -> float:
        with self._lock:
            now = time.monotonic()
            while self._send_timestamps and (now - self._send_timestamps[0]) > 2.0:
                self._send_timestamps.popleft()
            if len(self._send_timestamps) < 2:
                return 0.0
            span = self._send_timestamps[-1] - self._send_timestamps[0]
            if span <= 0.05:
                return 0.0
            return (len(self._send_timestamps) - 1) / span

    def connect(
        self,
        host: str,
        port: int,
        *,
        timeout_sec: float = 2.0,
    ) -> tuple[bool, str]:
        self.disconnect()

        self._host = host.strip()
        self._port = int(port)
        self._socket_timeout = max(0.5, float(timeout_sec))
        self._set_state(TcpConnectionState.CONNECTING, f"Connecting to {self._host}:{self._port}...")

        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.settimeout(self._socket_timeout)
            sock.connect((self._host, self._port))
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.settimeout(self._socket_timeout)
        except Exception as exc:
            try:
                sock.close()
            except Exception:
                pass
            msg = f"TCP connect failed ({self._host}:{self._port}): {exc}"
            self.send_errors += 1
            self._set_state(TcpConnectionState.ERROR, msg)
            return False, msg

        with self._lock:
            self._sock = sock
            self._send_timestamps.clear()

        self._mailbox.reopen()
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._sender_loop,
            name="CdvfTcpSenderThread",
            daemon=True,
        )
        self._thread.start()
        msg = f"Connected to ContextDrive CDVF receiver at {self._host}:{self._port}"
        self._set_state(TcpConnectionState.CONNECTED, msg)
        return True, msg

    def enqueue(self, packet: QueuedCdvfPacket) -> bool:
        """Queue packet in latest-frame mailbox if connected."""
        if self._state != TcpConnectionState.CONNECTED:
            return False
        return self._mailbox.put(packet)

    def reset_counters(self) -> None:
        with self._lock:
            self.frames_sent = 0
            self.send_errors = 0
            self.bytes_sent = 0
            self._mailbox.skipped_count = 0
            self._send_timestamps.clear()

    def disconnect(self) -> None:
        self._stop_event.set()
        self._mailbox.close()

        with self._lock:
            sock = self._sock
            self._sock = None
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except Exception:
                pass
            try:
                sock.close()
            except Exception:
                pass

        thread = self._thread
        self._thread = None
        if thread is not None and thread.is_alive() and thread is not threading.current_thread():
            thread.join(timeout=1.5)

        if self._state != TcpConnectionState.DISCONNECTED:
            self._set_state(TcpConnectionState.DISCONNECTED, "Disconnected")

    def _sender_loop(self) -> None:
        while not self._stop_event.is_set():
            pkt = self._mailbox.get(timeout=0.25)
            if pkt is None:
                continue

            with self._lock:
                sock = self._sock
            if sock is None:
                break

            try:
                sock.sendall(pkt.packet_bytes)
                now = time.monotonic()
                with self._lock:
                    self.frames_sent += 1
                    self.bytes_sent += len(pkt.packet_bytes)
                    self._send_timestamps.append(now)
                    while self._send_timestamps and (now - self._send_timestamps[0]) > 2.0:
                        self._send_timestamps.popleft()
            except Exception as exc:
                if self._stop_event.is_set():
                    break
                msg = f"Stream disconnected/send error: {exc}"
                self.send_errors += 1
                self._close_socket_only()
                self._set_state(TcpConnectionState.ERROR, msg)
                break

    def _close_socket_only(self) -> None:
        with self._lock:
            sock = self._sock
            self._sock = None
        if sock is not None:
            try:
                sock.close()
            except Exception:
                pass

    def _set_state(self, state: TcpConnectionState, message: str) -> None:
        self._state = state
        self._last_error = message if state == TcpConnectionState.ERROR else ""
        if self._on_state_changed is not None:
            try:
                self._on_state_changed(state, message)
            except Exception:
                pass
