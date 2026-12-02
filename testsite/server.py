# Macro 시험장: python3 testsite/server.py → http://127.0.0.1:8780
# 클릭·끌기·스크롤·키 입력 화면과, 로그인 쿠키가 있어야 받아 주는 선착순 신청 서버(요청 보내기 시험용)
import json, secrets, time, pathlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HTML = pathlib.Path(__file__).with_name("index.html")
sessions, log, state = set(), [], {"open": 0.0}

class H(BaseHTTPRequestHandler):
    def reply(self, code, obj, headers=()):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        for k, v in headers: self.send_header(k, v)
        self.end_headers(); self.wfile.write(b)

    def sid(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == "sid" and v in sessions: return v

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        try: return json.loads(self.rfile.read(n) or b"{}")
        except ValueError: return {}

    def do_GET(self):
        if self.path == "/":
            b = HTML.read_bytes()
            self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8"); self.end_headers()
            self.wfile.write(b)
        elif self.path == "/api/state":
            self.reply(200, {"login": bool(self.sid()), "open": state["open"], "log": log[-50:]})
        else: self.reply(404, {"msg": "없음"})

    def do_POST(self):
        now = time.time()
        if self.path == "/api/login":
            s = secrets.token_hex(8); sessions.add(s)
            self.reply(200, {"msg": "로그인함"}, [("Set-Cookie", f"sid={s}; Path=/; HttpOnly; SameSite=Lax")])
        elif self.path == "/api/logout":
            sessions.discard(self.sid())
            self.reply(200, {"msg": "로그아웃함(예전 쿠키는 이제 안 통함)"})
        elif self.path == "/api/open":
            state["open"] = float(self.body().get("at") or 0); log.clear()
            self.reply(200, {"msg": "열리는 시각 정함, 기록 지움"})
        elif self.path == "/api/apply":
            if not self.sid(): return self.reply(401, {"msg": "로그인 안 됨(쿠키 없음·만료)"})
            if now < state["open"]: return self.reply(400, {"msg": f"아직 안 열림({state['open'] - now:.3f}초 남음)"})
            log.append({"t": now, "rank": len(log) + 1, "late": round((now - state["open"]) * 1000) if state["open"] else None})
            self.reply(200, {"msg": f"{len(log)}번째로 신청됨"})
        else: self.reply(404, {"msg": "없음"})

    def log_message(self, *a): pass

if __name__ == "__main__":
    print("Macro 시험장: http://127.0.0.1:8780")
    ThreadingHTTPServer(("127.0.0.1", 8780), H).serve_forever()
