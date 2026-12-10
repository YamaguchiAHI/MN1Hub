# テスト用の中継アプリ：WATCH にだけ答える。本体にもシリアルポートにも触れない。
#   python3 -I fake_relay.py <ポート>
# - "MN1BRIDGE/1 WATCH" → "PRESENT TEST-1" を返し、つないだままにする
# - "TEST ABSENT" → 見張りの全員に "ABSENT" を送る
import socket, sys, threading

port = int(sys.argv[1])
watchers = []
lock = threading.Lock()

def serve(conn):
    f = conn.makefile("rb")
    line = f.readline().decode().strip()
    if line == "MN1BRIDGE/1 WATCH":
        with lock:
            watchers.append(conn)
        conn.sendall(b"PRESENT TEST-1\n")
        f.read()  # 相手が閉じるまで待つ
    elif line == "TEST ABSENT":
        with lock:
            for w in watchers:
                try:
                    w.sendall(b"ABSENT\n")
                except OSError:
                    pass
        conn.close()
    else:
        conn.sendall(b"ERR protocol\n")
        conn.close()

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", port))
server.listen()
print("ready", flush=True)
while True:
    c, _ = server.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
