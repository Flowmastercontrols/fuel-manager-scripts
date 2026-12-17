#!/usr/bin/env bash
# =============================================================================
# FuelManager Kiosk — configuración OBLIGATORIA del sistema
# -----------------------------------------------------------------------------
# Source'eable desde install-raspberry.sh, setup-system.sh y check-raspberry.sh.
#
# Lo que hay aquí no es una preferencia: sin ello la Raspberry se cuelga.
#
#   1. Tres parámetros del kernel que apagan el ahorro de energía del NVMe y
#      del PCIe. Los discos NVMe sin DRAM (el Fanxiang S501 de la flota) entran
#      en reposo profundo tras un rato sin uso y a veces no despiertan: el
#      disco desaparece, todo lo que lee o escribe se queda esperando y la
#      pantalla se queda negra. Desde fuera parece apagado. Pasó en junio al
#      clonar (memoria pi5-nvme-aspm-fanxiang) y el 28-09 y el 29-09 en
#      kiosk-cccccccc, que nunca los tuvo: tras actualizar el SO el 19-09
#      empezó a colgarse en reposo.
#   2. El journal persistente. Raspberry Pi OS lo trae volátil, y tras un
#      cuelgue o un apagón no queda ni una línea que diga qué pasó: lo de
#      kiosk-cccccccc hubo que deducirlo de los ficheros que RustDesk escribe
#      cada hora. Con tope de tamaño para no llenar el disco.
#   3. El ahorro de energía del Wi-Fi, apagado. Viene encendido de serie y es la
#      causa más probable de que kiosk-cccccccc estuviera 15 h sin red el 02-11
#      con el sistema vivo (fuel-manager-system#161). No necesita reiniciar.
#   4. NTP que reintenta a los 5 s y no a los 30. Tras un corte de corriente la
#      Pi arranca con la última hora guardada; timesyncd prueba antes de que
#      haya red, falla y espera 30 s. En kiosk-bbbbbbbb (17-12) la hora llegó a
#      los 33,8 s del arranque con la red lista desde los 8 s, y la app ya le
#      había puesto al HAT una hora 8 min vieja (fuel-manager-system#218).
#      No arregla un arranque SIN internet: eso pide un reloj con pila.
#
# 🔴 La app comprueba lo mismo en cada kiosko y lo manda en el ping
# (`system_health.config_checks`, src/main/requiredSystemConfig.ts). La lista
# de parámetros está escrita en los dos sitios y un test
# (requiredSystemConfig.unit.test.ts) falla si divergen.
#
# Requisitos del script que lo sourcee: nada para las funciones de lectura;
# log(), ok() y warn() para las ensure_* (que además exigen root).
#
# API expuesta:
#   REQUIRED_KERNEL_PARAMS        — array con los parámetros obligatorios.
#   missing_kernel_params FICHERO — imprime, uno por línea, los que faltan.
#   journal_is_persistent         — 0 si el journal está guardando en disco.
#   ensure_required_kernel_params — los añade a cmdline.txt (idempotente).
#   ensure_persistent_journal     — journal persistente con tope (idempotente).
#   wifi_interfaces               — las tarjetas Wi-Fi, una por línea.
#   wifi_power_save_configured    — 0 si NetworkManager lo apagará al conectar.
#   wifi_power_save_is_off IFACE  — 0 si está apagado AHORA.
#   ensure_wifi_power_save_off    — lo apaga, ahora y para siempre (idempotente).
#   ntp_fast_retry_configured     — 0 si timesyncd reintenta a los 5 s.
#   ensure_fast_ntp_retry         — lo configura y reinicia timesyncd (idempotente).
#
# Las rutas se pueden cambiar por variable de entorno para los tests
# (scripts/test-system-config.sh).
# =============================================================================

REQUIRED_KERNEL_PARAMS=(
  nvme_core.default_ps_max_latency_us=0
  pcie_aspm=off
  pcie_port_pm=off
)

SYSCFG_CMDLINE_FILE="${SYSCFG_CMDLINE_FILE:-/boot/firmware/cmdline.txt}"
SYSCFG_JOURNALD_CONF="${SYSCFG_JOURNALD_CONF:-/etc/systemd/journald.conf}"
SYSCFG_JOURNALD_DROPIN="${SYSCFG_JOURNALD_DROPIN:-/etc/systemd/journald.conf.d/90-fuelmanager-persistent.conf}"
SYSCFG_JOURNAL_DIR="${SYSCFG_JOURNAL_DIR:-/var/log/journal}"
SYSCFG_MACHINE_ID_FILE="${SYSCFG_MACHINE_ID_FILE:-/etc/machine-id}"
SYSCFG_JOURNAL_MAX_USE="${SYSCFG_JOURNAL_MAX_USE:-200M}"
SYSCFG_NM_DROPIN="${SYSCFG_NM_DROPIN:-/etc/NetworkManager/conf.d/99-wifi-powersave-off.conf}"
SYSCFG_NET_DIR="${SYSCFG_NET_DIR:-/sys/class/net}"
SYSCFG_TIMESYNCD_DROPIN="${SYSCFG_TIMESYNCD_DROPIN:-/etc/systemd/timesyncd.conf.d/90-fuelmanager-ntp-retry.conf}"
NTP_CONNECTION_RETRY_SEC=5

# Imprime los parámetros obligatorios que NO están en el fichero dado (una línea
# de cmdline: /proc/cmdline para lo que está activo, cmdline.txt para lo que
# entrará en el próximo arranque). Comparación por palabra completa.
missing_kernel_params() {
  local file="$1" param words
  words=" $(tr '\n' ' ' < "$file" 2>/dev/null || true) "
  for param in "${REQUIRED_KERNEL_PARAMS[@]}"; do
    [[ "$words" == *" $param "* ]] || echo "$param"
  done
}

# ¿Está journald escribiendo en disco AHORA? Se mira el efecto, no la
# configuración: el fichero del journal de esta máquina.
journal_is_persistent() {
  local mid
  mid="$(cat "$SYSCFG_MACHINE_ID_FILE" 2>/dev/null)"
  [[ -n "$mid" && -f "$SYSCFG_JOURNAL_DIR/$mid/system.journal" ]]
}

# Añade a cmdline.txt los parámetros que falten. cmdline.txt es UNA sola línea:
# un salto de línea de más y el kernel ignora todo lo que haya detrás.
# Devuelve 0 si no había nada que hacer y 10 si lo cambió (hace falta reiniciar).
ensure_required_kernel_params() {
  local file="$SYSCFG_CMDLINE_FILE" missing line
  if [[ ! -f "$file" ]]; then
    [[ -f /boot/cmdline.txt ]] && file=/boot/cmdline.txt || {
      warn "No encuentro cmdline.txt — no puedo poner los parámetros del NVMe"
      return 1
    }
  fi

  # Sin mapfile: los tests corren también en el bash 3.2 del Mac.
  missing="$(missing_kernel_params "$file" | tr '\n' ' ' | sed -E 's/ $//')"
  if [[ -z "$missing" ]]; then
    ok "Parámetros del NVMe/PCIe ya presentes en $file"
    return 0
  fi

  cp -p "$file" "$file.bak-$(date +%Y%m%d-%H%M%S)"
  line="$(tr '\n' ' ' < "$file" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  # Fichero nuevo y `mv`: un corte de luz a medio escribir no puede dejar un
  # cmdline.txt a medias, que es una Pi que no arranca.
  printf '%s %s\n' "$line" "$missing" > "$file.tmp"
  mv -f "$file.tmp" "$file"
  sync
  ok "Añadidos a $file: $missing (hace falta reiniciar)"
  return 10
}

# Journal persistente con tope de tamaño, en un drop-in propio para no pelear
# con el journald.conf del sistema. Si el journald.conf trae `Storage=volatile`
# explícito (algunas imágenes lo traen) se comenta, porque el drop-in gana a la
# configuración principal pero conviene que nadie lea un valor que no manda.
ensure_persistent_journal() {
  local dir changed=0
  dir="$(dirname "$SYSCFG_JOURNALD_DROPIN")"
  local want
  want="$(printf '[Journal]\nStorage=persistent\nSystemMaxUse=%s\n' "$SYSCFG_JOURNAL_MAX_USE")"

  if [[ "$(cat "$SYSCFG_JOURNALD_DROPIN" 2>/dev/null)" != "$want" ]]; then
    mkdir -p "$dir"
    printf '%s\n' "$want" > "$SYSCFG_JOURNALD_DROPIN"
    changed=1
  fi
  if grep -qE '^[[:space:]]*Storage=' "$SYSCFG_JOURNALD_CONF" 2>/dev/null; then
    # Sin `sed -i`: GNU y BSD lo entienden distinto y los tests corren en Mac.
    sed -E 's/^([[:space:]]*Storage=)/#\1/' "$SYSCFG_JOURNALD_CONF" > "$SYSCFG_JOURNALD_CONF.tmp" \
      && cat "$SYSCFG_JOURNALD_CONF.tmp" > "$SYSCFG_JOURNALD_CONF"
    rm -f "$SYSCFG_JOURNALD_CONF.tmp"
    changed=1
  fi
  mkdir -p "$SYSCFG_JOURNAL_DIR"

  if [[ $changed -eq 0 ]]; then
    ok "Journal persistente ya configurado"
    return 0
  fi
  if [[ -z "${SYSCFG_NO_RESTART:-}" ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl restart systemd-journald 2>/dev/null || true
    journalctl --flush 2>/dev/null || true
  fi
  ok "Journal persistente (tope $SYSCFG_JOURNAL_MAX_USE) en $SYSCFG_JOURNALD_DROPIN"
  return 0
}

wifi_interfaces() {
  local d
  for d in "$SYSCFG_NET_DIR"/*/phy80211; do
    [[ -e "$d" ]] && basename "$(dirname "$d")"
  done
  return 0
}

wifi_power_save_configured() {
  grep -qsE '^[[:space:]]*wifi\.powersave[[:space:]]*=[[:space:]]*2[[:space:]]*$' \
    "$(dirname "$SYSCFG_NM_DROPIN")"/*.conf
}

# `iw` vive en /usr/sbin, que no está en el PATH de un usuario normal.
wifi_power_save_is_off() {
  PATH="$PATH:/usr/sbin:/sbin" iw dev "$1" get power_save 2>/dev/null \
    | grep -qi 'power save: off'
}

# Apaga el ahorro de energía del Wi-Fi. Hacen falta las dos cosas: el drop-in,
# que NetworkManager aplica al CONECTAR (sobrevive al reinicio), y `iw`, que lo
# apaga ya sin cortar la conexión por la que quizá se está ejecutando esto.
ensure_wifi_power_save_off() {
  local want iface rc=0
  want="$(printf '[connection]\nwifi.powersave=2\n')"
  if [[ "$(cat "$SYSCFG_NM_DROPIN" 2>/dev/null)" != "$want" ]]; then
    mkdir -p "$(dirname "$SYSCFG_NM_DROPIN")" || return 1
    printf '%s\n' "$want" > "$SYSCFG_NM_DROPIN" || return 1
    chmod 644 "$SYSCFG_NM_DROPIN"
    if [[ -z "${SYSCFG_NO_RESTART:-}" ]] && command -v nmcli >/dev/null 2>&1; then
      nmcli general reload conf >/dev/null 2>&1 || true
    fi
  fi

  for iface in $(wifi_interfaces); do
    wifi_power_save_is_off "$iface" && continue
    PATH="$PATH:/usr/sbin:/sbin" iw dev "$iface" set power_save off >/dev/null 2>&1 || true
    wifi_power_save_is_off "$iface" || {
      warn "$iface: configurado, pero sigue encendido hasta que vuelva a conectar"
      rc=1
    }
  done
  [[ $rc -eq 0 ]] && ok "Ahorro de energía del Wi-Fi apagado ($SYSCFG_NM_DROPIN)"
  return $rc
}

# ¿Reintenta timesyncd a los NTP_CONNECTION_RETRY_SEC? Se mira cualquier
# drop-in, no solo el nuestro: lo que manda es el valor, no quién lo puso.
ntp_fast_retry_configured() {
  grep -qsE "^[[:space:]]*ConnectionRetrySec[[:space:]]*=[[:space:]]*${NTP_CONNECTION_RETRY_SEC}s?[[:space:]]*$" \
    "$(dirname "$SYSCFG_TIMESYNCD_DROPIN")"/*.conf
}

# timesyncd lee su configuración al arrancar: se reinicia para que valga ya.
# Reiniciarlo no corta nada; como mucho corrige la hora antes.
ensure_fast_ntp_retry() {
  local want
  want="$(printf '[Time]\nConnectionRetrySec=%s\n' "$NTP_CONNECTION_RETRY_SEC")"
  if [[ "$(cat "$SYSCFG_TIMESYNCD_DROPIN" 2>/dev/null)" != "$want" ]]; then
    mkdir -p "$(dirname "$SYSCFG_TIMESYNCD_DROPIN")" || return 1
    printf '%s\n' "$want" > "$SYSCFG_TIMESYNCD_DROPIN" || return 1
    chmod 644 "$SYSCFG_TIMESYNCD_DROPIN"
    if [[ -z "${SYSCFG_NO_RESTART:-}" ]] && command -v systemctl >/dev/null 2>&1; then
      systemctl try-restart systemd-timesyncd 2>/dev/null || true
    fi
  fi
  ntp_fast_retry_configured || return 1
  ok "NTP reintenta a los ${NTP_CONNECTION_RETRY_SEC} s ($SYSCFG_TIMESYNCD_DROPIN)"
  return 0
}
