# Laboratorio 11, AuditHub, comandos en orden

Copia solo las líneas de comandos, nunca las líneas con ```.
Antes de cada 📸 corre `clear` y luego `hora`, así cada captura lleva la hora del hallazgo.

---

## 0. Preparación (VM con Ubuntu 24.04)

```
git clone https://github.com/isaca0315/audithub-devsecops-lab.git ~/lab11
cd ~/lab11
cp /vagrant/lab11/lab11_helper.sh .      # o la ruta donde esté el helper en tu VM
sed -i 's/\r$//' lab11_helper.sh
source lab11_helper.sh
docker compose version
```
Si falta Docker o Compose v2: `sudo sh scripts/install-tools.sh`, luego cierra sesión (`exit`), vuelve a entrar y repite `cd ~/lab11 && source lab11_helper.sh`.

Guarda las credenciales originales para la verificación final (no se publican):
```
grep -E '^(POSTGRES_PASSWORD|MASTER_KEY)=' .env > ~/credenciales_viejas.env
```

---

## 1. Estado normal

```
clear; hora
docker compose up -d --build
docker compose ps
```
Espera unos 30 s y repite `docker compose ps` hasta ver los tres en **healthy**.
📸 Captura 1: `docker compose ps` con los tres healthy.

```
clear; hora
curl -s http://localhost:3100/health; echo
curl -s http://localhost:3100/events | python3 -m json.tool
```
📸 Captura 2: /health y /events. **Marca 4** aparece en el evento con `note`.

---

## 2. Superficie expuesta

```
clear; hora
docker compose ps --format 'table {{.Name}}\t{{.Ports}}'
ss -ltn | grep 3100
curl -s -o /dev/null -w "/health %{http_code}\n" http://localhost:3100/health
curl -s -o /dev/null -w "/events %{http_code}\n" http://localhost:3100/events
curl -s -o /dev/null -w "/admin %{http_code}\n" http://localhost:3100/admin
curl -s -o /dev/null -w "/debug %{http_code}\n" http://localhost:3100/debug
curl -s -o /dev/null -w "/debug/config %{http_code}\n" http://localhost:3100/debug/config
```
📸 Captura 3: solo el puerto 3100 en 127.0.0.1 y la ruta /debug/config con 200.

---

## 3. Reproducción de la fuga

```
clear; hora
curl -i -s http://localhost:3100/debug/config | head -12 | cut -c1-150 | enmascarar
```
📸 Captura 4: código HTTP 200 sin autenticación.

```
clear; hora
curl -s http://localhost:3100/debug/config | python3 -m json.tool | grep -E 'PASSWORD|MASTER_KEY|PGUSER|PGHOST|PGDATABASE|POSTGRES_|FLAG' | enmascarar
```
📸 Captura 5: variables sensibles enmascaradas. **Marca 1** (`AUDITHUB_FLAG_DEBUG`).

```
clear; hora
docker compose logs api --tail 30 | enmascarar
```
📸 Captura 6: línea `[bootstrap] master key cargada` enmascarada. **Marca 2**.

```
clear; hora
docker compose logs proxy --tail 20 | grep debug
```
📸 Captura 7: línea del access log con hora, `GET /debug/config` y `200`.

```
clear; hora
docker inspect audithub-api --format '{{range .Config.Env}}{{println .}}{{end}}' | enmascarar
```
📸 Captura 8: entorno efectivo del contenedor.

```
clear; hora
docker compose exec -T -e PGPASSWORD=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2) db \
  psql -h db -U audit -d audithub -c '\dt'
```
📸 Captura 9: las credenciales filtradas sirven por red (tabla `events`).

---

## 4. Alcance en el sistema operativo

```
clear; hora
docker compose exec -T api id
docker inspect audithub-api --format '{{.LogPath}}'
docker inspect audithub-api --format '{{.LogPath}}' > ~/log_viejo.txt
sudo grep -c "master key cargada" "$(cat ~/log_viejo.txt)"
```
📸 Captura 10: UID 1000 (node), ruta del log y que el secreto está escrito en el disco del host.

```
clear; hora
docker compose exec -T proxy head -1 /etc/nginx/conf.d/default.conf
docker image inspect audithub-api --format '{{json .Config.Labels}}'
```
📸 Captura 11: **Marca 3** (configuración del proxy) y **Marca 5** (etiqueta de la imagen).

---

## 5. Corrección

Quitar la ruta de depuración y la línea del log que imprime la master key:
```
clear; hora
sed -i "/app.get('\/debug\/config'/,/^});/d" app/server.js
sed -i 's|console.log(`\[bootstrap\].*|console.log("[bootstrap] configuracion cargada");|' app/server.js
grep -n "debug\|bootstrap" app/server.js
```
📸 Captura 12: ya no existe `/debug/config` y el bootstrap no imprime la clave.

## 6. Rotación de credenciales

```
clear; hora
NEW_PG=$(openssl rand -hex 16)
NEW_MK=audithub_lab_$(openssl rand -hex 16)
docker compose exec -T db psql -U audit -d audithub -c "ALTER USER audit WITH PASSWORD '$NEW_PG';"
sed -i "s/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=$NEW_PG/" .env
sed -i "s/^MASTER_KEY=.*/MASTER_KEY=$NEW_MK/" .env
grep -E '^(POSTGRES_PASSWORD|MASTER_KEY)=' .env | enmascarar
docker compose up -d --build --force-recreate api proxy
docker compose ps
```
Espera a que los tres estén healthy (repite `docker compose ps`).
📸 Captura 13: `ALTER ROLE`, valores nuevos enmascarados y stack healthy.

---

## 7. Verificación

```
clear; hora
curl -i -s http://localhost:3100/debug/config | head -1
curl -s http://localhost:3100/health; echo
curl -s -o /dev/null -w "/events %{http_code}\n" http://localhost:3100/events
curl -s -o /dev/null -w "/ %{http_code}\n" http://localhost:3100/
docker compose logs proxy --tail 5 | grep debug
```
📸 Captura 14: /debug/config 404, /health ok, /events y / con 200, y el proxy registra el 404.

```
clear; hora
docker compose logs api | enmascarar
docker compose logs api | grep -c "master key cargada"
sudo test -f "$(cat ~/log_viejo.txt)" && echo "log viejo existe" || echo "log viejo eliminado"
```
📸 Captura 15: logs nuevos sin la clave (conteo 0) y el log viejo eliminado con el contenedor anterior.

```
clear; hora
OLD_PG=$(grep '^POSTGRES_PASSWORD=' ~/credenciales_viejas.env | cut -d= -f2)
docker compose exec -T -e PGPASSWORD=$OLD_PG db psql -h db -U audit -d audithub -c '\dt'
docker compose exec -T -e PGPASSWORD=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2) db psql -h db -U audit -d audithub -c '\dt'
```
📸 Captura 16: la clave vieja es rechazada (`password authentication failed`) y la nueva funciona.

```
clear; hora
curl -s http://localhost:3100/events | grep -o 'FLAG{[^}]*}'
docker compose exec -T proxy head -1 /etc/nginx/conf.d/default.conf
docker image inspect audithub-api --format '{{json .Config.Labels}}'
docker compose logs api | grep -c FLAG
```
📸 Captura 17: siguen visibles las marcas 3, 4 y 5, las marcas 1 y 2 ya no.

---

## 8. Limpieza (después de tener todas las capturas)

```
docker compose down -v
```
