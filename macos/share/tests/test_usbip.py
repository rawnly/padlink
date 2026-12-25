#!/usr/bin/env python3
"""Loopback integration tests for the macOS Share USB/IP prototype.

These tests use the mock backend only: no USB hardware is touched, and every
listener binds 127.0.0.1 on an ephemeral port. They verify wire compatibility
and claim/release lifecycle, not physical controller or Steam behavior.
"""

import re
import signal
import socket
import struct
import subprocess
import time
import unittest
from pathlib import Path

BINARY = Path(__file__).resolve().parent.parent / "build" / "padlink-share"

USBIP_VERSION = 0x0111
OP_REQ_DEVLIST = 0x8005
OP_REP_DEVLIST = 0x0005
OP_REQ_IMPORT = 0x8003
OP_REP_IMPORT = 0x0003
OP_REQ_INFO = 0x8F01
OP_REP_INFO = 0x0F01

CMD_SUBMIT = 1
CMD_UNLINK = 2
RET_SUBMIT = 3
RET_UNLINK = 4
DIR_OUT = 0
DIR_IN = 1


def request_header(code, status=0):
    return struct.pack(">HHI", USBIP_VERSION, code, status)


def recv_exact(sock, length):
    chunks = []
    received = 0
    while received < length:
        chunk = sock.recv(length - received)
        if not chunk:
            raise EOFError(f"connection closed after {received} of {length} bytes")
        chunks.append(chunk)
        received += len(chunk)
    return b"".join(chunks)


def connect(port, timeout=3.0):
    sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    sock.settimeout(timeout)
    return sock


def parse_device(raw):
    if len(raw) != 312:
        raise AssertionError(f"device struct is {len(raw)} bytes, expected 312")
    result = {}
    result["path"] = raw[:256].split(b"\0", 1)[0].decode("ascii")
    result["busid"] = raw[256:288].split(b"\0", 1)[0].decode("ascii")
    result["busnum"], result["devnum"], result["speed"] = struct.unpack(">III", raw[288:300])
    result["vendor"], result["product"], result["bcd_device"] = struct.unpack(">HHH", raw[300:306])
    result["device_class"] = raw[306]
    result["device_subclass"] = raw[307]
    result["device_protocol"] = raw[308]
    result["configuration_value"] = raw[309]
    result["num_configurations"] = raw[310]
    result["num_interfaces"] = raw[311]
    return result


def parse_ret_submit(raw):
    if len(raw) != 48:
        raise AssertionError(f"RET_SUBMIT is {len(raw)} bytes, expected 48")
    fields = struct.unpack(">10I", raw[:40])
    if raw[40:] != b"\0" * 8:
        raise AssertionError("RET_SUBMIT padding is not zero")
    status = fields[5] - (1 << 32) if fields[5] >= (1 << 31) else fields[5]
    num_packets = fields[8] - (1 << 32) if fields[8] >= (1 << 31) else fields[8]
    return {
        "command": fields[0],
        "seqnum": fields[1],
        "devid": fields[2],
        "direction": fields[3],
        "endpoint": fields[4],
        "status": status,
        "actual_length": fields[6],
        "start_frame": fields[7],
        "num_packets": num_packets,
        "error_count": fields[9],
    }


def parse_ret_unlink(raw):
    if len(raw) != 48:
        raise AssertionError(f"RET_UNLINK is {len(raw)} bytes, expected 48")
    fields = struct.unpack(">6I", raw[:24])
    if raw[24:] != b"\0" * 24:
        raise AssertionError("RET_UNLINK padding is not zero")
    status = fields[5] - (1 << 32) if fields[5] >= (1 << 31) else fields[5]
    return {"command": fields[0], "seqnum": fields[1], "status": status}


class MockServer:
    def __init__(self, name="PadLink Mac Test", extra_args=None):
        command = [
            str(BINARY),
            "share",
            "--mock",
            "--device",
            "1-1",
            "--listen",
            "127.0.0.1",
            "--port",
            "0",
            "--name",
            name,
        ]
        if extra_args:
            command.extend(extra_args)
        self.proc = subprocess.Popen(
            command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        self.initial_line = ""
        self.collected = False
        self.stdout_text = ""
        self.stderr_text = ""
        self.port = None
        line = self.proc.stdout.readline()
        if not line:
            error = self.proc.stderr.read()
            self.proc.wait()
            raise AssertionError(f"server exited before listening: {error}")
        self.initial_line = line
        match = re.search(r"listening on 127\.0\.0\.1:(\d+)", line)
        if not match:
            self.proc.kill()
            raise AssertionError(f"unexpected startup line: {line!r}")
        self.port = int(match.group(1))

    def finish(self, terminate=True, sig=signal.SIGTERM, timeout=5.0):
        if self.collected:
            return self.stdout_text, self.stderr_text
        if terminate and self.proc.poll() is None:
            self.proc.send_signal(sig)
        try:
            output, error = self.proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            output, error = self.proc.communicate()
            raise AssertionError("server did not exit in time")
        self.stdout_text = self.initial_line + (output or "")
        self.stderr_text = error or ""
        self.collected = True
        return self.stdout_text, self.stderr_text

    def close(self):
        if not self.collected:
            try:
                if self.proc.poll() is None:
                    self.proc.terminate()
                self.proc.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.communicate()
            except ValueError:
                pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        self.close()
        return False


class ShareWireTests(unittest.TestCase):
    def test_info_reply_matches_windows_discovery(self):
        with MockServer(name="PadLink Mac Test") as server:
            with connect(server.port) as sock:
                sock.sendall(request_header(OP_REQ_INFO))
                header = recv_exact(sock, 10)
                version, code, status = struct.unpack(">HHI", header[:8])
                self.assertEqual(version, USBIP_VERSION)
                self.assertEqual(code, OP_REP_INFO)
                self.assertEqual(status, 0)
                name_length = struct.unpack(">H", header[8:10])[0]
                self.assertLessEqual(name_length, 200)
                name = recv_exact(sock, name_length)
                self.assertEqual(name.decode("utf-8"), "PadLink Mac Test")
                self.assertEqual(sock.recv(1), b"")

    def test_windows_scanner_discovery_burst_is_allowed(self):
        connection_count = 96
        with MockServer(name="PadLink Mac Test") as server:
            sockets = []
            try:
                for _ in range(connection_count):
                    sockets.append(connect(server.port))
                # Hold each pre-import worker with a partial INFO request so all
                # connection slots are occupied concurrently, then finish discovery.
                info_request = request_header(OP_REQ_INFO)
                for sock in sockets:
                    sock.sendall(info_request[:1])
                for sock in sockets:
                    sock.sendall(info_request[1:])
                for sock in sockets:
                    header = recv_exact(sock, 10)
                    version, code, status = struct.unpack(">HHI", header[:8])
                    self.assertEqual((version, code, status), (USBIP_VERSION, OP_REP_INFO, 0))
                    name_length = struct.unpack(">H", header[8:10])[0]
                    self.assertEqual(recv_exact(sock, name_length), b"PadLink Mac Test")
                    self.assertEqual(sock.recv(1), b"")
            finally:
                for sock in sockets:
                    sock.close()
            _, stderr = server.finish()
            self.assertNotIn("refusing connection", stderr)

    def test_devlist_export_and_import_errors(self):
        with MockServer() as server:
            with connect(server.port) as sock:
                sock.sendall(request_header(OP_REQ_DEVLIST))
                head = recv_exact(sock, 12)
                version, code, status, count = struct.unpack(">HHII", head)
                self.assertEqual((version, code, status, count), (USBIP_VERSION, OP_REP_DEVLIST, 0, 1))
                device = parse_device(recv_exact(sock, 312))
                self.assertEqual(device["path"], "/sys/devices/padlink/1-1")
                self.assertEqual(device["busid"], "1-1")
                self.assertEqual(device["busnum"], 1)
                self.assertEqual(device["devnum"], 2)
                self.assertEqual(device["speed"], 3)
                self.assertEqual((device["vendor"], device["product"]), (0x28DE, 0x1102))
                self.assertEqual(device["bcd_device"], 0x0110)
                self.assertEqual(device["device_class"], 0)
                self.assertEqual(device["device_subclass"], 0)
                self.assertEqual(device["device_protocol"], 0)
                self.assertEqual(device["configuration_value"], 1)
                self.assertEqual(device["num_configurations"], 1)
                self.assertEqual(device["num_interfaces"], 1)
                interface = recv_exact(sock, 4)
                self.assertEqual(interface, bytes([3, 0, 0, 0]))
                self.assertEqual(sock.recv(1), b"")

            with connect(server.port) as sock:
                sock.sendall(request_header(OP_REQ_IMPORT) + b"9-9".ljust(32, b"\0"))
                head = recv_exact(sock, 8)
                version, code, status = struct.unpack(">HHI", head)
                self.assertEqual((version, code, status), (USBIP_VERSION, OP_REP_IMPORT, 1))
                self.assertEqual(sock.recv(1), b"")

            with connect(server.port) as sock:
                sock.sendall(request_header(OP_REQ_DEVLIST))
                head = recv_exact(sock, 12)
                _, _, _, count = struct.unpack(">HHII", head)
                self.assertEqual(count, 1)

            _, stderr = server.finish()
            self.assertIn("import refused", stderr)

    def test_single_importer_and_release_on_disconnect(self):
        with MockServer() as server:
            first, status, raw = self.import_device(server.port)
            try:
                self.assertEqual(status, 0)
                device = parse_device(raw)
                self.assertEqual(device["busid"], "1-1")
                self.assertEqual((device["vendor"], device["product"]), (0x28DE, 0x1102))

                with connect(server.port) as sock:
                    sock.sendall(request_header(OP_REQ_DEVLIST))
                    head = recv_exact(sock, 12)
                    _, _, _, count = struct.unpack(">HHII", head)
                    self.assertEqual(count, 1)

                second, second_status, _ = self.import_device(server.port)
                second.close()
                self.assertEqual(second_status, 1)

                first.close()
                first = None

                third = None
                for _ in range(60):
                    candidate, candidate_status, _ = self.import_device(server.port)
                    if candidate_status == 0:
                        third = candidate
                        break
                    candidate.close()
                    time.sleep(0.05)
                self.assertIsNotNone(third, "device was not released after client disconnect")
                third.close()
            finally:
                if first is not None:
                    first.close()
                _, stderr = server.finish()
            self.assertEqual(stderr.count("claimed device 1-1"), 2)
            self.assertGreaterEqual(stderr.count("released device 1-1"), 2)
            self.assertIn("another client is attached", stderr)

    def test_disconnect_with_pending_transfer_releases_and_reclaims(self):
        with MockServer() as server:
            first, status, _ = self.import_device(server.port)
            try:
                self.assertEqual(status, 0)
                first.sendall(self.submit_header(0x9100, DIR_IN, 2, 8))
                time.sleep(0.05)
                first.close()
                first = None

                started = time.monotonic()
                third = None
                for _ in range(60):
                    candidate, candidate_status, _ = self.import_device(server.port)
                    if candidate_status == 0:
                        third = candidate
                        break
                    candidate.close()
                    time.sleep(0.05)
                elapsed = time.monotonic() - started
                self.assertIsNotNone(third, "device was not released with a pending transfer")
                self.assertLess(elapsed, 2.0)
                third.close()
            finally:
                if first is not None:
                    first.close()
                _, stderr = server.finish()
            self.assertEqual(stderr.count("claimed device 1-1"), 2)
            self.assertGreaterEqual(stderr.count("released device 1-1"), 2)
            self.assertNotIn("did not drain", stderr)

    def test_stop_with_pending_transfer_releases_claim(self):
        server = MockServer()
        sock, status, _ = self.import_device(server.port)
        try:
            self.assertEqual(status, 0)
            sock.sendall(self.submit_header(0x9200, DIR_IN, 2, 8))
            time.sleep(0.05)
            stdout, stderr = server.finish(terminate=True, sig=signal.SIGTERM)
            self.assertEqual(server.proc.returncode, 0)
            self.assertIn("claimed device 1-1", stderr)
            self.assertIn("released device 1-1", stderr)
            self.assertIn("stopped (signal)", stderr)
            self.assertNotIn("did not drain", stderr)
            sock.settimeout(2.0)
            self.assertEqual(sock.recv(1), b"")
        finally:
            sock.close()

    def test_submit_control_interrupt_and_unlink(self):
        with MockServer() as server:
            sock, status, _ = self.import_device(server.port)
            try:
                self.assertEqual(status, 0)
                self.assert_submit_ok(
                    sock,
                    0x101,
                    DIR_IN,
                    0,
                    18,
                    setup=struct.pack("<BBHHH", 0x80, 0x06, 0x0100, 0, 18),
                    expect_data=True,
                    expected_data=bytes(0x40 + i for i in range(18)),
                )
                self.assert_submit_ok(
                    sock,
                    0x102,
                    DIR_OUT,
                    0,
                    4,
                    setup=struct.pack("<BBHHH", 0x40, 0x01, 0, 0, 4),
                    out_data=b"\x01\x02\x03\x04",
                    expect_data=False,
                    expected_actual=4,
                )
                self.assert_submit_ok(
                    sock,
                    0x103,
                    DIR_OUT,
                    0,
                    0,
                    setup=struct.pack("<BBHHH", 0x00, 0x09, 1, 0, 0),
                    expect_data=False,
                    expected_actual=0,
                )
                self.assert_submit_ok(
                    sock,
                    0x104,
                    DIR_OUT,
                    3,
                    4,
                    out_data=b"\xde\xad\xbe\xef",
                    expect_data=False,
                    expected_actual=4,
                )
                self.assert_submit_ok(
                    sock,
                    0x105,
                    DIR_IN,
                    1,
                    8,
                    expect_data=True,
                    expected_data=b"\xde\xad\xbe\xef",
                )

                held_seq = 0x9001
                unlink_seq = 0x9002
                sock.sendall(self.submit_header(held_seq, DIR_IN, 2, 8))
                sock.sendall(self.unlink_header(unlink_seq, held_seq))
                reply = parse_ret_unlink(recv_exact(sock, 48))
                self.assertEqual(reply["command"], RET_UNLINK)
                self.assertEqual(reply["seqnum"], unlink_seq)
                self.assertEqual(reply["status"], -104)

                sock.settimeout(0.25)
                with self.assertRaises(socket.timeout):
                    sock.recv(1)
                sock.settimeout(3.0)

                missing_seq = 0x9003
                sock.sendall(self.unlink_header(missing_seq, held_seq))
                reply = parse_ret_unlink(recv_exact(sock, 48))
                self.assertEqual(reply["command"], RET_UNLINK)
                self.assertEqual(reply["seqnum"], missing_seq)
                self.assertEqual(reply["status"], 0)

                self.assert_submit_error(sock, 0x201, DIR_IN, 1, 8, num_packets=1, expected_status=-22)
                self.assert_submit_error(sock, 0x202, DIR_IN, 9, 8, expected_status=-32)
            finally:
                sock.close()
                _, stderr = server.finish()
            self.assertIn("claimed device 1-1", stderr)
            self.assertIn("released device 1-1", stderr)

    def test_stop_releases_claim(self):
        server = MockServer()
        sock, status, _ = self.import_device(server.port)
        try:
            self.assertEqual(status, 0)
            stdout, stderr = server.finish(terminate=True, sig=signal.SIGTERM)
            self.assertEqual(server.proc.returncode, 0)
            self.assertIn("listening on 127.0.0.1:", stdout)
            self.assertIn("claimed device 1-1", stderr)
            self.assertIn("released device 1-1", stderr)
            self.assertIn("stopped (signal)", stderr)
            sock.settimeout(2.0)
            self.assertEqual(sock.recv(1), b"")
        finally:
            sock.close()

    def test_unplug_releases_claim_and_stops(self):
        server = MockServer(extra_args=["--mock-unplug-after-ms", "250"])
        sock, status, _ = self.import_device(server.port)
        try:
            self.assertEqual(status, 0)
            stdout, stderr = server.finish(terminate=False, timeout=5.0)
            self.assertEqual(server.proc.returncode, 0)
            self.assertIn("claimed device 1-1", stderr)
            self.assertIn("released device 1-1", stderr)
            self.assertIn("stopped (device unplugged)", stderr)
            sock.settimeout(2.0)
            self.assertEqual(sock.recv(1), b"")
        finally:
            sock.close()

    def test_listen_address_refusals(self):
        cases = [
            ("0.0.0.0", "wildcard"),
            ("8.8.8.8", "only loopback"),
            ("127.0.0.2", "not assigned"),
            ("::", "IPv4"),
            ("localhost", "IPv4"),
        ]
        for address, expected in cases:
            with self.subTest(address=address):
                result = subprocess.run(
                    [
                        str(BINARY),
                        "share",
                        "--mock",
                        "--device",
                        "1-1",
                        "--listen",
                        address,
                        "--port",
                        "0",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=5,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("refusing --listen", result.stderr)
                self.assertIn(expected, result.stderr)

        result = subprocess.run(
            [str(BINARY), "share", "--mock", "--listen", "127.0.0.1", "--port", "0"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--device", result.stderr)

    # ---- helpers ----

    def import_device(self, port):
        sock = connect(port)
        sock.sendall(request_header(OP_REQ_IMPORT) + b"1-1".ljust(32, b"\0"))
        head = recv_exact(sock, 8)
        version, code, status = struct.unpack(">HHI", head)
        if (version, code) != (USBIP_VERSION, OP_REP_IMPORT):
            sock.close()
            raise AssertionError(f"unexpected IMPORT reply {version:#x} {code:#x}")
        raw = recv_exact(sock, 312) if status == 0 else b""
        return sock, status, raw

    def submit_header(self, seq, direction, endpoint, buffer_length, setup=b"\0" * 8,
                      num_packets=0, flags=0, start_frame=0, interval=0):
        return (
            struct.pack(">IIIII", CMD_SUBMIT, seq, 0, direction, endpoint)
            + struct.pack(
                ">IIIII",
                flags,
                buffer_length,
                start_frame,
                num_packets & 0xFFFFFFFF,
                interval,
            )
            + setup
        )

    def unlink_header(self, seq, target):
        return struct.pack(">IIIII", CMD_UNLINK, seq, 0, 0, 0) + struct.pack(">I", target) + b"\0" * 24

    def read_ret_submit(self, sock, expect_data):
        reply = parse_ret_submit(recv_exact(sock, 48))
        self.assertEqual(reply["command"], RET_SUBMIT)
        self.assertEqual(reply["devid"], 0)
        self.assertEqual(reply["direction"], 0)
        self.assertEqual(reply["endpoint"], 0)
        self.assertEqual(reply["start_frame"], 0)
        self.assertEqual(reply["error_count"], 0)
        data = recv_exact(sock, reply["actual_length"]) if expect_data and reply["actual_length"] > 0 else b""
        return reply, data

    def assert_submit_ok(self, sock, seq, direction, endpoint, buffer_length, setup=b"\0" * 8,
                         out_data=None, expect_data=False, expected_data=None,
                         expected_status=0, expected_actual=None):
        sock.sendall(
            self.submit_header(seq, direction, endpoint, buffer_length, setup=setup)
            + (out_data or b"")
        )
        reply, data = self.read_ret_submit(sock, expect_data)
        self.assertEqual(reply["seqnum"], seq)
        self.assertEqual(reply["status"], expected_status)
        if expected_actual is not None:
            self.assertEqual(reply["actual_length"], expected_actual)
        if expected_data is not None:
            self.assertEqual(data, expected_data)
            self.assertEqual(reply["actual_length"], len(expected_data))
        return reply, data

    def assert_submit_error(self, sock, seq, direction, endpoint, buffer_length,
                            num_packets=0, expected_status=-22):
        sock.sendall(
            self.submit_header(seq, direction, endpoint, buffer_length, num_packets=num_packets)
        )
        reply, _ = self.read_ret_submit(sock, expect_data=False)
        self.assertEqual(reply["seqnum"], seq)
        self.assertEqual(reply["status"], expected_status)
        self.assertEqual(reply["actual_length"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
