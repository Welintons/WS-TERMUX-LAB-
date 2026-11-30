#!/data/data/com.termux/files/usr/bin/bash
# ==========================================================
# WS-TERMUX-LAB v2 | MONITORAMENTO DE CÂMERAS + CONTROLE TCL
# ----------------------------------------------------------
# Instalar dependências:
#   pkg install dialog ffmpeg curl android-tools termux-api -y
#   termux-setup-storage
# Usar apenas em câmeras/TVs que você administra.
# ==========================================================

SELF=$(readlink -f "$0")
BASE="$HOME/.ws_monitor"
CAM_DB="$BASE/cameras.db"          # nome|ip|porta|url_rtsp
LOGDIR="$BASE/logs"
RUNDIR="$BASE/run"
CFG="$BASE/config"
LOGFILE="$LOGDIR/monitor.log"
TCL_CFG="$HOME/.tcl_ip"
TCL_STATE="$BASE/tcl_recording"

if [[ -d "$HOME/storage/shared" ]]; then
  OUT="$HOME/storage/shared/WS-Monitor"
else
  OUT="$HOME/WS-Monitor"
fi
CAMDIR="$OUT/cameras"
TCLDIR="$OUT/TCL"
REMOTE_DIR="/sdcard/Movies/WS-TCL"
PIDFILE="$REMOTE_DIR/record.pid"

mkdir -p "$BASE" "$LOGDIR" "$RUNDIR" "$CAMDIR" "$TCLDIR"
touch "$CAM_DB" "$LOGFILE"
chmod 700 "$BASE" 2>/dev/null
chmod 600 "$CAM_DB" 2>/dev/null

# ---------- Configuração (editável no menu) ----------
CHECK_INTERVAL=30      # segundos entre verificações
FAIL_LIMIT=2           # falhas seguidas para considerar OFFLINE
SEGMENT_SECONDS=300    # tamanho de cada arquivo de gravação
RETENTION_DAYS=3       # dias para manter gravações/fotos
MOTION_THRESHOLD=0.02  # sensibilidade (menor = mais sensível)
SCAN_PORTS="80 81 443 554 8000 8080 8554 8899 37777 34567"

load_cfg() { [[ -f "$CFG" ]] && source "$CFG"; }
save_cfg() {
  cat > "$CFG" <<EOF
CHECK_INTERVAL=$CHECK_INTERVAL
FAIL_LIMIT=$FAIL_LIMIT
SEGMENT_SECONDS=$SEGMENT_SECONDS
RETENTION_DAYS=$RETENTION_DAYS
MOTION_THRESHOLD=$MOTION_THRESHOLD
EOF
}
load_cfg

# ==========================================================
# UTILITÁRIOS
# ==========================================================

log() { echo "$(date '+%F %T') $*" >> "$LOGFILE"; }

notify() {
  command -v termux-notification >/dev/null 2>&1 &&
    termux-notification --id "$3" --title "$1" --content "$2" >/dev/null 2>&1
  return 0
}

nap() { sleep "$1" & wait $!; }

has_port() { [[ ",$1," == *",$2,"* ]]; }

# Teste TCP puro em bash (não depende de nmap)
tcp_check() {
  timeout "${3:-3}" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" \
    </dev/null >/dev/null 2>&1
}

valid_ip() {
  local part parts
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a parts <<< "$1"
  for part in "${parts[@]}"; do
    (( 10#$part <= 255 )) || return 1
  done
}

urlencode() {
  local LC_ALL=C s="$1" i c out=""
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      *) out+=$(printf '%%%02X' "'$c") ;;
    esac
  done
  printf '%s' "$out"
}

mask_url() { sed -E 's#(rtsp://[^:/@]+):[^@]*@#\1:****@#' <<< "$1"; }

local_ip() {
  local ipaddr
  ipaddr=$(ip -4 -o addr show 2>/dev/null |
    awk '$2!="lo"{split($4,a,"/"); if(a[1]!~/^169\.254/){print a[1]; exit}}')
  [[ -z "$ipaddr" ]] && ipaddr=$(ifconfig 2>/dev/null |
    awk '/inet /&&$2!~/^127\./{print $2; exit}')
  if [[ -z "$ipaddr" ]] && command -v termux-wifi-connectioninfo >/dev/null 2>&1; then
    ipaddr=$(termux-wifi-connectioninfo 2>/dev/null | awk -F'"' '/"ip"/{print $4}')
  fi
  echo "$ipaddr"
}

# ---------- Interface (dialog) ----------
msg()        { dialog --title "WS • MONITOR" --msgbox "$1" 0 0; }
show_file()  { dialog --title "$1" --textbox "$2" 0 0; }
get_input()  { dialog --title "WS • MONITOR" --inputbox "$1" 0 0 "$2" 2>&1 >/dev/tty; }
get_password() { dialog --title "AUTENTICAÇÃO" --insecure --passwordbox "$1" 0 0 2>&1 >/dev/tty; }
menu()       { local t="$1" x="$2"; shift 2; dialog --title "$t" --menu "$x" 0 0 0 "$@" 2>&1 >/dev/tty; }
need() {
  command -v "$1" >/dev/null 2>&1 && return 0
  msg "Falta o comando '$1'.\n\nInstale com:\npkg install ${2:-$1} -y"
  return 1
}

# ==========================================================
# CADASTRO DE CÂMERAS
# ==========================================================

cam_load() {
  local line
  line=$(awk -F'|' -v n="$1" '$1==n{print; exit}' "$CAM_DB")
  [[ -n "$line" ]] || return 1
  IFS='|' read -r CN CIP CPORT CURL <<< "$line"
}

cam_del() {
  local t; t=$(mktemp)
  awk -F'|' -v n="$1" '$1!=n' "$CAM_DB" > "$t"
  cat "$t" > "$CAM_DB"; rm -f "$t"
}

cam_add() { cam_del "$1"; echo "$1|$2|$3|$4" >> "$CAM_DB"; chmod 600 "$CAM_DB"; }

pick_camera() {
  local items=() n ip port url
  SEL=""
  while IFS='|' read -r n ip port url; do
    [[ -z "$n" ]] && continue
    items+=("$n" "$ip:$port")
  done < "$CAM_DB"
  if (( ${#items[@]} == 0 )); then
    msg "Nenhuma câmera cadastrada.\n\nUse 'Descobrir câmeras' ou 'Adicionar manualmente'."
    return 1
  fi
  SEL=$(menu "CÂMERAS" "Escolha a câmera:" "${items[@]}") || return 1
}

# ==========================================================
# PROCESSOS EM SEGUNDO PLANO
# ==========================================================

is_running() {
  [[ -f "$RUNDIR/$1.pid" ]] && kill -0 "$(<"$RUNDIR/$1.pid")" 2>/dev/null
}

start_worker() {  # id args...
  local id="$1"; shift
  is_running "$id" && return 0
  nohup bash "$SELF" "$@" >/dev/null 2>&1 &
  echo $! > "$RUNDIR/$id.pid"
  disown 2>/dev/null
  command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock
}

stop_worker() {
  local pf="$RUNDIR/$1.pid"
  [[ -f "$pf" ]] || return 0
  kill "$(<"$pf")" 2>/dev/null
  rm -f "$pf"
}

cleanup_old() {
  find "$CAMDIR" -type f \( -name '*.mkv' -o -name '*.jpg' \) \
    -mtime +"$RETENTION_DAYS" -delete 2>/dev/null
  log "Limpeza: arquivos com mais de $RETENTION_DAYS dias removidos"
}

worker_watchdog() {
  trap 'log "Vigilância encerrada"; exit 0' TERM INT
  declare -A STATE FAILS
  local n ip port url tick=0
  log "Vigilância iniciada (intervalo ${CHECK_INTERVAL}s)"
  while true; do
    load_cfg
    while IFS='|' read -r n ip port url; do
      [[ -z "$n" ]] && continue
      if tcp_check "$ip" "$port" 3; then
        FAILS[$n]=0
        if [[ "${STATE[$n]:-}" == "OFFLINE" ]]; then
          log "$n ($ip) voltou ONLINE"
          notify "Câmera online" "$n ($ip) voltou" "wd-$n"
        fi
        STATE[$n]=ONLINE
      else
        FAILS[$n]=$(( ${FAILS[$n]:-0} + 1 ))
        if (( FAILS[$n] >= FAIL_LIMIT )) && [[ "${STATE[$n]:-}" != "OFFLINE" ]]; then
          STATE[$n]=OFFLINE
          log "$n ($ip) OFFLINE"
          notify "Câmera OFFLINE" "$n ($ip) não responde" "wd-$n"
        fi
      fi
    done < "$CAM_DB"
    (( ++tick % 120 == 0 )) && cleanup_old
    nap "$CHECK_INTERVAL"
  done
}

worker_record() {
  local name="$1" fpid="" dir
  cam_load "$name" || exit 1
  dir="$CAMDIR/$name/gravacoes"; mkdir -p "$dir"
  trap 'kill $fpid 2>/dev/null; log "Gravação $name parada"; exit 0' TERM INT
  log "Gravação contínua iniciada: $name"
  while true; do
    load_cfg
    ffmpeg -nostdin -loglevel error -rtsp_transport tcp \
      -use_wallclock_as_timestamps 1 -i "$CURL" -c copy \
      -f segment -segment_time "$SEGMENT_SECONDS" -reset_timestamps 1 \
      -segment_format matroska -strftime 1 "$dir/%Y%m%d-%H%M%S.mkv" \
      >/dev/null 2>&1 &
    fpid=$!
    wait $fpid
    log "Gravação $name interrompida; reconectando em 10s"
    nap 10
  done
}

worker_motion() {
  local name="$1" fpid="" dir stamp cnt last=0 now
  cam_load "$name" || exit 1
  dir="$CAMDIR/$name/movimento"; mkdir -p "$dir"
  stamp="$RUNDIR/stamp.$name"; touch "$stamp"
  trap 'kill $fpid 2>/dev/null; log "Movimento $name parado"; exit 0' TERM INT
  log "Detecção de movimento iniciada: $name"
  while true; do
    load_cfg
    if [[ -z "$fpid" ]] || ! kill -0 "$fpid" 2>/dev/null; then
      ffmpeg -nostdin -loglevel error -rtsp_transport tcp -i "$CURL" -an \
        -vf "fps=2,scale=640:-1,select='gt(scene,$MOTION_THRESHOLD)'" \
        -fps_mode vfr -q:v 5 -strftime 1 "$dir/mov-%Y%m%d-%H%M%S.jpg" \
        >/dev/null 2>&1 &
      fpid=$!
    fi
    nap 10
    cnt=$(find "$dir" -name 'mov-*.jpg' -newer "$stamp" 2>/dev/null | wc -l)
    if (( cnt > 0 )); then
      touch "$stamp"
      now=$(date +%s)
      if (( now - last >= 30 )); then
        last=$now
        log "MOVIMENTO em $name ($cnt quadros)"
        notify "Movimento detectado" "Câmera $name" "mov-$name"
      fi
    fi
  done
}

# ==========================================================
# DESCOBERTA E CADASTRO
# ==========================================================

scan_host() {
  local ip="$1" p out=""
  for p in $SCAN_PORTS; do
    tcp_check "$ip" "$p" 1 && out+="${out:+,}$p"
  done
  [[ -n "$out" ]] && echo "$ip|$out"
}

get_vendor() {
  local ip="$1" ports="$2" url="" h
  if   has_port "$ports" 80;   then url="http://$ip/"
  elif has_port "$ports" 8080; then url="http://$ip:8080/"
  elif has_port "$ports" 443;  then url="https://$ip/"
  fi
  if [[ -z "$url" ]] || ! command -v curl >/dev/null 2>&1; then
    echo "Não identificado"; return
  fi
  h=$(curl -k -sS -m 3 -D - -o /dev/null "$url" 2>/dev/null | tr 'A-Z' 'a-z')
  case "$h" in
    *hikvision*|*dnvrs-webs*|*app-webs*) echo "Hikvision" ;;
    *dahua*|*dh-*)                       echo "Dahua" ;;
    *intelbras*)                         echo "Intelbras" ;;
    *reolink*)                           echo "Reolink" ;;
    *axis*)                              echo "Axis" ;;
    *foscam*)                            echo "Foscam" ;;
    *vivotek*)                           echo "Vivotek" ;;
    *uniview*)                           echo "Uniview" ;;
    *tp-link*|*tplink*)                  echo "TP-Link" ;;
    *yoosee*)                            echo "Yoosee" ;;
    *uc-httpd*)                          echo "Xiongmai/genérica" ;;
    *) echo "Não identificado" ;;
  esac
}

is_cam_ports() {
  local p
  for p in 554 8554 37777 34567 8899 8000; do has_port "$1" "$p" && return 0; done
  return 1
}

discover_cameras() {
  local lip prefix raw ip ports vendor i pids=() n=0
  lip=$(local_ip)
  prefix=""; [[ -n "$lip" ]] && prefix="${lip%.*}"
  prefix=$(get_input "Prefixo da rede /24 (ex: 192.168.1):" "$prefix") || return 1
  if ! [[ "$prefix" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){2}$ ]]; then
    msg "Prefixo inválido."; return 1
  fi

  dialog --title "WS • MONITOR" \
    --infobox "Varrendo $prefix.1 até $prefix.254\n\nIsso leva cerca de 1 minuto..." 7 50

  raw=$(mktemp)
  for i in $(seq 1 254); do
    scan_host "$prefix.$i" >> "$raw" &
    pids+=($!)
    (( i % 50 == 0 )) && { wait "${pids[@]}"; pids=(); }
  done
  (( ${#pids[@]} )) && wait "${pids[@]}"

  : > "$RUNDIR/discovered"
  while IFS='|' read -r ip ports; do
    [[ -z "$ip" ]] && continue
    vendor=$(get_vendor "$ip" "$ports")
    if is_cam_ports "$ports" || [[ "$vendor" != "Não identificado" ]]; then
      echo "$ip|$ports|$vendor" >> "$RUNDIR/discovered"
      n=$((n+1))
    fi
  done < <(sort -t. -k4 -n "$raw")
  rm -f "$raw"

  if (( n == 0 )); then
    msg "Nenhuma câmera provável encontrada em $prefix.0/24.\n\nCheque se o celular está no mesmo Wi-Fi da câmera ou use 'Adicionar manualmente'."
    return 1
  fi
  log "Descoberta: $n dispositivo(s) em $prefix.0/24"
  discovered_menu
}

discovered_menu() {
  local items=() ip ports vendor i=0 sel line
  [[ -s "$RUNDIR/discovered" ]] || { msg "Faça a descoberta primeiro."; return 1; }
  while IFS='|' read -r ip ports vendor; do
    i=$((i+1)); items+=("$i" "$ip • $vendor • $ports")
  done < "$RUNDIR/discovered"
  sel=$(menu "ENCONTRADOS" "Escolha para cadastrar:" "${items[@]}") || return 1
  line=$(sed -n "${sel}p" "$RUNDIR/discovered")
  IFS='|' read -r ip ports vendor <<< "$line"
  camera_onboard "$ip" "$ports" "$vendor"
}

rtsp_paths_for() {
  case "$1" in
    Hikvision) printf '%s\n' /Streaming/Channels/101 /Streaming/Channels/102 ;;
    Dahua|Intelbras) printf '%s\n' '/cam/realmonitor?channel=1&subtype=0' '/cam/realmonitor?channel=1&subtype=1' ;;
    Reolink) printf '%s\n' /h264Preview_01_main /h264Preview_01_sub ;;
    TP-Link) printf '%s\n' /stream1 /stream2 ;;
  esac
  printf '%s\n' / /live /live/ch00_0 /stream1 /stream2 \
    /Streaming/Channels/101 '/cam/realmonitor?channel=1&subtype=0' \
    /h264Preview_01_main /videoMain /media/video1 /profile1 /onvif1 /11 /1
}

# Faz um DESCRIBE RTSP em bash puro e devolve o código (200, 401, 404...)
rtsp_status() {
  timeout 5 bash -c '
    exec 3<>"/dev/tcp/$0/$1" || exit 1
    printf "DESCRIBE rtsp://%s:%s%s RTSP/1.0\r\nCSeq: 1\r\nAccept: application/sdp\r\n\r\n" "$0" "$1" "$2" >&3
    read -r -t 3 line <&3; echo "$line"
  ' "$1" "$2" "$3" 2>/dev/null </dev/null | tr -d '\r' | awk '{print $2}'
}

probe_with_auth() {  # ip porta usuario senha caminhos...
  local ip="$1" port="$2" user="$3" pass="$4" p url
  shift 4
  for p in "$@"; do
    url="rtsp://$(urlencode "$user"):$(urlencode "$pass")@$ip:$port$p"
    if timeout 12 ffprobe -v error -rtsp_transport tcp \
        -show_entries stream=codec_type -of csv=p=0 "$url" 2>/dev/null </dev/null |
        grep -q video; then
      echo "$url"; return 0
    fi
  done
  return 1
}

camera_onboard() {
  local ip="$1" ports="$2" vendor="$3"
  local port="" p code url="" auth=0 path user="" pass="" name paths=()

  for p in 554 8554 10554; do
    has_port "$ports" "$p" && { port="$p"; break; }
  done
  if [[ -z "$port" ]]; then
    port=$(get_input "Porta RTSP da câmera:" "554") || return 1
  fi

  dialog --title "WS • MONITOR" \
    --infobox "Testando caminhos RTSP em $ip:$port ..." 5 50
  mapfile -t paths < <(rtsp_paths_for "$vendor" | awk '!s[$0]++')

  for path in "${paths[@]}"; do
    code=$(rtsp_status "$ip" "$port" "$path")
    case "$code" in
      200) url="rtsp://$ip:$port$path"; break ;;
      401|403) auth=1 ;;
    esac
  done

  if [[ -z "$url" && $auth -eq 1 ]]; then
    msg "A câmera exige usuário e senha.\n\nInforme as credenciais da SUA câmera."
    user=$(get_input "Usuário:" "admin") || return 1
    pass=$(get_password "Senha:") || return 1
    if need ffprobe ffmpeg; then
      dialog --title "WS • MONITOR" --infobox "Validando credenciais..." 5 40
      url=$(probe_with_auth "$ip" "$port" "$user" "$pass" "${paths[@]}")
    fi
  fi

  if [[ -z "$url" ]]; then
    path=$(get_input "Não achei o caminho automaticamente.\nInforme o caminho RTSP (veja o manual da câmera):" "/") || return 1
    if dialog --yesno "A câmera usa usuário e senha?" 0 0; then
      user=$(get_input "Usuário:" "admin") || return 1
      pass=$(get_password "Senha:") || return 1
      url="rtsp://$(urlencode "$user"):$(urlencode "$pass")@$ip:$port$path"
    else
      url="rtsp://$ip:$port$path"
    fi
  fi

  name=$(get_input "Nome da câmera (letras, números, - e _):" "cam$(( $(wc -l < "$CAM_DB") + 1 ))") || return 1
  name="${name//[^A-Za-z0-9_-]/_}"
  [[ -z "$name" ]] && name="cam$RANDOM"

  cam_add "$name" "$ip" "$port" "$url"
  log "Câmera cadastrada: $name ($ip:$port)"
  msg "Câmera '$name' cadastrada!\n\n$(mask_url "$url")\n\nAs credenciais ficam salvas só neste aparelho (arquivo privado do Termux)."
}

camera_add_manual() {
  local ip
  ip=$(get_input "IP da câmera:" "") || return 1
  valid_ip "$ip" || { msg "IP inválido."; return 1; }
  camera_onboard "$ip" "" "Não identificado"
}

# ==========================================================
# OPERAÇÕES POR CÂMERA
# ==========================================================

cam_live() {
  if am start -a android.intent.action.VIEW -d "$CURL" -t "video/*" \
      -p org.videolan.vlc >/dev/null 2>&1; then
    msg "Enviado ao VLC."
  elif am start -a android.intent.action.VIEW -d "$CURL" -t "video/*" >/dev/null 2>&1; then
    msg "Enviado ao Android (instale o VLC para melhor resultado)."
  else
    msg "Não foi possível abrir o player."
  fi
}

cam_snapshot() {
  need ffmpeg || return
  local dir="$CAMDIR/$CN/fotos" f
  mkdir -p "$dir"
  f="$dir/foto-$(date +%Y%m%d-%H%M%S).jpg"
  dialog --title "WS • MONITOR" --infobox "Capturando..." 5 30
  if timeout 25 ffmpeg -nostdin -y -loglevel error -rtsp_transport tcp \
      -i "$CURL" -frames:v 1 -update 1 "$f" >/dev/null 2>&1; then
    msg "FOTO SALVA!\n\n$f"
  else
    rm -f "$f"; msg "Falha ao capturar. Teste a conexão."
  fi
}

cam_web() {
  local p
  for p in 80 8080 81 443 8443; do
    if tcp_check "$CIP" "$p" 2; then
      local u="http://$CIP:$p"; [[ $p == 443 || $p == 8443 ]] && u="https://$CIP:$p"
      if command -v termux-open-url >/dev/null 2>&1; then termux-open-url "$u"
      else am start -a android.intent.action.VIEW -d "$u" >/dev/null 2>&1; fi
      return
    fi
  done
  msg "Nenhuma porta web encontrada em $CIP."
}

cam_files() {
  local f; f=$(mktemp)
  { echo "ARQUIVOS DE $CN"; echo "Pasta: $CAMDIR/$CN"; echo
    find "$CAMDIR/$CN" -type f -printf '%TY-%Tm-%Td %TH:%TM  %k KB  %P\n' 2>/dev/null | sort -r | head -n 80
    echo; du -sh "$CAMDIR/$CN" 2>/dev/null
  } > "$f"
  show_file "ARQUIVOS" "$f"; rm -f "$f"
}

cam_test() {
  local r="FALHOU" code="-"
  tcp_check "$CIP" "$CPORT" 4 && r="OK"
  [[ "$r" == "OK" ]] && code=$(rtsp_status "$CIP" "$CPORT" "/")
  msg "Teste de $CN\n\nPorta $CIP:$CPORT: $r\nResposta RTSP: ${code:-sem resposta}\n\n(200 = livre, 401 = pede senha, 404 = caminho diferente)"
}

cam_menu() {
  local name="$1" op rec mov
  while true; do
    cam_load "$name" || return
    is_running "rec.$name" && rec="GRAVANDO" || rec="parada"
    is_running "mov.$name" && mov="ATIVA" || mov="desligada"
    op=$(menu "CÂMERA: $name" "$CIP:$CPORT\nGravação: $rec | Movimento: $mov" \
      1 "Ver ao vivo (VLC)" \
      2 "Tirar foto agora" \
      3 "Gravação contínua: liga/desliga" \
      4 "Detecção de movimento: liga/desliga" \
      5 "Abrir painel web" \
      6 "Ver arquivos salvos" \
      7 "Testar conexão" \
      8 "Remover câmera" \
      0 "Voltar") || break
    case "$op" in
      1) cam_live ;;
      2) cam_snapshot ;;
      3) if is_running "rec.$name"; then stop_worker "rec.$name"
         else need ffmpeg && start_worker "rec.$name" --record "$name"; fi ;;
      4) if is_running "mov.$name"; then stop_worker "mov.$name"
         else need ffmpeg && start_worker "mov.$name" --motion "$name"; fi ;;
      5) cam_web ;;
      6) cam_files ;;
      7) cam_test ;;
      8) if dialog --yesno "Remover '$name' do cadastro?" 0 0; then
           stop_worker "rec.$name"; stop_worker "mov.$name"
           cam_del "$name"; log "Câmera removida: $name"; break
         fi ;;
      0) break ;;
    esac
  done
}

# ==========================================================
# PAINEL / SERVIÇOS / LOGS / CONFIG
# ==========================================================

status_panel() {
  local f n ip port url st rec mov
  dialog --title "WS • MONITOR" --infobox "Verificando câmeras..." 5 35
  f=$(mktemp)
  {
    echo "PAINEL DE MONITORAMENTO"
    date
    echo
    echo "Vigilância (alertas): $(is_running watchdog && echo ATIVA || echo PARADA)"
    echo
    printf '%-10s %-15s %-8s %-5s %s\n' CÂMERA IP ESTADO REC MOV
    while IFS='|' read -r n ip port url; do
      [[ -z "$n" ]] && continue
      st=OFFLINE; tcp_check "$ip" "$port" 2 && st=ONLINE
      is_running "rec.$n" && rec=SIM || rec=não
      is_running "mov.$n" && mov=SIM || mov=não
      printf '%-10s %-15s %-8s %-5s %s\n' "$n" "$ip" "$st" "$rec" "$mov"
    done < "$CAM_DB"
    echo
    echo "Espaço livre: $(df -h "$OUT" 2>/dev/null | awk 'NR==2{print $4}')"
    echo "Uso das câmeras: $(du -sh "$CAMDIR" 2>/dev/null | cut -f1)"
    echo
    echo "ÚLTIMOS EVENTOS"
    tail -n 10 "$LOGFILE"
  } > "$f"
  show_file "PAINEL" "$f"; rm -f "$f"
}

service_menu() {
  local op n ip port url
  while true; do
    op=$(menu "SERVIÇO DE MONITORAMENTO" \
      "Vigilância: $(is_running watchdog && echo ATIVA || echo PARADA)" \
      1 "Ligar vigilância (alertas online/offline)" \
      2 "Desligar vigilância" \
      3 "Iniciar TUDO (vigilância + gravação + movimento)" \
      4 "Parar TUDO" \
      5 "Limpar arquivos antigos agora" \
      0 "Voltar") || break
    case "$op" in
      1) need ffmpeg || true; start_worker watchdog --watchdog; msg "Vigilância ligada.\n\nVocê receberá notificação se uma câmera cair (requer app Termux:API)." ;;
      2) stop_worker watchdog; msg "Vigilância desligada." ;;
      3) start_worker watchdog --watchdog
         if need ffmpeg; then
           while IFS='|' read -r n ip port url; do
             [[ -z "$n" ]] && continue
             start_worker "rec.$n" --record "$n"
             start_worker "mov.$n" --motion "$n"
           done < "$CAM_DB"
         fi
         msg "Tudo iniciado.\n\nDica: desative a otimização de bateria do Termux no Android para o serviço não ser encerrado." ;;
      4) for f in "$RUNDIR"/*.pid; do
           [[ -e "$f" ]] || continue
           stop_worker "$(basename "$f" .pid)"
         done
         command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock
         msg "Tudo parado." ;;
      5) cleanup_old; msg "Limpeza concluída." ;;
      0) break ;;
    esac
  done
}

set_cfg_value() {  # variável rótulo regex
  local cur="${!1}" v
  v=$(get_input "$2" "$cur") || return
  if [[ "$v" =~ $3 ]]; then
    printf -v "$1" '%s' "$v"; save_cfg
  else
    msg "Valor inválido."
  fi
}

settings_menu() {
  local op num='^[0-9]+$' dec='^(0?\.[0-9]+|[01])$'
  while true; do
    op=$(menu "CONFIGURAÇÕES" "Valores atuais entre parênteses" \
      1 "Intervalo de verificação em s ($CHECK_INTERVAL)" \
      2 "Falhas até alertar OFFLINE ($FAIL_LIMIT)" \
      3 "Duração de cada arquivo de gravação em s ($SEGMENT_SECONDS)" \
      4 "Dias para guardar arquivos ($RETENTION_DAYS)" \
      5 "Sensibilidade de movimento 0.01-0.2 ($MOTION_THRESHOLD)" \
      0 "Voltar") || break
    case "$op" in
      1) set_cfg_value CHECK_INTERVAL "Intervalo (segundos, ex: 30):" "$num" ;;
      2) set_cfg_value FAIL_LIMIT "Falhas seguidas (ex: 2):" "$num" ;;
      3) set_cfg_value SEGMENT_SECONDS "Segundos por arquivo (ex: 300):" "$num" ;;
      4) set_cfg_value RETENTION_DAYS "Dias (ex: 3):" "$num" ;;
      5) set_cfg_value MOTION_THRESHOLD "Menor = mais sensível (ex: 0.02):" "$dec" ;;
      0) break ;;
    esac
  done
}

view_log() {
  local f; f=$(mktemp)
  tail -n 200 "$LOGFILE" > "$f"
  show_file "LOG DE EVENTOS" "$f"; rm -f "$f"
}

camera_center() {
  local op
  while true; do
    op=$(menu "WS • CENTRAL DE CÂMERAS" "Monitoramento de câmeras IP" \
      1 "Painel de status" \
      2 "Gerenciar uma câmera" \
      3 "Descobrir câmeras na rede" \
      4 "Cadastrar de uma busca anterior" \
      5 "Adicionar manualmente (IP)" \
      6 "Serviço: vigilância / gravação / movimento" \
      7 "Ver log de eventos" \
      8 "Configurações" \
      0 "Voltar") || break
    case "$op" in
      1) status_panel ;;
      2) pick_camera && cam_menu "$SEL" ;;
      3) discover_cameras ;;
      4) discovered_menu ;;
      5) camera_add_manual ;;
      6) service_menu ;;
      7) view_log ;;
      8) settings_menu ;;
      0) break ;;
    esac
  done
}

# ==========================================================
# TCL / ADB
# ==========================================================

IP=""; TV=""

adb_tv() { adb -s "$TV" "$@"; }

check_connection() {
  [[ -n "$TV" ]] && command -v adb >/dev/null 2>&1 &&
    timeout 4 adb -s "$TV" get-state 2>/dev/null | grep -q device
}

connect_tv() {
  need adb android-tools || return 1
  local OLD="$IP" new
  new=$(get_input "IP da TCL (ex: 192.168.18.50):" "$OLD") || return 1
  if ! valid_ip "$new"; then msg "IP inválido."; return 1; fi
  IP="$new"; echo "$IP" > "$TCL_CFG"; TV="$IP:5555"
  dialog --title "WS • MONITOR" --infobox "Conectando em $TV ..." 5 40
  adb start-server >/dev/null 2>&1
  timeout 10 adb connect "$TV" >/dev/null 2>&1
  if check_connection; then msg "TCL conectada!"; return 0; fi
  msg "Não conectou.\n\nNa TV: ative Depuração USB/Wi-Fi e aceite a autorização ADB."
  return 1
}

capture_screen() {
  local f r="$REMOTE_DIR/tela.png"
  f="$TCLDIR/tela-$(date +%Y%m%d-%H%M%S).png"
  adb_tv shell mkdir -p "$REMOTE_DIR" >/dev/null 2>&1
  if adb_tv shell screencap -p "$r" >/dev/null 2>&1 &&
     adb_tv pull "$r" "$f" >/dev/null 2>&1; then
    adb_tv shell rm -f "$r" >/dev/null 2>&1
    msg "CAPTURA SALVA!\n\n$f"
  else
    msg "Falha na captura."
  fi
}

tcl_start_rec() {
  [[ -f "$TCL_STATE" ]] && { msg "Já existe uma gravação registrada."; return; }
  local name remote
  name="gravacao-$(date +%Y%m%d-%H%M%S).mp4"; remote="$REMOTE_DIR/$name"
  adb_tv shell mkdir -p "$REMOTE_DIR" >/dev/null 2>&1
  adb_tv shell "(screenrecord --time-limit 180 '$remote' >/dev/null 2>&1 & echo \$! > '$PIDFILE')" >/dev/null 2>&1
  sleep 2
  if adb_tv shell "test -f '$PIDFILE'" >/dev/null 2>&1; then
    echo "$remote" > "$TCL_STATE"; msg "GRAVANDO!\n\nLimite: 180 s."
  else
    msg "Não foi possível iniciar."
  fi
}

tcl_stop_rec() {
  [[ -f "$TCL_STATE" ]] || { msg "Nenhuma gravação registrada."; return; }
  local remote f
  remote=$(<"$TCL_STATE"); f="$TCLDIR/$(basename "$remote")"
  adb_tv shell "[ -f '$PIDFILE' ] && kill -INT \$(cat '$PIDFILE')" >/dev/null 2>&1
  sleep 3
  if adb_tv pull "$remote" "$f" >/dev/null 2>&1; then
    adb_tv shell rm -f "$remote" "$PIDFILE" >/dev/null 2>&1
    rm -f "$TCL_STATE"; msg "GRAVAÇÃO SALVA!\n\n$f"
  else
    msg "Falha ao transferir o vídeo."
  fi
}

send_key() { adb_tv shell input keyevent "$1" >/dev/null 2>&1; }

tcl_files() {
  local f; f=$(mktemp)
  { echo "Pasta: $TCLDIR"; echo
    find "$TCLDIR" -maxdepth 1 -type f -printf '%TY-%Tm-%Td %TH:%TM  %k KB  %f\n' 2>/dev/null | sort -r
  } > "$f"
  show_file "ARQUIVOS TCL" "$f"; rm -f "$f"
}

screen_menu() {
  local op
  while true; do
    op=$(menu "TELA TCL" "Captura e gravação" \
      1 "Capturar imagem PNG" 2 "Iniciar gravação MP4" \
      3 "Parar e salvar gravação" 4 "Ver arquivos" 0 "Voltar") || break
    case "$op" in
      1) capture_screen ;; 2) tcl_start_rec ;; 3) tcl_stop_rec ;; 4) tcl_files ;; 0) break ;;
    esac
  done
}

control_menu() {
  local op
  while true; do
    op=$(menu "CONTROLE REMOTO" "Comandar a TCL" \
      1 Cima 2 Baixo 3 Esquerda 4 Direita 5 "OK" 6 Voltar 7 Home 8 Menu \
      9 "Volume +" 10 "Volume -" 11 Mudo 12 "Play/Pause" 0 Sair) || break
    case "$op" in
      1) send_key 19 ;; 2) send_key 20 ;; 3) send_key 21 ;; 4) send_key 22 ;;
      5) send_key 23 ;; 6) send_key 4 ;; 7) send_key 3 ;; 8) send_key 82 ;;
      9) send_key 24 ;; 10) send_key 25 ;; 11) send_key 164 ;; 12) send_key 85 ;;
      0) break ;;
    esac
  done
}

apps_menu() {
  local op f
  while true; do
    op=$(menu "APLICATIVOS" "Escolha" \
      1 "Abrir YouTube" 2 "Abrir Play Store" 3 "Abrir configurações" \
      4 "Listar todos os apps" 5 "Listar apps de terceiros" 0 "Voltar") || break
    case "$op" in
      1) adb_tv shell monkey -p com.google.android.youtube.tv -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 ;;
      2) adb_tv shell monkey -p com.android.vending -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 ;;
      3) adb_tv shell monkey -p com.android.tv.settings -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 ;;
      4) f=$(mktemp); adb_tv shell pm list packages | tr -d '\r' > "$f"; show_file "APPS" "$f"; rm -f "$f" ;;
      5) f=$(mktemp); adb_tv shell pm list packages -3 | tr -d '\r' > "$f"; show_file "APPS 3º" "$f"; rm -f "$f" ;;
      0) break ;;
    esac
  done
}

tcl_diag() {
  local f; f=$(mktemp)
  {
    echo "DIAGNÓSTICO TCL ($IP)"; echo
    echo "Modelo:  $(adb_tv shell getprop ro.product.model | tr -d '\r')"
    echo "Android: $(adb_tv shell getprop ro.build.version.release | tr -d '\r')"
    echo "Build:   $(adb_tv shell getprop ro.build.display.id | tr -d '\r')"
    echo; adb_tv shell wm size; adb_tv shell wm density
    echo; echo "MEMÓRIA"; adb_tv shell cat /proc/meminfo | head -n 6
    echo; echo "ARMAZENAMENTO"; adb_tv shell df -h /data
  } > "$f" 2>&1
  show_file "DIAGNÓSTICO" "$f"; rm -f "$f"
}

tcl_net() {
  local f; f=$(mktemp)
  {
    echo "REDE TCL ($IP)"; echo
    echo "Estado ADB: $(adb_tv get-state)"; echo
    adb_tv shell ip addr show 2>/dev/null | grep -E 'inet |^[0-9]+:'
    echo; echo "CONEXÕES"; adb_tv shell ss -tun 2>/dev/null | head -n 40
  } > "$f" 2>&1
  show_file "REDE" "$f"; rm -f "$f"
}

# ==========================================================
# DISPATCH DOS PROCESSOS EM SEGUNDO PLANO
# ==========================================================

case "${1:-}" in
  --watchdog) worker_watchdog; exit 0 ;;
  --record)   worker_record "$2"; exit 0 ;;
  --motion)   worker_motion "$2"; exit 0 ;;
esac

# ==========================================================
# MENU PRINCIPAL
# ==========================================================

if ! command -v dialog >/dev/null 2>&1; then
  echo "Instalando dialog..."
  pkg install -y dialog || { echo "Falha. Rode: pkg install dialog -y"; exit 1; }
fi

trap 'clear' EXIT

[[ -f "$TCL_CFG" ]] && IP=$(<"$TCL_CFG")
if [[ -n "$IP" ]] && valid_ip "$IP" && command -v adb >/dev/null 2>&1; then
  TV="$IP:5555"
  adb start-server >/dev/null 2>&1
  timeout 8 adb connect "$TV" >/dev/null 2>&1
fi

tcl_guard() { check_connection && "$@" || { check_connection || msg "Conecte a TCL primeiro (opção 8)."; }; }

main_menu() {
  local st op cams
  while true; do
    check_connection && st="ADB CONECTADO" || st="ADB DESCONECTADO"
    cams=$(grep -c . "$CAM_DB")
    op=$(dialog --clear --backtitle "WS • FERRAMENTAS TERMUX" \
      --title "WS • TERMUX LAB" \
      --menu "Câmeras: $cams | Vigilância: $(is_running watchdog && echo ATIVA || echo parada)\nTV: ${IP:-não configurada} ($st)" 0 0 0 \
      1 "Central de câmeras / monitoramento" \
      2 "Captura e gravação de tela TCL" \
      3 "Controle remoto TCL" \
      4 "Aplicativos da TCL" \
      5 "Diagnóstico da TCL" \
      6 "Rede e conexões da TCL" \
      7 "Arquivos da TCL" \
      8 "Conectar / trocar IP da TCL" \
      0 "Sair" 2>&1 >/dev/tty) || break
    case "$op" in
      1) camera_center ;;
      2) tcl_guard screen_menu ;;
      3) tcl_guard control_menu ;;
      4) tcl_guard apps_menu ;;
      5) tcl_guard tcl_diag ;;
      6) tcl_guard tcl_net ;;
      7) tcl_files ;;
      8) connect_tv ;;
      0) break ;;
    esac
  done
}

main_menu
