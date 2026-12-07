#!/usr/bin/env bash
# uConsole CM5 HW Monitor v4.1 (shell) - interface no estilo btop: paineis com borda
# arredondada, graficos de historico em braille e barras coloridas.
# Copyright (C) 2026 Wander Menezes
# Licensed under the GNU General Public License v3.0 or later.
#
# Mesmas leituras e o mesmo CSV (66 colunas) do v3.7. Requer bash 5 e terminal UTF-8.
# SMART e aiov2_ctl rodam em segundo plano (a tela nao trava no --watch).
#
# v4.1: pagina 2 (Tab) com tudo de energia (bateria completa, entradas USB/AC, trilhos do PMIC
# do CM5, contabilidade da sessao) e todos os sensores de temperatura; CSV extra power_report.log.
#
# Teclas: q sair | Tab pagina 1/2 | p Peltier ON/OFF | l log on/off | s ler SMART/AIO agora
# Opcoes: -i SEG  -a (ASCII)  -n (sem cores)  --no-log  -h

VERSION="4.2"
INTERVAL=${INTERVAL:-1}
SMART_INTERVAL=${SMART_INTERVAL:-30}
AIOV2_INTERVAL=${AIOV2_INTERVAL:-3}
AIOV2_TIMEOUT=${AIOV2_TIMEOUT:-2}
LOG_INTERVAL=${LOG_INTERVAL:-5}
LOG_FILE=${LOG_FILE:-memory_report.log}
LOG_ENABLED=${LOG_ENABLED:-1}
POWER_LOG_FILE=${POWER_LOG_FILE-power_report.log}
SPARK_LEN=${SPARK_LEN:-12}
PELTIER_STATE=${PELTIER_STATE:-ON}
ASCII=0
NOCOLOR=0

# testes: UCMON_ROOT aponta para uma arvore /sys falsa
SYS="${UCMON_ROOT}/sys"
DT_MODEL="${UCMON_ROOT}/proc/device-tree/model"

usage() {
  cat <<EOF
uConsole CM5 HW Monitor v$VERSION (shell)
uso: $0 [-i SEG] [-a] [-n] [--no-log] [--log-file ARQ] [--log-interval SEG]
  -i SEG            segundos entre leituras (INTERVAL, padrao 1)
  --log-file ARQ    CSV (LOG_FILE, padrao memory_report.log na pasta do script)
  --log-interval S  segundos entre linhas do CSV (LOG_INTERVAL, padrao 5)
  --no-log          nao gravar CSV (LOG_ENABLED=0; tecla l liga/desliga)
  --power-log ARQ   CSV de energia e sensores (POWER_LOG_FILE, padrao power_report.log na pasta do script; '' desliga)
  -a                so ASCII        -n  sem cores
Variaveis do v3.7 continuam valendo: SMART_INTERVAL AIOV2_INTERVAL AIOV2_TIMEOUT SPARK_LEN
EOF
}

while (( $# )); do
  case "$1" in
    -i|--interval) INTERVAL="$2"; shift ;;
    --log-file) LOG_FILE="$2"; shift ;;
    --log-interval) LOG_INTERVAL="$2"; shift ;;
    --no-log) LOG_ENABLED=0 ;;
    --power-log) POWER_LOG_FILE="$2"; shift ;;
    -a|--ascii) ASCII=1 ;;
    -n|--no-color) NOCOLOR=1 ;;
    -V|--version) echo "uconsole-thermal-mon $VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "opcao desconhecida: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# logs: nome sem pasta (o padrao) vai para a pasta do script; sem permissao la, para a pasta atual
SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" 2>/dev/null && pwd)
log_path() {
  local -n __o=$1
  [[ -z "$__o" ]] && return
  __o=${__o/#\~/$HOME}
  [[ "$__o" == */* ]] && return
  if [[ -n "$SCRIPT_DIR" && -w "$SCRIPT_DIR" ]]; then __o="$SCRIPT_DIR/$__o"; else __o="$PWD/$__o"; fi
}
log_path LOG_FILE
log_path POWER_LOG_FILE
give_back() {   # com sudo, o arquivo novo fica com quem chamou o sudo
  (( EUID == 0 )) && [[ -n "$SUDO_UID" && -n "$SUDO_GID" ]] && chown "$SUDO_UID:$SUDO_GID" "$1" 2>/dev/null
  return 0
}

if (( BASH_VERSINFO[0] < 5 )); then
  echo "precisa do bash 5 ou mais novo (este e $BASH_VERSION)" >&2
  exit 1
fi
# caracteres de caixa e braille precisam de UTF-8
if [[ "${LC_ALL:-${LC_CTYPE:-$LANG}}" != *[Uu][Tt][Ff]* ]] && (( ! ASCII )); then
  export LC_ALL=C.UTF-8
fi

# ───────────────────────────── cores e simbolos ─────────────────────────────
ESC=$'\033'
RST="${ESC}[0m"
BOLD="${ESC}[1m"
REV="${ESC}[7m"
c256() { (( NOCOLOR )) && { printf -v "$1" '%s' ""; return; }; printf -v "$1" '%s[38;5;%sm' "$ESC" "$2"; }
c256 C_GREEN 114; c256 C_YELLOW 221; c256 C_RED 203; c256 C_CYAN 80; c256 C_MAG 176; c256 C_BLUE 75
c256 C_WHITE 252; c256 C_DIM 242; c256 C_BORDER 66; c256 C_TITLE 231; c256 C_HI 117
c256 C_PURPLE 135; c256 C_ORANGE 208; c256 C_COLD 33
G_cpu=(28 34 70 106 142 178 214 208 202 196)
G_heat=(33 39 45 49 85 135 171 208 202 196)
G_power=(24 25 31 32 38 44 45 51 87 159)
G_fan=(58 64 100 136 172 178 214 220 226 229)
G_good=(196 202 208 214 178 142 106 70 34 28)
gcol() {  # gcol VAR grade indice(0-9)
  local -n _g="G_$2"
  if (( NOCOLOR )); then printf -v "$1" '%s' ""; else printf -v "$1" '%s[38;5;%sm' "$ESC" "${_g[$3]}"; fi
}

if (( ASCII )); then
  B_TL="+"; B_TR="+"; B_BL="+"; B_BR="+"; B_H="-"; B_V="|"; B_LT="["; B_RT="]"
  SQ_FULL="#"; SQ_EMPTY="."; SQ_ON="#"; SQ_OFF="."; DOT_ON="*"; DOT_OFF="o"; MID="."
  I_CPU=""; I_TEMP=""; I_BAT=""; I_FAN=""; I_SMART=""; I_PCIE=""; I_POW=""
else
  B_TL="╭"; B_TR="╮"; B_BL="╰"; B_BR="╯"; B_H="─"; B_V="│"; B_LT="┤"; B_RT="├"
  SQ_FULL="■"; SQ_EMPTY="■"; SQ_ON="■"; SQ_OFF="■"; DOT_ON="●"; DOT_OFF="○"; MID="·"
  I_CPU="◤ "; I_TEMP="◆ "; I_BAT="◢ "; I_FAN="◇ "; I_SMART="◇ "; I_PCIE="▣ "; I_POW="⚡ "
fi

# tabela braille: BRA[bits] (sem processos extras)
declare -a BRA
for ((i = 0; i < 256; i++)); do printf -v hx '%04x' $((0x2800 + i)); printf -v "BRA[$i]" "\\u$hx"; done
BRA[0]=" "
LC=(0 64 68 70 71)       # 1..4 pontos na coluna esquerda, de baixo para cima
RC=(0 128 160 176 184)   # idem coluna direita
SPK=("▁" "▂" "▃" "▄" "▅" "▆" "▇" "█")

# ───────────────────────────── utilidades ─────────────────────────────
rd() { local -n _o=$1; _o=""; [[ -r "$2" ]] && IFS= read -r _o < "$2" 2>/dev/null; }

# milesimos -> "12.3"  (arredonda)
fmt_m1() {   # (variaveis locais com __ para nao colidir com o nome passado por referencia)
  local -n __o=$1; local __v=$2 __s="" __t
  [[ "$__v" =~ ^-?[0-9]+$ ]] || { __o="N/A"; return; }
  (( __v < 0 )) && { __s="-"; __v=$((-__v)); }
  __t=$(((__v + 50) / 100))
  printf -v __o '%s%d.%d' "$__s" $((__t / 10)) $((__t % 10))
}
# milionesimos -> "3.85" (2 casas)
fmt_u2() {
  local -n __o=$1; local __v=$2 __s="" __t
  [[ "$__v" =~ ^-?[0-9]+$ ]] || { __o="N/A"; return; }
  (( __v < 0 )) && { __s="-"; __v=$((-__v)); }
  __t=$(((__v + 5000) / 10000))
  printf -v __o '%s%d.%02d' "$__s" $((__t / 100)) $((__t % 100))
}
# centesimos -> "4.81"
fmt_c2() {
  local -n __o=$1; local __v=$2 __s=""
  (( __v < 0 )) && { __s="-"; __v=$((-__v)); }
  printf -v __o '%s%d.%02d' "$__s" $((__v / 100)) $((__v % 100))
}
fmt_seconds() { local -n _o=$1; printf -v _o '%dh%02dmin' $(($2 / 3600)) $((($2 % 3600) / 60)); }

status_temp_short() {  # milesimos
  local -n _o=$1; local __t=$2
  [[ "$__t" =~ ^-?[0-9]+$ ]] || { _o="N/A"; return; }
  if (( __t < 40000 )); then _o="OK cool"; elif (( __t < 50000 )); then _o="OK warm"
  elif (( __t < 60000 )); then _o="ATT warm"; elif (( __t < 70000 )); then _o="BAD hot"; else _o="CRIT"; fi
}
temp_col() {
  local -n _o=$1; local __t=$2
  [[ "$__t" =~ ^-?[0-9]+$ ]] || { _o="$C_DIM"; return; }
  if (( __t < 32000 )); then _o="$C_COLD"; elif (( __t < 42000 )); then _o="$C_GREEN"
  elif (( __t < 50000 )); then _o="$C_PURPLE"; else _o="$C_ORANGE"; fi
}
status_col() {
  local -n _o=$1
  case "$2" in
    OK*|PASSED|stable) _o="$C_GREEN" ;;
    ATT*|WARN*|*CHECK*) _o="$C_YELLOW" ;;
    BAD*|CRIT*|FAIL*) _o="$C_RED" ;;
    *) _o="$C_CYAN" ;;
  esac
}
trend_col() {
  local -n _o=$1; local __t="$2" __r
  [[ "$__t" == "stable" ]] && { _o="$C_GREEN"; return; }
  [[ "$__t" =~ ^(-?)([0-9]+)\.([0-9]) ]] || { _o="$C_DIM"; return; }
  __r=$((10#${BASH_REMATCH[2]} * 10 + 10#${BASH_REMATCH[3]}))
  if [[ -n "${BASH_REMATCH[1]}" ]]; then _o="$C_COLD"; elif (( __r < 10 )); then _o="$C_GREEN"
  elif (( __r < 30 )); then _o="$C_PURPLE"; else _o="$C_ORANGE"; fi
}

# ───────────────────────────── estado ─────────────────────────────
declare -a H_CPU H_TEMP H_RP1 H_W H_FAN T_CPU_T T_CPU_V T_RP1_T T_RP1_V RP1_SPARK
declare -A PREV_TOT PREV_IDLE
FAN_ON_SEC=0; FAN_TOTAL_SEC=0; FAN_LAST=0; PAGE=1
LAST_LOG_TS=0; LAST_SLOW=0; BLINK=0
TREND="baseline"; RP1_TREND="baseline"
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/ucmon.XXXXXX")
SMART_LINE="N/A|collecting...|N/A|N/A|N/A|N/A|N/A|N/A|N/A|N/A|N/A|N/A"
AIO_LINE="N/A|N/A|N/A|N/A|N/A|not available"
SMART_TS=0

hist_push() {  # hist_push ARRAY valor  (mantem ~600 pontos)
  local -n _a=$1
  _a+=("$2")
  (( ${#_a[@]} > 600 )) && _a=("${_a[@]:200}")
}

trend_update() {  # trend_update TIMES VALUES OUTVAR valor_milesimos agora
  local -n _t=$1 _v=$2 _o=$3
  local v=$4 now=$5 n rate s=""
  [[ "$v" =~ ^-?[0-9]+$ ]] || { _o="N/A"; return; }
  _t+=("$now"); _v+=("$v")
  while (( ${#_t[@]} > 1 && _t[0] < now - 30 )); do _t=("${_t[@]:1}"); _v=("${_v[@]:1}"); done
  n=${#_t[@]}
  (( n < 2 )) && { _o="baseline"; return; }
  (( _t[n-1] <= _t[0] )) && { _o="stable"; return; }
  rate=$(((_v[n-1] - _v[0]) * 60 / (_t[n-1] - _t[0])))      # milesimos de grau por minuto
  if (( rate > -150 && rate < 150 )); then _o="stable"; return; fi
  (( rate < 0 )) && { s="-"; rate=$((-rate)); }
  rate=$(((rate + 50) / 100))
  printf -v _o '%s%d.%dC/min (30s)' "$s" $((rate / 10)) $((rate % 10))
}

# ───────────────────────────── leituras ─────────────────────────────
sample_cpu() {
  local name u n sy id io irq sirq st tot idle d di
  CORES_PCT=()
  CPU_PCT=0; NCORES=0
  while read -r name u n sy id io irq sirq st _; do
    [[ "$name" == cpu* ]] || break
    tot=$((u + n + sy + id + io + irq + sirq + st)); idle=$((id + io))
    d=$((tot - ${PREV_TOT[$name]:-$tot})); di=$((idle - ${PREV_IDLE[$name]:-$idle}))
    PREV_TOT[$name]=$tot; PREV_IDLE[$name]=$idle
    local pct=0
    (( d > 0 )) && pct=$((100 * (d - di) / d))
    if [[ "$name" == cpu ]]; then CPU_PCT=$pct; else CORES_PCT+=("$pct"); NCORES=$((NCORES + 1)); fi
  done < /proc/stat
}

sample_mem() {
  local k v _u tot=0 av=0
  while read -r k v _u; do
    case "$k" in MemTotal:) tot=$v ;; MemAvailable:) av=$v; break ;; esac
  done < /proc/meminfo
  (( tot > 0 )) || tot=1
  local used=$((tot - av))
  RAM_PCT=$(((used * 100 + tot / 2) / tot))
  local u10=$(((used * 10 + 524288) / 1048576)) t10=$(((tot * 10 + 524288) / 1048576))
  printf -v RAM_USED '%d.%d' $((u10 / 10)) $((u10 % 10))
  printf -v RAM_TOT '%d.%d' $((t10 / 10)) $((t10 % 10))
}

sample_temps() {
  local z ty v f d name label
  CPU_T=""; GPU_T=""; GPU_NOTE=""; NVME_T=""; RP1_T=""
  HW_NAME=(); HW_LABEL=(); HW_VAL=()
  for f in "$SYS"/class/hwmon/hwmon*/temp*_input; do
    [[ -r "$f" ]] || continue
    rd v "$f"; [[ "$v" =~ ^-?[0-9]+$ ]] || continue
    d=${f%/*}; rd name "$d/name"; [[ -z "$name" ]] && name=${d##*/}
    rd label "${f%_input}_label"
    HW_NAME+=("$name"); HW_LABEL+=("$label"); HW_VAL+=("$v")
  done
  # CPU: zona termica cpu|soc|package, senao a maior acima de 1 grau
  local best=""
  for z in "$SYS"/class/thermal/thermal_zone*; do
    [[ -d "$z" ]] || continue
    rd ty "$z/type"; rd v "$z/temp"
    [[ "$v" =~ ^-?[0-9]+$ ]] || continue
    if [[ "$ty" =~ cpu|soc|package ]]; then CPU_T=$v; break; fi
    (( v > 1000 )) && [[ -z "$best" || $v -gt $best ]] && best=$v
  done
  [[ -z "$CPU_T" ]] && CPU_T=$best
  # GPU: zona gpu|v3d, hwmon gpu|v3d, senao o SoC (Pi 5/CM5 nao tem sensor separado)
  for z in "$SYS"/class/thermal/thermal_zone*; do
    [[ -d "$z" ]] || continue
    rd ty "$z/type"
    if [[ "$ty" =~ gpu|v3d ]]; then rd v "$z/temp"; GPU_T=$v; GPU_NOTE="dedicated"; break; fi
  done
  local i
  for i in "${!HW_NAME[@]}"; do
    name="${HW_NAME[i]} ${HW_LABEL[i]}"
    if [[ -z "$GPU_T" && "${name,,}" =~ gpu|v3d ]]; then GPU_T=${HW_VAL[i]}; GPU_NOTE="dedicated"; fi
    [[ -z "$NVME_T" && "${HW_NAME[i]}" == *nvme* ]] && NVME_T=${HW_VAL[i]}
  done
  if [[ -z "$GPU_T" && -n "$CPU_T" ]]; then GPU_T=$CPU_T; GPU_NOTE="*"; fi
  # radio, lista de sensores (como no v3.7)
  RADIO_T=""; SENS_N=(); SENS_V=(); SENS_S=()
  local seen="|" key st t1
  for i in "${!HW_NAME[@]}"; do
    name="${HW_NAME[i]} ${HW_LABEL[i]}"
    if [[ "${name,,}" =~ rtl|sdr|lora|gps|radio|wifi|wlan|mt7[0-9]+ ]]; then
      fmt_m1 t1 "${HW_VAL[i]}"
      [[ -n "$RADIO_T" ]] && RADIO_T+=", "
      RADIO_T+="${HW_LABEL[i]:-${HW_NAME[i]}} ${t1}C"
    fi
    (( HW_VAL[i] < 0 )) && continue
    fmt_m1 t1 "${HW_VAL[i]}"
    key="${HW_NAME[i]} $t1"
    [[ "$seen" == *"|$key|"* ]] && continue
    seen+="$key|"
    (( ${#SENS_N[@]} < 7 )) || continue
    status_temp_short st "${HW_VAL[i]}"
    SENS_N+=("${HW_NAME[i]}"); SENS_V+=("${HW_VAL[i]}"); SENS_S+=("$st")
    [[ "${HW_NAME[i]}" == rp1_adc && -z "$RP1_T" ]] && RP1_T=${HW_VAL[i]}
  done
  RADIO_T=${RADIO_T:-"N/A (no radio thermal sensor)"}
}

sample_cpu_misc() {
  local v
  rd v "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq"
  if [[ "$v" =~ ^[0-9]+$ ]]; then FREQ=$((v / 1000)); else FREQ="N/A"; fi
  rd GOV "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_governor"; GOV=${GOV:-N/A}
  read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg
  local up; read -r up _ < /proc/uptime; up=${up%.*}
  printf -v UPTIME '%02d:%02d:%02d' $((up / 3600)) $(((up % 3600) / 60)) $((up % 60))
}

find_battery() {
  local p t
  BATP=""; AC=0
  for p in "$SYS"/class/power_supply/*; do
    [[ -d "$p" ]] || continue
    rd t "$p/type"
    case "$t" in
      Battery) [[ -z "$BATP" ]] && BATP=$p ;;
      Mains|USB|USB_C|USB_PD|AC) local o; rd o "$p/online"; [[ "$o" == 1 ]] && AC=1 ;;
    esac
  done
}

sample_battery() {
  find_battery
  BHOURS=""; BW_C=""
  if [[ -z "$BATP" ]]; then
    BCAP="BAT N/A"; BNAME=""; BSRC=""; BSTAT=""; BVOLT=""; BCURR=""; BPWR=""; BENG=""; BHEALTH=""; BSOC=""
    return
  fi
  local vr cr pr en ef ed mode="energy" unit="Wh"
  BNAME=${BATP##*/}
  rd BCAP "$BATP/capacity"; BCAP=${BCAP:-N/A}
  rd BSTAT "$BATP/status"; BSTAT=${BSTAT:-Unknown}
  rd vr "$BATP/voltage_now"; rd cr "$BATP/current_now"; rd pr "$BATP/power_now"
  rd en "$BATP/energy_now"; rd ef "$BATP/energy_full"; rd ed "$BATP/energy_full_design"
  if [[ -z "$en" || -z "$ef" ]]; then
    mode="charge"; unit="Ah"
    rd en "$BATP/charge_now"; rd ef "$BATP/charge_full"; rd ed "$BATP/charge_full_design"
  fi
  fmt_u2 BVOLT "$vr"; fmt_u2 BCURR "$cr"
  if [[ "$pr" =~ ^[0-9]+$ ]] && (( pr > 0 )); then
    BW_C=$(((pr + 5000) / 10000))
  elif [[ "$BVOLT" != N/A && "$BCURR" != N/A ]]; then
    local vh=$(((vr + 5000) / 10000)) ch=$(((${cr#-} + 5000) / 10000))
    [[ "$cr" == -* ]] && ch=$((-ch))
    BW_C=$(((vh * ch + (vh * ch >= 0 ? 50 : -50)) / 100))
  fi
  if [[ -n "$BW_C" ]]; then fmt_c2 BPWR "$BW_C"; else BPWR="N/A"; fi
  BSRC="BAT"; (( AC )) && BSRC="USB-C"
  BENG="N/A"; BHEALTH="N/A"
  if [[ "$en" =~ ^[0-9]+$ && "$ef" =~ ^[0-9]+$ ]]; then
    local a b
    fmt_u2 a "$en"; fmt_u2 b "$ef"; BENG="${a}/${b}${unit}"
    if [[ "$ed" =~ ^[0-9]+$ ]] && (( ed > 0 )); then
      local h=$(((ef * 100 + ed / 2) / ed)); (( h > 100 )) && h=100
      if (( h >= 90 )); then BHEALTH="OK ${h}%"; elif (( h >= 80 )); then BHEALTH="OK wear ${h}%"
      elif (( h >= 70 )); then BHEALTH="ATT ${h}%"; else BHEALTH="BAD ${h}%"; fi
    else
      local w10=$(((ef + 50000) / 100000)); printf -v BHEALTH '%d.%dWh' $((w10 / 10)) $((w10 % 10))
    fi
    # tempo estimado (centesimos de Wh / centesimos de W)
    local aw=${BW_C#-}
    if [[ -n "$aw" ]] && (( aw > 5 )); then
      local whn whf vv=${vr:-3700000}
      if [[ $mode == energy ]]; then whn=$((en / 10000)); whf=$((ef / 10000))
      else whn=$((en / 10000 * vv / 1000000)); whf=$((ef / 10000 * vv / 1000000)); fi
      if [[ "$BSTAT" == Discharging ]]; then BHOURS=$((whn * 60 / aw))
      elif [[ "$BSTAT" == Charging ]]; then BHOURS=$(((whf - whn) * 60 / aw)); fi
    fi
  fi
  if [[ "$BCAP" =~ ^[0-9]+$ ]]; then
    if (( BCAP >= 80 )); then BSOC="OK high"; elif (( BCAP >= 40 )); then BSOC="OK norm"
    elif (( BCAP >= 20 )); then BSOC="ATT charge"; elif (( BCAP >= 10 )); then BSOC="BAD low"; else BSOC="CRIT"; fi
  else BSOC="N/A"; fi
}

sample_fan() {
  local dev ty cur mx now=$1 dt=0
  (( FAN_LAST > 0 )) && dt=$((now - FAN_LAST)); (( dt > 10 )) && dt=10
  FAN_LAST=$now
  FPCT="N/A"; FDEV="not detected"; FTYPE="--"; FPWM="--"; FSTAT="off"; FTIME="0h00min"; FDUTY=0
  for dev in "$SYS"/class/thermal/cooling_device*; do
    [[ -d "$dev" ]] || continue
    rd ty "$dev/type"; [[ "$ty" =~ [Ff]an ]] || continue
    rd cur "$dev/cur_state"; rd mx "$dev/max_state"
    [[ "$cur" =~ ^[0-9]+$ ]] || cur=0; [[ "$mx" =~ ^[0-9]+$ && "$mx" != 0 ]] || mx=255
    FAN_TOTAL_SEC=$((FAN_TOTAL_SEC + dt)); (( cur > 0 )) && FAN_ON_SEC=$((FAN_ON_SEC + dt))
    FPCT=$(((cur * 100 + mx / 2) / mx)); FDEV=${dev##*/}; FTYPE=$ty; FPWM="$cur/$mx"
    (( cur > 0 )) && FSTAT="on"
    fmt_seconds FTIME "$FAN_ON_SEC"
    (( FAN_TOTAL_SEC > 0 )) && FDUTY=$(((FAN_ON_SEC * 100 + FAN_TOTAL_SEC / 2) / FAN_TOTAL_SEC))
    break
  done
  RPM="N/A"
  local f v
  for f in "$SYS"/class/hwmon/hwmon*/fan*_input; do
    rd v "$f"; [[ "$v" =~ ^[0-9]+$ ]] && { RPM=$v; break; }
  done
}

sample_screen() {
  local f
  SCR_STATE="N/A"; SCR_BRIGHT="N/A"; SCR_MAX="N/A"
  for f in "$SYS"/class/backlight/*/bl_power; do
    [[ -r "$f" ]] || continue
    local bl; rd bl "$f"
    [[ "$bl" == 0 ]] && SCR_STATE="ON" || SCR_STATE="OFF"
    rd SCR_BRIGHT "${f%bl_power}brightness"; SCR_BRIGHT=${SCR_BRIGHT:-N/A}
    rd SCR_MAX "${f%bl_power}max_brightness"; SCR_MAX=${SCR_MAX:-N/A}
    break
  done
}

DECODERS="dsd-fme dsdplus digiham m17-mod direwolf multimon-ng rtl_fm sdrangel rtl_tcp rtl_power hackrf_sweep hackrf_transfer readsb dump1090 dump1090-fa"
SCRIPTS="mmdvm_monitor airband_monitor adsb_radar"
sample_slow() {   # a cada 2 s: vcgencmd, PCIe, decodificadores
  local out code
  THROT="N/A no-vcgencmd"; THROT_FLAGS=""; GPU_CLK="V3D N/AMHz CORE N/AMHz"
  if command -v vcgencmd >/dev/null 2>&1; then
    out=$(vcgencmd get_throttled 2>/dev/null); code=${out#*=}
    if [[ -z "$code" || "$code" == "$out" ]]; then THROT="N/A CHECK"
    elif [[ "$code" == "0x0" ]]; then THROT="0x0 OK"
    else
      THROT="$code CHECK"
      local v=$((code)) b nm
      for b in 0 1 2 3; do
        case $b in 0) nm="under-voltage" ;; 1) nm="freq capped" ;; 2) nm="throttled" ;; 3) nm="soft temp limit" ;; esac
        if (( v >> b & 1 )); then THROT_FLAGS+="${nm} (now)|"
        elif (( v >> (b + 16) & 1 )); then THROT_FLAGS+="${nm} (since boot)|"; fi
      done
    fi
    local v3d="N/A" core="N/A"
    out=$(vcgencmd measure_clock v3d 2>/dev/null); [[ "$out" == frequency* ]] && v3d=$(( ${out#*=} / 1000000 ))
    out=$(vcgencmd measure_clock core 2>/dev/null); [[ "$out" == frequency* ]] && core=$(( ${out#*=} / 1000000 ))
    GPU_CLK="V3D ${v3d}MHz CORE ${core}MHz"
  fi
  PCIE=()
  local d sp wd
  for d in "$SYS"/bus/pci/devices/*; do
    [[ -d "$d" ]] || continue
    rd sp "$d/current_link_speed"; rd wd "$d/current_link_width"
    [[ -z "$sp" && -z "$wd" ]] && continue
    local l; printf -v l '%-12s %s x%s' "${d##*/}" "${sp:-?}" "${wd:-?}"
    PCIE+=("$l"); (( ${#PCIE[@]} >= 4 )) && break
  done
  (( ${#PCIE[@]} )) || PCIE=("N/A")
  # decodificadores: le /proc direto (sem pgrep)
  local p comm found=" " s
  for p in /proc/[0-9]*; do
    IFS= read -r comm < "$p/comm" 2>/dev/null || continue
    if [[ " $DECODERS " == *" $comm "* ]]; then found+="$comm "
    elif [[ "$comm" == python* ]]; then
      local -a argv=(); mapfile -d '' -t argv < "$p/cmdline" 2>/dev/null
      for s in $SCRIPTS; do [[ "${argv[*]}" == *"$s.py"* ]] && found+="$s "; done
    fi
  done
  DEC=""
  for s in $DECODERS $SCRIPTS; do [[ "$found" == *" $s "* ]] && DEC+="${DEC:+,}$s"; done
  DEC=${DEC:-none}
  sample_zones; sample_iio; sample_hwother
}

# ───────────────────────────── segundo plano: SMART e AIO v2 ─────────────────────────────
smart_once() {
  local dev out health temp used spare thres read written hours unsafe media log crit
  for dev in /dev/nvme0 /dev/nvme0n1; do
    [[ -e "$dev" ]] || continue
    if (( EUID == 0 )); then out=$(smartctl -a "$dev" 2>/dev/null)
    else out=$(sudo -n smartctl -a "$dev" 2>/dev/null || smartctl -a "$dev" 2>/dev/null); fi
    [[ "$out" == *"SMART/Health Information"* ]] || continue
    health=$(awk -F: '/SMART overall-health/{gsub(/^ +/,"",$2); print $2; exit}' <<<"$out")
    temp=$(awk -F: '/^Temperature:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    used=$(awk -F: '/Percentage Used:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    spare=$(awk -F: '/Available Spare:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    thres=$(awk -F: '/Available Spare Threshold:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    read=$(awk -F'[][]' '/Data Units Read:/{print $2; exit}' <<<"$out")
    written=$(awk -F'[][]' '/Data Units Written:/{print $2; exit}' <<<"$out")
    hours=$(awk -F: '/Power On Hours:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    unsafe=$(awk -F: '/Unsafe Shutdowns:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    media=$(awk -F: '/Media and Data Integrity Errors:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    log=$(awk -F: '/Error Information Log Entries:/{gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$out")
    crit=$(awk -F: '/Critical Warning:/{gsub(/^ +/,"",$2); print $2; exit}' <<<"$out")
    echo "$dev|${health:-N/A}|${temp:-N/A}|${used:-N/A}|${spare:-N/A}/${thres:-N/A}|${read:-N/A}|${written:-N/A}|${hours:-N/A}|${unsafe:-N/A}|${media:-N/A}|${log:-N/A}|${crit:-N/A}"
    return
  done
  echo "N/A|unable to read SMART|N/A|N/A|N/A|N/A|N/A|N/A|N/A|N/A|N/A|N/A"
}

aio_once() {
  local out line gps lora sdr usb power raw
  command -v aiov2_ctl >/dev/null 2>&1 || { echo "N/A|N/A|N/A|N/A|N/A|aiov2_ctl not installed"; return; }
  out=$(timeout "${AIOV2_TIMEOUT}s" aiov2_ctl --watch 2>/dev/null | tr '\r' '\n')
  [[ -z "$out" ]] && { echo "N/A|N/A|N/A|N/A|N/A|no watch output"; return; }
  line=$(sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' <<<"$out")
  parse_state() {
    # ocorrencia mais recente da chave; "LO" e substring de "LORA", por isso tail e nao head
    local val
    val=$(grep -Eio "${1}[[:space:]:=_-]*(ON|OFF|UNKNOWN|HI|LO)" <<<"$line" | tail -n1 | grep -Eio 'ON|OFF|UNKNOWN|HI|LO' | tail -n1)
    val=${val^^}
    case "$val" in HI) val="ON" ;; LO) val="OFF" ;; esac
    echo "${val:-N/A}"
  }
  gps=$(parse_state GPS); lora=$(parse_state LORA); sdr=$(parse_state SDR); usb=$(parse_state USB)
  power=$(grep -Eo '[-+]?[0-9]+([.][0-9]+)?[[:space:]]*W' <<<"$line" | tail -n1 | tr -d ' ')
  raw=$(grep -v '^[[:space:]]*$' <<<"$line" | tail -n1)
  echo "$gps|$lora|$sdr|$usb|${power:-N/A}|${raw:-no watch output}"
}

bg_loop() {  # bg_loop nome funcao intervalo
  local name=$1 fn=$2 every=$3 i
  while :; do
    "$fn" > "$TMPD/$name.new" 2>/dev/null && mv -f "$TMPD/$name.new" "$TMPD/$name"
    for ((i = 0; i < every * 2; i++)); do
      [[ -e "$TMPD/kick.$name" ]] && { rm -f "$TMPD/kick.$name"; break; }
      sleep 0.5
    done
  done
}

read_bg() {   # so le de novo quando o arquivo mudou (teste -nt, sem processos extras)
  local n
  for n in smart aio; do
    [[ -s "$TMPD/$n" ]] || continue
    [[ -e "$TMPD/$n.seen" && ! "$TMPD/$n" -nt "$TMPD/$n.seen" ]] && continue
    if [[ $n == smart ]]; then IFS= read -r SMART_LINE < "$TMPD/$n"; SMART_TS=$EPOCHSECONDS
    else IFS= read -r AIO_LINE < "$TMPD/$n"; fi
    : > "$TMPD/$n.seen"
  done
}

# ───────────────────────────── energia e sensores extras (v4.1) ─────────────────────────────
dec2u() {  # dec2u OUT "1.234" -> 1234000 (inteiro x1e6); vazio se nao for numero
  local -n _o=$1; local __t=$2 __s=1 __i __f
  _o=""
  [[ "$__t" =~ ^[[:space:]]*([-+]?)([0-9]*)(\.([0-9]*))?[[:space:]]*$ ]] || return 1
  [[ -z "${BASH_REMATCH[2]}${BASH_REMATCH[4]}" ]] && return 1
  [[ "${BASH_REMATCH[1]}" == "-" ]] && __s=-1
  __i=${BASH_REMATCH[2]:-0}; __f=${BASH_REMATCH[4]}000000; __f=${__f:0:6}
  _o=$((__s * (10#$__i * 1000000 + 10#$__f)))
}
fmt_dec() {  # fmt_dec OUT valor escala casas  (escala = potencia de 10 >= 10^casas)
  local -n __o=$1; local __v=$2 __sc=$3 __dp=$4 __s="" __p=1 __k __d __q
  [[ "$__v" =~ ^-?[0-9]+$ ]] || { __o=""; return; }
  for ((__k = 0; __k < __dp; __k++)); do __p=$((__p * 10)); done
  __d=$((__sc / __p)); (( __d < 1 )) && __d=1
  (( __v < 0 )) && { __s="-"; __v=$((-__v)); }
  __q=$(((__v + __d / 2) / __d))
  if (( __dp > 0 )); then printf -v __o '%s%d.%0*d' "$__s" $((__q / __p)) "$__dp" $((__q % __p)); else __o="$__s$__q"; fi
}

declare -A BA
read_ps() {   # todas as fontes: bateria em BA[], entradas em IN_*[]
  local p f k v
  BA=(); IN_NAME=(); IN_TYPE=(); IN_ON=(); IN_V=(); IN_I=(); IN_W=(); IN_LIM=(); IN_USB=()
  for p in "$SYS"/class/power_supply/*; do
    [[ -d "$p" ]] || continue
    local -A A=()
    if [[ -r "$p/uevent" ]]; then     # uma leitura so (no AXP cada arquivo pode ser uma consulta I2C)
      while IFS='=' read -r k v; do [[ "$k" == POWER_SUPPLY_* ]] && { k=${k#POWER_SUPPLY_}; A[${k,,}]=$v; }; done < "$p/uevent"
    fi
    if (( ${#A[@]} == 0 )); then
      for f in "$p"/*; do
        [[ -f "$f" && "${f##*/}" != uevent ]] || continue
        IFS= read -r v < "$f" 2>/dev/null && (( ${#v} < 80 )) && A[${f##*/}]=$v
      done
    fi
    if [[ "${A[type]}" == Battery ]]; then
      if (( ${#BA[@]} == 0 )); then for k in "${!A[@]}"; do BA[$k]=${A[$k]}; done; BA[_name]=${p##*/}; fi
    else
      IN_NAME+=("${p##*/}"); IN_TYPE+=("${A[type]}"); IN_ON+=("${A[online]:-?}")
      IN_V+=("${A[voltage_now]}"); IN_I+=("${A[current_now]}")
      local w=""
      if [[ "${A[power_now]}" =~ ^[0-9]+$ ]]; then w=${A[power_now]}
      elif [[ "${A[voltage_now]}" =~ ^[0-9]+$ && "${A[current_now]}" =~ ^-?[0-9]+$ ]]; then
        w=$((A[voltage_now] / 1000 * ${A[current_now]#-} / 1000)); fi
      IN_W+=("$w")
      IN_LIM+=("${A[input_current_limit]:-${A[current_max]}}")
      local u=""; [[ "${A[usb_type]}" =~ \[([A-Za-z0-9_]+)\] ]] && u=${BASH_REMATCH[1]}
      IN_USB+=("$u")
    fi
    unset A
  done
  IN_TOT=""
  local i
  for i in "${!IN_NAME[@]}"; do
    [[ "${IN_ON[i]}" == 1 && -n "${IN_W[i]}" ]] && IN_TOT=$((${IN_TOT:-0} + IN_W[i]))
  done
}

bat_detail() {   # linhas BD_L[] / BD_V[] com tudo o que o driver expoe
  BD_L=(); BD_V=()
  local t a b c
  add() { [[ -n "$2" ]] && { BD_L+=("$1"); BD_V+=("$2"); }; }
  t="${BA[manufacturer]} ${BA[model_name]}"; t=${t# }; t=${t% }; add "Model" "$t"
  add "Technology" "${BA[technology]}"
  t=${BA[status]}; [[ -n "${BA[capacity_level]}" ]] && t+=" · ${BA[capacity_level]}"; add "Status" "$t"
  add "Driver health" "${BA[health]}"
  fmt_dec a "${BA[voltage_now]}" 1000000 3; [[ -n "$a" ]] && add "Voltage" "$a V"
  fmt_dec a "${BA[voltage_ocv]}" 1000000 3; [[ -n "$a" ]] && add "Open-circuit" "$a V"
  fmt_dec a "${BA[voltage_min_design]}" 1000000 2; fmt_dec b "${BA[voltage_max_design]}" 1000000 2
  [[ -n "$a$b" ]] && add "Design range" "${a:-?}–${b:-?} V"
  fmt_dec a "${BA[current_now]}" 1000000 3; [[ -n "$a" ]] && { [[ "$a" != -* ]] && a="+$a"; add "Current" "$a A"; }
  fmt_dec a "${BA[current_avg]}" 1000000 3; [[ -n "$a" ]] && { [[ "$a" != -* ]] && a="+$a"; add "Current avg" "$a A"; }
  [[ -n "$BPWR" && "$BPWR" != N/A ]] && add "Power" "${BPWR#-} W"
  local kind unit n f d
  for kind in energy charge; do
    n=${BA[${kind}_now]}; f=${BA[${kind}_full]}; d=${BA[${kind}_full_design]}
    [[ -z "$n$f" ]] && continue
    [[ $kind == energy ]] && unit=Wh || unit=Ah
    fmt_dec a "$n" 1000000 2; fmt_dec b "$f" 1000000 2; fmt_dec c "$d" 1000000 2
    t="${a:-?} / ${b:-?} $unit"; [[ -n "$c" && "$c" != 0.00 ]] && t+="  (design $c)"
    add "${kind^}" "$t"
    if [[ "$f" =~ ^[0-9]+$ && "$d" =~ ^[0-9]+$ ]] && (( d > 0 )); then
      local w10=$((1000 - (f * 1000 + d / 2) / d)) cp=$(((f * 100 + d / 2) / d)); (( w10 < 0 )) && w10=0
      add "Wear" "$((w10 / 10)).$((w10 % 10))%  (capacity ${cp}% of design)"
    fi
    break
  done
  add "Cycles" "${BA[cycle_count]}"
  fmt_dec a "${BA[charge_counter]}" 1000000 3; [[ -n "$a" ]] && add "Charge counter" "$a Ah"
  fmt_dec a "${BA[constant_charge_current]}" 1000000 2; fmt_dec b "${BA[constant_charge_current_max]}" 1000000 2
  [[ -n "$a" ]] && add "Charge current" "$a A${b:+ (max $b A)}"
  fmt_dec a "${BA[constant_charge_voltage]}" 1000000 2; fmt_dec b "${BA[constant_charge_voltage_max]}" 1000000 2
  [[ -n "$a" ]] && add "Charge voltage" "$a V${b:+ (max $b V)}"
  fmt_dec a "${BA[input_current_limit]}" 1000000 2; [[ -n "$a" ]] && add "Input limit" "$a A"
  BAT_TM=""; [[ "${BA[temp]}" =~ ^-?[0-9]+$ ]] && BAT_TM=$((BA[temp] * 100))
  [[ -n "$BAT_TM" ]] && { fmt_m1 a "$BAT_TM"; add "Battery temp" "$a °C"; }
  for t in time_to_empty_now:"Time to empty" time_to_empty_avg:"Empty (avg)" time_to_full_now:"Time to full"; do
    local key=${t%%:*} lab=${t#*:} s=${BA[${t%%:*}]}
    [[ "$s" =~ ^[0-9]+$ ]] && (( s > 0 )) && add "$lab" "$((s / 3600))h$(printf '%02d' $(((s % 3600) / 60)))min (driver)"
  done
  unset -f add
}

# sessao: energia desde que o monitor abriu (milissegundos, centesimos de W, uA)
S_T0=0; S_LAST=0; S_OUT=0; S_IN=0; S_UAS=0; S_SUM=0; S_MS=0; S_PEAK=""; S_LOW=""
CAP_T=(); CAP_V=()
session_add() {
  local now_ms=${EPOCHREALTIME/[.,]/}; now_ms=$((now_ms / 1000))
  (( S_T0 == 0 )) && S_T0=$now_ms
  local w=${BW_C#-}
  if (( S_LAST > 0 )) && [[ "$w" =~ ^[0-9]+$ ]]; then
    local dt=$((now_ms - S_LAST)); (( dt > 10000 )) && dt=10000
    if [[ "$BSTAT" == Charging ]]; then S_IN=$((S_IN + w * dt)); else S_OUT=$((S_OUT + w * dt)); fi
    local cur=${BA[current_now]#-}; [[ "$cur" =~ ^[0-9]+$ ]] && S_UAS=$((S_UAS + cur * dt))
    S_SUM=$((S_SUM + w * dt)); S_MS=$((S_MS + dt))
  fi
  if [[ "$w" =~ ^[0-9]+$ ]]; then
    [[ -z "$S_PEAK" ]] || (( w > S_PEAK )) && S_PEAK=$w
    [[ -z "$S_LOW" ]] || (( w < S_LOW )) && S_LOW=$w
  fi
  S_LAST=$now_ms
  if [[ "$BCAP" =~ ^[0-9]+$ ]]; then
    CAP_T+=("$EPOCHSECONDS"); CAP_V+=("$BCAP")
    while (( ${#CAP_T[@]} > 1 && CAP_T[0] < EPOCHSECONDS - 1800 )); do CAP_T=("${CAP_T[@]:1}"); CAP_V=("${CAP_V[@]:1}"); done
  fi
  # textos prontos
  fmt_dec SE_OUT "$S_OUT" 360000000 3; fmt_dec SE_IN "$S_IN" 360000000 3
  SE_MAH=$((S_UAS / 3600000000)); SE_MAH1=$((S_UAS / 360000000)); SE_MAH1="$((SE_MAH1 / 10)).$((SE_MAH1 % 10))"
  SE_AVG=""; (( S_MS > 0 )) && fmt_c2 SE_AVG $((S_SUM / S_MS))
  SE_PEAK=""; [[ -n "$S_PEAK" ]] && fmt_c2 SE_PEAK "$S_PEAK"
  SE_LOW=""; [[ -n "$S_LOW" ]] && fmt_c2 SE_LOW "$S_LOW"
  SE_DUR=$(((now_ms - S_T0) / 1000))
  SE_DRAIN=""; SE_DRAIN_T=0
  local n=${#CAP_T[@]}
  if (( n >= 2 )); then
    local dt=$((CAP_T[n-1] - CAP_T[0])) dc=$((CAP_V[0] - CAP_V[n-1]))
    if (( dt >= 120 && dc != 0 )); then
      SE_DRAIN_T=$((dc * 36000 / dt))                          # decimos de %/h
      local s="+" x=$SE_DRAIN_T; (( x < 0 )) && { s="-"; x=$((-x)); }
      SE_DRAIN="$s$((x / 10)).$((x % 10))"
    fi
  fi
}

# vcgencmd do Pi 5/CM5 em segundo plano: trilhos do PMIC, temperatura do PMIC/SoC, tensoes
vc_once() {
  command -v vcgencmd >/dev/null 2>&1 || return 0
  local o
  vcgencmd pmic_read_adc 2>/dev/null | awk '
    NF >= 2 { n = $1; k = substr(n, length(n), 1); b = substr(n, 1, length(n) - 2)
              i = index($2, "="); if (!i) next; v = substr($2, i + 1); sub(/[AV]$/, "", v)
              if (k == "A") A[b] = v; else if (k == "V") V[b] = v }
    END { if ("EXT5V" in V) printf "EXT5V %d\n", V["EXT5V"] * 1000000
          for (b in A) { v = (b in V) ? V[b] : 0; printf "RAIL %s %d %d %d\n", b, v * 1000000, A[b] * 1000000, v * A[b] * 1000000 } }' \
    | sort -k5,5nr
  o=$(vcgencmd measure_temp pmic 2>/dev/null); [[ "$o" =~ temp=([-0-9.]+) ]] && { dec2u o "${BASH_REMATCH[1]}"; echo "PMIC_T $((o / 1000))"; }
  o=$(vcgencmd measure_temp 2>/dev/null); [[ "$o" =~ temp=([-0-9.]+) ]] && { dec2u o "${BASH_REMATCH[1]}"; echo "SOC_T $((o / 1000))"; }
  local k
  for k in core sdram_c sdram_i sdram_p; do
    o=$(vcgencmd measure_volts "$k" 2>/dev/null); [[ "$o" =~ volt=([-0-9.]+) ]] && echo "VOLT $k ${BASH_REMATCH[1]}"
  done
}
RAIL_N=(); RAIL_V=(); RAIL_A=(); RAIL_W=(); RAILS_TOT=""; EXT5V=""; PMIC_T=""; SOC_T=""; VOLTS=""
read_vc() {
  [[ -s "$TMPD/vc" ]] || return
  [[ -e "$TMPD/vc.seen" && ! "$TMPD/vc" -nt "$TMPD/vc.seen" ]] && return
  : > "$TMPD/vc.seen"
  RAIL_N=(); RAIL_V=(); RAIL_A=(); RAIL_W=(); RAILS_TOT=""; EXT5V=""; PMIC_T=""; SOC_T=""; VOLTS=""
  local tag a b c d
  while read -r tag a b c d; do
    case "$tag" in
      RAIL) RAIL_N+=("$a"); RAIL_V+=("$b"); RAIL_A+=("$c"); RAIL_W+=("$d"); RAILS_TOT=$((${RAILS_TOT:-0} + d)) ;;
      EXT5V) EXT5V=$a ;;
      PMIC_T) PMIC_T=$a ;;
      SOC_T) SOC_T=$a ;;
      VOLT) VOLTS+="${VOLTS:+ }$a=$b" ;;
    esac
  done < "$TMPD/vc"
}

sample_zones() {   # todas as zonas termicas, com o primeiro ponto de disparo
  local z ty t k tt tp
  ZN_TYPE=(); ZN_T=(); ZN_TRIP=()
  for z in "$SYS"/class/thermal/thermal_zone*; do
    [[ -d "$z" ]] || continue
    rd t "$z/temp"; [[ "$t" =~ ^-?[0-9]+$ ]] || continue
    rd ty "$z/type"; tp=""
    for ((k = 0; k < 8; k++)); do
      rd tt "$z/trip_point_${k}_temp"; [[ "$tt" =~ ^[0-9]+$ ]] || break
      local kt; rd kt "$z/trip_point_${k}_type"
      [[ -z "$tp" || "$kt" == passive || "$kt" == hot ]] && { tp=$((tt / 1000)); [[ "$kt" == passive || "$kt" == hot ]] && break; }
    done
    ZN_TYPE+=("${ty:-${z##*/}}"); ZN_T+=("$t"); ZN_TRIP+=("$tp")
  done
}

sample_iio() {   # canais IIO (ADC do AXP, do RP1...): valores em nano-unidades
  local d dev f base typ idx ext kind raw sc off v lab cand
  IIO_DEV=(); IIO_LAB=(); IIO_TYP=(); IIO_VAL=()
  for d in "$SYS"/bus/iio/devices/iio:device*; do
    [[ -d "$d" ]] || continue
    rd dev "$d/name"; dev=${dev:-${d##*/}}
    for f in "$d"/in_*_raw "$d"/in_*_input; do
      [[ -f "$f" ]] || continue
      [[ "${f##*/}" =~ ^in_(voltage|current|temp|power)([0-9]*)(_(.+))?_(raw|input)$ ]] || continue
      typ=${BASH_REMATCH[1]}; idx=${BASH_REMATCH[2]}; ext=${BASH_REMATCH[4]}; kind=${BASH_REMATCH[5]}
      base="in_${typ}${idx}${ext:+_$ext}"
      [[ $kind == raw && -f "$d/${base}_input" ]] && continue
      rd raw "$f"; [[ "$raw" =~ ^-?[0-9]+$ ]] || continue
      if [[ $kind == raw ]]; then
        sc=1000000; off=0
        for cand in "${base}_scale" "in_${typ}${idx}_scale" "in_${typ}_scale"; do
          [[ -f "$d/$cand" ]] && { rd v "$d/$cand"; dec2u v "$v" && { sc=$v; break; }; }
        done
        for cand in "${base}_offset" "in_${typ}${idx}_offset" "in_${typ}_offset"; do
          [[ -f "$d/$cand" ]] && { rd v "$d/$cand"; dec2u v "$v" && { off=$v; break; }; }
        done
        v=$(((raw * 1000000 + off) * sc / 1000000))        # (raw+off)*escala, em nano-unidades
      else
        v=$((raw * 1000000))
      fi
      rd lab "$d/${base}_label"; lab=${lab:-${ext:-$typ$idx}}
      IIO_DEV+=("$dev"); IIO_LAB+=("$lab"); IIO_TYP+=("$typ"); IIO_VAL+=("$v")
    done
  done
}

sample_hwother() {   # tensao/corrente/potencia/energia do hwmon e alarmes
  local f d base name lab v t u
  HO_LAB=(); HO_TXT=(); AL_LAB=(); AL_ON=()
  for f in "$SYS"/class/hwmon/hwmon*/*; do
    base=${f##*/}; d=${f%/*}
    if [[ "$base" =~ ^(in|curr|power|energy)([0-9]+)_input$ ]]; then
      rd v "$f"; [[ "$v" =~ ^-?[0-9]+$ ]] || continue
      rd name "$d/name"; rd lab "$d/${BASH_REMATCH[1]}${BASH_REMATCH[2]}_label"
      case ${BASH_REMATCH[1]} in
        in) fmt_dec t "$v" 1000 3; u=V ;;
        curr) fmt_dec t "$v" 1000 3; u=A ;;
        power) fmt_dec t "$v" 1000000 3; u=W ;;
        energy) fmt_dec t "$v" 3600000000 3; u=Wh ;;
      esac
      HO_LAB+=("${name:-${d##*/}} ${lab:-${BASH_REMATCH[1]}${BASH_REMATCH[2]}}"); HO_TXT+=("$t $u")
    elif [[ "$base" == *_alarm ]]; then
      rd v "$f"; [[ "$v" == 0 || "$v" == 1 ]] || continue
      rd name "$d/name"; AL_LAB+=("${name:-${d##*/}} ${base%_alarm}"); AL_ON+=("$v")
    fi
  done
}

declare -A TS_MIN TS_MAX TS_SPK
build_temps() {   # AT_KEY/AT_LAB/AT_VAL(milesimos)/AT_NOTE: todas as temperaturas
  AT_KEY=(); AT_LAB=(); AT_VAL=(); AT_NOTE=()
  local i k z zt
  declare -A ZT=()
  for i in "${!ZN_TYPE[@]}"; do
    AT_KEY+=("zone:${ZN_TYPE[i]}"); AT_LAB+=("${ZN_TYPE[i]} (zone)"); AT_VAL+=("${ZN_T[i]}")
    AT_NOTE+=("${ZN_TRIP[i]:+trip ${ZN_TRIP[i]}}"); z=${ZN_TYPE[i]//-/_}; ZT[$z]=${ZN_T[i]}
  done
  for i in "${!HW_NAME[@]}"; do
    z=${HW_NAME[i]//-/_}
    if [[ -z "${HW_LABEL[i]}" && -n "${ZT[$z]}" ]]; then
      local dd=$((ZT[$z] - HW_VAL[i])); (( dd < 0 )) && dd=$((-dd)); (( dd < 600 )) && continue
    fi
    local lab="${HW_NAME[i]} ${HW_LABEL[i]}"; lab=${lab% }
    AT_KEY+=("hwmon:${HW_NAME[i]}:${HW_LABEL[i]}"); AT_LAB+=("$lab"); AT_VAL+=("${HW_VAL[i]}"); AT_NOTE+=("")
  done
  for i in "${!IIO_TYP[@]}"; do
    [[ "${IIO_TYP[i]}" == temp ]] || continue
    AT_KEY+=("iio:${IIO_DEV[i]}:${IIO_LAB[i]}"); AT_LAB+=("${IIO_DEV[i]} ${IIO_LAB[i]}")
    AT_VAL+=("$((IIO_VAL[i] / 1000000))"); AT_NOTE+=("iio")
  done
  [[ -n "$BAT_TM" ]] && { AT_KEY+=("bat"); AT_LAB+=("battery"); AT_VAL+=("$BAT_TM"); AT_NOTE+=("pack"); }
  [[ -n "$PMIC_T" ]] && { AT_KEY+=("pmic"); AT_LAB+=("PMIC (vcgencmd)"); AT_VAL+=("$PMIC_T"); AT_NOTE+=(""); }
  [[ -n "$SOC_T" && ${#ZN_TYPE[@]} -eq 0 ]] && { AT_KEY+=("soc"); AT_LAB+=("SoC (vcgencmd)"); AT_VAL+=("$SOC_T"); AT_NOTE+=(""); }
  for i in "${!AT_KEY[@]}"; do
    k=${AT_KEY[i]}; z=${AT_VAL[i]}
    [[ -z "${TS_MIN[$k]}" ]] || (( z < TS_MIN[$k] )) && TS_MIN[$k]=$z
    [[ -z "${TS_MAX[$k]}" ]] || (( z > TS_MAX[$k] )) && TS_MAX[$k]=$z
    local -a sp=(${TS_SPK[$k]} "$z")
    (( ${#sp[@]} > SPARK_LEN )) && sp=("${sp[@]: -$SPARK_LEN}")
    TS_SPK[$k]="${sp[*]}"
  done
}

spark_of() {   # spark_of OUT "v1 v2 ..."
  local -n _o=$1; local -a __v=($2); local __mn __mx __x __rg
  _o=""; (( ${#__v[@]} && ! ASCII )) || return
  __mn=${__v[0]}; __mx=$__mn
  for __x in "${__v[@]}"; do (( __x < __mn )) && __mn=$__x; (( __x > __mx )) && __mx=$__x; done
  __rg=$((__mx - __mn)); (( __rg < 100 )) && __rg=100
  for __x in "${__v[@]}"; do _o+="${SPK[$((((__x - __mn) * 7 + __rg / 2) / __rg))]}"; done
}

# ───────────────────────────── CSV (mesmo formato do v3.7) ─────────────────────────────
CSV_HEADER='timestamp,epoch,uptime,cpu_usage_pct,load_1m,load_5m,load_15m,cpu_cores,cpu_freq_mhz,cpu_governor,ram_usage_pct,ram_used_gb,ram_total_gb,cpu_temp_c,gpu_temp_c,gpu_temp_source,nvme_temp_c,radio_temperatures,thermal_trend,throttle,gpu_clocks,battery_capacity_pct,battery_name,power_source,battery_status,battery_voltage_v,battery_current_a,battery_power_w,battery_energy_or_charge,battery_reported_health,battery_soc_status,fan_pct,fan_device,fan_type,fan_state_raw,fan_status,fan_on_time,fan_duty_pct,aiov2_gps,aiov2_lora,aiov2_sdr,aiov2_usb,aiov2_power,aiov2_raw,nvme_device,nvme_health,nvme_smart_temp_c,nvme_endurance_used_pct,nvme_spare,nvme_data_read,nvme_data_written,nvme_power_on_hours,nvme_unsafe_shutdowns,nvme_media_errors,nvme_log_entries,nvme_critical_warning,hwmon_sensors,pcie_links,screen_state,screen_brightness,screen_brightness_max,radio_decoders_active,is_charging,fan_rpm,rp1_thermal_trend,peltier_state_manual'
LOG_ERR=""

log_row() {
  (( LOG_ENABLED )) || return
  local now=$1
  (( now - LAST_LOG_TS >= LOG_INTERVAL )) || return
  LAST_LOG_TS=$now
  local ts t_c t_g t_n sens="" pc i l
  printf -v ts '%(%Y-%m-%d %H:%M:%S)T' "$now"
  fmt_m1 t_c "$CPU_T"; fmt_m1 t_g "$GPU_T"; fmt_m1 t_n "$NVME_T"
  for i in "${!SENS_N[@]}"; do
    local tv; fmt_m1 tv "${SENS_V[i]}"
    printf -v l '%-14s %5s C %s' "${SENS_N[i]}" "$tv" "${SENS_S[i]}"; sens+="${sens:+;}$l"
  done
  pc=""; for l in "${PCIE[@]}"; do pc+="${pc:+;}$l"; done
  local -a sm ai=()
  IFS='|' read -r -a sm <<<"$SMART_LINE"
  IFS='|' read -r ai[0] ai[1] ai[2] ai[3] ai[4] ai[5] <<<"$AIO_LINE"   # o texto bruto pode conter |
  local chg=0; [[ "$BSTAT" == Charging ]] && chg=1
  local -a row=("$ts" "$now" "$UPTIME" "$CPU_PCT" "$LOAD1" "$LOAD5" "$LOAD15" "$NCORES" "$FREQ" "$GOV"
    "$RAM_PCT" "$RAM_USED" "$RAM_TOT" "$t_c" "$t_g" "$GPU_NOTE" "$t_n" "$RADIO_T" "$TREND" "$THROT" "$GPU_CLK"
    "$BCAP" "$BNAME" "$BSRC" "$BSTAT" "$BVOLT" "$BCURR" "$BPWR" "$BENG" "$BHEALTH" "$BSOC"
    "$FPCT" "$FDEV" "$FTYPE" "$FPWM" "$FSTAT" "$FTIME" "$FDUTY"
    "${ai[0]}" "${ai[1]}" "${ai[2]}" "${ai[3]}" "${ai[4]}" "${ai[5]}"
    "${sm[0]}" "${sm[1]}" "${sm[2]}" "${sm[3]}" "${sm[4]}" "${sm[5]}" "${sm[6]}" "${sm[7]}" "${sm[8]}" "${sm[9]}" "${sm[10]}" "${sm[11]}"
    "${sens:-N/A}" "$pc" "$SCR_STATE" "$SCR_BRIGHT" "$SCR_MAX" "$DEC" "$chg" "$RPM" "$RP1_TREND" "$PELTIER_STATE")
  local out="" v
  for v in "${row[@]}"; do
    v=${v//$'\r'/ }; v=${v//$'\n'/ }; v=${v//\"/\"\"}
    out+="${out:+,}\"$v\""
  done
  local new=0; [[ -s "$LOG_FILE" ]] || new=1
  {
    (( new )) && printf '%s\n' "$CSV_HEADER"
    printf '%s\n' "$out"
  } >> "$LOG_FILE" 2>/dev/null && LOG_ERR="" || LOG_ERR="cannot write $LOG_FILE"
  (( new )) && give_back "$LOG_FILE"
  [[ -n "$POWER_LOG_FILE" ]] && log_power "$ts" "$now"
}

POWER_HEADER='timestamp,epoch,bat_status,bat_capacity_pct,bat_voltage_v,bat_ocv_v,bat_current_a,bat_current_avg_a,bat_power_w,bat_temp_c,bat_cycles,bat_health_driver,bat_now,bat_full,bat_design,bat_wear_pct,bat_charge_current_a,bat_charge_voltage_v,bat_input_limit_a,bat_time_to_empty_min,bat_time_to_full_min,input_supplies,input_power_w,pmic_rails_w,pmic_ext5v_v,pmic_core_v,pmic_core_a,pmic_rails,vc_volts,session_min,session_wh_out,session_wh_in,session_mah,session_avg_w,session_peak_w,drain_pct_per_h,all_temperatures,hwmon_electrical,iio_channels,hwmon_alarms'
log_power() {   # power_report.log: tudo de energia e todos os sensores (o CSV principal fica como no v3.7)
  local ts=$1 now=$2 kind=charge unit=Ah a b c d e i t ins="" rails="" temps="" ho="" io="" al="" core_v="" core_a="" wear=""
  [[ -n "${BA[energy_now]}${BA[energy_full]}" ]] && { kind=energy; unit=Wh; }
  local -a f=("$ts" "$now" "${BA[status]}" "${BA[capacity]}")
  fmt_dec a "${BA[voltage_now]}" 1000000 3; fmt_dec b "${BA[voltage_ocv]}" 1000000 3
  fmt_dec c "${BA[current_now]}" 1000000 3; fmt_dec d "${BA[current_avg]}" 1000000 3
  t=""; [[ -n "$BAT_TM" ]] && fmt_m1 t "$BAT_TM"
  f+=("$a" "$b" "$c" "$d" "${BPWR#-}" "$t" "${BA[cycle_count]}" "${BA[health]}")
  fmt_dec a "${BA[${kind}_now]}" 1000000 3; fmt_dec b "${BA[${kind}_full]}" 1000000 3; fmt_dec c "${BA[${kind}_full_design]}" 1000000 3
  if [[ "${BA[${kind}_full]}" =~ ^[0-9]+$ && "${BA[${kind}_full_design]}" =~ ^[0-9]+$ ]] && (( BA[${kind}_full_design] > 0 )); then
    e=$((1000 - (BA[${kind}_full] * 1000 + BA[${kind}_full_design] / 2) / BA[${kind}_full_design])); (( e < 0 )) && e=0
    wear="$((e / 10)).$((e % 10))"
  fi
  f+=("${a:+$a$unit}" "${b:+$b$unit}" "${c:+$c$unit}" "$wear")
  fmt_dec a "${BA[constant_charge_current]}" 1000000 2; fmt_dec b "${BA[constant_charge_voltage]}" 1000000 2
  fmt_dec c "${BA[input_current_limit]}" 1000000 2
  d=""; [[ "${BA[time_to_empty_now]}" =~ ^[0-9]+$ ]] && (( BA[time_to_empty_now] > 0 )) && d=$((BA[time_to_empty_now] / 60))
  e=""; [[ "${BA[time_to_full_now]}" =~ ^[0-9]+$ ]] && (( BA[time_to_full_now] > 0 )) && e=$((BA[time_to_full_now] / 60))
  f+=("$a" "$b" "$c" "$d" "$e")
  for i in "${!IN_NAME[@]}"; do
    fmt_dec a "${IN_V[i]}" 1000000 2; fmt_dec b "${IN_I[i]}" 1000000 3
    ins+="${ins:+;}${IN_NAME[i]}:${IN_TYPE[i]}:${IN_ON[i]}:${a}V:${b}A"
  done
  a=""; [[ -n "$IN_TOT" ]] && fmt_dec a "$IN_TOT" 1000000 2
  b=""; [[ -n "$RAILS_TOT" ]] && fmt_dec b "$RAILS_TOT" 1000000 3
  c=""; [[ -n "$EXT5V" ]] && fmt_dec c "$EXT5V" 1000000 3
  for i in "${!RAIL_N[@]}"; do
    local rv ra; fmt_dec rv "${RAIL_V[i]}" 1000000 3; fmt_dec ra "${RAIL_A[i]}" 1000000 4
    rails+="${rails:+;}${RAIL_N[i]}=${rv}V/${ra}A"
    [[ "${RAIL_N[i]}" == VDD_CORE ]] && { fmt_dec core_v "${RAIL_V[i]}" 1000000 4; fmt_dec core_a "${RAIL_A[i]}" 1000000 4; }
  done
  f+=("$ins" "$a" "$b" "$c" "$core_v" "$core_a" "$rails" "${VOLTS// /;}")
  local sm=$((SE_DUR / 6)); t="$((sm / 10)).$((sm % 10))"
  local o4 i4; fmt_dec o4 "$S_OUT" 360000000 4; fmt_dec i4 "$S_IN" 360000000 4
  d=""; [[ -n "$SE_DRAIN" ]] && d="${SE_DRAIN#+}"
  f+=("$t" "$o4" "$i4" "$SE_MAH1" "$SE_AVG" "$SE_PEAK" "$d")
  for i in "${!AT_KEY[@]}"; do fmt_m1 a "${AT_VAL[i]}"; temps+="${temps:+;}${AT_LAB[i]}=$a"; done
  for i in "${!HO_LAB[@]}"; do ho+="${ho:+;}${HO_LAB[i]}=${HO_TXT[i]// /}"; done
  for i in "${!IIO_TYP[@]}"; do
    local u; case ${IIO_TYP[i]} in voltage) u=V ;; current) u=A ;; power) u=W ;; temp) u=°C ;; esac
    fmt_dec a "${IIO_VAL[i]}" 1000000000 3; io+="${io:+;}${IIO_DEV[i]} ${IIO_LAB[i]}=$a$u"
  done
  for i in "${!AL_LAB[@]}"; do [[ "${AL_ON[i]}" == 1 ]] && a=ALARM || a=ok; al+="${al:+;}${AL_LAB[i]}=$a"; done
  f+=("$temps" "$ho" "$io" "$al")
  local out="" v
  for v in "${f[@]}"; do v=${v//\"/\"\"}; out+="${out:+,}\"$v\""; done
  local new=0; [[ -s "$POWER_LOG_FILE" ]] || new=1
  {
    (( new )) && printf '%s\n' "$POWER_HEADER"
    printf '%s\n' "$out"
  } >> "$POWER_LOG_FILE" 2>/dev/null || LOG_ERR="cannot write $POWER_LOG_FILE"
  (( new )) && give_back "$POWER_LOG_FILE"
}

# ───────────────────────────── tela ─────────────────────────────
FB=""; PX=0
put() {  # put linha coluna larg_max cor texto
  local r=$1 c=$2 mw=$3 t=$5
  (( mw <= 0 || r < 1 || r > ROWS )) && { PX=$c; return; }
  t=${t:0:mw}
  FB+="${ESC}[${r};${c}H${4}${t}${RST}"
  PX=$((c + ${#t}))
}
seq_put() {  # seq_put linha coluna larg_max cor texto [cor texto]...
  local r=$1 c=$2 mw=$3; shift 3
  local end=$((c + mw))
  while (( $# >= 2 && c < end )); do
    put "$r" "$c" $((end - c)) "$1" "$2"; c=$PX; shift 2
  done
  PX=$c
}
hline() { local -n _o=$1; printf -v _o '%*s' "$2" ''; _o=${_o// /$B_H}; }
padr() { local -n __o=$1; local __t=${2:0:$3} __f; printf -v __f '%*s' $(($3 - ${#__t})) ''; __o="$__t$__f"; }   # alinha a esquerda
padl() { local -n __o=$1; local __t=${2:0:$3} __f; printf -v __f '%*s' $(($3 - ${#__t})) ''; __o="$__f$__t"; }   # alinha a direita

box() {  # box linha coluna altura largura titulo extra cor_titulo
  local y=$1 x=$2 h=$3 w=$4 title=$5 extra=$6 tc=$7 hl i
  (( h < 2 || w < 6 )) && return
  hline hl $((w - 2))
  put "$y" "$x" "$w" "$C_BORDER" "$B_TL$hl$B_TR"
  for ((i = 1; i < h - 1; i++)); do
    put $((y + i)) "$x" 1 "$C_BORDER" "$B_V"; put $((y + i)) $((x + w - 1)) 1 "$C_BORDER" "$B_V"
  done
  put $((y + h - 1)) "$x" "$w" "$C_BORDER" "$B_BL$hl$B_BR"
  put "$y" $((x + 2)) 1 "$C_BORDER" "$B_LT"
  put "$y" $((x + 3)) $((w - 6)) "$tc$BOLD" " $title "
  put "$y" "$PX" 1 "$C_BORDER" "$B_RT"
  if [[ -n "$extra" ]]; then
    local ex=" $extra " xx
    xx=$((x + w - 3 - ${#ex}))
    if (( xx > x + 8 + ${#title} )); then
      put "$y" "$xx" 1 "$C_BORDER" "$B_LT"; put "$y" $((xx + 1)) ${#ex} "$C_DIM" "$ex"
      put "$y" $((xx + 1 + ${#ex})) 1 "$C_BORDER" "$B_RT"
    fi
  fi
}

meter() {  # meter linha coluna larg rotulo num den valor grade larg_rotulo larg_valor cor_valor
  local y=$1 x=$2 w=$3 lab=$4 n=$5 d=$6 val=$7 g=$8 lw=${9:-11} vw=${10:-10} vc=${11:-$C_HI}
  local bw=$((w - lw - vw - 1)) filled i gi last=-1 col s=""
  padr lab "$lab" "$lw"
  put "$y" "$x" "$lw" "$C_WHITE" "$lab"
  if (( bw >= 3 )); then
    (( d <= 0 )) && d=1
    (( n < 0 )) && n=0
    filled=$(((n * bw + d / 2) / d)); (( filled > bw )) && filled=$bw
    for ((i = 0; i < filled; i++)); do
      gi=$((i * 10 / bw)); (( gi > 9 )) && gi=9
      if (( gi != last )); then gcol col "$g" "$gi"; s+="$col"; last=$gi; fi
      s+="$SQ_FULL"
    done
    if (( filled < bw )); then
      local e; printf -v e '%*s' $((bw - filled)) ''; e=${e// /$SQ_EMPTY}
      s+="${ESC}[2m${C_DIM}$e"
    fi
    FB+="${ESC}[${y};$((x + lw))H${s}${RST}"
    local v; padl v "$val" "$vw"
    put "$y" $((x + lw + bw + 1)) "$vw" "$vc" "$v"
  else
    put "$y" $((x + lw)) $((w - lw)) "$vc" "$val"
  fi
}

graph() {  # graph linha coluna altura largura ARRAY lo hi grade
  local y=$1 x=$2 h=$3 w=$4 lo=$6 hi=$7 g=$8
  local -n _a=$5
  (( h <= 0 || w <= 0 || hi <= lo )) && return
  local n=${#_a[@]} cols dots=$((h * 4)) j idx v k
  (( ASCII )) && { cols=$w; dots=$h; } || cols=$((2 * w))
  local -a K=()
  for ((j = 0; j < cols; j++)); do
    idx=$((n - cols + j)); k=0
    if (( idx >= 0 )); then
      v=${_a[idx]}
      if [[ "$v" =~ ^-?[0-9]+$ ]] && (( v > lo )); then
        k=$((((v - lo) * dots + (hi - lo) / 2) / (hi - lo)))
        (( k > dots )) && k=$dots; (( k == 0 )) && k=1
      fi
    fi
    K[j]=$k
  done
  local cy cx base kl kr row col gi
  for ((cy = 0; cy < h; cy++)); do
    row=""
    gi=$(((2 * (h - cy) - 1) * 10 / (2 * h))); (( gi > 9 )) && gi=9
    gcol col "$g" "$gi"
    if (( ASCII )); then
      for ((cx = 0; cx < w; cx++)); do (( K[cx] >= h - cy )) && row+="#" || row+=" "; done
    else
      base=$(((h - 1 - cy) * 4))
      for ((cx = 0; cx < w; cx++)); do
        kl=$((K[2 * cx] - base)); kr=$((K[2 * cx + 1] - base))
        (( kl < 0 )) && kl=0; (( kl > 4 )) && kl=4; (( kr < 0 )) && kr=0; (( kr > 4 )) && kr=4
        row+="${BRA[LC[kl] | RC[kr]]}"
      done
    fi
    FB+="${ESC}[$((y + cy));${x}H${col}${row}${RST}"
  done
}

sq() {  # sq OUT_TEXT OUT_COR valor
  local -n _t=$1 _c=$2
  case "${3^^}" in
    ON|1) _t=$SQ_ON; _c=$C_GREEN ;;
    OFF|0) _t=$SQ_OFF; _c=$C_DIM ;;
    *) _t=$3; _c=$C_CYAN ;;
  esac
}

term_size() { local s; s=$(stty size </dev/tty 2>/dev/null) && read -r ROWS COLS <<<"$s"; ROWS=${ROWS:-24}; COLS=${COLS:-80}; }

draw() {
  FB="${ESC}[?2026h${ESC}[H"
  local r
  for ((r = 1; r <= ROWS; r++)); do FB+="${ESC}[${r};1H${ESC}[2K"; done
  if (( COLS < 80 || ROWS < 24 )); then
    put 1 1 "$COLS" "$C_YELLOW" "Terminal too small: ${COLS}x${ROWS} - need at least 80x24 (q to quit)"
    printf '%s' "$FB${ESC}[?2026l"; return
  fi
  local body=$((ROWS - 2)) hA hB hC L R
  hA=$((body * 40 / 100)); (( hA < 10 )) && hA=10
  hB=$((body * 27 / 100)); (( hB < 8 )) && hB=8
  hC=$((body - hA - hB))
  if (( hC < 8 )); then hB=$((body - hA - 8)); (( hB < 7 )) && hB=7; hC=$((body - hA - hB)); fi
  L=$((COLS / 2)); R=$((COLS - L))
  draw_header
  panel_cpu 2 1 "$hA" "$L"
  panel_temps 2 $((L + 1)) "$hA" "$R"
  panel_battery $((2 + hA)) 1 "$hB" "$L"
  panel_fan $((2 + hA)) $((L + 1)) "$hB" "$R"
  panel_smart $((2 + hA + hB)) 1 "$hC" "$L"
  panel_diag $((2 + hA + hB)) $((L + 1)) "$hC" "$R"
  draw_footer
  FB+="${ESC}[?2026l"
  printf '%s' "$FB"
}

draw_header() {
  local plat pc clk lg lgc
  rd plat "$DT_MODEL"; plat=${plat//$'\0'/}; plat=${plat/Raspberry Pi/RPi}; plat=${plat/Compute Module/CM}
  plat=${plat:-CM5/Linux}
  put 1 1 30 "$REV$BOLD" " uCONSOLE CM5 HW MONITOR "
  [[ "$PELTIER_STATE" == ON ]] && pc=$C_GREEN || pc=$C_DIM
  if (( LOG_ENABLED )); then lg="${LOG_INTERVAL}s ${LOG_FILE##*/}"; [[ -n "$LOG_ERR" ]] && lgc=$C_RED || lgc=$C_DIM
  else lg="off"; lgc=$C_DIM; fi
  printf -v clk '%(%Y-%m-%d %H:%M:%S)T' -1
  (( COLS < 110 )) && clk=${clk:11}
  seq_put 1 $((PX + 1)) $((COLS - PX - ${#clk} - 2)) "$C_HI" "${plat:0:28}" "$C_BORDER" " $B_V " "$C_WHITE" "up $UPTIME" \
    "$C_BORDER" " $B_V " "$C_WHITE" "PELTIER " "$pc" "$PELTIER_STATE" "$C_BORDER" " $B_V " "$C_WHITE" "LOG " "$lgc" "$lg"
  put 1 $((COLS - ${#clk})) "${#clk}" "$C_DIM" "$clk"
}

draw_footer() {
  local lgs="off"; (( LOG_ENABLED )) && lgs="on"
  seq_put "$ROWS" 2 $((COLS - 3)) "$C_HI$BOLD" "q" "$C_DIM" " quit   " "$C_HI$BOLD" "Tab" "$C_DIM" " page $PAGE/2   " \
    "$C_HI$BOLD" "p" "$C_DIM" " peltier   " \
    "$C_HI$BOLD" "l" "$C_DIM" " log:$lgs   " "$C_HI$BOLD" "s" "$C_DIM" " smart now   " "$C_RED" "$LOG_ERR"
}

panel_cpu() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) fr="N/A"
  [[ "$FREQ" != N/A ]] && fr="$FREQ MHz"
  box "$y" "$x" "$h" "$w" "${I_CPU}CPU / SYSTEM" "$NCORES cores $MID $fr $MID $GOV" "$C_GREEN"
  local lines=4; (( ${#CORES_PCT[@]} )) && lines=5
  local gh=$((h - 2 - lines)) r
  if (( gh >= 2 )); then
    graph $((y + 1)) "$ix" "$gh" "$iw" H_CPU 0 100 cpu
    put $((y + 1)) "$ix" 12 "$C_WHITE$BOLD" "CPU ${CPU_PCT}%"
  else gh=0; fi
  r=$((y + 1 + gh))
  meter "$r" "$ix" "$iw" "CPU usage" "$CPU_PCT" 100 "${CPU_PCT}%" cpu; r=$((r + 1))
  if (( ${#CORES_PCT[@]} )); then
    local nc=${#CORES_PCT[@]} cw xx=$ix i c bw nf s col
    (( nc > 8 )) && nc=8
    cw=$(((iw - 2) / nc)); (( cw < 8 )) && cw=8; bw=$((cw - 8))
    for ((i = 0; i < nc; i++)); do
      c=${CORES_PCT[i]}
      put "$r" "$xx" 3 "$C_DIM" "C$i"
      nf=$(((c * bw + 50) / 100)); gi=$((c / 10)); (( gi > 9 )) && gi=9; gcol col cpu "$gi"
      printf -v s '%*s' "$nf" ''; s=${s// /${SQ_FULL/■/▪}}
      put "$r" $((xx + 3)) "$bw" "$col" "$s"
      printf -v s '%*s' $((bw - nf)) ''; s=${s// /$MID}
      put "$r" $((xx + 3 + nf)) $((bw - nf)) "$C_DIM" "$s"
      printf -v s '%3d%%' "$c"; put "$r" $((xx + 3 + bw)) 4 "$C_WHITE" "$s"
      xx=$((xx + cw))
    done
    r=$((r + 1))
  fi
  local l1=${LOAD1/./} ; l1=$((10#${l1:-0}))
  meter "$r" "$ix" "$iw" "Load avg" "$l1" $((NCORES * 100)) "$LOAD1 $LOAD5 $LOAD15" cpu 11 16; r=$((r + 1))
  meter "$r" "$ix" "$iw" "RAM" "$RAM_PCT" 100 "${RAM_PCT}% ${RAM_USED}/${RAM_TOT}G" cpu 11 16; r=$((r + 1))
  seq_put "$r" "$ix" "$iw" "$C_WHITE" "GPU clocks " "$C_HI" "$GPU_CLK"
}

panel_temps() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) tc
  box "$y" "$x" "$h" "$w" "${I_TEMP}TEMPERATURES" "trend $TREND" "$C_ORANGE"
  local -a oth=()
  local i
  for i in "${!AT_KEY[@]}"; do
    [[ "${AT_KEY[i]}" == zone:* || "${AT_KEY[i]}" == *cpu* || "${AT_KEY[i]}" == *rp1_adc* || "${AT_KEY[i]}" == *nvme* ]] && continue
    oth+=("$i")
  done
  local need=5 gh n_oth
  n_oth=$((h - 2 - need - 2)); (( n_oth > ${#oth[@]} )) && n_oth=${#oth[@]}; (( n_oth < 0 )) && n_oth=0
  gh=$((h - 2 - need - n_oth))
  local tcpu trp1 cc rc
  fmt_m1 tcpu "$CPU_T"; fmt_m1 trp1 "$RP1_T"; temp_col cc "$CPU_T"; temp_col rc "$RP1_T"
  if (( gh >= 2 )); then
    graph $((y + 1)) "$ix" "$gh" "$iw" H_TEMP 25000 85000 heat
    seq_put $((y + 1)) "$ix" "$iw" "$C_WHITE$BOLD" "CPU " "$cc" "$tcpu °C" "$C_WHITE" "  RP1 " "$rc" "$trp1 °C"
    local lab="25-85 °C"; put $((y + 1)) $((ix + iw - ${#lab})) ${#lab} "$C_DIM" "$lab"
  else gh=0; fi
  local r=$((y + 1 + gh)) lab t st sc tv note
  for lab in CPU GPU NVMe RP1; do
    case $lab in
      CPU) t=$CPU_T; note="" ;;
      GPU) t=$GPU_T; [[ "$GPU_NOTE" == "*" ]] && note=" (SoC)" || note="" ;;
      NVMe) t=$NVME_T; note="" ;;
      RP1) t=$RP1_T; note="" ;;
    esac
    status_temp_short st "$t"; status_col sc "$st"; fmt_m1 tv "$t"
    local num=0; [[ "$t" =~ ^-?[0-9]+$ ]] && num=$((t - 20000))
    meter "$r" "$ix" "$iw" "$lab$note" "$num" 65000 "${tv}°C $st" heat 11 16 "$sc"
    r=$((r + 1))
  done
  local spk="" v mn mx
  if (( ${#RP1_SPARK[@]} && ! ASCII )); then
    mn=${RP1_SPARK[0]}; mx=$mn
    for v in "${RP1_SPARK[@]}"; do (( v < mn )) && mn=$v; (( v > mx )) && mx=$v; done
    local rg=$((mx - mn)); (( rg < 100 )) && rg=100
    for v in "${RP1_SPARK[@]}"; do spk+="${SPK[$((((v - mn) * 7 + rg / 2) / rg))]}"; done
  fi
  local c1 c2; trend_col c1 "$RP1_TREND"; trend_col c2 "$TREND"
  seq_put "$r" "$ix" "$iw" "$C_WHITE" "RP1 trend " "$c1" "$RP1_TREND" "$rc" "  $spk" "$C_WHITE" "   CPU trend " "$c2" "$TREND"
  r=$((r + 1))
  for ((i = 0; i < n_oth; i++)); do
    local k=${oth[i]} nm ss
    fmt_m1 tv "${AT_VAL[k]}"; temp_col tc "${AT_VAL[k]}"; status_temp_short ss "${AT_VAL[k]}"; status_col sc "$ss"
    padr nm "${AT_LAB[k]:0:21}" 22
    seq_put "$r" "$ix" "$iw" "$C_DIM" "$nm" "$tc" "$tv °C" "$sc" "  $ss"
    r=$((r + 1))
  done
}

panel_battery() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) extra="$BSTAT"
  if [[ -n "$BHOURS" ]]; then
    local hm; printf -v hm '%dh%02dmin' $((BHOURS / 60)) $((BHOURS % 60))
    [[ "$BSTAT" == Discharging ]] && extra="≈ $hm left" || extra="≈ $hm to full"
  fi
  box "$y" "$x" "$h" "$w" "${I_BAT}BATTERY / POWER" "$extra" "$C_YELLOW"
  if [[ "$BCAP" == "BAT N/A" ]]; then
    put $((y + 1)) "$ix" "$iw" "$C_DIM" "no battery found in /sys/class/power_supply"; return
  fi
  local r=$((y + 1)) sc hc stc cap=0
  status_col sc "$BSOC"; status_col hc "$BHEALTH"
  [[ "$BCAP" =~ ^[0-9]+$ ]] && cap=$BCAP
  meter "$r" "$ix" "$iw" "Battery" "$cap" 100 "${BCAP}%" good 11 10 "$sc"; r=$((r + 1))
  [[ "$BSTAT" == Charging ]] && stc=$C_GREEN || stc=$C_HI
  local srcp; padr srcp "$BSRC" 7
  local -a L1=("$C_WHITE" "Source  " "$C_HI" "$srcp" "$C_WHITE" "State  " "$stc" "$BSTAT")
  local -a L2=("$C_WHITE" "Voltage " "$C_HI" "$BVOLT V" "$C_WHITE" "   Current " "$C_HI" "$BCURR A" "$C_WHITE" "   Power " "$C_YELLOW" "$BPWR W")
  local -a L3=("$C_WHITE" "Energy  " "$C_HI" "$BENG" "$C_WHITE" "   Health " "$hc" "$BHEALTH")
  local -a L4=("$C_WHITE" "SoC     " "$sc" "$BSOC")
  if [[ -n "$BAT_TM" ]]; then local btv btc; fmt_m1 btv "$BAT_TM"; temp_col btc "$BAT_TM"; L4+=("$C_WHITE" "   Temp " "$btc" "$btv °C"); fi
  if [[ -n "${BA[cycle_count]}" ]]; then L4+=("$C_WHITE" "   Cycles " "$C_HI" "${BA[cycle_count]}"); else L4+=("$C_DIM" "   $BNAME"); fi
  local -a L5=() L6=()
  if [[ -n "$SE_AVG" ]]; then
    L5=("$C_WHITE" "Session " "$C_YELLOW" "$SE_OUT Wh out")
    [[ "$SE_IN" != 0.000 ]] && L5+=("$C_GREEN" "  $SE_IN Wh in")
    L5+=("$C_WHITE" "  avg " "$C_HI" "$SE_AVG W" "$C_WHITE" "  peak " "$C_HI" "$SE_PEAK W")
  fi
  local ii t1
  for ii in "${!IN_NAME[@]}"; do
    [[ "${IN_ON[ii]}" == 1 ]] || continue
    local va ia; fmt_dec va "${IN_V[ii]}" 1000000 2; fmt_dec ia "${IN_I[ii]}" 1000000 2
    L6=("$C_WHITE" "Input   " "$C_GREEN" "${IN_TYPE[ii]} ${va:-?} V ${ia:-?} A"); break
  done
  if [[ -n "$RAILS_TOT" ]]; then
    fmt_dec t1 "$RAILS_TOT" 1000000 2
    (( ${#L6[@]} )) && L6+=("$C_WHITE" "   ") || L6=("$C_WHITE" "CM5     ")
    L6+=("$C_HI" "rails $t1 W")
    [[ -n "$EXT5V" ]] && { fmt_dec t1 "$EXT5V" 1000000 2; L6+=("$C_DIM" " $MID 5V $t1 V"); }
  fi
  local k
  for k in L1 L2 L3 L4 L5 L6; do
    local -n _c=$k; (( ${#_c[@]} )) || { unset -n _c; continue; }; unset -n _c
    (( r >= y + h - 1 )) && break
    local -n _l=$k; seq_put "$r" "$ix" "$iw" "${_l[@]}"; unset -n _l
    r=$((r + 1))
  done
  local gh=$((y + h - 1 - r))
  if (( gh >= 2 )); then
    local mx=500 v
    for v in "${H_W[@]: -$((2 * iw))}"; do [[ "$v" =~ ^[0-9]+$ ]] && (( v * 115 / 100 > mx )) && mx=$((v * 115 / 100)); done
    graph "$r" "$ix" "$gh" "$iw" H_W 0 "$mx" power
    local lab="W 0-$(((mx + 50) / 100))"; put "$r" $((ix + iw - ${#lab})) ${#lab} "$C_DIM" "$lab"
  fi
}

panel_fan() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4))
  box "$y" "$x" "$h" "$w" "${I_FAN}FAN / COOLING" "duty ${FDUTY}%" "$C_CYAN"
  local r=$((y + 1)) icon ic p=0
  [[ "$FPCT" =~ ^[0-9]+$ ]] && p=$FPCT
  if (( p > 0 )); then
    local per=$((3 - p * 2 / 100)); (( per < 1 )) && per=1
    if (( (BLINK / per) % 2 == 0 )); then icon=$DOT_ON; ic=$C_YELLOW; else icon=$DOT_OFF; ic=$C_DIM; fi
  else icon=$DOT_OFF; ic=$C_DIM; fi
  put "$r" "$ix" 1 "$ic" "$icon"
  local rpm=""; [[ "$RPM" != N/A ]] && rpm=" $RPM rpm"
  meter "$r" $((ix + 2)) $((iw - 2)) "Fan" "$p" 100 "${FPCT}%$rpm" fan 9 12
  r=$((r + 1))
  local st stc pt ptc pcol
  sq st stc "$FSTAT"; sq pt ptc "$PELTIER_STATE"
  [[ "$PELTIER_STATE" == ON ]] && pcol=$C_GREEN || pcol=$C_DIM
  local -a L1=("$C_WHITE" "Device  " "$C_HI" "$FDEV" "$C_DIM" "  ($FTYPE)")
  local -a L2=("$C_WHITE" "PWM     " "$C_HI" "$FPWM" "$C_WHITE" "   State " "$stc" "$st" "$C_WHITE" " $FSTAT" "$C_WHITE" "   On-time " "$C_HI" "$FTIME")
  local -a L3=("$C_WHITE" "Peltier " "$ptc" "$pt" "$pcol" " $PELTIER_STATE" "$C_DIM" "   manual (key p)")
  local k
  for k in L1 L2 L3; do
    (( r >= y + h - 1 )) && break
    local -n _l=$k; seq_put "$r" "$ix" "$iw" "${_l[@]}"; unset -n _l
    r=$((r + 1))
  done
  local gh=$((y + h - 1 - r))
  if (( gh >= 2 )); then
    graph "$r" "$ix" "$gh" "$iw" H_FAN 0 100 fan
    put "$r" $((ix + iw - 5)) 5 "$C_DIM" "fan %"
  fi
}

panel_smart() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) upd="-"
  local dev health temp used spare rdd wr hours unsafe media logn crit
  IFS='|' read -r dev health temp used spare rdd wr hours unsafe media logn crit <<<"$SMART_LINE"
  (( SMART_TS > 0 )) && printf -v upd '%(%H:%M:%S)T' "$SMART_TS"
  box "$y" "$x" "$h" "$w" "${I_SMART}NVMe SMART" "every ${SMART_INTERVAL}s $MID $upd" "$C_MAG"
  local r=$((y + 1))
  if [[ "$dev" == N/A ]]; then
    put "$r" "$ix" "$iw" "$C_DIM" "$health"
    put $((r + 1)) "$ix" "$iw" "$C_DIM" "smartctl needs root: run with sudo or allow"
    put $((r + 2)) "$ix" "$iw" "$C_DIM" "'sudo -n smartctl' (NOPASSWD) for this user"
    return
  fi
  local life="N/A" us="OK" hc lc uc tc cc mc tv u=0
  if [[ "$used" =~ ^[0-9]+$ ]]; then
    u=$used
    if (( used >= 100 )); then life="CRIT"; elif (( used >= 90 )); then life="BAD"; elif (( used >= 70 )); then life="ATT"; else life="OK"; fi
  fi
  [[ "$unsafe" =~ ^[0-9]+$ ]] && (( unsafe >= 50 )) && us="ATT"
  status_col hc "$health"; status_col lc "$life"; status_col uc "$us"
  [[ "$temp" =~ ^[0-9]+$ ]] && temp_col tc $((temp * 1000)) || tc=$C_DIM
  [[ "$crit" == 0x00 || "$crit" == 0 ]] && cc=$C_GREEN || cc=$C_RED
  [[ "$media" == 0 ]] && mc=$C_GREEN || mc=$C_RED
  local -a L1=("$C_WHITE" "Device  " "$C_HI" "$dev" "$C_WHITE" "   Health " "$hc" "$health")
  local -a L2=("$C_WHITE" "Temp    " "$tc" "$temp °C" "$C_WHITE" "   Critical warning " "$cc" "$crit")
  local -a L4=("$C_WHITE" "Spare   " "$C_HI" "$spare" "$C_WHITE" "   Hours " "$C_HI" "$hours h")
  local -a L5=("$C_WHITE" "Read    " "$C_HI" "$rdd" "$C_WHITE" "   Written " "$C_HI" "$wr")
  local -a L6=("$C_WHITE" "Unsafe shutdowns " "$C_HI" "$unsafe" "$uc" " $us" "$C_WHITE" "   Media errors " "$mc" "$media" "$C_WHITE" "   Log " "$C_HI" "$logn")
  local k
  for k in L1 L2 L3 L4 L5 L6; do
    (( r >= y + h - 1 )) && break
    if [[ $k == L3 ]]; then
      meter "$r" "$ix" "$iw" "Endurance" "$u" 100 "${used}% used $life" cpu 10 15 "$lc"
    else
      local -n _l=$k; seq_put "$r" "$ix" "$iw" "${_l[@]}"; unset -n _l
    fi
    r=$((r + 1))
  done
}

panel_diag() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4))
  box "$y" "$x" "$h" "$w" "${I_PCIE}PCIe / DIAGNOSTICS" "$MACH $MID ${KREL:0:18}" "$C_BLUE"
  local gps lora sdr usb apow araw
  IFS='|' read -r gps lora sdr usb apow araw <<<"$AIO_LINE"
  local r=$((y + 1)) tc t1 c1 t2 c2 t3 c3 t4 c4 ts cs tch cch
  status_col tc "${THROT##* }"
  local -a rows=()
  local -a R0=("$C_WHITE" "Throttle " "$tc" "$THROT")
  local -a R1=()
  if [[ -n "$THROT_FLAGS" ]]; then
    local f IFS_OLD=$IFS; IFS='|'
    for f in $THROT_FLAGS; do
      [[ -z "$f" ]] && continue
      [[ "$f" == *"(now)"* ]] && R1+=("$C_RED" "  $f") || R1+=("$C_YELLOW" "  $f")
    done
    IFS=$IFS_OLD
  fi
  sq t1 c1 "$gps"; sq t2 c2 "$lora"; sq t3 c3 "$sdr"; sq t4 c4 "$usb"
  local -a R2=("$C_WHITE" "AIO  GPS " "$c1" "$t1" "$C_WHITE" "  LORA " "$c2" "$t2" "$C_WHITE" "  SDR " "$c3" "$t3" "$C_WHITE" "  USB " "$c4" "$t4" "$C_WHITE" "   Power " "$C_YELLOW" "$apow")
  if [[ "${apow%W}" =~ ^([0-9]+)(\.([0-9]))? ]] && (( ! ASCII )); then
    local d10=$((10#${BASH_REMATCH[1]} * 10 + 10#${BASH_REMATCH[3]:-0})) nb s e
    nb=$(((d10 + 5) / 10)); (( nb > 10 )) && nb=10
    printf -v s '%*s' "$nb" ''; printf -v e '%*s' $((10 - nb)) ''
    R2+=("$C_YELLOW" " ${s// /▪}" "$C_DIM" "${e// /·}")
  fi
  local -a R2b=()
  [[ "$gps" == N/A ]] && R2b=("$C_WHITE" "aiov2  " "$C_DIM" "$araw")
  sq ts cs "$SCR_STATE"; [[ "$BSTAT" == Charging ]] && sq tch cch ON || sq tch cch OFF
  local -a R3=("$C_WHITE" "Screen " "$cs" "$ts" "$C_HI" " $SCR_BRIGHT/$SCR_MAX" "$C_WHITE" "   Charging " "$cch" "$tch")
  local dc; [[ "$DEC" == none ]] && dc=$C_DIM || dc=$C_GREEN
  local -a R4=("$C_WHITE" "Decoders " "$dc" "$DEC")
  local -a R5=("$C_WHITE" "Radio temp " "$C_CYAN" "$RADIO_T")
  local k
  for k in R0 R1 R2 R2b R3 R4 R5; do
    local -n _l=$k
    if (( ${#_l[@]} )); then
      (( r >= y + h - 1 )) && { unset -n _l; return; }
      seq_put "$r" "$ix" "$iw" "${_l[@]}"; r=$((r + 1))
    fi
    unset -n _l
  done
  local p
  for p in "${PCIE[@]}"; do
    (( r >= y + h - 1 )) && return
    seq_put "$r" "$ix" "$iw" "$C_WHITE" "PCIe " "$C_HI" "$p"; r=$((r + 1))
  done
}

# ───────────────────────────── pagina 2: energia e todos os sensores ─────────────────────────────
draw2() {
  FB="${ESC}[?2026h${ESC}[H"
  local r
  for ((r = 1; r <= ROWS; r++)); do FB+="${ESC}[${r};1H${ESC}[2K"; done
  if (( COLS < 80 || ROWS < 24 )); then
    put 1 1 "$COLS" "$C_YELLOW" "Terminal too small: ${COLS}x${ROWS} - need at least 80x24 (q to quit)"
    printf '%s' "$FB${ESC}[?2026l"; return
  fi
  local body=$((ROWS - 2)) hA hB L R
  hA=$((body * 52 / 100)); (( hA < 11 )) && hA=11
  hB=$((body - hA)); L=$((COLS / 2)); R=$((COLS - L))
  draw_header
  panel_batdetail 2 1 "$hA" "$L"
  panel_energy 2 $((L + 1)) "$hA" "$R"
  panel_rails $((2 + hA)) 1 "$hB" "$L"
  panel_sensors $((2 + hA)) $((L + 1)) "$hB" "$R"
  draw_footer
  FB+="${ESC}[?2026l"
  printf '%s' "$FB"
}

panel_batdetail() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4))
  box "$y" "$x" "$h" "$w" "${I_BAT}BATTERY DETAIL" "${BA[_name]:-no battery} $MID ${BA[technology]:-?}" "$C_YELLOW"
  if (( ${#BA[@]} == 0 )); then put $((y + 1)) "$ix" "$iw" "$C_DIM" "no battery found in /sys/class/power_supply"; return; fi
  local sc cap=0; status_col sc "$BSOC"; [[ "$BCAP" =~ ^[0-9]+$ ]] && cap=$BCAP
  meter $((y + 1)) "$ix" "$iw" "Capacity" "$cap" 100 "${BCAP}% $BSOC" good 11 14 "$sc"
  local rows=$((h - 3)) n=${#BD_L[@]} ncol cw k cx cy lab vc lw=15
  (( rows <= 0 || n == 0 )) && return
  ncol=$(((n + rows - 1) / rows)); cw=$((iw / ncol))
  for ((k = 0; k < n; k++)); do
    cx=$((k / rows)); cy=$((k % rows))
    padr lab "${BD_L[k]}" "$lw"
    vc=$C_HI; [[ "${BD_L[k]}" == "Driver health" ]] && status_col vc "${BD_V[k]}"
    [[ "${BD_V[k]}" == Good ]] && vc=$C_GREEN
    seq_put $((y + 2 + cy)) $((ix + cx * cw)) $((cw - 1)) "$C_WHITE" "$lab" "$vc" "${BD_V[k]}"
  done
}

panel_energy() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) dur
  printf -v dur '%dh%02dm' $((SE_DUR / 3600)) $(((SE_DUR % 3600) / 60))
  box "$y" "$x" "$h" "$w" "${I_POW}ENERGY / INPUT" "session $dur" "$C_GREEN"
  local r=$((y + 1)) end=$((y + h - 3)) t
  local -a L=("$C_WHITE" "Battery " "$C_YELLOW" "${BPWR#-} W" "$C_DIM" " $BSTAT")
  if [[ -n "$IN_TOT" ]]; then fmt_dec t "$IN_TOT" 1000000 2; L+=("$C_WHITE" "   Input " "$C_GREEN" "$t W"); fi
  if [[ -n "$RAILS_TOT" ]]; then fmt_dec t "$RAILS_TOT" 1000000 2; L+=("$C_WHITE" "   CM5 rails " "$C_HI" "$t W"); fi
  seq_put "$r" "$ix" "$iw" "${L[@]}"; r=$((r + 1))
  seq_put "$r" "$ix" "$iw" "$C_WHITE" "Session " "$C_YELLOW" "$SE_OUT Wh out" "$C_GREEN" "   $SE_IN Wh in" "$C_HI" "   $SE_MAH mAh"
  r=$((r + 1))
  if [[ -n "$SE_AVG" ]]; then
    seq_put "$r" "$ix" "$iw" "$C_WHITE" "Power   " "$C_DIM" "avg " "$C_HI" "$SE_AVG W" "$C_DIM" "   min " "$C_HI" "$SE_LOW W" \
      "$C_DIM" "   peak " "$C_YELLOW" "$SE_PEAK W"
    r=$((r + 1))
  fi
  if [[ -n "$SE_DRAIN" ]]; then
    local -a D=("$C_WHITE" "Drain   ")
    (( SE_DRAIN_T > 0 )) && D+=("$C_YELLOW" "$SE_DRAIN %/h") || D+=("$C_GREEN" "$SE_DRAIN %/h")
    if (( SE_DRAIN_T > 1 )) && [[ "$BCAP" =~ ^[0-9]+$ ]]; then
      local mins=$((BCAP * 600 / SE_DRAIN_T))
      D+=("$C_DIM" "   ≈ $((mins / 60))h$(printf '%02d' $((mins % 60)))min to empty at this rate")
    fi
    seq_put "$r" "$ix" "$iw" "${D[@]}"
  else
    seq_put "$r" "$ix" "$iw" "$C_WHITE" "Drain   " "$C_DIM" "measuring (needs 2 min and a 1% change)"
  fi
  r=$((r + 1))
  local i st sc nm
  for i in "${!IN_NAME[@]}"; do
    (( r >= end )) && break
    [[ "${IN_ON[i]}" == 1 ]] && sq st sc ON || sq st sc OFF
    padr nm "${IN_NAME[i]:0:14}" 15
    local -a I=("$C_WHITE" "$nm" "$sc" "$st" "$C_DIM" " ${IN_TYPE[i]}${IN_USB[i]:+ ${IN_USB[i]}}")
    fmt_dec t "${IN_V[i]}" 1000000 2; [[ -n "$t" ]] && I+=("$C_HI" "  $t V")
    fmt_dec t "${IN_I[i]}" 1000000 2; [[ -n "$t" ]] && I+=("$C_HI" "  $t A")
    [[ -n "${IN_W[i]}" && "${IN_W[i]}" != 0 ]] && { fmt_dec t "${IN_W[i]}" 1000000 2; I+=("$C_GREEN" "  $t W"); }
    fmt_dec t "${IN_LIM[i]}" 1000000 2; [[ -n "$t" ]] && I+=("$C_DIM" "  limit $t A")
    seq_put "$r" "$ix" "$iw" "${I[@]}"; r=$((r + 1))
  done
  local gh=$((y + h - 1 - r))
  if (( gh >= 2 )); then
    local mx=500 v
    for v in "${H_W[@]: -$((2 * iw))}"; do [[ "$v" =~ ^[0-9]+$ ]] && (( v * 115 / 100 > mx )) && mx=$((v * 115 / 100)); done
    graph "$r" "$ix" "$gh" "$iw" H_W 0 "$mx" power
    local lab="battery W 0-$(((mx + 50) / 100))"; put "$r" $((ix + iw - ${#lab})) ${#lab} "$C_DIM" "$lab"
  fi
}

panel_rails() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) extra="" t
  if (( ${#RAIL_N[@]} )); then
    fmt_dec t "$RAILS_TOT" 1000000 2; extra="total $t W"
    [[ -n "$EXT5V" ]] && { fmt_dec t "$EXT5V" 1000000 2; extra+=" $MID EXT5V $t V"; }
  fi
  box "$y" "$x" "$h" "$w" "${I_PCIE}PMIC RAILS / ELECTRICAL" "$extra" "$C_BLUE"
  local r=$((y + 1)) end=$((y + h - 1)) i mx=1 v a ww nm txt bw nb gi col s
  if (( ${#RAIL_N[@]} )); then
    for v in "${RAIL_W[@]}"; do (( v > mx )) && mx=$v; done
    for i in "${!RAIL_N[@]}"; do
      (( r >= end )) && break
      fmt_dec v "${RAIL_V[i]}" 1000000 3; fmt_dec a "${RAIL_A[i]}" 1000000 4; fmt_dec ww "${RAIL_W[i]}" 1000000 3
      padr nm "${RAIL_N[i]:0:11}" 11
      printf -v txt '%s %6s V %7s A %6s W ' "$nm" "$v" "$a" "$ww"
      put "$r" "$ix" "$iw" "$C_WHITE" "$txt"
      bw=$((iw - ${#txt}))
      if (( bw > 2 && RAIL_W[i] > 0 )); then
        nb=$((RAIL_W[i] * bw / mx)); (( nb < 1 )) && nb=1
        gi=$((RAIL_W[i] * 9 / mx)); gcol col cpu "$gi"
        printf -v s '%*s' "$nb" ''; (( ASCII )) && s=${s// /#} || s=${s// /▪}
        put "$r" $((ix + ${#txt})) "$bw" "$col" "$s"
      fi
      r=$((r + 1))
    done
  else
    put "$r" "$ix" "$iw" "$C_DIM" "vcgencmd pmic_read_adc not available (Pi 5 / CM5 firmware)"; r=$((r + 1))
  fi
  if [[ -n "$VOLTS" ]] && (( r < end )); then
    seq_put "$r" "$ix" "$iw" "$C_WHITE" "volts  " "$C_HI" "${VOLTS//=/ }"; r=$((r + 1))
  fi
  for i in "${!IIO_TYP[@]}"; do
    [[ "${IIO_TYP[i]}" == temp ]] && continue
    (( r >= end )) && break
    local u; case ${IIO_TYP[i]} in voltage) u=V ;; current) u=A ;; power) u=W ;; esac
    fmt_dec t "${IIO_VAL[i]}" 1000000000 3
    padr nm "${IIO_DEV[i]} ${IIO_LAB[i]}" 27
    seq_put "$r" "$ix" "$iw" "$C_DIM" "$nm" "$C_HI" "$t $u"; r=$((r + 1))
  done
  for i in "${!HO_LAB[@]}"; do
    (( r >= end )) && break
    padr nm "${HO_LAB[i]}" 27
    seq_put "$r" "$ix" "$iw" "$C_DIM" "$nm" "$C_HI" "${HO_TXT[i]}"; r=$((r + 1))
  done
  for i in "${!AL_LAB[@]}"; do
    (( r >= end )) && break
    padr nm "${AL_LAB[i]}" 27
    if [[ "${AL_ON[i]}" == 1 ]]; then seq_put "$r" "$ix" "$iw" "$C_DIM" "$nm" "$C_RED" "ALARM"
    else seq_put "$r" "$ix" "$iw" "$C_DIM" "$nm" "$C_GREEN" "ok"; fi
    r=$((r + 1))
  done
}

panel_sensors() {
  local y=$1 x=$2 h=$3 w=$4 ix=$(($2 + 2)) iw=$(($4 - 4)) n=${#AT_KEY[@]} rows=$(($3 - 2)) extra
  extra="$n sensors $MID min/max since start"; (( n > rows )) && extra+=" $MID +$((n - rows)) more"
  box "$y" "$x" "$h" "$w" "${I_TEMP}ALL SENSORS" "$extra" "$C_ORANGE"
  local i k nm tv tc mn mx spk
  for ((i = 0; i < n && i < rows; i++)); do
    k=${AT_KEY[i]}
    padr nm "${AT_LAB[i]:0:21}" 22
    fmt_m1 tv "${AT_VAL[i]}"; temp_col tc "${AT_VAL[i]}"
    fmt_m1 mn "${TS_MIN[$k]}"; fmt_m1 mx "${TS_MAX[$k]}"
    padl mn "$mn" 5; padl mx "$mx" 5
    spark_of spk "${TS_SPK[$k]}"
    seq_put $((y + 1 + i)) "$ix" "$iw" "$C_WHITE" "$nm" "$tc" "$tv °C" "$C_DIM" "  $mn-$mx" "$tc" "  $spk" "$C_DIM" "  ${AT_NOTE[i]}"
  done
}

# ───────────────────────────── principal ─────────────────────────────
cleanup() {
  trap - EXIT INT TERM
  local j; for j in $(jobs -p); do kill "$j" 2>/dev/null; done
  rm -rf "$TMPD"
  printf '%s' "${ESC}[?25h${ESC}[?1049l${RST}"
  stty sane 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'RESIZED=1' WINCH

MACH=$(uname -m 2>/dev/null); KREL=$(uname -r 2>/dev/null)
bg_loop smart smart_once "$SMART_INTERVAL" &
bg_loop aio aio_once "$AIOV2_INTERVAL" &
bg_loop vc vc_once 2 &
printf '%s' "${ESC}[?1049h${ESC}[?25l${ESC}[2J"
term_size

sample_all() {
  local now=${EPOCHSECONDS}
  sample_cpu; sample_mem; sample_temps; sample_cpu_misc; sample_battery; sample_fan "$now"; sample_screen
  (( now - LAST_SLOW >= 2 )) && { sample_slow; LAST_SLOW=$now; }
  read_bg; read_vc; read_ps; bat_detail; build_temps; session_add
  trend_update T_CPU_T T_CPU_V TREND "$CPU_T" "$now"
  if [[ -n "$RP1_T" ]]; then
    trend_update T_RP1_T T_RP1_V RP1_TREND "$RP1_T" "$now"
    RP1_SPARK+=("$RP1_T"); (( ${#RP1_SPARK[@]} > SPARK_LEN )) && RP1_SPARK=("${RP1_SPARK[@]:1}")
  fi
  hist_push H_CPU "$CPU_PCT"; hist_push H_TEMP "${CPU_T:-x}"; hist_push H_RP1 "${RP1_T:-x}"
  hist_push H_W "${BW_C#-}"; hist_push H_FAN "${FPCT//N\/A/x}"
  BLINK=$((BLINK + 1))
  log_row "$now"
}

_int=${INTERVAL%%[.,]*}; _frac=${INTERVAL#"$_int"}; _frac=${_frac#[.,]}000000
INTERVAL_US=$((10#${_int:-0} * 1000000 + 10#${_frac:0:6}))
(( INTERVAL_US < 200000 )) && INTERVAL_US=200000
redraw() { if (( PAGE == 2 )); then draw2; else draw; fi; }
sample_cpu
sleep 0.2
sample_all
next=${EPOCHREALTIME/[.,]/}
while :; do
  (( RESIZED )) && { term_size; RESIZED=0; }
  redraw
  next=$((next + INTERVAL_US))
  now_us=${EPOCHREALTIME/[.,]/}
  (( next < now_us )) && next=$((now_us + 200000))
  while :; do
    now_us=${EPOCHREALTIME/[.,]/}
    left=$((next - now_us)); (( left <= 0 )) && break
    printf -v tmo '%d.%06d' $((left / 1000000)) $((left % 1000000))
    if IFS= read -rsn1 -t "$tmo" key; then
      case "$key" in
        q|Q) exit 0 ;;
        p|P) [[ "$PELTIER_STATE" == ON ]] && PELTIER_STATE=OFF || PELTIER_STATE=ON; LAST_LOG_TS=0; log_row "$EPOCHSECONDS"; redraw ;;
        l|L) LOG_ENABLED=$((1 - LOG_ENABLED)); LAST_LOG_TS=0; redraw ;;
        $'\t') PAGE=$((3 - PAGE)); redraw ;;
        1|2) PAGE=$key; redraw ;;
        s|S) : > "$TMPD/kick.smart"; : > "$TMPD/kick.aio" ;;
      esac
    fi
    (( RESIZED )) && break
  done
  sample_all
done
