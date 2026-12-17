# LAB 3 — Almacenamiento distribuido y alta disponibilidad con Ceph (2 hosts)

**Duración:** 2 sesiones (2 h + 2 h) · **Temas:** 4.4, 5.2, 5.3 · **Teoría previa:** §4.2 (`fsync`) y §5.2 (subpila de bloques y saturación de E/S) de [`docs/ModuloIII_Archivos_E_S_UTP.md`](../docs/ModuloIII_Archivos_E_S_UTP.md), más la teoría mínima dentro de los pasos.

## Qué vas a hacer

> **Escenario 1 — El `datadir` en CephFS no arranca (Ticket #6301).** Se movió el `datadir` de PostgreSQL a un volumen compartido "para que dos nodos lo vean". El motor falla al arrancar con errores de *locking* y, tras un *failover*, el WAL queda inconsistente.
>
> **Escenario 2 — Se cayó un OSD y el p99 se disparó (Ticket #6302).** Durante la caída en caliente de un OSD, la BD siguió escribiendo pero el p99 pasó de 4 ms a 300 ms; nadie sabe si el clúster se curó solo ni cuánto tardó.

Vas a montar un clúster Ceph en dos VMs: `ceph1` concentra los demonios de almacenamiento y `client` es la máquina que lo usa. Sobre ese clúster vas a darle a PostgreSQL un disco RBD con XFS, montar CephFS para archivos compartidos, y después bajar un OSD en caliente para medir la degradación y el RTO. Los límites de concentrar todo en un solo nodo están declarados al final del documento.

Entregas capturas de cada paso (comando y salida), la predicción y medición del N2, y el memo N3. El detalle está en [Entregables y rúbrica](#entregables-y-rúbrica).

## Reglas de seguridad

- Todo en VMs desechables con snapshot. Nunca sobre el clúster real ni discos con datos.
- Red aislada y CephX activado. No expongas el clúster a Internet.
- Las pruebas de fallo (`ceph orch daemon stop`, `ceph osd out`, `ceph mds fail`) solo en este clúster.
- Ceph formatea los discos que le entregues. Antes de dárselos, confirma con `lsblk` que están vacíos.

## Entorno: dos VMs y una red

| VM | vCPU / RAM | Disco del SO | Discos para OSD | IP |
|---|---|---|---|---|
| `ceph1` | 2 / 4 GB | 20 GB | 4 × 8 GB | `10.10.0.11` |
| `client` | 2 / 2 GB | 20 GB | — | `10.10.0.20` |

- Puedes crearlas con `vagrant/Vagrantfile` (`vagrant up`; también deja instalado chrony y los `/etc/hosts`) o a mano respetando la tabla. Ubuntu 22.04 o 24.04.
- Los cuatro discos de `ceph1` aparecen como `/dev/vdb` a `/dev/vde`. Deben estar vacíos: ahí viven los OSD.
- El laboratorio usa una sola red (`10.10.0.0/24`) para clientes y replicación. En producción esas son dos redes distintas; aquí lo declaramos como límite.
- Puertos en juego: MON `3300` y `6789`, OSD y MDS `6800-7300`.

## Antes de medir: cómo leer los números

- `HEALTH_OK` es clúster sano; `HEALTH_WARN` es degradado pero operando (por ejemplo `1 osds down`); `HEALTH_ERR` es fuera de servicio.
- Mira el p99, no solo la media. Durante la degradación la media apenas se mueve y la cola se dispara: el p99 es lo que ve un commit lento.
- El RTO es el tiempo desde el fallo hasta `HEALTH_OK`. Es el número central del N2.
- No cambies parámetros entre corridas (clientes de pgbench, tamaño de fio). Las comparaciones solo valen dentro de una misma corrida.
- Todo corre sobre discos virtuales que comparten el disco físico del host: compara comportamientos, no velocidades absolutas.

---

## Paso 1 — Paquetes y reloj (en las dos VMs)

### Teoría mínima: los demonios de Ceph

- **MON** guarda el mapa del clúster (quiénes son los OSD, dónde vive cada dato) y forma quórum entre pares. Aquí hay uno solo.
- **OSD** es el demonio que guarda objetos en un disco (con BlueStore, sin filesystem intermedio).
- **MGR** agrega telemetría y corre módulos como el dashboard.
- **MDS** solo existe para CephFS: sirve los metadatos (nombres, permisos, tamaños).
- Ceph es sensible al reloj: con drift de decenas de milisegundos los MON expulsan clientes. Por eso chrony va antes del bootstrap.

En `ceph1`:

```bash
sudo apt-get update
sudo apt-get install -y cephadm podman ceph-common lvm2 chrony jq
sudo systemctl enable --now chrony
chronyc tracking
```

En `client`:

```bash
sudo apt-get update
sudo apt-get install -y ceph-common xfsprogs fio sysstat attr postgresql jq chrony
sudo systemctl disable --now postgresql
pg_lsclusters
sudo systemctl enable --now chrony
chronyc tracking
```

- `cephadm` crea y administra los demonios, y para eso necesita un runtime de contenedores: `podman` va en el mismo nodo.
- El paquete `postgresql` de Ubuntu arranca su propio clúster en el puerto 5432; `pg_lsclusters` debe mostrarlo `down` porque el lab usa un clúster propio sobre RBD.
- `attr` trae `setfattr`/`getfattr`, que usás en el paso 9 para la cuota.
- `chronyc tracking` debe terminar en `Leap status     : Normal`. Si dice `Not synchronised`, arreglalo antes de seguir.

## Paso 2 — Nombres y firewall (en las dos VMs)

```bash
sudo tee -a /etc/hosts >/dev/null <<'EOF'
10.10.0.11 ceph1
10.10.0.20 client
EOF
```

```bash
sudo ufw allow from 10.10.0.0/24 to any port 3300,6789 proto tcp
sudo ufw allow from 10.10.0.0/24 to any port 6800:7300 proto tcp
```

- Los `/etc/hosts` reemplazan al DNS del lab: todos los comandos usan `ceph1` y `client` por nombre.
- Las reglas de `ufw` solo importan si el firewall está activo; en la red aislada del lab puedes omitirlas.

## Paso 3 — Bootstrap del clúster (en ceph1)

```bash
sudo cephadm bootstrap --mon-ip 10.10.0.11 --skip-monitoring-stack
sudo ceph -s
```

- El bootstrap levanta un MON y un MGR (como contenedores de podman) y escribe `/etc/ceph/ceph.conf` y el keyring de `client.admin` en este nodo.
- `--skip-monitoring-stack` evita desplegar prometheus, grafana y alertmanager: cerca de 1 GB de RAM que el lab no usa.
- Todavía no hay OSD, así que `ceph -s` no va a mostrar `HEALTH_OK`. Es lo esperado hasta el paso 4.

## Paso 4 — Los cuatro OSD (en ceph1)

```bash
lsblk
sudo ceph orch device ls
sudo ceph orch apply osd --all-available-devices
sudo ceph osd tree
```

- `lsblk` es la verificación de seguridad: los cuatro discos extras deben estar sin particiones ni datos. `orch device ls` es la misma lista vista por cephadm.
- `apply osd --all-available-devices` crea un OSD por cada dispositivo libre que aparezca. Si el árbol no muestra los cuatro todavía, esperá un minuto y volvé a correr `ceph osd tree`.

### Teoría mínima: CRUSH

- Ceph no guarda una tabla "objeto → disco". CRUSH es una función determinista que, a partir del nombre del objeto y del mapa del clúster, calcula dónde vive y dónde van sus réplicas. Cualquier nodo llega a la misma respuesta sin preguntarle a nadie.
- Cambiar el mapa del clúster (por ejemplo, sacar un OSD) cambia el resultado de CRUSH: eso es lo que dispara la recolocación de datos.
- El *dominio de fallo* es el tipo de casillero entre los que se reparten las réplicas. El default es `host`, y con un solo nodo eso no puede cumplirse: el paso 5 lo cambia a `osd`.

## Paso 5 — Regla CRUSH de un solo nodo y pool replicado (en ceph1)

```bash
sudo ceph osd crush rule create-replicated labosd default osd
for p in $(sudo ceph osd pool ls); do sudo ceph osd pool set "$p" crush_rule labosd; done
sudo ceph osd pool create dbpool 64 64 replicated labosd
sudo ceph osd pool application enable dbpool rbd
sudo rbd pool init dbpool
sudo ceph osd pool set dbpool size 3
sudo ceph osd pool set dbpool min_size 2
sudo ceph -s
```

- `create-replicated ... osd` define la regla con dominio de fallo `osd`: las réplicas van a discos distintos dentro del mismo nodo. Sin esto, los pools quedan degradados para siempre porque la regla por defecto busca tres *hosts* distintos.
- El bucle migra `.mgr` (el pool interno de Ceph) a la regla nueva. Recién al terminar este paso el clúster llega a `HEALTH_OK` con los 4 OSD `up/in`.
- `dbpool 64 64` son los PGs (grupos de colocación): 64 alcanza para un lab de este tamaño.
- `size=3, min_size=2`: tres réplicas por objeto, y se sigue escribiendo mientras existan dos. Con cuatro OSD y estas reglas, la caída de uno deja tres: es lo que permite medir la autorreparación en el paso 10.

## Paso 6 — Cliente: configuración de Ceph y volumen RBD

En `ceph1` (empuja los archivos, porque el keyring solo lo lee root):

```bash
sudo scp /etc/ceph/ceph.conf /etc/ceph/ceph.client.admin.keyring client:/tmp/
```

En `client`:

```bash
sudo install -m 644 /tmp/ceph.conf /etc/ceph/ceph.conf
sudo install -m 600 /tmp/ceph.client.admin.keyring /etc/ceph/ceph.client.admin.keyring
rm /tmp/ceph.conf /tmp/ceph.client.admin.keyring
sudo rbd create --size 20G --image-format 2 dbpool/dbvol
sudo rbd device map dbpool/dbvol --name client.admin
ls -l /dev/rbd0
```

- `install -m 600`: el keyring queda legible solo por root.
- `rbd create --size 20G` es un volumen con aprovisionamiento fino: ocupa a medida que se escribe.
- `rbd device map` presenta la imagen como un bloque local, aquí `/dev/rbd0`.
- Copiar `client.admin` al cliente es un atajo de laboratorio. En producción crearías `client.dbrbd` con `mon 'allow r'` y `osd 'allow rwx pool=dbpool'`, y mapearías con `--name client.dbrbd`. El keyring de admin nunca sale del clúster.

## Paso 7 — XFS, PostgreSQL y pgbench sobre RBD (en client)

```bash
PGBIN=$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)
sudo mkfs.xfs -f /dev/rbd0
sudo mkdir -p /mnt/rbd
sudo mount -o noatime,nodiratime,nosuid,nodev /dev/rbd0 /mnt/rbd
sudo install -d -o postgres -g postgres -m 0700 /mnt/rbd/pgdata
sudo -u postgres $PGBIN/initdb -D /mnt/rbd/pgdata --auth-local=peer --auth-host=scram-sha-256
sudo -u postgres $PGBIN/pg_ctl -D /mnt/rbd/pgdata -o "-p 5432 -k /tmp" -l /tmp/pg-rbd.log start
sudo -u postgres $PGBIN/createdb -h /tmp -p 5432 bench
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -i -s 10 bench
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 16 -j 4 -T 60 -M prepared -n bench | tee /tmp/pgbench-rbd.txt
```

- `PGBIN` resuelve la versión instalada: `initdb` y compañía viven en `/usr/lib/postgresql/<versión>/bin`, fuera del PATH seguro de `sudo`.
- `install -d -m 0700 -o postgres`: `initdb` exige un datadir con dueño y permisos exactos.
- `pg_ctl -o "-k /tmp"`: el socket va a `/tmp` y no toca el directorio por defecto del paquete.
- `pgbench -i -s 10` carga cerca de un millón de filas; `-c 16 -j 4 -T 60 -M prepared` son 16 clientes durante 60 s. Son los mismos parámetros del paso 10: no los cambies entre corridas.
- Guardá el TPS y la latencia de esta corrida: es tu línea base sana.

### Teoría mínima: por qué la BD va en un bloque

- RBD trocea la imagen en objetos y los reparte por el pool; el kernel la ve como un disco local. Encima va un filesystem normal: XFS con su journal, su `fsync` y su `mmap`, igual que en un disco físico.
- La replicación la hace Ceph por debajo. PostgreSQL no la ve ni la configura.
- Un FS compartido no sirve de `datadir`: el locking POSIX y el `mmap` de dos motores sobre los mismos archivos no coordinan entre nodos, y el `fsync` viaja por el MDS y la red. Ese es el ticket #6301.
- La replicación de Ceph no reemplaza la del motor: protege contra la pérdida de un disco. Para HA de la BD se suma streaming replication encima.

## Paso 8 — La capa de bloque sin filesystem (en client)

```bash
sudo rbd create --size 4G dbpool/benchvol
sudo rbd bench --io-type write --io-size 4096 --io-threads 16 --io-total 1G dbpool/benchvol
sudo rbd rm dbpool/benchvol
```

- `rbd bench` mide la capa de bloque sin XFS ni page cache en el medio.
- Va sobre una imagen aparte porque escribe directo al bloque: sobre `dbpool/dbvol` montado destruiría el filesystem.

## Paso 9 — CephFS con cliente de mínimo privilegio y cuota

En `ceph1`:

```bash
sudo ceph fs volume create cephfs
for p in $(sudo ceph osd pool ls | grep cephfs); do sudo ceph osd pool set "$p" crush_rule labosd; done
DATA_POOL=$(sudo ceph fs ls --format json | jq -r '.[] | select(.name=="cephfs") | .data_pools[0]')
sudo ceph auth get-or-create client.dbclient mon 'allow r' osd "allow rw pool=$DATA_POOL" mds 'allow rwp' \
  -o /etc/ceph/ceph.client.dbclient.keyring
sudo chmod 600 /etc/ceph/ceph.client.dbclient.keyring
sudo scp /etc/ceph/ceph.client.dbclient.keyring client:/tmp/
sudo ceph fs status
```

En `client`:

```bash
sudo install -m 600 /tmp/ceph.client.dbclient.keyring /etc/ceph/ceph.client.dbclient.keyring
rm /tmp/ceph.client.dbclient.keyring
sudo mkdir -p /mnt/cephfs
sudo mount -t ceph ceph1:/ /mnt/cephfs -o name=dbclient,secret=$(sudo awk '/key/{print $3}' /etc/ceph/ceph.client.dbclient.keyring),noatime
sudo mkdir -p /mnt/cephfs/proyecto
sudo setfattr -n ceph.quota.max_bytes -v 1073741824 /mnt/cephfs/proyecto
sudo getfattr -n ceph.quota.max_bytes /mnt/cephfs/proyecto
findmnt /mnt/cephfs
```

- `ceph fs volume create` crea los pools con prefijo `cephfs.` (en Squid: `cephfs.cephfs.data` y `cephfs.cephfs.meta`) y despliega dos MDS: activo y standby. Nacen con la regla por defecto, así que el bucle —que lista los pools por nombre, porque el prefijo cambió entre versiones de Ceph— los migra a `labosd` por lo mismo que en el paso 5.
- `client.dbclient` es el cliente de mínimo privilegio: lee el mapa del MON y escribe solo en el pool de datos. Nada de caps de admin en un nodo de aplicación. La `p` de `allow rwp` es la que autoriza la cuota: sin ella, el `setfattr` del paso siguiente devuelve `Permission denied`.
- `ceph.quota.max_bytes` limita el directorio a 1 GiB: una cuota por subdirectorio, sin tocar el pool entero.
- El `secret` va en línea y no como `secretfile=` porque el helper de montaje no lee las claves nuevas que genera el Ceph de Ubuntu 24.04 (ver la tabla de problemas al final); con las de Quincy ambas formas funcionan.

### Teoría mínima: archivos compartidos y el datadir

- CephFS es POSIX sobre RADOS: el MDS sirve los metadatos y los contenidos van como objetos a los pools. Dos máquinas montan el mismo árbol sin NFS ni servidor de archivos.
- Sirve para assets, logs, contenido: muchas máquinas leyendo y escribiendo archivos normales.
- No sirve para el `datadir` de una BD: dos motores sobre los mismos archivos no coordinan su locking, el `mmap` no se coherente entre nodos, y el `fsync` es más caro. Para eso existe RBD, que le da a cada motor su bloque.
- La cuota por directorio evita que un cliente llene el pool de todos.

## Paso 10 — N2: caída de un OSD en caliente

Antes de ejecutar nada, escribí tu predicción: IOPS y p99 de fio, TPS de pgbench, y cuánto va a tardar el clúster en curarse. Después corre, compara y explicá la diferencia. El N2 es la predicción y la explicación; los comandos son el instrumento.

Terminal 1, en `client`: carga de escritura sostenida sobre el RBD.

```bash
sudo fio --name=degraded --filename=/mnt/rbd/fio.dat --size=1G --rw=randwrite --bs=4k --direct=1 \
  --time_based=1 --runtime=180 --group_reporting | tee /tmp/fio-degraded.txt
```

Terminal 2, en `ceph1`, mientras corre el fio: detené un OSD y mirá el estado.

```bash
sudo ceph orch daemon stop osd.3
sudo ceph -s
```

El cluster pasa a `HEALTH_WARN` con `1 osds down` y los PGs quedan degradados: se escribe con dos réplicas (`min_size=2`) y latencia extra. El OSD sigue `in`, así que no hay recolocación y la ventana degradada dura lo que vos quieras.

Cuando termine el fio, en `client`, medí también la BD:

```bash
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 16 -j 4 -T 60 -M prepared -n bench | tee /tmp/pgbench-degraded.txt
```

Ahora marcá el OSD fuera del mapa y medí el RTO, en `ceph1`:

```bash
sudo ceph osd out osd.3
sudo bash -c 'start=$SECONDS; until ceph -s | grep -q HEALTH_OK; do sleep 2; done; echo "RTO=$((SECONDS-start)) s"'
sudo ceph -s
sudo ceph osd in osd.3 && sudo ceph orch daemon start osd.3
```

- `orch daemon stop` apaga el demonio sin sacarlo del mapa: el clúster degrada y espera. Esa es la ventana donde medís.
- `osd out` cambia el mapa: CRUSH recalcula y los objetos del OSD caído se backfillean a los otros tres. El clúster se cura solo, sin devolver el disco: eso responde la pregunta del ticket #6302.
- El `until` mide el RTO: del `osd out` al `HEALTH_OK`.
- `osd in` más `daemon start` devuelven el cuarto OSD al mapa y el clúster rebalancea.
- No bajes un segundo OSD: con `min_size=2` sin alcanzarse, la escritura se bloquea y los procesos quedan en estado `D`.

### Teoría mínima: autorreparación

- Un PG degradado tiene menos réplicas disponibles que las declaradas, pero sigue aceptando escrituras mientras cumpla `min_size`.
- Al cambiar el mapa (`osd out`), CRUSH recalcula los PGs afectados y el clúster copia los objetos que faltan a los OSD restantes (*backfill*). Ese tráfico extra es el que sube el p99 de las escrituras del cliente.
- El RTO depende de cuántos datos vivían en el OSD caído y de la velocidad de los discos que reciben el backfill.

## Paso 11 — Failover del MDS

En `ceph1`:

```bash
sudo ceph mds fail 0
sudo ceph fs status
```

En `client`:

```bash
pg_isready -h /tmp -p 5432
time ls /mnt/cephfs
```

- Al fallar el MDS activo, el standby toma su lugar en segundos; sin standby, cephadm levanta uno nuevo y la pausa es mayor. El montaje CephFS se pausa y vuelve; el `time ls` muestra esa pausa.
- La BD sobre RBD no se entera: no usa MDS. Esa separación de capas es la conclusión del paso 9 hecha experimento.

## Paso 12 — Montaje persistente (en client)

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

Después de reiniciar, en `client`:

```bash
findmnt /mnt/rbd /mnt/cephfs
rbd device list
```

- `rbdmap` mapea la imagen al boot, antes de que fstab la necesite.
- `_netdev` espera a la red y `x-systemd.requires=rbdmap.service` ordena el montaje después del mapeo. Sin esa combinación el boot se cuelga en el montaje.
- Un fstab malo puede impedir el arranque: por eso `findmnt --verify` antes del `reboot`, y consola de rescate a mano.
- La BD no arranca sola: la levantaste con `pg_ctl`. En producción iría en una unidad de systemd.

## Paso 13 — Limpieza

En `client` (misma sesión, para que `PGBIN` siga definida):

```bash
sudo -u postgres $PGBIN/pg_ctl -D /mnt/rbd/pgdata stop -m fast
sudo umount /mnt/rbd /mnt/cephfs
sudo rbd device unmap /dev/rbd0
sudo rm /etc/ceph/ceph.client.admin.keyring /etc/ceph/ceph.client.dbclient.keyring
```

En `ceph1`:

```bash
sudo ceph fs volume rm cephfs --yes-i-really-mean-it
sudo ceph osd pool delete dbpool dbpool --yes-i-really-really-mean-it
```

Las VMs son desechables: apagalas, volvé al snapshot o, si las creaste con Vagrant, `vagrant destroy -f`.

---

## Niveles

| Nivel | Qué es | Dónde |
|---|---|---|
| **N1** *Construir y medir* (guiado) | Seguís los pasos 1 a 9 y 12 | Esta guía |
| **N2** *Resiliencia* (sin receta) | Predices, mides el p99 y el RTO, y explicás la autorreparación | Paso 10 y 11 |
| **N3** *Decidir* (memo) | Elegís bloque o FS compartido por carga, con números propios | Abajo |

## N3 — Memo de decisión

Un memo de una página con **tus** números:

- Para cada carga, qué le das: `pgdata` (RBD o FS compartido), WAL, assets, logs. Una métrica medida por fila.
- La decisión de HA: replicación de Ceph (`size=3`), replicación del motor (streaming), o ambas, y por qué.
- Qué monitorear y con qué umbral: `HEALTH_*`, p99 de escritura, `nearfull`.
- El runbook: los comandos del paso 10 en orden, con el RTO esperado, para el día que pase de verdad.
- Una decisión impopular justificada (por ejemplo, no usar Ceph para la BD) y los límites de tu medición.

## Preguntas de análisis

1. **(bloque vs FS compartido)** ¿Por qué el `datadir` de PostgreSQL va en RBD y no en CephFS? Menciona `fsync`, locking POSIX, `mmap` y qué le pasa al WAL en un failover. Relaciona con el ticket #6301.
2. **(fallo y RTO)** Con `size=3, min_size=2` y cuatro OSD: qué pasa al detener uno, qué pasa al marcarlo `out`, y qué cambia en el p99 en cada fase. ¿Qué mide el RTO y de qué depende?
3. **(decisión)** Con tus números: ¿qué pondrías en RBD y qué en CephFS en un servicio con BD, assets y logs? ¿Qué ganaría este clúster con tres nodos en lugar de uno?

## Buenas prácticas

- CephX con caps mínimas por cliente (`mon 'allow r'`, `osd 'allow rw pool=...'`); auditar con `ceph auth ls`.
- Keyrings en `0600`, fuera del repositorio. El de admin no sale del clúster.
- Cuotas por directorio (`ceph.quota.max_bytes`) y por pool para evitar un `ENOSPC` global: un pool lleno bloquea escrituras de todo el clúster.
- Backups con `rbd snap`/`rbd export` y snapshots de CephFS, con prueba de restauración. `ceph orch` también programa el scrub.
- Alertas sobre `HEALTH_ERR`, `osd down`, `pg degraded`, `nearfull`. Aquí se salteó el stack de monitoreo por RAM; en producción va.
- No bajes `min_size` para "curar" un degradado, y no reinicies todos los OSD a la vez.
- `chrony` obligatorio en todos los nodos.

## Entregables y rúbrica

| Nivel | Criterios | Pts |
|---|---|---|
| N1 (6) | Bootstrap y 4 OSD correctos (2) · RBD+XFS+PG funcionando (2) · CephFS con auth mínimo y cuota (1) · métricas registradas (1) | 6 |
| N2 (2) | Predicción + medición de p99 y RTO + explicación de la autorreparación (2) | 2 |
| N3 (2) | Decisión con números propios + montaje persistente + runbook (2) | 2 |

Qué subir: capturas de cada paso (comando y salida), la predicción N2 con la medición, y el memo N3. Completa esta tabla con tus corridas:

| Métrica | Clúster sano | OSD detenido | Tras recuperarse |
|---|---:|---:|---:|
| fio randwrite 4k: IOPS | | | |
| fio randwrite 4k: p99 (ms) | | | |
| pgbench: TPS | | | |
| pgbench: latencia media (ms) | | | |
| RTO (s) | — | — | |

## Si algo falla

Diagnóstico en cinco minutos, por capas: primero el clúster, después el montaje, al final la BD. Los comandos de Ceph van en `ceph1`; los de montaje y BD, en `client`.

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
| `Malformed input` al leer el keyring, o error 524 en `rbd map` | el Ceph del repo de Ubuntu 24.04 genera claves nuevas (`aes256k`) que el `ceph-common` de la distro y el kernel 6.8 no leen | `ceph-common` ≥ 20.2.4 desde `download.ceph.com/debian-tentacle`; en el cliente, kernel HWE y reinicio |
| PostgreSQL no arranca | datadir sin montar o permisos | `findmnt /mnt/rbd`; `tail -50 /tmp/pg-rbd.log` |

Qué no hacer: no bajes `min_size` a 1, no borres `/var/lib/ceph` ni un pool sin confirmar el nombre, no reinicies el clúster entero a la vez, no copies `client.admin` fuera del laboratorio.

## Errores que restan puntos

- Concluir que RBD y CephFS son intercambiables para una base de datos.
- Comparar corridas con parámetros distintos (clientes de pgbench, tamaño o modo de fio).
- Reportar solo la media, sin el p99, en la fase degradada.
- Detener dos OSD a la vez y arruinar el clúster antes de medir el RTO.
- No declarar los límites del diseño de un solo nodo.

## Límites de este diseño de dos hosts

- `ceph1` concentra MON, MGR, los cuatro OSD y el MDS: si cae esa VM, cae todo. En producción son tres o más nodos con dominio de fallo `host` (la regla `labosd` de este lab solo existe porque hay un nodo).
- Una sola red para clientes y replicación: el backfill del paso 10 compite con el tráfico de la BD por el mismo cable virtual.
- Un solo MDS sin standby: el failover del paso 11 tiene una pausa real.
- Los cuatro OSD viven en discos virtuales sobre el mismo disco físico del host: los números miden la VM, no un clúster de producción.
- Sin stack de monitoreo (se salteó en el bootstrap).
