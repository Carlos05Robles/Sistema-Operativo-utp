#!/bin/bash
# Ayudante del Laboratorio 11 (AuditHub). Uso, dentro de la carpeta del lab:
#   source lab11_helper.sh
export PS1="[Carlos_Robles-1IL143] \u@\h:\w$ "

# Enmascara contraseñas y la master key en cualquier salida: comando | enmascarar
enmascarar() {
  sed -E 's/((PASSWORD|MASTER_KEY)"?[:=] ?"?|master key cargada: )([A-Za-z0-9_]{4})[A-Za-z0-9_]*/\1\3****/g'
}

# Muestra la hora antes de cada evidencia, para el diario de hallazgos
hora() { echo "### $(date '+%Y-%m-%d %H:%M:%S') ###"; }

echo "Listo: prompt configurado, funciones enmascarar y hora disponibles."
