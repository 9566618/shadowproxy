# OpenWrt 网关 WireGuard 教程

在家里的 OpenWrt 网关上搭 WireGuard 服务端，供两类客户端接入：

| 客户端 | 地址段 | 能访问 |
|--------|--------|--------|
| **自己的设备** | `172.16.8.2` – `172.16.8.191` | 内网、网关、互联网 |
| **朋友** | `172.16.8.192/26`（`.193` – `.254`） | 只有互联网 |

网关上装了 ShadowProxy 的话，两类客户端的境外流量都会自动走透明代理，客户端不用另外配置。

> 📌 这里讲的是家里的网关。VPS 之间的多跳隧道用的是另一个脚本，见 [README 的 WireGuard 隧道配置](../README.md#wireguard-隧道配置)。

**适用环境**：OpenWrt 22.03 及以上（fw4 / nftables），命令在 22.03.5 上验证。示例内网为 `192.168.2.0/24`，网关为 `192.168.2.1`，按实际情况替换。隧道网段不能和内网重叠，也尽量避开 `192.168.0.0/24`、`192.168.1.0/24` 这类外面常见的网段。

- [1. 准备](#1-准备)
- [2. 配置服务端](#2-配置服务端)
- [3. 添加自己的设备](#3-添加自己的设备)
- [4. 添加朋友](#4-添加朋友)
- [5. 客户端导入](#5-客户端导入)
- [6. 另一台 OpenWrt 作为客户端](#6-另一台-openwrt-作为客户端)
- [7. 日常管理](#7-日常管理)
- [8. 排查](#8-排查)

## 1. 准备

**确认有公网 IP。** 在网关上执行：

```sh
ifstatus wan | jsonfilter -e '@["ipv4-address"][0].address'
```

如果结果属于 `100.64.0.0/10`、`10.0.0.0/8`、`172.16.0.0/12` 或 `192.168.0.0/16`，说明没有公网 IPv4，外面连不进来。先找运营商要公网 IP；如果是光猫拨号，改成桥接，或在光猫上把 UDP 51820 转发到网关。

**准备域名。** 家宽 IP 会变，用 DDNS（`luci-app-ddns`）把域名指向网关，下文以 `home.example.com` 为例。域名必须直接解析到公网 IP，不能开 Cloudflare 的代理（橙色云朵），它不转发 WireGuard 的 UDP。

**安装软件包：**

```sh
opkg update
opkg install wireguard-tools luci-proto-wireguard qrencode
/etc/init.d/network restart     # 让 netifd 识别新协议，会断网几秒
```

新版 OpenWrt 如果没有 `opkg`，换成 `apk update` 和 `apk add`，包名相同。

## 2. 配置服务端

### 2.1 创建 wg0 接口

```sh
uci set network.wg0=interface
uci set network.wg0.proto='wireguard'
uci set network.wg0.listen_port='51820'
uci -q delete network.wg0.addresses
uci add_list network.wg0.addresses='172.16.8.1/24'
# 已有私钥时保留，换掉它会让所有客户端失效
[ -n "$(uci -q get network.wg0.private_key)" ] || uci set network.wg0.private_key="$(wg genkey)"
uci commit network
```

### 2.2 防火墙：独立的 zone

```sh
# wg0 单独一个 zone，允许访问内网和外网
uci set firewall.wg0=zone
uci set firewall.wg0.name='wg0'
uci set firewall.wg0.network='wg0'
uci set firewall.wg0.input='ACCEPT'
uci set firewall.wg0.output='ACCEPT'
uci set firewall.wg0.forward='ACCEPT'

uci set firewall.wg0_lan=forwarding
uci set firewall.wg0_lan.src='wg0'
uci set firewall.wg0_lan.dest='lan'

uci set firewall.wg0_wan=forwarding
uci set firewall.wg0_wan.src='wg0'
uci set firewall.wg0_wan.dest='wan'

# 放行外网进来的握手
uci set firewall.allow_wireguard=rule
uci set firewall.allow_wireguard.name='Allow-Wireguard'
uci set firewall.allow_wireguard.src='wan'
uci set firewall.allow_wireguard.proto='udp'
uci set firewall.allow_wireguard.dest_port='51820'
uci set firewall.allow_wireguard.target='ACCEPT'
uci commit firewall
```

不要把 `wg0` 直接加进 `wan` 区：`wan` 默认拒绝 input 和 forward，客户端会连 DNS 都用不了。

### 2.3 启动并检查

```sh
ifup wg0; sleep 3
fw4 check && fw4 restart
wg show wg0
```

`wg show` 应显示公钥和 `listening port: 51820`。

> 📌 改防火墙后用 `fw4 restart`，不用 `fw4 reload`。`restart` 会先校验规则，有错就保留现有规则；`reload` 先删状态文件再渲染，中途失败一次，之后每次 `reload` 都会报错退出。

## 3. 添加自己的设备

每台设备用一个独立的 IP 和密钥，不能共用。先查看已分配的地址，选一个没用过的：

```sh
uci show network | grep -E "\.(description|allowed_ips)="
```

然后在网关上执行，改前三行：

```sh
NAME=phone
IP=172.16.8.10
ENDPOINT=home.example.com:51820

umask 077
mkdir -p /root/wg-clients
PRIV=$(wg genkey); PUB=$(echo "$PRIV" | wg pubkey); PSK=$(wg genpsk)

S=$(uci add network wireguard_wg0)
uci set network.$S.description="$NAME"
uci set network.$S.public_key="$PUB"
uci set network.$S.private_key="$PRIV"       # 仅供 LuCI 查看和导出
uci set network.$S.preshared_key="$PSK"
uci set network.$S.persistent_keepalive='25'
uci add_list network.$S.allowed_ips="$IP/32"
uci commit network

# 热加载，其他客户端不掉线
echo "$PSK" > /tmp/psk
wg set wg0 peer "$PUB" preshared-key /tmp/psk allowed-ips "$IP/32" persistent-keepalive 25
rm /tmp/psk

CONF=/root/wg-clients/wg-${IP##*.}.conf
cat > "$CONF" <<CFG
[Interface]
PrivateKey = $PRIV
Address = $IP/32
DNS = 172.16.8.1

[Peer]
PublicKey = $(wg show wg0 public-key)
PresharedKey = $PSK
Endpoint = $ENDPOINT
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
CFG
qrencode -t ansiutf8 < "$CONF"
```

`AllowedIPs` 在两端含义不同，是最容易写错的地方：

| 位置 | 含义 | 应该写 |
|------|------|--------|
| **服务端** `allowed_ips` | 这个客户端可以使用哪些源 IP | 只写它自己的 `/32` |
| **客户端** `AllowedIPs` | 哪些目的地址走隧道 | 全部流量：`0.0.0.0/0, ::/0`<br>只访问家里：`172.16.8.0/24, 192.168.2.0/24` |

全部流量走隧道时，`::/0` 不能省。隧道内只有 IPv4，加上 `::/0` 后，客户端的 IPv6 流量会进隧道并被丢弃，应用随即改用 IPv4；漏掉它，手机流量等双栈网络下的 IPv6 会绕过隧道直连。

**用 LuCI 也可以**：`网络` → `接口` → 编辑 `wg0` → `Peers` 标签页 → `Add peer`，依次点 `Generate new key pair`、`Generate preshared key`，填好 `Allowed IPs`，保存后用 `Generate configuration…` 导出二维码。和命令行有两点不同：

- 保存并应用会重启 `wg0`，所有客户端会短暂掉线。
- 22.03 的 LuCI 导出的配置里**没有 `Address` 和 `DNS`**，导入后要在客户端手工补上，例如 `172.16.8.10/32` 和 `172.16.8.1`。

## 4. 添加朋友

朋友能不能进内网由**网关的防火墙**决定，不取决于客户端配置。客户端的 `AllowedIPs` 对方随时能改，不能当作访问控制。

### 4.1 隔离规则（只需配置一次）

```sh
for r in guest_dns guest_tproxy guest_no_router guest_no_lan guest_no_peers; do
  uci set firewall.$r=rule
  uci set firewall.$r.src='wg0'
  uci set firewall.$r.src_ip='172.16.8.192/26'
  uci set firewall.$r.family='ipv4'
  uci set firewall.$r.proto='all'
  uci set firewall.$r.target='REJECT'
done

# 放行：网关的 DNS
uci set firewall.guest_dns.name='Guest-Allow-DNS'
uci set firewall.guest_dns.dest_ip='172.16.8.1'
uci set firewall.guest_dns.dest_port='53'
uci set firewall.guest_dns.proto='tcp udp'
uci set firewall.guest_dns.target='ACCEPT'

# 放行：被 ShadowProxy 透明代理接管的流量
uci set firewall.guest_tproxy.name='Guest-Allow-TProxy'
uci set firewall.guest_tproxy.mark='0x1'
uci set firewall.guest_tproxy.proto='tcp udp'
uci set firewall.guest_tproxy.target='ACCEPT'

# 拒绝：网关本身、内网、其他 WireGuard 客户端
uci set firewall.guest_no_router.name='Guest-Reject-Router'
uci set firewall.guest_no_lan.name='Guest-Reject-LAN'
uci set firewall.guest_no_lan.dest='lan'
uci set firewall.guest_no_peers.name='Guest-Reject-Peers'
uci set firewall.guest_no_peers.dest='wg0'

uci commit firewall
fw4 check && fw4 restart
```

两条规则容易漏掉：

- **`guest_no_router`**：`192.168.2.1` 是网关自己的地址，访问它走 input 链，只拦 `wg0 → lan` 转发是拦不住的，SSH、LuCI、Samba 等服务都会暴露。
- **`guest_tproxy`**：透明代理把境外流量转给本机的 `sslocal`，这些包同样走 input 链。没有这条放行，上一条会把它们一起拒绝，结果是国内网站正常、境外网站全部打不开。

所以两条放行必须排在 `guest_no_router` **前面**，在 LuCI 里不要拖动它们的顺序。

这些规则只针对 IPv4。朋友在服务端的 `allowed_ips` 只有 IPv4 的 `/32`，WireGuard 会丢弃他发来的 IPv6 包，所以没有缺口。以后如果给朋友分配 IPv6 地址，必须同时补上对应的 IPv6 规则。

### 4.2 部署脚本（只需一次）

在电脑上，从本项目根目录执行：

```sh
ssh root@192.168.2.1 'cat > /root/add_wg_client.sh && chmod 700 /root/add_wg_client.sh' < config/openwrt-add-wg-client.sh
ssh root@192.168.2.1 'mkdir -p /root/wg-clients && echo home.example.com > /root/wg-clients/endpoint'
```

第二行换成自己的域名。外部端口不是 `51820` 时写成 `域名:端口`。

### 4.3 创建

```sh
ssh -t root@192.168.2.1 /root/add_wg_client.sh 张三
```

`-t` 不能省，否则不显示二维码。终端窗口至少要 75 列 × 40 行。

| 用法 | 作用 |
|------|------|
| `add_wg_client.sh <名字>` | 新建，自动分配下一个空闲地址 |
| `add_wg_client.sh <名字> 172.16.8.200` | 新建，指定地址 |
| `add_wg_client.sh show <名字或 IP>` | 重新显示二维码 |

脚本只分配隔离段内的地址；隔离规则缺失、被禁用或没有加载时，会拒绝创建。

> ⚠️ 在 LuCI 里手工添加朋友时，地址必须选在 `.193` – `.254`。选到段外不会有任何提示，但对方能访问整个内网。

### 4.4 验证隔离

让朋友连上后逐项试：

| 测试 | 预期 |
|------|------|
| 打开 `http://192.168.2.1` | 失败 |
| 访问内网里任意一台设备 | 失败 |
| `ping 172.16.8.1` | 失败（网关只对朋友开放 DNS） |
| 打开国内网站、境外网站 | 正常 |

在网关上能看到每条规则的命中计数：

```sh
nft list ruleset | grep Guest-
```

## 5. 客户端导入

配置文件里有私钥，等同于密码，只发给本人。

| 平台 | 方法 |
|------|------|
| **iOS / Android** | 官方 WireGuard App → `+` → 扫描二维码 |
| **Windows / macOS** | 官方客户端 → 从文件导入隧道 |
| **Linux** | 复制到 `/etc/wireguard/wg-home.conf`，执行 `wg-quick up wg-home` |

导出配置文件到电脑：

```sh
ssh root@192.168.2.1 cat /root/wg-clients/wg-193.conf > wg-193.conf
```

文件名就是隧道名，只能用英文、数字和 `_=+.-`，最长 15 个字符。中文文件名会导入失败，所以脚本按 IP 末段命名。

## 6. 另一台 OpenWrt 作为客户端

让异地的 OpenWrt（下称 B）接入，B 下面的设备都能访问家里内网。B 的内网网段不能和家里相同。

先按[第 3 节](#3-添加自己的设备)在家里的网关上创建一个客户端，例如 `172.16.8.20`，再按第 1 节在 B 上安装软件包。然后在 **B** 上执行，四个尖括号的值从 `wg-20.conf` 里取：

```sh
uci set network.wghome=interface
uci set network.wghome.proto='wireguard'
uci set network.wghome.private_key='<PrivateKey>'
uci -q delete network.wghome.addresses
uci add_list network.wghome.addresses='172.16.8.20/32'

uci set network.wghome_peer=wireguard_wghome
uci set network.wghome_peer.public_key='<PublicKey>'
uci set network.wghome_peer.preshared_key='<PresharedKey>'
uci set network.wghome_peer.endpoint_host='<域名>'
uci set network.wghome_peer.endpoint_port='51820'
uci set network.wghome_peer.persistent_keepalive='25'
uci set network.wghome_peer.route_allowed_ips='1'
uci -q delete network.wghome_peer.allowed_ips
uci add_list network.wghome_peer.allowed_ips='172.16.8.0/24'
uci add_list network.wghome_peer.allowed_ips='192.168.2.0/24'
uci commit network

uci set firewall.wghome=zone
uci set firewall.wghome.name='wghome'
uci set firewall.wghome.network='wghome'
uci set firewall.wghome.input='REJECT'
uci set firewall.wghome.output='ACCEPT'
uci set firewall.wghome.forward='REJECT'
uci set firewall.wghome.masq='1'
uci set firewall.wghome.mtu_fix='1'
uci set firewall.lan_wghome=forwarding
uci set firewall.lan_wghome.src='lan'
uci set firewall.lan_wghome.dest='wghome'
uci commit firewall

ifup wghome; sleep 3
fw4 check && fw4 restart
```

`masq` 让 B 下面的设备都以 `172.16.8.20` 的身份访问，家里的网关不需要再加路由。反方向（家里主动访问 B 的内网）不通。

WireGuard 只在接口启动时解析一次域名，家里换 IP 后 B 会一直连旧地址。加一条定时任务，断线后自动重新解析：

```sh
echo '* * * * * /usr/bin/wireguard_watchdog' >> /etc/crontabs/root
/etc/init.d/cron enable
/etc/init.d/cron restart
```

## 7. 日常管理

**查看在线情况**（`latest handshake` 在 3 分钟内即为在线）：

```sh
wg show wg0
```

**删除客户端**，改第一行的 IP：

```sh
IP=172.16.8.193
S=$(uci show network | grep -F ".allowed_ips='$IP/32'" | cut -d. -f2)
uci show network.$S | grep description        # 先确认是要删的那个人
```

```sh
wg set wg0 peer "$(uci get network.$S.public_key)" remove
uci delete network.$S
uci commit network
rm /root/wg-clients/wg-${IP##*.}.conf
```

**把已有客户端改为隔离**：删除旧的，再用脚本新建。只改服务端的 IP 会让对方直接断线，客户端配置也要跟着换。

**备份**：`/etc/config/` 在系统升级时默认保留，`/root/` 不会。把 `/root/wg-clients/` 和 `/root/add_wg_client.sh` 两行加进 `/etc/sysupgrade.conf`。备份文件里有私钥，注意保管。

## 8. 排查

先看 `wg show wg0` 里有没有这个客户端的 `latest handshake`。

### 没有握手

| 检查 | 方法 |
|------|------|
| 域名是否指向当前 IP | `nslookup home.example.com 223.5.5.5`，与 `ifstatus wan` 对比 |
| 握手包是否到达网关 | `nft list chain inet fw4 input_wan \| grep Wireguard`，看客户端连接时计数是否增加 |
| 密钥是否匹配 | 重新导入配置；手工抄写容易出错 |
| 是否开了 fullcone NAT | 部分固件带此选项，会占用 UDP 51820，表现为重启后能连、过一阵又不行。关闭 `wan` 区的 fullcone |

### 有握手，但不通

| 现象 | 原因 |
|------|------|
| 所有网站都打不开 | DNS 不通，或缺少 `wg0 → wan` 的 forwarding |
| 朋友能上国内、上不了境外 | `guest_tproxy` 缺失，或排在了 `guest_no_router` 后面 |
| 自己的设备进不了内网 | IP 落在了隔离段，或客户端 `AllowedIPs` 没有包含内网网段 |
| 手机用流量时境外网站慢或打不开 | 客户端 `AllowedIPs` 缺少 `::/0`，IPv6 流量没进隧道。改为 `0.0.0.0/0, ::/0` |
| LuCI 里 `Generate configuration…` 是灰的 | 这个客户端没有保存 `private_key`，导出功能需要它 |
| 两台设备轮流掉线 | 共用了同一份配置，每台设备要单独创建 |

### 在家正常，出门后连不上

在家里开着隧道时，客户端会把服务端地址更新成内网的 `192.168.2.1`，出门后仍然往这个地址发包。关掉隧道重新打开即可恢复。要避免的话，在客户端的按需连接（On-Demand）里排除家里的 Wi-Fi。
