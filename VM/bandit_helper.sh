#!/bin/bash
# Ayudante para el Parcial #1 (OverTheWire Bandit)
# Uso, una sola vez en la terminal de la VM:
#   source bandit_helper.sh
#
# 1) Cambia PROMPT_ID por tu nombre y grupo antes de usarlo.
PROMPT_ID="Carlos_Robles-1IL143"

HOST="bandit.labs.overthewire.org"
PORT=2220

# Prompt personalizado en la terminal local (VM)
export PS1="[$PROMPT_ID] \u@\h:\w$ "

# entrar N  -> inicia sesion como banditN y ya deja el prompt personalizado adentro
entrar() {
  ssh -t "bandit$1@$HOST" -p "$PORT" \
    "export PS1='[$PROMPT_ID] \\u@\\h:\\w\$ '; exec bash --norc -i"
}

# entrar_llave ARCHIVO N  -> inicia sesion como banditN usando una llave privada
entrar_llave() {
  chmod 600 "$1"
  ssh -t -i "$1" "bandit$2@$HOST" -p "$PORT" \
    "export PS1='[$PROMPT_ID] \\u@\\h:\\w\$ '; exec bash --norc -i"
}

echo "Listo. Prompt configurado como [$PROMPT_ID]. Usa: entrar 0, entrar 1, ..."
