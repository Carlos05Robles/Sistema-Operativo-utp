# Tarea 7, Ceph, comandos en orden

Copia solo las líneas de comandos, nunca las líneas con ```.
Cada VM se abre en su propia ventana de PowerShell, desde la carpeta tarea7_ceph.
Antes de cada 📸 corre `clear`.

---

## 0. Preparar las VMs (PowerShell, en la carpeta tarea7_ceph)

```
vagrant reload ceph1 --provision
vagrant up client
vagrant status
```
Los dos deben decir `running`. Después, un snapshot para poder volver atrás si algo se rompe:
```
vagrant snapshot save limpio
```

Ventana 1:
```
vagrant ssh ceph1
```
Ventana 2:
```
vagrant ssh client
```
El prompt debe decir `[Carlos_Robles-1IL143] vagrant@ceph1` o `@client`.

Graba la evidencia en cada VM (queda en la carpeta tarea7_ceph de Windows):
- en ceph1: `script -q -a /vagrant/evidencia_ceph1.log`
- en client: `script -q -a /vagrant/evidencia_client.log`

Si cierras una ventana, al volver a entrar repite el `script -q -a ...` de esa VM.

---

## Paso 1, paquetes y reloj

**ceph1**
```
sudo apt-get update
sudo apt-get install -y cephadm podman ceph-common lvm2 chrony jq
chronyc tracking
```
**client**
```
sudo apt-get update
sudo apt-get install -y ceph-common xfsprogs fio sysstat attr postgresql jq chrony
sudo systemctl disable --now postgresql
pg_lsclusters
chronyc tracking
```
📸 1: `chronyc tracking` con `Leap status : Normal` y `pg_lsclusters` en `down`.

## Paso 2, nombres (las dos VMs)
```
cat /etc/hosts
ping -c 2 ceph1
ping -c 2 client
```
📸 2: /etc/hosts con las dos líneas y los ping respondiendo.

## Paso 3, bootstrap (ceph1)
```
sudo cephadm bootstrap --mon-ip 10.10.0.11 --skip-monitoring-stack
sudo ceph -s
```
Tarda unos minutos. 📸 3: `ceph -s` (sin HEALTH_OK todavía, es normal).

## Paso 4, OSD (ceph1)
```
lsblk
sudo ceph orch device ls
sudo ceph orch apply osd --all-available-devices
```
Espera 1 o 2 minutos y repite hasta ver 4 OSD up:
```
sudo ceph osd tree
```
📸 4: `lsblk` con sdb a sde vacíos y `ceph osd tree` con osd.0 a osd.3 up.

## Paso 5, regla CRUSH y pool (ceph1)
```
sudo ceph osd crush rule create-replicated labosd default osd
for p in $(sudo ceph osd pool ls); do sudo ceph osd pool set "$p" crush_rule labosd; done
sudo ceph osd pool create dbpool 64 64 replicated labosd
sudo ceph osd pool application enable dbpool rbd
sudo rbd pool init dbpool
sudo ceph osd pool set dbpool size 3
sudo ceph osd pool set dbpool min_size 2
sudo ceph -s
```
Repite `sudo ceph -s` hasta ver HEALTH_OK. 📸 5: HEALTH_OK con 4 osds up, 4 in.

## Paso 6, configuración al cliente y RBD

**ceph1** (pasa los archivos por la carpeta compartida):
```
sudo cp /etc/ceph/ceph.conf /etc/ceph/ceph.client.admin.keyring /vagrant/
```
**client**
```
sudo install -m 644 /vagrant/ceph.conf /etc/ceph/ceph.conf
sudo install -m 600 /vagrant/ceph.client.admin.keyring /etc/ceph/ceph.client.admin.keyring
sudo rm /vagrant/ceph.conf /vagrant/ceph.client.admin.keyring
sudo ceph -s
sudo rbd create --size 20G --image-format 2 dbpool/dbvol
sudo rbd device map dbpool/dbvol --name client.admin
ls -l /dev/rbd0
```
📸 6: `ceph -s` desde client y `/dev/rbd0`.

## Paso 7, XFS, PostgreSQL y pgbench (client)
```
echo $PGBIN
sudo mkfs.xfs -f /dev/rbd0
sudo mkdir -p /mnt/rbd
sudo mount -o noatime,nodiratime,nosuid,nodev /dev/rbd0 /mnt/rbd
sudo install -d -o postgres -g postgres -m 0700 /mnt/rbd/pgdata
sudo -u postgres $PGBIN/initdb -D /mnt/rbd/pgdata --auth-local=peer --auth-host=scram-sha-256
sudo -u postgres $PGBIN/pg_ctl -D /mnt/rbd/pgdata -o "-p 5432 -k /tmp" -l /tmp/pg-rbd.log start
sudo -u postgres $PGBIN/createdb -h /tmp -p 5432 bench
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -i -s 10 bench
```
Si `echo $PGBIN` sale vacío: `export PGBIN=$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)`.

Línea base sana (no cambies estos parámetros después):
```
clear
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 16 -j 4 -T 60 -M prepared -n bench | tee /vagrant/pgbench-sano.txt
```
📸 7: salida de pgbench con TPS y latencia.

fio sano (para la columna "Clúster sano" de la tabla N2):
```
clear
sudo fio --name=sano --filename=/mnt/rbd/fio.dat --size=1G --rw=randwrite --bs=4k --direct=1 --time_based=1 --runtime=60 --group_reporting | tee /vagrant/fio-sano.txt
```
📸 8: IOPS y los percentiles (busca la línea 99.00th).

## Paso 8, capa de bloque (client)
```
clear
sudo rbd create --size 4G dbpool/benchvol
sudo rbd bench --io-type write --io-size 4096 --io-threads 16 --io-total 1G dbpool/benchvol
sudo rbd rm dbpool/benchvol
```
📸 9: resumen de rbd bench.

## Paso 9, CephFS con cuota

**ceph1**
```
sudo ceph fs volume create cephfs
for p in $(sudo ceph osd pool ls | grep cephfs); do sudo ceph osd pool set "$p" crush_rule labosd; done
DATA_POOL=$(sudo ceph fs ls --format json | jq -r '.[] | select(.name=="cephfs") | .data_pools[0]')
sudo ceph auth get-or-create client.dbclient mon 'allow r' osd "allow rw pool=$DATA_POOL" mds 'allow rwp' -o /etc/ceph/ceph.client.dbclient.keyring
sudo chmod 600 /etc/ceph/ceph.client.dbclient.keyring
sudo cp /etc/ceph/ceph.client.dbclient.keyring /vagrant/
sudo ceph fs status
```
📸 10: `ceph fs status` con un MDS active y uno standby.

**client**
```
sudo install -m 600 /vagrant/ceph.client.dbclient.keyring /etc/ceph/ceph.client.dbclient.keyring
sudo rm /vagrant/ceph.client.dbclient.keyring
sudo mkdir -p /mnt/cephfs
sudo mount -t ceph ceph1:/ /mnt/cephfs -o name=dbclient,secret=$(sudo awk '/key/{print $3}' /etc/ceph/ceph.client.dbclient.keyring),noatime
sudo mkdir -p /mnt/cephfs/proyecto
sudo setfattr -n ceph.quota.max_bytes -v 1073741824 /mnt/cephfs/proyecto
sudo getfattr -n ceph.quota.max_bytes /mnt/cephfs/proyecto
findmnt /mnt/cephfs
```
📸 11: getfattr con 1073741824 y findmnt.

---

## Paso 10, N2 (antes de correr, la predicción ya está en el informe)

**client** (ventana 2): carga sostenida, 180 s
```
clear
sudo fio --name=degraded --filename=/mnt/rbd/fio.dat --size=1G --rw=randwrite --bs=4k --direct=1 --time_based=1 --runtime=180 --group_reporting | tee /vagrant/fio-degraded.txt
```
**ceph1** (ventana 1), unos 20 s después de arrancar el fio:
```
clear
date
sudo ceph orch daemon stop osd.3
sleep 15
sudo ceph -s
```
📸 12: HEALTH_WARN con 1 osds down y PGs degradados.

Cuando termine el fio, 📸 13: salida de fio-degraded (IOPS y 99.00th).

**client**
```
clear
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 16 -j 4 -T 60 -M prepared -n bench | tee /vagrant/pgbench-degraded.txt
```
📸 14: pgbench con el OSD detenido.

**ceph1**: RTO
```
clear
sudo ceph osd out osd.3
sudo bash -c 'start=$SECONDS; until ceph -s | grep -q HEALTH_OK; do sleep 2; done; echo "RTO=$((SECONDS-start)) s"'
sudo ceph -s
```
📸 15: la línea RTO=... s y HEALTH_OK.

Devolver el OSD:
```
sudo ceph osd in osd.3 && sudo ceph orch daemon start osd.3
```
Repite `sudo ceph -s` hasta HEALTH_OK.

**client**: medición tras recuperarse (columna 3 de la tabla)
```
clear
sudo fio --name=recuperado --filename=/mnt/rbd/fio.dat --size=1G --rw=randwrite --bs=4k --direct=1 --time_based=1 --runtime=60 --group_reporting | tee /vagrant/fio-recuperado.txt
sudo -u postgres $PGBIN/pgbench -h /tmp -p 5432 -c 16 -j 4 -T 60 -M prepared -n bench | tee /vagrant/pgbench-recuperado.txt
```
📸 16: fio y pgbench recuperados.

## Paso 11, failover del MDS

**ceph1**
```
clear
sudo ceph mds fail 0
sudo ceph fs status
```
**client**, enseguida:
```
pg_isready -h /tmp -p 5432
time ls /mnt/cephfs
```
📸 17: fs status tras el fail, pg_isready aceptando y el tiempo de ls.

## Paso 12, montaje persistente (client)
```
echo 'dbpool/dbvol id=admin,keyring=/etc/ceph/ceph.client.admin.keyring' | sudo tee -a /etc/ceph/rbdmap
sudo systemctl enable --now rbdmap
echo '/dev/rbd0 /mnt/rbd xfs noatime,nodiratime,nosuid,nodev,_netdev,x-systemd.requires=rbdmap.service 0 2' | sudo tee -a /etc/fstab
SECRET=$(sudo awk '/key/{print $3}' /etc/ceph/ceph.client.dbclient.keyring)
echo "ceph1:/ /mnt/cephfs ceph name=dbclient,secret=$SECRET,noatime,_netdev 0 0" | sudo tee -a /etc/fstab
sudo systemctl daemon-reload
sudo mount -a
sudo findmnt --verify
```
Antes del reboot, detén PostgreSQL y cierra la grabación:
```
sudo -u postgres $PGBIN/pg_ctl -D /mnt/rbd/pgdata stop -m fast
exit
sudo reboot
```
Vuelve a entrar con `vagrant ssh client`, `script -q -a /vagrant/evidencia_client.log` y:
```
clear
findmnt /mnt/rbd /mnt/cephfs
rbd device list
```
📸 18: los dos montajes y /dev/rbd0 después del reinicio.

Al terminar todo, cierra `script` con `exit` en las dos VMs y avísame: leo los logs y los .txt desde la carpeta tarea7_ceph y relleno el informe.
