#!/usr/bin/env bash
set -Eeuo pipefail

REPO="esrrhs/pingtunnel"
INSTALL_DIR="/opt/pingtunnel"
CONFIG_DIR="/etc/pingtunnel"
BIN_PATH="${INSTALL_DIR}/pingtunnel"
CONFIG_FILE="${CONFIG_DIR}/server.json"
SERVICE_FILE="/etc/systemd/system/pingtunnel.service"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

[[ "${EUID}" -eq 0 ]] || fail "Run this installer as root."
command -v systemctl >/dev/null 2>&1 || fail "systemd is required."
command -v curl >/dev/null 2>&1 || fail "curl is required."

get_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        i386|i686) echo "386" ;;
        armv7l|armv6l) echo "arm" ;;
        aarch64|arm64) echo "arm64" ;;
        riscv64) echo "riscv64" ;;
        ppc64) echo "ppc64" ;;
        ppc64le) echo "ppc64le" ;;
        s390x) echo "s390x" ;;
        loongarch64|loong64) echo "loong64" ;;
        mips) echo "mips" ;;
        mipsle) echo "mipsle" ;;
        mips64) echo "mips64" ;;
        mips64le) echo "mips64le" ;;
        *) fail "Unsupported architecture: $(uname -m)" ;;
    esac
}

install_dependencies() {
    local missing=()
    command -v unzip >/dev/null 2>&1 || missing+=(unzip)
    command -v jq >/dev/null 2>&1 || missing+=(jq)
    if (("${#missing[@]}" == 0)); then
        return
    fi
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates unzip jq
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y curl ca-certificates unzip jq
    elif command -v yum >/dev/null 2>&1; then
        yum install -y curl ca-certificates unzip jq
    else
        fail "Install unzip and jq using your package manager, then rerun."
    fi
}

get_latest_release() {
    local releases_file="$1"
    jq -er '
        [
            .[]
            | select(.draft == false and .prerelease == false)
            | select(.tag_name | test("^v?[0-9]+\\.[0-9]+(\\.[0-9]+)?$"))
        ]
        | sort_by(
            (.tag_name | sub("^v"; "") | split(".") | map(tonumber))
        )
        | last
    ' "$releases_file"
}

main() {
    install_dependencies

    local os arch asset_name releases_file release_json version download_url
    os="$(uname -s | tr '[:upper:]' '[:lower:]')"
    [[ "$os" == "linux" ]] || fail "This installer supports Linux servers only."
    arch="$(get_arch)"
    asset_name="pingtunnel_${os}_${arch}.zip"

    local temp_dir
    temp_dir="$(mktemp -d)"
    trap "rm -rf '${temp_dir}'" EXIT
    releases_file="${temp_dir}/releases.json"

    echo "Checking the latest stable PingTunnel release..."
    curl -fsSL --retry 3 "https://api.github.com/repos/${REPO}/releases?per_page=100" -o "$releases_file" || fail "Could not retrieve release information from GitHub."

    release_json="$(get_latest_release "$releases_file")" || fail "No stable PingTunnel release was found."
    version="$(jq -r '.tag_name' <<< "$release_json")"
    download_url="$(jq -er --arg name "$asset_name" '.assets[] | select(.name == $name) | .browser_download_url' <<< "$release_json" | head -n 1)" || fail "Release ${version} does not contain ${asset_name}."

    echo "----------------------------------------"
    echo "PingTunnel Server Installer"
    echo "Latest version: ${version}"
    echo "Operating system: ${os}"
    echo "Architecture: ${arch}"
    echo "Asset: ${asset_name}"
    echo "----------------------------------------"

    local ping_password
    while true; do
        [[ -r /dev/tty ]] || fail "An interactive terminal is required to enter the password."
        read -r -s -p "Enter PingTunnel password (minimum 8 characters): " ping_password </dev/tty
        echo
        if (( ${#ping_password} >= 8 )); then
            break
        fi
        echo "Password must contain at least 8 characters."
    done

    echo "Downloading ${asset_name}..."
    curl -fL --retry 3 --retry-delay 2 "$download_url" -o "${temp_dir}/${asset_name}" || fail "Download failed."
    unzip -tq "${temp_dir}/${asset_name}" >/dev/null || fail "Downloaded archive is invalid."
    unzip -oq "${temp_dir}/${asset_name}" -d "$temp_dir" || fail "Could not extract archive."

    [[ -f "${temp_dir}/pingtunnel" ]] || fail "The archive does not contain the pingtunnel binary."
    chmod 755 "${temp_dir}/pingtunnel"

    install -d -m 755 "$INSTALL_DIR"
    install -d -m 700 "$CONFIG_DIR"
    install -m 755 "${temp_dir}/pingtunnel" "$BIN_PATH"

    jq -n --arg password "$ping_password" '{
        type: "server",
        password: $password,
        encrypt: "chacha20",
        icmp_listen: "0.0.0.0",
        loglevel: "info",
        nolog: false
    }' > "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=PingTunnel Server ${version}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_PATH} ${CONFIG_FILE}
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$SERVICE_FILE"
    systemctl daemon-reload
    systemctl enable pingtunnel >/dev/null
    systemctl restart pingtunnel

    if ! systemctl is-active --quiet pingtunnel; then
        systemctl --no-pager --full status pingtunnel || true
        fail "PingTunnel service did not start. Check: journalctl -u pingtunnel -n 100"
    fi

    local server_ip
    server_ip="$(curl -fsS --max-time 10 https://api.ipify.org || echo "Unknown")"

    echo
    echo "========================================"
    echo "PingTunnel installation completed"
    echo "Version: ${version}"
    echo "Server IP: ${server_ip}"
    echo "Authentication: password-based (v3+)"
    echo "Config: ${CONFIG_FILE}"
    echo "Service status: active"
    echo "========================================"
    echo "Client connection uses the same password."
    echo "Commands:"
    echo "  systemctl status pingtunnel"
    echo "  systemctl restart pingtunnel"
    echo "  journalctl -u pingtunnel -f"
}

main "$@"
