#!/usr/bin/env python3
"""Regression tests for toolchain/9p-server.py."""

import contextlib
import importlib.util
import os
import socket
import stat
import struct
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

_SERVER_PATH = Path(__file__).with_name("9p-server.py")
_spec = importlib.util.spec_from_file_location("ninep_server", _SERVER_PATH)
server = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(server)


class ServerTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        client, server_sock = socket.socketpair()
        self.client = client
        self.server_sock = server_sock
        self.conn = server.Conn(server_sock, self.root)
        self.thread = threading.Thread(target=self.conn.handle, daemon=True)
        self.thread.start()
        self.next_tag = 0

    def tearDown(self):
        self.client.close()
        self.thread.join(timeout=2)
        for f in self.conn.open_files.values():
            f.close()
        self.server_sock.close()
        self.tmp.cleanup()

    def _recv_exact(self, count):
        data = b""
        while len(data) < count:
            chunk = self.client.recv(count - len(data))
            if not chunk:
                raise EOFError("server closed connection")
            data += chunk
        return data

    def rpc(self, mtype, body):
        self.next_tag += 1
        tag = self.next_tag
        self.client.sendall(
            struct.pack("<I B H", 7 + len(body), mtype, tag) + body)
        (size,) = struct.unpack("<I", self._recv_exact(4))
        msg = self._recv_exact(size - 4)
        rtype = msg[0]
        (rtag,) = struct.unpack_from("<H", msg, 1)
        self.assertEqual(rtag, tag)
        return rtype, msg[3:]

    def attach(self, fid=0):
        body = (struct.pack("<I I", fid, server.NOFID) +
                server.pack_str("root") + server.pack_str("") +
                struct.pack("<I", os.getuid()))
        rtype, _ = self.rpc(server.TATTACH, body)
        self.assertEqual(rtype, server.RATTACH)

    def create(self, fid, name, flags=server.O_RDWR, mode=0o644):
        body = (struct.pack("<I", fid) + server.pack_str(name) +
                struct.pack("<I I I", flags, mode, os.getgid()))
        rtype, _ = self.rpc(server.TLCREATE, body)
        self.assertEqual(rtype, server.RLCREATE)

    def write(self, fid, offset, data):
        body = struct.pack("<I Q I", fid, offset, len(data)) + data
        rtype, payload = self.rpc(server.TWRITE, body)
        self.assertEqual(rtype, server.RWRITE)
        self.assertEqual(struct.unpack("<I", payload)[0], len(data))

    def setattr(self, fid, valid, mode=0, uid=0, gid=0, size=0,
                atime_sec=0, atime_nsec=0, mtime_sec=0, mtime_nsec=0):
        body = struct.pack(
            "<I I I I I Q Q Q Q Q", fid, valid, mode, uid, gid, size,
            atime_sec, atime_nsec, mtime_sec, mtime_nsec)
        return self.rpc(server.TSETATTR, body)

    def fsync(self, fid, datasync=0):
        return self.rpc(server.TFSYNC, struct.pack("<I I", fid, datasync))

    def assert_rerror(self, response, errno):
        rtype, payload = response
        self.assertEqual(rtype, server.RERROR)
        (nlen,) = struct.unpack_from("<H", payload, 0)
        (rerrno,) = struct.unpack_from("<I", payload, 2 + nlen)
        self.assertEqual(rerrno, errno)

    def _new_file(self, fid, name="f", data=b"ABCDEF"):
        self.attach(fid)
        self.create(fid, name)
        if data:
            self.write(fid, 0, data)
        return self.root / name


class TsetattrTest(ServerTestCase):
    def test_size_only_truncate_and_extend(self):
        path = self._new_file(1)
        rtype, payload = self.setattr(1, server.SETATTR_SIZE, size=2)
        self.assertEqual((rtype, payload), (server.RSETATTR, b""))
        self.assertEqual(path.read_bytes(), b"AB")

        self.setattr(1, server.SETATTR_SIZE, size=5)
        self.assertEqual(path.read_bytes(), b"AB\0\0\0")

        self.setattr(1, server.SETATTR_SIZE, size=0)
        self.assertEqual(path.read_bytes(), b"")

    def test_mode_only(self):
        path = self._new_file(1)
        os.chmod(path, 0o644)
        rtype, payload = self.setattr(1, server.SETATTR_MODE, mode=0o640)
        self.assertEqual((rtype, payload), (server.RSETATTR, b""))
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o640)

    def test_uid_gid_non_leading_mask(self):
        path = self._new_file(1)
        with mock.patch.object(server.os, "chown") as chown:
            rtype, payload = self.setattr(
                1, server.SETATTR_UID | server.SETATTR_GID, uid=1234, gid=5678)
        self.assertEqual((rtype, payload), (server.RSETATTR, b""))
        chown.assert_called_once_with(path, 1234, 5678)

    def test_utimens_explicit_and_now(self):
        path = self._new_file(1)
        os.utime(path, ns=(1600000000_000000000, 1600000000_000000000))

        atime_ns = 1700000000_123456789
        mtime_ns = 1700000100_987654321
        valid = (server.SETATTR_ATIME | server.SETATTR_ATIME_SET |
                 server.SETATTR_MTIME | server.SETATTR_MTIME_SET)
        rtype, payload = self.setattr(
            1, valid,
            atime_sec=atime_ns // 1_000_000_000,
            atime_nsec=atime_ns % 1_000_000_000,
            mtime_sec=mtime_ns // 1_000_000_000,
            mtime_nsec=mtime_ns % 1_000_000_000)
        self.assertEqual((rtype, payload), (server.RSETATTR, b""))
        st = path.stat()
        self.assertEqual(st.st_atime_ns, atime_ns)
        self.assertEqual(st.st_mtime_ns, mtime_ns)

        before = 1700000200_000000000
        rtype, payload = self.setattr(
            1, server.SETATTR_ATIME, atime_sec=0, atime_nsec=0)
        self.assertEqual((rtype, payload), (server.RSETATTR, b""))
        st = path.stat()
        self.assertGreater(st.st_atime_ns, before)
        self.assertEqual(st.st_mtime_ns, mtime_ns)

    def test_combined_masks(self):
        path = self._new_file(1)
        os.chmod(path, 0o644)
        valid = (server.SETATTR_MODE | server.SETATTR_SIZE |
                 server.SETATTR_ATIME | server.SETATTR_ATIME_SET |
                 server.SETATTR_MTIME | server.SETATTR_MTIME_SET)
        rtype, payload = self.setattr(
            1, valid, mode=0o600, size=3,
            atime_sec=1700000000, atime_nsec=1,
            mtime_sec=1700000001, mtime_nsec=2)
        self.assertEqual((rtype, payload), (server.RSETATTR, b""))
        st = path.stat()
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        self.assertEqual(st.st_atime_ns, 1700000000_000000001)
        self.assertEqual(st.st_mtime_ns, 1700000001_000000002)
        self.assertEqual(path.read_bytes(), b"ABC")


class TfsyncTest(ServerTestCase):
    def test_fsync_and_fdatasync_succeed(self):
        path = self._new_file(1)
        calls = []
        real_fsync = os.fsync
        real_fdatasync = getattr(os, "fdatasync", None)

        def fake_fsync(fd):
            calls.append("fsync")
            real_fsync(fd)

        def fake_fdatasync(fd):
            calls.append("fdatasync")
            real_fdatasync(fd)

        with contextlib.ExitStack() as stack:
            stack.enter_context(mock.patch.object(
                server.os, "fsync", side_effect=fake_fsync))
            if real_fdatasync is not None:
                stack.enter_context(mock.patch.object(
                    server.os, "fdatasync", side_effect=fake_fdatasync))
            rtype, payload = self.fsync(1, 0)
            self.assertEqual((rtype, payload), (server.RFSYNC, b""))
            if real_fdatasync is not None:
                rtype, payload = self.fsync(1, 1)
                self.assertEqual((rtype, payload), (server.RFSYNC, b""))
        self.assertEqual(calls, ["fsync", "fdatasync"]
                         if real_fdatasync is not None else ["fsync"])
        self.assertEqual(path.read_bytes(), b"ABCDEF")

    def test_fsync_unopened_fid(self):
        self.attach(0)
        self.assert_rerror(self.fsync(42, 0), 9)

    def test_fsync_os_error_is_reported(self):
        self._new_file(1)
        with mock.patch.object(
                server.os, "fsync",
                side_effect=OSError(5, "Input/output error")):
            response = self.fsync(1, 0)
        self.assert_rerror(response, 5)


if __name__ == "__main__":
    unittest.main()
