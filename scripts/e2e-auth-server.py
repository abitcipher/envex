"""A stand-in auth service for scripts/e2e.sh (forward auth), on port 8000.

GET /check: with the cookie envex_e2e=ok it answers 200 with Remote-User
and a refreshed cookie; otherwise 302 to a login page that records the
forwarded URL and method, with two Set-Cookie headers. Nothing else.
"""
import http.server


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        h = {k.lower(): v for k, v in self.headers.items()}
        if self.path != "/check":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if "envex_e2e=ok" in h.get("cookie", ""):
            self.send_response(200)
            self.send_header("Remote-User", "e2e-user")
            self.send_header("Set-Cookie", "refreshed=1; Path=/")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        rd = h.get("x-forwarded-proto", "") + "://" + h.get("x-forwarded-host", "") + h.get("x-forwarded-uri", "")
        body = b"please sign in\n"
        self.send_response(302)
        self.send_header("Location", "https://login.example/?rd=" + rd + "&m=" + h.get("x-forwarded-method", ""))
        self.send_header("Set-Cookie", "a=1; Path=/")
        self.send_header("Set-Cookie", "b=2; Path=/")
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("", 8000), Handler).serve_forever()
