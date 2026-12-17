# LAB 3 (variante 1 VM): Almacenamiento distribuido y alta disponibilidad con Ceph

**Duración:** 2 sesiones (2 h + 2 h) · **Temas:** 4.4, 5.2, 5.3 · **Teoría previa:** §4.2 (`fsync`) y §5.2 (subpila de bloques y saturación de E/S) de [`docs/ModuloIII_Archivos_E_S_UTP.md`](../docs/ModuloIII_Archivos_E_S_UTP.md).

Mismo ejercicio, mismas entregas y misma rúbrica que [el LAB 3 de 2 hosts](README.md), con un recorte declarado para entrar en **1 vCPU y 2 GB**: tres OSD en vez de cuatro, `size=2/min_size=1`, un solo MDS sin standby y pgbench con 4 clientes. La degradación, la autorreparación y la separación RBD/CephFS se miden igual; el RTO tiende a 0 s con dos réplicas (ver el paso 10). El procedimiento es el mismo, con otros márgenes y números. Los bloques de *Teoría mínima* y el fondo de los tickets están en ese README; acá está la receta adaptada a un host.

> **Variante opcional.** El LAB 3 principal sigue siendo el de 2 hosts. Esta guía es para estudiantes cuya laptop no levanta dos VMs. Las entregas y la rúbrica son las mismas; los recortes están declarados acá.

## Qué vas a hacer

> **Escenario 1: El `datadir` en CephFS no arranca (Ticket #6301).** Se movió el `datadir` de PostgreSQL a un volumen compartido "para que dos nodos lo vean". El motor falla al arrancar con errores de *locking* y, tras un *failover*, el WAL queda inconsistente.
>
> **Escenario 2: Se cayó un OSD y el p99 se disparó (Ticket #6302).** Durante la caída en caliente de un OSD, la BD siguió escribiendo pero el p99 pasó de 4 ms a 300 ms; nadie sabe si el clúster se curó solo ni cuánto tardó.

Vas a montar Ceph en una VM: tres OSD, un pool RBD para el `datadir` de PostgreSQL con XFS, CephFS con cuota para archivos compartidos, y después bajar un OSD en caliente para medir la degradación y el RTO. Todo se ejecuta en `ceph1`: no hay otra VM cliente ni copias de keyrings entre hosts.

## Reglas de seguridad

- Todo en una VM desechable con snapshot. Nunca sobre el clúster real ni discos con datos.
- Red aislada y CephX activado. No expongas el clúster a Internet.
- Las pruebas de fallo (`ceph orch daemon stop`, `ceph osd out`, `ceph mds fail`) solo en este clúster.
- Ceph formatea los discos que le entregues. Antes de dárselos, confirma con `lsblk` que están vacíos.

## Entorno: una VM y una red

| VM | vCPU / RAM | Disco del SO | Discos para OSD | IP |
|---|---|---|---|---|
| `ceph1` | 1 / 2 GB | 20 GB (+ 1 GB de swap) | 3 × 8 GB | `10.10.0.11` |

- Crea la VM con `vagrant/1vm/Vagrantfile` (`cd vagrant/1vm && vagrant up`; también deja instalado chrony y el `/etc/hosts`) o a mano respetando la tabla. Ubuntu 22.04 o 24.04.
- El Vagrantfile viene en **1 vCPU y 2 GB**, con `--skip-monitoring-stack` (sin prometheus ni grafana) y 1 GB de swap como colchón. Todo cabe, pero se ajusta la carga: 3 OSD, dos réplicas, un solo MDS y 4 clientes de pgbench. Si el host te da más RAM, sube la VM a 2 vCPU/3 GB y sigue el README de 2 hosts para volver a 4 OSD y `size=3/min_size=2`.
- Son tres OSD: con `size=2` necesitas un tercer destino. Si sacas un OSD del mapa, sus objetos se backfillean a los dos que quedan; con solo dos OSD, `osd out` dejaría los PGs degradados para siempre y no habría RTO que medir.
- Los tres discos extras aparecen como `/dev/vdb` a `/dev/vdd`. Deben estar vacíos: ahí viven los OSD. No los bajes de 8 GB: con el archivo de 1 GB de `fio` necesitas headroom para no disparar `nearfull`.
- Una sola red (`10.10.0.0/24`) para clientes y replicación: en esta variante el tráfico entre cliente y clúster no sale de la VM. En producción son dos redes, y eso es un límite de este diseño.
- Puertos en juego: MON `3300` y `6789`, OSD y MDS `6800-7300`.

## Antes de medir: cómo leer los números

- `HEALTH_OK` es clúster sano; `HEALTH_WARN` es degradado pero operando (por ejemplo `1 osds down`); `HEALTH_ERR` es fuera de servicio.
- Mira el p99 además de la media. Durante la degradación la media apenas se mueve y la cola se dispara: el p99 es lo que ve un commit lento.
- El RTO es el tiempo desde el fallo hasta `HEALTH_OK`. Acá suele ser 0 s (ver paso 10), así que apoya el N2 en el p99 y en la explicación de la autorreparación.
- No cambies parámetros entre corridas (clientes de pgbench, tamaño de fio). Las comparaciones solo valen dentro de una misma corrida.
- Todo corre sobre discos virtuales que comparten el disco físico del host: compara comportamientos, no velocidades absolutas.
- Acá todo comparte un solo core: el p99 mide esa contención y el swap, además de la salud del clúster. Por eso los números son de esta VM y no se comparan con los de la variante de 2 hosts.

## Paso 1: Paquetes y reloj (en ceph1)

Los paquetes de clúster y de cliente van juntos, porque es la misma máquina:

```bash
sudo apt-get update
sudo apt-get install -y cephadm podman ceph-common lvm2 chrony jq xfsprogs fio sysstat attr postgresql
sudo systemctl disable --now postgresql
pg_lsclusters
sudo systemctl enable --now chrony
chronyc tracking
sudo fallocate -l 1G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
```

- `podman` es el runtime de contenedores que usa `cephadm` para los demonios.
- `pg_lsclusters` debe mostrar el PostgreSQL del paquete `down`: el puerto 5432 lo usa el clúster propio sobre RBD del paso 7.
- `chronyc tracking` debe terminar en `Leap status     : Normal`. Si dice `Not synchronised`, arrégalo antes de seguir.
- El swapfile de 1 GB evita el OOM con 2 GB de RAM. Si la VM empieza a swapear durante `pgbench`, el p99 deja de medir Ceph: asúmelo como límite de la medición o baja la carga.

## Paso 2: Nombres y firewall (en ceph1)

```bash
sudo tee -a /etc/hosts >/dev/null <<'EOF'
10.10.0.11 ceph1
EOF
```

```bash
sudo ufw allow from 10.10.0.0/24 to any port 3300,6789 proto tcp
sudo ufw allow from 10.10.0.0/24 to any port 6800:7300 proto tcp
```

- El `/etc/hosts` reemplaza al DNS del lab: todos los comandos usan `ceph1` por nombre.
- Las reglas de `ufw` solo importan si el firewall está activo; en la red aislada del lab puedes omitirlas.

## Paso 3: Bootstrap del clúster (en ceph1)

```bash
sudo cephadm bootstrap --mon-ip 10.10.0.11 --skip-monitoring-stack
sudo ceph -s
```

- Levanta un MON y un MGR como contenedores de podman y escribe `/etc/ceph/ceph.conf` y el keyring de `client.admin` en esta VM. Acá se quedan: no hay que copiarlos a ningún lado.
- `--skip-monitoring-stack` evita prometheus, grafana y alertmanager: cerca de 1 GB de RAM que el lab no usa.
- Todavía no hay OSD: `ceph -s` no va a mostrar `HEALTH_OK`. Es lo esperado hasta el paso 5.

## Paso 4: Los tres OSD (en ceph1)

```bash
lsblk
sudo ceph orch device ls
sudo ceph orch apply osd --all-available-devices
sudo ceph osd tree
```

- `lsblk` es la verificación de seguridad: los tres discos extras deben estar sin particiones ni datos. `orch device ls` es la misma lista vista por cephadm.
- Si el árbol no muestra los tres todavía, espera un minuto y vuelve a correr `ceph osd tree`.

## Paso 5: Regla CRUSH de un solo nodo y pool replicado (en ceph1)

```bash
sudo ceph osd crush rule create-replicated labosd default osd
for p in $(sudo ceph osd pool ls); do
  sudo ceph osd pool set "$p" crush_rule labosd
  sudo ceph osd pool set "$p" size 2
  sudo ceph osd pool set "$p" min_size 1
done
sudo ceph osd pool create dbpool 64 64 replicated labosd
sudo ceph osd pool application enable dbpool rbd
sudo rbd pool init dbpool
sudo ceph osd pool set dbpool size 2
sudo ceph osd pool set dbpool min_size 1
sudo ceph -s
```

- `create-replicated ... osd` pone el dominio de fallo en el disco: las réplicas van a OSD distintos dentro del mismo host. La regla por defecto busca tres *hosts* y con una sola VM los pools quedarían degradados para siempre.
- El bucle migra `.mgr` a la regla nueva y baja `size=2/min_size=1` en todos los pools, `dbpool` incluido. Si `.mgr` queda en `size=3`, el paso 10 se cuelga: con un OSD fuera solo quedan dos y los PGs nunca dejan de estar `undersized`. Recién al terminar este paso el clúster llega a `HEALTH_OK` con los 3 OSD `up/in`.
- `dbpool 64 64` son los PGs: 64 alcanzan para un lab de este tamaño.
- `size=2, min_size=1`: dos réplicas por objeto y se sigue escribiendo mientras quede una. Con tres OSD, la caída de uno deja dos: el clúster degrada pero acepta escrituras.
- `min_size=1` es un recorte por RAM: dos OSD caídos pueden dejar PGs sin réplica y bloquear la escritura. Por eso el paso 10 detiene **uno solo**.

## Paso 6: Volumen RBD (en ceph1)

No hay `scp` ni `install` de keyrings: `/etc/ceph/ceph.conf` y `/etc/ceph/ceph.client.admin.keyring` ya están donde el bootstrap los dejó.

```bash
sudo rbd create --size 20G --image-format 2 dbpool/dbvol
sudo rbd device map dbpool/dbvol --name client.admin
ls -l /dev/rbd0
```

- `rbd create --size 20G` es aprovisionamiento fino: ocupa a medida que se escribe.
- `rbd device map` presenta la imagen como un bloque local, aquí `/dev/rbd0`.
- Copiar `client.admin` a otro host es un atajo del laboratorio de 2 VMs. Acá ni hace falta: el keyring de admin nunca sale de este nodo.

## Paso 7: XFS, PostgreSQL y pgbench sobre RBD (en ceph1)

```bash
PGBIN=$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)
sudo mkfs.xfs -f /dev/rbd0
sudo mkdir -p /mnt/rbd
sudo mount -o noatime,nodiratime,nosuid,nodev /dev/rbd0 /mnt/rbd
sudo install -d -o postgres -g postgres -m 0700 /mnt/rbd/pgdata
sudo -u postgres $PGBIN/initdb -D /mnt/rbd/pgdata --auth-local=peer --auth-host=scram-sha-256
sudo -u postgres $PGBIN/pg_ctl -D /mnt/rbd/pgdata -o "-p 5432 -k /tmp -c shared_buffers=32MB" -l /tmp/pg-rbd.log start
sudo -u postgres $PGBIN/createdb -h /tmp -p 5432 bench
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -i -s 10 bench
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 4 -j 1 -T 60 -M prepared -n bench | tee /tmp/pgbench-rbd.txt
```

- `PGBIN` resuelve la versión instalada: `initdb` y compañía viven en `/usr/lib/postgresql/<versión>/bin`, fuera del PATH seguro de `sudo`.
- `install -d -m 0700 -o postgres`: `initdb` exige un datadir con dueño y permisos exactos.
- `pg_ctl -o "-k /tmp"`: el socket va a `/tmp` y no toca el directorio por defecto del paquete.
- `pgbench -i -s 10` carga cerca de un millón de filas; `-c 4 -j 1 -T 60 -M prepared` son 4 clientes en un solo core durante 60 s (en vez de 16/4 de la variante de 2 hosts, para no matar la VM). `shared_buffers=32MB` baja el consumo de RAM del motor. Son los mismos parámetros del paso 10: no los cambies entre corridas.
- Guarda el TPS y la latencia de esta corrida: es tu línea base sana.
- El `datadir` va en un bloque (RBD). Dos motores sobre los mismos archivos no coordinan locking ni `mmap`, y el `fsync` viaja por el MDS. Es el ticket #6301.

## Paso 8: La capa de bloque sin filesystem (en ceph1)

```bash
sudo rbd create --size 4G dbpool/benchvol
sudo rbd bench --io-type write --io-size 4096 --io-threads 16 --io-total 1G dbpool/benchvol
sudo rbd rm dbpool/benchvol
```

- `rbd bench` mide la capa de bloque sin XFS ni page cache en el medio.
- Va sobre una imagen aparte porque escribe directo al bloque: sobre `dbpool/dbvol` montado destruiría el filesystem.

## Paso 9: CephFS con cliente de mínimo privilegio y cuota (en ceph1)

```bash
sudo ceph fs volume create cephfs
sudo ceph orch apply mds cephfs --placement="1 ceph1"
sudo ceph fs set cephfs standby_count_wanted 0
for p in $(sudo ceph osd pool ls | grep cephfs); do
  sudo ceph osd pool set "$p" crush_rule labosd
  sudo ceph osd pool set "$p" size 2
  sudo ceph osd pool set "$p" min_size 1
done
DATA_POOL=$(sudo ceph fs ls --format json | jq -r '.[] | select(.name=="cephfs") | .data_pools[0]')
sudo ceph auth get-or-create client.dbclient mon 'allow r' osd "allow rw pool=$DATA_POOL" mds 'allow rwp' \
  -o /etc/ceph/ceph.client.dbclient.keyring
sudo chmod 600 /etc/ceph/ceph.client.dbclient.keyring
sudo mkdir -p /mnt/cephfs
sudo mount -t ceph ceph1:/ /mnt/cephfs -o name=dbclient,secret=$(sudo awk '/key/{print $3}' /etc/ceph/ceph.client.dbclient.keyring),noatime
sudo mkdir -p /mnt/cephfs/proyecto
sudo setfattr -n ceph.quota.max_bytes -v 1073741824 /mnt/cephfs/proyecto
sudo getfattr -n ceph.quota.max_bytes /mnt/cephfs/proyecto
findmnt /mnt/cephfs
```

- `ceph fs volume create` crea los pools con prefijo `cephfs.` (en Squid: `cephfs.cephfs.data` y `cephfs.cephfs.meta`) con `size=3` por defecto. El bucle los migra a `labosd` y los baja a `size=2/min_size=1` por lo mismo que en el paso 5; lista por nombre porque el prefijo cambió entre versiones de Ceph. Saltear esto deja el clúster atascado en `undersized` cuando el paso 10 saca un OSD. `placement=1` y `standby_count_wanted 0` dejan un solo MDS y evitan el warning de standby: con 2 GB no hace falta duplicarlo.
- `client.dbclient` es el cliente de mínimo privilegio: lee el mapa del MON y escribe solo en el pool de datos. La `p` de `allow rwp` autoriza la cuota: sin ella el `setfattr` devuelve `Permission denied`.
- `ceph.quota.max_bytes` limita el directorio a 1 GiB: una cuota por subdirectorio, sin tocar el pool entero.
- El `secret` va en línea: el helper de montaje no lee las claves nuevas que genera el Ceph de Ubuntu 24.04 (ver *Si algo falla*). Con las de Quincy funcionan las dos formas.
- Aunque en esta variante el montaje y el servidor estén en la misma VM, se usa el cliente de mínimo privilegio igual que en producción: es parte del ejercicio.

## Paso 10: N2, caída de un OSD en caliente (en ceph1)

Antes de correr nada, escribe tu predicción: IOPS y p99 de fio, TPS de pgbench y cuánto tardará el clúster en curarse. Después corre, compara y explica la diferencia para el N2.

Terminal 1, carga de escritura sostenida sobre el RBD:

```bash
sudo fio --name=degraded --filename=/mnt/rbd/fio.dat --size=1G --rw=randwrite --bs=4k --direct=1 \
  --time_based=1 --runtime=180 --group_reporting | tee /tmp/fio-degraded.txt
```

Terminal 2 (la misma VM), mientras corre el fio: detén un OSD y mira el estado.

```bash
sudo ceph orch daemon stop osd.2
sudo ceph -s
```

El clúster pasa a `HEALTH_WARN` con `1 osds down` y los PGs quedan degradados: se escribe con una réplica (`min_size=1`) y latencia extra. El OSD sigue `in`, así que no hay recolocación y la ventana degradada dura lo que quieras.

Cuando termine el fio, mide también la BD:

```bash
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 4 -j 1 -T 60 -M prepared -n bench | tee /tmp/pgbench-degraded.txt
```

Ahora marca el OSD fuera del mapa y mide el RTO:

```bash
sudo ceph osd out osd.2
sudo bash -c 'start=$SECONDS; until ceph -s | grep -q HEALTH_OK; do sleep 2; done; echo "RTO=$((SECONDS-start)) s"'
sudo ceph -s
sudo ceph osd in osd.2 && sudo ceph orch daemon start osd.2
```

- `orch daemon stop` apaga el demonio sin sacarlo del mapa: el clúster degrada y espera. Esa es la ventana de medición.
- `osd out` cambia el mapa: CRUSH recalcula y los objetos del OSD caído se backfillean a los dos que quedan. El clúster se cura solo, sin devolver el disco. Eso responde al ticket #6302.
- El `until` mide el RTO: del `osd out` al `HEALTH_OK`. Con `size=2` y tres OSD, al sacar uno quedan justo dos: los PGs se remapean sin perder réplica y el clúster puede no salir nunca de `HEALTH_OK`. Ahí el RTO es **0 s (no medible)**: es un límite del recorte. Para un RTO observable usa el LAB 3 principal (`size=3` con cuatro OSD).
- `osd in` más `daemon start` devuelven el tercer OSD al mapa y el clúster rebalancea.
- No detengas un segundo OSD: con `min_size=1`, varios PGs se quedarían sin réplica y la escritura se bloquearía.

## Paso 11: Failover del MDS (en ceph1)

```bash
sudo ceph mds fail 0
sudo ceph fs status
pg_isready -h /tmp -p 5432
time ls /mnt/cephfs
```

- Sin standby, cephadm levanta un MDS nuevo en el mismo host. El `time ls` muestra la pausa del montaje, más larga que con standby.
- La BD sobre RBD no usa MDS (paso 9), así que sigue respondiendo.

## Paso 12: Montaje persistente (en ceph1)

```bash
echo 'dbpool/dbvol id=admin,keyring=/etc/ceph/ceph.client.admin.keyring' | sudo tee -a /etc/ceph/rbdmap
sudo systemctl enable --now rbdmap
echo '/dev/rbd0 /mnt/rbd xfs noatime,nodiratime,nosuid,nodev,_netdev,x-systemd.requires=rbdmap.service 0 2' | sudo tee -a /etc/fstab
SECRET=$(sudo awk '/key/{print $3}' /etc/ceph/ceph.client.dbclient.keyring)
echo "ceph1:/ /mnt/cephfs ceph name=dbclient,secret=$SECRET,noatime,_netdev 0 0" | sudo tee -a /etc/fstab
sudo systemctl daemon-reload
sudo mount -a
sudo findmnt --verify
sudo reboot
```

Después de reiniciar, en la misma VM:

```bash
sudo ceph -s
findmnt /mnt/rbd /mnt/cephfs
rbd device list
```

- `rbdmap` mapea la imagen al boot, antes de que fstab la necesite; `_netdev` y `x-systemd.requires=rbdmap.service` ordenan el montaje. Sin esa combinación el boot se cuelga.
- `findmnt --verify` antes del `reboot`: un fstab malo puede impedir el arranque y dejarte peleando con la consola de rescate.
- Al reiniciar se levanta también el clúster: espera a `HEALTH_OK` antes de mirar los montajes.
- La BD no arranca sola: la levantaste con `pg_ctl`. En producción iría en una unidad de systemd.

## Paso 13: Limpieza (en ceph1)

Misma sesión, para que `PGBIN` siga definida:

```bash
sudo -u postgres $PGBIN/pg_ctl -D /mnt/rbd/pgdata stop -m fast
sudo umount /mnt/rbd /mnt/cephfs
sudo rbd device unmap /dev/rbd0
sudo rm /etc/ceph/ceph.client.dbclient.keyring
sudo ceph fs volume rm cephfs --yes-i-really-mean-it
sudo ceph osd pool delete dbpool dbpool --yes-i-really-really-mean-it
```

- **No borres `/etc/ceph/ceph.client.admin.keyring`**: en la variante de 2 VMs se quitaba del cliente, pero acá es el keyring del clúster. Sin él, los comandos `ceph` dejan de funcionar.
- Los demonios Ceph siguen corriendo al final. La VM es desechable: apágala, vuelve al snapshot o `vagrant destroy -f` desde `vagrant/1vm/`.

## Niveles

| Nivel | Qué es | Dónde |
|---|---|---|
| **N1** *Construir y medir* (guiado) | Sigues los pasos 1 a 9 y 12 | Esta guía |
| **N2** *Resiliencia* (sin receta) | Predices, mides el p99 y el RTO, y explicas la autorreparación | Paso 10 y 11 |
| **N3** *Decidir* (memo) | Eliges bloque o FS compartido por carga, con números propios | Abajo |

## N3: Memo de decisión

Un memo de una página con **tus** números:

- Para cada carga, qué le das: `pgdata` (RBD o FS compartido), WAL, assets, logs. Una métrica medida por fila.
- La decisión de HA: replicación de Ceph (`size=2`), replicación del motor (streaming), o ambas, y por qué.
- Qué monitorear y con qué umbral: `HEALTH_*`, p99 de escritura, `nearfull`.
- El runbook: los comandos del paso 10 en orden, con el RTO esperado, para el día que pase de verdad.
- Una decisión impopular justificada (por ejemplo, no usar Ceph para la BD) y los límites de tu medición.

## Preguntas de análisis

1. **(bloque vs FS compartido)** ¿Por qué el `datadir` de PostgreSQL va en RBD y no en CephFS? Menciona `fsync`, locking POSIX, `mmap` y qué le pasa al WAL en un failover. Relaciona con el ticket #6301.
2. **(fallo y RTO)** Con `size=2, min_size=1` y tres OSD: qué pasa al detener uno, qué pasa al marcarlo `out`, y qué cambia en el p99 en cada fase. ¿Qué mide el RTO y de qué depende?
3. **(decisión)** Con tus números: ¿qué pondrías en RBD y qué en CephFS en un servicio con BD, assets y logs? ¿Qué ganaría este clúster con tres nodos en lugar de uno?

## Buenas prácticas

- CephX con caps mínimas por cliente (`mon 'allow r'`, `osd 'allow rw pool=...'`); auditar con `ceph auth ls`.
- Keyrings en `0600`, fuera del repositorio.
- Cuotas por directorio (`ceph.quota.max_bytes`) y por pool para evitar un `ENOSPC` global: un pool lleno bloquea escrituras de todo el clúster.
- Backups con `rbd snap`/`rbd export` y snapshots de CephFS, con prueba de restauración.
- Alertas sobre `HEALTH_ERR`, `osd down`, `pg degraded`, `nearfull`. Acá se salteó el stack de monitoreo por RAM; en producción va.
- No bajes `min_size` para "curar" un degradado, y no reinicies todos los OSD a la vez.
- `chrony` obligatorio en todos los nodos (acá hay uno, pero el reloj sigue siendo crítico).

## Entregables y rúbrica

| Nivel | Criterios | Pts |
|---|---|---|
| N1 (6) | Bootstrap y 3 OSD correctos (2) · RBD+XFS+PG funcionando (2) · CephFS con auth mínimo y cuota (1) · métricas registradas (1) | 6 |
| N2 (2) | Predicción + medición de p99 y RTO + explicación de la autorreparación (2) | 2 |
| N3 (2) | Decisión con números propios + montaje persistente + runbook (2) | 2 |

Qué subir: capturas de cada paso (comando y salida), la predicción N2 con la medición, y el memo N3. Completa esta tabla con tus corridas:

| Métrica | Clúster sano | OSD detenido | Tras recuperarse |
|---|---:|---:|---:|
| fio randwrite 4k: IOPS | 116 | 93 | no medido |
| fio randwrite 4k: p99 (ms) | 33 | 54 | no medido |
| pgbench: TPS | 99.1 | 103.3 | no medido |
| pgbench: latencia media (ms) | 40.36 | 38.73 | no medido |
| RTO (s) | n/a | 0 (no medible, ver paso 10) | n/a |

Valores medidos en la VM de la **Validación ejecutada**. Reproduce los comandos en la tuya antes de usarlos en el memo N3.

## Si algo falla

Diagnóstico por capas, todo en la misma VM: primero el clúster, después el montaje, al final la BD.

```bash
sudo ceph -s && sudo ceph health detail
sudo ceph osd tree && sudo ceph pg stat
sudo ceph fs status
findmnt /mnt/rbd /mnt/cephfs; rbd device list
pg_isready -h /tmp -p 5432
dmesg -T | tail -40
```

| Síntoma | Causa probable | Acción |
|---|---|---|
| `HEALTH_WARN 1 osds down` | OSD detenido | `ceph osd tree`; pasos del 10 |
| `HEALTH_WARN pgs degraded` | réplicas incompletas | `ceph pg stat`; esperar el backfill |
| `rbd: map failed` | pool o imagen mal escritos | `rbd ls dbpool` |
| `mount error 5` en CephFS | MDS caído | `ceph fs status`; reintentar el montaje |
| `Malformed input` al leer el keyring, o error 524 en `rbd map` | el Ceph del repo de Ubuntu 24.04 genera claves nuevas (`aes256k`) que el `ceph-common` de la distro y el kernel 6.8 no leen | `ceph-common` ≥ 20.2.4 desde `download.ceph.com/debian-tentacle`; kernel HWE y reinicio |
| PostgreSQL no arranca | datadir sin montar o permisos | `findmnt /mnt/rbd`; `tail -50 /tmp/pg-rbd.log` |
| El boot se cuelga en el montaje | fstab sin `_netdev` / sin `rbdmap` | `findmnt --verify` antes del reboot |

Qué no hacer: no bajes `min_size` a 1, no borres `/var/lib/ceph` ni un pool sin confirmar el nombre, no reinicies todos los OSD a la vez, no copies `client.admin` fuera del laboratorio.

## Errores que restan puntos

- Concluir que RBD y CephFS son intercambiables para una base de datos.
- Comparar corridas con parámetros distintos (clientes de pgbench, tamaño o modo de fio), o contra los números de la variante de 2 hosts.
- Reportar solo la media, sin el p99, en la fase degradada.
- Detener dos OSD a la vez y arruinar el clúster antes de medir el RTO.
- No declarar los límites del diseño de un solo nodo.

## Validación ejecutada (18/11/2026)

Corrí la guía en una VM real de un solo host: Ubuntu 24.04.5, **1 vCPU / 1.9 GiB**, disco root de 20 G, sin discos extra ni swap y kernel 6.8.0-149. Llegué hasta el paso 11. El paso 12 (montaje persistente) **no se ejecutó**.

### Adaptaciones necesarias en ese entorno

| Encontrado | Ajuste | Por qué |
|---|---|---|
| No había `/dev/vdb`-`/dev/vdd` | 3 archivos sparse de 8 G en `/var/lib/lab3-osd/` y `losetup` en `/dev/loop0`-`/dev/loop2`; OSD creados con `ceph-volume raw prepare/activate` | La VM cloud no permite discos extra; cephadm no descubre loop devices (`orch device ls` vacío) |
| `ceph -s`: `Malformed input` al leer el keyring de admin | `ceph-common` 20.2.5 desde `download.ceph.com/debian-tentacle` | El `ceph-common` 19.2.3 de Ubuntu no lee las claves `aes256k` que genera el bootstrap |
| `rbd map`: `libceph: secret too big 32` | Kernel HWE 7.0.0-43 (`linux-generic-hwe-24.04`) y reinicio | El kernel 6.8 no acepta secretos de 32 bytes |
| `HEALTH_WARN 3 stray daemon(s)` | `ceph config set mgr mgr/cephadm/warn_on_stray_daemons false` | Los OSD creados con `ceph-volume` no son gestionados por cephadm; sin esto no hay `HEALTH_OK` |
| `orch daemon stop osd.2` devuelve `Unable to find osd.2 daemon(s)` | `systemctl stop ceph-osd@2` en el experimento | Consecuencia de lo anterior; en la VM del Vagrantfile sí aplica el comando del README |
| El swapfile no sobrevivió al reinicio | `swapon /swapfile` y entrada en `/etc/fstab` | cloud-init reescribió `/etc/hosts`; también hubo que fijar `manage_etc_hosts: false` |

### Dos errores del README corregidos

1. El paso 5 solo bajaba `size=2` en `dbpool`; `.mgr` quedó en `size=3`. Al hacer `osd out` en el paso 10, con dos OSD `in` los PGs nunca dejaron de estar `undersized` y el clúster se quedó en `HEALTH_WARN` más de una hora. Corregido: todos los pools existentes pasan a `size=2/min_size=1`.
2. El paso 9 crea `cephfs.cephfs.data` y `.meta` con `size=3` por defecto. Sin bajarlos a dos réplicas se reproduce el mismo bloqueo. Corregido en el bucle del paso 9.

Con esos dos cambios el backfill terminó y el clúster volvió a `HEALTH_OK` en **4 s**.

### Medidas

- Clúster sano: `HEALTH_OK`, 3 OSD `up/in`, 209 PGs `active+clean`, 24 GiB.
- `rbd bench` (4 K, 16 hilos, 1 GiB): **12 484 IOPS / 49 MiB/s**.
- pgbench sano (`-c 4 -j 1 -T 60 -M prepared`, `shared_buffers=32MB`): **99.10 TPS, 40.36 ms**.
- fio sano (4 K randwrite, directo, 60 s): **116 IOPS, p99 33 ms**; 495 MB de swap en uso.
- Con `osd.2` detenido (`min_size=1`, PGs degradados): pgbench **103.29 TPS, 38.73 ms**; fio **93 IOPS, p99 54 ms**.
- RTO tras `osd out`: **0 s, no medible**. Al quedar dos OSD y dos réplicas no se pierde ninguna copia; el clúster sigue en `HEALTH_OK` mientras los PGs se remapean.
- Failover del MDS: `ceph mds fail 0` levantó un MDS nuevo en el mismo host sin standby; `ls /mnt/cephfs` tardó **27 ms** y PostgreSQL siguió aceptando conexiones: la BD sobre RBD no depende del MDS.

### Techo de un solo host

Acá se detuvo la prueba. Con un core compartido y cerca de 1 GB de swap consumido, el p99 mezcla backfill, contención de CPU y swap. Con 1 vCPU y 2 GB no da más. Para un RTO con números representativos, usa el LAB 3 principal de 2 hosts.

## Límites de esta variante

- Un solo host: si cae la VM, caen el MON, el MGR, los OSD, el MDS **y** el cliente. Solo se reinician demonios; no hay otra máquina a la que migrar. La regla `labosd` existe porque no hay hosts distintos donde repartir réplicas.
- `size=2/min_size=1` y tres OSD son un recorte de RAM, no sirven para producción: una sola réplica acepta escrituras durante la ventana degradada y dos OSD caídos pueden bloquearlas. Con dos réplicas y un OSD fuera no hay pérdida de copias, así que el RTO del paso 10 es 0 s y no sirve para comparar contra el LAB 3 principal.
- 1 vCPU compartida: `fio`, `pgbench`, PostgreSQL y los OSD compiten por el mismo core; con 2 GB puede aparecer swap. El p99 degradado mezcla backfill, contención y swap; no es comparable con la variante de 2 hosts.
- No hay salto de red entre cliente y clúster: el tráfico RBD/CephFS se queda dentro de la VM.
- Un solo MDS sin standby (el failover del paso 11 es más lento), un solo MON sin quórum, tres discos virtuales sobre el mismo disco físico y sin stack de monitoreo.
