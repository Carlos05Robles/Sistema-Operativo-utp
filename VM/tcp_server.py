import socket, time

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", 5000))
srv.listen(5)
print("[TCP] escuchando en 5000")
while True:
    conn, addr = srv.accept()
    print(f"[TCP] conexión de {addr}")
    with conn:
        while True:
            data = conn.recv(1024)
            if not data:
                break
            conn.sendall(data)
        time.sleep(1)
    print(f"[TCP] conexión cerrada {addr}")
