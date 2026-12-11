#!/usr/bin/env sh
# ==============================================================================
# Duck-Manager 一鍵安裝腳本
# Repository: https://github.com/YuanquYuefu/Duck-Manager
# Usage:
#   wget -qO- https://raw.githubusercontent.com/YuanquYuefu/Duck-Manager/main/install.sh | sudo bash
# ==============================================================================

set -eu

REPO_URL="https://github.com/YuanquYuefu/Duck-Manager"
RAW_MAIN="https://raw.githubusercontent.com/YuanquYuefu/Duck-Manager/main/duck-manager.sh"
RAW_MASTER="https://raw.githubusercontent.com/YuanquYuefu/Duck-Manager/master/duck-manager.sh"

NO_LAUNCH=0
for arg in "$@"; do
    case "$arg" in
        --no-launch) NO_LAUNCH=1 ;;
    esac
done

info() { printf '[信息] %s\n' "$*"; }
ok()   { printf '[成功] %s\n' "$*"; }
warn() { printf '[提示] %s\n' "$*"; }
err()  { printf '[錯誤] %s\n' "$*" >&2; }

# 檢查 bash 版本 (需要 4.0+)
if ! command -v bash >/dev/null 2>&1; then
    err "系統未安裝 bash，請先安裝 bash 後重試"
    exit 1
fi

BASH_MAJOR="$(bash -c 'echo "${BASH_VERSINFO[0]:-0}"' 2>/dev/null || echo 0)"
if [ "$BASH_MAJOR" -lt 4 ]; then
    err "需要 Bash 4.0 或以上版本 (當前主版本: ${BASH_MAJOR})"
    exit 1
fi

# 確定下載工具 (優先 wget，回退 curl)
DOWNLOADER=""
if command -v wget >/dev/null 2>&1; then
    DOWNLOADER="wget"
elif command -v curl >/dev/null 2>&1; then
    DOWNLOADER="curl"
else
    err "未檢測到 wget 或 curl，請先安裝其中之一"
    exit 1
fi

download_file() {
    url="$1"
    dest="$2"
    if [ "$DOWNLOADER" = "wget" ]; then
        wget -qO "$dest" "$url" 2>/dev/null
    else
        curl -fsSL "$url" -o "$dest" 2>/dev/null
    fi
}

# 判斷權限與安裝路徑
SUDO=""
INSTALL_DIR="/usr/local/bin"
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        info "檢測到非 root 用戶，將使用 sudo 安裝到 ${INSTALL_DIR}..."
        SUDO="sudo"
    else
        INSTALL_DIR="${HOME}/.local/bin"
        warn "未檢測到 sudo，將以普通用戶模式安裝到 ${INSTALL_DIR}"
    fi
fi

INSTALL_PATH="${INSTALL_DIR}/duck-manager"
TMP_RAW="$(mktemp /tmp/duck-manager.XXXXXX)"
TMP_CLEAN="$(mktemp /tmp/duck-manager-clean.XXXXXX)"
trap 'rm -f "$TMP_RAW" "$TMP_CLEAN"' EXIT

info "正在從 ${REPO_URL} 下載 Duck-Manager..."
DOWNLOADED=0
for URL in "$RAW_MAIN" "$RAW_MASTER"; do
    if download_file "$URL" "$TMP_RAW" && [ -s "$TMP_RAW" ]; then
        if head -n 1 "$TMP_RAW" | grep -q '^#!'; then
            DOWNLOADED=1
            break
        fi
    fi
done

if [ "$DOWNLOADED" -ne 1 ]; then
    err "下載失敗！請檢查網絡連接或確認倉庫地址可訪問: ${REPO_URL}"
    exit 1
fi

# 確保純 LF 換行並校驗語法
tr -d '\r' < "$TMP_RAW" > "$TMP_CLEAN"
if ! bash -n "$TMP_CLEAN"; then
    err "下載的腳本語法校驗失敗，已中止安裝"
    exit 1
fi

$SUDO mkdir -p "$INSTALL_DIR"
$SUDO cp "$TMP_CLEAN" "$INSTALL_PATH"
$SUDO chmod 755 "$INSTALL_PATH"

if [ "$INSTALL_DIR" = "/usr/local/bin" ] && [ ! -e /usr/local/bin/duckdns ]; then
    $SUDO ln -sf "$INSTALL_PATH" /usr/local/bin/duckdns 2>/dev/null || true
fi

ok "Duck-Manager 已安裝至: ${INSTALL_PATH}"
if [ "$INSTALL_DIR" = "/usr/local/bin" ]; then
    info "後續可隨時在終端輸入 'duck-manager' 或 'duckdns' 打開管理菜單"
else
    info "後續可運行: ${INSTALL_PATH}"
fi

# 若處於交互式終端且未指定 --no-launch，自動啟動管理菜單
if [ "$NO_LAUNCH" -eq 0 ] && [ -t 1 ] && [ -r /dev/tty ]; then
    info "正在啟動 Duck-Manager 管理菜單..."
    if [ -n "$SUDO" ]; then
        exec sudo "$INSTALL_PATH" </dev/tty
    else
        exec "$INSTALL_PATH" </dev/tty
    fi
fi
