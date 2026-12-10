"""Loopback-only SMTP test peer. It drops the final DATA acknowledgement."""
import socketserver


class MailPeer(socketserver.StreamRequestHandler):
    def respond(self, reply):
        self.wfile.write(reply + b"\r\n")

    def handle(self):
        self.respond(b"220 localhost fixture")
        in_data = False
        while line := self.rfile.readline(65536):
            if in_data:
                if line == b".\r\n":
                    return
                continue
            command = line.strip().upper()
            if command.startswith((b"EHLO ", b"HELO ")):
                self.respond(b"250-localhost")
                self.respond(b"250 AUTH LOGIN PLAIN")
            elif command.startswith(b"AUTH LOGIN"):
                if command == b"AUTH LOGIN":
                    self.respond(b"334 VXNlcm5hbWU6")
                    self.rfile.readline(4096)
                self.respond(b"334 UGFzc3dvcmQ6")
                self.rfile.readline(4096)
                self.respond(b"235 Authentication successful")
            elif command.startswith(b"AUTH PLAIN"):
                if command == b"AUTH PLAIN":
                    self.respond(b"334 ")
                    self.rfile.readline(4096)
                self.respond(b"235 Authentication successful")
            elif command.startswith(b"DATA"):
                in_data = True
                self.respond(b"354 End data with a dot")
            elif command.startswith(b"QUIT"):
                self.respond(b"221 Bye")
                return
            else:
                self.respond(b"250 OK")


class FixtureServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


with FixtureServer(("127.0.0.1", 48026), MailPeer) as fixture:
    fixture.serve_forever()
