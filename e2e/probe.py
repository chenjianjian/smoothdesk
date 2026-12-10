"""Direct-IP RustDesk controller for the portable-service e2e (one session per run).

Logs in with the permanent password, optionally checks that F8 does not reach the elevated
marker before elevation, elevates (direct or logon), then checks that F8 reaches the marker and
that video keeps flowing while run.ps1 inspects the mapping. Credentials come from the
environment, never argv. Synchronises with run.ps1 through flag files.
"""
import argparse
import hashlib
import json
import os
import secrets
import socket
import time

import message_pb2 as pb

MOUSE_MOVE, LEFT_DOWN, LEFT_UP = 0, 9, 10


def frame(data):
    n = len(data)
    if n <= 0x3F:
        head = (n << 2).to_bytes(1, "little")
    elif n <= 0x3FFF:
        head = ((n << 2) | 1).to_bytes(2, "little")
    elif n <= 0x3FFFFF:
        head = ((n << 2) | 2).to_bytes(3, "little")
    else:
        head = ((n << 2) | 3).to_bytes(4, "little")
    return head + data


class Conn:
    def __init__(self, port):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.buf = b""
        self.frames = 0
        self.portable = None
        self.closed = None
        self.closing = False

    def _need(self, n, deadline):
        while len(self.buf) < n:
            left = deadline - time.time()
            if left <= 0:
                raise TimeoutError
            self.sock.settimeout(left)
            chunk = self.sock.recv(1 << 20)
            if not chunk:
                raise EOFError("peer closed the connection")
            self.buf += chunk

    def recv(self, timeout):
        deadline = time.time() + timeout
        self._need(1, deadline)
        head_len = (self.buf[0] & 3) + 1
        self._need(head_len, deadline)
        n = int.from_bytes(self.buf[:head_len], "little") >> 2
        self._need(head_len + n, deadline)
        data = self.buf[head_len:head_len + n]
        self.buf = self.buf[head_len + n:]
        msg = pb.Message()
        msg.ParseFromString(data)
        kind = msg.WhichOneof("union")
        if kind == "video_frame":
            self.frames += 1
        elif kind == "test_delay" and not msg.test_delay.from_client:
            self.send(msg)
        elif kind == "misc":
            mk = msg.misc.WhichOneof("union")
            if mk == "portable_service_running":
                self.portable = msg.misc.portable_service_running
            elif mk == "close_reason":
                self.closed = msg.misc.close_reason
        return msg

    def send(self, msg):
        self.sock.sendall(frame(msg.SerializeToString()))

    def pump(self, seconds, until=None):
        """Read messages for up to `seconds`; stop early when `until()` is true."""
        deadline = time.time() + seconds
        while time.time() < deadline:
            if until and until():
                return True
            try:
                self.recv(min(0.5, max(0.05, deadline - time.time())))
            except TimeoutError:
                pass
            except EOFError:
                if self.closing:
                    return bool(until and until())
                raise
        return bool(until and until())


def marker_count(path):
    try:
        with open(path) as f:
            return int(f.read().strip() or 0)
    except (OSError, ValueError):
        return -1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=21118)
    ap.add_argument("--mode", choices=["direct", "logon"], required=True)
    ap.add_argument("--cycle", type=int, required=True)
    ap.add_argument("--flags", required=True)
    ap.add_argument("--secure", action="store_true")
    ap.add_argument("--control", action="store_true", help="press F8 before elevation as a UIPI control")
    ap.add_argument("--soak", type=int, default=0, help="seconds of continuous streaming before closing")
    args = ap.parse_args()
    flag = lambda name: os.path.join(args.flags, f"{name}-{args.cycle}")
    has = lambda name: os.path.exists(flag(name))
    marker = os.path.join(args.flags, "marker.txt")
    out = {"cycle": args.cycle, "mode": args.mode}

    def emit():
        out["frames_total"] = conn.frames
        out["close_reason"] = conn.closed
        print(json.dumps(out), flush=True)

    conn = Conn(args.port)
    try:
        while True:
            msg = conn.recv(20)
            if msg.WhichOneof("union") == "hash":
                break
        pw = os.environ["RD_PW"].encode()
        first = hashlib.sha256(pw + msg.hash.salt.encode()).digest()
        decoding = pb.SupportedDecoding(ability_vp8=1, prefer=pb.SupportedDecoding.VP8)
        login = pb.Message(login_request=pb.LoginRequest(
            username="127.0.0.1",
            password=hashlib.sha256(first + msg.hash.challenge.encode()).digest(),
            my_id="e2eprobe", my_name="e2eprobe", session_id=secrets.randbits(63) + 1,
            version="1.5.5", my_platform="Windows",
            option=pb.OptionMessage(supported_decoding=decoding, disable_audio=pb.OptionMessage.Yes)))
        conn.send(login)
        deadline = time.time() + 30
        while True:
            msg = conn.recv(max(1, deadline - time.time()))
            if msg.WhichOneof("union") == "login_response":
                lr = msg.login_response
                if lr.WhichOneof("union") == "error":
                    out["login"] = "error: " + lr.error
                    emit()
                    return
                out["login"] = "ok"
                disp = lr.peer_info.displays[lr.peer_info.current_display]
                break
        cx, cy = disp.x + disp.width // 2, disp.y + disp.height // 2

        def press_f8():
            for mask in (MOUSE_MOVE, LEFT_DOWN, LEFT_UP):
                conn.send(pb.Message(mouse_event=pb.MouseEvent(mask=mask, x=cx, y=cy)))
            conn.send(pb.Message(key_event=pb.KeyEvent(press=True, control_key=pb.F8, mode=pb.Legacy)))

        conn.pump(3)
        out["frames_before_elevation"] = conn.frames
        if args.control:
            before = marker_count(marker)
            press_f8()
            conn.pump(4)
            out["pre_elevation_f8_reached_marker"] = marker_count(marker) > before

        req = pb.Message()
        if args.mode == "direct":
            req.misc.elevation_request.direct = True
        else:
            req.misc.elevation_request.logon.username = os.environ["BOB_USER"]
            req.misc.elevation_request.logon.password = os.environ["BOB_PW"]
        t_req = time.time()
        conn.send(req)
        conn.pump(90, lambda: conn.portable is True or conn.closed is not None)
        out["portable_running"] = conn.portable is True
        out["seconds_to_running"] = round(time.time() - t_req, 1)
        if not out["portable_running"]:
            emit()
            return
        open(flag("running"), "w").close()

        before = marker_count(marker)
        press_f8()
        out["f8_via_helper"] = conn.pump(15, lambda: marker_count(marker) > before)
        f0 = conn.frames
        conn.pump(8)
        out["frames_8s_after_running"] = conn.frames - f0
        open(flag("input-done"), "w").close()

        out["checks_done"] = conn.pump(180, lambda: has("checks-done"))
        if args.secure:
            f0 = conn.frames
            out["consent_up"] = conn.pump(60, lambda: has("consent-up"))
            out["frames_waiting_for_consent"] = conn.frames - f0
            f0 = conn.frames
            conn.pump(6)
            out["frames_during_consent"] = conn.frames - f0
            conn.send(pb.Message(key_event=pb.KeyEvent(press=True, control_key=pb.Escape, mode=pb.Legacy)))
            open(flag("esc-sent"), "w").close()
            out["secure_done"] = conn.pump(60, lambda: has("secure-done"))
            before = marker_count(marker)
            press_f8()
            out["f8_after_consent"] = conn.pump(15, lambda: marker_count(marker) > before)
            f0 = conn.frames
            conn.pump(6)
            out["frames_after_consent"] = conn.frames - f0

        if args.soak:
            buckets = []
            for _ in range(max(1, args.soak // 10)):
                f0 = conn.frames
                conn.pump(10)
                buckets.append(conn.frames - f0)
            out["soak_frames_per_10s"] = buckets
            out["portable_still_running"] = conn.portable is True
            before = marker_count(marker)
            press_f8()
            out["f8_after_soak"] = conn.pump(15, lambda: marker_count(marker) > before)

        conn.closing = True
        conn.send(pb.Message(misc=pb.Misc(close_reason="e2e cycle done")))
        conn.pump(2)
    except Exception as e:  # report, do not hide
        out["error"] = f"{type(e).__name__}: {e}"
    emit()


if __name__ == "__main__":
    main()
