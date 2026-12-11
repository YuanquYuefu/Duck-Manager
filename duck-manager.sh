#!/usr/bin/env bash
# ==============================================================================
# Duck-Manager — Linux DuckDNS DDNS 菜單化管理工具
# Repository: https://github.com/YuanquYuefu/Duck-Manager
# Features:
#   - 交互式中文菜單，創建規則只需粘貼域名與 Token
#   - 支持單條 / 多條規則管理、暫停與恢復、單條刪除與一鍵清除
#   - 支持只同步 IPv4 / 自動雙棧 (IPv4+IPv6) / 只同步 IPv6
#   - 極短輪詢間隔 (默認 10 秒，最低 5 秒) + 智能變化檢測 + 定時保活
#   - 同步失敗默認開啟快速重試 (指數退避，斷網恢復秒級同步)
#   - 兼容 systemd 與非 systemd (Docker / Alpine / OpenRC / Cron)
#   - 安全憑證存儲 (600 權限，不通過命令行參數暴露 Token)
# ==============================================================================

set -uo pipefail

# 檢查 Bash 版本 (需要 4.0+)
if [[ "${BASH_VERSINFO[0]:-0}" -lt 4 ]]; then
    echo "錯誤: 需要 Bash 4.0 或以上版本 (當前: ${BASH_VERSION:-unknown})" >&2
    exit 1
fi

readonly VERSION="1.0.0"
readonly REPO_OWNER="YuanquYuefu"
readonly REPO_NAME="Duck-Manager"
readonly REPO_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}"
readonly RAW_BASE_MAIN="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main"
readonly RAW_BASE_MASTER="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/master"
readonly SERVICE_NAME="duck-manager"

# ==============================================================================
# 運行環境與路徑初始化
# ==============================================================================
IS_ROOT=0
[[ "${EUID:-$(id -u)}" -eq 0 ]] && IS_ROOT=1

init_paths() {
    if [[ -n "${DUCK_MANAGER_HOME:-}" ]]; then
        BASE_DIR="${DUCK_MANAGER_HOME%/}"
        CONFIG_DIR="${BASE_DIR}/etc"
        RULES_DIR="${CONFIG_DIR}/rules"
        SCRIPTS_DIR="${CONFIG_DIR}/scripts"
        GLOBAL_CONF="${CONFIG_DIR}/config.conf"
        STATE_DIR="${BASE_DIR}/state"
        LOG_DIR="${BASE_DIR}/log"
        RUN_DIR="${BASE_DIR}/run"
        BIN_PATH="${BASE_DIR}/bin/duck-manager"
        SYSTEMD_UNIT=""
    elif [[ "$IS_ROOT" -eq 1 ]]; then
        CONFIG_DIR="/etc/duck-manager"
        RULES_DIR="${CONFIG_DIR}/rules"
        SCRIPTS_DIR="${CONFIG_DIR}/scripts"
        GLOBAL_CONF="${CONFIG_DIR}/config.conf"
        STATE_DIR="/var/lib/duck-manager/state"
        LOG_DIR="/var/log/duck-manager"
        RUN_DIR="/run/duck-manager"
        BIN_PATH="/usr/local/bin/duck-manager"
        SYSTEMD_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
    else
        CONFIG_DIR="${HOME}/.config/duck-manager"
        RULES_DIR="${CONFIG_DIR}/rules"
        SCRIPTS_DIR="${CONFIG_DIR}/scripts"
        GLOBAL_CONF="${CONFIG_DIR}/config.conf"
        STATE_DIR="${HOME}/.local/share/duck-manager/state"
        LOG_DIR="${HOME}/.local/share/duck-manager/log"
        RUN_DIR="${HOME}/.local/share/duck-manager/run"
        BIN_PATH="${HOME}/.local/bin/duck-manager"
        SYSTEMD_UNIT=""
    fi

    DAEMON_PID_FILE="${RUN_DIR}/daemon.pid"
    DAEMON_LOG="${LOG_DIR}/daemon.log"
}

ensure_dirs() {
    mkdir -p "$CONFIG_DIR" "$RULES_DIR" "$SCRIPTS_DIR" "$STATE_DIR" "$LOG_DIR" "$RUN_DIR" "$(dirname "$BIN_PATH")" 2>/dev/null || true
    chmod 700 "$RULES_DIR" "$SCRIPTS_DIR" 2>/dev/null || true
}

# ==============================================================================
# 顏色與終端顯示
# ==============================================================================
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
    C_WHITE=$'\033[97m'
else
    C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN="" C_WHITE=""
fi

msg_info() { printf "%s[信息]%s %s\n" "$C_CYAN" "$C_RESET" "$*"; }
msg_ok()   { printf "%s[成功]%s %s\n" "$C_GREEN" "$C_RESET" "$*"; }
msg_warn() { printf "%s[提示]%s %s\n" "$C_YELLOW" "$C_RESET" "$*"; }
msg_err()  { printf "%s[錯誤]%s %s\n" "$C_RED" "$C_RESET" "$*" >&2; }

clear_screen() {
    if [[ -t 1 ]] && command -v clear >/dev/null 2>&1; then
        clear
    fi
}

pause_enter() {
    printf "\n%s按回車鍵繼續...%s" "$C_DIM" "$C_RESET"
    IFS= read -r _ || true
}

# ==============================================================================
# 全局默認配置讀寫 (無 source/eval，安全解析)
# ==============================================================================
DEFAULT_INTERVAL=10
DEFAULT_IP_MODE="auto"
DEFAULT_FAST_RETRY="true"
DEFAULT_HEARTBEAT=300
DEFAULT_RETRY_INITIAL=2
DEFAULT_RETRY_MAX=10
DEFAULT_RETRY_BURST=3

atomic_write() {
    local target="$1"
    local content="$2"
    local mode="${3:-644}"
    local dir tmp
    dir="$(dirname "$target")"
    mkdir -p "$dir" 2>/dev/null || true
    tmp="${target}.tmp.$$.${RANDOM}"
    (
        umask 077
        printf '%s' "$content" > "$tmp"
    ) || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    chmod "$mode" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$target"
}

read_kv_file() {
    local file="$1"
    local prefix="$2"
    [[ -r "$file" ]] || return 1
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        # 去除鍵空白
        key="${key//[[:space:]]/}"
        [[ "$key" =~ ^[A-Z0-9_]+$ ]] || continue
        # 去除首尾引號
        if [[ "$val" =~ ^\"(.*)\"$ ]]; then
            val="${BASH_REMATCH[1]}"
        elif [[ "$val" =~ ^\'(.*)\'$ ]]; then
            val="${BASH_REMATCH[1]}"
        fi
        printf -v "${prefix}_${key}" '%s' "$val"
    done < "$file"
}

load_global_config() {
    DEFAULT_INTERVAL=10
    DEFAULT_IP_MODE="auto"
    DEFAULT_FAST_RETRY="true"
    DEFAULT_HEARTBEAT=300
    DEFAULT_RETRY_INITIAL=2
    DEFAULT_RETRY_MAX=10
    DEFAULT_RETRY_BURST=3

    if [[ -r "$GLOBAL_CONF" ]]; then
        local G_DEFAULT_INTERVAL="" G_DEFAULT_IP_MODE="" G_DEFAULT_FAST_RETRY=""
        local G_DEFAULT_HEARTBEAT="" G_DEFAULT_RETRY_INITIAL="" G_DEFAULT_RETRY_MAX="" G_DEFAULT_RETRY_BURST=""
        read_kv_file "$GLOBAL_CONF" "G" || true
        [[ "$G_DEFAULT_INTERVAL" =~ ^[0-9]+$ && "$G_DEFAULT_INTERVAL" -ge 5 ]] && DEFAULT_INTERVAL="$G_DEFAULT_INTERVAL"
        [[ "$G_DEFAULT_IP_MODE" =~ ^(auto|ipv4|ipv6)$ ]] && DEFAULT_IP_MODE="$G_DEFAULT_IP_MODE"
        [[ "$G_DEFAULT_FAST_RETRY" =~ ^(true|false)$ ]] && DEFAULT_FAST_RETRY="$G_DEFAULT_FAST_RETRY"
        [[ "$G_DEFAULT_HEARTBEAT" =~ ^[0-9]+$ ]] && DEFAULT_HEARTBEAT="$G_DEFAULT_HEARTBEAT"
        [[ "$G_DEFAULT_RETRY_INITIAL" =~ ^[0-9]+$ && "$G_DEFAULT_RETRY_INITIAL" -ge 1 ]] && DEFAULT_RETRY_INITIAL="$G_DEFAULT_RETRY_INITIAL"
        [[ "$G_DEFAULT_RETRY_MAX" =~ ^[0-9]+$ && "$G_DEFAULT_RETRY_MAX" -ge 2 ]] && DEFAULT_RETRY_MAX="$G_DEFAULT_RETRY_MAX"
        [[ "$G_DEFAULT_RETRY_BURST" =~ ^[0-9]+$ && "$G_DEFAULT_RETRY_BURST" -ge 1 ]] && DEFAULT_RETRY_BURST="$G_DEFAULT_RETRY_BURST"
    fi
}

save_global_config() {
    local content
    content=$(cat <<EOF
# Duck-Manager 全局配置
DEFAULT_INTERVAL="${DEFAULT_INTERVAL}"
DEFAULT_IP_MODE="${DEFAULT_IP_MODE}"
DEFAULT_FAST_RETRY="${DEFAULT_FAST_RETRY}"
DEFAULT_HEARTBEAT="${DEFAULT_HEARTBEAT}"
DEFAULT_RETRY_INITIAL="${DEFAULT_RETRY_INITIAL}"
DEFAULT_RETRY_MAX="${DEFAULT_RETRY_MAX}"
DEFAULT_RETRY_BURST="${DEFAULT_RETRY_BURST}"
EOF
)
    atomic_write "$GLOBAL_CONF" "${content}"$'\n' 644
}

# ==============================================================================
# 日誌工具 (帶自動輪轉，防止佔滿磁盤)
# ==============================================================================
log_append() {
    local logfile="$1"
    local level="$2"
    shift 2
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    mkdir -p "$(dirname "$logfile")" 2>/dev/null || true
    printf '[%s] [%s] %s\n' "$ts" "$level" "$msg" >> "$logfile" 2>/dev/null || true

    # 超過 512KB 自動保留最近 1000 行
    local size=0
    if [[ -f "$logfile" ]]; then
        size="$(wc -c < "$logfile" 2>/dev/null || echo 0)"
        if [[ "${size// /}" -gt 524288 ]]; then
            local tmp="${logfile}.rot.$$"
            tail -n 1000 "$logfile" > "$tmp" 2>/dev/null && mv -f "$tmp" "$logfile" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
        fi
    fi
}

# ==============================================================================
# 驗證與格式化輔助函數
# ==============================================================================
trim() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# 規範化用戶粘貼的 DuckDNS 域名
# 支持: myhome / myhome.duckdns.org / https://myhome.duckdns.org/ / a,b / a，b
normalize_domains() {
    local raw="$1"
    raw="$(trim "$raw")"
    # 替換中文逗號與空白逗號
    raw="${raw//，/,}"
    raw="${raw//;/,}"
    raw="${raw//；/,}"
    [[ -z "$raw" ]] && return 1

    local IFS=','
    local -a items=()
    read -ra items <<< "$raw"

    local -a out=()
    local -A seen=()
    local item
    for item in "${items[@]}"; do
        item="$(trim "$item")"
        [[ -z "$item" ]] && continue
        # 轉小寫
        item="$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]')"
        # 去除協議前綴
        item="${item#http://}"
        item="${item#https://}"
        # 去除路徑/參數/端口
        item="${item%%/*}"
        item="${item%%\?*}"
        item="${item%%:*}"
        # 去除 .duckdns.org 後綴與末尾點
        item="${item%.}"
        item="${item%.duckdns.org}"
        item="${item%.}"

        # 驗證子域名格式
        if [[ ! "$item" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
            return 1
        fi
        if [[ -z "${seen[$item]:-}" ]]; then
            seen["$item"]=1
            out+=("$item")
        fi
    done

    [[ "${#out[@]}" -eq 0 ]] && return 1
    local joined
    joined="$(IFS=','; printf '%s' "${out[*]}")"
    printf '%s' "$joined"
}

sanitize_token() {
    local raw
    raw="$(trim "$1")"
    raw="${raw// /}"
    raw="${raw//$'\t'/}"
    raw="${raw//$'\n'/}"
    [[ -z "$raw" ]] && return 1
    # DuckDNS token 不應包含引號、空白或 URL 控制字符
    [[ "$raw" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    printf '%s' "$raw"
}

is_uuid_token() {
    [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

mask_token() {
    local t="$1"
    local len="${#t}"
    if [[ "$len" -ge 14 ]]; then
        printf '%s-****-****-%s' "${t:0:8}" "${t:len-4:4}"
    elif [[ "$len" -ge 6 ]]; then
        printf '%s****%s' "${t:0:2}" "${t:len-2:2}"
    else
        printf '******'
    fi
}

# 生成合法的規則文件名 ID
make_rule_id() {
    local domains="$1"
    local id="${domains//,/_}"
    id="$(printf '%s' "$id" | tr -cd 'a-zA-Z0-9_-')"
    if [[ "${#id}" -gt 48 ]]; then
        id="${id:0:48}"
    fi
    [[ -z "$id" ]] && id="rule_$(date +%s)"
    printf '%s' "$id"
}

# 解析用戶輸入的輪詢間隔 (如 5 / 10s / 1m / 2h)
parse_interval() {
    local raw
    raw="$(trim "$1")"
    raw="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    local num unit secs
    if [[ "$raw" =~ ^([0-9]+)(s|sec|秒)?$ ]]; then
        secs="${BASH_REMATCH[1]}"
    elif [[ "$raw" =~ ^([0-9]+)(m|min|分|分鐘)$ ]]; then
        secs=$(( 10#${BASH_REMATCH[1]} * 60 ))
    elif [[ "$raw" =~ ^([0-9]+)(h|hr|小時|時)$ ]]; then
        secs=$(( 10#${BASH_REMATCH[1]} * 3600 ))
    else
        return 1
    fi
    printf '%d' "$((10#$secs))"
}

format_interval() {
    local s="${1:-10}"
    if [[ "$s" -eq 0 ]]; then
        printf '每次輪詢'
    elif (( s >= 3600 && s % 3600 == 0 )); then
        printf '%dh' "$((s / 3600))"
    elif (( s >= 60 && s % 60 == 0 )); then
        printf '%dm' "$((s / 60))"
    else
        printf '%ds' "$s"
    fi
}

format_ip_mode_short() {
    case "${1:-auto}" in
        ipv4) printf '僅IPv4' ;;
        ipv6) printf '僅IPv6' ;;
        *)    printf '雙棧  ' ;;
    esac
}

format_ip_mode_long() {
    case "${1:-auto}" in
        ipv4) printf '只同步 IPv4' ;;
        ipv6) printf '只同步 IPv6' ;;
        *)    printf '自動雙棧 (IPv4 + IPv6)' ;;
    esac
}

format_domains_display() {
    local domains="$1"
    if [[ "$domains" == *,* ]]; then
        printf '%s (.duckdns.org)' "$domains"
    else
        printf '%s.duckdns.org' "$domains"
    fi
}

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

is_valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* ]] || return 1
    [[ "${#ip}" -ge 2 && "${#ip}" -le 39 ]] || return 1
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    # 拒絕 ::: 或多個 ::
    [[ "$ip" == *:::* ]] && return 1
    local stripped="${ip/::/}"
    [[ "$stripped" == *::* ]] && return 1
    # 拒絕回環與鏈路本地地址
    local lower
    lower="$(printf '%s' "$ip" | tr '[:upper:]' '[:lower:]')"
    [[ "$lower" == "::1" || "$lower" == "::" || "$lower" == fe80:* || "$lower" == fe[89ab]*:* ]] && return 1
    return 0
}

# ==============================================================================
# HTTP 請求層 (支持 curl 與 wget，且不在進程參數中洩露敏感 URL)
# ==============================================================================
HTTP_CLIENT=""
WGET_IS_GNU=0

detect_http_client() {
    if [[ -n "$HTTP_CLIENT" ]]; then
        return 0
    fi
    if command -v curl >/dev/null 2>&1; then
        HTTP_CLIENT="curl"
        return 0
    elif command -v wget >/dev/null 2>&1; then
        HTTP_CLIENT="wget"
        if wget --version 2>&1 | grep -qi "GNU Wget"; then
            WGET_IS_GNU=1
        fi
        return 0
    fi
    return 1
}

# http_get <url> <family: auto|4|6> <timeout_sec> [secret_mode: 0|1]
http_get() {
    local url="$1"
    local family="${2:-auto}"
    local timeout="${3:-6}"
    local secret="${4:-0}"

    detect_http_client || return 127

    if [[ "$HTTP_CLIENT" == "curl" ]]; then
        local -a args=(-fsS --connect-timeout 3 --max-time "$timeout" -A "Duck-Manager/${VERSION}")
        case "$family" in
            4) args+=(-4) ;;
            6) args+=(-6) ;;
        esac
        if [[ "$secret" -eq 1 ]]; then
            # 通過 stdin 傳遞 URL，避免 ps aux 暴露 Token
            printf 'url = "%s"\n' "$url" | curl "${args[@]}" -K - 2>/dev/null
        else
            curl "${args[@]}" "$url" 2>/dev/null
        fi
        return $?
    else
        local -a args=(-q -O -)
        if [[ "$WGET_IS_GNU" -eq 1 ]]; then
            args+=(--timeout="$timeout" --tries=1 -U "Duck-Manager/${VERSION}")
            case "$family" in
                4) args+=(-4) ;;
                6) args+=(-6) ;;
            esac
            if [[ "$secret" -eq 1 ]]; then
                printf '%s\n' "$url" | wget "${args[@]}" -i - 2>/dev/null
            else
                wget "${args[@]}" "$url" 2>/dev/null
            fi
        else
            # BusyBox wget 兼容模式
            args+=(-T "$timeout")
            wget "${args[@]}" "$url" 2>/dev/null
        fi
        return $?
    fi
}

# ==============================================================================
# 公網 IP 檢測 (帶多源回退與上次可用節點緩存，極速無浪費)
# ==============================================================================
readonly IPV4_ENDPOINTS=(
    "https://1.1.1.1/cdn-cgi/trace"
    "https://api4.ipify.org"
    "https://ipv4.icanhazip.com"
    "https://4.ipw.cn"
    "https://v4.ident.me"
    "https://checkip.amazonaws.com"
)

readonly IPV6_ENDPOINTS=(
    "https://[2606:4700:4700::1111]/cdn-cgi/trace"
    "https://api6.ipify.org"
    "https://ipv6.icanhazip.com"
    "https://6.ipw.cn"
    "https://v6.ident.me"
)

PREFERRED_V4_IDX=0
PREFERRED_V6_IDX=0

has_global_ipv6() {
    # 優先讀取內核 procfs，不依賴 ip 命令
    if [[ -r /proc/net/if_inet6 ]]; then
        if awk '$4 == "00" && $1 !~ /^f[cd]/ { found=1; exit } END { exit !found }' /proc/net/if_inet6 2>/dev/null; then
            return 0
        fi
        return 1
    fi
    if command -v ip >/dev/null 2>&1; then
        ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 ' && return 0
    fi
    return 1
}

extract_ip_from_response() {
    local url="$1"
    local body="$2"
    body="${body//$'\r'/}"
    if [[ "$url" == *"/cdn-cgi/trace" ]]; then
        printf '%s\n' "$body" | awk -F= '$1=="ip" { print $2; exit }'
    else
        printf '%s\n' "$body" | head -n 1 | tr -d '[:space:]'
    fi
}

detect_public_ipv4() {
    local count="${#IPV4_ENDPOINTS[@]}"
    local offset idx url body ip
    for (( offset=0; offset<count; offset++ )); do
        idx=$(( (PREFERRED_V4_IDX + offset) % count ))
        url="${IPV4_ENDPOINTS[$idx]}"
        body="$(http_get "$url" 4 4 0)" || continue
        ip="$(extract_ip_from_response "$url" "$body")"
        if is_valid_ipv4 "$ip"; then
            PREFERRED_V4_IDX="$idx"
            printf '%s' "$ip"
            return 0
        fi
    done
    return 1
}

detect_public_ipv6() {
    local count="${#IPV6_ENDPOINTS[@]}"
    local offset idx url body ip
    for (( offset=0; offset<count; offset++ )); do
        idx=$(( (PREFERRED_V6_IDX + offset) % count ))
        url="${IPV6_ENDPOINTS[$idx]}"
        body="$(http_get "$url" 6 4 0)" || continue
        ip="$(extract_ip_from_response "$url" "$body")"
        if is_valid_ipv6 "$ip"; then
            PREFERRED_V6_IDX="$idx"
            printf '%s' "$ip"
            return 0
        fi
    done
    return 1
}

# ==============================================================================
# 規則讀寫與輔助腳本管理
# ==============================================================================
rule_conf_path()   { printf '%s/%s.conf' "$RULES_DIR" "$1"; }
rule_state_path()  { printf '%s/%s.state' "$STATE_DIR" "$1"; }
rule_log_path()    { printf '%s/%s.log' "$LOG_DIR" "$1"; }
rule_script_path() { printf '%s/%s.sh' "$SCRIPTS_DIR" "$1"; }

list_rule_ids() {
    local f
    shopt -s nullglob
    for f in "${RULES_DIR}"/*.conf; do
        basename "$f" .conf
    done | sort
    shopt -u nullglob
}

rule_exists() {
    [[ -f "$(rule_conf_path "$1")" ]]
}

# 讀取單條規則配置到全局變數 R_*
load_rule_config() {
    local rule_id="$1"
    local f
    f="$(rule_conf_path "$rule_id")"
    [[ -r "$f" ]] || return 1

    R_RULE_ID="$rule_id"
    R_DOMAINS=""
    R_TOKEN=""
    R_INTERVAL="$DEFAULT_INTERVAL"
    R_PAUSED="false"
    R_IP_MODE="$DEFAULT_IP_MODE"
    R_FAST_RETRY="$DEFAULT_FAST_RETRY"
    R_HEARTBEAT="$DEFAULT_HEARTBEAT"
    R_CREATED_AT=""

    read_kv_file "$f" "R" || return 1
    [[ "$R_INTERVAL" =~ ^[0-9]+$ && "$R_INTERVAL" -ge 5 ]] || R_INTERVAL="$DEFAULT_INTERVAL"
    [[ "$R_PAUSED" =~ ^(true|false)$ ]] || R_PAUSED="false"
    [[ "$R_IP_MODE" =~ ^(auto|ipv4|ipv6)$ ]] || R_IP_MODE="$DEFAULT_IP_MODE"
    [[ "$R_FAST_RETRY" =~ ^(true|false)$ ]] || R_FAST_RETRY="$DEFAULT_FAST_RETRY"
    [[ "$R_HEARTBEAT" =~ ^[0-9]+$ ]] || R_HEARTBEAT="$DEFAULT_HEARTBEAT"
    return 0
}

# 保存單條規則配置 (600 權限) 並生成對應獨立調用腳本
save_rule_config() {
    local rule_id="$1"
    local domains="$2"
    local token="$3"
    local interval="${4:-$DEFAULT_INTERVAL}"
    local paused="${5:-false}"
    local ip_mode="${6:-$DEFAULT_IP_MODE}"
    local fast_retry="${7:-$DEFAULT_FAST_RETRY}"
    local heartbeat="${8:-$DEFAULT_HEARTBEAT}"
    local created_at="${9:-$(date '+%Y-%m-%d %H:%M:%S')}"

    local content
    content=$(cat <<EOF
# Duck-Manager 規則配置: ${rule_id}
DOMAINS="${domains}"
TOKEN="${token}"
INTERVAL="${interval}"
PAUSED="${paused}"
IP_MODE="${ip_mode}"
FAST_RETRY="${fast_retry}"
HEARTBEAT="${heartbeat}"
CREATED_AT="${created_at}"
EOF
)
    atomic_write "$(rule_conf_path "$rule_id")" "${content}"$'\n' 600

    # 同時維護對應的獨立執行腳本，方便手動調用或排錯
    local script_content
    script_content=$(cat <<EOF
#!/usr/bin/env bash
# Auto-generated DuckDNS sync script for rule: ${rule_id}
exec "${BIN_PATH}" --sync-rule "${rule_id}" --force "\$@"
EOF
)
    atomic_write "$(rule_script_path "$rule_id")" "${script_content}"$'\n' 700
}

# 讀取單條規則狀態到全局變數 S_*
load_rule_state() {
    local rule_id="$1"
    S_STATUS="PENDING"
    S_LAST_IPV4=""
    S_LAST_IPV6=""
    S_LAST_SYNC_EPOCH="0"
    S_LAST_SYNC_TIME=""
    S_LAST_CHECK_TIME=""
    S_LAST_RESULT=""
    S_CONSECUTIVE_FAILS="0"
    S_LAST_ERROR=""

    local f
    f="$(rule_state_path "$rule_id")"
    [[ -r "$f" ]] && read_kv_file "$f" "S" || true
    [[ "$S_LAST_SYNC_EPOCH" =~ ^[0-9]+$ ]] || S_LAST_SYNC_EPOCH=0
    [[ "$S_CONSECUTIVE_FAILS" =~ ^[0-9]+$ ]] || S_CONSECUTIVE_FAILS=0
}

save_rule_state() {
    local rule_id="$1"
    local status="$2"
    local ipv4="$3"
    local ipv6="$4"
    local sync_epoch="$5"
    local sync_time="$6"
    local check_time="$7"
    local result="$8"
    local fails="$9"
    local err_msg="${10:-}"
    # 清理錯誤消息中的雙引號與換行
    err_msg="${err_msg//\"/\'}"
    err_msg="${err_msg//$'\n'/ }"

    local content
    content=$(cat <<EOF
STATUS="${status}"
LAST_IPV4="${ipv4}"
LAST_IPV6="${ipv6}"
LAST_SYNC_EPOCH="${sync_epoch}"
LAST_SYNC_TIME="${sync_time}"
LAST_CHECK_TIME="${check_time}"
LAST_RESULT="${result}"
CONSECUTIVE_FAILS="${fails}"
LAST_ERROR="${err_msg}"
EOF
)
    atomic_write "$(rule_state_path "$rule_id")" "${content}"$'\n' 644
}

# ==============================================================================
# DuckDNS 核心同步引擎 (支持智能檢測、IPv4 專用模式、快速重試)
# 返回值:
#   0 = 成功 (已同步或 IP 未變化跳過)
#   1 = 暫時性失敗 (網絡超時/連接失敗/服務異常 -> 觸發快速重試)
#   2 = DuckDNS 返回 KO (域名或 Token 錯誤)
# ==============================================================================
sync_rule_once() {
    local rule_id="$1"
    local force="${2:-0}"
    local verbose_out="${3:-0}"

    load_rule_config "$rule_id" || return 1
    load_rule_state "$rule_id"

    local now_epoch now_str logfile
    now_epoch="$(date +%s)"
    now_str="$(date '+%Y-%m-%d %H:%M:%S')"
    logfile="$(rule_log_path "$rule_id")"

    local cur_v4="" cur_v6=""
    local v4_ok=0 v6_ok=0

    case "$R_IP_MODE" in
        ipv4)
            if cur_v4="$(detect_public_ipv4)"; then
                v4_ok=1
            fi
            ;;
        ipv6)
            if cur_v6="$(detect_public_ipv6)"; then
                v6_ok=1
            fi
            ;;
        auto|*)
            if cur_v4="$(detect_public_ipv4)"; then
                v4_ok=1
            fi
            if has_global_ipv6; then
                if cur_v6="$(detect_public_ipv6)"; then
                    v6_ok=1
                fi
            fi
            ;;
    esac

    # IPv6-only 模式下未能獲取公網 IPv6 直接報失敗重試
    if [[ "$R_IP_MODE" == "ipv6" && "$v6_ok" -eq 0 ]]; then
        local fails=$(( S_CONSECUTIVE_FAILS + 1 ))
        local errmsg="未能檢測到公網 IPv6 地址"
        save_rule_state "$rule_id" "RETRYING" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$now_str" "FAIL" "$fails" "$errmsg"
        log_append "$logfile" "WARN" "$errmsg (連續失敗: ${fails})"
        [[ "$verbose_out" -eq 1 ]] && msg_err "${rule_id}: ${errmsg}"
        return 1
    fi

    # 判斷是否需要向 DuckDNS 發起更新
    local need_push=0
    local reason=""

    if [[ "$force" -eq 1 ]]; then
        need_push=1; reason="手動/強制同步"
    elif [[ "$S_LAST_SYNC_EPOCH" -eq 0 || "$S_STATUS" != "OK" ]]; then
        need_push=1; reason="首次同步/異常恢復"
    elif [[ "$v4_ok" -eq 0 && "$v6_ok" -eq 0 ]]; then
        # 所有公網 IP 探測源失敗，嘗試直連 DuckDNS 自動識別
        need_push=1; reason="IP探測失敗，嘗試直連DuckDNS"
    elif [[ "$R_IP_MODE" == "ipv4" && ( "$cur_v4" != "$S_LAST_IPV4" || -n "$S_LAST_IPV6" ) ]]; then
        need_push=1; reason="IPv4 變化或清理殘留 IPv6 (${S_LAST_IPV4:-無} -> ${cur_v4})"
    elif [[ "$R_IP_MODE" == "ipv6" && "$cur_v6" != "$S_LAST_IPV6" ]]; then
        need_push=1; reason="IPv6 變化 (${S_LAST_IPV6:-無} -> ${cur_v6})"
    elif [[ "$R_IP_MODE" == "auto" && ( "$cur_v4" != "$S_LAST_IPV4" || "$cur_v6" != "$S_LAST_IPV6" ) ]]; then
        need_push=1; reason="IP 變化 (v4:${S_LAST_IPV4:-無}->${cur_v4:-無}, v6:${S_LAST_IPV6:-無}->${cur_v6:-無})"
    elif [[ "$R_HEARTBEAT" -eq 0 ]]; then
        need_push=1; reason="每次輪詢直連更新"
    elif (( now_epoch - S_LAST_SYNC_EPOCH >= R_HEARTBEAT )); then
        need_push=1; reason="定時保活確認"
    fi

    if [[ "$need_push" -eq 0 ]]; then
        # IP 未變化且在保活週期內，僅更新最後檢查時間
        save_rule_state "$rule_id" "OK" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$now_str" "${S_LAST_RESULT:-NOCHANGE}" "0" ""
        [[ "$verbose_out" -eq 1 ]] && msg_ok "${rule_id}: IP 未變化 (v4: ${cur_v4:-無}, v6: ${cur_v6:-無})"
        return 0
    fi

    # 構造 DuckDNS 更新 URL
    local base_url="https://www.duckdns.org/update?domains=${R_DOMAINS}&token=${R_TOKEN}"
    local update_url=""
    local http_family="4"

    case "$R_IP_MODE" in
        ipv4)
            # 顯式傳遞 &ipv6= 以清空殘留的 AAAA 記錄，確保純 IPv4 解析
            update_url="${base_url}&ip=${cur_v4}&ipv6=&verbose=true"
            http_family="4"
            ;;
        ipv6)
            update_url="${base_url}&ipv6=${cur_v6}&verbose=true"
            http_family="auto"
            ;;
        auto|*)
            if [[ -n "$cur_v4" && -n "$cur_v6" ]]; then
                update_url="${base_url}&ip=${cur_v4}&ipv6=${cur_v6}&verbose=true"
                http_family="4"
            elif [[ -n "$cur_v4" ]]; then
                update_url="${base_url}&ip=${cur_v4}&ipv6=&verbose=true"
                http_family="4"
            elif [[ -n "$cur_v6" ]]; then
                update_url="${base_url}&ipv6=${cur_v6}&verbose=true"
                http_family="auto"
            else
                update_url="${base_url}&ip=&verbose=true"
                http_family="4"
            fi
            ;;
    esac

    local resp=""
    if ! resp="$(http_get "$update_url" "$http_family" 10 1)"; then
        # 若強制 -4 失敗，嘗試 auto 回退一次
        if [[ "$http_family" == "4" ]]; then
            resp="$(http_get "$update_url" "auto" 10 1)" || resp=""
        fi
    fi

    resp="${resp//$'\r'/}"
    if [[ -z "$resp" ]]; then
        local fails=$(( S_CONSECUTIVE_FAILS + 1 ))
        local errmsg="連線 DuckDNS 失敗或逾時"
        save_rule_state "$rule_id" "RETRYING" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$now_str" "FAIL" "$fails" "$errmsg"
        log_append "$logfile" "WARN" "${errmsg} [${reason}] (連續失敗: ${fails})"
        [[ "$verbose_out" -eq 1 ]] && msg_err "${rule_id}: ${errmsg}"
        return 1
    fi

    local line1="" line2="" line3="" line4=""
    {
        IFS= read -r line1 || true
        IFS= read -r line2 || true
        IFS= read -r line3 || true
        IFS= read -r line4 || true
    } <<< "$resp"

    line1="$(trim "$line1")"
    line2="$(trim "$line2")"
    line3="$(trim "$line3")"
    line4="$(trim "$line4")"

    if [[ "$line1" == "OK" ]]; then
        local final_v4="$cur_v4"
        local final_v6="$cur_v6"
        [[ -z "$final_v4" && -n "$line2" ]] && is_valid_ipv4 "$line2" && final_v4="$line2"
        [[ "$R_IP_MODE" == "ipv4" ]] && final_v6=""
        [[ "$R_IP_MODE" != "ipv4" && -z "$final_v6" && -n "$line3" ]] && is_valid_ipv6 "$line3" && final_v6="$line3"
        local res_tag="${line4:-OK}"

        local was_failing="$S_CONSECUTIVE_FAILS"
        save_rule_state "$rule_id" "OK" "$final_v4" "$final_v6" "$now_epoch" "$now_str" "$now_str" "$res_tag" "0" ""

        local ip_summary=""
        [[ -n "$final_v4" ]] && ip_summary="IPv4=${final_v4}"
        [[ -n "$final_v6" ]] && ip_summary="${ip_summary:+${ip_summary} }IPv6=${final_v6}"
        [[ -z "$ip_summary" ]] && ip_summary="(DuckDNS自動識別)"

        if [[ "$was_failing" -gt 0 ]]; then
            log_append "$logfile" "INFO" "重試恢復成功 (失敗 ${was_failing} 次後恢復): ${ip_summary} [${res_tag}]"
        elif [[ "$res_tag" == "UPDATED" || "$force" -eq 1 || "$S_LAST_SYNC_EPOCH" -eq 0 ]]; then
            log_append "$logfile" "INFO" "同步成功 (${reason}): ${ip_summary} [${res_tag}]"
        fi

        if [[ "$verbose_out" -eq 1 ]]; then
            msg_ok "$(format_domains_display "$R_DOMAINS") -> ${ip_summary} (${res_tag})"
        fi
        return 0
    elif [[ "$line1" == "KO" ]]; then
        local fails=$(( S_CONSECUTIVE_FAILS + 1 ))
        local errmsg="DuckDNS 返回 KO，請檢查域名與 Token 是否正確"
        save_rule_state "$rule_id" "KO_ERROR" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$now_str" "KO" "$fails" "$errmsg"
        log_append "$logfile" "ERROR" "${errmsg} (連續失敗: ${fails})"
        [[ "$verbose_out" -eq 1 ]] && msg_err "$(format_domains_display "$R_DOMAINS"): ${errmsg}"
        return 2
    else
        local fails=$(( S_CONSECUTIVE_FAILS + 1 ))
        local errmsg="DuckDNS 返回異常響應: ${line1:0:60}"
        save_rule_state "$rule_id" "RETRYING" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$now_str" "FAIL" "$fails" "$errmsg"
        log_append "$logfile" "WARN" "${errmsg} (連續失敗: ${fails})"
        [[ "$verbose_out" -eq 1 ]] && msg_err "$(format_domains_display "$R_DOMAINS"): ${errmsg}"
        return 1
    fi
}

# 單次同步 (帶默認快速重試，適用於手動同步 / 新建規則驗證 / CLI --sync-rule)
sync_rule_with_retry() {
    local rule_id="$1"
    local force="${2:-1}"
    local verbose_out="${3:-1}"

    load_global_config
    load_rule_config "$rule_id" || { msg_err "找不到規則: ${rule_id}"; return 1; }

    local attempt=1
    local max_attempts=1
    [[ "$R_FAST_RETRY" == "true" ]] && max_attempts=$(( DEFAULT_RETRY_BURST + 1 ))
    local delay="$DEFAULT_RETRY_INITIAL"
    local rc=0

    while (( attempt <= max_attempts )); do
        sync_rule_once "$rule_id" "$force" "$verbose_out"
        rc=$?
        [[ "$rc" -eq 0 ]] && return 0

        if [[ "$attempt" -lt "$max_attempts" && "$R_FAST_RETRY" == "true" ]]; then
            [[ "$verbose_out" -eq 1 ]] && msg_warn "第 ${attempt} 次同步失敗，${delay} 秒後快速重試 ($((attempt + 1))/${max_attempts})..."
            sleep "$delay"
            delay=$(( delay + 2 ))
            [[ "$delay" -gt "$DEFAULT_RETRY_MAX" ]] && delay="$DEFAULT_RETRY_MAX"
        fi
        attempt=$(( attempt + 1 ))
    done
    return "$rc"
}

# 可選: 清空 DuckDNS 雲端記錄 (clear=true)
clear_duckdns_remote_record() {
    local domains="$1"
    local token="$2"
    local url="https://www.duckdns.org/update?domains=${domains}&token=${token}&clear=true"
    local resp
    resp="$(http_get "$url" 4 10 1 || http_get "$url" auto 10 1 || true)"
    resp="$(trim "${resp%%$'\n'*}")"
    [[ "$resp" == "OK" ]]
}

# ==============================================================================
# 後台守護進程與每條規則獨立 Worker
# ==============================================================================
WORKER_SLEEP_PID=""

worker_interruptible_sleep() {
    local secs="$1"
    [[ "$secs" -le 0 ]] && return 0
    sleep "$secs" &
    WORKER_SLEEP_PID=$!
    wait "$WORKER_SLEEP_PID" 2>/dev/null || true
    WORKER_SLEEP_PID=""
}

run_rule_worker() {
    local rule_id="$1"
    local stop_worker=0

    trap 'stop_worker=1; [[ -n "${WORKER_SLEEP_PID:-}" ]] && kill "$WORKER_SLEEP_PID" 2>/dev/null || true' TERM INT

    load_global_config
    load_rule_config "$rule_id" || exit 1

    local logfile
    logfile="$(rule_log_path "$rule_id")"
    log_append "$logfile" "INFO" "規則 Worker 啟動: 域名=${R_DOMAINS}, 間隔=${R_INTERVAL}s, 模式=${R_IP_MODE}, 快速重試=${R_FAST_RETRY}"

    local retry_delay="$DEFAULT_RETRY_INITIAL"
    local ko_streak=0
    local first_run=1
    local rc=0

    while [[ "$stop_worker" -eq 0 ]]; do
        # 每次循環確保規則仍然存在且未暫停
        if ! load_rule_config "$rule_id" || [[ "$R_PAUSED" == "true" ]]; then
            break
        fi

        sync_rule_once "$rule_id" "$first_run" 0
        rc=$?
        [[ "$stop_worker" -eq 1 ]] && break

        if [[ "$rc" -eq 0 ]]; then
            first_run=0
            retry_delay="$DEFAULT_RETRY_INITIAL"
            ko_streak=0
            worker_interruptible_sleep "$R_INTERVAL"
        elif [[ "$rc" -eq 1 ]]; then
            # 網絡/接口異常 -> 默認快速重試
            ko_streak=0
            if [[ "$R_FAST_RETRY" == "true" ]]; then
                local wait_sec="$retry_delay"
                local max_cap="$DEFAULT_RETRY_MAX"
                # 快速重試間隔不超過輪詢間隔
                [[ "$R_INTERVAL" -lt "$max_cap" ]] && max_cap="$R_INTERVAL"
                [[ "$wait_sec" -gt "$max_cap" ]] && wait_sec="$max_cap"
                [[ "$wait_sec" -lt 1 ]] && wait_sec=1

                log_append "$logfile" "INFO" "啟用快速重試: 將在 ${wait_sec} 秒後重試同步"
                worker_interruptible_sleep "$wait_sec"

                retry_delay=$(( retry_delay + 2 ))
                [[ "$retry_delay" -gt "$max_cap" ]] && retry_delay="$max_cap"
            else
                worker_interruptible_sleep "$R_INTERVAL"
            fi
        else
            # rc == 2: DuckDNS 返回 KO
            ko_streak=$(( ko_streak + 1 ))
            if [[ "$R_FAST_RETRY" == "true" && "$ko_streak" -le 3 ]]; then
                local wait_sec=$(( ko_streak * 2 ))
                log_append "$logfile" "WARN" "DuckDNS 返回 KO，${wait_sec} 秒後第 ${ko_streak}/3 次快速複檢"
                worker_interruptible_sleep "$wait_sec"
            else
                local ko_wait="$R_INTERVAL"
                [[ "$ko_wait" -lt 30 ]] && ko_wait=30
                worker_interruptible_sleep "$ko_wait"
            fi
        fi
    done

    log_append "$logfile" "INFO" "規則 Worker 已停止: ${rule_id}"
    exit 0
}

compute_rule_signature() {
    local rule_id="$1"
    load_rule_config "$rule_id" || return 1
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s' \
        "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$R_IP_MODE" \
        "$R_FAST_RETRY" "$R_HEARTBEAT" "$DEFAULT_RETRY_INITIAL" "$DEFAULT_RETRY_MAX"
}

is_daemon_pid_alive() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    # 確認進程確實是 duck-manager 或 bash 守護進程
    if [[ -r "/proc/${pid}/cmdline" ]]; then
        tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -q -- "--daemon" && return 0
        return 1
    fi
    return 0
}

get_daemon_pid() {
    if [[ -r "$DAEMON_PID_FILE" ]]; then
        local pid
        pid="$(trim "$(cat "$DAEMON_PID_FILE" 2>/dev/null || true)")"
        if is_daemon_pid_alive "$pid"; then
            printf '%s' "$pid"
            return 0
        fi
    fi
    return 1
}

SUPERVISOR_SLEEP_PID=""

run_daemon() {
    ensure_dirs
    load_global_config

    local existing_pid=""
    if existing_pid="$(get_daemon_pid)"; then
        if [[ "$existing_pid" != "$$" ]]; then
            msg_warn "守護進程已在運行中 (PID: ${existing_pid})"
            exit 0
        fi
    fi

    printf '%s\n' "$$" > "$DAEMON_PID_FILE"
    log_append "$DAEMON_LOG" "INFO" "Duck-Manager 守護進程啟動 (PID: $$, 版本: ${VERSION})"

    local stop_daemon=0
    local reload_daemon=0
    declare -A WORKER_PIDS=()
    declare -A WORKER_SIGS=()

    trap 'stop_daemon=1; [[ -n "${SUPERVISOR_SLEEP_PID:-}" ]] && kill "$SUPERVISOR_SLEEP_PID" 2>/dev/null || true' TERM INT
    trap 'reload_daemon=1; [[ -n "${SUPERVISOR_SLEEP_PID:-}" ]] && kill "$SUPERVISOR_SLEEP_PID" 2>/dev/null || true' HUP

    stop_worker_by_id() {
        local rid="$1"
        local pid="${WORKER_PIDS[$rid]:-}"
        if [[ -n "$pid" ]]; then
            if kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
                local i
                for (( i=0; i<20; i++ )); do
                    kill -0 "$pid" 2>/dev/null || break
                    sleep 0.1
                done
                kill -9 "$pid" 2>/dev/null || true
            fi
            wait "$pid" 2>/dev/null || true
        fi
        unset 'WORKER_PIDS[$rid]' 'WORKER_SIGS[$rid]'
    }

    while [[ "$stop_daemon" -eq 0 ]]; do
        if [[ "$reload_daemon" -eq 1 ]]; then
            reload_daemon=0
            log_append "$DAEMON_LOG" "INFO" "收到配置重載信號 (SIGHUP)，正在同步規則狀態"
        fi

        load_global_config

        declare -A desired_sigs=()
        local rid sig
        while IFS= read -r rid; do
            [[ -z "$rid" ]] && continue
            if load_rule_config "$rid"; then
                if [[ "$R_PAUSED" == "true" ]]; then
                    load_rule_state "$rid"
                    if [[ "$S_STATUS" != "PAUSED" ]]; then
                        save_rule_state "$rid" "PAUSED" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$S_LAST_CHECK_TIME" "$S_LAST_RESULT" "0" ""
                    fi
                else
                    sig="$(compute_rule_signature "$rid")"
                    desired_sigs["$rid"]="$sig"
                fi
            fi
        done < <(list_rule_ids)

        # 停止已刪除、已暫停或配置已變更的 Worker
        for rid in "${!WORKER_PIDS[@]}"; do
            if [[ -z "${desired_sigs[$rid]:-}" ]]; then
                log_append "$DAEMON_LOG" "INFO" "停止規則 Worker: ${rid} (規則已暫停或刪除)"
                stop_worker_by_id "$rid"
            elif [[ "${WORKER_SIGS[$rid]:-}" != "${desired_sigs[$rid]}" ]]; then
                log_append "$DAEMON_LOG" "INFO" "重啟規則 Worker: ${rid} (配置已更新)"
                stop_worker_by_id "$rid"
            fi
        done

        # 啟動缺失或異常退出的 Worker
        for rid in "${!desired_sigs[@]}"; do
            local cur_pid="${WORKER_PIDS[$rid]:-}"
            if [[ -n "$cur_pid" ]]; then
                if ! kill -0 "$cur_pid" 2>/dev/null; then
                    wait "$cur_pid" 2>/dev/null || true
                    unset 'WORKER_PIDS[$rid]' 'WORKER_SIGS[$rid]'
                    cur_pid=""
                fi
            fi
            if [[ -z "$cur_pid" ]]; then
                run_rule_worker "$rid" &
                WORKER_PIDS["$rid"]=$!
                WORKER_SIGS["$rid"]="${desired_sigs[$rid]}"
                log_append "$DAEMON_LOG" "INFO" "已啟動規則 Worker: ${rid} (PID: ${WORKER_PIDS[$rid]})"
            fi
        done

        unset desired_sigs

        [[ "$stop_daemon" -eq 1 ]] && break
        sleep 2 &
        SUPERVISOR_SLEEP_PID=$!
        wait "$SUPERVISOR_SLEEP_PID" 2>/dev/null || true
        SUPERVISOR_SLEEP_PID=""
    done

    # 優雅關閉所有子 Worker
    log_append "$DAEMON_LOG" "INFO" "正在停止所有規則 Worker..."
    local rid
    for rid in "${!WORKER_PIDS[@]}"; do
        stop_worker_by_id "$rid"
    done

    rm -f "$DAEMON_PID_FILE" 2>/dev/null || true
    log_append "$DAEMON_LOG" "INFO" "Duck-Manager 守護進程已安全退出"
    exit 0
}

# ==============================================================================
# 服務管理層 (自動適配 systemd 與非 systemd)
# ==============================================================================
has_systemd() {
    [[ "$IS_ROOT" -eq 1 && -n "$SYSTEMD_UNIT" ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

install_systemd_service() {
    has_systemd || return 1
    local kill_bin
    kill_bin="$(command -v kill || echo /bin/kill)"
    local unit_content
    unit_content=$(cat <<EOF
[Unit]
Description=Duck-Manager DuckDNS DDNS Sync Daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} --daemon
ExecReload=${kill_bin} -HUP \$MAINPID
Restart=always
RestartSec=3
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
)
    local need_reload=0
    if [[ ! -f "$SYSTEMD_UNIT" ]] || [[ "$(cat "$SYSTEMD_UNIT" 2>/dev/null || true)" != "$unit_content" ]]; then
        atomic_write "$SYSTEMD_UNIT" "${unit_content}"$'\n' 644
        need_reload=1
    fi
    if [[ "$need_reload" -eq 1 ]]; then
        systemctl daemon-reload 2>/dev/null || true
    fi
    systemctl enable "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
    return 0
}

install_cron_watchdog() {
    command -v crontab >/dev/null 2>&1 || return 0
    local marker="# duck-manager-watchdog"
    local line="* * * * * ${BIN_PATH} --ensure-daemon >/dev/null 2>&1 ${marker}"
    local current
    current="$(crontab -l 2>/dev/null || true)"
    if printf '%s\n' "$current" | grep -Fq "$marker"; then
        return 0
    fi
    {
        [[ -n "$current" ]] && printf '%s\n' "$current"
        printf '%s\n' "$line"
    } | crontab - 2>/dev/null || true
}

remove_cron_watchdog() {
    command -v crontab >/dev/null 2>&1 || return 0
    local marker="# duck-manager-watchdog"
    local current
    current="$(crontab -l 2>/dev/null || true)"
    [[ -z "$current" ]] && return 0
    printf '%s\n' "$current" | grep -Fv "$marker" | crontab - 2>/dev/null || true
}

service_is_running() {
    if has_systemd; then
        systemctl is-active --quiet "${SERVICE_NAME}.service" 2>/dev/null && return 0
    fi
    get_daemon_pid >/dev/null 2>&1
}

service_engine_name() {
    if has_systemd; then
        printf 'systemd'
    else
        printf '後台進程'
    fi
}

service_start() {
    ensure_dirs
    if has_systemd; then
        install_systemd_service
        systemctl start "${SERVICE_NAME}.service" 2>/dev/null
    else
        if get_daemon_pid >/dev/null 2>&1; then
            return 0
        fi
        local target_bin="$BIN_PATH"
        [[ -x "$target_bin" ]] || target_bin="${BASH_SOURCE[0]}"
        nohup bash "$target_bin" --daemon </dev/null >>"$DAEMON_LOG" 2>&1 &
        sleep 1
        install_cron_watchdog
        get_daemon_pid >/dev/null 2>&1
    fi
}

service_stop() {
    if has_systemd; then
        systemctl stop "${SERVICE_NAME}.service" 2>/dev/null || true
    fi
    local pid=""
    if pid="$(get_daemon_pid)"; then
        kill "$pid" 2>/dev/null || true
        local i
        for (( i=0; i<30; i++ )); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -9 "$pid" 2>/dev/null || true
        rm -f "$DAEMON_PID_FILE" 2>/dev/null || true
    fi
}

service_restart() {
    if has_systemd; then
        install_systemd_service
        systemctl restart "${SERVICE_NAME}.service" 2>/dev/null
    else
        service_stop
        service_start
    fi
}

service_reload_or_start() {
    # 確保守護進程運行，若已在運行則發送 SIGHUP 立即重載
    if service_is_running; then
        if has_systemd; then
            systemctl reload "${SERVICE_NAME}.service" 2>/dev/null || systemctl restart "${SERVICE_NAME}.service" 2>/dev/null || true
        else
            local pid=""
            if pid="$(get_daemon_pid)"; then
                kill -HUP "$pid" 2>/dev/null || true
            fi
        fi
    else
        service_start || true
    fi
}

# ==============================================================================
# 安裝、自安裝、更新與卸載
# ==============================================================================
download_repo_file() {
    local filename="$1"
    local dest="$2"
    local tmp="${dest}.dl.$$"
    local url

    for url in "${RAW_BASE_MAIN}/${filename}" "${RAW_BASE_MASTER}/${filename}"; do
        if http_get "$url" auto 15 0 > "$tmp" 2>/dev/null; then
            if [[ -s "$tmp" ]] && head -n 1 "$tmp" | grep -q '^#!'; then
                # 清除可能的 Windows CRLF
                tr -d '\r' < "$tmp" > "${tmp}.lf" && mv -f "${tmp}.lf" "$dest"
                rm -f "$tmp" 2>/dev/null || true
                return 0
            fi
        fi
        rm -f "$tmp" 2>/dev/null || true
    done
    return 1
}

self_install_if_needed() {
    ensure_dirs
    local src="${BASH_SOURCE[0]:-}"
    local src_real="" bin_real=""

    if [[ -n "$src" && -f "$src" ]]; then
        src_real="$(cd "$(dirname "$src")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$src")")"
    fi
    if [[ -f "$BIN_PATH" ]]; then
        bin_real="$(cd "$(dirname "$BIN_PATH")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$BIN_PATH")")"
    fi

    if [[ -n "$src_real" && "$src_real" == "$bin_real" ]]; then
        return 0
    fi

    if [[ -n "$src_real" && -r "$src_real" ]]; then
        tr -d '\r' < "$src_real" > "${BIN_PATH}.tmp.$$" && mv -f "${BIN_PATH}.tmp.$$" "$BIN_PATH"
        chmod 755 "$BIN_PATH"
        msg_ok "已自動安裝命令至: ${BIN_PATH} (後續可直接輸入 duck-manager 打開菜單)"
    else
        # 通過管道執行 (如 wget -qO- ... | sudo bash)
        msg_info "檢測到管道方式運行，正在從 GitHub 下載並安裝至 ${BIN_PATH}..."
        if download_repo_file "duck-manager.sh" "$BIN_PATH"; then
            chmod 755 "$BIN_PATH"
            msg_ok "安裝成功! 後續可隨時運行: duck-manager"
        else
            msg_err "從 ${REPO_URL} 下載失敗，請檢查網絡連接"
            exit 1
        fi
    fi

    # 創建便捷軟鏈接 (root 模式且不覆蓋已有同名命令)
    if [[ "$IS_ROOT" -eq 1 && ! -e /usr/local/bin/duckdns ]]; then
        ln -sf "$BIN_PATH" /usr/local/bin/duckdns 2>/dev/null || true
    fi
}

do_self_update() {
    msg_info "正在從 ${REPO_URL} 下載最新版本..."
    local tmp="${BIN_PATH}.update.$$"
    if download_repo_file "duck-manager.sh" "$tmp"; then
        if ! bash -n "$tmp" 2>/dev/null; then
            rm -f "$tmp"
            msg_err "下載的腳本語法校驗失敗，已取消更新"
            return 1
        fi
        chmod 755 "$tmp"
        mv -f "$tmp" "$BIN_PATH"
        local new_ver
        new_ver="$(grep -m1 '^readonly VERSION=' "$BIN_PATH" | cut -d'"' -f2 || true)"
        msg_ok "更新成功! 當前版本: ${new_ver:-latest}"
        if service_is_running; then
            msg_info "正在重啟後台服務以套用新版本..."
            service_restart && msg_ok "後台服務已重啟"
        fi
        return 0
    else
        rm -f "$tmp" 2>/dev/null || true
        msg_err "下載失敗，請檢查網絡或倉庫地址: ${REPO_URL}"
        return 1
    fi
}

do_uninstall() {
    printf "\n%s警告: 即將卸載 Duck-Manager!%s\n" "$C_RED$C_BOLD" "$C_RESET"
    printf "確認卸載? [y/N]: "
    local confirm=""
    IFS= read -r confirm || return 0
    [[ ! "$confirm" =~ ^[yY]$ ]] && { msg_info "已取消卸載"; return 0; }

    local purge_data=0
    printf "是否同時清除所有規則配置、日誌與狀態文件? [y/N]: "
    local confirm_purge=""
    IFS= read -r confirm_purge || true
    [[ "$confirm_purge" =~ ^[yY]$ ]] && purge_data=1

    msg_info "正在停止後台同步服務..."
    service_stop

    if has_systemd && [[ -f "$SYSTEMD_UNIT" ]]; then
        systemctl disable "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_UNIT"
        systemctl daemon-reload 2>/dev/null || true
    fi
    remove_cron_watchdog

    if [[ "$IS_ROOT" -eq 1 && -L /usr/local/bin/duckdns ]]; then
        local link_target
        link_target="$(readlink /usr/local/bin/duckdns 2>/dev/null || true)"
        [[ "$link_target" == "$BIN_PATH" ]] && rm -f /usr/local/bin/duckdns
    fi

    if [[ "$purge_data" -eq 1 ]]; then
        rm -rf "$CONFIG_DIR" "$STATE_DIR" "$LOG_DIR" "$RUN_DIR" 2>/dev/null || true
        msg_ok "已清除所有規則配置與日誌"
    else
        rm -rf "$RUN_DIR" 2>/dev/null || true
        msg_info "已保留規則配置目錄: ${CONFIG_DIR}"
    fi

    rm -f "$BIN_PATH" 2>/dev/null || true
    msg_ok "Duck-Manager 已卸載完成"
    exit 0
}

# ==============================================================================
# 狀態面板渲染
# ==============================================================================
print_rules_table() {
    local -a ids=()
    local rid
    while IFS= read -r rid; do
        [[ -n "$rid" ]] && ids+=("$rid")
    done < <(list_rule_ids)

    if [[ "${#ids[@]}" -eq 0 ]]; then
        printf "  %s(暫無規則 — 請選擇 [1] 創建新的 DuckDNS 同步規則)%s\n" "$C_DIM" "$C_RESET"
        return 0
    fi

    printf "  %s#   規則域名                 狀態     間隔   模式   已同步 IP          最後更新%s\n" \
        "$C_BOLD" "$C_RESET"
    printf "  %s--------------------------------------------------------------------------------%s\n" "$C_DIM" "$C_RESET"

    local idx=0
    for rid in "${ids[@]}"; do
        idx=$(( idx + 1 ))
        load_rule_config "$rid" || continue
        load_rule_state "$rid"

        local dom_disp
        dom_disp="$(format_domains_display "$R_DOMAINS")"
        if [[ "${#dom_disp}" -gt 23 ]]; then
            dom_disp="${dom_disp:0:20}..."
        fi

        local status_color="$C_DIM" status_text="等待同步"
        if [[ "$R_PAUSED" == "true" ]]; then
            status_color="$C_YELLOW"
            status_text="已暫停  "
        else
            case "$S_STATUS" in
                OK)
                    status_color="$C_GREEN"
                    status_text="運行中  "
                    ;;
                RETRYING)
                    status_color="$C_YELLOW"
                    status_text="重試中  "
                    ;;
                KO_ERROR)
                    status_color="$C_RED"
                    status_text="認證失敗"
                    ;;
                *)
                    status_color="$C_CYAN"
                    status_text="等待同步"
                    ;;
            esac
        fi

        local intv_disp ipmode_disp ip_disp time_disp
        intv_disp="$(format_interval "$R_INTERVAL")"
        ipmode_disp="$(format_ip_mode_short "$R_IP_MODE")"

        if [[ -n "$S_LAST_IPV4" && -n "$S_LAST_IPV6" ]]; then
            ip_disp="${S_LAST_IPV4} +v6"
        elif [[ -n "$S_LAST_IPV4" ]]; then
            ip_disp="$S_LAST_IPV4"
        elif [[ -n "$S_LAST_IPV6" ]]; then
            ip_disp="${S_LAST_IPV6:0:17}"
        else
            ip_disp="-"
        fi
        if [[ "${#ip_disp}" -gt 18 ]]; then
            ip_disp="${ip_disp:0:15}..."
        fi

        if [[ -n "$S_LAST_SYNC_TIME" ]]; then
            time_disp="${S_LAST_SYNC_TIME#* }"
            [[ -n "$S_LAST_RESULT" ]] && time_disp="${time_disp} (${S_LAST_RESULT})"
        elif [[ "$S_CONSECUTIVE_FAILS" -gt 0 ]]; then
            time_disp="失敗 ${S_CONSECUTIVE_FAILS} 次"
        else
            time_disp="尚未同步"
        fi

        printf "  %-3s %-24s %s%s%s %-6s %s %-18s %s\n" \
            "$idx" "$dom_disp" "$status_color" "$status_text" "$C_RESET" \
            "$intv_disp" "$ipmode_disp" "$ip_disp" "$time_disp"
    done
}

print_dashboard_header() {
    load_global_config

    local total=0 running=0 paused=0 rid
    while IFS= read -r rid; do
        [[ -z "$rid" ]] && continue
        total=$(( total + 1 ))
        if load_rule_config "$rid"; then
            if [[ "$R_PAUSED" == "true" ]]; then
                paused=$(( paused + 1 ))
            else
                running=$(( running + 1 ))
            fi
        fi
    done < <(list_rule_ids)

    local svc_badge engine
    engine="$(service_engine_name)"
    if service_is_running; then
        svc_badge="${C_GREEN}運行中 (${engine})${C_RESET}"
    else
        svc_badge="${C_YELLOW}未啟動 (${engine})${C_RESET}"
    fi

    local retry_badge="${C_GREEN}開啟${C_RESET}"
    [[ "$DEFAULT_FAST_RETRY" != "true" ]] && retry_badge="${C_YELLOW}關閉${C_RESET}"

    printf "%s====================================================================================%s\n" "$C_CYAN" "$C_RESET"
    printf "  %sDuck-Manager v%s%s — Linux DuckDNS DDNS 菜單化管理工具\n" "$C_BOLD$C_WHITE" "$VERSION" "$C_RESET"
    printf "%s====================================================================================%s\n" "$C_CYAN" "$C_RESET"
    printf "  後台服務: %s  |  規則總數: %d (啟用: %d / 暫停: %d)\n" "$svc_badge" "$total" "$running" "$paused"
    printf "  默認間隔: %s%s%s  |  默認模式: %s%s%s  |  失敗快速重試: %s\n" \
        "$C_BOLD" "$(format_interval "$DEFAULT_INTERVAL")" "$C_RESET" \
        "$C_BOLD" "$(format_ip_mode_long "$DEFAULT_IP_MODE")" "$C_RESET" \
        "$retry_badge"
    if [[ "$IS_ROOT" -eq 0 && -z "${DUCK_MANAGER_HOME:-}" ]]; then
        printf "  %s當前為非 root 用戶模式，配置目錄: %s%s\n" "$C_YELLOW" "$CONFIG_DIR" "$C_RESET"
    fi
    printf "%s------------------------------------------------------------------------------------%s\n" "$C_DIM" "$C_RESET"
    print_rules_table
    printf "%s====================================================================================%s\n" "$C_CYAN" "$C_RESET"
}

# 輔助: 讓用戶選擇一條規則，結果輸出規則 ID
select_rule_interactive() {
    local prompt_title="${1:-請選擇規則編號}"
    local -a ids=()
    local rid
    while IFS= read -r rid; do
        [[ -n "$rid" ]] && ids+=("$rid")
    done < <(list_rule_ids)

    if [[ "${#ids[@]}" -eq 0 ]]; then
        msg_warn "當前沒有任何規則，請先創建規則"
        return 1
    fi

    printf "\n" >&2
    print_rules_table >&2
    printf "\n%s (1-%d，輸入 0 返回): " "$prompt_title" "${#ids[@]}" >&2
    local choice=""
    IFS= read -r choice || return 1
    choice="$(trim "$choice")"
    [[ -z "$choice" || "$choice" == "0" ]] && return 1
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#ids[@]} )); then
        printf '%s' "${ids[$((choice - 1))]}"
        return 0
    fi
    msg_err "無效的編號: ${choice}"
    return 1
}

# ==============================================================================
# 菜單功能 1: 創建新規則 (僅需粘貼域名與 Token，可選快速指定只同步 IPv4)
# ==============================================================================
menu_create_rule() {
    clear_screen
    printf "%s==================== 創建 DuckDNS 同步規則 ====================%s\n\n" "$C_CYAN" "$C_RESET"
    printf "  說明: 只需粘貼您的 DuckDNS 域名與 Token 即可完成創建。\n"
    printf "  支持格式: myhome / myhome.duckdns.org / https://myhome.duckdns.org\n"
    printf "  (同一 Token 下的多個域名可用逗號分隔；直接回車可取消)\n\n"

    local raw_domain="" domains=""
    while true; do
        printf "1. 請粘貼 DuckDNS 域名: "
        IFS= read -r raw_domain || return 0
        raw_domain="$(trim "$raw_domain")"
        [[ -z "$raw_domain" ]] && { msg_info "已取消創建"; pause_enter; return 0; }
        if domains="$(normalize_domains "$raw_domain")"; then
            msg_ok "識別域名: $(format_domains_display "$domains")"
            break
        else
            msg_err "域名格式無效，請輸入正確的 DuckDNS 子域名 (僅支持字母、數字與連字符)"
        fi
    done

    local raw_token="" token=""
    while true; do
        printf "\n2. 請粘貼 DuckDNS Token: "
        IFS= read -r raw_token || return 0
        raw_token="$(trim "$raw_token")"
        [[ -z "$raw_token" ]] && { msg_info "已取消創建"; pause_enter; return 0; }
        if token="$(sanitize_token "$raw_token")"; then
            if ! is_uuid_token "$token"; then
                msg_warn "此 Token 與常見的 UUID 格式 (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx) 不同"
                printf "   仍要使用此 Token 繼續嗎? [y/N]: "
                local cont=""
                IFS= read -r cont || return 0
                [[ "$cont" =~ ^[yY]$ ]] || continue
            fi
            break
        else
            msg_err "Token 包含非法字符，請重新粘貼"
        fi
    done

    # 可選 IP 同步模式 (直接回車即用默認，輸入 4/2 即可一鍵選擇只同步 IPv4)
    local ip_mode="$DEFAULT_IP_MODE"
    printf "\n3. IP 同步模式 [回車默認: %s | 1=自動雙棧 | 2/4=只同步IPv4 | 3/6=只同步IPv6]: " \
        "$(format_ip_mode_long "$DEFAULT_IP_MODE")"
    local mode_in=""
    IFS= read -r mode_in || true
    mode_in="$(printf '%s' "$(trim "$mode_in")" | tr '[:upper:]' '[:lower:]')"
    case "$mode_in" in
        "") ;;
        1|auto|dual) ip_mode="auto" ;;
        2|4|ipv4|v4) ip_mode="ipv4" ;;
        3|6|ipv6|v6) ip_mode="ipv6" ;;
        *) msg_warn "未識別選項，已使用默認模式: $(format_ip_mode_long "$DEFAULT_IP_MODE")" ;;
    esac

    local rule_id
    rule_id="$(make_rule_id "$domains")"
    if rule_exists "$rule_id"; then
        printf "\n"
        msg_warn "規則 \"${rule_id}\" 已存在!"
        printf "是否覆蓋更新該規則? [Y/n]: "
        local ov=""
        IFS= read -r ov || return 0
        if [[ "$ov" =~ ^[nN]$ ]]; then
            msg_info "已取消創建"
            pause_enter
            return 0
        fi
    fi

    save_rule_config "$rule_id" "$domains" "$token" "$DEFAULT_INTERVAL" "false" "$ip_mode" "$DEFAULT_FAST_RETRY" "$DEFAULT_HEARTBEAT"
    printf "\n"
    msg_ok "規則已保存: ${rule_id}"
    printf "  - 同步域名: %s\n" "$(format_domains_display "$domains")"
    printf "  - 輪詢間隔: %s (智能變化檢測 + 失敗快速重試已默認開啟)\n" "$(format_interval "$DEFAULT_INTERVAL")"
    printf "  - IP 模式 : %s\n" "$(format_ip_mode_long "$ip_mode")"
    printf "  - 同步腳本: %s\n\n" "$(rule_script_path "$rule_id")"

    msg_info "正在執行首次 IP 同步測試..."
    if sync_rule_with_retry "$rule_id" 1 1; then
        msg_ok "首次同步驗證成功!"
    else
        msg_warn "首次同步暫未成功，後台服務仍會自動快速重試；若提示 KO 請檢查域名與 Token"
    fi

    msg_info "正在啟動/重載後台自動同步服務..."
    service_reload_or_start
    if service_is_running; then
        msg_ok "後台守護進程已就緒，規則已開始自動輪詢!"
    else
        msg_warn "後台守護進程啟動異常，請查看選項 [8] 中的守護進程日誌"
    fi

    pause_enter
}

# ==============================================================================
# 菜單功能 2: 管理現有規則 (詳情、編輯、手動同步、暫停、切換IPv4、日誌、刪除)
# ==============================================================================
menu_manage_single_rule() {
    local rule_id="$1"
    while true; do
        rule_exists "$rule_id" || return 0
        load_rule_config "$rule_id" || return 0
        load_rule_state "$rule_id"

        clear_screen
        printf "%s==================== 規則詳情與管理: %s ====================%s\n" "$C_CYAN" "$rule_id" "$C_RESET"
        printf "  同步域名     : %s%s%s\n" "$C_BOLD" "$(format_domains_display "$R_DOMAINS")" "$C_RESET"
        printf "  Token        : %s\n" "$(mask_token "$R_TOKEN")"
        if [[ "$R_PAUSED" == "true" ]]; then
            printf "  運行狀態     : %s已暫停%s\n" "$C_YELLOW" "$C_RESET"
        else
            printf "  運行狀態     : %s啟用中 (%s)%s\n" "$C_GREEN" "$S_STATUS" "$C_RESET"
        fi
        printf "  輪詢間隔     : %s (未變保活: %s)\n" "$(format_interval "$R_INTERVAL")" "$(format_interval "$R_HEARTBEAT")"
        printf "  IP 同步模式  : %s%s%s\n" "$C_BOLD" "$(format_ip_mode_long "$R_IP_MODE")" "$C_RESET"
        printf "  失敗快速重試 : %s\n" "$( [[ "$R_FAST_RETRY" == "true" ]] && printf '%s開啟 (默認)%s' "$C_GREEN" "$C_RESET" || printf '%s關閉%s' "$C_YELLOW" "$C_RESET" )"
        printf "  已同步 IPv4  : %s\n" "${S_LAST_IPV4:-無}"
        printf "  已同步 IPv6  : %s\n" "${S_LAST_IPV6:-無}"
        printf "  最後成功同步 : %s %s\n" "${S_LAST_SYNC_TIME:-尚未同步}" "${S_LAST_RESULT:+(${S_LAST_RESULT})}"
        printf "  最後狀態檢測 : %s\n" "${S_LAST_CHECK_TIME:-無}"
        if [[ "$S_CONSECUTIVE_FAILS" -gt 0 || -n "$S_LAST_ERROR" ]]; then
            printf "  最近異常     : %s連續失敗 %s 次 — %s%s\n" "$C_RED" "$S_CONSECUTIVE_FAILS" "${S_LAST_ERROR:-未知}" "$C_RESET"
        fi
        printf "  獨立腳本路徑 : %s\n" "$(rule_script_path "$rule_id")"
        printf "%s----------------------------------------------------------------------%s\n" "$C_DIM" "$C_RESET"
        printf "  [1] 立即強制同步一次\n"
        if [[ "$R_PAUSED" == "true" ]]; then
            printf "  [2] 恢復此規則\n"
        else
            printf "  [2] 暫停此規則\n"
        fi
        printf "  [3] 修改輪詢間隔 (當前: %s)\n" "$(format_interval "$R_INTERVAL")"
        printf "  [4] 切換 IP 同步模式 (自動雙棧 / 只同步 IPv4 / 只同步 IPv6)\n"
        printf "  [5] 修改域名\n"
        printf "  [6] 修改 Token\n"
        printf "  [7] 開關失敗快速重試 (當前: %s)\n" "$( [[ "$R_FAST_RETRY" == "true" ]] && echo "開啟" || echo "關閉" )"
        printf "  [8] 查看此規則日誌\n"
        printf "  [9] 刪除此規則\n"
        printf "  [0] 返回上級菜單\n"
        printf "%s----------------------------------------------------------------------%s\n" "$C_DIM" "$C_RESET"
        printf "請選擇操作 [0-9]: "

        local ch=""
        IFS= read -r ch || return 0
        ch="$(trim "$ch")"
        case "$ch" in
            1)
                printf "\n"
                msg_info "正在強制同步 ${rule_id}..."
                sync_rule_with_retry "$rule_id" 1 1 || true
                pause_enter
                ;;
            2)
                local new_paused="true"
                [[ "$R_PAUSED" == "true" ]] && new_paused="false"
                save_rule_config "$rule_id" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$new_paused" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                if [[ "$new_paused" == "true" ]]; then
                    save_rule_state "$rule_id" "PAUSED" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$S_LAST_CHECK_TIME" "$S_LAST_RESULT" "0" ""
                    msg_ok "已暫停規則: ${rule_id}"
                else
                    msg_ok "已恢復規則: ${rule_id}"
                fi
                service_reload_or_start
                pause_enter
                ;;
            3)
                printf "\n請輸入新的輪詢間隔 (最低 5 秒，支持 5 / 10s / 1m 等，回車取消): "
                local in_intv="" secs=""
                IFS= read -r in_intv || continue
                in_intv="$(trim "$in_intv")"
                [[ -z "$in_intv" ]] && continue
                if secs="$(parse_interval "$in_intv")" && [[ "$secs" -ge 5 ]]; then
                    save_rule_config "$rule_id" "$R_DOMAINS" "$R_TOKEN" "$secs" "$R_PAUSED" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                    service_reload_or_start
                    msg_ok "輪詢間隔已更新為: $(format_interval "$secs")"
                else
                    msg_err "無效間隔，請輸入大於等於 5 秒的數值"
                fi
                pause_enter
                ;;
            4)
                printf "\n選擇此規則的 IP 同步模式:\n"
                printf "  [1] 自動雙棧 (IPv4 + IPv6)\n"
                printf "  [2] 只同步 IPv4 (跳過 IPv6 並清空雲端 AAAA 記錄)\n"
                printf "  [3] 只同步 IPv6\n"
                printf "請選擇 [1-3，回車取消]: "
                local m="" new_mode=""
                IFS= read -r m || continue
                case "$(trim "$m")" in
                    1) new_mode="auto" ;;
                    2|4) new_mode="ipv4" ;;
                    3|6) new_mode="ipv6" ;;
                    "") continue ;;
                    *) msg_err "無效選項"; pause_enter; continue ;;
                esac
                save_rule_config "$rule_id" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$new_mode" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                msg_ok "已切換為: $(format_ip_mode_long "$new_mode")"
                if [[ "$R_PAUSED" != "true" ]]; then
                    msg_info "正在按新模式立即同步一次..."
                    sync_rule_with_retry "$rule_id" 1 1 || true
                fi
                service_reload_or_start
                pause_enter
                ;;
            5)
                printf "\n請粘貼新的 DuckDNS 域名 (回車取消): "
                local raw_d="" norm_d=""
                IFS= read -r raw_d || continue
                raw_d="$(trim "$raw_d")"
                [[ -z "$raw_d" ]] && continue
                if norm_d="$(normalize_domains "$raw_d")"; then
                    save_rule_config "$rule_id" "$norm_d" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                    service_reload_or_start
                    msg_ok "域名已更新為: $(format_domains_display "$norm_d")"
                    if [[ "$R_PAUSED" != "true" ]]; then
                        sync_rule_with_retry "$rule_id" 1 1 || true
                    fi
                else
                    msg_err "域名格式無效"
                fi
                pause_enter
                ;;
            6)
                printf "\n請粘貼新的 DuckDNS Token (回車取消): "
                local raw_t="" clean_t=""
                IFS= read -r raw_t || continue
                raw_t="$(trim "$raw_t")"
                [[ -z "$raw_t" ]] && continue
                if clean_t="$(sanitize_token "$raw_t")"; then
                    save_rule_config "$rule_id" "$R_DOMAINS" "$clean_t" "$R_INTERVAL" "$R_PAUSED" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                    service_reload_or_start
                    msg_ok "Token 已更新"
                    if [[ "$R_PAUSED" != "true" ]]; then
                        sync_rule_with_retry "$rule_id" 1 1 || true
                    fi
                else
                    msg_err "Token 格式無效"
                fi
                pause_enter
                ;;
            7)
                local new_retry="true"
                [[ "$R_FAST_RETRY" == "true" ]] && new_retry="false"
                save_rule_config "$rule_id" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$R_IP_MODE" "$new_retry" "$R_HEARTBEAT" "$R_CREATED_AT"
                service_reload_or_start
                msg_ok "失敗快速重試已$( [[ "$new_retry" == "true" ]] && echo "開啟" || echo "關閉" )"
                pause_enter
                ;;
            8)
                local lf
                lf="$(rule_log_path "$rule_id")"
                printf "\n%s--- 最近 40 行日誌 (%s) ---%s\n" "$C_CYAN" "$lf" "$C_RESET"
                if [[ -f "$lf" ]]; then
                    tail -n 40 "$lf"
                else
                    printf "(暫無日誌記錄)\n"
                fi
                printf "\n是否實時追蹤日誌 (Ctrl+C 退出)? [y/N]: "
                local follow=""
                IFS= read -r follow || continue
                if [[ "$follow" =~ ^[yY]$ && -f "$lf" ]]; then
                    trap ':' INT
                    tail -f "$lf" || true
                    trap - INT
                fi
                ;;
            9)
                delete_single_rule_interactive "$rule_id" && return 0
                ;;
            0)
                return 0
                ;;
        esac
    done
}

menu_manage_rules() {
    local rid
    if rid="$(select_rule_interactive "請輸入要管理的規則編號")"; then
        menu_manage_single_rule "$rid"
    else
        pause_enter
    fi
}

# ==============================================================================
# 菜單功能 3: 暫停 / 恢復規則 (單條或全部一鍵)
# ==============================================================================
menu_pause_resume() {
    while true; do
        clear_screen
        printf "%s==================== 暫停 / 恢復規則 ====================%s\n\n" "$C_CYAN" "$C_RESET"
        local -a ids=()
        local rid
        while IFS= read -r rid; do
            [[ -n "$rid" ]] && ids+=("$rid")
        done < <(list_rule_ids)

        if [[ "${#ids[@]}" -eq 0 ]]; then
            msg_warn "當前沒有任何規則"
            pause_enter
            return 0
        fi

        print_rules_table
        printf "\n  輸入規則編號 [1-%d] : 切換該規則 暫停 / 恢復\n" "${#ids[@]}"
        printf "  輸入 [a]           : 一鍵暫停全部規則\n"
        printf "  輸入 [r]           : 一鍵恢復全部規則\n"
        printf "  輸入 [0]           : 返回主菜單\n"
        printf "\n請選擇: "

        local ch=""
        IFS= read -r ch || return 0
        ch="$(printf '%s' "$(trim "$ch")" | tr '[:upper:]' '[:lower:]')"

        case "$ch" in
            0|"") return 0 ;;
            a)
                for rid in "${ids[@]}"; do
                    load_rule_config "$rid" || continue
                    load_rule_state "$rid"
                    save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "true" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                    save_rule_state "$rid" "PAUSED" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$S_LAST_CHECK_TIME" "$S_LAST_RESULT" "0" ""
                done
                service_reload_or_start
                msg_ok "已暫停全部 ${#ids[@]} 條規則"
                pause_enter
                ;;
            r)
                for rid in "${ids[@]}"; do
                    load_rule_config "$rid" || continue
                    save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "false" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                done
                service_reload_or_start
                msg_ok "已恢復全部 ${#ids[@]} 條規則，後台將自動同步"
                pause_enter
                ;;
            *)
                if [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#ids[@]} )); then
                    rid="${ids[$((ch - 1))]}"
                    load_rule_config "$rid" || continue
                    load_rule_state "$rid"
                    if [[ "$R_PAUSED" == "true" ]]; then
                        save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "false" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                        msg_ok "已恢復規則: ${rid}"
                    else
                        save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "true" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                        save_rule_state "$rid" "PAUSED" "$S_LAST_IPV4" "$S_LAST_IPV6" "$S_LAST_SYNC_EPOCH" "$S_LAST_SYNC_TIME" "$S_LAST_CHECK_TIME" "$S_LAST_RESULT" "0" ""
                        msg_ok "已暫停規則: ${rid}"
                    fi
                    service_reload_or_start
                    pause_enter
                else
                    msg_err "無效輸入"
                    pause_enter
                fi
                ;;
        esac
    done
}

# ==============================================================================
# 菜單功能 4: 設置輪詢間隔 (默認 10 秒，最低 5 秒)
# ==============================================================================
menu_set_interval() {
    while true; do
        load_global_config
        clear_screen
        printf "%s==================== 設置輪詢間隔 ====================%s\n\n" "$C_CYAN" "$C_RESET"
        printf "  當前全局默認輪詢間隔 : %s%s%s (推薦: 5s ~ 15s，默認 10s)\n" "$C_BOLD" "$(format_interval "$DEFAULT_INTERVAL")" "$C_RESET"
        printf "  未變化時保活確認間隔 : %s%s%s\n" "$C_BOLD" "$(format_interval "$DEFAULT_HEARTBEAT")" "$C_RESET"
        printf "  %s說明: 引擎每 N 秒檢測一次公網 IP，一旦變化立即推送至 DuckDNS；%s\n" "$C_DIM" "$C_RESET"
        printf "  %s      IP 未變化時每 %s 保活確認一次，兼顧極速響應與防限流。%s\n\n" "$C_DIM" "$(format_interval "$DEFAULT_HEARTBEAT")" "$C_RESET"

        print_rules_table
        printf "\n  [1] 修改全局默認輪詢間隔 (可一鍵應用到所有現有規則)\n"
        printf "  [2] 修改指定規則的輪詢間隔\n"
        printf "  [3] 修改未變化時保活確認間隔 (輸入 0 表示每次輪詢強制直連 DuckDNS)\n"
        printf "  [0] 返回主菜單\n"
        printf "\n請選擇 [0-3]: "

        local ch=""
        IFS= read -r ch || return 0
        case "$(trim "$ch")" in
            1)
                printf "\n請輸入新的輪詢間隔 (最低 5 秒，支持 5 / 10s / 30s / 1m 等，回車取消): "
                local raw="" secs=""
                IFS= read -r raw || continue
                raw="$(trim "$raw")"
                [[ -z "$raw" ]] && continue
                if secs="$(parse_interval "$raw")" && [[ "$secs" -ge 5 ]]; then
                    DEFAULT_INTERVAL="$secs"
                    save_global_config
                    msg_ok "全局默認輪詢間隔已設為: $(format_interval "$secs")"

                    local -a ids=()
                    local rid
                    while IFS= read -r rid; do [[ -n "$rid" ]] && ids+=("$rid"); done < <(list_rule_ids)
                    if [[ "${#ids[@]}" -gt 0 ]]; then
                        printf "是否同步更新所有現有 %d 條規則的間隔為 %s? [Y/n]: " "${#ids[@]}" "$(format_interval "$secs")"
                        local apply_all=""
                        IFS= read -r apply_all || true
                        if [[ ! "$apply_all" =~ ^[nN]$ ]]; then
                            for rid in "${ids[@]}"; do
                                load_rule_config "$rid" || continue
                                save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$secs" "$R_PAUSED" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                            done
                            service_reload_or_start
                            msg_ok "已將全部規則輪詢間隔更新為 $(format_interval "$secs")"
                        fi
                    fi
                else
                    msg_err "格式無效或小於 5 秒，請輸入 >= 5 秒的數值"
                fi
                pause_enter
                ;;
            2)
                local rid=""
                if rid="$(select_rule_interactive "請選擇要修改間隔的規則")"; then
                    load_rule_config "$rid" || continue
                    printf "\n當前規則 %s 間隔為 %s，請輸入新間隔 (>=5秒，如 5 / 10s / 1m): " "$rid" "$(format_interval "$R_INTERVAL")"
                    local raw="" secs=""
                    IFS= read -r raw || continue
                    raw="$(trim "$raw")"
                    [[ -z "$raw" ]] && continue
                    if secs="$(parse_interval "$raw")" && [[ "$secs" -ge 5 ]]; then
                        save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$secs" "$R_PAUSED" "$R_IP_MODE" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                        service_reload_or_start
                        msg_ok "規則 ${rid} 輪詢間隔已更新為: $(format_interval "$secs")"
                    else
                        msg_err "無效間隔 (最低 5 秒)"
                    fi
                fi
                pause_enter
                ;;
            3)
                printf "\n請輸入未變化時保活確認間隔 (默認 300s / 5m，輸入 0 表示每次輪詢強制推送): "
                local raw="" secs=""
                IFS= read -r raw || continue
                raw="$(trim "$raw")"
                [[ -z "$raw" ]] && continue
                if secs="$(parse_interval "$raw")"; then
                    DEFAULT_HEARTBEAT="$secs"
                    save_global_config
                    local rid
                    while IFS= read -r rid; do
                        [[ -z "$rid" ]] && continue
                        load_rule_config "$rid" || continue
                        save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$R_IP_MODE" "$R_FAST_RETRY" "$secs" "$R_CREATED_AT"
                    done < <(list_rule_ids)
                    service_reload_or_start
                    msg_ok "保活確認間隔已更新為: $(format_interval "$secs")"
                else
                    msg_err "無效時間格式"
                fi
                pause_enter
                ;;
            0|"") return 0 ;;
        esac
    done
}

# ==============================================================================
# 菜單功能 5: 設置 IP 同步模式 (支持一鍵切換 只同步 IPv4 / 自動雙棧 / 只同步 IPv6)
# ==============================================================================
menu_set_ip_mode() {
    while true; do
        load_global_config
        clear_screen
        printf "%s==================== 設置 IP 同步模式 ====================%s\n\n" "$C_CYAN" "$C_RESET"
        printf "  當前全局默認模式 : %s%s%s\n" "$C_BOLD" "$(format_ip_mode_long "$DEFAULT_IP_MODE")" "$C_RESET"
        printf "  %s說明: 選擇「只同步 IPv4」時，腳本將跳過 IPv6 檢測並清空雲端殘留的 AAAA 記錄。%s\n\n" "$C_DIM" "$C_RESET"

        print_rules_table
        printf "\n  [1] 一鍵設為「只同步 IPv4」(全局默認 + 應用到所有現有規則)\n"
        printf "  [2] 一鍵設為「自動雙棧 IPv4+IPv6」(全局默認 + 應用到所有現有規則)\n"
        printf "  [3] 一鍵設為「只同步 IPv6」(全局默認 + 應用到所有現有規則)\n"
        printf "  [4] 僅修改全局默認模式 (不影響現有規則)\n"
        printf "  [5] 修改單條規則的 IP 同步模式\n"
        printf "  [0] 返回主菜單\n"
        printf "\n請選擇 [0-5]: "

        local ch=""
        IFS= read -r ch || return 0
        case "$(trim "$ch")" in
            1|2|3)
                local target_mode="ipv4"
                [[ "$ch" == "2" ]] && target_mode="auto"
                [[ "$ch" == "3" ]] && target_mode="ipv6"
                DEFAULT_IP_MODE="$target_mode"
                save_global_config
                local count=0 rid
                while IFS= read -r rid; do
                    [[ -z "$rid" ]] && continue
                    load_rule_config "$rid" || continue
                    save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$target_mode" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                    count=$(( count + 1 ))
                done < <(list_rule_ids)
                msg_ok "已將全局默認及現有 ${count} 條規則設為: $(format_ip_mode_long "$target_mode")"
                if [[ "$count" -gt 0 ]]; then
                    service_reload_or_start
                    msg_info "已通知後台服務按新模式重新同步"
                fi
                pause_enter
                ;;
            4)
                printf "\n選擇全局默認模式 [1=自動雙棧 / 2=只同步IPv4 / 3=只同步IPv6]: "
                local m=""
                IFS= read -r m || continue
                case "$(trim "$m")" in
                    1) DEFAULT_IP_MODE="auto" ;;
                    2|4) DEFAULT_IP_MODE="ipv4" ;;
                    3|6) DEFAULT_IP_MODE="ipv6" ;;
                    *) msg_err "無效選擇"; pause_enter; continue ;;
                esac
                save_global_config
                msg_ok "全局默認模式已設為: $(format_ip_mode_long "$DEFAULT_IP_MODE")"
                pause_enter
                ;;
            5)
                local rid=""
                if rid="$(select_rule_interactive "請選擇要修改 IP 模式的規則")"; then
                    load_rule_config "$rid" || continue
                    printf "\n規則 %s 當前模式: %s\n" "$rid" "$(format_ip_mode_long "$R_IP_MODE")"
                    printf "選擇新模式 [1=自動雙棧 / 2=只同步IPv4 / 3=只同步IPv6]: "
                    local m="" new_mode=""
                    IFS= read -r m || continue
                    case "$(trim "$m")" in
                        1) new_mode="auto" ;;
                        2|4) new_mode="ipv4" ;;
                        3|6) new_mode="ipv6" ;;
                        *) msg_err "無效選擇"; pause_enter; continue ;;
                    esac
                    save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$new_mode" "$R_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                    msg_ok "規則 ${rid} 已切換為: $(format_ip_mode_long "$new_mode")"
                    if [[ "$R_PAUSED" != "true" ]]; then
                        msg_info "正在按新模式立即同步..."
                        sync_rule_with_retry "$rid" 1 1 || true
                    fi
                    service_reload_or_start
                fi
                pause_enter
                ;;
            0|"") return 0 ;;
        esac
    done
}

# ==============================================================================
# 菜單功能 6: 清除規則 (單條刪除或一鍵清除全部規則)
# ==============================================================================
delete_single_rule_interactive() {
    local rule_id="$1"
    load_rule_config "$rule_id" || return 1

    printf "\n確認刪除規則 %s%s%s (%s)? [y/N]: " "$C_RED" "$rule_id" "$C_RESET" "$(format_domains_display "$R_DOMAINS")"
    local confirm=""
    IFS= read -r confirm || return 1
    [[ ! "$confirm" =~ ^[yY]$ ]] && { msg_info "已取消刪除"; pause_enter; return 1; }

    printf "是否同時通知 DuckDNS 清空雲端 IP 解析記錄 (clear=true)? [y/N]: "
    local clear_remote=""
    IFS= read -r clear_remote || true
    if [[ "$clear_remote" =~ ^[yY]$ ]]; then
        msg_info "正在清除 DuckDNS 雲端記錄..."
        if clear_duckdns_remote_record "$R_DOMAINS" "$R_TOKEN"; then
            msg_ok "已清空雲端解析記錄"
        else
            msg_warn "清空雲端解析記錄失敗 (仍將刪除本地規則)"
        fi
    fi

    rm -f "$(rule_conf_path "$rule_id")" \
          "$(rule_state_path "$rule_id")" \
          "$(rule_log_path "$rule_id")" \
          "$(rule_script_path "$rule_id")" 2>/dev/null || true

    service_reload_or_start
    msg_ok "已徹底清除規則: ${rule_id}"
    pause_enter
    return 0
}

menu_clear_rules() {
    while true; do
        clear_screen
        printf "%s==================== 清除規則 ====================%s\n\n" "$C_CYAN" "$C_RESET"
        local -a ids=()
        local rid
        while IFS= read -r rid; do
            [[ -n "$rid" ]] && ids+=("$rid")
        done < <(list_rule_ids)

        if [[ "${#ids[@]}" -eq 0 ]]; then
            msg_warn "當前沒有任何規則可清除"
            pause_enter
            return 0
        fi

        print_rules_table
        printf "\n  輸入規則編號 [1-%d] : 刪除指定規則\n" "${#ids[@]}"
        printf "  輸入 [all]         : %s一鍵清除全部規則%s\n" "$C_RED" "$C_RESET"
        printf "  輸入 [0]           : 返回主菜單\n"
        printf "\n請選擇: "

        local ch=""
        IFS= read -r ch || return 0
        ch="$(printf '%s' "$(trim "$ch")" | tr '[:upper:]' '[:lower:]')"

        case "$ch" in
            0|"") return 0 ;;
            all)
                printf "\n%s警告: 即將清除全部 %d 條規則 (配置、狀態、腳本、日誌)!%s\n" "$C_RED$C_BOLD" "${#ids[@]}" "$C_RESET"
                printf "請輸入 YES 確認清除全部規則: "
                local confirm=""
                IFS= read -r confirm || continue
                if [[ "$confirm" != "YES" ]]; then
                    msg_info "已取消清除"
                    pause_enter
                    continue
                fi

                printf "是否同時通知 DuckDNS 清空所有規則的雲端 IP 記錄 (clear=true)? [y/N]: "
                local clear_remote=""
                IFS= read -r clear_remote || true
                if [[ "$clear_remote" =~ ^[yY]$ ]]; then
                    for rid in "${ids[@]}"; do
                        if load_rule_config "$rid"; then
                            if clear_duckdns_remote_record "$R_DOMAINS" "$R_TOKEN"; then
                                msg_ok "已清空雲端記錄: ${rid}"
                            else
                                msg_warn "清空雲端記錄失敗: ${rid}"
                            fi
                        fi
                    done
                fi

                rm -f "${RULES_DIR}"/*.conf "${STATE_DIR}"/*.state "${SCRIPTS_DIR}"/*.sh 2>/dev/null || true
                for rid in "${ids[@]}"; do
                    rm -f "$(rule_log_path "$rid")" 2>/dev/null || true
                done
                service_reload_or_start
                msg_ok "已一鍵清除全部 ${#ids[@]} 條規則!"
                pause_enter
                return 0
                ;;
            *)
                if [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#ids[@]} )); then
                    delete_single_rule_interactive "${ids[$((ch - 1))]}" || true
                else
                    msg_err "無效輸入"
                    pause_enter
                fi
                ;;
        esac
    done
}

# ==============================================================================
# 菜單功能 7: 立即同步全部規則
# ==============================================================================
sync_all_rules() {
    local force="${1:-1}"
    local verbose_out="${2:-1}"
    local count=0 ok=0 fail=0 skipped=0 rid

    while IFS= read -r rid; do
        [[ -z "$rid" ]] && continue
        load_rule_config "$rid" || continue
        count=$(( count + 1 ))
        if [[ "$R_PAUSED" == "true" ]]; then
            skipped=$(( skipped + 1 ))
            [[ "$verbose_out" -eq 1 ]] && msg_warn "跳過已暫停規則: ${rid}"
            continue
        fi
        if sync_rule_with_retry "$rid" "$force" "$verbose_out"; then
            ok=$(( ok + 1 ))
        else
            fail=$(( fail + 1 ))
        fi
    done < <(list_rule_ids)

    if [[ "$verbose_out" -eq 1 ]]; then
        printf "\n"
        if [[ "$count" -eq 0 ]]; then
            msg_warn "當前沒有任何規則"
        else
            msg_info "同步完成 — 成功: ${ok}, 失敗: ${fail}, 暫停跳過: ${skipped}"
        fi
    fi
    [[ "$fail" -eq 0 ]]
}

# ==============================================================================
# 菜單功能 8: 查看運行日誌 & 服務狀態
# ==============================================================================
menu_logs_and_status() {
    while true; do
        clear_screen
        printf "%s==================== 運行日誌 & 服務狀態 ====================%s\n\n" "$C_CYAN" "$C_RESET"

        if service_is_running; then
            local pid=""
            pid="$(get_daemon_pid || true)"
            printf "  服務狀態 : %s運行中%s (引擎: %s, PID: %s)\n" "$C_GREEN" "$C_RESET" "$(service_engine_name)" "${pid:-systemd}"
        else
            printf "  服務狀態 : %s未運行%s (引擎: %s)\n" "$C_RED" "$C_RESET" "$(service_engine_name)"
        fi
        printf "  守護日誌 : %s\n" "$DAEMON_LOG"
        printf "  配置目錄 : %s\n\n" "$CONFIG_DIR"

        printf "  [1] 查看守護進程日誌 (最近 40 行)\n"
        printf "  [2] 實時追蹤守護進程日誌 (Ctrl+C 返回)\n"
        printf "  [3] 查看指定規則的同步日誌\n"
        printf "  [4] 重啟後台同步服務\n"
        printf "  [5] 啟動 / 停止後台服務\n"
        printf "  [0] 返回主菜單\n"
        printf "\n請選擇 [0-5]: "

        local ch=""
        IFS= read -r ch || return 0
        case "$(trim "$ch")" in
            1)
                printf "\n%s--- 守護進程最近日誌 ---%s\n" "$C_CYAN" "$C_RESET"
                if [[ -f "$DAEMON_LOG" ]]; then
                    tail -n 40 "$DAEMON_LOG"
                else
                    printf "(暫無日誌)\n"
                fi
                pause_enter
                ;;
            2)
                if [[ -f "$DAEMON_LOG" ]]; then
                    printf "\n%s正在實時追蹤日誌，按 Ctrl+C 返回...%s\n" "$C_DIM" "$C_RESET"
                    trap ':' INT
                    tail -f "$DAEMON_LOG" || true
                    trap - INT
                else
                    msg_warn "暫無日誌文件"
                    pause_enter
                fi
                ;;
            3)
                local rid=""
                if rid="$(select_rule_interactive "請選擇要查看日誌的規則")"; then
                    local lf
                    lf="$(rule_log_path "$rid")"
                    printf "\n%s--- 規則 %s 最近 40 行日誌 ---%s\n" "$C_CYAN" "$rid" "$C_RESET"
                    if [[ -f "$lf" ]]; then
                        tail -n 40 "$lf"
                    else
                        printf "(暫無日誌)\n"
                    fi
                fi
                pause_enter
                ;;
            4)
                msg_info "正在重啟後台同步服務..."
                if service_restart; then
                    msg_ok "服務重啟成功"
                else
                    msg_err "服務重啟失敗"
                fi
                pause_enter
                ;;
            5)
                if service_is_running; then
                    msg_info "正在停止後台同步服務..."
                    service_stop
                    msg_ok "服務已停止"
                else
                    msg_info "正在啟動後台同步服務..."
                    if service_start; then
                        msg_ok "服務已啟動"
                    else
                        msg_err "服務啟動失敗"
                    fi
                fi
                pause_enter
                ;;
            0|"") return 0 ;;
        esac
    done
}

# ==============================================================================
# 菜單功能 9: 掃描並導入系統現有 DuckDNS 腳本/定時任務
# ==============================================================================
menu_import_existing() {
    clear_screen
    printf "%s==================== 掃描並導入現有 DuckDNS 規則 ====================%s\n\n" "$C_CYAN" "$C_RESET"
    msg_info "正在掃描系統 crontab 及常見目錄中的 DuckDNS 配置..."

    local -a scan_files=()
    local -a found_domains=()
    local -a found_tokens=()
    local -a found_sources=()
    local -A seen_pairs=()

    # 收集候選腳本與 cron 文件
    local f
    shopt -s nullglob
    for f in /etc/crontab /etc/cron.d/* /root/duckdns/*.sh /home/*/duckdns/*.sh /opt/duckdns/*.sh "${HOME}/duckdns/"*.sh; do
        [[ -r "$f" && -f "$f" ]] && scan_files+=("$f")
    done
    shopt -u nullglob

    # 讀取 crontab 並追蹤其中引用的 .sh 腳本
    local cron_tmp="${RUN_DIR}/cron_scan.$$"
    crontab -l 2>/dev/null > "$cron_tmp" || true
    if [[ -s "$cron_tmp" ]]; then
        scan_files+=("$cron_tmp")
        local ref_script
        while IFS= read -r ref_script; do
            ref_script="${ref_script/#\~/$HOME}"
            [[ -r "$ref_script" && -f "$ref_script" ]] && scan_files+=("$ref_script")
        done < <(grep -oiE '(/[^[:space:]"'"'"']+\.sh|~[^[:space:]"'"'"']+\.sh)' "$cron_tmp" 2>/dev/null | sort -u || true)
    fi

    local url_line dom tok norm_dom clean_tok key src_label
    for f in "${scan_files[@]}"; do
        [[ -r "$f" ]] || continue
        while IFS= read -r url_line; do
            dom="$(printf '%s' "$url_line" | sed -nE 's/.*[?&]domains=([^&"'"'"'[:space:]]+).*/\1/p')"
            tok="$(printf '%s' "$url_line" | sed -nE 's/.*[?&]token=([^&"'"'"'[:space:]]+).*/\1/p')"
            [[ -z "$dom" || -z "$tok" ]] && continue
            norm_dom="$(normalize_domains "$dom" 2>/dev/null || true)"
            clean_tok="$(sanitize_token "$tok" 2>/dev/null || true)"
            [[ -z "$norm_dom" || -z "$clean_tok" ]] && continue
            key="${norm_dom}|${clean_tok}"
            if [[ -z "${seen_pairs[$key]:-}" ]]; then
                seen_pairs["$key"]=1
                found_domains+=("$norm_dom")
                found_tokens+=("$clean_tok")
                src_label="$f"
                [[ "$f" == "$cron_tmp" ]] && src_label="crontab"
                found_sources+=("$src_label")
            fi
        done < <(grep -i "duckdns.org/update" "$f" 2>/dev/null || true)
    done
    rm -f "$cron_tmp" 2>/dev/null || true

    if [[ "${#found_domains[@]}" -eq 0 ]]; then
        msg_warn "未在系統常見位置及 crontab 中掃描到現有 DuckDNS 規則"
        printf "\n提示: 若您的舊腳本在其他路徑，可直接通過主菜單 [1] 粘貼域名與 Token 創建。\n"
        pause_enter
        return 0
    fi

    printf "\n共掃描到 %d 條現有 DuckDNS 規則:\n\n" "${#found_domains[@]}"
    local i
    for (( i=0; i<${#found_domains[@]}; i++ )); do
        printf "  [%d] 域名: %-26s  Token: %-22s  來源: %s\n" \
            "$((i + 1))" "$(format_domains_display "${found_domains[$i]}")" \
            "$(mask_token "${found_tokens[$i]}")" "${found_sources[$i]}"
    done

    printf "\n是否全部導入至 Duck-Manager 統一管理? [Y/n]: "
    local ans=""
    IFS= read -r ans || return 0
    if [[ "$ans" =~ ^[nN]$ ]]; then
        msg_info "已取消導入"
        pause_enter
        return 0
    fi

    local imported=0 rid
    for (( i=0; i<${#found_domains[@]}; i++ )); do
        rid="$(make_rule_id "${found_domains[$i]}")"
        save_rule_config "$rid" "${found_domains[$i]}" "${found_tokens[$i]}" "$DEFAULT_INTERVAL" "false" "$DEFAULT_IP_MODE" "$DEFAULT_FAST_RETRY" "$DEFAULT_HEARTBEAT"
        msg_ok "已導入規則: ${rid} ($(format_domains_display "${found_domains[$i]}"))"
        imported=$(( imported + 1 ))
    done

    if [[ "$imported" -gt 0 ]]; then
        service_reload_or_start
        msg_info "正在測試同步已導入的規則..."
        sync_all_rules 1 1 || true
        printf "\n%s提示: 如舊 crontab 中仍有重複的 DuckDNS 任務，建議執行 crontab -e 註釋或移除舊條目以避免重複更新。%s\n" "$C_YELLOW" "$C_RESET"
    fi
    pause_enter
}

# ==============================================================================
# 菜單功能 10: 進階設置 (重試策略 / 公網 IP 診斷 / 更新 / 卸載)
# ==============================================================================
run_ip_diagnostics() {
    clear_screen
    printf "%s==================== 本機公網 IP 診斷測試 ====================%s\n\n" "$C_CYAN" "$C_RESET"
    detect_http_client || { msg_err "未檢測到 curl 或 wget"; pause_enter; return 1; }
    printf "  HTTP 客戶端 : %s\n" "$HTTP_CLIENT"
    printf "  本機全局IPv6: %s\n\n" "$( has_global_ipv6 && echo "已檢測到" || echo "未檢測到" )"

    printf "  正在測試 IPv4 探測節點:\n"
    local url body ip
    for url in "${IPV4_ENDPOINTS[@]}"; do
        if body="$(http_get "$url" 4 4 0)" && ip="$(extract_ip_from_response "$url" "$body")" && is_valid_ipv4 "$ip"; then
            printf "    %s[OK]%s %-38s -> %s\n" "$C_GREEN" "$C_RESET" "$url" "$ip"
        else
            printf "    %s[--]%s %-38s -> 不可用/逾時\n" "$C_RED" "$C_RESET" "$url"
        fi
    done

    printf "\n  正在測試 IPv6 探測節點:\n"
    for url in "${IPV6_ENDPOINTS[@]}"; do
        if body="$(http_get "$url" 6 4 0)" && ip="$(extract_ip_from_response "$url" "$body")" && is_valid_ipv6 "$ip"; then
            printf "    %s[OK]%s %-38s -> %s\n" "$C_GREEN" "$C_RESET" "$url" "$ip"
        else
            printf "    %s[--]%s %-38s -> 不可用/無IPv6\n" "$C_DIM" "$C_RESET" "$url"
        fi
    done
    pause_enter
}

menu_advanced() {
    while true; do
        load_global_config
        clear_screen
        printf "%s==================== 進階設置 ====================%s\n\n" "$C_CYAN" "$C_RESET"
        printf "  失敗快速重試 : %s (初始: %ds, 最大間隔: %ds, 手動連續重試: %d 次)\n\n" \
            "$( [[ "$DEFAULT_FAST_RETRY" == "true" ]] && echo "默認開啟" || echo "默認關閉" )" \
            "$DEFAULT_RETRY_INITIAL" "$DEFAULT_RETRY_MAX" "$DEFAULT_RETRY_BURST"
        printf "  [1] 配置失敗快速重試策略\n"
        printf "  [2] 本機公網 IP (IPv4/IPv6) 診斷測試\n"
        printf "  [3] 檢查並更新 Duck-Manager (從 GitHub)\n"
        printf "  [4] 卸載 Duck-Manager\n"
        printf "  [0] 返回主菜單\n"
        printf "\n請選擇 [0-4]: "

        local ch=""
        IFS= read -r ch || return 0
        case "$(trim "$ch")" in
            1)
                printf "\n默認開啟失敗快速重試? [Y/n] (當前: %s): " "$DEFAULT_FAST_RETRY"
                local en=""
                IFS= read -r en || continue
                if [[ "$en" =~ ^[nN]$ ]]; then
                    DEFAULT_FAST_RETRY="false"
                elif [[ "$en" =~ ^[yY]$ ]]; then
                    DEFAULT_FAST_RETRY="true"
                fi

                printf "初始快速重試間隔秒數 (當前 %ds，回車保持): " "$DEFAULT_RETRY_INITIAL"
                local ri=""
                IFS= read -r ri || true
                [[ "$ri" =~ ^[0-9]+$ && "$ri" -ge 1 ]] && DEFAULT_RETRY_INITIAL="$ri"

                printf "快速重試最大間隔秒數 (當前 %ds，回車保持): " "$DEFAULT_RETRY_MAX"
                local rm_in=""
                IFS= read -r rm_in || true
                [[ "$rm_in" =~ ^[0-9]+$ && "$rm_in" -ge "$DEFAULT_RETRY_INITIAL" ]] && DEFAULT_RETRY_MAX="$rm_in"

                save_global_config
                local rid
                while IFS= read -r rid; do
                    [[ -z "$rid" ]] && continue
                    load_rule_config "$rid" || continue
                    save_rule_config "$rid" "$R_DOMAINS" "$R_TOKEN" "$R_INTERVAL" "$R_PAUSED" "$R_IP_MODE" "$DEFAULT_FAST_RETRY" "$R_HEARTBEAT" "$R_CREATED_AT"
                done < <(list_rule_ids)
                service_reload_or_start
                msg_ok "快速重試策略已保存並套用到所有規則"
                pause_enter
                ;;
            2)
                run_ip_diagnostics
                ;;
            3)
                printf "\n"
                do_self_update || true
                pause_enter
                ;;
            4)
                do_uninstall
                pause_enter
                ;;
            0|"") return 0 ;;
        esac
    done
}

# ==============================================================================
# 主菜單循環
# ==============================================================================
main_menu() {
    while true; do
        clear_screen
        print_dashboard_header
        printf "  %s[1]%s  創建新規則 (只需粘貼域名和 Token，可選只同步 IPv4)\n" "$C_GREEN" "$C_RESET"
        printf "  %s[2]%s  管理現有規則 (詳情 / 編輯 / 手動同步 / 日誌 / 單獨暫停或刪除)\n" "$C_CYAN" "$C_RESET"
        printf "  %s[3]%s  暫停 / 恢復規則 (支持單條或全部一鍵暫停/恢復)\n" "$C_CYAN" "$C_RESET"
        printf "  %s[4]%s  設置輪詢間隔 (默認越短越好: 10 秒，最低 5 秒)\n" "$C_CYAN" "$C_RESET"
        printf "  %s[5]%s  設置 IP 同步模式 (一鍵只同步 IPv4 / 自動雙棧 / 只同步 IPv6)\n" "$C_CYAN" "$C_RESET"
        printf "  %s[6]%s  清除規則 (刪除單條規則或一鍵清除全部規則)\n" "$C_RED" "$C_RESET"
        printf "  %s[7]%s  立即同步全部規則\n" "$C_CYAN" "$C_RESET"
        printf "  %s[8]%s  查看運行日誌 & 服務狀態\n" "$C_CYAN" "$C_RESET"
        printf "  %s[9]%s  掃描並導入系統現有 DuckDNS 規則\n" "$C_CYAN" "$C_RESET"
        printf "  %s[10]%s 進階設置 (快速重試策略 / IP 診斷 / 更新腳本 / 卸載)\n" "$C_CYAN" "$C_RESET"
        printf "  %s[0]%s  退出\n" "$C_DIM" "$C_RESET"
        printf "%s====================================================================================%s\n" "$C_CYAN" "$C_RESET"
        printf "請輸入選項 [0-10]: "

        local choice=""
        if ! IFS= read -r choice; then
            printf "\n"
            exit 0
        fi
        choice="$(trim "$choice")"

        case "$choice" in
            1)  menu_create_rule ;;
            2)  menu_manage_rules ;;
            3)  menu_pause_resume ;;
            4)  menu_set_interval ;;
            5)  menu_set_ip_mode ;;
            6)  menu_clear_rules ;;
            7)
                printf "\n"
                sync_all_rules 1 1 || true
                pause_enter
                ;;
            8)  menu_logs_and_status ;;
            9)  menu_import_existing ;;
            10) menu_advanced ;;
            0|q|Q)
                printf "\n感謝使用 Duck-Manager! (後台規則將持續自動運行)\n"
                exit 0
                ;;
            *)
                msg_err "無效選項，請輸入 0 到 10 之間的數字"
                sleep 1
                ;;
        esac
    done
}

# ==============================================================================
# 幫助信息與 CLI 入口
# ==============================================================================
print_help() {
    cat <<EOF
Duck-Manager v${VERSION} — Linux DuckDNS DDNS 菜單化管理工具
倉庫地址: ${REPO_URL}

用法:
  duck-manager                         打開交互式管理菜單
  duck-manager --status                非交互式查看所有規則與服務狀態
  duck-manager --sync-rule <規則ID>    立即同步指定規則 (帶快速重試)
  duck-manager --sync-all              立即同步全部未暫停規則
  duck-manager --daemon                前台運行後台守護進程 (供 systemd 使用)
  duck-manager --ensure-daemon         確保守護進程正在運行 (供 cron 守護使用)
  duck-manager --install               安裝全局命令與後台服務
  duck-manager --update                從 GitHub 更新腳本
  duck-manager --uninstall             卸載 Duck-Manager
  duck-manager --version | -v          顯示版本號
  duck-manager --help | -h             顯示本幫助

一鍵安裝命令:
  wget -qO- ${RAW_BASE_MAIN}/install.sh | sudo bash
EOF
}

maybe_escalate_root() {
    # 測試模式 (自定義 DUCK_MANAGER_HOME) 不強制提權
    [[ -n "${DUCK_MANAGER_HOME:-}" ]] && return 0
    [[ "$IS_ROOT" -eq 1 ]] && return 0

    local src="${BASH_SOURCE[0]:-}"
    if command -v sudo >/dev/null 2>&1 && [[ -n "$src" && -r "$src" ]]; then
        msg_info "檢測到非 root 權限，嘗試通過 sudo 啟動以統一管理系統服務..."
        exec sudo -E bash "$src" "$@"
    fi
}

main() {
    local cmd="${1:-}"

    case "$cmd" in
        --help|-h)
            print_help
            exit 0
            ;;
        --version|-v)
            printf 'Duck-Manager v%s\n' "$VERSION"
            exit 0
            ;;
    esac

    # 互動或管理命令在有 sudo 時優先提權，避免 root/用戶配置分裂
    case "$cmd" in
        ""|--install|--update|--uninstall|--status|--sync-rule|--sync-all)
            maybe_escalate_root "$@"
            ;;
    esac

    init_paths
    ensure_dirs
    load_global_config

    if ! detect_http_client; then
        msg_err "未找到 curl 或 wget，請先安裝其中之一 (如: apt install -y curl 或 yum install -y wget)"
        exit 1
    fi

    case "$cmd" in
        --daemon)
            run_daemon
            ;;
        --ensure-daemon)
            # 僅當存在至少一條未暫停規則時啟動守護進程
            local has_active=0 rid
            while IFS= read -r rid; do
                [[ -z "$rid" ]] && continue
                if load_rule_config "$rid" && [[ "$R_PAUSED" != "true" ]]; then
                    has_active=1; break
                fi
            done < <(list_rule_ids)
            if [[ "$has_active" -eq 1 ]] && ! service_is_running; then
                service_start || true
            fi
            exit 0
            ;;
        --status)
            print_dashboard_header
            exit 0
            ;;
        --sync-rule)
            shift
            local target_rule="${1:-}"
            [[ -z "$target_rule" ]] && { msg_err "請提供規則 ID"; exit 1; }
            sync_rule_with_retry "$target_rule" 1 1
            exit $?
            ;;
        --sync-all)
            sync_all_rules 1 1
            exit $?
            ;;
        --install)
            self_install_if_needed
            if has_systemd; then
                install_systemd_service
            fi
            msg_ok "安裝完成! 請執行 duck-manager 打開菜單"
            exit 0
            ;;
        --update)
            do_self_update
            exit $?
            ;;
        --uninstall)
            do_uninstall
            exit 0
            ;;
        "")
            # 若是通過管道運行 (如 wget -qO- .../duck-manager.sh | sudo bash)，先安裝再接入終端打開菜單
            if [[ ! -t 0 ]]; then
                self_install_if_needed
                if [[ -r /dev/tty && -t 1 ]]; then
                    exec "$BIN_PATH" </dev/tty
                else
                    msg_ok "安裝完成! 請執行: duck-manager"
                    exit 0
                fi
            else
                self_install_if_needed
                main_menu
            fi
            ;;
        *)
            msg_err "未知參數: ${cmd}"
            print_help
            exit 1
            ;;
    esac
}

# 允許在測試中通過 source 加載函數而不自動執行 main
if [[ "${DUCK_MANAGER_SOURCED:-0}" != "1" ]]; then
    main "$@"
fi
