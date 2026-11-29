#!/usr/bin/env bash
# Variables below are referenced inside eval strings passed to check().
# shellcheck disable=SC2034
# End-to-end: Ubuntu endpoint, Debian + Rocky clients, real WireGuard + SOCKS5/HTTP proxy.
# Needs Linux with Docker and a WireGuard-capable kernel; run as root:
#   sudo bash tests/e2e/run.sh        (KEEP=1 keeps the containers for debugging)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../../install.sh"
for d in ubuntu debian rocky; do
    docker build -q -t "wgp-$d" -f "$HERE/Dockerfile.$d" "$HERE" >/dev/null || exit 1
done
NET=wgp-e2e-net
fail=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; return 1; fi; }

cleanup() {
    docker rm -f wgp-srv wgp-deb wgp-rocky >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
}
cleanup
docker network create --subnet 172.29.0.0/24 "$NET" >/dev/null
start() {
    docker run -d --name "$1" --hostname "$1" --network "$NET" --ip "$3" --privileged \
        --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw "$2" >/dev/null
    docker cp "$SRC" "$1:/root/install.sh"
}
start wgp-srv wgp-ubuntu 172.29.0.10
start wgp-deb wgp-debian 172.29.0.20
start wgp-rocky wgp-rocky 172.29.0.30
sleep 5
X() { docker exec "$@"; }

echo '--- endpoint server (background, timeout 10 min)'
X -d wgp-srv bash -c 'bash /root/install.sh server --host 172.29.0.10 --timeout 10 >/root/server.log 2>&1'
for _ in $(seq 1 120); do
    X wgp-srv grep -q '等待节点加入' /root/server.log 2>/dev/null && break
    sleep 2
done
X wgp-srv cat /root/server.log
cmd="$(X wgp-srv grep -m1 '^bash -c ' /root/server.log)"
short="$(X wgp-srv grep -m1 '^wg-pair join ' /root/server.log)"
token="${short##* }"
check 'endpoint printed one-line join command' '[[ -n "$cmd" && -n "$token" ]]'

echo '--- debian join via printed one-liner (downloads script from endpoint)'
X wgp-deb bash -c "$cmd"; check 'debian join exit 0' '[[ $? -eq 0 ]]'
echo '--- rocky join'
X wgp-rocky bash -c "$cmd"; check 'rocky join exit 0' '[[ $? -eq 0 ]]' ||
    X wgp-rocky bash -c 'journalctl -u "wg-quick@*" --no-pager -o cat | tail -30; uname -r
        ls -l /usr/sbin/ip; getfattr -d -m - /usr/sbin/ip 2>&1; ip -V
        systemd-run --wait --pipe /usr/sbin/ip -V; systemd-run --wait --pipe cat /proc/self/attr/current
        systemctl cat wg-quick@.service'

socks="$(X wgp-deb bash -c "sed -n 's/^# wg-pair socks: //p' /etc/wireguard/wgp-*.conf")"
echo "socks=$socks"
proxy="socks5h://${socks#socks5://}"
check 'debian: socks5 reaches endpoint (http on pair port)' \
    'X wgp-deb curl -s -o /dev/null -w "%{http_code}" -x "$proxy" http://172.29.0.10:51821/x | grep -q 404'
check 'rocky: socks5 works' \
    'X wgp-rocky curl -s -o /dev/null -w "%{http_code}" -x "$proxy" http://172.29.0.10:51821/x | grep -q 404'
http="$(X wgp-deb bash -c "sed -n 's/^# wg-pair http: //p' /etc/wireguard/wgp-*.conf")"
echo "http=$http"
check 'join recorded http proxy' '[[ "$http" = "http://${socks#socks5://}" ]]'
check 'debian: http proxy forwards plain http'     'X wgp-deb curl -s -o /dev/null -w "%{http_code}" -x "$http" http://172.29.0.10:51821/x | grep -q 404'
check 'debian: http proxy CONNECT tunnel'     'X wgp-deb curl -s -o /dev/null -w "%{http_code}" -p -x "$http" http://172.29.0.10:51821/x | grep -q 404'
check 'http proxy without auth gets 407'     'X wgp-deb curl -s -o /dev/null -w "%{http_code}" -x "http://${socks##*@}" http://172.29.0.10:51821/x | grep -q 407'
check 'watchdog timer enabled on client' 'X wgp-deb systemctl is-enabled -q wg-pair-watchdog.timer'
check 'watchdog runs cleanly' 'X wgp-deb systemctl start wg-pair-watchdog.service'
check 'proxy writes no stdout to journal'     '! X wgp-srv journalctl -u wg-pair-proxy --no-pager -o cat | grep -q "listening"'
check 'wrong socks password rejected' \
    '! X wgp-deb curl -s -m 5 -x "socks5h://bad:bad@${socks##*@}" http://172.29.0.10:51821/x'
srvip="${socks##*@}"; srvip="${srvip%:*}"
check 'socks not reachable on public address' \
    '! X wgp-deb curl -s -m 5 -x "socks5h://${socks#socks5://}" http://x 2>/dev/null --proxy "socks5h://${socks#socks5://}" >/dev/null; ! X wgp-deb timeout 3 bash -c "exec 3<>/dev/tcp/172.29.0.10/${socks##*:}"'
check 'bad token rejected' '! X wgp-deb wg-pair join 172.29.0.10:51821 AAAAAAAAAAAAAAAAAAAAAAAA 2>&1 | grep -q 已连接'

echo '--- re-join is idempotent'
ip1="$(X wgp-deb bash -c "grep ^Address /etc/wireguard/wgp-*.conf")"
X wgp-deb wg-pair join 172.29.0.10:51821 "$token" >/dev/null
ip2="$(X wgp-deb bash -c "grep ^Address /etc/wireguard/wgp-*.conf")"
check 'rejoin keeps address' '[[ "$ip1" = "$ip2" ]]'
check 'endpoint has 2 peers' '[[ $(X wgp-srv grep -c "^# wg-pair peer:" /etc/wireguard/wgp-srv.conf) -eq 2 ]]'

echo '--- stop pairing (SIGINT), services persist'
X wgp-srv pkill -INT -f 'wgpair.py pair-server'; sleep 2
X wgp-srv tail -3 /root/server.log
check 'pair port closed' '! X wgp-deb timeout 3 bash -c "exec 3<>/dev/tcp/172.29.0.10/51821"'
check 'socks still works after pairing closed' \
    'X wgp-deb curl -s -m 5 -o /dev/null -x "$proxy" http://172.29.0.10:1/ ; X wgp-deb timeout 3 bash -c "exec 3<>/dev/tcp/$srvip/${socks##*:}"'

echo '--- reboot survival: restart services'
X wgp-srv systemctl restart wg-quick@wgp-srv
sleep 3
check 'proxy back after wg restart (BindsTo)' 'X wgp-srv systemctl is-active -q wg-pair-proxy'
check 'tunnel recovers' 'X wgp-deb bash -c "for i in \$(seq 15); do timeout 2 bash -c \"exec 3<>/dev/tcp/$srvip/${socks##*:}\" 2>/dev/null && exit 0; sleep 1; done; exit 1"'

echo '--- wg-pair set: proxy password and WireGuard port'
X wgp-srv wg-pair set --proxy-pass NewPass123 --wg-port 51830 -y
user="${socks#socks5://}"; user="${user%%:*}"
check 'new proxy password works'     'X wgp-deb bash -c "for i in \$(seq 30); do curl -s -m 3 -o /dev/null -w %{http_code} -x socks5h://$user:NewPass123@$srvip:${socks##*:} http://172.29.0.10:1/ ; timeout 2 bash -c \"exec 3<>/dev/tcp/$srvip/${socks##*:}\" 2>/dev/null && exit 0; sleep 1; done; exit 1"'
check 'old proxy password rejected'     '! X wgp-deb curl -s -m 5 -x "$proxy" http://172.29.0.10:51821/x'
check 'client follows new wg port'     'X wgp-deb bash -c "for i in \$(seq 60); do wg show all endpoints | grep -q :51830 && exit 0; sleep 2; done; exit 1"'
X wgp-deb systemctl start wg-pair-watchdog.service
check 'watchdog persisted new wg port' 'X wgp-deb bash -c "grep -q \"^Endpoint = .*:51830\" /etc/wireguard/wgp-*.conf"'

echo '--- status / peers / remove / leave / uninstall'
X wgp-srv wg-pair status
X wgp-deb wg-pair status
X wgp-srv wg-pair remove-peer wgp-rocky
check 'endpoint has 1 peer' '[[ $(X wgp-srv grep -c "^# wg-pair peer:" /etc/wireguard/wgp-srv.conf) -eq 1 ]]'
X wgp-rocky bash -c 'wg-pair leave "$(sed -n "s/^# wg-pair endpoint: //p" /etc/wireguard/wgp-*.conf)"'
check 'rocky conf removed' '! X wgp-rocky bash -c "ls /etc/wireguard/wgp-*.conf" 2>/dev/null'
X wgp-srv wg-pair uninstall -y
check 'endpoint clean' '! X wgp-srv bash -c "ls /etc/wireguard/wgp-srv.conf /etc/wg-pair /usr/local/bin/wg-pair" 2>/dev/null'
check 'proxy unit gone' '! X wgp-srv systemctl is-active -q wg-pair-proxy'
X wgp-deb wg-pair uninstall -y
check 'client watchdog removed' '! X wgp-deb test -e /etc/systemd/system/wg-pair-watchdog.timer'

[[ "${KEEP:-0}" = 1 ]] || cleanup
echo "RESULT fail=$fail"
exit $fail
