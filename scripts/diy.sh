#!/bin/bash
set -e

error_exit() { echo "ERR: $1" >&2; exit 1; }

_escape_uci() { printf '%s' "$1" | sed "s/'/'\\\\''/g"; }

is_valid_ipv4() {
    local o1 o2 o3 o4
    IFS='.' read -r o1 o2 o3 o4 <<< "$1"
    for o in "$o1" "$o2" "$o3" "$o4"; do
        case "$o" in ''|*[!0-9]*) return 1 ;; esac
        [ "$o" -le 255 ] || return 1
    done
    case "$o1" in 0|127) return 1 ;; 169) [ "$o2" = "254" ] && return 1 ;; esac
    { [ "$o4" -eq 0 ] || [ "$o4" -eq 255 ]; } && return 1
    return 0
}

# 源码补丁：fuzz 命中一律 fail-fast（锚点漂移静默命中不可信）；soft=1 时上下文不符返回 2 由调用方判断是否让位
_apply_src_patch() {
    local name="$1" patch="$2" target="$3" soft="${4:-0}"
    local log="/tmp/.diy_patch_$$.log"
    [ -f "$patch" ] || error_exit "未找到 $name 补丁: $patch"
    [ -d "$target" ] || error_exit "未找到 $name 目标目录: $target（源码未就绪？）"
    if patch -p1 --reverse --dry-run -d "$target" < "$patch" >/dev/null 2>&1; then
        echo "[diy] $name 已应用，跳过"
    elif patch -p1 --dry-run -d "$target" < "$patch" >"$log" 2>&1 && ! grep -qi fuzz "$log"; then
        patch -p1 -d "$target" < "$patch"
        echo "[diy] applied $name -> $target"
    elif grep -qi fuzz "$log" 2>/dev/null; then
        cat "$log" >&2 2>/dev/null || true
        error_exit "$name 补丁 fuzz 命中（上下文漂移，锚点不可信），拒绝应用（详见 $patch）"
    elif [ "$soft" = "1" ]; then
        return 2
    else
        cat "$log" >&2 2>/dev/null || true
        error_exit "$name 补丁上下文不符，未应用（详见 $patch）；上游漂移需重新核对补丁"
    fi
}

# DPI 补丁自检闸门：skb_tail_pointer 须真实落入源码；Makefile 无 PKG_RELEASE，touch 防复用旧 .o 静默产出未打补丁 .ko
_gate_dpi_patch() {
    local tag="$1" src="$2" mk="$3"
    [ -f "$src" ] || error_exit "$tag 源码缺失: $src"
    grep -q skb_tail_pointer "$src" || error_exit "$tag DPI 补丁未生效：$src 缺 skb_tail_pointer 钳制 → 内核越界读将 panic"
    touch "$mk" 2>/dev/null || true
    echo "[diy] $tag 补丁自检通过，已 touch Makefile 强制重编"
}

DEF_MAIN_IP="10.10.10.1"
DEF_BYPASS_IP="10.10.10.2"
SUBNET_MASK="255.255.255.0"
DNS_MAIN="223.5.5.5"
DNS_BACKUP="223.6.6.6"

VERSION="" PHASE="" PROFILE_TYPE="" FEEDS_SRC="" FILES_DIR_NAME="files"
NO_ADGH=0 WITH_OC=0 WITH_OAF=0
CUSTOM_IP="" CUSTOM_GATEWAY="" PPPOE_USERNAME="" PPPOE_PASSWORD="" ROOT_PASSWORD=""

while [ $# -gt 0 ]; do
    case "$1" in
        -v|--version) VERSION="$2"; shift 2 ;;
        -p|--phase)   PHASE="$2"; shift 2 ;;
        -t|--type)    PROFILE_TYPE="$2"; shift 2 ;;
        --ip)         CUSTOM_IP="$2"; shift 2 ;;
        --gateway)    CUSTOM_GATEWAY="$2"; shift 2 ;;
        --pppoe-user) PPPOE_USERNAME="$2"; shift 2 ;;
        --pppoe-pass) PPPOE_PASSWORD="$2"; shift 2 ;;
        --root-pass)  ROOT_PASSWORD="$2"; shift 2 ;;
        --no-adgh)   NO_ADGH=1; shift ;;
        --with-oaf)  WITH_OAF=1; shift ;;
        --with-oc)   WITH_OC=1; shift ;;
        --feeds)     FEEDS_SRC="$2"; shift 2 ;;
        --files-dir) FILES_DIR_NAME="$2"; shift 2 ;;
        *) error_exit "未知参数 $1" ;;
    esac
done

[ -n "$VERSION" ] && [ -n "$PHASE" ] || error_exit "必填 --version / --phase"
[ "$PHASE" = "after" ] && [ -z "$PROFILE_TYPE" ] && error_exit "after阶段必须指定 --type full/bypass"
case "$PROFILE_TYPE" in ""|bypass|full) ;; *) error_exit "--type 仅支持 bypass / full" ;; esac

if [ "$PROFILE_TYPE" = "bypass" ]; then
    # 旁路由：--ip=本机LAN IP(默认.2)，--gateway=上游主路由(默认.1)
    [ -z "$CUSTOM_IP" ] && CUSTOM_IP="$DEF_BYPASS_IP"
    [ -z "$CUSTOM_GATEWAY" ] && CUSTOM_GATEWAY="$DEF_MAIN_IP"
    is_valid_ipv4 "$CUSTOM_IP" || error_exit "非法旁路由IP: $CUSTOM_IP"
    is_valid_ipv4 "$CUSTOM_GATEWAY" || error_exit "非法旁路由网关: $CUSTOM_GATEWAY"
    [ -n "$PPPOE_USERNAME" ] || [ -n "$PPPOE_PASSWORD" ] && error_exit "旁路由不支持PPPoE，请使用 --type full"
elif [ "$PROFILE_TYPE" = "full" ]; then
    [ -z "$CUSTOM_IP" ] && CUSTOM_IP="$DEF_MAIN_IP"
    is_valid_ipv4 "$CUSTOM_IP" || error_exit "非法路由IP: $CUSTOM_IP"
    # 主路由：--gateway 可选(双路由填旁路由 IP，单路由留空)
    [ -n "$CUSTOM_GATEWAY" ] && { is_valid_ipv4 "$CUSTOM_GATEWAY" || error_exit "非法旁路由IP: $CUSTOM_GATEWAY"; }
fi

if [ -n "$PPPOE_USERNAME" ] || [ -n "$PPPOE_PASSWORD" ]; then
    [ -z "$PPPOE_USERNAME" ] || [ -z "$PPPOE_PASSWORD" ] && error_exit "PPPoE账号密码必须成对传入"
fi

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)
PROJECT_ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)
[ -d "$PROJECT_ROOT" ] || error_exit "无法定位项目根目录: $PROJECT_ROOT"

case "$PHASE" in
before)
    echo "[diy] before: $VERSION"
    if [ -n "$FEEDS_SRC" ]; then
        FEED_CONF_SRC="$FEEDS_SRC"
    else
        FEED_CONF_SRC="$PROJECT_ROOT/feeds/$VERSION.conf"
    fi
    [ -f "$FEED_CONF_SRC" ] || error_exit "缺失feed配置: $FEED_CONF_SRC"
    rm -f feeds.conf
    cp "$FEED_CONF_SRC" feeds.conf

    ;;

oaf)
    # 上游 read_skb 已重写自带范围校验(2026-10)，但 parse_flow_proto 仍无 skb 尾钳制——
    # dpi_* 循环直接读 l4_data 不经 read_skb，越界读 panic 风险仍在，补丁仅剩该钳制。
    # OAF 克隆后才可调用（before 阶段源码尚不存在）；上游追 master 浮动头，apply 失败时若
    # 上游已自带钳制则让位，否则 fail-fast。
    echo "[diy] oaf: 应用 DPI bounds 补丁"
    OAF_DIR="$PROJECT_ROOT/openwrt/package/OpenAppFilter/oaf"
    if ! _apply_src_patch "OAF DPI bounds" "$PROJECT_ROOT/patches/oaf/oaf-dpi-skb-bounds.patch" "$OAF_DIR" 1; then
        if grep -Eq 'skb_tail_pointer|tail - ipp|pskb_may_pull' "$OAF_DIR/src/fwx_main.c" 2>/dev/null; then
            echo "[diy][warn] 上游 OAF fwx_main.c 已自带 skb 边界钳制，DPI 补丁跳过（上游已修复，自动让位）"
        else
            error_exit "OAF DPI bounds 补丁上下文不符且上游未自带钳制（详见 $PROJECT_ROOT/patches/oaf/oaf-dpi-skb-bounds.patch）；OAF 版本漂移需重新核对"
        fi
    else
        _gate_dpi_patch "OAF" "$OAF_DIR/src/fwx_main.c" "$OAF_DIR/Makefile"
    fi
    ;;

ruby)
    # ruby YJIT 解耦：默认拉起 rust/host（rustc LLVM 404 致构建挂）；OpenClash 依赖 ruby 不可选，仅 WITH_OC 时调用
    echo "[diy] ruby: 解耦 YJIT 与 rust/host（x86_64/aarch64）"
    RUBY_DIR="$PROJECT_ROOT/openwrt/feeds/packages/lang/ruby"
    if [ -d "$RUBY_DIR" ]; then
        # 去掉 RUBY_ENABLE_YJIT:rust/host 依赖，仅留 ruby/host（# 作分隔符避斜杠）
        sed -i -E 's#(PKG_BUILD_DEPENDS:=ruby/host) RUBY_ENABLE_YJIT:rust/host#\1#' "$RUBY_DIR/Makefile"
        # 删 x86_64/aarch64 默认开 YJIT（defconfig 不再翻 =y）
        sed -i -E '/^[[:space:]]*default y if x86_64\|\|aarch64[[:space:]]*$/d' "$RUBY_DIR/Makefile"
        echo "[diy] ruby: 已解耦 YJIT（Makefile 依赖 + default 均清除）"
    else
        echo "[diy] WARN: 未找到 $RUBY_DIR（feeds update 是否已执行？），跳过 ruby YJIT 解耦" >&2
    fi
    ;;

themes)
    # 须在 feeds update -a 后运行。argon/bootstrap 统一处理：
    #  标题用 ucode {{ }}（.ut）；footer 仅隐藏不删 DOM，保 #modemenu 防侧边栏不渲染。
    echo "[diy] themes: 处理 argon/bootstrap 主题标题与 footer"
    OPENWRT_DIR="$PROJECT_ROOT/openwrt"
    _LUCIF_DIR="$OPENWRT_DIR/feeds/luci"
    python3 - "$_LUCIF_DIR" <<'PY'
import sys, os, re, glob
luci_dir = sys.argv[1]

# .ut 是 ucode 模板，标题一律 {{ }}；变量按主题上下文取：
# bootstrap header.ut 用 boardinfo.hostname，argon head_meta.ut 用 hostname。
TITLE_TMPL = "<title>{{ striptags(%s .. (node?.title ? ' - ' .. striptags(node.title) : '')) }} - LuCI</title>"
# 隐藏 footer 但保留 DOM（整串用于重复构建去重）
HIDE_CSS = '<style id="leenwrt-hide-footer">footer{display:none!important}</style>'

def fix_title(path):
    s0 = open(path, encoding='utf-8').read()
    if '<title' not in s0:
        return
    if 'boardinfo' in s0:
        title = TITLE_TMPL % "(boardinfo.hostname or '?')"
    elif 'hostname' in s0:
        title = TITLE_TMPL % "(hostname or '?')"
    else:
        print("[diy] 跳过（无 hostname 上下文）: " + path)
        return
    s, n = re.subn(r'<title[^>]*>.*?</title>', title, s0, count=1, flags=re.S)
    if not n:
        print("[diy] 未找到 <title>: " + path)
        return
    if HIDE_CSS not in s:
        s = s.replace(title, title + "\n    " + HIDE_CSS, 1)  # 紧跟 </title> 注入，不依赖 </head>
    if s != s0:
        open(path, 'w', encoding='utf-8').write(s)
        print("[diy] 标题+footer隐藏已应用: " + path)
    else:
        print("[diy] 已是最新(无变更): " + path)

for p in glob.glob(os.path.join(luci_dir, 'themes', '**', 'luci-theme-*'), recursive=True):
    if os.path.isdir(p):
        for t in glob.glob(os.path.join(p, '**', '*.ut'), recursive=True):
            fix_title(t)
PY
    ;;

after)
    echo "[diy] after: $PROFILE_TYPE"
    case "$FILES_DIR_NAME" in
      /*) FB_DIR="$FILES_DIR_NAME" ;;
      *)  FB_DIR="$PROJECT_ROOT/$FILES_DIR_NAME" ;;
    esac
    OUT="$FB_DIR/etc/uci-defaults/99-custom.sh"
    mkdir -p "$(dirname "$OUT")"
    rm -f "$OUT"

    ip_esc=$(_escape_uci "$CUSTOM_IP")

    # ===== 公共配置块（各 profile 按需引用） =====
    IP_FORWARD_LN='grep -q '\''net.ipv4.ip_forward=1'\'' /etc/sysctl.conf || echo '\''net.ipv4.ip_forward=1'\'' >> /etc/sysctl.conf'

    # full：LAN 静态地址
    LAN_STATIC_BLK=$(cat <<EOF
uci -q delete network.lan6
uci set network.lan.ip6assign='64'
uci set network.lan.proto='static'
uci set network.lan.ipaddr='$ip_esc'
uci set network.lan.netmask='$SUBNET_MASK'
uci commit network
EOF
)

    # bypass/full 共用：OpenClash Meta/redir-host 配置
    OC_CONFIG_BLK=$(cat <<'EOF'
uci -q get openclash.config.core_type >/dev/null || uci set openclash.config=openclash
uci set openclash.config.core_type='Meta'
uci set openclash.config.core_version='linux-amd64'
uci set openclash.config.enable_redirect_dns='0'
uci set openclash.config.en_mode='redir-host'
uci set openclash.config.enable_meta_sniffer='1'
uci set openclash.config.enable_meta_sniffer_pure_ip='1'
uci set openclash.config.enable_meta_sniffer_custom='1'
uci commit openclash
EOF
)

    # ADGH 仅 enable：真正启动由 boot 后 interface-up trigger 驱动（uci-defaults 阶段接口未 up，不提前拉起服务）
    ADGH_ENABLE_BLK=$(cat <<'EOF'
chmod 755 /etc/init.d/adguardhome
/etc/init.d/adguardhome enable
EOF
)
    # dns-balance 常驻自愈合：按 ADGH/OC 监听态布/撤劫持表并管理 dnsmasq 上游（关闭即回退公网不断网）
    DNS_BALANCE_ENABLE_BLK=$(cat <<'EOF'
chmod 755 /etc/init.d/dns-balance
/etc/init.d/dns-balance enable
EOF
)

    # 主路由双路由：--gateway=旁路由IP 写入 dns_hijack_bypass_ip 防二次劫持；单路由/旁路由留空=全量劫持。
    BYPASS_IP=""
    [ "$PROFILE_TYPE" = "full" ] && BYPASS_IP="$CUSTOM_GATEWAY"
    BYPASS_IP_UCI_BLK=""
    [ -n "$BYPASS_IP" ] && BYPASS_IP_UCI_BLK=$(cat <<EOF
uci -q delete adguardhome.config.dns_hijack_bypass_ip
uci set adguardhome.config.dns_hijack_bypass_ip='$(_escape_uci "$BYPASS_IP")'
EOF
)

    # full：LAN 三态 ACCEPT(上游默认 input=REJECT 会挡 LuCI) + lan->wan 转发 + wan NAT6
    LAN_FORWARD_BLK=$(cat <<'EOF'
LAN_FW=$(zget lan)
[ -n "$LAN_FW" ] && {
    uci set ${LAN_FW}.input='ACCEPT'
    uci set ${LAN_FW}.output='ACCEPT'
    uci set ${LAN_FW}.forward='ACCEPT'
}
WAN_FW=$(zget wan)
[ -n "$WAN_FW" ] && {
    uci set ${WAN_FW}.mtu_fix='1'
    # masq6：masq 仅 IPv4，NAT6 须用原生 zone 选项（手写 include 会令 fw4 整表不生成→全断网）
    uci set ${WAN_FW}.masq6='1'
    # ipv6=auto 建 wan_6 接管 IPv6 出向，显式纳入 wan 区确保 NAT6/转发覆盖
    [ "$(uci get network.wan.ipv6 2>/dev/null)" = "auto" ] && uci add_list ${WAN_FW}.network='wan_6'
}
reset_fwd
EOF
)

    # full：启用 UPnP/IGD 并绑 lan->wan（miniupnpd 已编入镜像）
    UPNP_BLK=$(cat <<'EOF'
uci -q get upnpd.config >/dev/null || uci set upnpd.config=upnpd
uci set upnpd.config.enabled='1'
uci set upnpd.config.internal_iface='lan'
uci set upnpd.config.external_iface='wan'
# secure_mode=0：放宽端口映射安全限制，避免老设备 UPnP 映射被丢弃；miniupnpd 仅监听 lan 不外泄
uci set upnpd.config.secure_mode='0'
uci commit upnpd
/etc/init.d/miniupnpd enable
EOF
)

    # full：DHCP 配置（范围、RA、下发单 DNS 等）
    DHCP_BLK=$(cat <<EOF
uci -q delete dhcp.lan.dhcp_option
uci add_list dhcp.lan.dhcp_option='6,$ip_esc'
uci set dhcp.lan.start='11'
uci set dhcp.lan.limit='149'
uci set dhcp.lan.dhcpv6='server'
uci set dhcp.lan.ra='server'
# 通告本机为 IPv6 默认网关（否则客户端有地址无路由）
uci set dhcp.lan.ra_default='1'
uci -q set dhcp.@dnsmasq[0].rebind_protection='0'
uci set dhcp.@dnsmasq[0].sequential_ip='1'
uci commit dhcp
EOF
)

    # 主路由端口：WAN 锁 eth1（本机物理前口映射为 eth1，非 eth0）；其余 eth* 桥 br-lan
    if [ "$PROFILE_TYPE" = "full" ]; then
        if [ -n "$PPPOE_USERNAME" ]; then
            u=$(_escape_uci "$PPPOE_USERNAME"); p=$(_escape_uci "$PPPOE_PASSWORD")
            WAN_BLK=$(cat <<EOT
uci set network.wan.proto='pppoe'
uci set network.wan.username='$u'
uci set network.wan.password='$p'
uci set network.wan.ipv6='auto'
uci set network.wan.peerdns='1'
uci set network.wan.device='eth1'
# PPPoE MTU 1492：MSS 钳制由 firewall wan zone mtu_fix 负责(见 LAN_FORWARD_BLK)
# 删库存 wan6：ipv6=auto 已自动建 wan_6 取 PD；手工 wan6 的 device=@wan 指向 eth1 而非 pppoe-wan，拿不到 PD
uci -q delete network.wan6
EOT
)
        else
            WAN_BLK=$(cat <<EOT
uci set network.wan.proto='dhcp'
uci set network.wan.device='eth1'
uci set network.wan.peerdns='1'
# 上游 wan6 硬编码 ethX，须 @wan 跟随改后的 eth1
uci set network.wan6.device='@wan'
uci set network.wan6.proto='dhcpv6'
uci set network.wan6.reqaddress='try'
uci set network.wan6.reqprefix='auto'
EOT
)
        fi
        # 端口：eth1=WAN 不进桥；其余 eth* 桥接 br-lan 作 LAN
        PORT_BLK=$(cat <<'EOT'
_lan_eth=$(ls /sys/class/net 2>/dev/null | grep -E '^eth[0-9]+$' | grep -v '^eth1$' | sed 's/^eth//' | sort -n | sed 's/^/eth/')
rebuild_brlan "$_lan_eth"
EOT
)
    fi

    echo '#!/bin/sh' > "$OUT"
    echo "logger -t uci-defaults \"开始应用${PROFILE_TYPE}配置\"" >> "$OUT"
    # 生成脚本内复用的辅助函数
    cat >> "$OUT" <<'EOT'
# 防火墙 zone 为匿名段，按 name 反查段名（uci get firewall.wan 取不到）
zget(){ uci show firewall 2>/dev/null | sed -n "s/^\(firewall\.[^.]*\)\.name='$1'\$/\1/p"; }
# 清空并重建 lan->wan 转发
reset_fwd(){
  _i=0; while [ $_i -lt 16 ] && uci -q delete firewall.@forwarding[0]; do _i=$((_i+1)); done
  uci add firewall forwarding
  uci set firewall.@forwarding[-1].src='lan'
  uci set firewall.@forwarding[-1].dest='wan'
}
# 重建 br-lan：删既有同名桥，桥接给定网口列表
rebuild_brlan(){
  for _d in $(uci show network 2>/dev/null | sed -n "s/^\(network\.[^.]*\)\.name='br-lan'\$/\1/p"); do
    uci -q delete "$_d"
  done
  uci set network.br_lan=device
  uci set network.br_lan.name='br-lan'
  uci set network.br_lan.type='bridge'
  uci -q delete network.br_lan.ports
  for _e in $1; do uci add_list network.br_lan.ports="$_e"; done
  uci set network.lan.device='br-lan'
  uci -q delete network.lan.type
  uci -q delete network.lan.ports
  uci -q delete network.lan.ifname
  uci commit network
}
EOT

    if [ "$PROFILE_TYPE" = "bypass" ]; then
        gw_esc=$(_escape_uci "$CUSTOM_GATEWAY")
        # OC/ADGH 按编译开关独立注入（上游/劫持表由 dns-balance 全权管理）
        BYPASS_OC_ADGH_BLK=""
        if [ "$WITH_OC" = "1" ]; then
            BYPASS_OC_ADGH_BLK="${BYPASS_OC_ADGH_BLK}${OC_CONFIG_BLK}
"
        fi
        if [ "$NO_ADGH" != "1" ]; then
            BYPASS_OC_ADGH_BLK="${BYPASS_OC_ADGH_BLK}${ADGH_ENABLE_BLK}
uci set adguardhome.config.dns_hijack='1'
$BYPASS_IP_UCI_BLK
uci commit adguardhome
"
        fi
        cat >> "$OUT" <<EOT
$IP_FORWARD_LN
uci set network.lan.proto='static'
uci set network.lan.ipaddr='$ip_esc'
uci set network.lan.netmask='$SUBNET_MASK'
uci set network.lan.gateway='$gw_esc'
uci -q delete network.lan.dns
uci add_list network.lan.dns='$DNS_MAIN'
uci add_list network.lan.dns='$DNS_BACKUP'
uci -q delete network.lan6
uci -q delete network.wan
uci -q delete network.wan6
uci commit network

# 旁路由：全口 LAN 桥接 br-lan（可插任意口）
_fw_all=\$(ls /sys/class/net 2>/dev/null | grep -E '^eth[0-9]+\$' | sed 's/^eth//' | sort -n | sed 's/^/eth/')
[ -n "\$_fw_all" ] && rebuild_brlan "\$_fw_all"

        uci set dhcp.lan.ignore='1'
        uci -q set dhcp.@dnsmasq[0].rebind_protection='0'
        uci commit dhcp

LAN_FW=\$(zget lan)
[ -n "\$LAN_FW" ] && {
    uci set \${LAN_FW}.masq='1'
    uci set \${LAN_FW}.mtu_fix='1'
}
WAN_FW=\$(zget wan)
[ -n "\$WAN_FW" ] && {
    uci -q delete \${WAN_FW}.network
    uci set \${WAN_FW}.masq='0'
}
reset_fwd
uci commit firewall

$BYPASS_OC_ADGH_BLK
EOT
    elif [ "$PROFILE_TYPE" = "full" ]; then
        cat >> "$OUT" <<EOT
$WAN_BLK
$PORT_BLK
$LAN_STATIC_BLK

$IP_FORWARD_LN

$DHCP_BLK
$LAN_FORWARD_BLK
$UPNP_BLK
EOT
        # OC/ADGH 配置按编译开关注入
        if [ "$WITH_OC" = "1" ]; then
            cat >> "$OUT" <<EOT
$OC_CONFIG_BLK
EOT
        fi
        if [ "$NO_ADGH" != "1" ]; then
            # dns_hijack 固定强劫持；旁路由 bypass_ip 防二次劫持。ADGH 关闭由 dns-hijack/dns-balance 自检回退公网
            cat >> "$OUT" <<EOT
$ADGH_ENABLE_BLK
uci set adguardhome.config.dns_hijack='1'
$BYPASS_IP_UCI_BLK
uci commit adguardhome
EOT
        fi
    fi

    # dns-balance 启用 + 静态兜底：两 profile 共用（ADGH 或 OC 任一存在即启用；皆无则 dns-balance 不接管，静态公网 DNS 防 dnsmasq 无上游）
    if [ "$WITH_OC" = "1" ] || [ "$NO_ADGH" != "1" ]; then
        cat >> "$OUT" <<EOT
$DNS_BALANCE_ENABLE_BLK
EOT
    fi
    if [ "$WITH_OC" != "1" ] && [ "$NO_ADGH" = "1" ]; then
        cat >> "$OUT" <<EOT
uci -q delete dhcp.@dnsmasq[0].port
uci set dhcp.@dnsmasq[0].noresolv='1'
uci set dhcp.@dnsmasq[0].dns_redirect='0'
uci set dhcp.@dnsmasq[0].strictorder='1'
uci -q delete dhcp.@dnsmasq[0].server
uci add_list dhcp.@dnsmasq[0].server='$DNS_MAIN'
uci add_list dhcp.@dnsmasq[0].server='$DNS_BACKUP'
uci commit dhcp
EOT
    fi

    # OAF(DPI)依赖 conntrack，与流卸载冲突致连接不稳/过滤失效，勾选 OAF 时关软件流卸载。
    # OAF 出厂配置不在此注入：/etc/config/fwx 由 appfilter init(S96) 首启 ensure_default_configs 创建，
    # 且默认已 appfilter.enable=1、work_mode=0；本脚本在 uci-defaults(S10) 执行时 fwx 尚不存在。
    FLOFF=1; [ "$WITH_OAF" = "1" ] && FLOFF=0
    cat >> "$OUT" <<EOT
uci set firewall.@defaults[0].flow_offloading='$FLOFF'
# x86 网卡无硬件流卸载：fw4 探测失败会反复打印回退告警，恒关（软件卸载由 flow_offloading 控制）
uci set firewall.@defaults[0].flow_offloading_hw='0'
# FullCone（immortalwrt fw4 原生）：提升 P2P/游戏 NAT 类型；仅 IPv4 NAT 使用，IPv6 关闭
uci set firewall.@defaults[0].fullcone='1'
uci set firewall.@defaults[0].fullcone6='0'
uci commit firewall

# 默认启用 MaoFan 主题（30-luci-theme-maofan 仅注册主题名；30_luci-theme-argon 先在 S10 设默认 argon，本脚本最后覆盖）
if [ -d /www/luci-static/maofan ] && [ -d /usr/share/ucode/luci/template/themes/maofan ]; then
    uci set luci.themes.Maofan='/luci-static/maofan'
    uci set luci.main.mediaurlbase='/luci-static/maofan'
    uci commit luci
fi
# nlbwmon 默认库 /var/lib/nlbwmon 在 tmpfs，重启丢月统计；改 overlay 持久目录（init 自动 mkdir -p）
if [ -f /etc/config/nlbwmon ]; then
    uci set nlbwmon.@nlbwmon[0].database_directory='/etc/nlbwmon'
    uci commit nlbwmon
fi

uci set system.@system[0].hostname='LeenWrt'
uci set system.@system[0].timezone='CST-8'
uci set system.@system[0].zonename='Asia/Shanghai'
uci -q delete system.ntp.server
uci add_list system.ntp.server='ntp.aliyun.com'
uci add_list system.ntp.server='cn.pool.ntp.org'
uci commit system

# 固定 CPU 为 performance 模式，避免降频抖动
chmod 755 /etc/init.d/cpufreq-perf
/etc/init.d/cpufreq-perf enable
/etc/init.d/cpufreq-perf start

# 网卡突发收包 RX ring 溢出会丢包：持久化内核收包队列，按硬件上限调 ring
grep -q '^net.core.netdev_max_backlog=' /etc/sysctl.conf 2>/dev/null || echo 'net.core.netdev_max_backlog=16384' >> /etc/sysctl.conf
grep -q '^net.core.netdev_budget=' /etc/sysctl.conf 2>/dev/null || echo 'net.core.netdev_budget=600' >> /etc/sysctl.conf
sysctl -p /etc/sysctl.conf >/dev/null 2>&1 || true
chmod 755 /etc/init.d/net-ring-tune
/etc/init.d/net-ring-tune enable
/etc/init.d/net-ring-tune start

# 首启装 apps/ 的 .apk：rc.local 系统就绪后触发；enable 备下次启动兜底
chmod 755 /etc/init.d/firstboot-pkgs
/etc/init.d/firstboot-pkgs enable

EOT

    # root 密码：首启只替换 /etc/shadow 的 root 行，保留系统其余条目（勿整体覆盖）
    if [ -n "$ROOT_PASSWORD" ]; then
        command -v openssl >/dev/null 2>&1 || error_exit "缺失依赖: openssl (用于 root 密码哈希)"
        # musl crypt 仅认 DES/MD5($1$)，dropbear 才支持 SHA-512；用 -1 保证 SSH 与网页登录一致
        crypt=$(printf '%s' "$ROOT_PASSWORD" | openssl passwd -1 -stdin) || error_exit "openssl密码加密失败"
        # printf 逐行写入，避免 heredoc 把 hash 里的 $1$ 当位置参数展开
        {
            printf '%s\n' "if grep -q '^root:' /etc/shadow 2>/dev/null; then"
            printf '%s\n' "    sed -i 's|^root:[^:]*:|root:${crypt}:|' /etc/shadow"
            printf '%s\n' "else"
            printf '%s\n' "    echo 'root:${crypt}:0:0:99999:7:::' >> /etc/shadow"
            printf '%s\n' "fi"
            printf '%s\n' "chmod 600 /etc/shadow"
        } >> "$OUT"
    fi
    echo 'logger -t uci-defaults "配置应用完成"' >> "$OUT"
    chmod 755 "$OUT"
    echo "[diy] 输出: $OUT"

    # OAF 首启特征库更新：one-shot init.d(START=99)，成功后自清零残留；仅 WITH_OAF 装入镜像
    if [ "$WITH_OAF" = "1" ]; then
        OAF_UPDATER="$SCRIPT_DIR/oaf-feature-autoupdate"
        if [ -f "$OAF_UPDATER" ]; then
            mkdir -p "$FB_DIR/etc/init.d" "$FB_DIR/etc/rc.d"
            cp -f "$OAF_UPDATER" "$FB_DIR/etc/init.d/oaf-feature-autoupdate"
            chmod 755 "$FB_DIR/etc/init.d/oaf-feature-autoupdate"
            ln -sf ../init.d/oaf-feature-autoupdate "$FB_DIR/etc/rc.d/S99oaf-feature-autoupdate"
            echo "[diy] 已装入 OAF 特征库首启更新: /etc/init.d/oaf-feature-autoupdate (START=99)"
        else
            echo "[diy] WARN: 未找到 $OAF_UPDATER" >&2
        fi
    fi

    ;;
*) error_exit "PHASE仅支持 before / themes / ruby / oaf / after" ;;
esac

echo "[diy] done: $PHASE ${PROFILE_TYPE:-N/A}"
