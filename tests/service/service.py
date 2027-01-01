"""Two made-up services for the tests, nothing of them comes from a real product.

panel <port> [<certificate> <key>]   answers /api only to the right token (TOKEN); with a certificate it speaks HTTPS
page                                 asks the panel once at its start, with its token, and ends if that fails
"""
import http.server
import os
import ssl
import sys
import time
import urllib.request

STARTED = "/dev/shm/connected"  # in memory: a container that starts again begins without it


class Panel(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body, code = "hello", 200
        if self.path == "/api":
            if self.headers.get("Authorization") == "Bearer " + os.environ["TOKEN"]:
                body = os.environ.get("VERSION") or open("/version").read().strip()
            else:
                body, code = "wrong token", 401
        elif self.path.startswith(("/raw?", "/SlopMole/")):  # plays the page "Raw" of GitHub, by an address with a token and by the public one
            if os.path.exists(os.environ["RAW"]):
                body = open(os.environ["RAW"], encoding="utf-8").read()
            else:
                body, code = "404: Not Found", 404
        body = body.encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))  # without it the curl of Ubuntu 22.04 takes the end for a broken connection
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):  # the path and the answer, never the token
        print(self.path.split("?")[0], args[2] if len(args) > 2 else "")


if sys.argv[1] == "panel":
    server = http.server.ThreadingHTTPServer(("0.0.0.0", int(sys.argv[2])), Panel)
    if len(sys.argv) > 3:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(sys.argv[3], sys.argv[4])
        server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()

request = urllib.request.Request(os.environ["REMNAWAVE_PANEL_URL"] + "/api")
request.add_header("Authorization", "Bearer " + os.environ["REMNAWAVE_API_TOKEN"])
answer = urllib.request.urlopen(request, timeout=10, context=ssl._create_unverified_context()).read().decode()
print("Connected to Remnawave v" + answer)
open(STARTED, "w").close()
time.sleep(10**6)
