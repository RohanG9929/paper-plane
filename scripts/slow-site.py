#!/usr/bin/env python3
"""Serve a folder like a slow video site: a wait before each answer, then a limited rate.

For scripts/measure-speed.sh. Prints "PORT <n>" once listening.
"""
import argparse
import http.server
import pathlib
import time


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        file = self.server.folder / pathlib.Path(self.path.split("?")[0]).name
        time.sleep(self.server.wait)
        if not file.is_file():
            self.send_error(404)
            return
        body = file.read_bytes()
        kind = "application/vnd.apple.mpegurl" if file.suffix == ".m3u8" else "video/mp2t"
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        step = 32 * 1024
        started = time.monotonic()
        try:
            for offset in range(0, len(body), step):
                self.wfile.write(body[offset:offset + step])
                behind = started + (offset + step) / self.server.rate - time.monotonic()
                if behind > 0:
                    time.sleep(behind)
        except OSError:
            self.close_connection = True

    def log_message(self, format, *args):
        pass


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("folder", type=pathlib.Path)
parser.add_argument("--wait", type=float, default=0.25, help="seconds before each answer")
parser.add_argument("--rate", type=float, default=3e6, help="bytes a second, for each connection")
options = parser.parse_args()
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
server.folder, server.wait, server.rate = options.folder, options.wait, options.rate
print(f"PORT {server.server_address[1]}", flush=True)
server.serve_forever()
