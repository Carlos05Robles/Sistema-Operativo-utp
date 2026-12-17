# Parcial #1, Bandit, comandos en orden

Antes de empezar, en la terminal de la VM:

```
source bandit_helper.sh
```

Regla para cada nivel: `entrar N`, escribir la contraseña, `clear`, pegar los comandos, 📸 captura, `exit`.
La contraseña que sale en cada nivel es la de `entrar` del siguiente.

---

## Nivel 0
```
entrar 0          # contraseña: bandit0  (si pregunta por el host, escribe yes)
```
📸 Captura con el prompt personalizado ya dentro de bandit0. No salgas.

## Nivel 0 → 1  (sigues en bandit0)
```
ls
cat readme
```
📸 Captura y `exit`

## Nivel 1 → 2
```
entrar 1
cat ./-
```
📸 Captura y `exit`

## Nivel 2 → 3
```
entrar 2
ls
cat -- "--spaces in this filename--"
```
📸 Captura y `exit`

## Nivel 3 → 4
```
entrar 3
ls -la inhere
cat inhere/...Hiding-From-You
```
📸 Captura y `exit`

## Nivel 4 → 5
```
entrar 4
file ./inhere/*
cat ./inhere/-file07          # el que file marque como ASCII text
```
📸 Captura y `exit`

## Nivel 5 → 6
```
entrar 5
find ./inhere -type f -size 1033c ! -executable
cat ./inhere/maybehere07/.file2   # la ruta que devuelva find
```
📸 Captura y `exit`

## Nivel 6 → 7
```
entrar 6
find / -user bandit7 -group bandit6 -size 33c 2>/dev/null
cat /var/lib/dpkg/info/bandit7.password
```
📸 Captura y `exit`

## Nivel 7 → 8
```
entrar 7
grep millionth data.txt
```
📸 Captura y `exit`

## Nivel 8 → 9
```
entrar 8
sort data.txt | uniq -u
```
📸 Captura y `exit`

## Nivel 9 → 10
```
entrar 9
strings data.txt | grep "=="
```
📸 Captura y `exit`

## Nivel 10 → 11
```
entrar 10
base64 -d data.txt
```
📸 Captura y `exit`

## Nivel 11 → 12
```
entrar 11
cat data.txt | tr 'A-Za-z' 'N-ZA-Mn-za-m'
```
📸 Captura y `exit`

## Nivel 12 → 13
```
entrar 12
cd $(mktemp -d)
cp ~/data.txt .
xxd -r data.txt > data
mv data data.gz && gzip -d data.gz
bzip2 -d data
mv data.out data.gz && gzip -d data.gz
tar -xf data
tar -xf data5.bin
bzip2 -d data6.bin
tar -xf data6.bin.out
mv data8.bin data8.gz && gzip -d data8.gz
cat data8
```
Si un nombre no coincide, usa `file *` y descomprime según el formato.
📸 Captura (si no cabe, dos) y `exit`

## Nivel 13 → 14  (desde la VM)
```
scp -P 2220 bandit13@bandit.labs.overthewire.org:sshkey.private .   # contraseña de bandit13
entrar_llave sshkey.private 14
cat /etc/bandit_pass/bandit14
```
📸 Captura. NO salgas, sigue el 14 → 15.

## Nivel 14 → 15  (sigues en bandit14)
```
cat /etc/bandit_pass/bandit14 | nc localhost 30000
```
📸 Captura y `exit`

## Nivel 15 → 16
```
entrar 15
cat /etc/bandit_pass/bandit15 | openssl s_client -connect localhost:30001 -quiet
```
📸 Captura y `exit`

## Nivel 16 → 17
```
entrar 16
nmap -sV -p 31000-32000 localhost
cat /etc/bandit_pass/bandit16 | openssl s_client -connect localhost:31790 -quiet
```
Usa el puerto SSL que no sea echo. Copia la llave completa (de -----BEGIN a -----END ... KEY-----).
📸 Captura y `exit`

Ya en la VM:
```
nano bandit17.key             # pegar llave, Ctrl+O, Enter, Ctrl+X
entrar_llave bandit17.key 17
cat /etc/bandit_pass/bandit17
```
📸 Captura. NO salgas, sigue el 17 → 18.

## Nivel 17 → 18  (sigues en bandit17)
```
diff passwords.old passwords.new     # la clave es la línea con >
```
📸 Captura y `exit`

## Nivel 18 → 19  (desde la VM, NO uses entrar)
```
ssh bandit18@bandit.labs.overthewire.org -p 2220 cat readme
```
📸 Captura

## Nivel 19 → 20
```
entrar 19
ls -l bandit20-do
./bandit20-do cat /etc/bandit_pass/bandit20
```
📸 Captura y `exit`

## Nivel 20 → 21
```
entrar 20
echo -n "$(cat /etc/bandit_pass/bandit20)" | nc -l -p 4444 &
./suconnect 4444
```
📸 Captura y `exit`
