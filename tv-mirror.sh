
#!/data/data/com.termux/files/usr/bin/bash

# ==========================================================
# WS-TERMUX-LAB | TV MIRROR
# Termux + Termux:X11 + ADB + scrcpy 5.0.1
# ==========================================================

TV="192.168.18.50:5555"
DISPLAY_NUM=":1"

VIDEO_SIZE="1280"
VIDEO_BITRATE="4M"

erro() {
    echo
    echo "[ERRO] $1"
    echo
    read -r -p "Pressione ENTER para sair..."
    exit 1
}

pausa() {
    echo
    read -r -p "Pressione ENTER para continuar..."
}

clear

echo "=========================================="
echo "       WS-TERMUX-LAB | TV MIRROR"
echo "=========================================="

# 1 - Verificar ferramentas
echo
echo "[1/5] Verificando ferramentas..."

for cmd in adb scrcpy termux-x11; do
    command -v "$cmd" >/dev/null 2>&1 ||
        erro "Ferramenta não encontrada: $cmd"
done

echo "[OK] Ferramentas encontradas."

# 2 - Iniciar Termux:X11
echo
echo "[2/5] Iniciando Termux:X11..."

export DISPLAY="$DISPLAY_NUM"

termux-x11 "$DISPLAY_NUM" >/dev/null 2>&1 &
X11_PID=$!

sleep 3

echo "[OK] Inicialização solicitada."
echo "DISPLAY=$DISPLAY"
echo "PID=$X11_PID"

# 3 - Conectar ADB
echo
echo "[3/5] Conectando à TCL..."

adb start-server >/dev/null 2>&1 ||
    erro "Não foi possível iniciar o ADB."

adb connect "$TV"

sleep 2

STATUS=$(adb -s "$TV" get-state 2>/dev/null)

if [ "$STATUS" != "device" ]; then
    erro "TCL não conectada. Verifique o ADB."
fi

echo "[OK] TCL conectada: $TV"

# 4 - Detectar Android
echo
echo "[4/5] Identificando Android..."

ANDROID=$(adb -s "$TV" shell getprop ro.build.version.release | tr -d '\r')

MAJOR=$(echo "$ANDROID" | cut -d. -f1)

echo "Android detectado: $ANDROID"

if [[ ! "$MAJOR" =~ ^[0-9]+$ ]]; then
    erro "Não foi possível identificar a versão Android."
fi

if [ "$MAJOR" -ge 11 ]; then
    AUDIO_OPTION="--audio-source=output"
    echo "[OK] Captura de áudio habilitada."
else
    AUDIO_OPTION="--no-audio"
    echo "[AVISO] Android abaixo de 11: sem áudio."
fi

# 5 - Iniciar espelhamento
echo
echo "[5/5] Iniciando espelhamento..."
echo "=========================================="
echo "TV: $TV"
echo "Vídeo: ${VIDEO_SIZE}px"
echo "Bitrate: $VIDEO_BITRATE"
echo "Áudio: $AUDIO_OPTION"
echo "=========================================="
echo
echo "CTRL+C encerra somente o espelhamento."
echo

scrcpy \
    -s "$TV" \
    "$AUDIO_OPTION" \
    --max-size="$VIDEO_SIZE" \
    --video-bit-rate="$VIDEO_BITRATE" \
    --window-title="WS-TERMUX-LAB | TCL" \
    --stay-awake

RESULT=$?

echo
echo "=========================================="
echo "Espelhamento encerrado."
echo "Código de saída: $RESULT"
echo "=========================================="

pausa
