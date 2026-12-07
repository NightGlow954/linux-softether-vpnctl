#!/bin/bash
# SoftEther VPN Client 控制脚本
# v2.2：修复首次/特殊状态下连接失败（NetworkManager 抢先激活），
#       并修复 lo 回环网卡未启用导致 vpncmd 连接 localhost 失败的问题。
# 用法:
#   ./vpnctl.sh                                        # 列出账户
#   ./vpnctl.sh <账户名> connect|c                     # 连接
#   ./vpnctl.sh <账户名> disconnect|d                  # 断开
#   ./vpnctl.sh add <新连接名> <地址:端口> <Hub名>     # 新增连接（用户名/密码交互输入）
#   ./vpnctl.sh import <配置文件路径>                  # 导入连接设置
#   ./vpnctl.sh del <连接名>                           # 删除连接

set -e

SCRIPT_NAME="$(basename "$0")"

VPN_DIR="/opt/vpnclient"
VPN_IF="vpn_1"
NM_CON_NAME="dhcp-$VPN_IF"

TARGET_NET=(
    "10.10.0.0/16"
)

# ===== 通用等待：轮询命令直到成功，最长 $2 秒 =====
# 用法: wait_until "<描述>" <超时秒数> <命令...>
wait_until() {
    local desc="$1" timeout="$2"
    shift 2
    local i=0
    while [ "$i" -lt "$timeout" ]; do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "    [等待超时 ${timeout}s] $desc"
    return 1
}

# 虚拟网卡已创建且已被 NetworkManager 识别
device_ready() {
    ip link show "$VPN_IF" >/dev/null 2>&1 || return 1
    nmcli -t -f DEVICE device status 2>/dev/null | cut -d: -f1 | grep -qx "$VPN_IF"
}

# 虚拟网卡已通过 DHCP 取得 IPv4 地址
ip_ready() {
    ip -4 addr show dev "$VPN_IF" 2>/dev/null | grep -q 'inet '
}

# 回环网卡 lo 已启用且带回环地址（vpncmd 通过 localhost 连接管理服务）
lo_ready() {
    ip -4 addr show dev lo 2>/dev/null | grep -q '127\.0\.0\.1/' \
        && ip link show lo 2>/dev/null | grep -qE '<[^>]*UP'
}

# 修复 lo：未启用则拉起，缺回环地址则补上（127.0.0.1/8、::1/128）
ensure_lo() {
    # lo 已正常时直接返回，不做任何修改
    if lo_ready; then
        echo ">>> 回环网卡 lo 已就绪"
        return 0
    fi

    ip link set lo up 2>/dev/null || true
    ip -4 addr show dev lo 2>/dev/null | grep -q '127\.0\.0\.1/' \
        || ip addr add 127.0.0.1/8 dev lo 2>/dev/null || true
    ip -6 addr show dev lo 2>/dev/null | grep -q '::1/' \
        || ip addr add ::1/128 dev lo 2>/dev/null || true

    if lo_ready; then
        echo ">>> 回环网卡 lo 已就绪"
        return 0
    fi
    echo "错误：回环网卡 lo 不可用，请手动执行："
    echo "    ip link set lo up && ip addr add 127.0.0.1/8 dev lo"
    return 1
}

# VPN Client 管理服务可通过 localhost 访问
vpncmd_ready() {
    "$VPN_DIR/vpncmd" localhost /CLIENT /CMD VersionGet >/dev/null 2>&1
}

# ===== 自动提权 =====
if [ "$(id -u)" -ne 0 ]; then
    exec sudo "$0" "$@"
fi

# ===== 确保回环网卡可用 =====
# vpncmd 通过 localhost（127.0.0.1 / ::1）连接 VPN Client 管理服务，
# lo 未启用时连接会直接失败，因此必须在启动服务之前修复。
ensure_lo || exit 1

# ===== 检查 VPN 后台服务 =====
if pgrep -x "vpnclient" >/dev/null 2>&1; then
    echo ">>> VPN Client 服务已在运行"
else
    echo ">>> VPN Client 服务未运行，正在启动..."
    "$VPN_DIR/vpnclient" start
fi

# 冷启动时管理端口可能尚未就绪，轮询等待而不是固定 sleep
echo ">>> 等待 VPN Client 管理服务就绪..."
if ! wait_until "VPN Client 管理服务就绪" 15 vpncmd_ready; then
    echo "错误：无法通过 localhost 连接 VPN Client 管理服务。诊断信息："
    ip -br addr show lo || true
    pgrep -a vpnclient || true
    echo "    如服务已在运行但仍不可达，可尝试：$VPN_DIR/vpnclient stop && $VPN_DIR/vpnclient start"
    exit 1
fi

# ===== 新增连接 =====
if [ "$1" = "add" ]; then
    if [ $# -ne 4 ]; then
        echo "错误：新增连接需要 3 个参数，用户名和密码交互式输入。"
        echo "用法：$SCRIPT_NAME add <新连接名> <地址:端口> <Hub名>"
        echo "示例：$SCRIPT_NAME add myvpn vpn.example.com:443 VPN"
        exit 1
    fi

    NEW_NAME="$2"
    SERVER="$3"
    HUB="$4"

    echo ">>> 正在创建新连接: $NEW_NAME"
    echo "    服务器: $SERVER"
    echo "    Hub: $HUB"
    echo "    虚拟网卡: $VPN_IF"

    if "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountList 2>/dev/null | grep -q "连接设置名.*$NEW_NAME"; then
        echo "错误：连接 \"$NEW_NAME\" 已存在。"
        exit 1
    fi

    read -r -p "用户名: " USERNAME
    if [ -z "$USERNAME" ]; then
        echo "错误：用户名不能为空。"
        exit 1
    fi

    #read -r -s -p "密码: " PASSWORD
    read -r -p "密码: " PASSWORD
    echo
    if [ -z "$PASSWORD" ]; then
        echo "错误：密码不能为空。"
        exit 1
    fi

    "$VPN_DIR/vpncmd" localhost /CLIENT /CMD \
        AccountCreate "$NEW_NAME" \
        /SERVER:"$SERVER" \
        /HUB:"$HUB" \
        /USERNAME:"$USERNAME" \
        /NICNAME:"$VPN_IF"

    "$VPN_DIR/vpncmd" localhost /CLIENT /CMD \
        AccountPasswordSet "$NEW_NAME" \
        /PASSWORD:"$PASSWORD" \
        /TYPE:standard

    unset PASSWORD

    # 关闭该账户连接时自动调整路由表
    #"$VPN_DIR/vpncmd" localhost /CLIENT /CMD \
    #    AccountDetailSet "$NEW_NAME" /NOTRACK

    #echo ">>> 连接 \"$NEW_NAME\" 创建完成（已设置 /NOTRACK）。"
    echo ">>> 连接 \"$NEW_NAME\" 创建完成。"
    echo "    使用以下命令连接："
    echo "    $SCRIPT_NAME $NEW_NAME connect"
    exit 0
fi

# ===== 导入连接设置 =====
if [ "$1" = "import" ]; then
    if [ $# -ne 2 ]; then
        echo "错误：导入需要 1 个参数。"
        echo "用法：$SCRIPT_NAME import <配置文件路径>"
        exit 1
    fi

    IMPORT_FILE="$2"

    if [ ! -f "$IMPORT_FILE" ]; then
        echo "错误：文件不存在: $IMPORT_FILE"
        exit 1
    fi

    echo ">>> 正在导入连接设置: $IMPORT_FILE"
    "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountImport "$IMPORT_FILE"
    echo ">>> 导入完成。"
    exit 0
fi

# ===== 删除连接 =====
if [ "$1" = "del" ] || [ "$1" = "delete" ]; then
    if [ $# -ne 2 ]; then
        echo "错误：删除连接需要 1 个参数。"
        echo "用法：$SCRIPT_NAME del <连接名>"
        exit 1
    fi

    DEL_NAME="$2"

    if ! "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountList 2>/dev/null | grep -q "连接设置名.*$DEL_NAME"; then
        echo "错误：连接 \"$DEL_NAME\" 不存在。"
        exit 1
    fi

    echo ">>> 正在删除连接: $DEL_NAME"
    "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountDelete "$DEL_NAME"
    echo ">>> 连接 \"$DEL_NAME\" 已删除。"
    exit 0
fi

# ===== 无参数：列出账户 =====
if [ $# -eq 0 ]; then
    echo ">>> 当前 VPN 账户列表："
    "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountList
    echo ""
    echo "用法："
    echo "  $SCRIPT_NAME <账户名> connect|c                 # 连接"
    echo "  $SCRIPT_NAME <账户名> disconnect|d              # 断开"
    echo "  $SCRIPT_NAME add <名> <地址:端口> <Hub>         # 新增（用户名/密码交互输入）"
    echo "  $SCRIPT_NAME import <配置文件路径>              # 导入"
    echo "  $SCRIPT_NAME del <连接名>                       # 删除"
    exit 0
fi

# ===== 参数检查（连接/断开） =====
if [ $# -lt 2 ]; then
    echo "错误：参数不足。"
    echo "用法：$SCRIPT_NAME <账户名> {connect|disconnect|c|d}"
    exit 1
fi

ACCOUNT_NAME="$1"
ACTION="$2"

case "$ACTION" in
    connect|c)
        echo ">>> 连接账户: $ACCOUNT_NAME"
        "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountConnect "$ACCOUNT_NAME"

        # 用轮询替代固定 sleep：冷启动时 vpn_1 网卡可能尚未创建/未被 NM 识别
        echo ">>> 等待虚拟网卡 $VPN_IF 就绪..."
        if ! wait_until "虚拟网卡 $VPN_IF 就绪" 30 device_ready; then
            echo "错误：等待虚拟网卡 $VPN_IF 超时，请检查 VPN 隧道是否已建立。诊断信息："
            "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountList | grep -A4 "$ACCOUNT_NAME" || true
            ip -br link show || true
            exit 1
        fi

        echo ">>> 通过 NetworkManager 获取 IP..."
        if nmcli -t -f NAME connection show | grep -qx "$NM_CON_NAME"; then
            nmcli connection down "$NM_CON_NAME" &>/dev/null || true
            nmcli connection delete "$NM_CON_NAME" &>/dev/null || true
        fi
        while IFS= read -r con; do
            [ -z "$con" ] && continue
            [ "$con" = "$NM_CON_NAME" ] && continue
            nmcli connection delete "$con" &>/dev/null || true
            echo "    已清理自动生成连接: $con"
        done < <(nmcli -t -f NAME,DEVICE connection show | awk -F: -v d="$VPN_IF" '$2==d {print $1}')

        # 关键修复：先以 autoconnect no 新建连接，避免 NetworkManager 在配置改完前
        # 抢先自动激活，导致随后显式 connection up 报
        # "Failed to find a compatible device for this connection"。
        nmcli connection add type tun con-name "$NM_CON_NAME" ifname "$VPN_IF" \
            connection.autoconnect no
        # 关键：只屏蔽 DHCP 下发的默认路由，SoftEther 下发的其他路由照常接受。
        # 不用 ipv4.ignore-auto-routes yes —— 那会把所有自动路由都丢掉。
        # never-default 已足以阻止 DHCP 续租（T1/T2）时把默认路由加回来。
        nmcli connection modify "$NM_CON_NAME" \
            tun.mode tap \
            ipv4.method auto \
            ipv4.dhcp-timeout 120 \
            ipv4.never-default yes \
            ipv6.method disabled \
            connection.autoconnect no \
            connection.autoconnect-retries 0

        # 显式激活（配置已就绪），失败时短暂重试以兼容 NM 的瞬时状态
        UP_OK=0
        for attempt in 1 2 3; do
            if nmcli --wait 30 connection up "$NM_CON_NAME"; then
                UP_OK=1
                break
            fi
            echo "    第 $attempt 次激活失败，2 秒后重试..."
            sleep 2
        done
        if [ "$UP_OK" -ne 1 ]; then
            echo "错误：激活 NetworkManager 连接 $NM_CON_NAME 失败。诊断信息："
            nmcli device status | grep -E "DEVICE|$VPN_IF" || true
            nmcli connection show "$NM_CON_NAME" | grep -E 'tun\.|ipv4.method|autoconnect' || true
            exit 1
        fi

        # 激活成功后再恢复 autoconnect，保留“网卡重新出现时自动连接”的能力
        nmcli connection modify "$NM_CON_NAME" connection.autoconnect yes

        # 等待 DHCP 分配地址，替代固定 sleep，避免过早读取网关
        echo ">>> 等待 DHCP 完成..."
        if ! wait_until "DHCP 地址分配" 30 ip_ready; then
            echo "错误：等待 DHCP 地址超时。诊断信息："
            nmcli device show "$VPN_IF" 2>/dev/null | grep -E 'IP4|DHCP4' || true
            ip -4 addr show dev "$VPN_IF" || true
            exit 1
        fi

        echo ">>> 从 DHCP 信息中提取 VPN 网关..."
        # 注意：设置 never-default 后，部分 NetworkManager 版本不再把 DHCP 网关
        # 登记到 IP4.GATEWAY，因此改从 DHCP 原始选项读取。
        # 实测：nmcli -g 输出为“单行、各项以 | 分隔”，必须先拆行再匹配，不能用行首锚定
        VPN_DEFAULT_GW=$(nmcli -g DHCP4.OPTION device show "$VPN_IF" 2>/dev/null \
            | tr '|' '\n' \
            | sed -n 's/^[[:space:]]*routers[[:space:]]*=[[:space:]]*\([^[:space:]/]*\).*/\1/p' \
            | head -n1)

        # 兜底 1：从 NetworkManager / dhclient 的租约文件读取
        if [ -z "$VPN_DEFAULT_GW" ]; then
            VPN_DEFAULT_GW=$(grep -h -m1 'option routers' \
                /var/lib/NetworkManager/*"$VPN_IF"*.lease \
                /var/lib/dhcp/dhclient-"$VPN_IF".lease \
                /var/lib/dhcp/dhclient.leases 2>/dev/null \
                | awk '{gsub(/;/,"",$3); print $3}')
        fi

        # 兜底 2：若默认路由仍存在，直接从路由表读取
        if [ -z "$VPN_DEFAULT_GW" ]; then
            VPN_DEFAULT_GW=$(ip route show default dev "$VPN_IF" 2>/dev/null \
                | awk '/via/ {for(i=1;i<=NF;i++) if($i=="via") print $(i+1); exit}')
        fi

        # 兜底 3：以上都取不到时，临时恢复 DHCP 默认路由，从路由表取到后再重新屏蔽。
        # 这样可兼容各类 NetworkManager 版本，无需依赖 IP4.GATEWAY 属性。
        if [ -z "$VPN_DEFAULT_GW" ]; then
            echo "    常规方式未取到网关，临时恢复 DHCP 默认路由后重试..."
            nmcli connection modify "$NM_CON_NAME" \
                ipv4.never-default no 2>/dev/null || true
            nmcli --wait 30 connection up "$NM_CON_NAME" 2>/dev/null || true
            sleep 2
            VPN_DEFAULT_GW=$(ip route show default dev "$VPN_IF" 2>/dev/null \
                | awk '/via/ {for(i=1;i<=NF;i++) if($i=="via") print $(i+1); exit}')
            nmcli connection modify "$NM_CON_NAME" \
                ipv4.never-default yes 2>/dev/null || true
            nmcli --wait 30 connection up "$NM_CON_NAME" 2>/dev/null || true
            sleep 1
        fi

        if [ -z "$VPN_DEFAULT_GW" ]; then
            echo "错误：未能提取 VPN 网关地址。以下是诊断信息："
            nmcli device show "$VPN_IF" 2>/dev/null | grep -E 'IP4|DHCP4' || true
            ip -4 addr show dev "$VPN_IF" || true
            ip route show default || true
            exit 1
        fi
        echo "    提取到 VPN 网关: $VPN_DEFAULT_GW"

        echo ">>> 清理可能残留的默认路由（正常情况下不应再出现）..."
        ip route del default via "$VPN_DEFAULT_GW" dev "$VPN_IF" 2>/dev/null && \
            echo "    已删除残留默认路由" || echo "    无默认路由，跳过"

        echo ">>> 添加静态路由..."
        for net in "${TARGET_NET[@]}"; do
            if ip route show "$net" 2>/dev/null | grep -q "$net"; then
                echo "    [$net] 已存在，跳过"
            else
                ip route add "$net" via "$VPN_DEFAULT_GW" dev "$VPN_IF" onlink
                echo "    [$net] 已添加"
            fi
        done

        echo ">>> 连接完成。当前 $VPN_IF 状态："
        ip addr show "$VPN_IF" | grep -E "inet |state" || true
        echo ""
        echo ">>> 当前相关路由："
        ip route | grep -E "$VPN_IF|${TARGET_NET[*]// /|}" || true
        ;;

    disconnect|d)
        echo ">>> 断开账户: $ACCOUNT_NAME"

        # 先关闭自动连接再 down，避免 NetworkManager 在设备仍存在时立刻回连
        if nmcli -t -f NAME connection show | grep -qx "$NM_CON_NAME"; then
            echo ">>> 停用 NetworkManager 连接..."
            nmcli connection modify "$NM_CON_NAME" connection.autoconnect no &>/dev/null || true
            nmcli connection down "$NM_CON_NAME" &>/dev/null || true
            echo "    已停用: $NM_CON_NAME"
        fi

        "$VPN_DIR/vpncmd" localhost /CLIENT /CMD AccountDisconnect "$ACCOUNT_NAME" || true

        echo ">>> 清理静态路由..."
        for net in "${TARGET_NET[@]}"; do
            ip route del "$net" dev "$VPN_IF" 2>/dev/null && \
                echo "    [$net] 已删除" || echo "    [$net] 未找到，跳过"
        done

        echo ">>> 停止 VPN Client 后台服务..."
        "$VPN_DIR/vpnclient" stop || true

        echo ">>> 断开完成"
        ;;
esac
