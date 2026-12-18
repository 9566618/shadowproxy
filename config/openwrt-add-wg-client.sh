#!/bin/sh
# ============================================================
# OpenWrt 网关：创建只能上网、不能进内网的 WireGuard 客户端
#
# 在 OpenWrt 上运行 (fw4 / busybox ash)，部署步骤见 docs/openwrt-wireguard.md
#
# 所有参数都从网关现有配置推导，脚本里没有需要修改的地址：
#   隧道网段、DNS   network.wg0.addresses
#   可分配地址段    firewall.guest_no_lan.src_ip
#   对外域名        /root/wg-clients/endpoint
# ============================================================

IFACE=${WG_IFACE:-wg0}
DIR=${WG_CLIENT_DIR:-/root/wg-clients}
KEEPALIVE=25
# ::/0 不能省：隧道内没有 IPv6，漏掉它时双栈网络下的 IPv6 流量会绕过隧道直连
CLIENT_ALLOWED_IPS="0.0.0.0/0, ::/0"
GUEST_RULES="guest_dns guest_tproxy guest_no_router guest_no_lan guest_no_peers"

die() { echo "错误: $*" >&2; exit 1; }

usage() {
	cat <<'USAGE'
用法:
  add_wg_client.sh <名字> [IP]      新建客户端，省略 IP 时自动取下一个空闲地址
  add_wg_client.sh show <名字|IP>   重新显示二维码

首次使用前先写入对外域名 (端口省略时取 wg0 的监听端口):
  mkdir -p /root/wg-clients && echo home.example.com > /root/wg-clients/endpoint
USAGE
	exit 1
}

# 隧道名只允许 ASCII 且不超过 15 字符，中文文件名无法导入，所以按 IP 末段命名
conf_of() { echo "$DIR/wg-${1##*.}.conf"; }

# 读取隧道网段和隔离段。隔离段以防火墙规则为准，避免脚本和规则写岔
load_net() {
	SERVER_IP=
	for a in $(uci -q get "network.$IFACE.addresses"); do
		case "$a" in *:*) ;; *.*) SERVER_IP=${a%%/*}; break ;; esac
	done
	[ -n "$SERVER_IP" ] || die "network.$IFACE 没有 IPv4 地址"
	NET=${SERVER_IP%.*}

	RANGE=$(uci -q get firewall.guest_no_lan.src_ip)
	[ -n "$RANGE" ] || die "缺少防火墙规则 guest_no_lan，先按教程配置隔离规则"
	bits=${RANGE#*/}
	base=${RANGE%/*}
	base=${base##*.}
	case "$RANGE" in "$NET".*/2[4-9] | "$NET".*/30) ;; *) die "隔离段 $RANGE 应为 $NET.0/24 内的子网，掩码 /24 到 /30" ;; esac
	size=$((1 << (32 - bits)))
	[ $((base % size)) -eq 0 ] || die "隔离段 $RANGE 不是合法的子网起始地址"
	FIRST=$((base + 1))
	LAST=$((base + size - 2))
}

in_range() {
	h=${1#"$NET".}
	case "$h" in "" | *[!0-9]*) return 1 ;; esac
	[ "$h" -ge $FIRST ] && [ "$h" -le $LAST ]
}

ip_used() {
	[ "$1" = "$SERVER_IP" ] && return 0
	uci -q show network | grep -qF "'$1/32'" && return 0
	wg show "$IFACE" allowed-ips | tr '\t ' '\n\n' | grep -qxF "$1/32"
}

# 按名字查隔离段内的客户端，输出 IP；段外的同名客户端不算
guest_ip() {
	uci -q show network | grep -F ".description='$1'" | cut -d. -f2 | while read -r s; do
		a=$(uci -q get "network.$s.allowed_ips")
		a=${a%%/*}
		in_range "$a" && { echo "$a"; break; }
	done
}

# 规则是否真的加载进了 nftables，而不只是写在配置里
rule_live() {
	nft list chain inet fw4 "$1" 2>/dev/null | grep -F "ip saddr $RANGE " |
		grep -qF "!fw4: $(uci -q get "firewall.$2.name")\""
}

check_isolation() {
	zone=$(uci -q get firewall.guest_no_lan.src)
	for r in $GUEST_RULES; do
		[ "$(uci -q get "firewall.$r")" = rule ] || die "缺少防火墙规则 $r，拒绝创建未隔离的客户端"
		[ "$(uci -q get "firewall.$r.src_ip")" = "$RANGE" ] || die "规则 $r 的 src_ip 与 guest_no_lan ($RANGE) 不一致"
		[ "$(uci -q get "firewall.$r.enabled")" != 0 ] || die "规则 $r 已被禁用"
	done
	rule_live "input_$zone" guest_no_router &&
		rule_live "forward_$zone" guest_no_lan &&
		rule_live "forward_$zone" guest_no_peers ||
		die "隔离规则未生效，先执行 fw4 restart"
}

show_qr() {
	[ -f "$1" ] || die "找不到配置文件 $1"
	if [ ! -t 1 ]; then
		echo "当前不是终端，不输出二维码 (ssh 远程执行时加 -t)"
	elif ! command -v qrencode >/dev/null; then
		echo "未安装 qrencode: opkg install qrencode"
	else
		qrencode -t ansiutf8 < "$1"
		echo "二维码含私钥，只发给本人。显示不全就放大窗口 (至少 75 列 x 40 行) 或缩小字号"
	fi
	echo "配置文件: $1"
}

case "${1:-}" in
"" | -h | --help) usage ;;
show)
	[ -n "${2:-}" ] || usage
	load_net
	ip=$2
	case "$ip" in
	"$NET".*) ;;
	*)
		ip=$(guest_ip "$2")
		[ -n "$ip" ] || die "隔离段内没有名为 $2 的客户端"
		;;
	esac
	show_qr "$(conf_of "$ip")"
	exit 0
	;;
esac

NAME=$1
IP=${2:-}

# ---- 检查：全部通过之后才开始改动 ----
case "$NAME" in *[\'\"\\]* | -*) die "名字不能含引号、反斜杠，也不能以 - 开头" ;; esac
load_net
check_isolation
[ -z "$(uci changes network)" ] || die "network 有未提交的改动，先 uci commit network 或 uci revert network"

ENDPOINT=$(cat "$DIR/endpoint" 2>/dev/null)
[ -n "$ENDPOINT" ] || die "未设置对外域名: mkdir -p $DIR && echo home.example.com > $DIR/endpoint"
case "$ENDPOINT" in
*:*) ;;
*) port=$(uci -q get "network.$IFACE.listen_port"); ENDPOINT=$ENDPOINT:${port:-51820} ;;
esac

old=$(guest_ip "$NAME")
[ -z "$old" ] || die "名字 $NAME 已存在 ($old)"
uci -q show network | grep -qF ".description='$NAME'" &&
	echo "注意: 隔离段外另有同名客户端 $NAME，它不受访问限制" >&2

if [ -z "$IP" ]; then
	n=$FIRST
	while [ $n -le $LAST ]; do
		ip_used "$NET.$n" || { IP=$NET.$n; break; }
		n=$((n + 1))
	done
	[ -n "$IP" ] || die "$NET.$FIRST-$LAST 已用完"
else
	in_range "$IP" || die "IP 必须在 $NET.$FIRST-$LAST 内，否则不受隔离规则约束"
	ip_used "$IP" && die "$IP 已被占用"
fi

umask 077
mkdir -p "$DIR"
CONF=$(conf_of "$IP")
[ -e "$CONF" ] && die "$CONF 已存在，确认无用后先删除"

SRV=$(wg show "$IFACE" public-key) && [ -n "$SRV" ] || die "$IFACE 未运行"
PRIV=$(wg genkey) && PUB=$(echo "$PRIV" | wg pubkey) && PSK=$(wg genpsk) || die "生成密钥失败"

# ---- 热加载：不重启接口，其他客户端不掉线 ----
T=$(mktemp) || die "创建临时文件失败"
echo "$PSK" > "$T"
wg set "$IFACE" peer "$PUB" preshared-key "$T" allowed-ips "$IP/32" persistent-keepalive $KEEPALIVE
rc=$?
rm -f "$T"
[ $rc -eq 0 ] || die "wg set 失败"

# ---- 写入配置：重启后仍然有效 ----
# 服务端用不到客户端私钥，存下来是为了能在 LuCI 里查看和导出配置
if ! { s=$(uci add network "wireguard_$IFACE") &&
	uci set "network.$s.description=$NAME" &&
	uci set "network.$s.public_key=$PUB" &&
	uci set "network.$s.private_key=$PRIV" &&
	uci set "network.$s.preshared_key=$PSK" &&
	uci set "network.$s.persistent_keepalive=$KEEPALIVE" &&
	uci add_list "network.$s.allowed_ips=$IP/32" &&
	uci commit network; }; then
	uci revert network
	wg set "$IFACE" peer "$PUB" remove
	die "写入 uci 失败，已回滚"
fi

cat > "$CONF" <<CFG
[Interface]
PrivateKey = $PRIV
Address = $IP/32
DNS = $SERVER_IP

[Peer]
PublicKey = $SRV
PresharedKey = $PSK
Endpoint = $ENDPOINT
AllowedIPs = $CLIENT_ALLOWED_IPS
PersistentKeepalive = $KEEPALIVE
CFG

echo "已创建: $NAME  $IP"
show_qr "$CONF"
