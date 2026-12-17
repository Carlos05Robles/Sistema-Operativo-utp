import socket

srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
srv.bind(("0.0.0.0", 5001))
print("[UDP] escuchando en 5001")
while True:
    data, addr = srv.recvfrom(1024)
    srv.sendto(data, addr)
