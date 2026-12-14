#!/usr/bin/env bash
set -Eeuo pipefail

REPO="esrrhs/pingtunnel"
INSTALL_DIR="/opt/pingtunnel"
BIN_PATH="${INSTALL_DIR}/pingtunnel"
SERVICE_FILE="/etc/systemd/system/pingtunnel.service"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

[[ "${EUID}" -eq 0 ]] || fail "Run this installer as root."
command -v systemctl >/dev/null 2>&1 || fail "systemd is required."
command -v curl >/dev/null 2>&1 || fail "curl is required."
command -v unzip >/dev/null 2>&1 || fail "unzip is required."
command -v jq >/dev/null 2>&1 || fail "jq is required. Install it with: apt-get install -y jq"

get_os() {
    case "$(uname -s | tr '[:upper:]' '[:lower:]')" in
        linux) echo "linux" ;;
        *) fail "This installer currently supports Linux servers only." ;;
    esac
}

get_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        i386|i686) echo "386" ;;
        armv7l|armv6l) echo "arm" ;;
        aarch64|arm64) echo "arm64" ;;
        *) fail "Unsupported architecture: $(uname -m)" ;;
    esac
}

install_dependencies() {
    if ! command -v jq >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates unzip jq
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y curl ca-certificates unzip jq
        elif command -v yum >/dev/null 2>&1; then
            yum install -y curl ca-certificates unzip jq
        else
            fail "Install curl, ca-certificates, unzip and jq, then rerun."
        fi
    fi
}

get_latest_compatible_release() {
    local releases_json="$1"
    jq -er '
        [
            .[]
            | select(.draft == false and .prerelease == false)
            | select((.tag_name | ltrimstr("v")) | test("^2\\.[0-9]+(\\.[0-9]+)?$"))
        ]
        | sort_by(
            (.tag_name | ltrimstr("v") | split(".") | map(tonumber))
        )
        | last
    ' "$releases_json"
}

main() {
    install_dependencies

    local os arch asset_name releases_file release_json version download_url
    os="$(get_os)"
    arch="$(get_arch)"
    asset_name="pingtunnel_${os}_${arch}.zip"
    releases_file="$(mktemp)"
    trap 'rm -f "$releases_file"' EXIT

    echo "Fetching latest compatible PingTunnel 2.x release..."
    curl -fsSL --retry 3 "https://api.github.com/repos/${REPO}/releases?per_page=100" -o "$releases_file" || fail "Could not retrieve release information from GitHub."

    release_json="$(get_latest_compatible_release "$releases_file")" || fail "No stable 2.x release was found."
    version="$(jq -r '.tag_name' <<< "$release_json")"
    download_url="$(jq -er --arg name "$asset_name" '.assets[] | select(.name == $name) | .browser_download_url' <<< "$release_json" | head -n 1)" || fail "Release ${version} does not contain ${asset_name}."

    echo "----------------------------------------"
    echo "PingTunnel Server Installer"
    echo "Selected version: ${version} (latest compatible 2.x)"
    echo "Operating system: ${os}"
    echo "Architecture: ${arch}"
    echo "Asset: ${asset_name}"
    echo "----------------------------------------"

    local ping_key
    while true; do
        read -r -s -p "Enter PingTunnel key (numbers only): " ping_key
        echo
        if [[ "$ping_key" =~ ^[0-9]+$ ]] && (( ${#ping_key} <= 10 )); then
            break
        fi
        echo "Enter a numeric key (up to 10 digits)."
    done

    local temp_dir
    temp_dir="$(mktemp -d)"
    trap 'rm -rf "$temp_dir"' EXIT

    echo "Downloading ${asset_name}..."
    curl -fL --retry 3 --retry-delay 2 "$download_url" -o "${temp_dir}/${asset_name}" || fail "Download failed."
    unzip -tq "${temp_dir}/${asset_name}" >/dev/null || fail "Downloaded archive is invalid."
    unzip -oq "${temp_dir}/${asset_name}" -d "$temp_dir" || fail "Could not extract archive."

    [[ -f "${temp_dir}/pingtunnel" ]] || fail "The archive does not contain the pingtunnel binary."
    chmod 755 "${temp_dir}/pingtunnel"

    install -d -m 755 "$INSTALL_DIR"
    install -m 755 "${temp_dir}/pingtunnel" "${BIN_PATH}"

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=PingTunnel Server ${version}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_PATH} -type server -key ${ping_key}
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

    chmod 600 "$SERVICE_FILE"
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
    echo "Key: ${ping_key}"
    echo "Service status: active"
    echo "========================================"
    echo "Commands:"
    echo "  systemctl status pingtunnel"
    echo "  systemctl restart pingtunnel"
    echo "  journalctl -u pingtunnel -f"
}

main "$@"
