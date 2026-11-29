#!/usr/bin/env bash
# wg-pair managed-entrypoint: v1
# One-command WireGuard pairing with a WireGuard-only SOCKS5 + HTTP proxy.
set -Eeuo pipefail

VERSION='0.2.1'
OWNER_MARKER='# wg-pair managed-entrypoint: v1'
CONF_MARKER='# wg-pair managed'

CONF_DIR='/etc/wg-pair'
SERVER_ENV="$CONF_DIR/server.env"
LIB_DIR='/usr/local/lib/wg-pair'
SELF_COPY="$LIB_DIR/wg-pair.sh"
HELPER="$LIB_DIR/wgpair.py"
BIN_LINK='/usr/local/bin/wg-pair'
WG_DIR='/etc/wireguard'
SERVER_IFACE='wgp-srv'
PROXY_UNIT='wg-pair-proxy.service'
PROXY_UNIT_FILE="/etc/systemd/system/$PROXY_UNIT"
OLD_SOCKS_UNIT='wg-pair-socks5.service'
WATCHDOG_UNIT='wg-pair-watchdog.service'
WATCHDOG_UNIT_FILE="/etc/systemd/system/$WATCHDOG_UNIT"
WATCHDOG_TIMER='wg-pair-watchdog.timer'
WATCHDOG_TIMER_FILE="/etc/systemd/system/$WATCHDOG_TIMER"
BBR_CONF='/etc/sysctl.d/90-wg-pair-bbr.conf'
BBR_MODULES='/etc/modules-load.d/wg-pair-bbr.conf'
DEFAULT_WG_PORT=51820
DEFAULT_PAIR_PORT=51821
DEFAULT_SOCKS_PORT=1080

die() { printf 'wg-pair: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
step() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
# cmp lives in diffutils, which minimal CentOS/Rocky images lack.
same_file() { [[ -f "$1" && -f "$2" ]] && [[ "$(sha256sum <"$1")" = "$(sha256sum <"$2")" ]]; }

usage() {
    cat <<'HELP'
wg-pair — WireGuard 一键配对 + 仅 WG 内网可用的代理（SOCKS5 / HTTP，同一端口）

落地节点（endpoint，提供出口）：
  bash install.sh server [选项]
      安装/复用 WireGuard 与代理，然后前台开启配对，打印给应用节点执行的命令。
      Ctrl+C 关闭配对；已加入的节点与代理保持运行。
    --host HOST         应用节点连接用的公网 IP/域名（默认自动探测）
    --pair-port PORT    临时配对 TCP 端口（默认 51821）
    --timeout MIN       配对窗口在 MIN 分钟后自动关闭（默认直到 Ctrl+C）
    --no-pair           只安装/检查，不开启配对
    --bbr               开启 BBR 拥塞控制（修改整机 sysctl）
  以下选项仅在首次初始化时生效（之后用 wg-pair set 修改）：
    --name NAME         endpoint 名称（默认主机名）
    --wg-port PORT      WireGuard UDP 端口（默认 51820）
    --proxy-port PORT   代理端口，SOCKS5 与 HTTP 共用（默认 1080，只监听 WG 地址）
    --proxy-user USER   代理用户名（默认随机）
    --proxy-pass PASS   代理密码（默认随机）
    --ipv4-only         代理只通过 IPv4 访问目标
    --subnet CIDR       WG 网段，必须是 /24（默认随机 10.x.y.0/24）

应用节点：
  bash install.sh join HOST:PORT TOKEN [--name NAME] [--bbr]
      与 endpoint 配对（命令由 endpoint 打印，直接复制执行即可）。

管理（安装后可直接用 wg-pair 命令）：
  wg-pair status                本机 endpoint / 连接 / 代理状态
  wg-pair peers                 [endpoint] 列出已加入的节点
  wg-pair remove-peer NAME      [endpoint] 删除节点
  wg-pair set [选项]            [endpoint] 修改 --proxy-port/--proxy-user/--proxy-pass/
                                --wg-port，或 --ipv4-only on|off
  wg-pair leave NAME            [应用节点] 删除到指定 endpoint 的连接
  wg-pair bbr [on|off|status]   开启/关闭/查看 BBR
  wg-pair uninstall [-y]        删除本项目创建的全部服务与配置（保留系统软件包）
  wg-pair --version

支持：Debian/Ubuntu、CentOS/RHEL/Rocky/Alma 7+、Fedora、openSUSE、Arch（需 systemd）。
HELP
}

need_arg() { (($2 >= 2)) || die "$1 缺少参数值。"; }
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (($1 >= 1 && $1 <= 65535)); }
valid_safe() { [[ "$1" =~ ^[A-Za-z0-9._~-]{1,64}$ ]]; }

sanitize_name() {
    local n="${1//[^A-Za-z0-9._-]/-}"
    n="${n#"${n%%[A-Za-z0-9]*}"}"
    n="${n:0:32}"
    printf '%s' "${n:-node}"
}

# The hostname binary is optional on minimal images; the kernel always knows the name.
host_name() { local n; n="$(cat /proc/sys/kernel/hostname 2>/dev/null)"; printf '%s' "${n%%.*}"; }

require_root() {
    [[ "$(uname -s)" = Linux ]] || die '仅支持 Linux。'
    [[ "$EUID" -eq 0 ]] || die '需要 root 权限，请使用 root 或 sudo 执行。'
}

require_systemd() {
    [[ -d /run/systemd/system ]] || die '需要 systemd（当前系统未以 systemd 启动）。'
}

# ---------------------------------------------------------------- packages

os_field() {
    [[ -r /etc/os-release ]] || return 0
    (. /etc/os-release && eval "printf '%s' \"\${$1:-}\"")
}

el_major() { local v; v="$(os_field VERSION_ID)"; printf '%s' "${v%%.*}"; }

is_el() {
    [[ " $(os_field ID) $(os_field ID_LIKE) " =~ \ (rhel|centos|fedora)\  ]] && [[ "$(os_field ID)" != fedora ]]
}

pkg_name() {
    case "$1:$2" in
        wg:*) printf 'wireguard-tools' ;;
        python3:pacman) printf 'python' ;;
        python3:*) printf 'python3' ;;
        curl:*) printf 'curl' ;;
        ip:dnf | ip:yum) printf 'iproute' ;;
        ip:*) printf 'iproute2' ;;
        pgrep:dnf | pgrep:yum | pgrep:pacman) printf 'procps-ng' ;;
        pgrep:*) printf 'procps' ;;
        modprobe:*) printf 'kmod' ;;
        certs:*) printf 'ca-certificates' ;;
    esac
}

# Minimal images (cloud "lite" templates, containers) often lack these. Without kmod the
# kernel cannot autoload the wireguard module; without CA certificates curl cannot use HTTPS.
dep_ok() {
    case "$1" in
        certs) [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt || -s /etc/ssl/ca-bundle.pem ]] ;;
        *) have "$1" ;;
    esac
}

enable_epel() {
    local pm="$1" major
    major="$(el_major)"
    step '启用 EPEL 软件源'
    "$pm" install -y -q epel-release ||
        "$pm" install -y -q "https://dl.fedoraproject.org/pub/epel/epel-release-latest-$major.noarch.rpm"
}

# apt/dpkg already running: usually unattended-upgrades on a freshly booted cloud VM.
# unattended-upgrade-shutdown idles forever on Ubuntu and holds no lock, so it is skipped.
apt_busy() {
    local f cmd
    for f in /proc/[0-9]*/cmdline; do
        cmd="$(tr '\0' ' ' <"$f" 2>/dev/null)" || continue
        [[ "$cmd" != *unattended-upgrade-shutdown* ]] || continue
        [[ "$cmd" =~ (^|/)(apt|apt-get|dpkg|aptd|packagekitd|unattended-upgrade)( |$) ]] && return 0
    done
    return 1
}

wait_apt() {
    local i
    for ((i = 0; i < 60; i++)); do
        apt_busy || return 0
        ((i)) || step '系统正在运行其他 apt/dpkg 任务（新机器开机后的自动更新很常见），等待它结束，最多 10 分钟…'
        sleep 10
    done
    die '等待其他 apt/dpkg 任务超过 10 分钟。请稍后重试，或用 ps -ef | grep -E "apt|dpkg" 查看是什么在运行。'
}

# Show what apt is doing so a slow mirror never looks like a hang; "errors" also shows failures.
apt_progress() {
    awk -v errors="${1:-}" '
        /^(Get:|Setting up )/ || (errors && /^(E:|W:|Err:)/) { print "    " substr($0, 1, 160); fflush() }'
}

# Reachability must be proven with a real response: some networks (transparent proxies,
# fake-IP DNS) accept every TCP connection and only fail once data is sent.
http_probe() {
    timeout 6 bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 1
        printf "HEAD / HTTP/1.0\r\nHost: %s\r\n\r\n" "$0" >&3
        IFS= read -r -t 5 line <&3 && [[ "$line" == HTTP/* ]]' "$1" "$2" 2>/dev/null
}

https_probe() {
    if have curl; then
        # Any HTTP status proves the mirror answers; -k because CA certificates may be missing.
        curl -sk -o /dev/null --max-time 6 "https://$1:$2/"
    elif have python3; then
        timeout 8 python3 -c 'import socket, ssl, sys
c = ssl.create_default_context(); c.check_hostname = False; c.verify_mode = ssl.CERT_NONE
c.wrap_socket(socket.create_connection((sys.argv[1], int(sys.argv[2])), 6), server_hostname=sys.argv[1]).close()' "$1" "$2" 2>/dev/null
    else
        timeout 6 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" 2>/dev/null
    fi
}

source_ok() { if [[ "$1" = https ]]; then https_probe "$2" "$3"; else http_probe "$2" "$3"; fi; }

# "scheme host port" of every configured apt source (one-line and deb822 formats).
apt_sources() {
    cat /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null |
        grep -v '^[[:space:]]*#' | grep -oE 'https?://[^/[:space:]]+' | sort -u |
        awk -F'://' '{
            h = $2; sub(/^[^@]*@/, "", h); p = ($1 == "https") ? 443 : 80
            if (h ~ /:[0-9]+$/) { p = h; sub(/.*:/, "", p); sub(/:[0-9]+$/, "", h) }
            print $1, h, p
        }'
}

apt_uses_proxy() {
    [[ -n "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}" ]] && return 0
    apt-config dump 2>/dev/null | awk 'tolower($1) ~ /::proxy/ && $2 !~ /^"(DIRECT|false)?";$/ { f = 1 } END { exit !f }'
}

# Fail fast with a clear reason instead of letting apt-get update hang on a blocked mirror.
check_apt_sources() {
    local scheme host port https_ok=1
    local -a bad=()
    apt_uses_proxy && return 0
    step '检查系统软件源能否访问'
    while read -r scheme host port; do
        [[ -n "$host" ]] || continue
        source_ok "$scheme" "$host" "$port" && continue
        bad+=("$scheme://$host:$port")
        if [[ "$scheme" = https ]] || ! https_probe "$host" 443; then https_ok=0; fi
    done < <(apt_sources)
    ((${#bad[@]})) || return 0
    say ''
    say "无法访问系统软件源：${bad[*]}（几秒内没有响应）。"
    if ((https_ok)); then
        say '这些软件源的 HTTPS 是通的，只是 HTTP（80 端口）不通。可以把软件源换成 HTTPS 后重新执行：'
        say ''
        say "  sed -i 's#http://#https://#g' /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null"
        if ! dep_ok certs; then
            # apt still checks the GPG signature of every index and package.
            say '  apt-get -o Acquire::https::Verify-Peer=false update'
            say '  apt-get -o Acquire::https::Verify-Peer=false install -y ca-certificates'
        fi
        say ''
        say '想改回 HTTP 的话，把上面 sed 命令里的 http:// 和 https:// 对调即可。'
    else
        say '请检查本机的网络、DNS 和防火墙，或者把软件源换成本机能访问的镜像。'
    fi
    return 1
}

apt_install() {
    local -a opts=(-o DPkg::Lock::Timeout=600 -o Acquire::Retries=3
        -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
    # A VPS with broken IPv6 makes apt stall on every mirror; prefer IPv4 when it exists.
    # /proc is used because iproute2 itself may be one of the packages being installed.
    if awk '$2 == "00000000" { f = 1 } END { exit !f }' /proc/net/route 2>/dev/null; then
        opts+=(-o Acquire::ForceIPv4=true)
    fi
    export DEBIAN_FRONTEND=noninteractive
    wait_apt
    # Finish an install that an earlier run (Ctrl+C, SSH drop, timeout) left half done.
    dpkg --configure -a >/dev/null 2>&1 || true
    # A few seconds per source, so a blocked mirror fails now instead of hanging apt.
    check_apt_sources || die '依赖安装失败：系统软件源不可用（原因见上方）。'
    # Cloud images usually ship package indexes: try them first and skip the slow update.
    if compgen -G '/var/lib/apt/lists/*_Packages*' >/dev/null &&
        apt-get "${opts[@]}" -q install -y --no-install-recommends "$@" 2>&1 | apt_progress; then
        return 0
    fi
    step '更新软件源（apt-get update，最多 2 分钟）'
    if ! timeout 120 apt-get "${opts[@]}" -q update 2>&1 | apt_progress errors; then
        die '更新软件源失败或超过 2 分钟（原因见上方）。可以先手动执行 apt-get update 排查。'
    fi
    step "下载并安装：$*"
    apt-get "${opts[@]}" -q install -y --no-install-recommends "$@" 2>&1 | apt_progress errors
}

install_deps() {
    local pm='' cmd missing=() pkgs=()
    for pm in apt-get dnf yum zypper pacman; do have "$pm" && break; pm=''; done
    for cmd in wg python3 curl ip ss pgrep sysctl modprobe certs; do dep_ok "$cmd" || missing+=("$cmd"); done
    if ((${#missing[@]})); then
        [[ -n "$pm" ]] || die "缺少 ${missing[*]}，且未识别包管理器，请手动安装 wireguard-tools python3 curl iproute2 procps kmod ca-certificates。"
        for cmd in "${missing[@]}"; do
            case "$cmd" in ss) cmd=ip ;; sysctl) cmd=pgrep ;; esac
            local p; p="$(pkg_name "$cmd" "$pm")"
            [[ " ${pkgs[*]} " = *" $p "* ]] || pkgs+=("$p")
        done
        step "安装依赖：${pkgs[*]}（视网络情况需要 1～5 分钟，请不要中断）"
        case "$pm" in
            apt-get) apt_install "${pkgs[@]}" || die '依赖安装失败，请查看上面 apt 的输出。' ;;
            dnf | yum)
                if ! "$pm" install -y -q "${pkgs[@]}"; then
                    is_el || die '依赖安装失败。'
                    enable_epel "$pm"
                    "$pm" install -y -q "${pkgs[@]}"
                fi
                ;;
            zypper) zypper -n -q install "${pkgs[@]}" ;;
            pacman) pacman -Sy --noconfirm --needed "${pkgs[@]}" >/dev/null ;;
        esac
        for cmd in "${missing[@]}"; do
            dep_ok "$cmd" || die "依赖 $cmd 安装失败；Debian 10 等旧系统请先启用 backports 或升级系统。"
        done
    fi
    python3 -c 'import sys; sys.exit(sys.version_info < (3, 6))' || die '需要 Python 3.6 或更高版本。'
    ensure_wg_kernel "$pm"
}

wg_kernel_ok() {
    ip link del wgp-probe >/dev/null 2>&1 || true
    ip link add wgp-probe type wireguard >/dev/null 2>&1 || return 1
    ip link del wgp-probe >/dev/null 2>&1 || true
}

ensure_wg_kernel() {
    local pm="$1" major
    wg_kernel_ok && return 0
    modprobe wireguard >/dev/null 2>&1 || true
    wg_kernel_ok && return 0
    if [[ "$pm" = dnf || "$pm" = yum ]] && is_el; then
        major="$(el_major)"
        step '安装 WireGuard 内核模块（ELRepo kmod-wireguard）'
        "$pm" install -y -q elrepo-release ||
            "$pm" install -y -q "https://www.elrepo.org/elrepo-release-$major.el$major.elrepo.noarch.rpm" || true
        "$pm" install -y -q epel-release >/dev/null 2>&1 || true
        "$pm" install -y -q kmod-wireguard || true
        modprobe wireguard >/dev/null 2>&1 || true
        wg_kernel_ok && return 0
    fi
    die "当前内核 $(uname -r) 不支持 WireGuard：请升级到 5.6+ 内核或安装 wireguard 内核模块后重试（OpenVZ/LXC 容器通常不支持）。"
}

# ---------------------------------------------------------------- files

register_self() {
    local src="${BASH_SOURCE[0]}" tmp
    if [[ ! -f "$src" ]]; then
        say '提示：脚本不是从文件运行，跳过注册 wg-pair 命令。'
        return 0
    fi
    src="$(readlink -f -- "$src")"
    [[ "$(sed -n 2p -- "$src")" = "$OWNER_MARKER" ]] || die "入口文件缺少 wg-pair 标记：$src"
    mkdir -p -- "$LIB_DIR"
    if [[ "$src" != "$SELF_COPY" ]] && ! same_file "$src" "$SELF_COPY"; then
        tmp="$(mktemp "$LIB_DIR/.wg-pair.XXXXXX")"
        cp -- "$src" "$tmp"
        chmod 0755 -- "$tmp"
        mv -f -- "$tmp" "$SELF_COPY"
    fi
    if [[ -L "$BIN_LINK" && "$(readlink -- "$BIN_LINK")" = "$SELF_COPY" ]]; then
        return 0
    elif [[ -e "$BIN_LINK" || -L "$BIN_LINK" ]]; then
        say "提示：$BIN_LINK 已被其他程序占用，未注册命令；可用 bash $SELF_COPY 代替 wg-pair。"
    else
        mkdir -p -- "${BIN_LINK%/*}"
        ln -s -- "$SELF_COPY" "$BIN_LINK"
    fi
}

HELPER_CHANGED=0
write_helper() {
    local tmp
    mkdir -p -- "$LIB_DIR"
    tmp="$(mktemp "$LIB_DIR/.wgpair.XXXXXX")"
    helper_source >"$tmp"
    if same_file "$tmp" "$HELPER"; then
        rm -f -- "$tmp"
    else
        chmod 0644 -- "$tmp"
        mv -f -- "$tmp" "$HELPER"
        HELPER_CHANGED=1
    fi
}

helper() { python3 "$HELPER" "$@"; }

is_managed() { [[ -f "$2" ]] && grep -qxF "$CONF_MARKER: $1" "$2"; }

# ---------------------------------------------------------------- network

port_used() { (($(ss -ln"$1" "sport = :$2" 2>/dev/null | wc -l) > 1)); }

pick_port() {
    local proto="$1" port="$2" i
    for ((i = 0; i < 50; i++)); do
        port_used "$proto" "$((port + i))" || { printf '%s' "$((port + i))"; return 0; }
    done
    die "找不到可用的 ${proto^^} 端口（从 $port 开始）。"
}

# Any non-default route covering or inside the /24 means the subnet is taken.
subnet_in_use() {
    local net="$1" first="${1%.0/24}.1"
    ip -4 route show to match "$first" 2>/dev/null | awk '$1!="default"{f=1} END{exit !f}' && return 0
    ip -4 route show root "$net" 2>/dev/null | awk 'NF{f=1} END{exit !f}'
}

pick_subnet() {
    local i net
    for ((i = 0; i < 100; i++)); do
        net="10.$((200 + RANDOM % 50)).$((RANDOM % 256)).0/24"
        subnet_in_use "$net" || { printf '%s' "$net"; return 0; }
    done
    die '找不到空闲的 10.x.y.0/24 网段，请使用 --subnet 指定。'
}

detect_host() {
    local url h
    for url in https://api.ipify.org https://ifconfig.me/ip https://ipv4.icanhazip.com; do
        h="$(curl -4fsS --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]')" || continue
        [[ "$h" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && { printf '%s' "$h"; return 0; }
    done
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}'
}

wait_tcp() {
    local i
    for ((i = 0; i < $3; i++)); do
        timeout 2 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" 2>/dev/null && return 0
        sleep 1
    done
    return 1
}

# ---------------------------------------------------------------- firewall

fw_detect() {
    if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
        printf firewalld
    elif have ufw && ufw status 2>/dev/null | awk 'NR==1 && $2=="active"{f=1} END{exit !f}'; then
        printf ufw
    elif have iptables; then
        printf iptables
    else
        printf none
    fi
}

# fw_rule open|close BACKEND PORT PROTO temp|persist|live [IFACE]
# temp: runtime only. persist: survives reboot. live: persist + applied now.
# iptables persistent rules live in the WireGuard PostUp/PostDown hooks instead,
# so "live" only changes the running iptables rules.
fw_rule() {
    local action="$1" fw="$2" port="$3" proto="$4" mode="$5" iface="${6:-}"
    local -a ipt=(INPUT -p "$proto" --dport "$port" -m comment --comment wg-pair -j ACCEPT)
    [[ -z "$iface" ]] || ipt=(INPUT -i "$iface" "${ipt[@]:1}")
    case "$fw" in
        firewalld)
            local verb='--add-port'
            [[ "$action" = open ]] || verb='--remove-port'
            firewall-cmd -q "$verb=$port/$proto" >/dev/null 2>&1 || true
            [[ "$mode" = temp ]] || firewall-cmd -q --permanent "$verb=$port/$proto" >/dev/null 2>&1 || true
            ;;
        ufw)
            local -a rule=("$port/$proto")
            [[ -z "$iface" ]] || rule=(in on "$iface" to any port "$port" proto "$proto")
            if [[ "$action" = open ]]; then
                ufw allow "${rule[@]}" comment wg-pair >/dev/null 2>&1 || true
            else
                ufw delete allow "${rule[@]}" >/dev/null 2>&1 || true
            fi
            ;;
        iptables)
            [[ "$mode" != persist ]] || return 0
            if [[ "$action" = open ]]; then
                iptables -C "${ipt[@]}" 2>/dev/null || iptables -I "${ipt[@]}" 2>/dev/null || true
            else
                iptables -D "${ipt[@]}" 2>/dev/null || true
            fi
            ;;
    esac
}

# ---------------------------------------------------------------- endpoint

load_server_env() {
    # Written by init_server / env_set with validated, quote-free values.
    # shellcheck disable=SC1090
    . "$SERVER_ENV"
    WGP_IPV4_ONLY="${WGP_IPV4_ONLY:-0}"
}

env_set() {
    local tmp
    tmp="$(mktemp "$CONF_DIR/.server.env.XXXXXX")"
    { grep -v "^$1=" -- "$SERVER_ENV" || true; printf "%s='%s'\n" "$1" "$2"; } >"$tmp"
    mv -f -- "$tmp" "$SERVER_ENV"
}

# iptables rules live in the WireGuard PostUp/PostDown hooks so they follow the interface.
iptables_hooks() {
    local udp="INPUT -p udp --dport $1 -m comment --comment wg-pair -j ACCEPT"
    local tcp="INPUT -i %i -p tcp --dport $2 -m comment --comment wg-pair -j ACCEPT"
    local pudp="INPUT -i %i -p udp --dport $2 -m comment --comment wg-pair -j ACCEPT"
    printf 'PostUp = iptables -I %s; iptables -I %s; iptables -I %s\n' "$udp" "$tcp" "$pudp"
    printf 'PostDown = iptables -D %s || true; iptables -D %s || true; iptables -D %s || true\n' "$udp" "$tcp" "$pudp"
}

init_server() {
    local name="$1" wg_port="$2" proxy_port="$3" user="$4" pass="$5" subnet="$6" ipv4="$7"
    local conf="$WG_DIR/$SERVER_IFACE.conf" fw priv base
    [[ ! -e "$conf" ]] || is_managed server "$conf" || die "$conf 已存在且不属于 wg-pair，拒绝覆盖。"

    step '初始化 endpoint'
    [[ -n "$name" ]] || name="$(sanitize_name "$(host_name)")"
    if [[ -n "$subnet" ]]; then
        subnet_in_use "$subnet" && die "网段 $subnet 与本机现有路由冲突。"
    else
        subnet="$(pick_subnet)"
    fi
    base="${subnet%.0/24}"
    if [[ -n "$wg_port" ]]; then
        port_used u "$wg_port" && die "UDP 端口 $wg_port 已被占用。"
    else
        wg_port="$(pick_port u "$DEFAULT_WG_PORT")"
    fi
    if [[ -n "$proxy_port" ]]; then
        port_used t "$proxy_port" && die "TCP 端口 $proxy_port 已被占用。"
    else
        proxy_port="$(pick_port t "$DEFAULT_SOCKS_PORT")"
    fi
    [[ -n "$user" ]] || user="u$(helper rand 7)"
    [[ -n "$pass" ]] || pass="$(helper rand 20)"
    fw="$(fw_detect)"

    umask 077
    mkdir -p -- "$CONF_DIR" "$WG_DIR"
    priv="$(wg genkey)"
    {
        printf '%s: server\n[Interface]\nAddress = %s.1/24\nListenPort = %s\nPrivateKey = %s\n' \
            "$CONF_MARKER" "$base" "$wg_port" "$priv"
        [[ "$fw" != iptables ]] || iptables_hooks "$wg_port" "$proxy_port"
    } >"$conf"
    # WGP_SOCKS_* describe the shared SOCKS5/HTTP proxy; the names are kept from 0.1.x.
    {
        printf "WGP_IFACE='%s'\nWGP_NAME='%s'\nWGP_SUBNET='%s'\nWGP_WG_IP='%s'\nWGP_WG_PORT='%s'\n" \
            "$SERVER_IFACE" "$name" "$subnet" "$base.1" "$wg_port"
        printf "WGP_SOCKS_PORT='%s'\nWGP_SOCKS_USER='%s'\nWGP_SOCKS_PASS='%s'\nWGP_FW='%s'\nWGP_IPV4_ONLY='%s'\n" \
            "$proxy_port" "$user" "$pass" "$fw" "$ipv4"
    } >"$SERVER_ENV"
    umask 022

    fw_rule open "$fw" "$wg_port" udp persist
    fw_rule open "$fw" "$proxy_port" tcp persist "$SERVER_IFACE"
    fw_rule open "$fw" "$proxy_port" udp persist "$SERVER_IFACE"
}

# Rewrite ListenPort and the iptables hooks of the endpoint config; peers are kept as-is.
rewrite_server_conf() {
    local conf="$WG_DIR/$SERVER_IFACE.conf" up='' down='' tmp
    if [[ "$WGP_FW" = iptables ]]; then
        up="$(iptables_hooks "$1" "$2" | sed -n 1p)"
        down="$(iptables_hooks "$1" "$2" | sed -n 2p)"
    fi
    tmp="$(mktemp "$WG_DIR/.$SERVER_IFACE.XXXXXX")"
    awk -v port="$1" -v up="$up" -v down="$down" '
        NR == 1 { head = 1 }
        /^# wg-pair peer: / { head = 0 }
        head && /^(PostUp|PostDown) = / { next }
        head && /^ListenPort = / { print "ListenPort = " port; next }
        { print }
        head && /^PrivateKey = / && up != "" { print up; print down }
    ' "$conf" >"$tmp"
    mv -f -- "$tmp" "$conf"
}

# install_unit PATH < CONTENT; succeeds only when the unit file changed.
install_unit() {
    local tmp
    tmp="$(mktemp "$1.XXXXXX")"
    cat >"$tmp"
    if same_file "$tmp" "$1"; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 0644 -- "$tmp"
    mv -f -- "$tmp" "$1"
}

write_proxy_unit() {
    install_unit "$PROXY_UNIT_FILE" <<UNIT || return 0
[Unit]
Description=wg-pair proxy: SOCKS5 + HTTP on the WireGuard address only
After=wg-quick@$SERVER_IFACE.service
BindsTo=wg-quick@$SERVER_IFACE.service

[Service]
EnvironmentFile=$SERVER_ENV
ExecStart=$(command -v python3) $HELPER proxy
User=nobody
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes
LimitNOFILE=65535
# No connection logs: stdout is discarded, only startup errors reach the journal.
StandardOutput=null
StandardError=journal
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target wg-quick@$SERVER_IFACE.service
UNIT
    HELPER_CHANGED=1
}

wait_proxy() {
    wait_tcp "$WGP_WG_IP" "$WGP_SOCKS_PORT" 10 ||
        die "代理未能在 $WGP_WG_IP:$WGP_SOCKS_PORT 启动，请查看 journalctl -u $PROXY_UNIT。"
}

start_server() {
    if [[ -f "/etc/systemd/system/$OLD_SOCKS_UNIT" ]]; then
        # 0.1.x ran the proxy as wg-pair-socks5 on the same port.
        systemctl -q disable --now "$OLD_SOCKS_UNIT" 2>/dev/null || true
        rm -f -- "/etc/systemd/system/$OLD_SOCKS_UNIT"
    fi
    write_proxy_unit
    systemctl daemon-reload
    systemctl -q enable "wg-quick@$SERVER_IFACE" "$PROXY_UNIT"
    systemctl start "wg-quick@$SERVER_IFACE"
    if ((HELPER_CHANGED)); then
        systemctl restart "$PROXY_UNIT"
    else
        systemctl start "$PROXY_UNIT"
    fi
    wait_proxy
}

proxy_auth() { printf '%s:%s@%s:%s' "$WGP_SOCKS_USER" "$WGP_SOCKS_PASS" "$WGP_WG_IP" "$WGP_SOCKS_PORT"; }

print_server_info() {
    local family='IPv4 + IPv6'
    [[ "$WGP_IPV4_ONLY" != 1 ]] || family='仅 IPv4'
    say ''
    say "Endpoint 名称：$WGP_NAME"
    say "WireGuard：  $WGP_IFACE  $WGP_WG_IP/24  UDP $WGP_WG_PORT  ($(systemctl is-active "wg-quick@$WGP_IFACE" 2>/dev/null || true))"
    say "SOCKS5 代理：socks5://$(proxy_auth)"
    say "HTTP 代理：  http://$(proxy_auth)"
    say "代理状态：   $(systemctl is-active "$PROXY_UNIT" 2>/dev/null || true)，仅 WG 内网可访问，出站 $family"
    say "防火墙：     $WGP_FW"
}

open_pairing() {
    local host="$1" port="$2" timeout_min="$3" token hp sha=''
    [[ -n "$host" ]] || host="$(detect_host)"
    [[ -n "$host" ]] || die '无法探测公网地址，请使用 --host 指定。'
    port_used t "$port" && die "配对端口 $port 已被占用，请使用 --pair-port 指定。"
    token="$(helper rand 24)"
    hp="$host"
    [[ "$host" != *:* ]] || hp="[$host]"
    [[ ! -f "$SELF_COPY" ]] || sha="$(sha256sum -- "$SELF_COPY" | awk '{print $1}')"

    fw_rule open "$WGP_FW" "$port" tcp temp
    trap 'fw_rule close "$WGP_FW" "'"$port"'" tcp temp' EXIT

    say ''
    say '================================================================'
    say "配对已开启（Ctrl+C 关闭）。在应用节点以 root 执行（非 root 请在 bash 前加 sudo）："
    say ''
    if [[ -n "$sha" ]]; then
        # Pure-bash HTTP fetch: works on minimal images without curl or wget.
        say "bash -c 'exec 3<>/dev/tcp/$host/$port && printf \"GET /wg-pair.sh HTTP/1.0\r\n\r\n\" >&3 && sed \"1,/^\r\?\$/d\" <&3 >/tmp/wg-pair.sh' && echo '$sha  /tmp/wg-pair.sh' | sha256sum -c --quiet && bash /tmp/wg-pair.sh join $hp:$port $token"
        say ''
        say '已安装 wg-pair 的节点也可执行：'
    fi
    say "wg-pair join $hp:$port $token"
    say ''
    say "如有云安全组，请放行 UDP $WGP_WG_PORT（长期）和 TCP $port（配对期间）。"
    say '================================================================'

    local -a extra=()
    [[ -z "$sha" ]] || extra+=(--script "$SELF_COPY")
    [[ -z "$timeout_min" ]] || extra+=(--timeout "$timeout_min")
    WGP_TOKEN="$token" helper pair-server --env "$SERVER_ENV" --port "$port" "${extra[@]}"
    say '配对已关闭；已加入的节点与代理保持运行。再次运行 wg-pair server 可继续添加节点。'
}

valid_proxy_opts() {
    [[ -z "$1" ]] || valid_port "$1" || die "--proxy-port 无效：$1"
    [[ -z "$2" ]] || valid_safe "$2" || die '--proxy-user 只能包含字母、数字及 . _ ~ -'
    [[ -z "$3" ]] || valid_safe "$3" || die '--proxy-pass 只能包含字母、数字及 . _ ~ -'
    [[ -z "$4" ]] || valid_port "$4" || die "--wg-port 无效：$4"
}

cmd_server() {
    local host='' name='' wg_port='' pair_port="$DEFAULT_PAIR_PORT" proxy_port='' user='' pass=''
    local subnet='' timeout_min='' no_pair=0 init_opts=0 ipv4=0 bbr=0
    while (($#)); do
        case "$1" in
            --host) need_arg "$1" $#; host="$2"; shift 2 ;;
            --pair-port) need_arg "$1" $#; pair_port="$2"; shift 2 ;;
            --timeout) need_arg "$1" $#; timeout_min="$2"; shift 2 ;;
            --no-pair) no_pair=1; shift ;;
            --bbr) bbr=1; shift ;;
            --name) need_arg "$1" $#; name="$2"; init_opts=1; shift 2 ;;
            --wg-port) need_arg "$1" $#; wg_port="$2"; init_opts=1; shift 2 ;;
            --proxy-port | --socks-port) need_arg "$1" $#; proxy_port="$2"; init_opts=1; shift 2 ;;
            --proxy-user | --socks-user) need_arg "$1" $#; user="$2"; init_opts=1; shift 2 ;;
            --proxy-pass | --socks-pass) need_arg "$1" $#; pass="$2"; init_opts=1; shift 2 ;;
            --ipv4-only) ipv4=1; init_opts=1; shift ;;
            --subnet) need_arg "$1" $#; subnet="$2"; init_opts=1; shift 2 ;;
            *) die "未知参数：$1（使用 --help 查看帮助）" ;;
        esac
    done
    [[ -z "$host" || "$host" =~ ^[A-Za-z0-9.:-]+$ ]] || die "--host 格式无效：$host"
    valid_port "$pair_port" || die "--pair-port 无效：$pair_port"
    valid_proxy_opts "$proxy_port" "$user" "$pass" "$wg_port"
    [[ -z "$timeout_min" || "$timeout_min" =~ ^[1-9][0-9]*$ ]] || die '--timeout 必须是正整数（分钟）。'
    [[ -z "$name" ]] || [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]] || die '--name 只能包含字母、数字、. _ -，最长 32 位。'
    if [[ -n "$subnet" ]]; then
        [[ "$subnet" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.0/24$ ]] || die '--subnet 必须形如 10.66.0.0/24。'
        local o
        for o in "${BASH_REMATCH[@]:1}"; do ((o <= 255)) || die "--subnet 无效：$subnet"; done
    fi

    require_root
    require_systemd
    install_deps
    register_self
    write_helper
    if [[ -f "$SERVER_ENV" ]]; then
        step '复用已有 endpoint 配置'
        ((!init_opts)) || say '提示：endpoint 已初始化，--name/--wg-port/--proxy-*/--ipv4-only/--subnet 被忽略；修改请用 wg-pair set。'
    else
        init_server "$name" "$wg_port" "$proxy_port" "$user" "$pass" "$subnet" "$ipv4"
    fi
    load_server_env
    rewrite_server_conf "$WGP_WG_PORT" "$WGP_SOCKS_PORT"
    # iptables: the PostUp hook adds the rule when the interface comes up; adding it here too
    # would leave a duplicate behind after the next restart.
    if [[ "$WGP_FW" != iptables ]] || ip link show "$SERVER_IFACE" >/dev/null 2>&1; then
        fw_rule open "$WGP_FW" "$WGP_SOCKS_PORT" udp live "$SERVER_IFACE"
    fi
    start_server
    ((!bbr)) || bbr_on || true
    print_server_info
    ((no_pair)) || open_pairing "$host" "$pair_port" "$timeout_min"
}

# Send a packet to every peer from the new port. WireGuard peers roam to the source address
# of any authenticated packet, so online nodes follow a ListenPort change on their own.
nudge_peers() {
    local ip i
    for i in 1 2; do
        while read -r _ ip; do
            ip="${ip%%/*}"
            [[ "$ip" =~ ^[0-9.]+$ ]] || continue
            timeout 1 bash -c 'exec 3<>"/dev/tcp/$0/9"' "$ip" >/dev/null 2>&1 &
        done < <(wg show "$SERVER_IFACE" allowed-ips 2>/dev/null)
        wait
        sleep "$i"
    done
}

cmd_set() {
    local proxy_port='' user='' pass='' wg_port='' ipv4='' yes=0 ans
    while (($#)); do
        case "$1" in
            --proxy-port | --socks-port) need_arg "$1" $#; proxy_port="$2"; shift 2 ;;
            --proxy-user | --socks-user) need_arg "$1" $#; user="$2"; shift 2 ;;
            --proxy-pass | --socks-pass) need_arg "$1" $#; pass="$2"; shift 2 ;;
            --wg-port) need_arg "$1" $#; wg_port="$2"; shift 2 ;;
            --ipv4-only) need_arg "$1" $#; ipv4="$2"; shift 2 ;;
            -y | --yes) yes=1; shift ;;
            *) die "未知参数：$1（使用 --help 查看帮助）" ;;
        esac
    done
    [[ -n "$proxy_port$user$pass$wg_port$ipv4" ]] ||
        die '用法：wg-pair set [--proxy-port PORT] [--proxy-user USER] [--proxy-pass PASS] [--wg-port PORT] [--ipv4-only on|off] [-y]'
    valid_proxy_opts "$proxy_port" "$user" "$pass" "$wg_port"
    case "$ipv4" in '' | on | off) ;; *) die '--ipv4-only 只能是 on 或 off。' ;; esac

    require_root
    [[ -f "$SERVER_ENV" ]] || die '本机不是 wg-pair endpoint。'
    # 0.1.x installs have no proxy unit yet; `server` performs the upgrade.
    [[ -f "$PROXY_UNIT_FILE" ]] || die '请先运行 wg-pair server --no-pair 完成升级，再修改设置。'
    if have pgrep && pgrep -f 'wgpair.py pair-server' >/dev/null; then
        die '配对窗口正在运行：请先在那个窗口按 Ctrl+C 关闭配对，再修改设置。'
    fi
    load_server_env
    local old_proxy="$WGP_SOCKS_PORT" old_wg="$WGP_WG_PORT" restart_proxy=0
    [[ "$proxy_port" != "$old_proxy" ]] || proxy_port=''
    [[ "$wg_port" != "$old_wg" ]] || wg_port=''
    if [[ -n "$proxy_port" ]] && port_used t "$proxy_port"; then die "TCP 端口 $proxy_port 已被占用。"; fi
    if [[ -n "$wg_port" ]]; then
        port_used u "$wg_port" && die "UDP 端口 $wg_port 已被占用。"
        say "WireGuard 端口将从 $old_wg 改为 $wg_port。"
        say "请先确认云安全组已放行 UDP $wg_port，否则所有应用节点都会断开。"
        if ((!yes)); then
            [[ -t 0 ]] || die '非交互环境请加 -y 确认。'
            read -r -p '继续？[y/N] ' ans
            [[ "$ans" = [yY]* ]] || { say '已取消。'; return 0; }
        fi
    fi

    write_helper
    if [[ -n "$proxy_port" ]]; then
        fw_rule open "$WGP_FW" "$proxy_port" tcp live "$SERVER_IFACE"
        fw_rule open "$WGP_FW" "$proxy_port" udp live "$SERVER_IFACE"
        env_set WGP_SOCKS_PORT "$proxy_port"
        restart_proxy=1
    fi
    [[ -z "$user" ]] || { env_set WGP_SOCKS_USER "$user"; restart_proxy=1; }
    [[ -z "$pass" ]] || { env_set WGP_SOCKS_PASS "$pass"; restart_proxy=1; }
    if [[ -n "$ipv4" ]]; then
        if [[ "$ipv4" = on ]]; then env_set WGP_IPV4_ONLY 1; else env_set WGP_IPV4_ONLY 0; fi
        restart_proxy=1
    fi
    [[ -z "$wg_port" ]] || env_set WGP_WG_PORT "$wg_port"
    load_server_env
    rewrite_server_conf "$WGP_WG_PORT" "$WGP_SOCKS_PORT"

    if [[ -n "$wg_port" ]]; then
        step "切换 WireGuard 端口到 UDP $wg_port"
        fw_rule open "$WGP_FW" "$wg_port" udp live
        wg set "$SERVER_IFACE" listen-port "$wg_port"
        nudge_peers
        fw_rule close "$WGP_FW" "$old_wg" udp live
    fi
    if ((restart_proxy || HELPER_CHANGED)); then
        step '重启代理服务（已有的代理连接会断开）'
        systemctl restart "$PROXY_UNIT"
        wait_proxy
    fi
    if [[ -n "$proxy_port" ]]; then
        fw_rule close "$WGP_FW" "$old_proxy" tcp live "$SERVER_IFACE"
        fw_rule close "$WGP_FW" "$old_proxy" udp live "$SERVER_IFACE"
    fi
    print_server_info
    say ''
    if [[ -n "$wg_port" ]]; then
        say '在线的应用节点会自动切换到新端口，并在 1～2 分钟内写入它们的配置。'
        say '如果某个节点 3 分钟后仍无握手（用 wg-pair peers 查看），请运行 wg-pair server，在该节点重新执行配对命令。'
    fi
    if ((restart_proxy)); then
        say '代理设置已生效，请把应用程序里的代理地址改成上面的新地址。'
        say '应用节点上 wg-pair status 显示的仍是旧地址，在该节点重新配对后会更新。'
    fi
}

# ---------------------------------------------------------------- client

client_confs() {
    local f
    for f in "$WG_DIR"/wgp-*.conf; do
        is_managed client "$f" && printf '%s\n' "$f"
    done
    return 0
}

conf_meta() { sed -n "s/^# wg-pair $1: //p" -- "$2" | head -n 1; }

new_client_iface() {
    local n="${1,,}" base i cand
    n="${n//[^a-z0-9-]/-}"
    base="wgp-${n:0:11}"
    [[ "$base" != "$SERVER_IFACE" ]] || base="wgp-${n:0:9}-e"
    for ((i = 1; i < 10; i++)); do
        cand="$base"
        ((i == 1)) || cand="${base:0:13}-$i"
        [[ -e "$WG_DIR/$cand.conf" ]] || ip link show "$cand" >/dev/null 2>&1 || { printf '%s' "$cand"; return 0; }
    done
    die "无法为 endpoint $1 分配接口名。"
}

route_conflict() {
    ip -4 route show to match "$1" 2>/dev/null | awk -v dev="$2" '
        $1 == "default" { next }
        { for (i = 1; i < NF; i++) if ($i == "dev" && $(i + 1) == dev) next; f = 1 }
        END { exit !f }'
}

cmd_join() {
    local target='' token='' name='' bbr=0
    while (($#)); do
        case "$1" in
            --name) need_arg "$1" $#; name="$2"; shift 2 ;;
            --bbr) bbr=1; shift ;;
            -*) die "未知参数：$1" ;;
            *)
                if [[ -z "$target" ]]; then target="$1"
                elif [[ -z "$token" ]]; then token="$1"
                else die "多余的参数：$1"; fi
                shift
                ;;
        esac
    done
    [[ -n "$target" && -n "$token" ]] || die '用法：wg-pair join HOST:PORT TOKEN [--name NAME] [--bbr]'
    local host port
    if [[ "$target" =~ ^\[([0-9A-Fa-f:.]+)\]:([0-9]+)$ || "$target" =~ ^([A-Za-z0-9.-]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        die "地址格式应为 HOST:PORT：$target"
    fi
    valid_port "$port" || die "端口无效：$port"
    [[ "$token" =~ ^[A-Za-z0-9]{16,64}$ ]] || die '配对密钥格式无效。'
    [[ -z "$name" ]] || [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]] || die '--name 只能包含字母、数字、. _ -，最长 32 位。'

    require_root
    require_systemd
    install_deps
    register_self
    write_helper
    [[ -n "$name" ]] || name="$(sanitize_name "$(host_name)")"

    # Re-joining the same endpoint reuses the key, so the endpoint keeps the same address.
    local existing='' f priv pub out k v
    while IFS= read -r f; do
        [[ "$(conf_meta host "$f")" = "$host" ]] && { existing="$f"; break; }
    done < <(client_confs)
    if [[ -n "$existing" ]]; then
        priv="$(awk -F' = ' '$1=="PrivateKey"{print $2; exit}' "$existing")"
    else
        priv="$(wg genkey)"
    fi
    pub="$(printf '%s\n' "$priv" | wg pubkey)"

    step "向 $target 发起配对（节点名：$name）"
    out="$(WGP_TOKEN="$token" helper join --host "$host" --port "$port" --name "$name" --pubkey "$pub")" ||
        exit 1
    local R_ENDPOINT_NAME='' R_SERVER_PUBKEY='' R_SERVER_IP='' R_CLIENT_IP='' R_WG_PORT=''
    local R_SOCKS_PORT='' R_SOCKS_USER='' R_SOCKS_PASS='' R_HTTP=''
    local line
    # Split by hand: `IFS== read` drops the trailing '=' of base64 keys.
    while IFS= read -r line; do
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
            ENDPOINT_NAME | SERVER_PUBKEY | SERVER_IP | CLIENT_IP | WG_PORT | SOCKS_PORT | SOCKS_USER | SOCKS_PASS | HTTP)
                printf -v "R_$k" '%s' "$v"
                ;;
        esac
    done <<<"$out"
    [[ -n "$R_SERVER_PUBKEY" && -n "$R_CLIENT_IP" && -n "$R_SERVER_IP" ]] || die 'endpoint 返回的数据不完整。'

    local iface conf hp="$host" auth socks http=''
    if [[ -n "$existing" ]]; then
        iface="$(basename -- "$existing" .conf)"
    else
        iface="$(new_client_iface "$R_ENDPOINT_NAME")"
    fi
    route_conflict "$R_SERVER_IP" "$iface" &&
        die "endpoint 网段地址 $R_SERVER_IP 与本机现有路由冲突（ip route get $R_SERVER_IP），请在 endpoint 改用其他网段。"
    [[ "$host" != *:* ]] || hp="[$host]"
    auth="$R_SOCKS_USER:$R_SOCKS_PASS@$R_SERVER_IP:$R_SOCKS_PORT"
    socks="socks5://$auth"
    # 0.1.x endpoints only speak SOCKS5 on the proxy port.
    [[ "$R_HTTP" != 1 ]] || http="http://$auth"
    conf="$WG_DIR/$iface.conf"

    umask 077
    mkdir -p -- "$WG_DIR"
    cat >"$conf.tmp" <<CONF
$CONF_MARKER: client
# wg-pair host: $host
# wg-pair endpoint: $R_ENDPOINT_NAME
# wg-pair socks: $socks
# wg-pair http: $http
[Interface]
PrivateKey = $priv
Address = $R_CLIENT_IP/32

[Peer]
PublicKey = $R_SERVER_PUBKEY
Endpoint = $hp:$R_WG_PORT
AllowedIPs = $R_SERVER_IP/32
PersistentKeepalive = 25
CONF
    mv -f -- "$conf.tmp" "$conf"
    umask 022

    step "启动 WireGuard 接口 $iface"
    systemctl -q enable "wg-quick@$iface"
    systemctl restart "wg-quick@$iface"
    install_watchdog
    if ! wait_tcp "$R_SERVER_IP" "$R_SOCKS_PORT" 20; then
        die "配对成功但无法通过 WireGuard 连到 endpoint：请确认 endpoint 的 UDP $R_WG_PORT 已放行（含云安全组），然后执行 wg-pair status 查看握手。"
    fi
    ((!bbr)) || bbr_on || true
    say ''
    say "已连接 endpoint：$R_ENDPOINT_NAME（接口 $iface，本机 WG 地址 $R_CLIENT_IP）"
    say "SOCKS5 代理：$socks"
    [[ -z "$http" ]] || say "HTTP 代理：  $http"
    say "测试：      curl -x socks5h://$auth https://api.ipify.org"
}

# ---------------------------------------------------------------- watchdog

# A timer keeps every tunnel on this node usable without manual work.
install_watchdog() {
    local changed=0
    install_unit "$WATCHDOG_UNIT_FILE" <<UNIT && changed=1
[Unit]
Description=wg-pair watchdog: keep WireGuard tunnels up and endpoints resolved

[Service]
Type=oneshot
ExecStart=/bin/bash $SELF_COPY watchdog
StandardOutput=null
UNIT
    install_unit "$WATCHDOG_TIMER_FILE" <<UNIT && changed=1
[Unit]
Description=Run the wg-pair watchdog every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
RandomizedDelaySec=20s

[Install]
WantedBy=timers.target
UNIT
    ((!changed)) || systemctl daemon-reload
    systemctl -q enable --now "$WATCHDOG_TIMER"
}

remove_watchdog() {
    systemctl -q disable --now "$WATCHDOG_TIMER" 2>/dev/null || true
    rm -f -- "$WATCHDOG_TIMER_FILE" "$WATCHDOG_UNIT_FILE"
}

# For each tunnel: restart it if it is down, follow a WireGuard port change made with
# wg-pair set, and re-resolve the endpoint domain while the handshake is stale.
cmd_watchdog() {
    local f iface hp host port live pub ts now
    now="$(date +%s)"
    while IFS= read -r f; do
        iface="$(basename -- "$f" .conf)"
        if ! ip link show "$iface" >/dev/null 2>&1; then
            systemctl restart "wg-quick@$iface" 2>/dev/null || true
            continue
        fi
        hp="$(awk -F' = ' '$1=="Endpoint"{print $2; exit}' "$f")"
        host="$(conf_meta host "$f")"
        port="${hp##*:}"
        read -r pub live < <(wg show "$iface" endpoints 2>/dev/null) || continue
        ts="$(wg show "$iface" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')"
        if [[ -n "$ts" && "$ts" != 0 ]] && ((now - ts < 180)); then
            # Fresh handshake from another port: the endpoint moved, remember it.
            if [[ "$live" =~ :([0-9]+)$ && "${BASH_REMATCH[1]}" != "$port" ]]; then
                sed -i "s/^Endpoint = .*/Endpoint = ${hp%:*}:${BASH_REMATCH[1]}/" -- "$f"
            fi
        elif [[ ! "$host" =~ ^[0-9.]+$ && "$host" != *:* ]]; then
            # wg resolves the name again on every set, picking up a changed IP.
            wg set "$iface" peer "$pub" endpoint "$hp" 2>/dev/null || true
        fi
    done < <(client_confs)
    return 0
}

# ---------------------------------------------------------------- bbr

bbr_status() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf '未知'; }

bbr_on() {
    modprobe tcp_bbr 2>/dev/null || true
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        say "提示：当前内核 $(uname -r) 不支持 BBR（需要 4.9+），已跳过。"
        return 1
    fi
    mkdir -p -- "${BBR_CONF%/*}" "${BBR_MODULES%/*}"
    printf '%s\n' "$CONF_MARKER: bbr" 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' >"$BBR_CONF"
    printf '%s\n' "$CONF_MARKER: bbr" tcp_bbr >"$BBR_MODULES"
    sysctl -q -p "$BBR_CONF" >/dev/null
    say "BBR 已开启（拥塞控制：$(bbr_status)）。"
}

bbr_off() {
    is_managed bbr "$BBR_CONF" || return 0
    rm -f -- "$BBR_CONF" "$BBR_MODULES"
    sysctl -q -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
    sysctl -q --system >/dev/null 2>&1 || true
    say "BBR 已关闭（拥塞控制：$(bbr_status)）。"
}

cmd_bbr() {
    (($# <= 1)) || die '用法：wg-pair bbr [on|off|status]'
    require_root
    case "${1:-status}" in
        on) bbr_on ;;
        off) bbr_off ;;
        status) say "拥塞控制：$(bbr_status)$(is_managed bbr "$BBR_CONF" && printf '（由 wg-pair 开启）')" ;;
        *) die '用法：wg-pair bbr [on|off|status]' ;;
    esac
}

# ---------------------------------------------------------------- management

handshake_ago() {
    local ts now
    ts="$(wg show "$1" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')"
    if [[ -z "$ts" || "$ts" = 0 ]]; then printf '无握手'; return; fi
    now="$(date +%s)"
    printf '%s 秒前' "$((now - ts))"
}

cmd_status() {
    (($# == 0)) || die "未知参数：$1"
    require_root
    local any=0 f iface http
    if [[ -f "$SERVER_ENV" ]]; then
        any=1
        load_server_env
        say '== Endpoint =='
        print_server_info
        say '节点：'
        [[ ! -f "$HELPER" ]] || helper peers --env "$SERVER_ENV" || true
    fi
    while IFS= read -r f; do
        ((any)) && say ''
        any=1
        iface="$(basename -- "$f" .conf)"
        say "== 连接：$(conf_meta endpoint "$f") =="
        say "接口：  $iface ($(systemctl is-active "wg-quick@$iface" 2>/dev/null || true))，最近握手：$(handshake_ago "$iface")"
        say "地址：  $(conf_meta host "$f")"
        say "SOCKS5：$(conf_meta socks "$f")"
        http="$(conf_meta http "$f")"
        [[ -z "$http" ]] || say "HTTP：  $http"
    done < <(client_confs)
    ((any)) || say '本机没有 wg-pair 管理的 endpoint 或连接。'
}

cmd_peers() {
    (($# == 0)) || die "未知参数：$1"
    require_root
    [[ -f "$SERVER_ENV" ]] || die '本机不是 wg-pair endpoint。'
    helper peers --env "$SERVER_ENV"
}

cmd_remove_peer() {
    (($# == 1)) || die '用法：wg-pair remove-peer NAME'
    require_root
    [[ -f "$SERVER_ENV" ]] || die '本机不是 wg-pair endpoint。'
    helper peer-remove --env "$SERVER_ENV" --name "$1"
}

remove_client() {
    local iface endpoint
    iface="$(basename -- "$1" .conf)"
    endpoint="$(conf_meta endpoint "$1")"
    systemctl -q disable --now "wg-quick@$iface" 2>/dev/null || true
    rm -f -- "$1"
    say "已删除连接 $iface（endpoint：$endpoint）"
}

cmd_leave() {
    (($# == 1)) || die '用法：wg-pair leave NAME（endpoint 名称或接口名，见 wg-pair status）'
    require_root
    local f found=0
    while IFS= read -r f; do
        if [[ "$(basename -- "$f" .conf)" = "$1" || "$(conf_meta endpoint "$f")" = "$1" ]]; then
            remove_client "$f"
            found=1
        fi
    done < <(client_confs)
    ((found)) || die "没有找到名为 $1 的连接。"
}

cmd_uninstall() {
    local yes=0 ans f
    while (($#)); do
        case "$1" in
            -y | --yes) yes=1; shift ;;
            *) die "未知参数：$1" ;;
        esac
    done
    require_root
    if ((!yes)); then
        [[ -t 0 ]] || die '非交互环境请使用 wg-pair uninstall -y。'
        read -r -p '将删除本机所有 wg-pair 管理的 WireGuard 连接、代理服务和配置，继续？[y/N] ' ans
        [[ "$ans" = [yY]* ]] || { say '已取消。'; return 0; }
    fi
    while IFS= read -r f; do remove_client "$f"; done < <(client_confs)
    remove_watchdog
    bbr_off
    if [[ -f "$SERVER_ENV" ]]; then
        load_server_env
        systemctl -q disable --now "$PROXY_UNIT" "$OLD_SOCKS_UNIT" 2>/dev/null || true
        systemctl -q disable --now "wg-quick@$SERVER_IFACE" 2>/dev/null || true
        fw_rule close "$WGP_FW" "$WGP_WG_PORT" udp persist
        fw_rule close "$WGP_FW" "$WGP_SOCKS_PORT" tcp persist "$SERVER_IFACE"
        fw_rule close "$WGP_FW" "$WGP_SOCKS_PORT" udp persist "$SERVER_IFACE"
        say '已删除 endpoint 与代理服务。'
    fi
    is_managed server "$WG_DIR/$SERVER_IFACE.conf" && rm -f -- "$WG_DIR/$SERVER_IFACE.conf"
    rm -f -- "$PROXY_UNIT_FILE" "/etc/systemd/system/$OLD_SOCKS_UNIT" "$SERVER_ENV"
    rmdir -- "$CONF_DIR" 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    if [[ -L "$BIN_LINK" && "$(readlink -- "$BIN_LINK")" = "$SELF_COPY" ]]; then rm -f -- "$BIN_LINK"; fi
    rm -f -- "$HELPER" "$SELF_COPY"
    rmdir -- "$LIB_DIR" 2>/dev/null || true
    say '卸载完成（WireGuard 等系统软件包保留）。'
}

# ---------------------------------------------------------------- python helper

helper_source() {
    cat <<'PY'
#!/usr/bin/env python3
"""wg-pair helper: pairing protocol, endpoint peer management and the SOCKS5/HTTP proxy.

Generated by install.sh; supports Python 3.6+ with the standard library only.
"""

import argparse
import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import signal
import socket
import string
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlsplit
from socketserver import ThreadingMixIn

PROTOCOL = 1
MAX_SKEW = 300
MAX_BODY = 16384
NAME_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$')
WGKEY_RE = re.compile(r'^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$')
SAFE_RE = re.compile(r'^[A-Za-z0-9._~-]{1,64}$')
PEER_MARK = '# wg-pair peer: '
REQUEST_CONTEXT = b'wg-pair join request'
RESPONSE_CONTEXT = b'wg-pair join response|'


class PairError(Exception):
    def __init__(self, message, status=400):
        super().__init__(message)
        self.status = status


def die(message):
    print('wg-pair: ' + message, file=sys.stderr)
    sys.exit(1)


def rand_token(length):
    alphabet = string.ascii_letters + string.digits
    return ''.join(secrets.choice(alphabet) for _ in range(length))


def b64e(data):
    return base64.b64encode(data).decode('ascii')


def b64d(text):
    return base64.b64decode(text.encode('ascii'), validate=True)


# Sealed messages: HMAC-SHA256 counter-mode keystream, then encrypt-then-MAC.
# The pairing token is the only shared secret; it never crosses the network.

def derive_keys(token):
    root = hashlib.sha256(b'wg-pair/v1|' + token.encode('utf-8')).digest()
    return (hmac.new(root, b'encrypt', hashlib.sha256).digest(),
            hmac.new(root, b'authenticate', hashlib.sha256).digest())


def keystream(key, nonce, length):
    blocks = [hmac.new(key, nonce + struct.pack('>Q', i), hashlib.sha256).digest()
              for i in range((length + 31) // 32)]
    return b''.join(blocks)[:length]


def xor(data, stream):
    return bytes(a ^ b for a, b in zip(data, stream))


def seal(token, payload, context):
    enc, mac = derive_keys(token)
    nonce = secrets.token_bytes(16)
    plain = json.dumps(payload, separators=(',', ':')).encode('utf-8')
    cipher = xor(plain, keystream(enc, nonce, len(plain)))
    tag = hmac.new(mac, context + b'|' + nonce + cipher, hashlib.sha256).digest()
    return {'nonce': b64e(nonce), 'data': b64e(cipher), 'tag': b64e(tag)}


def unseal(token, box, context):
    try:
        nonce, cipher, tag = b64d(box['nonce']), b64d(box['data']), b64d(box['tag'])
    except (KeyError, TypeError, ValueError, AttributeError):
        raise PairError('malformed message')
    if len(nonce) != 16:
        raise PairError('malformed message')
    enc, mac = derive_keys(token)
    expected = hmac.new(mac, context + b'|' + nonce + cipher, hashlib.sha256).digest()
    if not hmac.compare_digest(expected, tag):
        raise PairError('authentication failed', 403)
    try:
        payload = json.loads(xor(cipher, keystream(enc, nonce, len(cipher))).decode('utf-8'))
    except ValueError:
        raise PairError('malformed message')
    if not isinstance(payload, dict):
        raise PairError('malformed message')
    return nonce, payload


def read_env(path):
    values = {}
    with open(path, encoding='utf-8') as handle:
        for line in handle:
            line = line.strip()
            if line and not line.startswith('#') and '=' in line:
                key, value = line.split('=', 1)
                values[key.strip()] = value.strip().strip("'")
    return values


def run(args, stdin=None):
    result = subprocess.run(args, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            universal_newlines=True)
    if result.returncode != 0:
        raise RuntimeError('%s: %s' % (' '.join(args[:3]), result.stderr.strip()))
    return result.stdout.strip()


def write_private(path, text):
    tmp = path + '.tmp'
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as handle:
        handle.write(text)
    os.replace(tmp, path)


# ---- endpoint WireGuard config: header written by install.sh, peers managed here

def parse_server_conf(text):
    head, peers, current = [], [], None
    for line in text.splitlines():
        if line.startswith(PEER_MARK):
            current = {'name': line[len(PEER_MARK):].strip(), 'pubkey': '', 'ip': ''}
            peers.append(current)
        elif current is None:
            head.append(line)
        else:
            key, _, value = line.partition('=')
            if key.strip() == 'PublicKey':
                current['pubkey'] = value.strip()
            elif key.strip() == 'AllowedIPs':
                current['ip'] = value.strip().split('/')[0]
    while head and not head[-1].strip():
        head.pop()
    return head, [p for p in peers if p['pubkey'] and p['ip']]


def render_server_conf(head, peers):
    lines = list(head)
    for peer in peers:
        lines += ['', PEER_MARK + peer['name'], '[Peer]',
                  'PublicKey = ' + peer['pubkey'], 'AllowedIPs = %s/32' % peer['ip']]
    return '\n'.join(lines) + '\n'


class Endpoint:
    def __init__(self, env_path):
        env = read_env(env_path)
        self.iface = env['WGP_IFACE']
        self.name = env['WGP_NAME']
        self.subnet = ipaddress.ip_network(env['WGP_SUBNET'])
        self.server_ip = env['WGP_WG_IP']
        self.wg_port = int(env['WGP_WG_PORT'])
        self.socks_port = int(env['WGP_SOCKS_PORT'])
        self.socks_user = env['WGP_SOCKS_USER']
        self.socks_pass = env['WGP_SOCKS_PASS']
        self.conf = '/etc/wireguard/%s.conf' % self.iface
        self.lock = threading.Lock()
        self._pubkey = None

    def load(self):
        with open(self.conf, encoding='utf-8') as handle:
            return parse_server_conf(handle.read())

    def public_key(self):
        if self._pubkey is None:
            head, _ = self.load()
            private = next(line.split('=', 1)[1].strip() for line in head
                           if line.split('=', 1)[0].strip() == 'PrivateKey')
            self._pubkey = run(['wg', 'pubkey'], stdin=private + '\n')
        return self._pubkey

    def allocate(self, used):
        for host in self.subnet.hosts():
            ip = str(host)
            if ip != self.server_ip and ip not in used:
                return ip
        raise PairError('endpoint 地址池已满', 503)

    def add_peer(self, name, pubkey):
        """Add or refresh a peer; the same key or the same name keeps its address."""
        with self.lock:
            head, peers = self.load()
            keep, stale, reuse = [], [], None
            for peer in peers:
                if peer['pubkey'] == pubkey:
                    reuse = peer['ip']
                elif peer['name'] == name:
                    stale.append(peer)
                else:
                    keep.append(peer)
            used = {peer['ip'] for peer in keep}
            if reuse is None and stale:
                reuse = stale[0]['ip']
            ip = reuse if reuse and reuse not in used else self.allocate(used)
            for peer in stale:
                run(['wg', 'set', self.iface, 'peer', peer['pubkey'], 'remove'])
            run(['wg', 'set', self.iface, 'peer', pubkey, 'allowed-ips', ip + '/32'])
            keep.append({'name': name, 'pubkey': pubkey, 'ip': ip})
            write_private(self.conf, render_server_conf(head, keep))
            return ip, bool(stale)

    def remove_peer(self, name):
        with self.lock:
            head, peers = self.load()
            gone = [p for p in peers if p['name'] == name]
            if not gone:
                return False
            for peer in gone:
                try:
                    run(['wg', 'set', self.iface, 'peer', peer['pubkey'], 'remove'])
                except RuntimeError:
                    pass
            write_private(self.conf, render_server_conf(head, [p for p in peers if p['name'] != name]))
            return True

    def runtime(self):
        stats = {}
        try:
            dump = run(['wg', 'show', self.iface, 'dump'])
        except RuntimeError:
            return stats
        for line in dump.splitlines()[1:]:
            fields = line.split('\t')
            if len(fields) >= 5:
                stats[fields[0]] = (fields[2], int(fields[4]))
        return stats


# ---- pairing server

class PairContext:
    def __init__(self, token, endpoint, script=None):
        self.token = token
        self.endpoint = endpoint
        self.script = script
        self.seen = {}
        self.seen_lock = threading.Lock()
        self.joined = 0

    def handle_join(self, box, source):
        if not isinstance(box, dict):
            raise PairError('malformed message')
        try:
            nonce, request = unseal(self.token, box, REQUEST_CONTEXT)
        except PairError as err:
            if err.status == 403:
                log('拒绝 %s 的配对请求：配对密钥不匹配' % source)
                raise PairError('配对密钥错误，或 endpoint 已重新开启配对（密钥已更换）', 403)
            raise
        if request.get('v') != PROTOCOL:
            raise PairError('协议版本不一致，请两端使用相同版本的 wg-pair')
        stamp = request.get('ts')
        if not isinstance(stamp, int) or abs(time.time() - stamp) > MAX_SKEW:
            raise PairError('本机与 endpoint 时间相差超过 5 分钟，请先校准系统时间', 403)
        with self.seen_lock:
            now = time.time()
            for old in [n for n, t in self.seen.items() if now - t > 2 * MAX_SKEW]:
                del self.seen[old]
            if nonce in self.seen:
                raise PairError('重复的配对请求', 409)
            self.seen[nonce] = now
        name, pubkey = request.get('name'), request.get('pubkey')
        if not isinstance(name, str) or not NAME_RE.match(name):
            raise PairError('节点名称无效')
        if not isinstance(pubkey, str) or not WGKEY_RE.match(pubkey) or pubkey == self.endpoint.public_key():
            raise PairError('WireGuard 公钥无效')
        ip, replaced = self.endpoint.add_peer(name, pubkey)
        self.joined += 1
        log('节点已加入：%s -> %s（来自 %s%s）' % (name, ip, source, '，替换同名旧节点' if replaced else ''))
        ep = self.endpoint
        payload = {
            'endpoint_name': ep.name, 'server_pubkey': ep.public_key(), 'server_ip': ep.server_ip,
            'client_ip': ip, 'wg_port': ep.wg_port, 'socks_port': ep.socks_port,
            'socks_user': ep.socks_user, 'socks_pass': ep.socks_pass, 'http': 1,
        }
        return seal(self.token, payload, RESPONSE_CONTEXT + nonce)


def log(message):
    print('[%s] %s' % (time.strftime('%H:%M:%S'), message), flush=True)


class PairHandler(BaseHTTPRequestHandler):
    server_version = 'wg-pair'
    sys_version = ''

    def log_message(self, fmt, *args):
        pass

    def reply(self, status, body, ctype='application/json'):
        data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        script = self.server.ctx.script
        if self.path == '/wg-pair.sh' and script:
            with open(script, 'rb') as handle:
                self.reply(200, handle.read(), 'text/x-shellscript')
        else:
            self.reply(404, {'error': 'not found'})

    def do_POST(self):
        if self.path != '/join':
            return self.reply(404, {'error': 'not found'})
        try:
            length = int(self.headers.get('Content-Length', '0'))
        except ValueError:
            length = -1
        if not 0 < length <= MAX_BODY:
            return self.reply(400, {'error': 'bad request'})
        try:
            box = json.loads(self.rfile.read(length).decode('utf-8'))
            result = self.server.ctx.handle_join(box, self.client_address[0])
        except PairError as err:
            return self.reply(err.status, {'error': str(err)})
        except ValueError:
            return self.reply(400, {'error': 'bad request'})
        except Exception as err:  # keep serving other nodes
            log('处理配对请求失败：%s' % err)
            return self.reply(500, {'error': 'endpoint 内部错误：%s' % err})
        self.reply(200, result)


class PairServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class PairServer6(PairServer):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


def make_pair_server(port, ctx, bind=None):
    if bind:
        server = PairServer((bind, port), PairHandler)
    else:
        try:
            server = PairServer6(('::', port), PairHandler)
        except OSError:
            server = PairServer(('0.0.0.0', port), PairHandler)
    server.ctx = ctx
    return server


def raise_interrupt(signum, frame):
    raise KeyboardInterrupt


def cmd_pair_server(args):
    token = os.environ.get('WGP_TOKEN', '')
    if not token:
        die('缺少配对密钥')
    ctx = PairContext(token, Endpoint(args.env), args.script)
    ctx.endpoint.public_key()
    try:
        server = make_pair_server(args.port, ctx)
    except OSError as err:
        die('无法监听配对端口 %d：%s' % (args.port, err))
    signal.signal(signal.SIGTERM, raise_interrupt)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log('等待节点加入…')
    deadline = time.time() + args.timeout * 60 if args.timeout else None
    try:
        while deadline is None or time.time() < deadline:
            time.sleep(0.5)
        log('配对窗口已到时间，自动关闭。')
    except KeyboardInterrupt:
        print()
    finally:
        server.shutdown()
        server.server_close()
    log('本次共处理 %d 个节点。' % ctx.joined)


# ---- pairing client

def cmd_join(args):
    token = os.environ.get('WGP_TOKEN', '')
    if not token:
        die('缺少配对密钥')
    url_host = '[%s]' % args.host if ':' in args.host else args.host
    url = 'http://%s:%d/join' % (url_host, args.port)
    request = {'v': PROTOCOL, 'name': args.name, 'pubkey': args.pubkey, 'ts': int(time.time())}
    box = seal(token, request, REQUEST_CONTEXT)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    http_request = urllib.request.Request(url, data=json.dumps(box).encode('utf-8'),
                                          headers={'Content-Type': 'application/json'})
    try:
        with opener.open(http_request, timeout=20) as response:
            body = response.read(MAX_BODY + 1)
    except urllib.error.HTTPError as err:
        try:
            detail = json.loads(err.read().decode('utf-8')).get('error')
        except Exception:
            detail = None
        die('endpoint 拒绝配对：%s' % (detail or 'HTTP %d' % err.code))
    except (urllib.error.URLError, OSError) as err:
        reason = getattr(err, 'reason', err)
        die('无法连接配对服务 %s:%d（%s）。请确认 endpoint 正在配对，且 TCP %d 已放行。'
            % (args.host, args.port, reason, args.port))
    try:
        _, data = unseal(token, json.loads(body.decode('utf-8')),
                         RESPONSE_CONTEXT + b64d(box['nonce']))
    except (PairError, ValueError):
        die('endpoint 响应校验失败（数据被篡改或密钥不匹配），已中止。')
    try:
        checks = [
            NAME_RE.match(data['endpoint_name']),
            WGKEY_RE.match(data['server_pubkey']),
            SAFE_RE.match(data['socks_user']),
            SAFE_RE.match(data['socks_pass']),
        ]
        ipaddress.IPv4Address(data['server_ip'])
        ipaddress.IPv4Address(data['client_ip'])
        for key in ('wg_port', 'socks_port'):
            checks.append(isinstance(data[key], int) and 0 < data[key] < 65536)
    except (KeyError, TypeError, ValueError):
        checks = [False]
    if not all(checks):
        die('endpoint 返回的数据格式无效。')
    for key in ('endpoint_name', 'server_pubkey', 'server_ip', 'client_ip', 'wg_port',
                'socks_port', 'socks_user', 'socks_pass'):
        print('%s=%s' % (key.upper(), data[key]))
    # Endpoints older than 0.2 serve SOCKS5 only.
    print('HTTP=%d' % (data.get('http') == 1))


def cmd_peers(args):
    endpoint = Endpoint(args.env)
    _, peers = endpoint.load()
    if not peers:
        print('  （暂无节点）')
        return
    stats = endpoint.runtime()
    now = int(time.time())
    print('  %-20s %-16s %-14s %s' % ('名称', 'WG 地址', '最近握手', '来源'))
    for peer in peers:
        source, stamp = stats.get(peer['pubkey'], ('(none)', 0))
        ago = '%d 秒前' % (now - stamp) if stamp else '无握手'
        print('  %-20s %-16s %-14s %s' % (peer['name'], peer['ip'], ago, source))


def cmd_peer_remove(args):
    if not Endpoint(args.env).remove_peer(args.name):
        die('没有名为 %s 的节点。' % args.name)
    print('已删除节点 %s。' % args.name)


# ---- proxy: SOCKS5 (RFC 1928 CONNECT + UDP ASSOCIATE, RFC 1929 auth) and HTTP/HTTPS on one port
# Nothing about clients or targets is ever logged.

HANDSHAKE_TIMEOUT = 30
CONNECT_TIMEOUT = 15
IDLE_TIMEOUT = 900
IDLE_CHECK = 60
MAX_SESSIONS = 30000
READ_SIZE = 131072
# Hop-by-hop headers plus everything that could reveal the client; never forwarded.
STRIP_HEADERS = frozenset([
    'proxy-authorization', 'proxy-connection', 'keep-alive', 'connection', 'te', 'trailer',
    'via', 'forwarded', 'x-forwarded-for', 'x-forwarded-host', 'x-forwarded-proto', 'x-real-ip',
])
HOSTPORT_RE = re.compile(r'^\[([0-9A-Fa-f:.]+)\]:([0-9]{1,5})$|^([^\s:\[\]]+):([0-9]{1,5})$')


class Refused(Exception):
    """Upstream connection failed; code is the SOCKS5 reply code."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def tune_socket(sock):
    """TCP keepalive finds dead peers within ~2 minutes; NODELAY keeps interactive traffic snappy."""
    if sock is None:
        return
    opts = [(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1), (socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)]
    for name, value in (('TCP_KEEPIDLE', 60), ('TCP_KEEPINTVL', 20), ('TCP_KEEPCNT', 3)):
        if hasattr(socket, name):
            opts.append((socket.IPPROTO_TCP, getattr(socket, name), value))
    for level, name, value in opts:
        try:
            sock.setsockopt(level, name, value)
        except OSError:
            pass


def check_auth(cfg, user, password):
    return hmac.compare_digest(user, cfg['user']) & hmac.compare_digest(password, cfg['pass'])


async def resolve(host, port, cfg, kind=socket.SOCK_STREAM):
    family = socket.AF_INET if cfg['ipv4_only'] else socket.AF_UNSPEC
    infos = await asyncio.get_event_loop().getaddrinfo(host, port, family=family, type=kind)
    if not infos:
        raise socket.gaierror('no address')
    return infos


async def open_upstream(host, port, cfg):
    try:
        if cfg['ipv4_only']:
            infos = await asyncio.wait_for(resolve(host, port, cfg), CONNECT_TIMEOUT)
            host = infos[0][4][0]
        reader, writer = await asyncio.wait_for(asyncio.open_connection(host, port), CONNECT_TIMEOUT)
    except asyncio.TimeoutError:
        raise Refused(4)
    except ConnectionRefusedError:
        raise Refused(5)
    except (OSError, UnicodeError, ValueError):
        raise Refused(4)
    tune_socket(writer.get_extra_info('socket'))
    return reader, writer


async def pipe(reader, writer, activity):
    clean = False
    try:
        while True:
            data = await reader.read(READ_SIZE)
            if not data:
                clean = True
                break
            activity[0] = time.monotonic()
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            if clean and writer.can_write_eof():
                writer.write_eof()
            else:
                writer.close()
        except (OSError, RuntimeError):
            pass


async def relay(client_reader, client_writer, up_reader, upstream):
    """Copy both ways; drop the pair once neither side has sent anything for IDLE_TIMEOUT."""
    activity = [time.monotonic()]
    both = asyncio.gather(pipe(client_reader, upstream, activity), pipe(up_reader, client_writer, activity))
    try:
        while not both.done():
            await asyncio.wait([both], timeout=IDLE_CHECK)
            if not both.done() and time.monotonic() - activity[0] >= IDLE_TIMEOUT:
                break
    finally:
        if not both.done():
            both.cancel()
    try:
        await both
    except asyncio.CancelledError:
        pass


# ---- SOCKS5

def socks_reply(code, bound=None):
    atyp, addr, port = 1, b'\0\0\0\0', 0
    if bound:
        for family, kind in ((socket.AF_INET, 1), (socket.AF_INET6, 4)):
            try:
                addr, atyp, port = socket.inet_pton(family, bound[0].split('%')[0]), kind, bound[1]
                break
            except OSError:
                continue
    return bytes([5, code, 0, atyp]) + addr + struct.pack('>H', port)


def parse_socks_addr(data, offset):
    """Parse ATYP/ADDR/PORT at OFFSET of a UDP datagram; returns host, port, payload offset."""
    atyp = data[offset]
    offset += 1
    if atyp == 1:
        host, offset = socket.inet_ntoa(data[offset:offset + 4]), offset + 4
    elif atyp == 3:
        size = data[offset]
        host, offset = data[offset + 1:offset + 1 + size].decode('ascii'), offset + 1 + size
    elif atyp == 4:
        host, offset = socket.inet_ntop(socket.AF_INET6, data[offset:offset + 16]), offset + 16
    else:
        raise ValueError('address type')
    if len(data) < offset + 2:
        raise ValueError('short datagram')
    return host, struct.unpack_from('>H', data, offset)[0], offset + 2


async def socks_handshake(reader, writer, cfg):
    """Greeting (version byte already read), auth and request; returns (command, host, port)."""
    methods = await reader.readexactly((await reader.readexactly(1))[0])
    if 2 not in methods:
        writer.write(b'\x05\xff')
        return None
    writer.write(b'\x05\x02')
    await writer.drain()
    auth_version, user_len = await reader.readexactly(2)
    user = await reader.readexactly(user_len)
    password = await reader.readexactly((await reader.readexactly(1))[0])
    good = check_auth(cfg, user, password) and auth_version == 1
    writer.write(b'\x01\x00' if good else b'\x01\x01')
    await writer.drain()
    if not good:
        return None
    version, command, _, atyp = await reader.readexactly(4)
    if atyp == 1:
        host = socket.inet_ntoa(await reader.readexactly(4))
    elif atyp == 3:
        host = (await reader.readexactly((await reader.readexactly(1))[0])).decode('ascii')
    elif atyp == 4:
        host = socket.inet_ntop(socket.AF_INET6, await reader.readexactly(16))
    else:
        writer.write(socks_reply(8))
        return None
    port = struct.unpack('>H', await reader.readexactly(2))[0]
    if version != 5 or command not in (1, 3):
        writer.write(socks_reply(7))
        return None
    return command, host, port


class UdpRelay(asyncio.DatagramProtocol):
    """One UDP socket on the proxy port; datagrams are matched to associations by source address."""

    def __init__(self):
        self.transport = None
        self.by_addr = {}
        self.pending = {}

    def connection_made(self, transport):
        self.transport = transport

    def register(self, assoc, ip, port):
        if port:
            assoc.client = (ip, port)
            self.by_addr[assoc.client] = assoc
        else:
            self.pending.setdefault(ip, []).append(assoc)

    def unregister(self, assoc):
        if assoc.client and self.by_addr.get(assoc.client) is assoc:
            del self.by_addr[assoc.client]
        for ip, waiting in list(self.pending.items()):
            if assoc in waiting:
                waiting.remove(assoc)
            if not waiting:
                del self.pending[ip]

    def datagram_received(self, data, addr):
        key = (addr[0], addr[1])
        assoc = self.by_addr.get(key)
        if assoc is None:
            waiting = self.pending.get(addr[0])
            if not waiting:
                return
            assoc = waiting.pop(0)
            if not waiting:
                del self.pending[addr[0]]
            assoc.client = key
            self.by_addr[key] = assoc
        assoc.outbound(data)

    def error_received(self, exc):
        pass


class UdpUpstream(asyncio.DatagramProtocol):
    def __init__(self, assoc):
        self.assoc = assoc

    def datagram_received(self, data, addr):
        self.assoc.inbound(data, addr)

    def error_received(self, exc):
        pass


class UdpAssociation:
    def __init__(self, relay, cfg):
        self.relay = relay
        self.cfg = cfg
        self.client = None
        self.sockets = {}
        self.names = {}
        self.closed = False

    def outbound(self, data):
        try:
            if len(data) < 4 or data[0] or data[1] or data[2]:
                return  # fragmentation is not supported
            host, port, offset = parse_socks_addr(data, 3)
        except (ValueError, OSError, IndexError, struct.error):
            return
        asyncio.ensure_future(self.send(host, port, data[offset:]))

    async def send(self, host, port, payload):
        try:
            try:
                ip = ipaddress.ip_address(host)
            except ValueError:
                ip = self.names.get(host)
                if ip is None:
                    infos = await asyncio.wait_for(
                        resolve(host, port, self.cfg, socket.SOCK_DGRAM), CONNECT_TIMEOUT)
                    ip = ipaddress.ip_address(infos[0][4][0].split('%')[0])
                    if len(self.names) < 256:
                        self.names[host] = ip
            if ip.version == 6 and self.cfg['ipv4_only']:
                return
            family = socket.AF_INET6 if ip.version == 6 else socket.AF_INET
            if family not in self.sockets:
                # Bind explicitly: some event loops cannot receive on an unbound UDP socket.
                local = ('::', 0) if family == socket.AF_INET6 else ('0.0.0.0', 0)
                self.sockets[family] = asyncio.ensure_future(asyncio.get_event_loop().create_datagram_endpoint(
                    lambda: UdpUpstream(self), local_addr=local))
            transport, _ = await self.sockets[family]
            if not self.closed:
                transport.sendto(payload, (str(ip), port))
        except (asyncio.TimeoutError, OSError, ValueError, UnicodeError):
            pass

    def inbound(self, data, addr):
        if self.closed or not self.client or self.relay.transport is None:
            return
        try:
            # RSV RSV FRAG, then ATYP/ADDR/PORT of the sender, then the payload.
            self.relay.transport.sendto(b'\0\0\0' + socks_reply(0, addr)[3:] + data, self.client)
        except OSError:
            pass

    def close(self):
        self.closed = True
        for task in self.sockets.values():
            if task.done() and not task.cancelled() and task.exception() is None:
                task.result()[0].close()
            else:
                task.add_done_callback(lambda t: t.cancelled() or t.exception() or t.result()[0].close())


async def udp_associate(reader, writer, cfg, client_ip, port):
    relay = cfg['udp']
    if relay is None or relay.transport is None:
        writer.write(socks_reply(1))
        return
    assoc = UdpAssociation(relay, cfg)
    relay.register(assoc, client_ip, port)
    try:
        writer.write(socks_reply(0, (cfg['host'], cfg['port'])))
        await writer.drain()
        # The association lives exactly as long as this TCP connection (RFC 1928 section 7).
        while await reader.read(4096):
            pass
    finally:
        relay.unregister(assoc)
        assoc.close()


# ---- HTTP proxy (CONNECT for HTTPS and any TCP, absolute-URI forwarding for plain HTTP)

def http_error(writer, status, reason, extra=''):
    writer.write(('HTTP/1.1 %d %s\r\n%sContent-Length: 0\r\nConnection: close\r\n\r\n'
                  % (status, reason, extra)).encode('ascii'))


def http_auth_ok(cfg, headers):
    for name, value in headers:
        if name.lower() != 'proxy-authorization':
            continue
        scheme, _, encoded = value.partition(' ')
        if scheme.lower() != 'basic':
            return False
        try:
            user, sep, password = base64.b64decode(encoded.strip(), validate=True).partition(b':')
        except ValueError:
            return False
        return bool(sep) and check_auth(cfg, user, password)
    return False


async def http_handshake(first, reader, writer, cfg):
    """Returns (host, port, head): head is None for CONNECT, else the request to send upstream."""
    head = first + await reader.readuntil(b'\r\n\r\n')
    lines = head.decode('latin-1').split('\r\n')
    parts = lines[0].split(' ')
    if len(parts) != 3 or not parts[2].startswith('HTTP/'):
        return http_error(writer, 400, 'Bad Request')
    method, target, version = parts
    headers = []
    for line in lines[1:]:
        if line:
            name, sep, value = line.partition(':')
            if not sep:
                return http_error(writer, 400, 'Bad Request')
            headers.append((name.strip(), value.strip()))
    if not http_auth_ok(cfg, headers):
        return http_error(writer, 407, 'Proxy Authentication Required',
                          'Proxy-Authenticate: Basic realm="wg-pair"\r\n')
    if method == 'CONNECT':
        match = HOSTPORT_RE.match(target)
        if not match:
            return http_error(writer, 400, 'Bad Request')
        host, port = (match.group(1), match.group(2)) if match.group(1) else (match.group(3), match.group(4))
        if not 0 < int(port) < 65536:
            return http_error(writer, 400, 'Bad Request')
        return host, int(port), None
    try:
        url = urlsplit(target)
        port = url.port or 80
    except ValueError:
        return http_error(writer, 400, 'Bad Request')
    if url.scheme.lower() != 'http' or not url.hostname:
        return http_error(writer, 400, 'Bad Request')
    path = (url.path or '/') + ('?' + url.query if url.query else '')
    upgrade = any(n.lower() == 'connection' and 'upgrade' in v.lower() for n, v in headers)
    out = ['%s %s %s' % (method, path, version)]
    if not any(n.lower() == 'host' for n, _ in headers):
        out.append('Host: ' + url.netloc.rpartition('@')[2])
    for name, value in headers:
        low = name.lower()
        if low in STRIP_HEADERS and not (upgrade and low == 'connection'):
            continue
        out.append('%s: %s' % (name, value))
    if not upgrade:
        out.append('Connection: close')
    return url.hostname, port, ('\r\n'.join(out) + '\r\n\r\n').encode('latin-1')


# ---- proxy server

async def proxy_session(reader, writer, cfg):
    active = cfg['active']
    if active[0] >= MAX_SESSIONS:
        writer.close()
        return
    active[0] += 1
    upstream = None
    try:
        peer = writer.get_extra_info('peername')
        if cfg['allowed'] is not None and ipaddress.ip_address(peer[0].split('%')[0]) not in cfg['allowed']:
            return
        tune_socket(writer.get_extra_info('socket'))
        first = await asyncio.wait_for(reader.readexactly(1), HANDSHAKE_TIMEOUT)
        if first == b'\x05':
            request = await asyncio.wait_for(socks_handshake(reader, writer, cfg), HANDSHAKE_TIMEOUT)
            if request is None:
                return
            command, host, port = request
            if command == 3:
                await udp_associate(reader, writer, cfg, peer[0], port)
                return
            try:
                up_reader, upstream = await open_upstream(host, port, cfg)
            except Refused as err:
                writer.write(socks_reply(err.code))
                return
            writer.write(socks_reply(0, upstream.get_extra_info('sockname')))
        else:
            request = await asyncio.wait_for(http_handshake(first, reader, writer, cfg), HANDSHAKE_TIMEOUT)
            if request is None:
                return
            host, port, head = request
            try:
                up_reader, upstream = await open_upstream(host, port, cfg)
            except Refused:
                http_error(writer, 502, 'Bad Gateway')
                return
            if head is None:
                writer.write(b'HTTP/1.1 200 Connection Established\r\n\r\n')
            else:
                upstream.write(head)
        await writer.drain()
        await relay(reader, writer, up_reader, upstream)
    except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError,
            ConnectionError, OSError, ValueError, UnicodeError):
        pass
    finally:
        active[0] -= 1
        for stream in (upstream, writer):
            if stream is not None:
                try:
                    stream.close()
                except (OSError, RuntimeError):
                    pass


def proxy_config(env):
    return {
        'host': env['WGP_WG_IP'],
        'port': int(env['WGP_SOCKS_PORT']),
        'user': env['WGP_SOCKS_USER'].encode('utf-8'),
        'pass': env['WGP_SOCKS_PASS'].encode('utf-8'),
        'allowed': ipaddress.ip_network(env['WGP_SUBNET']) if env.get('WGP_SUBNET') else None,
        'ipv4_only': env.get('WGP_IPV4_ONLY') == '1',
        'active': [0],
        'udp': None,
    }


def start_proxy(loop, cfg):
    server = loop.run_until_complete(asyncio.start_server(
        lambda r, w: proxy_session(r, w, cfg), cfg['host'], cfg['port'], backlog=1024, limit=READ_SIZE))
    try:
        _, cfg['udp'] = loop.run_until_complete(loop.create_datagram_endpoint(
            UdpRelay, local_addr=(cfg['host'], cfg['port'])))
    except OSError:
        cfg['udp'] = None  # TCP proxying still works; UDP ASSOCIATE gets a failure reply
    return server


def cmd_proxy(args):
    env = dict(os.environ)
    if args.env:
        env.update(read_env(args.env))
    cfg = proxy_config(env)
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    try:
        server = start_proxy(loop, cfg)
    except OSError as err:
        die('代理无法监听 %s:%d：%s' % (cfg['host'], cfg['port'], err))
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, loop.stop)
    print('proxy listening on %s:%d (SOCKS5 + HTTP)' % (cfg['host'], cfg['port']), flush=True)
    loop.run_forever()
    server.close()
    loop.run_until_complete(server.wait_closed())


def main(argv=None):
    parser = argparse.ArgumentParser(prog='wgpair.py')
    sub = parser.add_subparsers(dest='command')
    rand = sub.add_parser('rand')
    rand.add_argument('length', type=int)
    pair = sub.add_parser('pair-server')
    pair.add_argument('--env', required=True)
    pair.add_argument('--port', type=int, required=True)
    pair.add_argument('--script')
    pair.add_argument('--timeout', type=int)
    join = sub.add_parser('join')
    join.add_argument('--host', required=True)
    join.add_argument('--port', type=int, required=True)
    join.add_argument('--name', required=True)
    join.add_argument('--pubkey', required=True)
    peers = sub.add_parser('peers')
    peers.add_argument('--env', required=True)
    remove = sub.add_parser('peer-remove')
    remove.add_argument('--env', required=True)
    remove.add_argument('--name', required=True)
    for command in ('proxy', 'socks5'):  # socks5: name used by 0.1.x units
        sub.add_parser(command).add_argument('--env')
    args = parser.parse_args(argv)
    if args.command == 'rand':
        print(rand_token(args.length))
    elif args.command == 'pair-server':
        cmd_pair_server(args)
    elif args.command == 'join':
        cmd_join(args)
    elif args.command == 'peers':
        cmd_peers(args)
    elif args.command == 'peer-remove':
        cmd_peer_remove(args)
    elif args.command in ('proxy', 'socks5'):
        cmd_proxy(args)
    else:
        parser.print_help()
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
PY
}

# ---------------------------------------------------------------- main

main() {
    local command="${1:-}"
    if (($#)); then shift; fi
    case "$command" in
        server) cmd_server "$@" ;;
        join) cmd_join "$@" ;;
        status | info) cmd_status "$@" ;;
        peers) cmd_peers "$@" ;;
        remove-peer) cmd_remove_peer "$@" ;;
        leave) cmd_leave "$@" ;;
        set) cmd_set "$@" ;;
        bbr) cmd_bbr "$@" ;;
        watchdog) require_root; cmd_watchdog ;;
        uninstall) cmd_uninstall "$@" ;;
        '' | -h | --help | help) usage ;;
        -v | --version | version) printf 'wg-pair %s\n' "$VERSION" ;;
        *) printf 'wg-pair: 未知命令 %s；使用 --help 查看帮助。\n' "$command" >&2; exit 2 ;;
    esac
}

main "$@"
