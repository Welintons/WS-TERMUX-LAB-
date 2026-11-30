
cat > "$HOME/WS-ICSEE-LAB.sh" <<'EOF'
#!/data/data/com.termux/files/usr/bin/bash

# ==========================================================
# WS-ICSEE-LAB | ONVIF + RTSP + NETWORK DIAGNOSTICS
# IP DINAMICO - SEM CAMERA FIXA
# ==========================================================

BASE="$HOME/WS-ICSEE-LAB"
REPORTS="$BASE/relatorios"

mkdir -p "$REPORTS"

REPORT="$REPORTS/relatorio_$(date +%Y%m%d_%H%M%S).txt"

CURRENT_IP=""
CURRENT_XADDR=""

declare -a CAM_IPS=()
declare -a CAM_XADDRS=()

PORTS="80,81,443,554,8000,8080,8081,8899,34567"

line() {
    echo "=================================================="
}

pause() {
    echo
    read -r -p "Pressione ENTER para continuar..."
}

header() {
    clear
    line
    echo "             WS-ICSEE-LAB"
    echo "       ONVIF / RTSP / NETWORK"
    line
    echo "IP selecionado: ${CURRENT_IP:-Nenhum}"
    echo
}

check_tools() {
    local missing=0

    for cmd in python nmap curl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "[FALTA] $cmd"
            missing=1
        fi
    done

    if [ "$missing" -eq 1 ]; then
        echo
        echo "Instale somente as ferramentas ausentes."
        return 1
    fi

    return 0
}

discover_onvif() {
    header
    echo "[*] Procurando dispositivos ONVIF..."
    echo "[*] Aguardando respostas por 5 segundos..."
    echo

    CAM_IPS=()
    CAM_XADDRS=()

    local tmp
    tmp=$(mktemp)

    python - <<'PY' > "$tmp"
import socket
import xml.etree.ElementTree as ET

msg = b'''<?xml version="1.0" encoding="UTF-8"?>
<e:Envelope
xmlns:e="http://www.w3.org/2003/05/soap-envelope"
xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing"
xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery"
xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
<e:Header>
<w:MessageID>uuid:ws-icsee-lab-discovery</w:MessageID>
<w:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To>
<w:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action>
</e:Header>
<e:Body>
<d:Probe>
<d:Types>dn:NetworkVideoTransmitter</d:Types>
</d:Probe>
</e:Body>
</e:Envelope>'''

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(1)

found = {}

try:
    sock.sendto(msg, ("239.255.255.250", 3702))

    import time
    end = time.time() + 5

    while time.time() < end:
        try:
            data, addr = sock.recvfrom(16384)
            root = ET.fromstring(data)

            xaddr = ""

            for element in root.iter():
                if element.tag.endswith("XAddrs") and element.text:
                    xaddr = element.text.strip().split()[0]
                    break

            if xaddr:
                found[addr[0]] = xaddr

        except socket.timeout:
            continue
        except Exception:
            continue

finally:
    sock.close()

for ip, xaddr in found.items():
    print(f"{ip}\t{xaddr}")
PY

    while IFS=$'\t' read -r ip xaddr; do
        [ -z "$ip" ] && continue
        CAM_IPS+=("$ip")
        CAM_XADDRS+=("$xaddr")
    done < "$tmp"

    rm -f "$tmp"

    if [ "${#CAM_IPS[@]}" -eq 0 ]; then
        echo "Nenhuma câmera respondeu à descoberta ONVIF."
        echo "Isso não prova que a câmera não tenha ONVIF."
    else
        echo "CÂMERAS ENCONTRADAS:"
        echo

        for i in "${!CAM_IPS[@]}"; do
            echo "[$((i+1))] ${CAM_IPS[$i]}"
            echo "    ${CAM_XADDRS[$i]}"
            echo
        done

        read -r -p "Selecione uma câmera: " choice

        if [[ "$choice" =~ ^[0-9]+$ ]] &&
           [ "$choice" -ge 1 ] &&
           [ "$choice" -le "${#CAM_IPS[@]}" ]; then

            local index=$((choice-1))

            CURRENT_IP="${CAM_IPS[$index]}"
            CURRENT_XADDR="${CAM_XADDRS[$index]}"

            echo
            echo "[OK] Câmera selecionada: $CURRENT_IP"
            echo "$CURRENT_IP | $CURRENT_XADDR" >> "$REPORT"
        else
            echo "Seleção inválida."
        fi
    fi

    pause
}

manual_ip() {
    header

    echo "Digite o IP da câmera."
    echo "Exemplo: 192.168.1.20"
    echo

    read -r -p "IP: " ip

    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        CURRENT_IP="$ip"
        CURRENT_XADDR=""

        echo "[OK] IP selecionado: $CURRENT_IP"
        echo "IP manual: $CURRENT_IP" >> "$REPORT"
    else
        echo "Endereço IPv4 inválido."
    fi

    pause
}

scan_ports() {
    header

    if [ -z "$CURRENT_IP" ]; then
        echo "Selecione uma câmera primeiro."
        pause
        return
    fi

    echo "[*] Varredura TCP em $CURRENT_IP"
    echo "[*] Sem identificação de versão para evitar esperas."
    echo

    nmap -sT -Pn -n --open -T3 \
        --max-retries 1 \
        --host-timeout 25s \
        -p "$PORTS" "$CURRENT_IP" 2>&1 | tee -a "$REPORT"

    pause
}

onvif_info() {
    header

    if [ -z "$CURRENT_XADDR" ]; then
        echo "Este IP não foi selecionado pela descoberta ONVIF."
        echo "Faça uma descoberta automática para obter o XAddr."
        pause
        return
    fi

    echo "[*] Consultando informações ONVIF..."
    echo "Destino: $CURRENT_XADDR"
    echo

    local soap
    soap='<?xml version="1.0" encoding="UTF-8"?>
<s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
<s:Body>
<tds:GetDeviceInformation xmlns:tds="http://www.onvif.org/ver10/device/wsdl"/>
</s:Body>
</s:Envelope>'

    curl -sS --connect-timeout 3 --max-time 8 \
        -H 'Content-Type: application/soap+xml; charset=utf-8' \
        --data-binary "$soap" \
        "$CURRENT_XADDR" 2>&1 | tee -a "$REPORT"

    echo
    pause
}

onvif_capabilities() {
    header

    if [ -z "$CURRENT_XADDR" ]; then
        echo "É necessário selecionar uma câmera descoberta por ONVIF."
        pause
        return
    fi

    echo "[*] Consultando capacidades ONVIF..."
    echo

    local soap
    soap='<?xml version="1.0" encoding="UTF-8"?>
<s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
<s:Body>
<tds:GetCapabilities xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
<tds:Category>All</tds:Category>
</tds:GetCapabilities>
</s:Body>
</s:Envelope>'

    curl -sS --connect-timeout 3 --max-time 8 \
        -H 'Content-Type: application/soap+xml; charset=utf-8' \
        --data-binary "$soap" \
        "$CURRENT_XADDR" 2>&1 | tee -a "$REPORT"

    echo
    pause
}

rtsp_test() {
    header

    if [ -z "$CURRENT_IP" ]; then
        echo "Selecione uma câmera primeiro."
        pause
        return
    fi

    echo "[*] Testando conexão RTSP..."
    echo "Destino: $CURRENT_IP:554"
    echo

    curl -i -sS --connect-timeout 3 --max-time 5 \
        -X OPTIONS "rtsp://$CURRENT_IP:554/" 2>&1 |
        tee -a "$REPORT"

    echo
    pause
}

show_report() {
    header

    echo "Relatório atual:"
    echo "$REPORT"
    echo

    if [ -f "$REPORT" ]; then
        cat "$REPORT"
    else
        echo "Nenhum registro ainda."
    fi

    pause
}

select_again() {
    CURRENT_IP=""
    CURRENT_XADDR=""
    discover_onvif
}

main_menu() {
    while true; do
        header

        echo "[1] Descobrir câmeras ONVIF"
        echo "[2] Informar IP manualmente"
        echo "[3] Varredura de portas TCP"
        echo "[4] Informações do dispositivo ONVIF"
        echo "[5] Capacidades ONVIF"
        echo "[6] Diagnóstico RTSP"
        echo "[7] Mostrar relatório"
        echo "[8] Selecionar outra câmera"
        echo "[0] Sair"

        echo
        read -r -p "Escolha: " op

        case "$op" in
            1) discover_onvif ;;
            2) manual_ip ;;
            3) scan_ports ;;
            4) onvif_info ;;
            5) onvif_capabilities ;;
            6) rtsp_test ;;
            7) show_report ;;
            8) select_again ;;
            0)
                echo "WS-ICSEE-LAB encerrado."
                exit 0
                ;;
            *)
                echo "Opção inválida."
                pause
                ;;
        esac
    done
}

check_tools || exit 1
main_menu
EOF

chmod +x "$HOME/WS-ICSEE-LAB.sh"
bash "$HOME/WS-ICSEE-LAB.sh"
