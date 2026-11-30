
#!/data/data/com.termux/files/usr/bin/bash

# ==========================================================
# WS-TERMUX-LAB | TV MIRROR
# Termux + Termux:X11 + ADB + scrcpy
# ==========================================================

TV_IP="192.168.18.50"
TV_PORT="5555"
TV="$TV_IP:$TV_PORT"

DISPLAY_NUM=":1"
VIDEO_SIZE="1280"
VIDEO_BITRATE="4M"

# Cores
VERDE='\033[0;32m'
VERMELHO='\033[0;31m'
AMARELO='\033[1;33m'
AZUL='\033[0;34m'
RESET='\033[0m'

linha() {
    echo "=================================================="
}

ok() {
    echo -e "${VERDE}[OK]${RESET} $1"
}

erro() {
    echo -e "${VERMELHO}[ERRO]${RESET} $1"
}

aviso() {
    echo -e "${AMARELO}[AVISO]${RESET} $1"
}

# ==========================================================
# INÍCIO
# ==========================================================

clear
linha
echo -e "${AZUL}       WS-TERMUX-LAB | TV MIRROR${RESET}"
linha

# ==========================================================
# 1. VERIFICAR DEPENDÊNCIAS
# ==========================================================

echo
echo "[1/5] Verificando ferramentas..."

for ferramenta in adb scrcpy termux-x11; do
    if ! command -v "$ferramenta" >/dev/null 2>&1; then
        erro "$ferramenta não encontrado."
        exit 1
    fi
done

ok "ADB, scrcpy e Termux:X11 encontrados."

# ==========================================================
# 2. INICIAR TERMUX:X11
# ==========================================================

echo
echo "[2/5] Iniciando interface gráfica..."

export DISPLAY="$DISPLAY_NUM"

if ! pgrep -f 'termux-x11.*:1' >/dev/null 2>&1; then
    termux-x11 "$DISPLAY_NUM" >/dev/null 2>&1 &
    sleep 3
fi

if ! pgrep -f 'termux-x11.*:1' >/dev/null 2>&1; then
    aviso "Não consegui confirmar o servidor X11."
    aviso "Verifique se o aplicativo Termux:X11 está instalado e aberto."
else
    ok "Servidor Termux:X11 iniciado."
fi

echo "DISPLAY=$DISPLAY"

# ==========================================================
# 3. CONECTAR À TCL
# ==========================================================

echo
echo "[3/5] Conectando à televisão..."

adb start-server >/dev/null 2>&1
adb connect "$TV" >/dev/null 2>&1

sleep 2

STATUS=$(adb -s "$TV" get-state 2>/dev/null)

if [ "$STATUS" != "device" ]; then
    erro "TV não conectada."
    echo "IP: $TV"
    echo "Confira a depuração ADB na televisão."
    exit 1
fi

ok "TCL conectada: $TV"

# ==========================================================
# 4. IDENTIFICAR ANDROID E ÁUDIO
# ==========================================================

echo
echo "[4/5] Identificando sistema da TV..."

ANDROID=$(adb -s "$TV" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')
ANDROID_MAJOR=$(echo "$ANDROID" | cut -d. -f1)

echo "Versão Android: $ANDROID"

AUDIO_MODE="--no-audio"

if [[ "$ANDROID_MAJOR" =~ ^[0-9]+$ ]] && [ "$ANDROID_MAJOR" -ge 11 ]; then
    AUDIO_MODE="--audio"
    ok "Áudio habilitado."
else
    aviso "Android abaixo da versão 11."
    aviso "Espelhamento será iniciado sem áudio."
fi

# ==========================================================
# 5. INICIAR SCRCPY
# ==========================================================

echo
echo "[5/5] Iniciando espelhamento..."
linha

echo "Televisão: $TV"
echo "Interface: Termux:X11"
echo "Display: $DISPLAY"
echo "Resolução: $VIDEO_SIZE"
echo "Bitrate: $VIDEO_BITRATE"
echo "Áudio: $AUDIO_MODE"

linha
echo "Pressione CTRL+C para encerrar o espelhamento."
echo

scrcpy \
    -s "$TV" \
    "$AUDIO_MODE" \
    --max-size="$VIDEO_SIZE" \
    --video-bit-rate="$VIDEO_BITRATE" \
    --window-title="WS-TERMUX-LAB | TCL" \
    --stay-awake

# ==========================================================
# FINALIZAÇÃO
# ==========================================================

echo
ok "Sessão scrcpy encerrada."
echo "O ADB continua disponível."
