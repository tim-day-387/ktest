#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""
Answer LNet pings as the passive side of socklnd connections.

A kernel ksocklnd that is told to ping this node connects to the acceptor
port, sends its connreq and HELLO, and gets a HELLO and the ping reply
back. With --tls-cert the connection becomes a TLS session after the
connreq, which is what a ksocklnd loaded with tls=1 does as the active
side; with --tls-ca the peer also has to present a certificate that the
CA signed.

Everything about LNet comes from lustre_tcp_client.py, next to this file.
"""

import argparse
import logging
import socket
import ssl
import sys
import threading
import time

import lustre_tcp_client as ltc

log = logging.getLogger("lustre")

SOCKLND_CONN_BULK_IN = 2
SOCKLND_CONN_BULK_OUT = 3
# ksocknal_invert_type(): what the passive side calls the connection
INVERT_TYPE = {
    SOCKLND_CONN_BULK_IN: SOCKLND_CONN_BULK_OUT,
    SOCKLND_CONN_BULK_OUT: SOCKLND_CONN_BULK_IN,
}


def serve(conn, addr, ctx, incarnation, seconds, timeout):
    """One connection: connreq, TLS, HELLO, then pings until it goes idle."""
    lnd = ltc.SockLND(addr[0], timeout=timeout)
    lnd.incarnation = incarnation
    conn.settimeout(timeout)
    lnd.sock = conn
    try:
        magic, _version, nid = ltc.ACCEPTOR_CONNREQ.unpack(
            lnd._recv(ltc.ACCEPTOR_CONNREQ.size)
        )
        if magic != ltc.LNET_PROTO_ACCEPTOR_MAGIC:
            raise ConnectionError(f"bad connreq magic {magic:#x}")
        lnd.nid = nid

        if ctx:
            lnd.sock = ctx.wrap_socket(conn, server_side=True)
            cert = lnd.sock.getpeercert()
            log.info(
                "TLS: %s, %s, peer certificate: %s",
                lnd.sock.version(),
                lnd.sock.cipher()[0],
                cert.get("subject") if cert else None,
            )

        (
            magic,
            version,
            src_nid,
            _dst_nid,
            src_pid,
            _dst_pid,
            src_inc,
            _dst_inc,
            ctype,
            nips,
        ) = ltc.KSOCK_HELLO_NID4.unpack(lnd._recv(ltc.KSOCK_HELLO_NID4.size))
        if magic != ltc.LNET_PROTO_MAGIC:
            raise ConnectionError(f"bad HELLO magic {magic:#x}")
        if version != ltc.KSOCK_PROTO_V3:
            raise ConnectionError(f"socklnd protocol V{version}, wanted V3")
        if nips:
            lnd._recv(4 * nips)
        lnd.peer_nid = src_nid
        lnd.peer_pid = src_pid
        log.info(
            "HELLO from %s, connection type %d", ltc.nidstr(src_nid), ctype
        )

        lnd._send(
            ltc.KSOCK_HELLO_NID4.pack(
                ltc.LNET_PROTO_MAGIC,
                ltc.KSOCK_PROTO_V3,
                lnd.nid,
                src_nid,
                lnd.pid,
                src_pid,
                incarnation,
                src_inc,
                INVERT_TYPE.get(ctype, ctype),
                0,
            )
        )
        lnd.idle(seconds)
    except (OSError, ValueError) as e:
        log.error("connection from %s: %s", addr[0], e)
    finally:
        lnd.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__.strip().split("\n")[0])
    ap.add_argument("--port", type=int, default=ltc.LNET_ACCEPTOR_PORT)
    ap.add_argument("--seconds", type=float, default=300, help="how long to serve")
    ap.add_argument("--timeout", type=float, default=20)
    ap.add_argument("--tls-cert", metavar="FILE", help="certificate, PEM")
    ap.add_argument("--tls-key", metavar="FILE", help="its private key")
    ap.add_argument("--tls-ca", metavar="FILE", help="demand a peer certificate")
    args = ap.parse_args()

    logging.basicConfig(
        level=logging.INFO, format="%(asctime)s %(message)s", stream=sys.stderr
    )

    ctx = None
    if args.tls_cert:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(args.tls_cert, args.tls_key)
        # ksocklnd reads its HELLO without a control buffer, so a session
        # ticket (a handshake record) in front of ours is an I/O error to
        # it. tlshd does not send tickets either.
        ctx.num_tickets = 0
        if args.tls_ca:
            ctx.load_verify_locations(args.tls_ca)
            ctx.verify_mode = ssl.CERT_REQUIRED

    incarnation = time.time_ns()
    deadline = time.monotonic() + args.seconds
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("", args.port))
    srv.listen(16)
    log.info("listening on port %d", args.port)

    while time.monotonic() < deadline:
        srv.settimeout(max(deadline - time.monotonic(), 0.1))
        try:
            conn, addr = srv.accept()
        except socket.timeout:
            break
        log.info("connection from %s:%d", *addr)
        threading.Thread(
            target=serve,
            args=(conn, addr, ctx, incarnation, args.seconds, args.timeout),
            daemon=True,
        ).start()
    return 0


if __name__ == "__main__":
    sys.exit(main())
