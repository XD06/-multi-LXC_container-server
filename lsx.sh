#!/bin/bash
# ========================================================================
# LSE - LXD System Environment (v76.7.1 - 官方/自定义镜像版)
# ========================================================================
# 修复与优化:
# v76.7.1:
# - [FIX] 修复了自定义Ubuntu镜像的网络问题，通过在构建时预置netplan配置解决。
# - [FIX] 修复了重建带端口映射的容器时，因JSON解析错误导致映射恢复失败的问题。
# - [FIX] 实现了缺失的 set_real_disk_limit 函数，使真实磁盘限制功能正常工作。
# - [NEW] 新增构建自定义Alpine镜像的选项，采用临时容器发布的方式创建。
# ========================================================================
# 网络修复脚本完善2.重装系统SsH安装
set -o pipefail

# --- 全局配置与数据路径 ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
BASE_DIR="$SCRIPT_DIR/lse_data"
STATE_FILE="$BASE_DIR/state.json"
BUILD_DIR_ROOT="$BASE_DIR/builds"
# 定义所有LSE创建的目录，用于完全清理
LSE_CLEANUP_DIRS=(
  "$BASE_DIR"
  "$BUILD_DIR_ROOT"
  "/var/log/lse"
  "/var/cache/lse"
  "/tmp/lse-tmp"
)

# --- LXD 相关默认值 ---
LXD_CMD="/snap/bin/lxc"
LXD_STORAGE_POOL_DEFAULT_NAME="lse-pool"
LXD_DEFAULT_NETWORK="lxdbr0"
CLI_SYMLINK="/usr/local/bin/lse"
USE_REAL_DISK_LIMIT=true  # 默认启用真实磁盘限制功能，创建容器时自动使用真实磁盘限制

# --- 资源监控兼容性标志 ---
SUPPORTS_RESOURCE_MONITORING=false  # 将在初始化时检测

# --- 生效的配置 ---
EFFECTIVE_LXD_STORAGE_POOL="$LXD_STORAGE_POOL_DEFAULT_NAME"

# --- 颜色和辅助函数 ---
C_RESET='\033[0m'
C_RED='\033[0;31m'
C_GREEN='\033[0;32m'
C_YELLOW='\033[0;33m'
C_BLUE='\033[0;34m'
C_PURPLE='\033[0;35m'
C_CYAN='\033[0;36m'
C_WHITE='\033[0;37m'

# 读取状态值
get_state_value() {
    local query="$1"
    # Use jq without -r to preserve JSON structure for objects/arrays
    if [[ "$query" == *".port_mappings"* || "$query" == *".snapshots"* ]]; then
        jq "$query" "$STATE_FILE" 2>/dev/null || echo "null"
    else
        jq -r "$query" "$STATE_FILE" 2>/dev/null || echo "null"
    fi
}


# 检查容器是否存在
check_container_exists() {
    sudo "$LXD_CMD" list "$1" --format=json &>/dev/null
}

# 添加更新容器详细信息文件的函数
# ========================================================================
# [ULTIMATE FIX] update_container_details_file - v3.0
# 修复了IP解析、空值处理和系统路径问题
# ========================================================================
update_container_details_file() {
    local container_name="$1"
    local details_dir="$BASE_DIR/container_details"
    local details_file="$details_dir/${container_name}.json"
    
    mkdir -p "$details_dir"
    
    if ! check_container_exists "$container_name"; then
        log_error "容器 '$container_name' 在LXD中不存在，无法更新详细信息。"
        # 如果LSE记录还存在，则清理掉
        if jq -e ".containers.\"$container_name\"" "$STATE_FILE" >/dev/null 2>&1; then
             _delete_single_lse_container_fully "$container_name"
        fi
        return 1
    fi

    local container_info
    container_info=$(read_state | jq ".containers.\"$container_name\"")
    
    # 获取资源限制
    local cpu_limit=$(sudo "$LXD_CMD" config get "$container_name" limits.cpu 2>/dev/null)
    local cpu_allowance=$(sudo "$LXD_CMD" config get "$container_name" limits.cpu.allowance 2>/dev/null)
    local memory_limit=$(sudo "$LXD_CMD" config get "$container_name" limits.memory 2>/dev/null)
    local disk_limit=$(sudo "$LXD_CMD" config device get "$container_name" root size 2>/dev/null)
    
    # 获取容器状态
    local lxc_list_json
    lxc_list_json=$(sudo "$LXD_CMD" list "$container_name" --format=json 2>/dev/null | jq '.[0]')
    local status=$(echo "$lxc_list_json" | jq -r '.status // "未知"')
    
    # [CRITICAL FIX] 修复IP地址获取
    local ip_address
    ip_address=$(echo "$lxc_list_json" | jq -r '.state.network.eth0.addresses[]? | select(.family=="inet").address' | head -n 1)
    [ -z "$ip_address" ] && ip_address="N/A"

    # 获取容器OS信息
    local os_info="未知"
    if [ "$status" = "Running" ]; then
        if sudo "$LXD_CMD" exec "$container_name" -- test -f /etc/os-release; then
            os_info=$(sudo "$LXD_CMD" exec "$container_name" -- cat /etc/os-release | grep -E "^PRETTY_NAME=" | cut -d'"' -f2)
        elif sudo "$LXD_CMD" exec "$container_name" -- test -f /etc/redhat-release; then
            os_info=$(sudo "$LXD_CMD" exec "$container_name" -- cat /etc/redhat-release)
        fi
    fi
    
    # 获取容器核心数量
    local cpu_count=$(sudo "$LXD_CMD" exec "$container_name" -- nproc 2>/dev/null)
    
    # 获取容器磁盘使用情况
    local disk_usage=$(sudo "$LXD_CMD" exec "$container_name" -- df -h / 2>/dev/null | tail -1 | awk '{print $3"/"$2" ("$5")"}')
    
    # [FIX] 强制从 state.json 读取端口映射, 由 sync 函数保持最新
    local port_mappings_json
    port_mappings_json=$(get_state_value ".containers.\"$container_name\".port_mappings")
    [[ -z "$port_mappings_json" || "$port_mappings_json" == "null" ]] && port_mappings_json="{}"

    # 获取网络限制
    local net_ingress=$(sudo "$LXD_CMD" config device get "$container_name" eth0 limits.ingress 2>/dev/null)
    local net_egress=$(sudo "$LXD_CMD" config device get "$container_name" eth0 limits.egress 2>/dev/null)
    
    # 获取存储池信息
    local storage_pool=$(sudo "$LXD_CMD" config device get "$container_name" root pool 2>/dev/null)
    
    # [FIX] 为可能为空的配置项提供默认值
    local autostart=$(sudo "$LXD_CMD" config get "$container_name" boot.autostart 2>/dev/null)
    local privileged=$(sudo "$LXD_CMD" config get "$container_name" security.privileged 2>/dev/null)
    local secureboot=$(sudo "$LXD_CMD" config get "$container_name" security.secureboot 2>/dev/null)
    
    # 获取容器快照信息
    local snapshots_json="[]"
    local snapshots
    snapshots=$(sudo "$LXD_CMD" snapshot list "$container_name" --format=json 2>/dev/null)
    if [ -n "$snapshots" ] && [ "$snapshots" != "[]" ]; then
        snapshots_json="$snapshots"
    fi
    
    # [CRITICAL FIX] 修正LXD的系统路径
    local container_root_path="/var/snap/lxd/common/lxd/storage-pools/${storage_pool}/containers/${container_name}"
    local container_log_path="/var/snap/lxd/common/lxd/logs/${container_name}/lxc.log"
    local container_config_path="/var/snap/lxd/common/lxd/containers/${container_name}"
    local container_snapshots_path="/var/snap/lxd/common/lxd/storage-pools/${storage_pool}/containers-snapshots/${container_name}"
    local container_backups_path="/var/snap/lxd/common/lxd/backups/custom/${container_name}"
    
    [ ! -e "$container_root_path" ] && container_root_path="未找到"
    [ ! -f "$container_log_path" ] && container_log_path="未找到"
    [ ! -d "$container_config_path" ] && container_config_path="未找到"
    [ ! -d "$container_snapshots_path" ] && container_snapshots_path="未找到"
    [ ! -d "$container_backups_path" ] && container_backups_path="未找到"
    
    # 使用jq构建JSON，并为所有变量提供默认值以防万一
    local password_val=$(echo "$container_info" | jq -r '.password // "未设置"')
    local os_type_val=$(echo "$container_info" | jq -r '.os // "未知"')
    local image_val=$(echo "$container_info" | jq -r '.image // "未知"')
    local created_at_val=$(echo "$container_info" | jq -r '.created_at // "未知"')
    local real_disk_size_val=$(echo "$container_info" | jq -r '.real_disk_size // "未设置"')
    local disk_device_val=$(echo "$container_info" | jq -r '.disk_device // "未设置"')
    local last_updated=$(date +%Y-%m-%dT%H:%M:%S%z)
    
    local details_json
    details_json=$(jq -n \
        --arg name "$container_name" \
        --arg status "${status:-未知}" \
        --arg ip "${ip_address:-N/A}" \
        --arg password "$password_val" \
        --arg os_type "$os_type_val" \
        --arg os_info "${os_info:-未知}" \
        --arg image "$image_val" \
        --arg created_at "$created_at_val" \
        --arg cpu "${cpu_limit:-未设置}" \
        --arg cpu_count "${cpu_count:-未知}" \
        --arg cpu_allowance "${cpu_allowance:-未设置}" \
        --arg memory "${memory_limit:-未设置}" \
        --arg disk "${disk_limit:-未设置}" \
        --arg disk_usage "${disk_usage:-未知}" \
        --arg storage_pool "${storage_pool:-未知}" \
        --arg net_ingress "${net_ingress:-未设置}" \
        --arg net_egress "${net_egress:-未设置}" \
        --argjson port_mappings "$port_mappings_json" \
        --arg autostart "${autostart:-false}" \
        --arg privileged "${privileged:-false}" \
        --arg secureboot "${secureboot:-未设置}" \
        --argjson snapshots "$snapshots_json" \
        --arg root_path "$container_root_path" \
        --arg config_path "$container_config_path" \
        --arg log_path "$container_log_path" \
        --arg snapshots_path "$container_snapshots_path" \
        --arg backups_path "$container_backups_path" \
        --arg details_file "$details_file" \
        --arg real_disk_size "$real_disk_size_val" \
        --arg disk_device "$disk_device_val" \
        --arg last_updated "$last_updated" \
        '{
          name: $name, status: $status, ip_address: $ip, password: $password,
          os: { type: $os_type, info: $os_info },
          image: $image, created_at: $created_at,
          resources: { cpu: $cpu, cpu_count: $cpu_count, cpu_allowance: $cpu_allowance, memory: $memory, disk: $disk, disk_usage: $disk_usage, storage_pool: $storage_pool },
          network: { limits: { ingress: $net_ingress, egress: $net_egress } },
          port_mappings: $port_mappings,
          settings: { autostart: $autostart, privileged: $privileged, secureboot: $secureboot },
          snapshots: $snapshots,
          system_paths: { root_path: $root_path, config_path: $config_path, log_path: $log_path, snapshots_path: $snapshots_path, backups_path: $backups_path, details_file: $details_file },
          real_disk_size: $real_disk_size, disk_device: $disk_device,
          last_updated: $last_updated
        }')
    
    echo "$details_json" | jq . > "$details_file"
    log_info "容器 '$container_name' 的详细信息已更新到 $details_file"
    
    return 0
}

# 读取容器详细信息文件
read_container_details_file() {
    local container_name="$1"
    local details_dir="$BASE_DIR/container_details"
    local details_file="$details_dir/${container_name}.json"
    
    if [ ! -f "$details_file" ]; then
        log_warn "容器 '$container_name' 的详细信息文件不存在，尝试创建..."
        update_container_details_file "$container_name"
        if [ ! -f "$details_file" ]; then
            log_error "无法创建容器 '$container_name' 的详细信息文件。"
            return 1
        fi
    fi
    
    # 读取详细信息文件
    cat "$details_file"
    return 0
}

# 记录LSE系统日志
log_to_file() {
    local log_level="$1"
    local log_message="$2"
    local log_file="/var/log/lse/lse.log"
    
    # 确保日志目录存在
    if [ ! -d "/var/log/lse" ]; then
        mkdir -p "/var/log/lse"
        chmod 750 "/var/log/lse"
    fi
    
    # 添加时间戳到日志
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    echo "[$timestamp] [$log_level] $log_message" >> "$log_file"
}

log_info() { echo -e "\n${C_GREEN}信息:${C_RESET} $1"; log_to_file "INFO" "$1"; }
log_ok() { echo -e "✅ ${C_GREEN}成功:${C_RESET} $1"; log_to_file "SUCCESS" "$1"; }
log_warn() { echo -e "⚠️ ${C_YELLOW}警告:${C_RESET} $1"; log_to_file "WARNING" "$1"; }
log_error() { echo -e "❌ ${C_RED}错误:${C_RESET} $1" >&2; log_to_file "ERROR" "$1"; }
die() { log_error "$1"; exit 1; }
ask_confirm() { read -rp "❓ $1 (y/N): " r; [[ "$r" =~ ^[yY]$ ]]; }
ask_continue() { read -rp "按 Enter 键继续..." ; }
print_header() { clear; echo -e "\n${C_BLUE}========================================================\n $1 \n========================================================${C_RESET}"; }
check_root() { if [ "$(id -u)" -ne 0 ]; then log_error "此操作需要 root 权限。"; return 1; fi; }

with_lock() { local lock_file="$STATE_FILE.lock"; ( flock -x 200; "$@" ) 200>"$lock_file"; }

check_lxd() {
    if ! [ -x "$LXD_CMD" ]; then
        log_error "LXD 命令 '$LXD_CMD' 未找到。请先安装 LXD (sudo snap install lxd)。"
        return 1
    fi
    if ! sudo "$LXD_CMD" info >/dev/null 2>&1; then
        log_warn "LXD daemon 可能没有运行或无法访问。尝试重启 LXD..."
        if sudo systemctl is-active snap.lxd.daemon.service --quiet; then
            sudo systemctl restart snap.lxd.daemon.service
        else
            sudo snap restart lxd # For systems not using systemd for snap services directly
        fi
        sleep 5
        if ! sudo "$LXD_CMD" info >/dev/null 2>&1; then
            log_error "LXD daemon 仍然无法访问。请手动检查 LXD 服务状态 (e.g., sudo systemctl status snap.lxd.daemon.service or sudo snap services lxd) 并确保其正常运行。"
            return 1
        fi
        log_ok "LXD daemon 已成功访问 (重启后)。"
    fi
    return 0
}

# 检查 LXD 版本兼容性
check_lxd_version_compatibility() {
    log_info "检查 LXD 版本兼容性..."
    local lxd_version
    lxd_version=$(sudo "$LXD_CMD" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+')
    
    if [[ -z "$lxd_version" ]]; then
        log_warn "无法确定 LXD 版本，某些高级功能可能不可用"
        SUPPORTS_RESOURCE_MONITORING=false
        return 1
    fi
    
    local major_version
    local minor_version
    major_version=$(echo "$lxd_version" | cut -d. -f1)
    minor_version=$(echo "$lxd_version" | cut -d. -f2)
    
    # LXD 4.0+ 支持资源监控
    if (( major_version >= 4 )); then
        SUPPORTS_RESOURCE_MONITORING=true
        log_ok "LXD 版本 $lxd_version 支持资源监控功能"
    else
        SUPPORTS_RESOURCE_MONITORING=false
        log_warn "LXD 版本 $lxd_version 可能不支持某些高级资源监控功能"
    fi
    
    return 0
}

# 添加检查和设置防火墙规则的函数
check_and_setup_firewall_rules() {
    log_info "检查并设置防火墙规则，确保LXD网络通信..."
    
    # 检查iptables是否已安装
    if ! command -v iptables &>/dev/null; then
        log_warn "iptables未安装，无法设置防火墙规则。"
        return 1
    fi
    
    # 获取LXD网络信息
    local lxd_network_info
    local lxd_network_subnet
    local lxd_interface
    
    # 获取LXD默认网络信息
    lxd_network_info=$(sudo "$LXD_CMD" network show "$LXD_DEFAULT_NETWORK" 2>/dev/null)
    if [ -z "$lxd_network_info" ]; then
        log_warn "无法获取LXD网络'$LXD_DEFAULT_NETWORK'信息。"
        return 1
    fi
    
    lxd_network_subnet=$(echo "$lxd_network_info" | grep "ipv4.address" | awk '{print $2}')
    lxd_interface=$(echo "$lxd_network_info" | grep "name:" | awk '{print $2}')
    
    if [ -z "$lxd_network_subnet" ]; then
        log_warn "无法获取LXD网络子网信息。"
        return 1
    fi
    
    log_info "检测到LXD网络: $LXD_DEFAULT_NETWORK (接口: $lxd_interface, 子网: $lxd_network_subnet)"
    
    # 检查FORWARD链默认策略
    local forward_policy
    forward_policy=$(sudo iptables -L FORWARD | head -n 1 | awk '{print $4}')
    
    if [ "$forward_policy" = "DROP" ]; then
        log_warn "检测到FORWARD链默认策略为DROP，这会阻止容器网络通信。"
        
        # 检查是否已存在允许LXD网络的规则
        local lxd_rules_exist=0
        if sudo iptables -C FORWARD -s "$lxd_network_subnet" -j ACCEPT 2>/dev/null && \
           sudo iptables -C FORWARD -d "$lxd_network_subnet" -j ACCEPT 2>/dev/null; then
            lxd_rules_exist=1
            log_info "已存在允许LXD网络的转发规则。"
        fi
        
        if [ $lxd_rules_exist -eq 0 ]; then
            log_info "添加允许LXD网络的转发规则..."
            
            # 添加规则允许LXD网络的流量
            sudo iptables -I FORWARD -s "$lxd_network_subnet" -j ACCEPT
            sudo iptables -I FORWARD -d "$lxd_network_subnet" -j ACCEPT
            
            log_ok "已添加转发规则允许LXD网络通信。"
        fi
    else
        log_info "FORWARD链默认策略为ACCEPT，容器网络通信应该正常。"
    fi
    
    # 检查NAT设置，确保容器可以访问外网
    local nat_rules_exist=0
    if sudo iptables -t nat -C POSTROUTING -s "$lxd_network_subnet" -j MASQUERADE 2>/dev/null; then
        nat_rules_exist=1
        log_info "已存在LXD网络的NAT规则。"
    fi
    
    if [ $nat_rules_exist -eq 0 ]; then
        log_info "添加LXD网络的NAT规则..."
        
        # 添加NAT规则
        sudo iptables -t nat -A POSTROUTING -s "$lxd_network_subnet" -j MASQUERADE
        
        log_ok "已添加NAT规则允许LXD网络访问外网。"
    fi
    
    # 启用IP转发
    if grep -q "^net.ipv4.ip_forward=1" /etc/sysctl.conf; then
        log_info "IP转发已在sysctl.conf中启用。"
    else
        log_info "在sysctl.conf中启用IP转发..."
        echo "net.ipv4.ip_forward=1" | sudo tee -a /etc/sysctl.conf > /dev/null
    fi
    
    # 立即启用IP转发
    sudo sysctl -w net.ipv4.ip_forward=1 > /dev/null
    
    # 保存防火墙规则
    if command -v netfilter-persistent &>/dev/null; then
        sudo netfilter-persistent save > /dev/null
        log_ok "已保存防火墙规则。"
    else
        log_warn "netfilter-persistent未安装，防火墙规则可能在重启后丢失。"
        log_info "可以使用命令安装: sudo apt-get install iptables-persistent"
    fi
    
    log_ok "防火墙规则设置完成，容器网络通信应该正常。"
    return 0
}

# 修改check_and_setup_lxd_network函数，集成防火墙规则检查
check_and_setup_lxd_network() {
    log_info "检查LXD网络配置..."
    
    # 检查默认配置文件中是否有网络设备
    local has_network_device=0
    if sudo "$LXD_CMD" profile show default | grep -q "devices:" && sudo "$LXD_CMD" profile show default | grep -q -A 5 "eth0:"; then
        log_ok "默认配置文件已包含网络设备配置。"
        has_network_device=1
    else
        log_warn "默认配置文件中未找到网络设备。"
    fi
    
    if [ $has_network_device -eq 0 ]; then
        # 检查可用的网络
        local available_networks
        available_networks=$(sudo "$LXD_CMD" network list --format=json 2>/dev/null | jq -r '.[].name')
        
        # 检查是否有lxdbr0网络
        if echo "$available_networks" | grep -q "$LXD_DEFAULT_NETWORK"; then
            log_info "找到默认网络 '$LXD_DEFAULT_NETWORK'。尝试将其附加到默认配置文件..."
            if sudo "$LXD_CMD" network attach-profile "$LXD_DEFAULT_NETWORK" default eth0; then
                log_ok "成功将网络 '$LXD_DEFAULT_NETWORK' 附加到默认配置文件。"
            else
                log_error "将网络 '$LXD_DEFAULT_NETWORK' 附加到默认配置文件失败。"
                return 1
            fi
        else
            # 尝试创建lxdbr0网络
            log_info "未找到默认网络 '$LXD_DEFAULT_NETWORK'。尝试创建..."
            if sudo "$LXD_CMD" network create "$LXD_DEFAULT_NETWORK"; then
                log_ok "成功创建网络 '$LXD_DEFAULT_NETWORK'。"
                # 将新创建的网络附加到默认配置文件
                if sudo "$LXD_CMD" network attach-profile "$LXD_DEFAULT_NETWORK" default eth0; then
                    log_ok "成功将网络 '$LXD_DEFAULT_NETWORK' 附加到默认配置文件。"
                else
                    log_error "将网络 '$LXD_DEFAULT_NETWORK' 附加到默认配置文件失败。"
                    return 1
                fi
            else
                log_error "创建网络 '$LXD_DEFAULT_NETWORK' 失败。"
                
                # 尝试找到任何可用的桥接网络
                local bridge_network
                bridge_network=$(sudo "$LXD_CMD" network list --format=json 2>/dev/null | jq -r '.[] | select(.type=="bridge") | .name' | head -1)
                
                if [ -n "$bridge_network" ]; then
                    log_info "找到替代桥接网络 '$bridge_network'。尝试使用它..."
                    if sudo "$LXD_CMD" network attach-profile "$bridge_network" default eth0; then
                        log_ok "成功将网络 '$bridge_network' 附加到默认配置文件。"
                    else
                        log_error "将网络 '$bridge_network' 附加到默认配置文件失败。"
                        return 1
                    fi
                else
                    log_error "未找到可用的桥接网络。请手动创建网络，或确保LXD配置正确。"
                    return 1
                fi
            fi
        fi
    fi
    
    # 调用防火墙规则设置函数
    check_and_setup_firewall_rules
    
    return 0
}

test_network_connectivity() {
    local c_name="$1"
    log_info "正在测试容器 ${c_name} 的网络连通性..."
    local container_ip
    container_ip=$(sudo "$LXD_CMD" list "$c_name" --format json 2>/dev/null | jq -r '.[0].state.network.eth0.addresses[]? | select(.family=="inet").address' 2>/dev/null || echo "")
    if [ -z "$container_ip" ]; then
        log_warn "容器 ${c_name} 没有获取到 IP 地址 (eth0)。请检查LXD的默认网络和 'default' profile配置。"
        return 1
    fi
    if sudo "$LXD_CMD" exec "$c_name" -- ping -c 1 -W 3 8.8.8.8 &>/dev/null; then
        log_ok "网络连通性测试通过 (IP: $container_ip, ping 8.8.8.8 成功)"
        return 0
    else
        log_warn "外网连通性测试失败 (ping 8.8.8.8)，但容器有 IP 地址 ($container_ip)。请检查LXD网络NAT或主机防火墙。"
        return 1
    fi
}

fix_container_network_simple() {
    local c_name="$1"
    log_info "尝试为容器 ${c_name} 重启网络服务并测试连通性..."
    local retry_count=0
    local max_retries=5 # ~10 seconds
    while [ $retry_count -lt $max_retries ]; do
        if sudo "$LXD_CMD" exec "$c_name" -- systemctl is-system-running --wait 2>/dev/null | grep -qE "(running|degraded)"; then
            break
        fi
        retry_count=$((retry_count + 1))
        echo -n "."
        sleep 2
    done
    echo ""
    
    # 检测操作系统类型
    local os_type="unknown"
    if sudo "$LXD_CMD" exec "$c_name" -- command -v apt-get &>/dev/null; then
        # 确定是Ubuntu还是Debian
        if sudo "$LXD_CMD" exec "$c_name" -- grep -q "Ubuntu" /etc/os-release 2>/dev/null; then
            os_type="ubuntu"
        else
            os_type="debian"
        fi
    elif sudo "$LXD_CMD" exec "$c_name" -- command -v apk &>/dev/null; then
        os_type="alpine"
    elif sudo "$LXD_CMD" exec "$c_name" -- command -v yum &>/dev/null; then
        os_type="centos"
    fi
    
    log_info "检测到容器操作系统类型: ${os_type}"
    
    log_info "尝试重启容器内网络服务 (systemd-networkd, systemd-resolved)..."
    sudo "$LXD_CMD" exec "$c_name" -- systemctl restart systemd-networkd 2>/dev/null || true
    sudo "$LXD_CMD" exec "$c_name" -- systemctl restart systemd-resolved 2>/dev/null || true
    
    if sudo "$LXD_CMD" exec "$c_name" -- command -v dhclient &>/dev/null; then
        sudo "$LXD_CMD" exec "$c_name" -- dhclient -r eth0 2>/dev/null || true
        sudo "$LXD_CMD" exec "$c_name" -- dhclient eth0 2>/dev/null || true
    fi
    
    # 为Ubuntu系统进行特别处理
    if [ "$os_type" = "ubuntu" ]; then
        log_info "为Ubuntu系统进行特别的网络处理..."
        
        # 尝试应用netplan配置(如果存在)
        if sudo "$LXD_CMD" exec "$c_name" -- command -v netplan &>/dev/null; then
            log_info "使用netplan重新配置网络..."
            sudo "$LXD_CMD" exec "$c_name" -- bash -c 'netplan generate && netplan apply' &>/dev/null || true
        fi
        
        # 尝试重启NetworkManager(如果存在)
        if sudo "$LXD_CMD" exec "$c_name" -- systemctl is-active NetworkManager &>/dev/null; then
            log_info "重启NetworkManager..."
            sudo "$LXD_CMD" exec "$c_name" -- systemctl restart NetworkManager &>/dev/null || true
        fi
    fi
    
    # 为Alpine系统进行特别处理
    if [ "$os_type" = "alpine" ]; then
        log_info "为Alpine系统进行特别的网络处理..."
        sudo "$LXD_CMD" exec "$c_name" -- /etc/init.d/networking restart &>/dev/null || true
    fi
    
    sleep 3
    if test_network_connectivity "$c_name"; then
        return 0
    else
        log_warn "容器 ${c_name} 网络服务重启后，连通性测试仍失败。"
        return 1 
    fi
}

# 确保容器在运行状态
ensure_container_running() {
    local container_name="$1"
    
    # 检查容器状态
    local status
    status=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq -r '.[0].status' 2>/dev/null)
    
    if [ -z "$status" ]; then
        log_error "容器 $container_name 不存在"
        return 1
    fi
    
    if [ "$status" != "Running" ]; then
        log_info "容器 $container_name 未运行，尝试启动..."
        if ! sudo "$LXD_CMD" start "$container_name"; then
            log_error "无法启动容器 $container_name"
            return 1
        fi
        
        # 等待容器完全启动
        local retry=0
        local max_retry=10
        while [ "$retry" -lt "$max_retry" ]; do
            status=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq -r '.[0].status' 2>/dev/null)
            if [ "$status" = "Running" ]; then
                log_ok "容器 $container_name 已成功启动"
                return 0
            fi
            retry=$((retry + 1))
            sleep 2
        done
        
        log_error "等待容器启动超时"
        return 1
    fi
    
    return 0
}

# 高级网络配置函数，整合auto_network.sh的功能
# 高级网络配置函数，整合auto_network.sh的功能
# ========================================================================
# fix_container_network_advanced (v2.1 - 完整版, 支持CentOS/RHEL)
# - 内部脚本增加了对 CentOS/RHEL 网络配置文件的支持 (ifcfg-eth0)。
# ========================================================================
fix_container_network_advanced() {
    local container_name="$1"
    local ip_suffix="${2:-$(( 50 + RANDOM % 50 ))}"
    log_info "高级网络配置：为容器 $container_name 设置IP地址后缀为 $ip_suffix"
    
    ensure_container_running "$container_name" || return 1
    
    local gateway subnet
    gateway=$(ip route | grep default | grep "$LXD_DEFAULT_NETWORK" | awk '{print $3}' | head -n 1)
    [ -z "$gateway" ] && gateway=$(sudo "$LXD_CMD" network get "$LXD_DEFAULT_NETWORK" ipv4.address 2>/dev/null | cut -d'/' -f1)
    if [ -z "$gateway" ]; then
        log_error "无法确定LXD网络网关。无法继续配置静态IP。"
        return 1
    fi
    
    subnet=$(echo "$gateway" | cut -d'.' -f1-3)
    if [ -z "$subnet" ]; then
        log_error "无法从网关 '$gateway' 推断子网。无法继续。"
        return 1
    fi
    local container_ip="${subnet}.${ip_suffix}"
    
    log_info "配置容器网络: IP=${container_ip}, 网关=${gateway}"
    
    cat > /tmp/fix-network.sh << EOF
#!/bin/sh
set -e

# 通用网络准备
ip addr flush dev eth0 2>/dev/null || true
ip addr add ${container_ip}/24 dev eth0 2>/dev/null || true
ip route add default via ${gateway} 2>/dev/null || true

# 通用DNS配置
rm -f /etc/resolv.conf
cat > /etc/resolv.conf <<DNS_EOF
nameserver 8.8.8.8
nameserver 8.8.4.4
DNS_EOF

# --- 分系统进行网络持久化配置 ---

# Network config for Debian/Ubuntu (systemd-networkd)
if [ -f /etc/debian_version ]; then
    mkdir -p /etc/systemd/network
    cat > /etc/systemd/network/10-lse-static.network << EOL
[Match]
Name=eth0

[Network]
Address=${container_ip}/24
Gateway=${gateway}
DNS=8.8.8.8
DNS=8.8.4.4
EOL
    if [ -d /etc/netplan ]; then
        echo "network: {version: 2, renderer: networkd}" > /etc/netplan/01-netcfg.yaml
        netplan apply &>/dev/null || true
    fi
    systemctl restart systemd-networkd &>/dev/null || true
fi

# Network config for Alpine
if [ -f /etc/alpine-release ]; then
    mkdir -p /etc/network
    cat > /etc/network/interfaces << EOL
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address ${container_ip}
    netmask 255.255.255.0
    gateway ${gateway}
EOL
    /etc/init.d/networking restart &>/dev/null || true
fi

# Network config for RHEL/CentOS/Rocky/Alma (ifcfg)
if [ -f /etc/redhat-release ]; then
    # 禁用 NetworkManager 对 eth0 的管理，如果它存在的话
    if command -v nmcli >/dev/null; then
        nmcli dev set eth0 managed no &>/dev/null || true
    fi
    # 创建传统的 ifcfg 文件
    mkdir -p /etc/sysconfig/network-scripts
    cat > /etc/sysconfig/network-scripts/ifcfg-eth0 << EOL
DEVICE=eth0
BOOTPROTO=static
ONBOOT=yes
IPADDR=${container_ip}
NETMASK=255.255.255.0
GATEWAY=${gateway}
DNS1=8.8.8.8
DNS2=8.8.4.4
EOL
    # 重启网络服务
    if command -v systemctl >/dev/null; then
        systemctl restart network &>/dev/null || systemctl restart NetworkManager &>/dev/null || true
    else
        service network restart &>/dev/null || true
    fi
fi

# 通用 hosts 文件配置
cat > /etc/hosts << EOL
127.0.0.1   localhost
${container_ip}   \$(hostname)
::1     localhost ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOL

echo "网络配置已完成，测试连接..."
if ping -c 1 -W 2 8.8.8.8 &>/dev/null; then
    echo "SUCCESS" > /tmp/network_config_status
else
    echo "FAILED" > /tmp/network_config_status
fi
EOF
    
    log_info "推送网络配置脚本到容器内部..."
    sudo "$LXD_CMD" file push /tmp/fix-network.sh "${container_name}/root/fix-network.sh"
    sudo "$LXD_CMD" exec "${container_name}" -- chmod +x /root/fix-network.sh
    
    log_info "执行网络配置脚本..."
    sudo "$LXD_CMD" exec "${container_name}" -- /root/fix-network.sh
    rm /tmp/fix-network.sh
    
    log_info "配置开机自启动网络脚本..."
    local os_type
    os_type=$(get_state_value ".containers.\"$container_name\".os")
    if [ "$os_type" = "alpine" ]; then
        sudo "$LXD_CMD" exec "${container_name}" -- sh -c "cat > /etc/init.d/lse-network-fix << EOL
#!/sbin/openrc-run
description=\"LSE network fix on boot\"
depend() { need net; }
start() { ebegin \"Applying LSE network configuration\"; /root/fix-network.sh > /var/log/lse-network-setup.log 2>&1; eend \$?; }
EOL"
        sudo "$LXD_CMD" exec "${container_name}" -- chmod +x /etc/init.d/lse-network-fix
        sudo "$LXD_CMD" exec "${container_name}" -- rc-update add lse-network-fix default
    else
        sudo "$LXD_CMD" exec "${container_name}" -- bash -c 'if command -v systemctl &>/dev/null; then
        cat > /etc/systemd/system/lse-network-fix.service << EOL
[Unit]
Description=LSE Network Fix on Boot
After=network.target

[Service]
Type=oneshot
ExecStart=/root/fix-network.sh

[Install]
WantedBy=multi-user.target
EOL
        systemctl enable lse-network-fix.service &>/dev/null || true
    fi'
    fi

    log_info "等待网络配置生效..."
    sleep 3
    
    local status=$(sudo "$LXD_CMD" exec "${container_name}" -- cat /tmp/network_config_status 2>/dev/null || echo "UNKNOWN")
    if [ "$status" = "SUCCESS" ]; then
        log_ok "网络配置成功应用，网络连接测试通过"
    else
        log_warn "容器内部网络测试失败。请检查主机防火墙和LXD NAT设置。"
    fi
    
    local final_ip=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq -r '.[0].state.network.eth0.addresses[]? | select(.family=="inet").address')
    if [ -z "$final_ip" ]; then
        final_ip="${subnet}.${ip_suffix}"
    fi
    write_state "$(read_state | jq --arg name "$container_name" --arg ip "$final_ip" '.containers[$name].ip = $ip')"
    
    return 0
}
# ========================================================================
# [ULTIMATE FINAL VERSION] set_real_disk_limit 
# 版本: v19.0 - BusyBox df-T Fix
# 描述: 此版本回归本源，使用您亲自验证过的 `df -T` 命令，并采用
#       极其健壮的方式解析其输出，完美解决了因长设备名导致的换行问题。
#       该方法在所有系统（包括BusyBox环境）下都能正确工作。
#
# v19.0 更新日志:
#   - [CRITICAL REFACTOR] 内部脚本获取文件系统类型的命令最终修正为：
#     `df -T / | tail -n 1 | awk '{print $1}'`
#   - [FINALITY] 此方法只依赖最基础的命令和选项，是解决此问题的最终方案。
# ========================================================================
set_real_disk_limit() {
    local container_name="$1"
    local size_in_mb_str="$2"
    local size_in_mb=$(echo "$size_in_mb_str" | sed 's/[^0-9]*//g')

    log_info "为容器 $container_name 应用真实磁盘大小 (guest-side)..."

    if ! ensure_container_running "$container_name"; then
        log_error "容器 $container_name 未运行，无法调整磁盘大小。"; return 1
    fi

    local container_storage_pool
    container_storage_pool=$(sudo "$LXD_CMD" config device get "$container_name" root pool 2>/dev/null)

    if [ -z "$container_storage_pool" ]; then
        log_error "无法确定容器 '$container_name' 所在的存储池。跳过真实磁盘限制。"
        return 1
    fi

    # [CRITICAL FIX] 内部脚本采用最终、最健壮的解析逻辑
    local disk_fix_script="/tmp/container_disk_fix_${container_name}.sh"
    cat > "$disk_fix_script" <<'EOF'
#!/bin/sh
set -e
echo "--- LSE 磁盘调整脚本 v19.0 (BusyBox df-T Fix) ---"

# --- 步骤 1: 检查根文件系统类型 ---
# 使用您验证过的 `df -T`，并用 `tail -n 1` 获取最后一行（数据行），
# 然后用 `awk '{print $1}'` 取该行的第一个字段（文件系统类型）。
# 这种方法能完美处理长设备名导致的换行问题。
FS_TYPE=$(df -T / | tail -n 1 | awk '{print $1}')
echo "检测到根文件系统类型: '$FS_TYPE'"

# --- 步骤 2: 根据文件系统类型执行操作 ---
if echo "$FS_TYPE" | grep -q -E '^ext[2-4]$'; then
    echo "文件系统是 ext4/3/2，将执行 resize2fs。"
    
    # --- 2a: 确保 resize2fs 命令存在 ---
    RESIZE2FS_CMD=""
    for path in /sbin/resize2fs /usr/sbin/resize2fs; do
        if [ -x "$path" ]; then RESIZE2FS_CMD="$path"; break; fi
    done

    if [ -z "$RESIZE2FS_CMD" ]; then
        echo "  -> 缺少 resize2fs 命令，尝试安装依赖..."
        PKG_MANAGER=""
        if command -v dnf >/dev/null; then PKG_MANAGER="dnf"; 
        elif command -v yum >/dev/null; then PKG_MANAGER="yum";
        elif command -v apt-get >/dev/null; then PKG_MANAGER="apt-get";
        elif command -v apk >/dev/null; then PKG_MANAGER="apk";
        fi
        
        if [ "$PKG_MANAGER" = "apk" ]; then
            echo "     (Alpine系统) 正在安装: e2fsprogs-extra"
            apk add --no-cache e2fsprogs-extra
        elif [ "$PKG_MANAGER" = "apt-get" ]; then
            echo "     (Debian/Ubuntu系统) 正在安装: e2fsprogs"
            apt-get update -qq && apt-get install -y -qq e2fsprogs
        elif [ "$PKG_MANAGER" = "dnf" ] || [ "$PKG_MANAGER" = "yum" ]; then
            echo "     (CentOS/RHEL系统) 正在安装: e2fsprogs"
            $PKG_MANAGER install -y -q e2fsprogs
        else
            echo "错误: 未知的包管理器，无法安装依赖。"
            exit 1
        fi

        for path in /sbin/resize2fs /usr/sbin/resize2fs; do
            if [ -x "$path" ]; then RESIZE2FS_CMD="$path"; break; fi
        done
        
        if [ -z "$RESIZE2FS_CMD" ]; then
            echo "错误: 安装依赖后，仍然找不到 resize2fs 命令！"
            exit 1
        fi
        echo "  -> 依赖安装/检查完成。"
    fi
    
    # --- 2b: 获取设备名并执行调整 ---
    # 对于ext4, df返回的设备名是可靠的
    ROOT_DEV=$(df / | tail -n 1 | awk '{print $1}')
    echo "正在对设备 '$ROOT_DEV' 执行 '$RESIZE2FS_CMD'..."

    if "$RESIZE2FS_CMD" -f "$ROOT_DEV"; then
        echo "文件系统大小调整成功完成！"
        exit 0
    else
        echo "错误: '$RESIZE2FS_CMD' 命令执行失败。"
        exit 1
    fi

elif echo "$FS_TYPE" | grep -q -E '^(zfs|btrfs)$'; then
    echo "文件系统是 $FS_TYPE。LXD的外部配额已是唯一有效的限制。"
    echo "无需在容器内部执行任何操作。"
    echo "操作认定为成功。"
    exit 0
else
    echo "警告: 未知或不支持的文件系统类型 '$FS_TYPE'。跳过调整。"
    exit 0
fi
EOF

    log_info "推送并执行磁盘调整脚本(v19.0)到 $container_name..."
    sudo "$LXD_CMD" file push "$disk_fix_script" "$container_name/tmp/disk_fix.sh" --mode=0755
    
    log_info "正在使用 'bash' 强制执行脚本 (假设bash已由部署流程安装)..."
    if sudo "$LXD_CMD" exec "$container_name" -- bash /tmp/disk_fix.sh; then
        log_ok "容器 $container_name 内部文件系统调整/检查成功。"
        write_state "$(read_state | jq --arg name "$container_name" --arg real_disk "${size_in_mb}MB (LXD Quota)" '.containers[$name].real_disk_size = $real_disk')"
    else
        log_error "容器 $container_name 内部磁盘调整脚本执行失败。";
        write_state "$(read_state | jq --arg name "$container_name" --arg real_disk "调整失败" '.containers[$name].real_disk_size = $real_disk')"
    fi

    sudo "$LXD_CMD" exec "$container_name" -- rm -f /tmp/disk_fix.sh
    rm -f "$disk_fix_script"
    return 0
}
# 添加restore_port_mappings函数
restore_port_mappings() {
    local container_name="$1"
    local port_mappings_json="$2"
    
    log_info "正在为容器 $container_name 恢复端口映射..."
    
    if [ -z "$port_mappings_json" ] || [ "$port_mappings_json" = "null" ] || [ "$port_mappings_json" = "{}" ]; then
        log_info "没有端口映射需要恢复。"
        return 0
    fi
    
    # [FIXED] 验证传入的字符串是否为有效的JSON
    if ! echo "$port_mappings_json" | jq -e . >/dev/null 2>&1; then
        log_error "端口映射数据无效，无法解析。跳过恢复。"
        log_error "无效数据: $port_mappings_json"
        return 1
    fi
    
    local success_count=0
    local failed_count=0
    
    # 使用jq迭代端口映射
    # [FIXED] 增加对空输入的检查
    local mappings_to_process
    mappings_to_process=$(echo "$port_mappings_json" | jq -c 'to_entries[]')
    
    if [ -z "$mappings_to_process" ]; then
        log_info "端口映射对象为空，无需操作。"
        return 0
    fi

    while IFS= read -r mapping; do
        # [FIXED] 跳过空行
        if [ -z "$mapping" ]; then
            continue
        fi

        # 解析设备名称和配置
        local device_name listen_val connect_val protocol is_ssh
        
        device_name=$(echo "$mapping" | jq -r '.key // empty')
        listen_val=$(echo "$mapping" | jq -r '.value.listen // empty')
        connect_val=$(echo "$mapping" | jq -r '.value.connect // empty')
        protocol=$(echo "$mapping" | jq -r '.value.protocol // "tcp"')
        is_ssh=$(echo "$mapping" | jq -r '.value.is_ssh // "false"')
        
        # 验证必要的字段
        if [ -z "$device_name" ] || [ -z "$listen_val" ] || [ -z "$connect_val" ]; then
            log_warn "端口映射缺少必要字段，跳过: $mapping"
            failed_count=$((failed_count + 1))
            continue
        fi
        
        # 添加端口映射设备
        if sudo "$LXD_CMD" config device add "$container_name" "$device_name" proxy listen="$listen_val" connect="$connect_val"; then
            log_ok "已恢复端口映射: $device_name ($listen_val -> $connect_val)"
            success_count=$((success_count + 1))
        else
            log_warn "无法恢复端口映射: $device_name"
            failed_count=$((failed_count + 1))
        fi
    done <<< "$mappings_to_process"
    
    # 显示恢复摘要
    if [ $success_count -gt 0 ]; then
        log_ok "已成功恢复 $success_count 个端口映射"
    fi
    
    if [ $failed_count -gt 0 ]; then
        log_warn "有 $failed_count 个端口映射恢复失败"
    fi
    
    return 0
}


init_data_dir() {
    mkdir -p "$BASE_DIR" "$BUILD_DIR_ROOT" "$BASE_DIR/container_details"
    if [ ! -f "$STATE_FILE" ]; then
        echo '{ "containers": {}, "networks": {}, "storage_pools": {} }' > "$STATE_FILE"
    fi
}

read_state() {
    cat "$STATE_FILE" | jq .
}

write_state() {
    local content="$1"
    # 使用更安全的方式传递JSON数据，避免echo的转义问题
    with_lock bash -c 'jq . > "$1.tmp" && mv "$1.tmp" "$1"' _ "$STATE_FILE" <<< "$content" || die "写入状态文件失败。"
}

get_lse_images_as_array() {
    set +o pipefail
    local images_json
    images_json=$(sudo "$LXD_CMD" image list --format=json)
    local ret_code=$?
    set -o pipefail
    if [ $ret_code -ne 0 ]; then
        echo ""
        return
    fi
    jq -r 'map(select(.aliases[]?.name | startswith("lse-"))) | .[].aliases[0] | select(.name | startswith("lse-")) | .name' <<< "$images_json"
}


# =================== 终极修复V21：init_lxd_env (终极交互版) ===================
init_lxd_env() {
    if ! check_root || ! check_lxd; then return 1; fi
    print_header "1. 初始化/检查 LXD 环境 (存储池和网络)"
    
    # --- 存储池逻辑 ---
    log_info "检查并设置LXD默认存储池..."
    local lse_pool_name="lse-pool" 

    # 步骤1：确保我们的目标池存在
    if ! sudo "$LXD_CMD" storage show "$lse_pool_name" &>/dev/null; then
        log_warn "LSE管理的存储池 '$lse_pool_name' 不存在，将引导您创建一个。"
        
        # [FIXED] 增加一个变量来跟踪创建是否成功
        local pool_created_successfully=false

        if command -v zfs &>/dev/null; then
            log_info "检测到ZFS，强烈推荐使用ZFS存储池以获得最佳功能。"
            if ask_confirm "是否现在创建一个基于ZFS的存储池 '$lse_pool_name'？"; then
                read -p "请输入ZFS存储池的大小（如 20GB）[20GB]: " zfs_size; zfs_size=${zfs_size:-20GB}
                log_info "正在创建ZFS存储池 '$lse_pool_name'，大小为 ${zfs_size}..."
                
                # [FIXED] 捕获详细错误信息
                local zfs_create_error
                if ! zfs_create_error=$(sudo "$LXD_CMD" storage create "$lse_pool_name" zfs size="$zfs_size" 2>&1); then
                    log_error "创建ZFS存储池失败！"
                    echo -e "${C_RED}LXD返回的错误信息: ${zfs_create_error}${C_RESET}"
                    log_info "将回退到创建'dir'类型的存储池..."
                    ask_continue # 创建失败后暂停，让用户看到错误
                else
                    pool_created_successfully=true
                fi
            fi
        fi

        # 如果ZFS池没有被成功创建（因为用户选择否，或者创建失败），则尝试创建dir池
        if [ "$pool_created_successfully" = false ]; then
            log_info "将创建'dir'类型的存储池..."
            if ! command -v zfs &>/dev/null; then
                 log_warn "未检测到ZFS。如需高级功能，请先安装 (sudo apt install zfsutils-linux)。"
            fi
            if ! sudo "$LXD_CMD" storage create "$lse_pool_name" dir; then
                log_error "创建'dir'存储池也失败了。初始化中止。"; return 1
            fi
        fi
        log_ok "存储池 '$lse_pool_name' 已成功创建。"
    else
        log_ok "LSE管理的存储池 '$lse_pool_name' 已存在。"
    fi

    # 步骤2：“先删后增”策略，确保'default' profile的最终状态是我们想要的
    log_info "正在重置并配置 'default' profile 的 'root' 设备以使用 '${lse_pool_name}'..."
    sudo "$LXD_CMD" profile device remove default root &>/dev/null || true
    if ! sudo "$LXD_CMD" profile device add default root disk pool="$lse_pool_name" path=/; then
        log_error "向 'default' profile 添加 'root' 设备失败！"; return 1
    fi
    log_ok "已成功将 'default' profile 的 'root' 设备配置为使用 '${lse_pool_name}'。"

    # 步骤3：健壮地获取驱动信息并提供清晰的环境总结
    EFFECTIVE_LXD_STORAGE_POOL="$lse_pool_name"
    local storage_driver
    storage_driver=$(sudo "$LXD_CMD" storage get "$EFFECTIVE_LXD_STORAGE_POOL" driver 2>/dev/null)
    if [ -z "$storage_driver" ]; then
        local storage_info=$(sudo "$LXD_CMD" storage info "$EFFECTIVE_LXD_STORAGE_POOL" 2>/dev/null)
        storage_driver=$(echo "$storage_info" | awk '/^  driver:/ {print $2}')
        if [ -z "$storage_driver" ]; then
            log_error "致命错误：无法确定存储池 '$EFFECTIVE_LXD_STORAGE_POOL' 的驱动类型！"; return 1
        fi
    fi

    echo -e "\n${C_BLUE}==================== 环境配置总结 ====================${C_RESET}"
    log_ok "LSE将使用存储池: ${C_YELLOW}${EFFECTIVE_LXD_STORAGE_POOL}${C_RESET}"
    log_ok "该存储池的驱动类型为: ${C_YELLOW}${storage_driver}${C_RESET}"
    if [[ "$storage_driver" == "zfs" || "$storage_driver" == "btrfs" ]]; then
        log_info "功能支持: ${C_GREEN}支持${C_RESET} “真实磁盘大小”和高效快照。"
    else
        log_warn "功能支持: ${C_RED}不支持${C_RESET} “真实磁盘大小”功能，将仅使用存储配额。"
    fi
    echo -e "${C_BLUE}======================================================${C_RESET}\n"

    # --- 网络检查部分保持不变 ---
    log_info "检查LXD网络配置..."
    if ! check_and_setup_lxd_network; then log_error "无法正确设置网络。"; else log_ok "LXD 网络环境检查/设置完成。"; fi
    
    log_ok "LXD 环境检查完成。"
    return 0
}
# --- 2. 构建极简本地镜像 ---
build_custom_image() {
    if ! check_root || ! check_lxd; then return 1; fi
    print_header "2. 构建极简本地镜像"
    echo -e "请选择基础系统:\n 1) Debian Stable (Bookworm)\n 2) Ubuntu 22.04 LTS (Jammy)\n 3) Alpine Linux (官方快照测试版)"
    read -p "输入选项 [1]: " os_choice_num
    local OS_CHOICE RELEASE MIRROR IMAGE_ALIAS
    case "$os_choice_num" in
        2) OS_CHOICE="ubuntu"; RELEASE="jammy"; MIRROR="http://archive.ubuntu.com/ubuntu"; IMAGE_ALIAS="lse-ubuntu-jammy-custom" ;;
        # [FIX] Set correct release version for snapshotting
        3) OS_CHOICE="alpine"; RELEASE="3.19"; IMAGE_ALIAS="lse-alpine-${RELEASE}-official-snapshot" ;;
        *) OS_CHOICE="debian"; RELEASE="bookworm"; MIRROR="http://deb.debian.org/debian"; IMAGE_ALIAS="lse-debian-bookworm-custom" ;;
    esac

    if sudo "$LXD_CMD" image show "$IMAGE_ALIAS" &>/dev/null; then
        if ask_confirm "镜像 '$IMAGE_ALIAS' 已存在, 是否删除并重新构建?"; then
            sudo "$LXD_CMD" image delete "$IMAGE_ALIAS"
        else
            return
        fi
    fi

    # --- [NEW] Alpine Build Process (Simple Official Snapshot for Testing) ---
    if [ "$OS_CHOICE" = "alpine" ]; then
        log_info "正在通过创建官方镜像快照的方式构建 Alpine 本地镜像 (用于测试)..."
        local TEMP_C_NAME="lse-alpine-builder-$(date +%s)"
        
        # [FIX] Corrected the official image alias for Alpine 3.18
        local OFFICIAL_ALPINE_IMAGE="images:alpine/${RELEASE}"
        log_info "1. 启动官方 Alpine 镜像 (${OFFICIAL_ALPINE_IMAGE})..."
        if ! sudo "$LXD_CMD" launch "$OFFICIAL_ALPINE_IMAGE" "$TEMP_C_NAME" --storage "$EFFECTIVE_LXD_STORAGE_POOL"; then
            log_error "启动临时 Alpine 容器失败。请检查 LXD 服务和网络配置。"
            log_info "请尝试手动运行: lxc launch ${OFFICIAL_ALPINE_IMAGE} test-container"
            return 1
        fi
        
        # Cleanup trap for the temporary container
        trap 'log_info "清理临时构建容器..."; sudo "$LXD_CMD" delete -f "$TEMP_C_NAME" &>/dev/null; trap - EXIT INT TERM' EXIT INT TERM

        log_info "2. 等待容器完成首次启动 (约 5 秒)..."
        sleep 5
        
        log_info "3. 停止容器并发布为本地镜像..."
        sudo "$LXD_CMD" stop "$TEMP_C_NAME" --force
        
        local image_description="LSE Alpine ${RELEASE} (Official Snapshot v76.7.7)"
        if sudo "$LXD_CMD" publish "$TEMP_C_NAME" --alias "$IMAGE_ALIAS" "properties.description=$image_description"; then
            log_ok "镜像 '$IMAGE_ALIAS' 已成功创建！"
            log_info "这个镜像是官方镜像的直接快照，未做任何修改。"
        else
            log_error "从临时容器发布镜像失败。"
            return 1
        fi
        
        # Cleanup will be handled by the trap
        return 0
    fi

    # --- Debian/Ubuntu Build Process (using debootstrap) ---
    if ! command -v debootstrap &>/dev/null; then
        log_error "debootstrap 未安装，请先安装: sudo apt-get install debootstrap"
        return 1
    fi
    local BUILD_DIR="$BUILD_DIR_ROOT/${OS_CHOICE}-$(date +%s)"
    local ROOTFS_DIR="$BUILD_DIR/rootfs"
    trap 'log_info "清理构建目录..."; sudo umount "$ROOTFS_DIR/dev" 2>/dev/null; sudo rm -rf "${BUILD_DIR}"; trap - EXIT INT TERM' EXIT INT TERM
    mkdir -p "$ROOTFS_DIR"
    
    local PACKAGES="openssh-server,curl,ca-certificates,systemd-sysv,dbus,iproute2,wget,cloud-guest-utils"
    
    log_info "Running debootstrap --variant=minbase --include=$PACKAGES $RELEASE $ROOTFS_DIR $MIRROR"
    if ! sudo debootstrap --variant=minbase --include="$PACKAGES" "$RELEASE" "$ROOTFS_DIR" "$MIRROR"; then
        log_error "debootstrap 执行失败"
        return 1
    fi

    log_info "配置极简系统 (chroot)..."
    sudo mount --bind /dev "$ROOTFS_DIR/dev"

    sudo chroot "$ROOTFS_DIR" /bin/bash -c '
        set -e
        export DEBIAN_FRONTEND=noninteractive
        echo "root:password" | chpasswd
        sed -i "s/^#?PermitRootLogin.*/PermitRootLogin yes/" /etc/ssh/sshd_config
        sed -i "s/^#?PasswordAuthentication.*/PasswordAuthentication yes/" /etc/ssh/sshd_config
        systemctl enable ssh
        
        if [ -d "/etc/netplan" ]; then
            rm -f /etc/netplan/*.yaml
            systemctl enable systemd-networkd
        fi
        
        cat > /etc/systemd/network/10-lse-dhcp.network <<EOF
[Match]
Name=eth0
[Network]
DHCP=yes
EOF
        
        if [ -d /etc/cloud ]; then
            mkdir -p /etc/cloud/cloud.cfg.d
            echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
        fi
        
        apt-get clean
        rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
    '
    if [ $? -ne 0 ]; then
        log_error "在 chroot 环境中配置 ${OS_CHOICE} 失败。"
        return 1
    fi
    
    sudo umount "$ROOTFS_DIR/dev"
    
    # --- Common Image Packaging ---
    log_info "打包镜像..."
    local ARCH
    ARCH=$(dpkg --print-architecture)
    ARCH="${ARCH//amd64/x86_64}"
    ARCH="${ARCH//aarch64/arm64}"
    
    cat > "$BUILD_DIR/metadata.yaml" <<EOF
architecture: $ARCH
creation_date: $(date +%s)
properties:
  description: "LSE Minimal ${OS_CHOICE^} ${RELEASE} (v76.7.7) - 统一网络配置"
  os: "${OS_CHOICE}"
  release: "${RELEASE}"
  variant: "minimal"
  serial: "$(date +%Y%m%d_%H%M)"
EOF
    log_info "创建元数据和根文件系统压缩包..."
    (cd "$BUILD_DIR" && sudo tar czf metadata.tar.gz metadata.yaml)
    (cd "$ROOTFS_DIR" && sudo tar czf "$BUILD_DIR/rootfs.tar.gz" .)
    log_info "导入镜像..."
    if sudo "$LXD_CMD" image import "$BUILD_DIR/metadata.tar.gz" "$BUILD_DIR/rootfs.tar.gz" --alias "$IMAGE_ALIAS"; then
        log_ok "镜像 '$IMAGE_ALIAS' 构建成功"
    else
        log_error "镜像导入失败"
        return 1
    fi
    sudo rm -rf "$BUILD_DIR"
}
# ========================================================================
# select_official_image (v4.0 - Ultimate Refactor)
# - 彻底重构了菜单逻辑，使用统一的 while/case 结构，交互更清晰。
# - 常用镜像列表改为数组定义，方便扩展。
# - “显示更多”功能使用 select 命令，体验更佳。
# - 改为通过 echo 返回结果，替代全局变量，更健壮。
# - 增强了输入校验和错误处理。
# ========================================================================
select_official_image() {
    # [FIX] 强制清屏，确保菜单能被看到，不受外部循环干扰
    clear

    # --- 辅助函数：将bytes转换为人类可读格式 ---
    _format_bytes() {
        local bytes=$1
        if (( bytes < 1024 )); then
            printf "%d B" "$bytes"
        elif (( bytes < 1048576 )); then
            awk -v b="$bytes" 'BEGIN { printf "%.2f KiB", b/1024 }'
        elif (( bytes < 1073741824 )); then
            # 修正：这里应该是 MiB
            awk -v b="$bytes" 'BEGIN { printf "%.2f MiB", b/1048576 }'
        else
            awk -v b="$bytes" 'BEGIN { printf "%.2f GiB", b/1073741824 }'
        fi
    }

    local image_alias_to_return=""
    
    # --- 主循环，直到用户做出有效选择或取消 ---
    while true; do
        # 每次循环都清屏并打印菜单
        clear
        print_header "选择一个官方标准镜像"
        log_info "您可以从下面的常用列表中快速选择，或实时获取完整列表。"
        
        echo " 1) Ubuntu 22.04 LTS (Jammy) - default"
        echo " 2) Debian 12 (Bookworm) - cloud"
        echo " 3) Alpine 3.19 - cloud"
        echo " 4) CentOS Stream 9 - cloud"
        echo " 5) 【+】显示更多官方镜像 (实时获取)"
        echo " 6) 【>】手动输入镜像名称"
        echo " 7) 【x】取消"
        
        local choice
        read -p "请输入选项 [1-7]: " choice
        
        case "$choice" in
            "1"| "")
                image_alias_to_return="images:ubuntu/jammy"
                ;;
            "2")
                image_alias_to_return="images:debian/12/cloud"
                ;;
            "3")
                image_alias_to_return="images:alpine/3.19/cloud"
                ;;
            "4")
                image_alias_to_return="images:centos/9-Stream/cloud"
                ;;
            "5")
                clear
                print_header "正在实时获取官方镜像列表..."
                log_info "这可能需要几秒钟... (只显示 amd64 容器类型镜像)"
                
                # ... (前面的 image_json, image_list, available_images 获取逻辑不变) ...

                local image_json
                image_json=$(sudo "$LXD_CMD" image list images: --format=json)

                if [ -z "$image_json" ]; then
                    log_error "无法获取实时镜像列表，请检查网络或稍后再试。"
                    ask_continue
                    continue
                fi

                local image_list
                image_list=$(echo "$image_json" | jq -r '
                    map(select(.type == "container" and .architecture == "x86_64" and .aliases != null)) |
                    map({ alias: .aliases | map(.name) | min_by(length), size: .size }) |
                    map(select(.alias != null)) |
                    .[] | "\(.alias)\t\(.size)"
                ' | sort -u)

                if [ -z "$image_list" ]; then
                    log_error "解析实时镜像列表失败或列表为空。"
                    ask_continue
                    continue
                fi
                
                local available_images=()
                while IFS= read -r line; do
                    available_images+=("$line")
                done <<< "$image_list"
                
                local back_option="返回主菜单"
                
                # --- [FIX] 使用 column 命令实现多列显示 ---
                print_header "请从实时列表中选择 (输入序号)"
                
                local formatted_items=()
                local i=1
                for item in "${available_images[@]}"; do
                    local alias=$(echo "$item" | cut -f1)
                    local size_bytes=$(echo "$item" | cut -f2)
                    local size_human=$(_format_bytes "$size_bytes")
                    # 准备每一项的内容，注意宽度调整为 30s，并且末尾没有 \n
                    formatted_items+=("$(printf "%2d) %-30s [%-10s]" "$i" "$alias" "$size_human")")
                    i=$((i + 1))
                done

                # 使用 printf 和管道将所有项传递给 column 命令进行格式化
                # -c $(tput cols) 会让 column 根据当前终端宽度自动决定列数
                printf "%s\n" "${formatted_items[@]}" | column -c "$(tput cols)"
                
                # 单独打印“返回”选项
                printf "\n%2d) %s\n" "$i" "$back_option"

                read -p "请输入序号: " list_choice
                if [[ "$list_choice" =~ ^[0-9]+$ ]] && [ "$list_choice" -gt 0 ] && [ "$list_choice" -le ${#available_images[@]} ]; then
                    local selected_item="${available_images[$((list_choice - 1))]}"
                    local selected_alias=$(echo "$selected_item" | cut -f1)
                    image_alias_to_return="images:${selected_alias}"
                elif [ "$list_choice" == "$i" ]; then
                    continue # 用户选择返回，回到主菜单
                else
                    log_warn "无效的序号。"
                    ask_continue
                    continue # 返回主菜单
                fi
                ;;
            "6")
                read -r -p "请输入官方镜像别名 (如: ubuntu/noble): " custom_image_alias
                custom_image_alias=$(echo "$custom_image_alias" | xargs)

                if [ -n "$custom_image_alias" ]; then
                    if [[ "$custom_image_alias" != images:* ]]; then
                        custom_image_alias="images:${custom_image_alias}"
                    fi
                    log_info "您选择了手动输入的镜像: ${C_YELLOW}${custom_image_alias}${C_RESET}"
                    image_alias_to_return="$custom_image_alias"
                else
                    log_warn "未输入任何内容。"
                    ask_continue
                    continue
                fi
                ;;
            "7")
                image_alias_to_return=""
                ;;
            *)
                log_warn "无效选项。"
                ask_continue
                continue
                ;;
        esac
        
        # 如果有有效选择 (包括取消)，则退出循环
        break
    done
    
    # [FIX] 使用全局变量返回结果，而不是 stdout
    SELECTED_OFFICIAL_IMAGE="$image_alias_to_return"
    
    if [ -n "$SELECTED_OFFICIAL_IMAGE" ]; then
        return 0 # 成功
    else
        return 1 # 取消或失败
    fi
}
# ========================================================================
# [NEW HELPER FUNCTION] _initialize_container_base_environment
# 负责在新创建的容器中安装和配置基础环境 (bash, sshd 等)
# @param $1: The name of the container
# ========================================================================
_initialize_container_base_environment() {
    local container_name="$1"
    log_info "  正在为容器 ${container_name} 初始化基础环境 (安装 bash, sshd)..."

    local init_script
    init_script=$(cat <<'EOF'
#!/bin/sh
set -e
echo "--- LSE 内部初始化脚本 v2.0 (RHEL/CentOS Support) ---"
PKG_MANAGER=""
INSTALL_CMD=""
UPDATE_CMD=""

# 优先检测 dnf, 然后是 yum, apt, 最后是 apk
if command -v dnf >/dev/null; then
    PKG_MANAGER="dnf"
    INSTALL_CMD="dnf install -y -q"
    UPDATE_CMD="dnf check-update -q || true" # check-update不直接更新
elif command -v yum >/dev/null; then
    PKG_MANAGER="yum"
    INSTALL_CMD="yum install -y -q"
    UPDATE_CMD="yum check-update -q || true"
elif command -v apt-get >/dev/null; then
    PKG_MANAGER="apt"
    UPDATE_CMD="apt-get update -qq"
    INSTALL_CMD="apt-get install -y -qq"
elif command -v apk >/dev/null; then
    PKG_MANAGER="apk"
    UPDATE_CMD="apk update"
    INSTALL_CMD="apk add --no-cache"
else
    echo "警告: 未知的包管理器，无法安装基础工具。"
    exit 0
fi

echo "检测到包管理器: $PKG_MANAGER"

# 安装 bash
if ! command -v bash >/dev/null; then
    echo "-> 正在安装 bash..."
    if [ -n "$UPDATE_CMD" ]; then $UPDATE_CMD; fi
    $INSTALL_CMD bash
fi

# 安装 openssh-server
if ! command -v sshd >/dev/null; then
    echo "-> sshd 未找到，正在安装 openssh-server..."
    if [ -n "$UPDATE_CMD" ]; then $UPDATE_CMD; fi
    # RHEL系可能需要epel-release来获取一些包，虽然openssh-server通常在主仓库
    if [ "$PKG_MANAGER" = "dnf" ] || [ "$PKG_MANAGER" = "yum" ]; then
        $INSTALL_CMD epel-release || true # 忽略失败
    fi
    $INSTALL_CMD openssh-server
fi

# 配置 sshd
echo "-> 正在配置 sshd..."
SSHD_CONFIG_FILE="/etc/ssh/sshd_config"
if [ -f "$SSHD_CONFIG_FILE" ]; then
    # 使用更健壮的sed命令
    sed -i -E 's/^[#\s]*PermitRootLogin.*/PermitRootLogin yes/g' "$SSHD_CONFIG_FILE"
    sed -i -E 's/^[#\s]*PasswordAuthentication.*/PasswordAuthentication yes/g' "$SSHD_CONFIG_FILE"
    echo "sshd 配置已更新。"
else
    echo "警告: 未找到 sshd_config 文件，跳过配置。"
fi

# 启动并启用 sshd 服务
echo "-> 正在启动并启用 sshd 服务..."
if command -v systemctl >/dev/null; then
    # RHEL/CentOS的服务名是 sshd, Debian/Ubuntu 是 ssh 或 sshd
    systemctl enable sshd >/dev/null 2>&1 || systemctl enable ssh >/dev/null 2>&1
    systemctl restart sshd >/dev/null 2>&1 || systemctl restart ssh >/dev/null 2>&1
elif command -v rc-update >/dev/null; then
    rc-update add sshd default >/dev/null 2>&1
    rc-service sshd restart >/dev/null 2>&1
fi
echo "SSH 服务处理完毕。"
echo "--- 内部初始化完成 ---"
EOF
)
    sudo "$LXD_CMD" file push - "$container_name/tmp/lse_init.sh" --mode=0755 <<< "$init_script"
    if ! sudo "$LXD_CMD" exec "$container_name" -- /tmp/lse_init.sh; then
        log_warn "容器内部初始化脚本执行失败，请检查容器日志。"
    fi
    sudo "$LXD_CMD" exec "$container_name" -- rm /tmp/lse_init.sh

    log_ok "  基础环境初始化完成。"
}
# ========================================================================
deploy_containers() {
    if ! check_root || ! check_lxd; then return 1; fi
    print_header "3. 批量部署容器"

    local current_storage_pool
    current_storage_pool=$(sudo "$LXD_CMD" profile device get default root pool 2>/dev/null)
    if [[ -z "$current_storage_pool" || "$current_storage_pool" == "null" ]]; then
        log_error "致命错误：LXD的'default' profile没有配置一个有效的存储池。请先运行选项 [1]。"; return 1
    fi
    if ! sudo "$LXD_CMD" storage show "$current_storage_pool" &>/dev/null; then
        log_error "错误：'default' profile指向的存储池 '$current_storage_pool' 不存在或无法访问。"; return 1
    fi
    log_ok "将完全使用LXD的默认存储池: ${C_YELLOW}${current_storage_pool}${C_RESET}"

    if ! check_and_setup_lxd_network; then
        log_warn "网络配置检查/设置失败。"; if ! ask_confirm "是否继续?"; then return 1; fi
    fi
    
    local image_to_use
    log_info "请选择镜像来源:"; echo " 1) 使用本地构建的LSE镜像"; echo " 2) 使用官方标准云镜像"; read -p "请输入选项 [1]: " image_source_choice; image_source_choice=${image_source_choice:-1}
    
    case "$image_source_choice" in
        1) 
            local images_array=($(get_lse_images_as_array))
            if [ ${#images_array[@]} -eq 0 ]; then 
                log_error "没有可用的LSE本地镜像。请先运行 [2] 构建镜像。"; return 1;
            fi
            log_info "请选择用于部署的本地镜像:"
            select img_choice in "${images_array[@]}"; do 
                if [ -n "$img_choice" ]; then 
                    image_to_use="$img_choice"
                    break
                fi
            done
            ;;
  2) 
            # ======================= FIX START =======================
            # 直接调用函数，它会与用户交互并设置全局变量。
            # 我们检查它的返回码 (exit code) 来判断用户是选择了镜像还是取消了操作。
            if ! select_official_image; then
                # 如果函数返回非0 (表示用户取消或失败)
                log_info "已取消选择官方镜像。"
                return 1
            fi
            
            # 如果函数成功返回，结果就在全局变量 SELECTED_OFFICIAL_IMAGE 中
            local official_image_alias="$SELECTED_OFFICIAL_IMAGE"
            # ======================== FIX END ========================
            
            local local_alias="lse-official-$(echo "$official_image_alias" | sed -e 's/^images://' -e 's/[/.:]/-/g')"
            
            if sudo "$LXD_CMD" image show "$local_alias" >/dev/null 2>&1; then
                log_info "官方镜像的本地副本 '${local_alias}' 已存在，将直接使用。"
                image_to_use="$local_alias"
            else
                log_info "正在从官方服务器拉取镜像: ${C_YELLOW}${official_image_alias}${C_RESET}"
                log_info "这可能需要一些时间，取决于您的网络速度..."
                
                if sudo "$LXD_CMD" image copy "$official_image_alias" local: --alias="$local_alias" --public=false; then
                    log_ok "镜像已成功拉取并保存为本地别名: '${local_alias}'"
                    image_to_use="$local_alias"
                else
                    log_error "从官方服务器拉取镜像失败！请检查镜像名称是否正确以及您的网络连接。"
                    return 1
                fi
            fi
            ;;
        *) 
            log_error "无效选项。"; return 1
            ;;
    esac
    
    if [ -z "$image_to_use" ]; then log_error "未选择任何镜像。"; return 1; fi


    log_info "请设置容器资源限制:"; read -p "CPU 核心数 (0.5, 1, 2) [1]: " cpu_limit; cpu_limit=${cpu_limit:-1}
    read -p "内存大小 (MB) [512]: " memory_size; memory_size=${memory_size:-512}
    memory_limit="${memory_size}MB"
    read -p "磁盘大小 (MB) [10240]: " disk_size; disk_size=${disk_size:-10240}
    disk_limit="${disk_size}MB"
    
    read -p "请输入要部署的容器数量 [1]: " num_containers_to_deploy; num_containers_to_deploy=${num_containers_to_deploy:-1}

    set_cpu_limit_correctly() {
        local cname="$1"; local cpulim="$2"
        if [[ "$cpulim" == *"."* ]]; then
            local cores_int=$(printf "%.0f" "$(echo "$cpulim+0.999" | bc -l)"); [ "$cores_int" -eq 0 ] && cores_int=1
            local allowance_percent=$(awk -v cpu="$cpulim" -v cores="$cores_int" 'BEGIN{printf "%.0f%%", (cpu/cores)*100}')
            sudo "$LXD_CMD" config set "$cname" "limits.cpu=${cores_int}"; sudo "$LXD_CMD" config set "$cname" "limits.cpu.allowance=${allowance_percent}"
        else
            sudo "$LXD_CMD" config set "$cname" "limits.cpu=${cpulim}"; sudo "$LXD_CMD" config unset "$cname" "limits.cpu.allowance" &>/dev/null || true
        fi
    }

    local initial_container_count
    initial_container_count=$(jq '.containers | keys | length' "$STATE_FILE" 2>/dev/null || echo 0)

    local container_names=()
    for (( i=1; i<=$num_containers_to_deploy; i++ )); do
        local c_name_base=$(echo "$image_to_use" | sed -e 's/^images://' -e 's/^lse-//' -e 's/[/.:]/-/g' -e 's/-custom$//' -e 's/-official-snapshot$//' -e 's/-official//')
        local container_name_generated="${c_name_base}-$(date +%s%N | cut -b10-13)-$(head /dev/urandom | tr -dc a-z0-9 | head -c3)"
        local container_password=$(head /dev/urandom | tr -dc A-Za-z0-9 | head -c 12)
        log_info "--> [${i}/${num_containers_to_deploy}] 正在创建容器: ${C_YELLOW}${container_name_generated}${C_RESET}"
        
        log_info "  使用本地镜像 '${image_to_use}' 创建容器并设置磁盘配额..."
        if ! sudo "$LXD_CMD" launch "$image_to_use" "$container_name_generated" --storage "$current_storage_pool" --device "root,size=${disk_limit}"; then
            log_error "创建容器失败。"; continue
        fi
        
        log_info "  正在设置CPU和内存..."
        set_cpu_limit_correctly "$container_name_generated" "$cpu_limit"
        sudo "$LXD_CMD" config set "$container_name_generated" "limits.memory=${memory_limit}"

        local os_type_from_image="unknown"; 
        case "$image_to_use" in 
            *ubuntu*) os_type_from_image="ubuntu" ;; 
            *debian*) os_type_from_image="debian" ;; 
            *almalinux*) os_type_from_image="almalinux" ;; 
            *rocky*) os_type_from_image="rocky" ;; 
            *centos*) os_type_from_image="centos" ;; 
            *alpine*) os_type_from_image="alpine" ;; 
        esac
        local new_container_json_data=$(jq -n --arg name_val "$container_name_generated" --arg pass_val "$container_password" --arg os_val "$os_type_from_image" --arg image_val "$image_to_use" --arg cpu_val "$cpu_limit" --arg memory_val "$memory_limit" --arg disk_val "$disk_limit" '{name: $name_val, password: $pass_val, os: $os_val, image: $image_val, created_at: (now | todate), cpu: $cpu_val, memory: $memory_val, disk: $disk_val}')
        write_state "$(read_state | jq --arg name_key "$container_name_generated" --argjson data_val "$new_container_json_data" '.containers[$name_key] = $data_val')"

        local ip_suffix=$((50 + initial_container_count + i - 1))
        
        fix_container_network_advanced "$container_name_generated" "$ip_suffix"
        
        local container_ip_address=$(get_state_value ".containers.\"$container_name_generated\".ip")
        
        _initialize_container_base_environment "$container_name_generated"

        echo "root:${container_password}" | sudo "$LXD_CMD" exec "$container_name_generated" -- chpasswd
        
        local storage_driver_info
        storage_driver_info=$(sudo "$LXD_CMD" storage info "$current_storage_pool" 2>/dev/null | awk '/^  driver:/ {print $2}')
        if [[ "$USE_REAL_DISK_LIMIT" = true && ("$storage_driver_info" == "zfs" || "$storage_driver_info" == "btrfs") ]]; then
            log_info "  正在应用真实磁盘限制 (guest-side)..."
            set_real_disk_limit "$container_name_generated" "$disk_limit"
        else
            log_info "  -> 跳过真实磁盘限制 (存储驱动不支持或已禁用)。"
        fi
        
        log_ok "容器 ${container_name_generated} 部署成功。"
        echo -e "  - IP: ${C_YELLOW}${container_ip_address}${C_RESET}, 密码: ${C_YELLOW}${container_password}${C_RESET}"
        
        # [修改] 对CPU配置的精确显示
        local cpu_display_val="$cpu_limit"
        if [[ "$cpu_limit" == *"."* ]]; then
            cpu_display_val="${cpu_limit} 核 (通过配额实现)"
        else
            cpu_display_val="${cpu_limit} 核"
        fi
        echo -e "  - CPU 配置: ${C_YELLOW}${cpu_display_val}${C_RESET}"
        
        if [[ "$USE_REAL_DISK_LIMIT" = true && ("$storage_driver_info" == "zfs" || "$storage_driver_info" == "btrfs") ]]; then
             echo -e "  - 磁盘模式: ${C_GREEN}真实磁盘限制 (Guest-side resize)${C_RESET}"
        else
             echo -e "  - 磁盘模式: ${C_YELLOW}存储配额 (Host-side quota only)${C_RESET}"
        fi
        container_names+=("$container_name_generated")
    done
}
manage_containers() {
    if ! check_root || ! check_lxd; then return 1; fi

    # 使用一个循环标志，以便我们可以从内部跳出
    local stay_in_container_management=true
    while $stay_in_container_management; do
        print_header "4. 管理已部署的LSE容器"
        local containers_list_array=()
        mapfile -t containers_list_array < <(get_state_value '.containers | keys | .[]' 2>/dev/null)
        
        if [ ${#containers_list_array[@]} -eq 0 ]; then
            log_warn "当前没有由LSE管理的容器。"
            break # 没有容器了，直接退出
        fi
        containers_list_array+=("返回主菜单") # 将"返回"改为"返回主菜单"更清晰
        
        PS3=$'\n'"输入选项: "
        select selected_container_name in "${containers_list_array[@]}"; do
            # 如果用户在容器列表选择“返回主菜单”
            if [[ "$selected_container_name" == "返回主菜单" ]]; then
                stay_in_container_management=false # 设置标志，外层while循环将结束
                break # 跳出当前的 select 循环
            fi
            
            # 如果用户选择了某个容器
            if [ -n "$selected_container_name" ]; then
                # 调用单个容器的管理菜单
                manage_single_container_menu "$selected_container_name"
                local ret_code=$? # 获取 manage_single_container_menu 的返回码
                
                # 检查返回码是否为我们约定的 99
                if [ "$ret_code" -eq 99 ]; then
                    # 如果是 99，说明用户在子菜单中按了'h'，想回到主菜单
                    stay_in_container_management=false # 设置标志
                    break # 跳出 select 循环
                fi
                
                # 如果返回码不是99，说明只是从子菜单正常返回(按了'b')
                # 我们也 break，以便重新打印容器列表
                break
            else
                log_warn "无效选择。"
            fi
        done
    done
    
    # 恢复默认的 PS3 提示符
    PS3="请输入选项: "
}
# @param $1: 要删除的容器名称
# ========================================================================
_delete_single_lse_container_fully() {
    local container_name="$1"
    
    if [ -z "$container_name" ]; then
        log_error "内部错误：调用删除函数时未提供容器名称。"
        return 1
    fi

    print_header "正在彻底清除容器: ${C_YELLOW}${container_name}${C_RESET}"

    # --- 步骤 1: 清理 LXD 中的容器实例 ---
    log_info "步骤 1/2: 正在清理 LXD 中的资源..."
    if sudo "$LXD_CMD" list "$container_name" --format=json &>/dev/null; then
        log_info "  -> 容器存在于 LXD 中，正在停止..."
        sudo "$LXD_CMD" stop -f "$container_name" &>/dev/null || true
        sleep 1 # 等待停止操作完成

        log_info "  -> 正在从 LXD 中永久删除容器 '$container_name'..."
        log_info "     (这将同时移除其存储卷和所有设备，如端口映射)"
        if sudo "$LXD_CMD" delete -f "$container_name"; then
            log_ok "容器已成功从 LXD 中删除。"
        else
            log_error "从 LXD 删除容器失败！但仍会继续清理 LSE 记录。"
            log_warn "请稍后手动检查: sudo lxc list"
        fi
    else
        log_warn "  -> 容器 '$container_name' 在 LXD 中不存在，可能已被手动删除。将仅清理 LSE 记录。"
    fi

    # --- 步骤 2: 清理 LSE 自身的记录 ---
    log_info "步骤 2/2: 正在清理 LSE 的记录文件..."
    
    # 从 state.json 中删除
    if jq -e ".containers.\"$container_name\"" "$STATE_FILE" >/dev/null 2>&1; then
        write_state "$(read_state | jq "del(.containers.\""$container_name"\")")"
        log_ok "  -> 已从 state.json 中移除记录。"
    else
        log_info "  -> state.json 中无此容器记录，跳过。"
    fi

    # 删除详细信息文件
    local details_file="$BASE_DIR/container_details/${container_name}.json"
    if [ -f "$details_file" ]; then
        rm -f "$details_file"
        log_ok "  -> 已删除详细信息文件: $details_file"
    else
        log_info "  -> 详细信息文件不存在，跳过。"
    fi

    log_ok "容器 '${container_name}' 的所有相关清理操作已完成。"
    return 0
}

manage_single_container_menu() {
    local container_to_manage="$1"
    while true; do
        local container_json_info
        container_json_info=$(read_state | jq ".containers.\"$container_to_manage\"")

        if [[ "$container_json_info" == "null" || -z "$container_json_info" ]]; then
            log_error "容器 '$container_to_manage' 的LSE记录不存在。"
            break
        fi
        
        # 先更新容器详细信息文件，确保信息最新
        update_container_details_file "$container_to_manage"
        
        # 从详细信息文件读取最新数据
        local details_dir="$BASE_DIR/container_details"
        local details_file="$details_dir/${container_to_manage}.json"
        local container_details=""
        
        if [ -f "$details_file" ]; then
            container_details=$(cat "$details_file")
        fi
        
        local lse_os_type lse_stored_ip lse_stored_password lse_created_at lse_image_used
        local lse_cpu lse_memory lse_disk lse_real_disk_size
        
        # 首先从状态文件获取基本信息
        lse_os_type=$(echo "$container_json_info" | jq -r '.os // "未知"')
        lse_stored_ip=$(echo "$container_json_info" | jq -r '.ip // "未知"')
        lse_stored_password=$(echo "$container_json_info" | jq -r '.password // "未知"')
        lse_created_at=$(echo "$container_json_info" | jq -r '.created_at // "未知"')
        lse_image_used=$(echo "$container_json_info" | jq -r '.image // "未知"')
        lse_cpu=$(echo "$container_json_info" | jq -r '.cpu // "未设置"')
        lse_memory=$(echo "$container_json_info" | jq -r '.memory // "未设置"')
        lse_disk=$(echo "$container_json_info" | jq -r '.disk // "未设置"')
        lse_real_disk_size=$(echo "$container_json_info" | jq -r '.real_disk_size // "未设置"')
        
        # 然后用详细信息文件中的数据覆盖(如果存在)
        if [ -n "$container_details" ]; then
            local details_ip=$(echo "$container_details" | jq -r '.ip_address // ""')
            local details_password=$(echo "$container_details" | jq -r '.password // ""')
            local details_os=$(echo "$container_details" | jq -r '.os.info // ""')
            local details_image=$(echo "$container_details" | jq -r '.image // ""')
            local details_cpu=$(echo "$container_details" | jq -r '.resources.cpu // ""') 
            local details_memory=$(echo "$container_details" | jq -r '.resources.memory // ""')
            local details_disk=$(echo "$container_details" | jq -r '.resources.disk // ""')
            local details_real_disk=$(echo "$container_details" | jq -r '.real_disk_size // ""')
            
            [ -n "$details_ip" ] && lse_stored_ip="$details_ip"
            [ -n "$details_password" ] && lse_stored_password="$details_password"
            [ -n "$details_os" ] && lse_os_type="$details_os"
            [ -n "$details_image" ] && lse_image_used="$details_image"
            [ -n "$details_cpu" ] && lse_cpu="$details_cpu"
            [ -n "$details_memory" ] && lse_memory="$details_memory"
            [ -n "$details_disk" ] && lse_disk="$details_disk"
            [ -n "$details_real_disk" ] && lse_real_disk_size="$details_real_disk"
            
            # 同步回状态文件以保持一致性
            write_state "$(read_state | jq --arg name "$container_to_manage" \
                --arg ip "$lse_stored_ip" \
                --arg pass "$lse_stored_password" \
                --arg os "$lse_os_type" \
                --arg image "$lse_image_used" \
                --arg cpu "$lse_cpu" \
                --arg memory "$lse_memory" \
                --arg disk "$lse_disk" \
                --arg real_disk "$lse_real_disk_size" \
                '.containers[$name].ip = $ip | 
                 .containers[$name].password = $pass | 
                 .containers[$name].os = $os | 
                 .containers[$name].image = $image | 
                 .containers[$name].cpu = $cpu | 
                 .containers[$name].memory = $memory | 
                 .containers[$name].disk = $disk | 
                 .containers[$name].real_disk_size = $real_disk')"
        fi
        
        local live_lxd_status="未知"
        local live_lxd_ip="N/A"
        local lxd_live_info_json
        lxd_live_info_json=$(sudo "$LXD_CMD" list "$container_to_manage" --format json 2>/dev/null | jq '.[0]')
        if [[ -n "$lxd_live_info_json" && "$lxd_live_info_json" != "null" ]]; then
            live_lxd_status=$(echo "$lxd_live_info_json" | jq -r '.status // "未知"')
            live_lxd_ip=$(echo "$lxd_live_info_json" | jq -r '.state.network.eth0.addresses[]? | select(.family=="inet").address // "N/A"')
            
            # 如果实时IP与存储的不同，更新存储的IP
            if [ "$live_lxd_ip" != "N/A" ] && [ "$live_lxd_ip" != "$lse_stored_ip" ]; then
                lse_stored_ip="$live_lxd_ip"
                write_state "$(read_state | jq --arg name "$container_to_manage" --arg ip "$live_lxd_ip" '.containers[$name].ip = $ip')"
                update_container_details_file "$container_to_manage"
            fi
        else
            # 如果LXD中找不到容器，将状态标记为“不存在”
            live_lxd_status="${C_RED}不存在于LXD${C_RESET}"
        fi
        
         print_header "管理容器: ${C_YELLOW}$container_to_manage${C_RESET} (LXD状态: $live_lxd_status)"
        
        # --- [新] 精确获取并计算CPU真实配置 ---
        local effective_cpu_display="未设置"
        local lxd_cpu_cores=$(sudo "$LXD_CMD" config get "$container_to_manage" limits.cpu 2>/dev/null)
        local lxd_cpu_allowance=$(sudo "$LXD_CMD" config get "$container_to_manage" limits.cpu.allowance 2>/dev/null)
        
        if [ -n "$lxd_cpu_cores" ]; then
            if [ -n "$lxd_cpu_allowance" ] && [[ "$lxd_cpu_allowance" == *% ]]; then
                # 这是小数CPU的情况
                local allowance_val=${lxd_cpu_allowance%%%} # 移除 %
                # 使用 bc 计算等效核心数
                local effective_cores=$(bc <<< "scale=2; ${lxd_cpu_cores} * ${allowance_val} / 100")
                # 如果结果是 .50 这种，美化成 0.5
                effective_cores=$(printf "%.2f" "$effective_cores" | sed 's/\.00$//;s/^\./0./')
                effective_cpu_display="${effective_cores} 核 (${C_CYAN}配额模式${C_RESET}: ${lxd_cpu_cores} 物理核心, ${lxd_cpu_allowance} 配额)"
            else
                # 这是整数CPU的情况
                effective_cpu_display="${lxd_cpu_cores} 核"
            fi
        fi
        
        # --- 获取其他信息用于显示 ---
        update_container_details_file "$container_to_manage" >/dev/null
        local container_details=$(read_container_details_file "$container_to_manage")

        local lse_os_type=$(echo "$container_details" | jq -r '.os.info // "未知"')
        local lse_image_used=$(echo "$container_details" | jq -r '.image // "未知"')
        local lse_created_at=$(echo "$container_details" | jq -r '.created_at // "未知"')
        local live_lxd_ip=$(echo "$container_details" | jq -r '.ip_address // "N/A"')
        local lse_stored_password=$(echo "$container_details" | jq -r '.password // "未知"')
        local lse_memory=$(echo "$container_details" | jq -r '.resources.memory // "未设置"')
        local lse_disk=$(echo "$container_details" | jq -r '.resources.disk // "未设置"')
        local lse_real_disk_size=$(echo "$container_details" | jq -r '.real_disk_size // "未设置"')

        echo -e "  OS: $lse_os_type | 镜像: $lse_image_used | 创建于: $lse_created_at"
        echo -e "  IP (LXD): ${C_YELLOW}$live_lxd_ip${C_RESET} | 密码 (记录): ${C_YELLOW}$lse_stored_password${C_RESET}"
        # --- 使用新的CPU显示变量 ---
        echo -e "  资源配置: CPU=${C_YELLOW}${effective_cpu_display}${C_RESET}, 内存=${C_YELLOW}$lse_memory${C_RESET}, 磁盘=${C_YELLOW}$lse_disk${C_RESET}"
        if [ "$lse_real_disk_size" != "未设置" ] && [ "$lse_real_disk_size" != "null" ]; then
            echo -e "  ${C_GREEN}真实磁盘大小: $lse_real_disk_size${C_RESET} (容器内可见)"
        fi
        echo -e "--------------------------------------------------------"
        # ======================= CHANGE START =======================
        echo -e " 1. 进入 Shell                 2. 动态调整资源 (CPU/Mem)"
        echo -e " 3. 重置密码                   4. 尝试网络修复/测试 (简单版)"
        echo -e " 4a. 高级网络配置 (静态IP)   5. 查看实时日志"
        echo -e " 6. 删除此容器                7. 启动容器"
        echo -e " 8. 停止容器 (-f)             9. 重启容器 (-f)"
        echo -e " 10. 管理端口映射             13. 查看详细配置信息"
        echo -e " 12. 资源使用监控             14. 换系统 (保留配置)"
        echo "" # 空行，用于分隔
        echo -e " b. 返回上一级 (管理其他容器)"
        echo -e " h. 返回主菜单 (Home)"
        # ======================== CHANGE END ========================
        read -p "请为 '$container_to_manage' 输入选项: " menu_choice
        case "$menu_choice" in
            # [FIXED] 修复进入 Alpine Shell 的问题
            1) if [[ "$live_lxd_status" == "Running" ]]; then sudo "$LXD_CMD" exec "$container_to_manage" -- sh -c 'if [ -x /bin/bash ]; then exec /bin/bash; else exec /bin/sh; fi'; else log_error "容器未运行或不存在。"; fi ;;
            2) adjust_container_resources "$container_to_manage" ;;
            3)
                # 修改密码
                if [[ "$live_lxd_status" != "Running" ]]; then 
                    log_error "容器未运行或不存在。"
                    continue
                fi
                
               local new_password_val confirm_password_val
               read -sp "新密码: " new_password_val; echo
                if [ -z "$new_password_val" ]; then 
                    log_error "密码不能为空。";
                    continue
                fi
                
               read -sp "确认密码: " confirm_password_val; echo
                if [ "$new_password_val" != "$confirm_password_val" ]; then 
                    log_error "密码不匹配。";
                    continue
                fi
                
               if echo "root:${new_password_val}" | sudo "$LXD_CMD" exec "$container_to_manage" -- chpasswd; then
                   write_state "$(read_state | jq --arg cn_key "$container_to_manage" --arg np_val "$new_password_val" '(.containers[$cn_key]).password = $np_val')"
                   log_ok "密码已重置并记录。"
                else 
                    log_error "密码重置失败。"
                fi 
                ;;
            4) 
                if [[ "$live_lxd_status" == "Running" ]]; then 
                    fix_container_network_simple "$container_to_manage"
                else 
                    log_error "容器未运行或不存在。"
                fi 
                ;;
            "4a") 
                if [[ "$live_lxd_status" == "Running" ]]; then
                    read -p "输入IP后缀 (默认为10): " ip_suffix_input
                    ip_suffix_input=${ip_suffix_input:-10}
                    fix_container_network_advanced "$container_to_manage" "$ip_suffix_input"
                else 
                    log_error "容器未运行或不存在。"
                fi 
                ;;
            5) 
                        # 获取最近的容器控制台输出或日志
                        log_info "查看容器 ${container_to_manage} 的实时日志..."
                        # 尝试不同日志命令，确保至少一个能工作
                        if sudo "$LXD_CMD" console --follow "$container_to_manage" 2>/dev/null; then
                            : # 已经执行成功，无需做任何事
                        elif sudo "$LXD_CMD" exec "$container_to_manage" -- tail -f /var/log/syslog 2>/dev/null; then
                            : # 已经执行成功，无需做任何事
                        elif sudo "$LXD_CMD" exec "$container_to_manage" -- journalctl -f 2>/dev/null; then
                            : # 已经执行成功，无需做任何事
                        else
                            log_warn "无法获取容器 ${container_to_manage} 的日志。容器可能未运行或不存在。"
                        fi
                        ;;
            6) 
                 if ask_confirm "⚠️ 永久删除容器 '${container_to_manage}' 及其所有LSE记录?"; then
                    # 调用统一的清理函数
                    _delete_single_lse_container_fully "$container_to_manage"
                    # 成功删除后，退出当前容器的管理菜单，因为容器已不存在
                    break 
                fi
                ;;
            7) sudo "$LXD_CMD" start "$container_to_manage" ;;
            8) sudo "$LXD_CMD" stop -f "$container_to_manage" ;;
            # [FIXED] 修复重启已停止容器时报错的问题
            9) 
                log_info "正在重启容器 '${container_to_manage}'..."
                # 先强制停止，忽略错误（如果已经停止了）
                sudo "$LXD_CMD" stop -f "$container_to_manage" &>/dev/null || true
                # 然后启动
                if sudo "$LXD_CMD" start "$container_to_manage"; then
                    log_ok "容器 '${container_to_manage}' 已成功启动。"
                else
                    log_error "启动容器 '${container_to_manage}' 失败。"
                fi
                ;;
            10) configure_port_mapping "$container_to_manage" ;;
            #11) set_direct_resource_limits "$container_to_manage" ;;
            12) monitor_container_resources "$container_to_manage" ;;
            13) 
                        print_header "容器详细配置信息: ${C_YELLOW}$container_to_manage${C_RESET}"
                        local details_dir="$BASE_DIR/container_details"
                        local details_file="$details_dir/${container_to_manage}.json"
                        
                        if [ ! -f "$details_file" ]; then
                            log_warn "容器配置文件不存在，尝试创建..."
                            update_container_details_file "$container_to_manage"
                            if [ ! -f "$details_file" ]; then
                                log_error "无法创建容器配置文件。"
                                continue
                            fi
                        fi
                        
                        echo -e "配置文件路径: ${C_YELLOW}$details_file${C_RESET}\n"
                        echo -e "显示选项:"
                        echo -e " 1) 原始内容"
                        echo -e " 2) 带颜色格式化显示"
                        read -p "请选择显示方式 [1]: " display_option
                        
                        case "${display_option:-1}" in
                            1) cat "$details_file" ;;
                            2) cat "$details_file" | jq -C . | less -R ;;
                            *) cat "$details_file" ;;
                        esac
                        ;;
# 在 manage_single_container_menu 函数中，找到 case "$menu_choice" in
# 然后用下面的代码块，替换掉你现有的 case "14" 的所有内容。

            14) 
                print_header "为容器 ${C_YELLOW}$container_to_manage${C_RESET} 更换系统 (保留配置)"
                
                log_warn "此操作将【删除当前容器实例】，并使用【新系统】重新创建同名容器。"
                log_warn "将【保留并恢复】原有的配置：IP、密码、资源限制、端口映射等。"
                
                if ! ask_confirm "确定继续吗？这是不可逆操作！"; then
                    continue
                fi
                
                # --- 步骤 1: 备份和读取旧配置 ---
                log_info "步骤 1/7: 正在读取并备份当前容器的配置..."

                # 确保获取到最全的配置信息，更新一次详情文件
                update_container_details_file "$container_to_manage"
                
                # 从 state.json 和 lxc config 读取所有需要恢复的信息
                local old_info_json=$(read_state | jq ".containers.\"$container_to_manage\"")
                
                local old_cpu=$(echo "$old_info_json" | jq -r '.cpu // ""')
                [ -z "$old_cpu" ] && old_cpu=$(sudo "$LXD_CMD" config get "$container_to_manage" limits.cpu 2>/dev/null || echo "1")

                local old_memory=$(echo "$old_info_json" | jq -r '.memory // ""')
                [ -z "$old_memory" ] && old_memory=$(sudo "$LXD_CMD" config get "$container_to_manage" limits.memory 2>/dev/null || echo "512MB")

                local old_disk=$(echo "$old_info_json" | jq -r '.disk // ""')
                [ -z "$old_disk" ] && old_disk=$(sudo "$LXD_CMD" config device get "$container_to_manage" root size 2>/dev/null || echo "10GB")

                local old_password=$(echo "$old_info_json" | jq -r '.password // ""')
                if [ -z "$old_password" ]; then
                    old_password=$(head /dev/urandom | tr -dc A-Za-z0-9 | head -c 12)
                    log_info "未找到旧密码，已生成新密码: ${C_YELLOW}${old_password}${C_RESET}"
                fi

                local old_port_mappings_json
                old_port_mappings_json=$(get_state_value ".containers.\"$container_to_manage\".port_mappings")
                # [FIX] 确保即使是null也变成有效的空JSON对象
                [[ -z "$old_port_mappings_json" || "$old_port_mappings_json" == "null" ]] && old_port_mappings_json="{}"

                local old_storage_pool
                old_storage_pool=$(sudo "$LXD_CMD" config device get "$container_to_manage" root pool 2>/dev/null || echo "$EFFECTIVE_LXD_STORAGE_POOL")

                local old_ip_suffix
                old_ip_suffix=$(get_state_value ".containers.\"$container_to_manage\".ip" | awk -F. '{print $4}')
                [ -z "$old_ip_suffix" ] && old_ip_suffix=$((50 + RANDOM % 200)) # 如果没有IP记录，就随机生成一个后缀

                log_ok "配置读取完毕: CPU=${old_cpu}, Mem=${old_memory}, Disk=${old_disk}"

                # --- 步骤 2: 用户选择新镜像 ---
                log_info "步骤 2/7: 请为容器选择一个新的操作系统镜像..."
                
                local new_image_to_use=""
                echo " 1) 使用本地构建的LSE镜像"
                echo " 2) 使用官方标准云镜像"
                read -p "请输入选项 [1]: " image_source_choice
                image_source_choice=${image_source_choice:-1}
                
                case "$image_source_choice" in
                    1)
                        local images_array=($(get_lse_images_as_array))
                        if [ ${#images_array[@]} -eq 0 ]; then log_error "没有可用的LSE本地镜像。"; continue; fi
                        log_info "请选择用于部署的本地镜像:"
                        select img_choice in "${images_array[@]}"; do
                            if [ -n "$img_choice" ]; then new_image_to_use="$img_choice"; break; fi
                        done
                        ;;
                    2)
                        if ! select_official_image; then log_info "已取消选择官方镜像。"; continue; fi
                        # 确保官方镜像被复制到本地，以便快速使用
                        local official_image_alias="$SELECTED_OFFICIAL_IMAGE"
                        local local_alias="lse-official-$(echo "$official_image_alias" | sed -e 's/^images://' -e 's/[/.:]/-/g')"
                        if ! sudo "$LXD_CMD" image show "$local_alias" >/dev/null 2>&1; then
                             log_info "正在从官方源复制镜像到本地..."
                             sudo "$LXD_CMD" image copy "$official_image_alias" local: --alias="$local_alias" --public=false
                        fi
                        new_image_to_use="$local_alias"
                        ;;
                    *) log_error "无效选项。"; continue ;;
                esac
                
                if [ -z "$new_image_to_use" ]; then log_error "未选择任何镜像，操作中止。"; continue; fi
                log_ok "将使用新镜像 '${C_YELLOW}${new_image_to_use}${C_RESET}' 进行重建。"

                # --- 步骤 3: 停止并删除旧的容器实例 ---
                log_info "步骤 3/7: 正在停止并删除旧的容器实例..."
                sudo "$LXD_CMD" stop -f "$container_to_manage" &>/dev/null || true
                if ! sudo "$LXD_CMD" delete -f "$container_to_manage"; then
                    log_error "删除旧容器实例失败！操作中止。"
                    log_warn "请手动检查 'lxc list' 并清理残留的 '${container_to_manage}'。"
                    continue
                fi
                log_ok "旧容器实例已成功删除。"

                # --- 步骤 4: 创建新容器实例 (类似 deploy 函数) ---
                log_info "步骤 4/7: 正在使用新镜像和旧配置创建容器..."

                # 使用类似 deploy_containers 的方法创建容器
                if ! sudo "$LXD_CMD" launch "$new_image_to_use" "$container_to_manage" --storage "$old_storage_pool" --device "root,size=${old_disk}"; then
                    log_error "创建新容器实例失败！操作无法完成。"
                    # 关键：由于容器创建失败，我们需要从 LSE 记录中也删除它，避免产生孤儿记录
                    write_state "$(read_state | jq "del(.containers.\""$container_to_manage"\")")"
                    log_warn "已从LSE记录中移除 '${container_to_manage}' 的条目。"
                    continue
                fi
                
                # 立即设置CPU和内存限制
                set_cpu_limit_correctly() { # 这是一个内联的辅助函数，确保它在这里可用
                    local cname="$1"; local cpulim="$2"
                    if [[ "$cpulim" == *"."* ]]; then
                        local cores_int=$(printf "%.0f" "$(echo "$cpulim+0.999" | bc -l)"); [ "$cores_int" -eq 0 ] && cores_int=1
                        local allowance_percent=$(awk -v cpu="$cpulim" -v cores="$cores_int" 'BEGIN{printf "%.0f%%", (cpu/cores)*100}')
                        sudo "$LXD_CMD" config set "$cname" "limits.cpu=${cores_int}"; sudo "$LXD_CMD" config set "$cname" "limits.cpu.allowance=${allowance_percent}"
                    else
                        sudo "$LXD_CMD" config set "$cname" "limits.cpu=${cpulim}"; sudo "$LXD_CMD" config unset "$cname" "limits.cpu.allowance" &>/dev/null || true
                    fi
                }
                set_cpu_limit_correctly "$container_to_manage" "$old_cpu"
                sudo "$LXD_CMD" config set "$container_to_manage" "limits.memory=${old_memory}"

                log_ok "新容器实例创建成功。"

                # --- 步骤 5: 配置网络、密码和安装基础组件 ---
                log_info "步骤 5/7: 正在配置网络、恢复密码并安装基础环境..."
                
                # a. 配置网络
                fix_container_network_advanced "$container_to_manage" "$old_ip_suffix"

                # b. 安装基础组件 (sshd, bash等)
                _initialize_container_base_environment "$container_to_manage"
                
                # c. 恢复密码
                echo "root:${old_password}" | sudo "$LXD_CMD" exec "$container_to_manage" -- chpasswd

                log_ok "基础环境配置完毕。"

                # --- 步骤 6: 恢复端口映射和应用真实磁盘限制 ---
                log_info "步骤 6/7: 正在恢复端口映射并调整内部磁盘大小..."

                # a. 恢复端口映射
                restore_port_mappings "$container_to_manage" "$old_port_mappings_json"
                
                # b. 应用真实磁盘限制 (df -h)
                if [[ "$USE_REAL_DISK_LIMIT" = true && ("$storage_driver" == "zfs" || "$storage_driver" == "btrfs") ]]; then
                    set_real_disk_limit "$container_to_manage" "$old_disk"
                fi

                log_ok "高级配置恢复完毕。"

                # --- 步骤 7: 更新 LSE 配置文件 ---
                log_info "步骤 7/7: 正在更新 LSE 状态文件..."

                local new_ip
                new_ip=$(get_state_value ".containers.\"$container_to_manage\".ip")
                
                local os_type_from_image="unknown"; 
                case "$new_image_to_use" in 
                    *ubuntu*) os_type_from_image="ubuntu" ;; *debian*) os_type_from_image="debian" ;;
                    *almalinux*) os_type_from_image="almalinux" ;; *rocky*) os_type_from_image="rocky" ;;
                    *centos*) os_type_from_image="centos" ;; *alpine*) os_type_from_image="alpine" ;; 
                esac

                # 更新 state.json 中的 image 和 os 字段，其他保留
                write_state "$(read_state | jq \
                    --arg name "$container_to_manage" \
                    --arg image "$new_image_to_use" \
                    --arg os "$os_type_from_image" \
                    '.containers[$name].image = $image | .containers[$name].os = $os'
                )"
                
                # 最后，彻底更新一次容器的详细信息文件
                update_container_details_file "$container_to_manage"

                log_ok "LSE 配置文件更新完毕。"
                print_header "${C_GREEN}容器 '${container_to_manage}' 重装系统成功！${C_RESET}"
                echo -e "  新系统镜像: ${C_YELLOW}${new_image_to_use}${C_RESET}"
                echo -e "  IP 地址: ${C_YELLOW}${new_ip}${C_RESET}"
                echo -e "  密    码: ${C_YELLOW}${old_password}${C_RESET}"
                
                # 操作成功后，退出当前循环，返回到容器列表
                break
                ;;
            # ======================= CHANGE START =======================
            h|H) return 99 ;; # 返回一个特殊码，表示“返回主菜单”
            # ======================== CHANGE END ========================
            b|B) break ;;
            *) log_error "无效选项 '$menu_choice'。" ;;
        esac
        if [[ ! "$menu_choice" =~ ^[bB]$ ]]; then ask_continue; fi
    done
    # 正常退出循环（用户按b）时，返回0
    return 0
}

# ==================== 从这里开始，用下面的代码替换整个函数 ====================
adjust_container_resources() { 
    local container_name_adj="$1"
    print_header "动态调整资源: ${C_YELLOW}$container_name_adj${C_RESET}"

    # --- [修改] 精确获取并计算CPU当前真实配置 ---
    local effective_cpu_display="未设置"
    local current_cpu_val=$(sudo "$LXD_CMD" config get "$container_name_adj" limits.cpu 2>/dev/null)
    local current_cpu_allowance_val=$(sudo "$LXD_CMD" config get "$container_name_adj" limits.cpu.allowance 2>/dev/null)
    
    if [ -n "$current_cpu_val" ]; then
        if [ -n "$current_cpu_allowance_val" ] && [[ "$current_cpu_allowance_val" == *% ]]; then
            local allowance_val=${current_cpu_allowance_val%%%}
            local effective_cores=$(bc <<< "scale=2; ${current_cpu_val} * ${allowance_val} / 100" | sed 's/\.00$//;s/^\./0./')
            effective_cpu_display="${effective_cores} 核 (配额模式)"
        else
            effective_cpu_display="${current_cpu_val} 核"
        fi
    fi
    
    local current_memory_val=$(sudo "$LXD_CMD" config get "$container_name_adj" limits.memory 2>/dev/null)
    
    log_info "当前资源限制:"
    echo "  - CPU: ${effective_cpu_display}"
    echo "  - 内存: ${current_memory_val:-未设置}"
    echo ""
    log_info "新限制 (留空不改, 输入 'unset' 移除):"
    
    read -p "  -> 新的 CPU 核心数 (如 1, 0.5, unset): " new_cpu_input
    if [ -n "$new_cpu_input" ]; then
        if [[ "$new_cpu_input" =~ ^[Uu][Nn][Ss][Ee][Tt]$ ]]; then
            if sudo "$LXD_CMD" config unset "$container_name_adj" limits.cpu && sudo "$LXD_CMD" config unset "$container_name_adj" limits.cpu.allowance; then
                log_ok "CPU限制已移除。"
            else
                log_error "移除CPU限制失败。"
            fi
        # 直接调用 set_cpu_limit_correctly 函数，它的逻辑是正确的
        elif set_cpu_limit_correctly "$container_name_adj" "$new_cpu_input"; then
             log_ok "CPU 限制已成功更新为等效 ${new_cpu_input} 核。"
        else
             log_error "设置 CPU 限制失败。请检查输入值是否有效 (如 1, 2, 0.5)。"
        fi
    fi
    
    read -p "  -> 新的内存大小 (如 512MB, 1GB, unset): " new_memory_input
    if [ -n "$new_memory_input" ]; then
        if [[ "$new_memory_input" =~ ^[Uu][Nn][Ss][Ee][Tt]$ ]]; then
            if sudo "$LXD_CMD" config unset "$container_name_adj" limits.memory; then
                log_ok "内存限制已移除。"
            else
                log_error "移除内存限制失败。"
            fi
        elif [[ "$new_memory_input" =~ ^[0-9]+(MB|GB|MiB|GiB|TB|TiB)$ ]]; then
            if sudo "$LXD_CMD" config set "$container_name_adj" limits.memory "$new_memory_input"; then
                log_ok "内存限制已设置为 $new_memory_input"
            else
                log_error "设置内存限制失败。"
            fi
        else
            log_error "内存值格式无效 (例如: 512MB, 1GB)。"
        fi
    fi
}
# ==================== 到这里替换结束 (即函数的右花括号) ====================

# 直接设置资源限制
set_direct_resource_limits() {
    local container_name="$1"
    print_header "直接设置资源限制: ${C_YELLOW}$container_name${C_RESET}"
    
    # 获取当前资源限制
    local current_cpu=$(sudo "$LXD_CMD" config get "$container_name" limits.cpu 2>/dev/null || echo "未设置")
    local current_memory=$(sudo "$LXD_CMD" config get "$container_name" limits.memory 2>/dev/null || echo "未设置")
    local current_disk=$(sudo "$LXD_CMD" config device get "$container_name" root size 2>/dev/null || echo "未设置")
    
    log_info "当前资源限制:"
    echo "  - CPU: ${current_cpu}"
    echo "  - 内存: ${current_memory}"
    echo "  - 磁盘: ${current_disk}"
    echo ""
    
    # 设置CPU限制
    read -p "设置CPU核心数 (如: 1, 0.5) [保持当前值]: " new_cpu
    if [ -n "$new_cpu" ]; then
        if [[ "$new_cpu" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            if [[ "$new_cpu" == *"."* ]]; then
                # 处理小数CPU值
                local cores_int allowance_percent
                cores_int=$(printf "%.0f" "$(echo "$new_cpu+0.999" | bc -l)")
                [ "$cores_int" -eq 0 ] && cores_int=1
                allowance_percent=$(awk -v new_cpu_v="$new_cpu" -v cores_int_v="$cores_int" 'BEGIN{printf "%.0f%%", (new_cpu_v/cores_int_v)*100}')
                
                if sudo "$LXD_CMD" config set "$container_name" limits.cpu "$cores_int" && \
                   sudo "$LXD_CMD" config set "$container_name" limits.cpu.allowance "$allowance_percent"; then
                    log_ok "CPU 限制已设置为 $new_cpu 核 ($cores_int 核心，$allowance_percent 配额)"
                    
                    # 更新状态文件中的CPU值
                    write_state "$(read_state | jq --arg cn "$container_name" --arg cpu "$new_cpu" '.containers[$cn].cpu = $cpu')"
                else
                    log_error "设置 CPU 限制失败。"
                fi
            else
                # 整数CPU值
                if sudo "$LXD_CMD" config set "$container_name" limits.cpu "$new_cpu"; then
                    sudo "$LXD_CMD" config unset "$container_name" limits.cpu.allowance &>/dev/null || true
                    log_ok "CPU 限制已设置为 $new_cpu 核"
                    
                    # 更新状态文件中的CPU值
                    write_state "$(read_state | jq --arg cn "$container_name" --arg cpu "$new_cpu" '.containers[$cn].cpu = $cpu')"
                else
                    log_error "设置 CPU 限制失败。"
                fi
            fi
        else
            log_error "CPU值无效，应为数字。"
        fi
    fi
    
    # 设置内存限制
    read -p "设置内存大小 (如: 512MB, 1GB) [保持当前值]: " new_memory
    if [ -n "$new_memory" ]; then
        if [[ "$new_memory" =~ ^[0-9]+(MB|GB|MiB|GiB)$ ]]; then
            if sudo "$LXD_CMD" config set "$container_name" limits.memory "$new_memory"; then
                log_ok "内存限制已设置为 $new_memory"
                
                # 更新状态文件中的内存值
                write_state "$(read_state | jq --arg cn "$container_name" --arg mem "$new_memory" '.containers[$cn].memory = $mem')"
            else
                log_error "设置内存限制失败。"
            fi
        else
            log_error "内存值格式无效，应为数字+单位(如 512MB)。"
        fi
    fi
    
    # 设置磁盘大小限制
    read -p "设置磁盘大小 (如: 10GB, 20GiB) [保持当前值]: " new_disk
    if [ -n "$new_disk" ]; then
        if [[ "$new_disk" =~ ^[0-9]+(MB|GB|MiB|GiB|TB|TiB)$ ]]; then
            if sudo "$LXD_CMD" config device override "$container_name" root size="$new_disk"; then
                log_ok "磁盘大小已设置为 $new_disk (可能需要重启容器才能生效)"
                
                # 更新状态文件中的磁盘值
                write_state "$(read_state | jq --arg cn "$container_name" --arg disk "$new_disk" '.containers[$cn].disk = $disk')"
            else
                log_error "设置磁盘大小失败。"
            fi
        else
            log_error "磁盘大小格式无效，应为数字+单位(如 10GB)。"
        fi
    fi
    
    # 更新容器详细信息文件
    update_container_details_file "$container_name"
}

# ========================================================================
# [ULTIMATE FIX] 终极重置函数 v2.0
# ========================================================================
# 此版本增强了清理能力，可以处理因异常中断导致的孤立资源。
# 清理顺序: 容器 -> 镜像 -> 配置文件 -> 存储卷 -> 存储池
# ========================================================================
reset_system() {
    if ! check_root || ! check_lxd; then return 1; fi
    print_header "8. 💥 完全重置LSE系统 (终极清理版 v2.0)"
    log_warn "此操作将移除LSE管理的所有容器、镜像、网络、存储池和数据目录。"
    log_warn "将尝试清理所有使用'lse-pool'的资源，包括可能残留的僵尸容器。"
    if ! ask_confirm "确定重置吗?"; then return; fi
    if ! ask_confirm "再次确认: 真的要重置吗?"; then return; fi

    # --- 步骤 1: 删除所有LSE状态文件中记录的容器 ---
    # (保留原有逻辑，作为第一道防线)
    log_info "【清理阶段 1/5】正在删除LSE状态文件中记录的容器..."
    local containers_in_state_file
    mapfile -t containers_in_state_file < <(jq -r '.containers | keys | .[]' "$STATE_FILE" 2>/dev/null)
    if [ ${#containers_in_state_file[@]} -gt 0 ]; then
        for container_name_to_delete in "${containers_in_state_file[@]}"; do
            log_info "  -> 停止并删除容器: $container_name_to_delete"
            sudo "$LXD_CMD" stop -f "$container_name_to_delete" &>/dev/null || true
            sudo "$LXD_CMD" delete -f "$container_name_to_delete" &>/dev/null || true
        done
        log_ok "LSE记录的容器处理完毕。"
    else
        log_info "LSE状态文件中没有记录的容器。"
    fi
    
    # --- 步骤 2: 强制删除所有使用 lse-pool 的容器 (处理僵尸容器) ---
    log_info "【清理阶段 2/5】正在扫描并强制删除所有使用 'lse-pool' 的残留容器..."
    local zombie_containers
    mapfile -t zombie_containers < <(sudo "$LXD_CMD" list --format=json | jq -r ".[] | select(.devices.root.pool == \"$LXD_STORAGE_POOL_DEFAULT_NAME\") | .name" 2>/dev/null)
    if [ ${#zombie_containers[@]} -gt 0 ]; then
        log_warn "发现 ${#zombie_containers[@]} 个残留容器，将强制清理！"
        for z_container in "${zombie_containers[@]}"; do
             log_info "  -> 强制停止并删除僵尸容器: $z_container"
             sudo "$LXD_CMD" stop -f "$z_container" &>/dev/null || true
             sudo "$LXD_CMD" delete -f "$z_container" &>/dev/null || true
        done
        log_ok "所有残留容器已清理。"
    else
        log_info "未发现使用 'lse-pool' 的残留容器。"
    fi

    # --- 步骤 3: 删除所有LSE自定义镜像 ---
    log_info "【清理阶段 3/5】正在删除所有 'lse-*' 镜像..."
    local lse_images_to_delete_array
    mapfile -t lse_images_to_delete_array < <(get_lse_images_as_array)
    if [ ${#lse_images_to_delete_array[@]} -gt 0 ]; then
        for image_alias_to_delete in "${lse_images_to_delete_array[@]}"; do
            log_info "  -> 删除镜像: $image_alias_to_delete"
            sudo "$LXD_CMD" image delete "$image_alias_to_delete" &>/dev/null || true
        done
        log_ok "LSE镜像删除完成。"
    else
        log_info "没有找到LSE镜像。"
    fi

    # --- 步骤 4: 解除所有LXD配置文件对 lse-pool 的占用 ---
    log_info "【清理阶段 4/5】正在检查并解除LXD配置文件对 'lse-pool' 的占用..."
    local profiles_list
    mapfile -t profiles_list < <(sudo "$LXD_CMD" profile list --format=csv | cut -d, -f1)
    for profile_name in "${profiles_list[@]}"; do
        # 检查profile的root设备是否使用了lse-pool
        if sudo "$LXD_CMD" profile device get "$profile_name" root pool 2>/dev/null | grep -q "$LXD_STORAGE_POOL_DEFAULT_NAME"; then
            log_info "  -> 发现配置文件 '$profile_name' 正在使用 'lse-pool'，将移除其root设备..."
            sudo "$LXD_CMD" profile device remove "$profile_name" root &>/dev/null || log_warn "  -> 从 '$profile_name' 移除root设备失败，可能仍被占用。"
        fi
    done
    log_ok "配置文件检查与解除操作完成。"

    # --- 步骤 5: 最终尝试删除LSE存储池 ---
    # 注意：此时所有容器、镜像、配置文件的依赖理论上都已解除
    log_info "【清理阶段 5/5】正在删除LSE存储池..."
    if sudo "$LXD_CMD" storage show "$LXD_STORAGE_POOL_DEFAULT_NAME" &>/dev/null; then
        log_info "  -> 删除存储池: $LXD_STORAGE_POOL_DEFAULT_NAME"
        if ! sudo "$LXD_CMD" storage delete "$LXD_STORAGE_POOL_DEFAULT_NAME"; then
            # 如果此时仍然失败，说明还有更深层次的问题，比如残留的存储卷
            log_warn "删除存储池 '$LXD_STORAGE_POOL_DEFAULT_NAME' 失败，将尝试清理其上的所有残留卷..."
            
            # 终极手段：删除池上所有类型的卷
            local all_volumes
            mapfile -t all_volumes < <(sudo "$LXD_CMD" storage volume list "$LXD_STORAGE_POOL_DEFAULT_NAME" --format=csv | cut -d, -f1)
            if [ ${#all_volumes[@]} -gt 0 ]; then
                 for vol in "${all_volumes[@]}"; do
                    log_info "    -> 强制删除残留卷: $vol"
                    sudo "$LXD_CMD" storage volume delete "$LXD_STORAGE_POOL_DEFAULT_NAME" "$vol" &>/dev/null
                 done
                 # 再次尝试删除存储池
                 log_info "  -> 再次尝试删除存储池..."
                 sudo "$LXD_CMD" storage delete "$LXD_STORAGE_POOL_DEFAULT_NAME" &>/dev/null || log_error "致命错误：即使清理了所有卷，存储池 '$LXD_STORAGE_POOL_DEFAULT_NAME' 依然无法删除！"
            fi
        fi
    else
        log_info "  -> LSE存储池 '$LXD_STORAGE_POOL_DEFAULT_NAME' 不存在。"
    fi
    log_ok "存储池清理操作完成。"

    # --- 后续清理：删除LSE数据目录和CLI链接 ---
    log_info "正在删除LSE数据和缓存目录..."
    for dir_to_clean in "${LSE_CLEANUP_DIRS[@]}"; do
        if [ -d "$dir_to_clean" ]; then
            log_info "  -> 删除目录: $dir_to_clean"
            sudo rm -rf "$dir_to_clean"
        fi
    done

    if [ -L "$CLI_SYMLINK" ]; then
        log_info "正在删除命令行工具符号链接..."
        sudo rm -f "$CLI_SYMLINK"
    fi

    log_ok "LSE系统已完全重置。"
}

install_cli() {
    if ! check_root; then return 1; fi
    print_header "9. 安装/更新命令行工具 (lse)"
    local this_script_full_path
    this_script_full_path="$(realpath "${BASH_SOURCE[0]}")"
    log_info "此脚本的完整路径是: ${this_script_full_path}"
    log_info "目标符号链接: ${CLI_SYMLINK}"
    if ! ask_confirm "是否继续创建/更新此符号链接?"; then return; fi
    local cli_symlink_target_dir
    cli_symlink_target_dir=$(dirname "$CLI_SYMLINK")
    if [ ! -d "$cli_symlink_target_dir" ]; then
        log_info "目录 '$cli_symlink_target_dir' 不存在，尝试创建它..."
        if sudo mkdir -p "$cli_symlink_target_dir"; then
            log_ok "目录 '$cli_symlink_target_dir' 已创建。"
        else
            log_error "创建目录 '$cli_symlink_target_dir' 失败。无法安装CLI工具。"
            return 1
        fi
    fi
    if sudo ln -sf "$this_script_full_path" "$CLI_SYMLINK"; then
        if sudo chmod +x "$CLI_SYMLINK"; then
            log_ok "命令行工具 'lse' 已成功安装/更新！"
            log_info "您现在应该可以从任何地方运行 'sudo lse' 命令了 (可能需要新的终端会话)。"
        else
            log_error "设置 '${CLI_SYMLINK}' 为可执行失败。"
            return 1
        fi
    else
        log_error "创建符号链接 '${CLI_SYMLINK}' -> '${this_script_full_path}' 失败！"
        return 1
    fi
}

# --- 主菜单函数 ---
main_menu() {
    local SCRIPT_VERSION="76.7.1"
    
    # 检查并安装依赖
    if ! check_and_install_dependencies; then
        log_error "依赖检查或安装失败，请解决上述问题后重试。"
        exit 1
    fi
    
    init_data_dir
    
    # 检查LXD版本兼容性
    if check_lxd >/dev/null 2>&1; then
        check_lxd_version_compatibility
    fi

    local run_init_lxd_env_on_startup=0

    if [ -z "$EFFECTIVE_LXD_STORAGE_POOL" ]; then
        EFFECTIVE_LXD_STORAGE_POOL="$LXD_STORAGE_POOL_DEFAULT_NAME"
        run_init_lxd_env_on_startup=1
    elif [ "$EFFECTIVE_LXD_STORAGE_POOL" == "$LXD_STORAGE_POOL_DEFAULT_NAME" ]; then
        if check_lxd >/dev/null 2>&1; then
            if ! sudo "$LXD_CMD" storage show "$EFFECTIVE_LXD_STORAGE_POOL" &>/dev/null; then
                run_init_lxd_env_on_startup=1
            fi
        fi
    else
        if check_lxd >/dev/null 2>&1; then
            if ! sudo "$LXD_CMD" storage show "$EFFECTIVE_LXD_STORAGE_POOL" &>/dev/null; then
                log_warn "Startup: Storage pool '$EFFECTIVE_LXD_STORAGE_POOL}' does not exist or is not accessible. Consider running option [1]."
            fi
        fi
    fi

    local check_network_on_startup=0
    if check_lxd >/dev/null 2>&1; then
        if ! sudo "$LXD_CMD" profile show default | grep -q "devices:" || ! sudo "$LXD_CMD" profile show default | grep -q -A 5 "eth0:"; then
            check_network_on_startup=1
        fi
    fi

    if [ "$run_init_lxd_env_on_startup" -eq 1 ] || [ "$check_network_on_startup" -eq 1 ]; then
        if check_lxd >/dev/null 2>&1; then
             log_info "Startup: 检测到需要初始化环境，将执行LXD环境初始化 (存储池和网络)。"
             init_lxd_env
        else
            log_warn "Startup: LXD服务不可访问。跳过环境初始化。请稍后手动运行选项 [1]。"
        fi
    fi

    while true; do
        print_header "LSE - LXD 系统环境管理器 (v${SCRIPT_VERSION} - 官方/自定义镜像版)"
        local lxd_is_online=0
        if check_lxd >/dev/null 2>&1; then lxd_is_online=1; fi

        if [ $lxd_is_online -eq 1 ]; then
            local lse_image_count=0 lse_container_count=0
            lse_image_count=$(get_lse_images_as_array | wc -l)
            if [ -f "$STATE_FILE" ] && jq -e . "$STATE_FILE" >/dev/null 2>&1; then
                 lse_container_count=$(jq '.containers | keys | length' "$STATE_FILE")
            else
                 lse_container_count=0
                 if [ ! -f "$STATE_FILE" ]; then 
                    init_data_dir
                 elif ! jq -e . "$STATE_FILE" >/dev/null 2>&1; then
                    log_error "状态文件 ($STATE_FILE) 损坏！请检查或删除它后重试。"
                 fi
            fi
            
            local network_status="未配置"
            if sudo "$LXD_CMD" profile show default | grep -q "devices:" && sudo "$LXD_CMD" profile show default | grep -q -A 5 "eth0:"; then
                network_status="${C_GREEN}已配置${C_RESET}"
            else
                network_status="${C_RED}未配置${C_RESET} (运行选项 [1] 自动配置)"
            fi
            
            local pool_info="" # Placeholder for storage pool info if needed
            echo -e "  LXD 状态: ${C_GREEN}在线${C_RESET} | 存储池: ${C_YELLOW}${EFFECTIVE_LXD_STORAGE_POOL}${C_RESET} | 网络: $network_status"
            echo -e "  LSE 镜像: ${C_GREEN}${lse_image_count}${C_RESET} | LSE 容器: ${C_GREEN}${lse_container_count}${C_RESET}"
        else
            echo -e "  LXD 状态: ${C_RED}离线或无法访问！${C_RESET}"
            echo -e "  ${C_YELLOW}多数功能需LXD在线。请先解决LXD服务问题。${C_RESET}"
        fi
        echo -e "--------------------------------------------------------"
        echo -e " 1. 初始化/检查 LXD 环境 (存储池和网络)"
        echo -e " 2. ${C_GREEN}构建自定义本地LSE镜像${C_RESET}"
        echo -e " 3. ${C_YELLOW}批量部署容器 (可选官方/本地镜像)${C_RESET}"
        echo -e " 4. 管理已部署的LSE容器"
        echo -e " 5. ${C_BLUE}资源监控和管理${C_RESET}"
        echo -e " 6. ${C_BLUE}批量端口映射配置${C_RESET}"
        echo -e " 7. ${C_BLUE}存储池管理${C_RESET}"
        echo -e " 8. ${C_BLUE}网络管理${C_RESET}"
        echo -e ""
        echo -e " 9. ${C_RED}💥清除功能${C_RESET}"
        echo -e " 10. 安装/更新命令行工具 (lse)"
        echo -e " q. 退出脚本"
        echo -e "--------------------------------------------------------"
        read -p "请输入选项: " user_choice
        if [[ "$user_choice" =~ ^[1-8]$ ]] && [ $lxd_is_online -eq 0 ]; then
            log_error "LXD服务无法访问。此操作无法执行。"
            ask_continue
            continue
        fi
        case "$user_choice" in
            1) init_lxd_env ;;
            2) build_custom_image ;;
            3) deploy_containers ;;
            4) manage_containers ;;
            5) resource_management_menu ;;
            6) batch_port_mapping ;;
            7) manage_storage_pools ;;
            8) network_management_menu ;;
            9) clear_menu ;;
            10) install_cli ;;
            q|Q) echo -e "\n再见！"; exit 0 ;;
            *) log_error "无效选项 '$user_choice'。" ;;
        esac
        if [[ ! "$user_choice" =~ ^[qQ]$ ]]; then
            ask_continue
        fi
    done
}

# 网络管理菜单
network_management_menu() {
    if ! check_root || ! check_lxd; then return 1; fi
    
    while true; do
        print_header "LXD 网络管理"
        echo -e " 1. 检查/设置 LXD 网络"
        echo -e " 2. 批量为容器分配静态IP"
        echo -e " 3. 查看容器网络信息"
        echo -e " 4. 设置防火墙规则"
        echo -e " b. 返回上一级"
        
        read -p "请输入选项: " net_choice
        case "$net_choice" in
            1) check_and_setup_lxd_network ;;
            2) batch_assign_static_ip ;;
            3) show_all_containers_network_info ;;
            4) check_and_setup_firewall_rules ;;
            b|B) return 0 ;;
            *) log_error "无效选项 '$net_choice'。" ;;
        esac
        
        if [[ ! "$net_choice" =~ ^[bB]$ ]]; then
            ask_continue
        fi
    done
}

# 显示所有容器的网络信息
show_all_containers_network_info() {
    if ! check_root || ! check_lxd; then return 1; fi
    print_header "容器网络信息"
    
    # 获取容器列表
    local containers_list_array=()
    mapfile -t containers_list_array < <(get_state_value '.containers | keys | .[]' 2>/dev/null)
    
    if [ ${#containers_list_array[@]} -eq 0 ]; then
        log_warn "没有找到由LSE管理的容器。"
        return 1
    fi
    
    printf "| %-30s | %-10s | %-18s | %-30s | %-18s |\n" "容器名" "状态" "IPv4地址" "IPv6地址" "MAC地址"
    printf "|-%-30s-|-%-10s-|-%-18s-|-%-30s-|-%-18s-|\n" "------------------------------" "----------" "------------------" "------------------------------" "------------------"

    for container_name in "${containers_list_array[@]}"; do
        # 检查容器是否存在
        if ! sudo "$LXD_CMD" list "$container_name" --format=json &>/dev/null; then
            printf "| %-30s | %-18s | %-18s | %-30s | %-18s |\n" "$container_name" "$(echo -e ${C_RED}不存在${C_RESET})" "-" "-" "-"
            continue
        fi
        
        local info
        info=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq '.[0]')
        
        # 获取容器状态
        local container_status
        container_status=$(echo "$info" | jq -r '.status')
        
        if [ "$container_status" != "Running" ]; then
            printf "| %-30s | %-18s | %-18s | %-30s | %-18s |\n" "$container_name" "$(echo -e ${C_YELLOW}$container_status${C_RESET})" "-" "-" "-"
            continue
        fi
        
        # 获取IPv4地址
        local ipv4_address
        ipv4_address=$(echo "$info" | jq -r '.state.network.eth0.addresses[]? | select(.family=="inet").address // "N/A"')
        
        # 获取IPv6地址
        local ipv6_address
        ipv6_address=$(echo "$info" | jq -r '.state.network.eth0.addresses[]? | select(.family=="inet6" and (.scope=="global" or .scope=="")) | .address // "N/A"')
        
        # 获取MAC地址
        local mac_address
        mac_address=$(echo "$info" | jq -r '.state.network.eth0.hwaddr // "N/A"')
        
        printf "| %-30s | %-17s | %-18s | %-30s | %-18s |\n" "$container_name" "$(echo -e ${C_GREEN}$container_status${C_RESET})" "$(echo -e ${C_BLUE}$ipv4_address${C_RESET})" "$ipv6_address" "$mac_address"
    done
    
    return 0
}

# --- 依赖检查和安装 ---
check_and_install_dependencies() {
    log_info "检查必要依赖..."
    
    local missing_deps=()
    command -v jq &>/dev/null || missing_deps+=("jq")
    command -v bc &>/dev/null || missing_deps+=("bc")
    # [FIX] 添加 curl 作为必要依赖
    command -v curl &>/dev/null || missing_deps+=("curl")
    command -v lxc &>/dev/null || missing_deps+=("zfsutils-linux")
    
    if [ ${#missing_deps[@]} -gt 0 ]; then
        log_warn "缺少依赖: ${missing_deps[*]}尝试自动安装..."
        if command -v apt-get &>/dev/null; then
            if ! sudo apt-get update -qq || ! sudo apt-get install -y "${missing_deps[@]}"; then
                log_error "依赖安装失败，请手动安装: sudo apt-get install ${missing_deps[*]}"
                return 1
            fi
        elif command -v yum &>/dev/null; then
            if ! sudo yum install -y "${missing_deps[@]}"; then
                log_error "依赖安装失败，请手动安装: sudo yum install ${missing_deps[*]}"
                return 1
            fi
        else
            log_error "无法自动安装依赖，请手动安装: ${missing_deps[*]}"
            return 1
        fi
        log_ok "依赖 ${missing_deps[*]} 安装成功。"
    else
        log_ok "jq, bc, curl 依赖已满足。"
    fi
    
    # 检查LXD
    if ! [ -x "$LXD_CMD" ] && ! command -v lxc &>/dev/null; then
        log_warn "未安装LXD，尝试通过snap安装..."
        if command -v snap &>/dev/null; then
            if sudo snap install lxd; then
                log_ok "LXD 安装成功。可能需要重新登录或重启以使环境生效。"
                LXD_CMD="/snap/bin/lxc"
                log_info "正在进行LXD初始化..."
                if sudo "$LXD_CMD" init --auto; then
                    log_ok "LXD 自动初始化成功。"
                else
                    log_warn "LXD 自动初始化失败，请手动运行 'sudo lxd init'。"
                fi
            else
                log_error "通过snap安装LXD失败。请参考LXD官方文档手动安装。"
                return 1
            fi
        else
            log_error "未找到snap。请先安装snapd (e.g., sudo apt install snapd) 或参考LXD文档进行其他方式的安装。"
            return 1
        fi
    else
        if [ -x "$LXD_CMD" ]; then
             log_ok "LXD 已安装: $LXD_CMD"
        elif command -v lxc &>/dev/null; then
            LXD_CMD=$(command -v lxc)
            log_ok "LXD 已安装: $LXD_CMD"
        fi
    fi
    
    return 0
}
# =================== 最终版 monitor_container_resources (融合新旧功能) ===================


monitor_container_resources() {
    local container_name="$1"
    if ! check_container_exists "$container_name"; then log_error "容器 $container_name 不存在"; return 1; fi

    # [NEW] 检查是否支持新的实时API
    if sudo "$LXD_CMD" query /1.0 &>/dev/null; then
        monitor_container_resources_new "$container_name"
    else
        # [FALLBACK] 如果不支持，则回退到旧的监控方式
        log_warn "您的LXD版本较旧，不支持高级实时监控API。将使用基本信息模式。"
        monitor_container_resources_legacy "$container_name"
    fi
}

# =================== 修复版 generate_bar ===================
generate_bar() {
    local percentage
    percentage=$(printf "%.0f" "$1")
    # [FIXED] 确保百分比不会超过100
    if (( percentage > 100 )); then percentage=100; fi
    if (( percentage < 0 )); then percentage=0; fi
    
    local num_chars=20
    local num_filled=$((percentage * num_chars / 100))
    local bar=""
    for ((j=0; j<num_filled; j++)); do bar+="="; done
    local color="${C_GREEN}"
    if (( percentage > 50 )); then color="${C_YELLOW}"; fi
    if (( percentage > 85 )); then color="${C_RED}"; fi
    
    printf "[${color}%-${num_chars}s${C_RESET}]" "$bar"
}



# [ULTIMATE FINAL VERSION v4.6 - CPU Display Fix]
# ========================================================================
monitor_container_resources_new() {
    local container_name="$1"
    trap 'echo -e "\n${C_GREEN}已停止实时监控${C_RESET}"; return 0' INT
    
    # --- [NEW] 跨平台依赖检查与自我修复 ---
    # ... (这部分自我修复逻辑是正确的，保持不变) ...
    log_info "正在检查容器 '$container_name' 的监控工具..."
    if ! sudo "$LXD_CMD" exec "$container_name" -- ps --no-headers -o pid >/dev/null 2>&1; then
        log_warn "容器内监控工具功能不完整，尝试自动安装增强包..."
        local install_script='
            echo "-> Detecting package manager..."
            if command -v apk >/dev/null; then apk update && apk add --no-cache procps;
            elif command -v apt-get >/dev/null; then apt-get update -qq && apt-get install -y -qq procps;
            elif command -v dnf >/dev/null; then dnf install -y -q procps-ng;
            elif command -v yum >/dev/null; then yum install -y -q procps-ng;
            else echo "-> Error: Unknown package manager."; exit 1;
            fi
        '
        if sudo "$LXD_CMD" exec "$container_name" -- sh -c "$install_script"; then
            log_ok "监控工具包安装/更新成功！"
        else
            log_error "自动安装监控工具包失败。监控信息可能不完整。"
        fi
    else
        log_ok "监控工具已满足要求。"
    fi
    sleep 1

    _format_kib() {
        local kib=$1
        if ! [[ "$kib" =~ ^[0-9]+$ ]]; then echo "N/A"; return; fi
        if (( kib < 1024 )); then printf "%d KiB" "$kib"
        elif (( kib < 1048576 )); then awk -v k="$kib" 'BEGIN { printf "%.2f MiB", k/1024 }'
        else awk -v k="$kib" 'BEGIN { printf "%.2f GiB", k/1048576 }'; fi
    }

    while true; do
        # --- 数据采样与计算 ---
        local state_json_1=$(sudo "$LXD_CMD" query "/1.0/instances/$container_name/state" 2>/dev/null)
        local cpu_usage_ns_1=$(echo "$state_json_1" | jq -r '.cpu.usage // 0')
        local sample_time_ns_1=$(date +%s%N)
        sleep 1.5
        local state_json config_json
        state_json=$(sudo "$LXD_CMD" query "/1.0/instances/$container_name/state" 2>/dev/null)
        config_json=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq '.[0]')
        if [[ -z "$state_json" || -z "$config_json" || "$config_json" == "null" ]]; then
            clear; log_error "无法获取容器 '$container_name' 的状态信息 (可能已停止)。"; sleep 3; continue
        fi
        
        # --- [关键修改] 精确计算CPU显示信息 ---
        local lxd_cpu_cores=$(echo "$config_json" | jq -r '.config["limits.cpu"] // 1')
        local lxd_cpu_allowance=$(echo "$config_json" | jq -r '.config["limits.cpu.allowance"] // ""')
        local effective_cores_for_display="$lxd_cpu_cores" # 默认显示物理核心数
        
        if [ -n "$lxd_cpu_allowance" ] && [[ "$lxd_cpu_allowance" == *% ]]; then
            local allowance_val=${lxd_cpu_allowance%%%}
            effective_cores_for_display=$(bc <<< "scale=2; ${lxd_cpu_cores} * ${allowance_val} / 100" | sed 's/\.00$//;s/^\./0./')
        fi
        # --- [修改结束] ---

        local cpu_usage_ns_2=$(echo "$state_json" | jq -r '.cpu.usage // 0')
        local sample_time_ns_2=$(date +%s%N)
        local cpu_usage_percent=0
        local time_delta_ns=$((sample_time_ns_2 - sample_time_ns_1))
        local cpu_delta_ns=$((cpu_usage_ns_2 - cpu_usage_ns_1))
        
        if (( time_delta_ns > 0 )); then
            # 计算总使用率，相对于所有可用核心
            cpu_usage_percent=$(awk -v cpu_delta="$cpu_delta_ns" -v time_delta="$time_delta_ns" -v cores="$lxd_cpu_cores" 'BEGIN { printf "%.1f", (cpu_delta / time_delta / cores) * 100 }')
        fi
        
        local display_cpu_percent="$cpu_usage_percent"
        # 进度条的百分比应该是相对于等效核心数的，这样才直观
        local display_cpu_bar_percent=0
        if (( $(bc <<< "$effective_cores_for_display > 0") )); then
             display_cpu_bar_percent=$(awk -v usage="$cpu_usage_percent" -v lxd_cores="$lxd_cpu_cores" -v effective_cores="$effective_cores_for_display" 'BEGIN { printf "%.0f", (usage * lxd_cores / effective_cores) }')
        fi

        # ... (内存和磁盘的计算保持不变) ...
        local memory_limit_str=$(echo "$config_json" | jq -r '.config["limits.memory"] // "0B"')
        local memory_limit_bytes=0; if [[ "$memory_limit_str" =~ ([0-9]+)\s*([GgMmKk])B? ]]; then local val="${BASH_REMATCH[1]}"; local unit="${BASH_REMATCH[2],,}"; local multiplier=1; case "$unit" in g) multiplier=1073741824 ;; m) multiplier=1048576 ;; k) multiplier=1024 ;; esac; memory_limit_bytes=$((val * multiplier)); fi
        local memory_usage_bytes=$(echo "$state_json" | jq -r '.memory.usage // 0')
        local net_in=$(echo "$state_json" | jq -r '.network.eth0.counters.bytes_received // 0')
        local net_out=$(echo "$state_json" | jq -r '.network.eth0.counters.bytes_sent // 0')
        local memory_usage_percent=0; if (( memory_limit_bytes > 0 )); then memory_usage_percent=$(awk -v u="$memory_usage_bytes" -v t="$memory_limit_bytes" 'BEGIN{printf "%.1f", (u/t)*100}'); fi
        format_bytes_custom() { local bytes=$1; if (( bytes < 1024 )); then printf "%d B" "$bytes"; elif (( bytes < 1048576 )); then awk -v b="$bytes" 'BEGIN { printf "%.2f KiB", b/1024 }'; elif (( bytes < 1073741824 )); then awk -v b="$bytes" 'BEGIN { printf "%.2f MiB", b/1048576 }'; else awk -v b="$bytes" 'BEGIN { printf "%.2f GiB", b/1073741824 }'; fi; }
        local disk_quota_str=$(echo "$config_json" | jq -r '.devices.root.size // "0B"')
        local disk_quota_bytes=0; if [[ "$disk_quota_str" =~ ([0-9]+)\s*([GgMmKk])B? ]]; then local val="${BASH_REMATCH[1]}"; local unit="${BASH_REMATCH[2],,}"; local multiplier=1; case "$unit" in g) multiplier=1073741824 ;; m) multiplier=1048576 ;; k) multiplier=1024 ;; esac; disk_quota_bytes=$((val * multiplier)); fi
        local df_output=$(sudo "$LXD_CMD" exec "$container_name" -- df -P / 2>/dev/null | tail -n 1)
        local guest_fs_total_kb=$(echo "$df_output" | awk '{print $2}')
        local guest_fs_used_kb=$(echo "$df_output" | awk '{print $3}')
        local guest_fs_total_bytes=0; [[ "$guest_fs_total_kb" =~ ^[0-9]+$ ]] && guest_fs_total_bytes=$((guest_fs_total_kb * 1024))
        local guest_fs_used_bytes=0; [[ "$guest_fs_used_kb" =~ ^[0-9]+$ ]] && guest_fs_used_bytes=$((guest_fs_used_kb * 1024))
        local quota_usage_percent=0; if (( disk_quota_bytes > 0 )); then quota_usage_percent=$(awk -v u="$guest_fs_used_bytes" -v t="$disk_quota_bytes" 'BEGIN{printf "%.1f", (u/t)*100}'); fi
        local guest_fs_percent=0; if (( guest_fs_total_bytes > 0 )); then guest_fs_percent=$(awk -v u="$guest_fs_used_bytes" -v t="$guest_fs_total_bytes" 'BEGIN{printf "%.1f", (u/t)*100}'); fi
        local free_output cache_kib=0
        free_output=$(sudo "$LXD_CMD" exec "$container_name" -- free -k 2>/dev/null | grep 'Mem:')
        if [ -n "$free_output" ]; then
             local col_count=$(echo "$free_output" | awk '{print NF}')
             if [ "$col_count" -ge 6 ]; then cache_kib=$(echo "$free_output" | awk '{print $6}'); else cache_kib=0; fi
        fi
        local cache_human=$(_format_kib "$cache_kib")
        local real_process_mem_bytes=$((memory_usage_bytes - cache_kib * 1024))
        if (( real_process_mem_bytes < 0 )); then real_process_mem_bytes=0; fi
        local real_process_mem_percent=0
        if (( memory_limit_bytes > 0 )); then
            real_process_mem_percent=$(awk -v u="$real_process_mem_bytes" -v t="$memory_limit_bytes" 'BEGIN{printf "%.1f", (u/t)*100}')
        fi

        clear
        echo -e "${C_BLUE}LSE 实时资源监控: ${C_YELLOW}$container_name${C_RESET} | $(date +%H:%M:%S) | ${C_GREEN}按 Ctrl+C 退出${C_RESET}"
        echo -e "--------------------------------------------------------------------------------"
        # --- [关键修改] 使用新的显示变量 effective_cores_for_display ---
        printf "${C_CYAN}%-12s${C_RESET} | %s | ${C_YELLOW}%.1f%%${C_RESET} of ${effective_cores_for_display} Core(s)\n" "CPU" "$(generate_bar "$display_cpu_bar_percent")" "$display_cpu_percent"

        printf "${C_CYAN}%-12s${C_RESET} | %s | %s / %s (${memory_usage_percent}%% Used)\n" "内存 (总计)" "$(generate_bar "$memory_usage_percent")" "$(format_bytes_custom "$memory_usage_bytes")" "$(format_bytes_custom "$memory_limit_bytes")"
        printf "${C_CYAN}%-12s${C_RESET} | ${C_PURPLE}└─ 进程: %-10s (%s%%) ${C_CYAN}缓存: %-10s${C_RESET}\n" "" "$(format_bytes_custom "$real_process_mem_bytes")" "$real_process_mem_percent" "$cache_human"
        printf "${C_CYAN}%-12s${C_RESET} | %s | %s / %s (${quota_usage_percent}%%)\n" "磁盘配额(Host)" "$(generate_bar "$quota_usage_percent")" "$(format_bytes_custom "$guest_fs_used_bytes")" "$(format_bytes_custom "$disk_quota_bytes")"
        printf "${C_CYAN}%-12s${C_RESET} | %s | %s / %s (${guest_fs_percent}%%)\n" "文件系统(Guest)" "$(generate_bar "$guest_fs_percent")" "$(format_bytes_custom "$guest_fs_used_bytes")" "$(format_bytes_custom "$guest_fs_total_bytes")"
        printf "${C_CYAN}%-12s${C_RESET} | ${C_GREEN}⬇ %-12s${C_RESET} | ${C_RED}⬆ %-12s${C_RESET}\n" "网络 (eth0)" "$(format_bytes_custom "$net_in")" "$(format_bytes_custom "$net_out")"
        
        # --- 进程列表 (保持不变) ---
        print_formatted_ps_list() {
            local sort_key_name="$1"
            local ps_cmd="ps -eo pid,pcpu,rss,comm --no-headers --sort=-${sort_key_name} | head -n 5"
            local raw_ps_output=$(sudo "$LXD_CMD" exec "$container_name" -- sh -c "$ps_cmd" 2>/dev/null)
            printf "%-8s %-6s %-12s %s\n" "PID" "%CPU" "MEM(RSS)" "COMMAND"
            if [ -z "$raw_ps_output" ]; then echo " (无法获取进程列表...)"; return; fi
            echo "$raw_ps_output" | while read -r pid pcpu rss comm; do
                [ -z "$pid" ] && continue
                local mem_human=$(_format_kib "$rss")
                printf "%-8s %-6.1f ${C_YELLOW}%-12s${C_RESET} %s\n" "$pid" "$pcpu" "$mem_human" "$comm"
            done
        }

        echo -e "--------------------------------------------------------------------------------"
        echo -e "${C_BLUE}CPU Top 5:${C_RESET}"
        print_formatted_ps_list "pcpu"
        echo ""
        echo -e "${C_BLUE}内存(RSS) Top 5:${C_RESET}"
        print_formatted_ps_list "rss"
    done
    trap - INT
}
# ==================== 到这里替换结束 (即函数的右花括号) ====================
# [LEGACY] 这是您的旧版监控逻辑，经过整理和改进，作为回退方案
monitor_container_resources_legacy() {
    local container_name="$1"
    local monitoring_mode="${2:-once}" 

    print_resource_info_legacy() {
        local cpu_limit=$(sudo "$LXD_CMD" config get "$container_name" limits.cpu 2>/dev/null || echo "未设置")
        local cpu_allowance=$(sudo "$LXD_CMD" config get "$container_name" limits.cpu.allowance 2>/dev/null || echo "")
        local memory_limit=$(sudo "$LXD_CMD" config get "$container_name" limits.memory 2>/dev/null || echo "未设置")
        local disk_limit=$(sudo "$LXD_CMD" config device get "$container_name" root size 2>/dev/null || echo "未设置")

        echo -e "${C_BLUE}CPU 限制:${C_RESET} ${cpu_limit}${cpu_allowance:+" (配额: $cpu_allowance)"}"
        echo -e "${C_BLUE}内存 限制:${C_RESET} $memory_limit"
        echo -e "${C_BLUE}磁盘 限制:${C_RESET} $disk_limit"
        
        local disk_usage_info=$(sudo "$LXD_CMD" exec "$container_name" -- df -h / 2>/dev/null || echo "无法获取")
        if [ "$disk_usage_info" != "无法获取" ]; then
            echo -e "${C_BLUE}磁盘使用情况 (容器内):${C_RESET}"
            echo "$disk_usage_info" | head -n 1
            echo "$disk_usage_info" | tail -n 1
        fi
        
        echo -e "\n${C_BLUE}容器内 CPU 占用前5个进程:${C_RESET}"
        sudo "$LXD_CMD" exec "$container_name" -- ps -eo pid,%cpu,%mem,cmd --sort=-%cpu | head -n 6 2>/dev/null || echo "无法获取进程信息"
    }

    if [ "$monitoring_mode" = "live" ]; then
        trap 'echo -e "\n${C_GREEN}已停止实时监控${C_RESET}"; return 0' INT
        while true; do
            clear
            echo -e "${C_BLUE}======= $container_name 资源使用情况 (基本模式) | $(date +%H:%M:%S) =======\n${C_RESET}"
            print_resource_info_legacy
            echo -e "\n${C_YELLOW}按 Ctrl+C 退出监控${C_RESET}"
            sleep 2
        done
        trap - INT
    else
        clear
        echo -e "${C_BLUE}======= $container_name 资源使用情况 (基本模式) =======\n${C_RESET}"
        print_resource_info_legacy
        update_container_details_file "$container_name"
        
        echo -e "\n选择操作:"
        echo "1) 切换到实时监控 (基本模式)"
        echo "2) 设置资源限制"
        echo "3) 返回"
        read -rp "请选择 [3]: " action; action=${action:-3}
        case "$action" in
            1) monitor_container_resources_legacy "$container_name" "live" ;;
            2) set_direct_resource_limits "$container_name" ;;
            *) return 0 ;;
        esac
    fi
}

# 资源管理菜单
resource_management_menu() {
    if ! check_root || ! check_lxd; then return 1; fi
    
    while true; do
        print_header "5. 容器资源监控和管理"
        echo -e " 1) 批量设置资源限制"
        echo -e " 2) 显示所有容器资源概览"
        echo -e " 3) 单容器资源监控与管理"
        echo -e " b) 返回主菜单"
        
        read -p "请输入选项: " res_choice
        
        case "$res_choice" in
            1)  batch_resource_limits ;;
            2)  show_all_containers_resources ;;
            3)  select_container_for_resource_mgmt ;;
            b|B) break ;;
            *)  log_error "无效选项。" ;;
        esac
        if [[ "$res_choice" != "b" && "$res_choice" != "B" ]]; then
            ask_continue
        fi
    done
}

# =================== 1. 粘贴这个全新的函数 ===================

# [NEW] 从LXD同步端口映射到LSE状态文件
# =================== 终极修复版 sync_port_mappings_from_lxd ===================
# 最终原因: 用户提供了`lxc list <container> --format=json`的完整输出。
# 本函数现在根据该确切的JSON结构进行解析，确保100%兼容和正确。
# 数据源是唯一的、用户已验证可行的命令。
# =============================================================================

sync_port_mappings_from_lxd() {
    local container_name="$1"
    log_info "正在从'lxc list'为容器 '$container_name' 同步端口映射状态... (最终精确版)"

    local port_mappings_json="{}"
    
    # 使用用户验证可行的 `lxc list --format=json` 命令
    local container_data_json
    container_data_json=$(sudo "$LXD_CMD" list "$container_name" --format=json 2>/dev/null)
    
    if [[ -z "$container_data_json" || "$container_data_json" == "[]" ]]; then
        log_error "无法从 'lxc list' 获取容器 '$container_name' 的JSON数据。"
        return 1
    fi
    
    # [FIX] jq查询根据用户提供的JSON结构精确调整：
    # 1. `.[0]` - 从数组中获取第一个（也是唯一一个）容器对象。
    # 2. `.devices` - 访问该对象下的 "devices" 键。
    # 3. `to_entries | map(select(.value.type == "proxy"))` - 筛选出所有代理设备。
    local proxy_devices_json
    proxy_devices_json=$(echo "$container_data_json" | jq -c '.[0].devices | to_entries | map(select(.value.type == "proxy"))')
    
    if [[ -n "$proxy_devices_json" && "$proxy_devices_json" != "[]" ]]; then
        # 这部分JSON构建逻辑是正确的，无需修改
        local temp_mappings_file
        temp_mappings_file=$(mktemp)
        echo "{" > "$temp_mappings_file"
        local first=true
        
        local mapping_entries
        mapfile -t mapping_entries < <(echo "$proxy_devices_json" | jq -c '.[]')

        for entry in "${mapping_entries[@]}"; do
            local device_name listen_val connect_val protocol is_ssh
            
            device_name=$(echo "$entry" | jq -r '.key')
            listen_val=$(echo "$entry" | jq -r '.value.listen')
            connect_val=$(echo "$entry" | jq -r '.value.connect')
            protocol=$(echo "$listen_val" | cut -d':' -f1)

            local is_ssh=false
            if [[ "$device_name" == "ssh-port"* || "$connect_val" == *":22" ]]; then
                is_ssh=true
            fi
            
            if [ "$first" = true ]; then first=false; else echo "," >> "$temp_mappings_file"; fi
            
            printf '"%s": {"listen": "%s", "connect": "%s", "protocol": "%s", "is_ssh": %s}' \
                "$device_name" "$listen_val" "$connect_val" "$protocol" "$is_ssh" >> "$temp_mappings_file"
        done
        
        echo "}" >> "$temp_mappings_file"
        port_mappings_json=$(cat "$temp_mappings_file")
        rm -f "$temp_mappings_file"
    fi
    
    # 用从LXD读取到的最新状态，覆盖 state.json
    local updated_state
    updated_state=$(read_state | jq --arg cn "$container_name" --argjson mappings "$port_mappings_json" \
        '.containers[$cn].port_mappings = $mappings')

    if write_state "$updated_state"; then
        log_ok "端口映射状态已成功同步到 LSE 记录。"
    else
        log_error "同步端口映射状态失败！"
        return 1
    fi
    
    # 更新详情文件
    update_container_details_file "$container_name"
    return 0
}
# 端口映射管理功能
# =================== 4. 替换 configure_port_mapping 函数 ===================

# =================== 4. 替换 configure_port_mapping 函数 ===================

configure_port_mapping() {
    local container_name="$1"
    while true; do
        print_header "管理端口映射: ${container_name}"
        
        # [FIXED] 每次进入菜单时，都从LXD同步一次，确保LSE状态与LXD一致
        # 这样即使在脚本外修改了LXD，这里也能看到最新的状态
        sync_port_mappings_from_lxd "$container_name"
        
        echo -e "${C_BLUE}当前端口映射 (从LSE状态文件读取):${C_RESET}"
        
        local port_mappings_json
        port_mappings_json=$(get_state_value ".containers.\"$container_name\".port_mappings")
        
        local has_ports=false
        local port_devices_array=()

        if [[ -n "$port_mappings_json" && "$port_mappings_json" != "null" && "$port_mappings_json" != "{}" ]]; then
            # 使用jq安全地迭代JSON对象
            local mapping_entries
            mapfile -t mapping_entries < <(echo "$port_mappings_json" | jq -c 'to_entries[]')
            
            if [ ${#mapping_entries[@]} -gt 0 ]; then
                has_ports=true
                local i=1
                for entry in "${mapping_entries[@]}"; do
                    local device_name host_port container_port protocol
                    device_name=$(echo "$entry" | jq -r '.key')
                    host_port=$(echo "$entry" | jq -r '.value.listen' | sed -n 's/.*:\([0-9]*\)$/\1/p')
                    container_port=$(echo "$entry" | jq -r '.value.connect' | sed -n 's/.*:\([0-9]*\)$/\1/p')
                    protocol=$(echo "$entry" | jq -r '.value.protocol')
                    
                    port_devices_array+=("$device_name")
                    echo " $i) $device_name: 主机${host_port}(${protocol}) → 容器${container_port}"
                    i=$((i + 1))
                done
            fi
        fi

        if [ "$has_ports" = false ]; then
            echo -e "${C_YELLOW}没有找到任何端口映射。${C_RESET}"
        fi
        
        echo -e "\n${C_BLUE}选择操作:${C_RESET}"
        echo -e " 1) 添加新端口映射"
        if $has_ports; then
            echo -e " 2) 删除现有端口映射"
        fi
        echo -e " 3) 返回"
        
        read -p "请输入选项: " port_option
        
        case "$port_option" in
            1) add_port_mapping "$container_name" ;;
            2) 
                if $has_ports; then
                    delete_port_mapping "$container_name" "${port_devices_array[@]}"
                else
                    log_error "没有可删除的端口映射。"
                fi
                ;;
            3) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}


# =================== 增强版的 add_port_mapping 函数 ===================
# 修复: 增强了错误处理和用户反馈。
# 1. 捕获并显示LXD返回的详细错误信息。
# 2. 使用更醒目的格式化输出。
# 3. 在发生错误后暂停，确保用户能看到错误信息。
# =====================================================================

add_port_mapping() {
    local container_name="$1"
    
    read -p "主机端口 (如 8080): " host_port
    if ! [[ "$host_port" =~ ^[0-9]+$ ]]; then log_error "无效的端口号。"; return 1; fi
            
    read -p "容器端口 (如 80): " container_port
    if ! [[ "$container_port" =~ ^[0-9]+$ ]]; then log_error "无效的端口号。"; return 1; fi
            
    read -p "协议 (tcp/udp) [tcp]: " protocol
    protocol=${protocol:-tcp}
    if [[ ! "$protocol" =~ ^(tcp|udp)$ ]]; then log_error "无效的协议。"; return 1; fi
    
    local device_name="port${host_port}-${container_port}-${protocol}"
    if [ "$container_port" = "22" ] && [ "$protocol" = "tcp" ]; then
        device_name="ssh-port${host_port}"
    fi
    
    local listen_address="${protocol}:0.0.0.0:${host_port}"
    local connect_address="${protocol}:127.0.0.1:${container_port}"
    
    log_info "正在向LXD添加设备 '$device_name'..."

    # [FIX] 将LXD的错误输出重定向到一个变量中以便后续显示
    local lxd_error_output
    if ! lxd_error_output=$(sudo "$LXD_CMD" config device add "$container_name" "$device_name" proxy listen="$listen_address" connect="$connect_address" 2>&1); then
        # [FIX] 如果命令失败，执行以下错误处理流程
        
        # 1. 清理LXD返回的错误信息，使其更易读
        local clean_error
        clean_error=$(echo "$lxd_error_output" | sed 's/Error: //')

        # 2. 用醒目的格式打印错误
        print_header "${C_RED}端口映射添加失败${C_RESET}"
        log_error "无法添加端口映射 ${host_port} → ${container_port}."
        echo -e "${C_YELLOW}原因:${C_RESET} 主机端口 ${C_RED}${host_port}${C_RESET} 可能已被占用，或存在其他配置问题。"
        echo -e "${C_YELLOW}LXD返回的详细信息:${C_RESET}"
        echo -e "${C_RED}--------------------------------------------------------"
        echo -e "  $clean_error"
        echo -e "--------------------------------------------------------${C_RESET}"
        echo -e "请检查主机端口占用情况 (例如，使用 'sudo ss -tlnp | grep ${host_port}') 并重试。"
        
        # 3. 暂停脚本，等待用户确认
        ask_continue
        return 1 # 返回失败状态
    fi
    
    # 如果成功，执行以下流程
    log_ok "LXD设备添加成功: $host_port → $container_port ($protocol)"
    sync_port_mappings_from_lxd "$container_name"
}
# ====== 清除功能 ======
clear_single_container() {
    local containers=( $(jq -r '.containers | keys | .[]' "$STATE_FILE" 2>/dev/null) )
    if [ ${#containers[@]} -eq 0 ]; then
        log_warn "没有由 LSE 管理的容器记录可供清除。"
        return
    fi
    
    containers+=("返回")
    print_header "清除单个容器"
    log_info "请选择要彻底清除的容器:"
    
    PS3=$'\n'"请选择: "
    select c in "${containers[@]}"; do
        if [ "$c" == "返回" ]; then 
            break
        fi
        if [ -n "$c" ]; then
            if ask_confirm "再次确认，是否永久删除容器 '$c' 及其所有记录?"; then
                # 调用统一的清理函数
                _delete_single_lse_container_fully "$c"
            fi
            break # 操作完成或取消后退出选择
        else
            log_warn "无效选择，请重新输入。"
        fi
    done
    PS3="请输入选项: "
}

clear_lxd_resources() {
    log_info "此操作将删除所有LSE管理的容器、镜像和存储池，但保留LXD本身和依赖软件。"
    if ! ask_confirm "确定继续吗?"; then return; fi
    reset_system
}

clear_all() {
    log_info "此操作将执行LSE完全重置，并尝试卸载LXD及相关依赖包。"
    if ! ask_confirm "确定要完全清除LSE和LXD吗?"; then return; fi
    
    reset_system

    log_info "卸载LXD及相关包..."
    if command -v snap &>/dev/null; then
        sudo snap remove lxd || true
    fi
    if command -v apt-get &>/dev/null; then
        sudo apt-get remove --purge -y lxd lxd-client jq bc || true
        sudo apt-get autoremove -y
    elif command -v yum &>/dev/null; then
        sudo yum remove -y lxd lxd-client jq bc || true
    fi
    sudo rm -f "$CLI_SYMLINK"
    log_ok "已尝试卸载LXD/LXC及依赖并清除LSE命令行工具。"
}

clear_menu() {
    print_header "LSE 清除设置"
    echo "1) 清除单个容器"
    echo "2) 清除所有LSE创建的LXD资源 (保留LXD软件)"
    echo "3) 完全清除LSE和LXD (包括软件)"
    echo "b) 返回"
    read -p "请选择操作: " ch
    case "$ch" in
        1) clear_single_container ;; 
        2) clear_lxd_resources ;; 
        3) clear_all ;; 
        b|B) return ;; 
        *) log_error "无效选项。" ;; 
    esac
}

# ====== 批量端口映射功能 ======
batch_port_mapping() {
    local containers=( $(jq -r '.containers | keys | .[]' "$STATE_FILE") )
    if [ ${#containers[@]} -eq 0 ]; then
        log_warn "没有可配置端口映射的容器。"
        return
    fi
    
    # 菜单选择
    echo -e "${C_BLUE}批量端口映射选项:${C_RESET}"
    echo -e " 1) 批量配置普通端口映射"
    echo -e " 2) 批量配置SSH端口映射"
    echo -e " 3) 显示所有端口映射"
    echo -e " 4) 返回"
    
    read -p "请输入选项 [1]: " batch_option
    batch_option=${batch_option:-1}
    
    case "$batch_option" in
        1)
            # 普通端口映射
            read -p "输入容器内部端口 (如 80): " cport
            if ! [[ "$cport" =~ ^[0-9]+$ ]]; then log_error "无效端口"; return; fi
            read -p "输入起始主机端口 (如 8000): " hstart
            if ! [[ "$hstart" =~ ^[0-9]+$ ]]; then log_error "无效端口"; return; fi
            read -p "协议 (tcp/udp) [tcp]: " protocol
            protocol=${protocol:-tcp}
            if [[ ! "$protocol" =~ ^(tcp|udp)$ ]]; then log_error "无效的协议"; return; fi

            local hport=$hstart
            local success_count=0
            local failed_containers=()
            
            for c in "${containers[@]}"; do
                log_info "为容器 $c 配置端口映射: 主机 $hport -> 容器 $cport ($protocol)"
                
                # 创建端口映射设备
                local device_name="port${hport}-${cport}-${protocol}"
                local listen_address="${protocol}:0.0.0.0:${hport}"
                local connect_address="${protocol}:127.0.0.1:${cport}"
                
                if sudo "$LXD_CMD" config device add "$c" "$device_name" proxy listen="$listen_address" connect="$connect_address"; then
                    # 更新状态文件中的端口映射
                    local temp_json_file=$(mktemp)
                    echo "{\"$device_name\": {\"listen\": \"$listen_address\", \"connect\": \"$connect_address\", \"protocol\": \"$protocol\"}}" > "$temp_json_file"
                    
                    local current_mappings
                    current_mappings=$(get_state_value ".containers.\"$c\".port_mappings")
                    
                    if [ "$current_mappings" = "null" ] || [ -z "$current_mappings" ]; then
                        current_mappings="{}"
                    fi
                    
                    echo "$current_mappings" > "${temp_json_file}.current"
                    local updated_mappings
                    updated_mappings=$(jq -s '.[0] + .[1]' "${temp_json_file}.current" "$temp_json_file")
                    
                    write_state "$(read_state | jq --arg name "$c" --argjson mappings "$updated_mappings" '.containers[$name].port_mappings = $mappings')"
                    
                    rm -f "$temp_json_file" "${temp_json_file}.current"
                    
                    # 更新容器详细信息文件
                    update_container_details_file "$c"
                    
                    log_ok "$c: $hport->$cport 映射成功并保存到配置"
                    success_count=$((success_count + 1))
                else 
                    log_warn "$c: 端口映射失败，主机端口 $hport 可能已被占用。"
                    failed_containers+=("$c: 端口 $hport 映射失败")
                fi
                hport=$((hport+1))
            done
            
            # 显示摘要
            print_header "端口映射配置摘要"
            echo -e "成功配置: ${C_GREEN}$success_count${C_RESET} / ${#containers[@]} 容器"
            
            if [ ${#failed_containers[@]} -gt 0 ]; then
                echo -e "\n${C_RED}失败的容器:${C_RESET}"
                for failed in "${failed_containers[@]}"; do
                    echo -e "  - ${C_RED}$failed${C_RESET}"
                done
            fi
            ;;
            
        2)
            # SSH端口映射
            log_info "将为所有容器配置SSH端口映射"
            read -p "输入起始主机端口 [10000]: " hstart
            hstart=${hstart:-10000}
            if ! [[ "$hstart" =~ ^[0-9]+$ ]]; then log_error "无效端口"; return; fi
            
            local success_count=0
            local failed_containers=()
            local port_used=()
            
            # 检查已使用的端口
            local system_ports
            system_ports=$(netstat -tlnp 2>/dev/null | awk '{print $4}' | grep -oP '(?<=:)[0-9]+$' || ss -tlnp 2>/dev/null | awk '{print $4}' | grep -oP '(?<=:)[0-9]+$' || echo "")
            
            if [ -n "$system_ports" ]; then
                while read -r port; do
                    port_used+=("$port")
                done <<< "$system_ports"
            fi
            
            # 为每个容器配置SSH端口
            local i=0
            for c in "${containers[@]}"; do
                i=$((i + 1))
                local hport=$((hstart + i -1))
                
                # 检查端口是否已使用
                while [[ " ${port_used[*]} " == *" ${hport} "* ]]; do
                    hport=$((hport + 1))
                done
                
                log_info "为容器 $c 配置SSH端口映射: 主机端口 $hport -> 容器端口 22"
                
                # 检查SSH服务是否已安装
                if ! sudo "$LXD_CMD" exec "$c" -- which sshd &>/dev/null; then
                    log_warn "容器 $c 未安装SSH服务，尝试安装..."
                    
                    # 尝试安装SSH服务
                    if sudo "$LXD_CMD" exec "$c" -- bash -c "command -v apt-get &>/dev/null"; then
                        sudo "$LXD_CMD" exec "$c" -- bash -c "apt-get update && apt-get install -y openssh-server" &>/dev/null
                    elif sudo "$LXD_CMD" exec "$c" -- bash -c "command -v yum &>/dev/null"; then
                        sudo "$LXD_CMD" exec "$c" -- bash -c "yum install -y openssh-server && systemctl enable sshd && systemctl start sshd" &>/dev/null
                    elif sudo "$LXD_CMD" exec "$c" -- bash -c "command -v apk &>/dev/null"; then
                        sudo "$LXD_CMD" exec "$c" -- bash -c "apk add --no-cache openssh-server && rc-update add sshd" &>/dev/null
                    else
                        log_error "无法安装SSH服务到容器 $c，跳过"
                        failed_containers+=("$c: 无法安装SSH服务")
                        continue
                    fi
                    
                    # 配置SSH服务
                    sudo "$LXD_CMD" exec "$c" -- bash -c "if [ -f /etc/ssh/sshd_config ]; then
                        sed -i 's/#PermitRootLogin prohibit-password/PermitRootLogin yes/g' /etc/ssh/sshd_config
                        sed -i 's/PermitRootLogin prohibit-password/PermitRootLogin yes/g' /etc/ssh/sshd_config
                        sed -i 's/#PasswordAuthentication yes/PasswordAuthentication yes/g' /etc/ssh/sshd_config
                        sed -i 's/PasswordAuthentication no/PasswordAuthentication yes/g' /etc/ssh/sshd_config
                        systemctl restart ssh &>/dev/null || systemctl restart sshd &>/dev/null || /etc/init.d/ssh restart &>/dev/null || true
                    fi" &>/dev/null
                fi
                
                # 配置端口映射
                local device_name="ssh-port${hport}"
                local listen_address="tcp:0.0.0.0:${hport}"
                local connect_address="tcp:127.0.0.1:22"
                
                if sudo "$LXD_CMD" config device add "$c" "$device_name" proxy listen="$listen_address" connect="$connect_address"; then
                    # 更新状态文件中的端口映射
                    local temp_json_file=$(mktemp)
                    echo "{\"$device_name\": {\"listen\": \"$listen_address\", \"connect\": \"$connect_address\", \"protocol\": \"tcp\", \"is_ssh\": true}}" > "$temp_json_file"
                    
                    local current_mappings
                    current_mappings=$(get_state_value ".containers.\"$c\".port_mappings")
                    
                    if [ "$current_mappings" = "null" ] || [ -z "$current_mappings" ]; then
                        current_mappings="{}"
                    fi
                    
                    echo "$current_mappings" > "${temp_json_file}.current"
                    local updated_mappings
                    updated_mappings=$(jq -s '.[0] + .[1]' "${temp_json_file}.current" "$temp_json_file")
                    
                    write_state "$(read_state | jq --arg name "$c" --argjson mappings "$updated_mappings" '.containers[$name].port_mappings = $mappings')"
                    
                    rm -f "$temp_json_file" "${temp_json_file}.current"
                    
                    # 更新容器详细信息文件
                    update_container_details_file "$c"
                    
                    # 获取密码和IP信息用于显示
                    local container_ip=$(sudo "$LXD_CMD" list "$c" --format=json | jq -r '.[0].state.network.eth0.addresses[]? | select(.family=="inet").address')
                    local container_password=$(get_state_value ".containers.\"$c\".password")
                    
                    log_ok "$c: SSH端口 $hport -> 22 映射成功"
                    log_info "连接信息: ssh root@$(hostname -I | awk '{print $1}') -p $hport"
                    
                    success_count=$((success_count + 1))
                    port_used+=("$hport")
                else
                    log_error "$c: SSH端口映射失败，端口 $hport 可能已被占用"
                    failed_containers+=("$c: SSH端口 $hport 映射失败")
                fi
            done
            
            # 显示摘要
            print_header "SSH端口映射配置摘要"
            echo -e "成功配置: ${C_GREEN}$success_count${C_RESET} / ${#containers[@]} 容器"
            
            if [ ${#failed_containers[@]} -gt 0 ]; then
                echo -e "\n${C_RED}失败的容器:${C_RESET}"
                for failed in "${failed_containers[@]}"; do
                    echo -e "  - ${C_RED}$failed${C_RESET}"
                done
            fi
            ;;
            
        3)
            # 显示所有端口映射
            print_header "所有容器的端口映射"
            
            printf "| %-30s | %-10s | %-10s | %-8s | %-10s |\n" "容器名" "主机端口" "容器端口" "协议" "类型"
            printf "|-%-30s-|-%-10s-|-%-10s-|-%-8s-|-%-10s-|\n" "------------------------------" "----------" "----------" "--------" "----------"
            
            local any_mappings=false
            
            for container_name in "${containers[@]}"; do
                # 获取端口映射
                local port_mappings
                port_mappings=$(get_state_value ".containers.\"$container_name\".port_mappings")
                
                if [ "$port_mappings" != "null" ] && [ -n "$port_mappings" ] && [ "$port_mappings" != "{}" ]; then
                    # 处理每个端口映射
                    local mappings
                    mappings=$(echo "$port_mappings" | jq -r 'to_entries[]')
                    
                    if [ -n "$mappings" ]; then
                        any_mappings=true
                        
                        while read -r mapping; do
                            if [ -z "$mapping" ]; then
                                continue
                            fi
                            
                            local device_name listen_val connect_val protocol is_ssh
                            device_name=$(echo "$mapping" | jq -r '.key')
                            listen_val=$(echo "$mapping" | jq -r '.value.listen')
                            connect_val=$(echo "$mapping" | jq -r '.value.connect')
                            protocol=$(echo "$mapping" | jq -r '.value.protocol // "tcp"')
                            is_ssh=$(echo "$mapping" | jq -r '.value.is_ssh // false')
                            
                            local host_port container_port type_display
                            host_port=$(echo "$listen_val" | grep -oP '(?<=:)[0-9]+$')
                            container_port=$(echo "$connect_val" | grep -oP '(?<=:)[0-9]+$')
                            
                            if [ "$is_ssh" = "true" ] || [[ "$device_name" == ssh-* ]]; then
                                type_display="${C_GREEN}SSH${C_RESET}"
                            else
                                type_display="一般"
                            fi
                            
                            printf "| %-30s | %-18s | %-10s | %-8s | %-18s |\n" "$container_name" "$(echo -e ${C_BLUE}$host_port${C_RESET})" "$container_port" "$protocol" "$type_display"
                        done <<< "$mappings"
                    fi
                fi
            done
            
            if [ "$any_mappings" = false ]; then
                echo -e "  ${C_YELLOW}没有找到端口映射${C_RESET}"
            fi
            ;;
            
        *)
            return
            ;;
    esac
}

show_container_details_file() {
    local container_name="$1"
    local details_dir="$BASE_DIR/container_details"
    local details_file="$details_dir/${container_name}.json"
    
    # 检查文件是否存在
    if [ ! -f "$details_file" ]; then
        log_warn "容器 '$container_name' 的详细信息文件不存在，尝试创建..."
        update_container_details_file "$container_name"
        if [ ! -f "$details_file" ]; then
            log_error "无法创建容器 '$container_name' 的详细信息文件。"
            return 1
        fi
    fi
    
    # 尝试解析JSON文件
    if ! jq . "$details_file" &>/dev/null; then
        log_warn "容器 '$container_name' 的详细信息文件不是有效的JSON，尝试重新创建..."
        update_container_details_file "$container_name"
        if ! jq . "$details_file" &>/dev/null; then
            log_error "无法解析容器 '$container_name' 的详细信息文件。"
            return 1
        fi
    fi
    
    # 读取详细信息
    local temp_details_file=$(mktemp)
    jq . "$details_file" > "$temp_details_file"
    
    # 获取基本信息
    local name status ip_address password os_type os_info image created_at last_updated
    name=$(jq -r '.name' "$temp_details_file")
    status=$(jq -r '.status' "$temp_details_file")
    ip_address=$(jq -r '.ip_address' "$temp_details_file")
    password=$(jq -r '.password' "$temp_details_file")
    os_type=$(jq -r '.os.type' "$temp_details_file")
    os_info=$(jq -r '.os.info' "$temp_details_file")
    image=$(jq -r '.image' "$temp_details_file")
    created_at=$(jq -r '.created_at' "$temp_details_file")
    last_updated=$(jq -r '.last_updated' "$temp_details_file")
    
    # 获取资源信息
    local cpu cpu_count cpu_allowance memory disk disk_usage storage_pool
    cpu=$(jq -r '.resources.cpu' "$temp_details_file")
    cpu_count=$(jq -r '.resources.cpu_count' "$temp_details_file")
    cpu_allowance=$(jq -r '.resources.cpu_allowance' "$temp_details_file")
    memory=$(jq -r '.resources.memory' "$temp_details_file")
    disk=$(jq -r '.resources.disk' "$temp_details_file")
    disk_usage=$(jq -r '.resources.disk_usage' "$temp_details_file")
    storage_pool=$(jq -r '.resources.storage_pool' "$temp_details_file")
    
    # 获取网络限制信息
    local net_ingress net_egress
    net_ingress=$(jq -r '.network.limits.ingress' "$temp_details_file")
    net_egress=$(jq -r '.network.limits.egress' "$temp_details_file")
    
    # 获取端口映射信息
    local port_mappings_json="{}"
    port_mappings_json=$(jq -r '.port_mappings // {}' "$temp_details_file")
    
    # 获取设置信息
    local autostart privileged secureboot
    autostart=$(jq -r '.settings.autostart' "$temp_details_file")
    privileged=$(jq -r '.settings.privileged' "$temp_details_file")
    secureboot=$(jq -r '.settings.secureboot' "$temp_details_file")
    
    # 获取快照信息
    local snapshots_json
    snapshots_json=$(jq -r '.snapshots' "$temp_details_file")
    
    # 获取系统路径信息
    local root_path config_path log_path snapshots_path backups_path
    root_path=$(jq -r '.system_paths.root_path' "$temp_details_file")
    config_path=$(jq -r '.system_paths.config_path' "$temp_details_file")
    log_path=$(jq -r '.system_paths.log_path' "$temp_details_file")
    snapshots_path=$(jq -r '.system_paths.snapshots_path' "$temp_details_file")
    backups_path=$(jq -r '.system_paths.backups_path' "$temp_details_file")
    
    # 获取真实磁盘限制信息
    local real_disk_size disk_device
    real_disk_size=$(jq -r '.real_disk_size' "$temp_details_file")
    disk_device=$(jq -r '.disk_device' "$temp_details_file")
    
    # 清理临时文件
    rm -f "$temp_details_file"
    
    # 显示详细信息
    print_header "容器详细信息: ${name}"
    
    echo -e "${C_BLUE}基本信息:${C_RESET}"
    echo "  名称: $name"
    echo "  状态: $status"
    echo "  IP地址: $ip_address"
    if [ "$password" != "null" ] && [ -n "$password" ]; then
        echo "  密码: $password"
    fi
    echo "  操作系统: $os_type"
    if [ "$os_info" != "null" ] && [ -n "$os_info" ] && [ "$os_info" != "$os_type" ]; then
        echo "  OS详情: $os_info"
    fi
    echo "  镜像: $image"
    echo "  创建时间: $created_at"
    echo "  最后更新: $last_updated"
    
    echo -e "\n${C_BLUE}资源配置:${C_RESET}"
    echo "  CPU: $cpu"
    if [ "$cpu_count" != "null" ] && [ "$cpu_count" != "$cpu" ] && [ -n "$cpu_count" ]; then
        echo "  CPU核心数: $cpu_count"
    fi
    if [ "$cpu_allowance" != "null" ] && [ "$cpu_allowance" != "100%" ] && [ -n "$cpu_allowance" ]; then
        echo "  CPU配额: $cpu_allowance"
    fi
    echo "  内存: $memory"
    echo "  磁盘: $disk"
    if [ "$real_disk_size" != "null" ] && [ "$real_disk_size" != "未设置" ] && [ -n "$real_disk_size" ]; then
        echo "  真实磁盘限制: $real_disk_size"
    fi
    if [ "$disk_device" != "null" ] && [ "$disk_device" != "未设置" ] && [ -n "$disk_device" ]; then
        echo "  磁盘设备: $disk_device"
    fi
    echo "  磁盘使用: $disk_usage"
    echo "  存储池: $storage_pool"
    
    echo -e "\n${C_BLUE}网络设置:${C_RESET}"
    echo "  入站限制: $net_ingress"
    echo "  出站限制: $net_egress"
    
    echo -e "\n${C_BLUE}端口映射:${C_RESET}"
    if [ "$port_mappings_json" != "{}" ] && [ -n "$port_mappings_json" ] && [ "$port_mappings_json" != "null" ]; then
        # 尝试使用jq解析端口映射信息
        # 解析方式: 将JSON转换为键值对，然后格式化输出
        echo "$port_mappings_json" | jq -r 'to_entries | .[] | "  - \(.key): \(.value.listen) -> \(.value.connect)"' || echo "  无法解析端口映射信息"
    else
        echo "  无端口映射"
    fi
    
    echo -e "\n${C_BLUE}附加设置:${C_RESET}"
    echo "  自动启动: ${autostart:-false}"
    echo "  特权模式: ${privileged:-false}"
    echo "  安全启动: ${secureboot:-未设置}"
    
    echo -e "\n${C_BLUE}快照:${C_RESET}"
    if [ "$snapshots_json" != "[]" ] && [ "$snapshots_json" != "null" ]; then
        # 尝试解析快照信息
        jq -r '.[] | "  - \(.name): \(.created_at)"' <<< "$snapshots_json" || echo "  无法解析快照信息"
    else
        echo "  无快照"
    fi
    
    echo -e "\n${C_BLUE}系统路径:${C_RESET}"
    echo "  根路径: $root_path"
    echo "  配置路径: $config_path"
    echo "  日志路径: $log_path"
    echo "  快照路径: $snapshots_path"
    echo "  备份路径: $backups_path"
    echo "  详情文件: $details_file"
    
    ask_continue
    return 0
}

# 批量为容器分配静态IP地址
batch_assign_static_ip() {
    if ! check_root || ! check_lxd; then return 1; fi
    print_header "批量为容器分配静态IP地址"
    
    # 检查网络配置
    log_info "检查LXD网络配置..."
    if ! check_and_setup_lxd_network; then
        log_warn "网络配置检查失败，但将尝试继续..."
    fi
    
    # 获取容器列表
    local containers_list_array=()
    mapfile -t containers_list_array < <(get_state_value '.containers | keys | .[]' 2>/dev/null)
    
    if [ ${#containers_list_array[@]} -eq 0 ]; then
        log_warn "没有找到由LSE管理的容器。"
        return 1
    fi
    
    # 获取网关和子网信息
    local gateway subnet base_ip_suffix=100
    gateway=$(ip route | grep default | grep "$LXD_DEFAULT_NETWORK" | awk '{print $3}' | head -n 1)
    if [ -z "$gateway" ]; then
        gateway=$(sudo "$LXD_CMD" network get "$LXD_DEFAULT_NETWORK" ipv4.address 2>/dev/null | cut -d'/' -f1)
    fi
    if [ -z "$gateway" ]; then
        log_error "无法确定LXD网络网关，无法继续。"
        return 1
    fi
    
    subnet=$(echo "$gateway" | cut -d'.' -f1-3)
    log_info "检测到网络: 子网=${subnet}.x, 网关=${gateway}"
    
    echo -e "选择操作模式:"
    echo -e " 1) 顺序分配IP (从${subnet}.${base_ip_suffix}开始)"
    echo -e " 2) 手动指定每个容器IP后缀"
    read -p "请选择 [1]: " assignment_mode
    assignment_mode=${assignment_mode:-1}
    
    if [ "$assignment_mode" = "1" ]; then
        # 顺序分配IP地址
        read -p "起始IP后缀 [${base_ip_suffix}]: " start_suffix
        start_suffix=${start_suffix:-$base_ip_suffix}
        
        if ! [[ "$start_suffix" =~ ^[0-9]+$ ]]; then
            log_error "无效的IP后缀。必须是数字。"
            return 1
        fi
        
        log_info "将从 ${subnet}.${start_suffix} 开始顺序分配IP地址..."
        
        local current_suffix=$start_suffix
        local assigned_ips=()
        local failed_containers=()
        
        for container_name in "${containers_list_array[@]}"; do
            # 检查容器是否存在
            if ! sudo "$LXD_CMD" list "$container_name" --format=json &>/dev/null; then
                log_warn "容器 '$container_name' 不存在于LXD中，将跳过。"
                failed_containers+=("$container_name (不存在)")
                continue
            fi
            
            # 检查容器是否在运行
            local status=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq -r '.[0].status')
            if [ "$status" != "Running" ]; then
                log_info "容器 '$container_name' 未运行，尝试启动..."
                if ! sudo "$LXD_CMD" start "$container_name"; then
                    log_error "无法启动容器 '$container_name'，将跳过。"
                    failed_containers+=("$container_name (启动失败)")
                    continue
                fi
                sleep 3  # 等待容器启动
            fi
            
            log_info "为容器 '$container_name' 分配IP: ${subnet}.${current_suffix}"
            if fix_container_network_advanced "$container_name" "$current_suffix"; then
                log_ok "成功为容器 '$container_name' 分配IP: ${subnet}.${current_suffix}"
                assigned_ips+=("$container_name: ${subnet}.${current_suffix}")
                current_suffix=$((current_suffix + 1))
            else
                log_error "为容器 '$container_name' 分配IP失败。"
                failed_containers+=("$container_name (网络配置失败)")
            fi
        done
        
        # 显示分配结果
        print_header "IP地址分配结果"
        echo -e "${C_GREEN}成功分配的IP地址:${C_RESET}"
        for ip_info in "${assigned_ips[@]}"; do
            echo -e "  ${C_YELLOW}$ip_info${C_RESET}"
        done
        
        if [ ${#failed_containers[@]} -gt 0 ]; then
            echo -e "\n${C_RED}失败的容器:${C_RESET}"
            for failed in "${failed_containers[@]}"; do
                echo -e "  ${C_RED}$failed${C_RESET}"
            done
        fi
        
    else
        # 手动指定每个容器IP后缀
        for container_name in "${containers_list_array[@]}"; do
            # 检查容器是否存在
            if ! sudo "$LXD_CMD" list "$container_name" --format=json &>/dev/null; then
                log_warn "容器 '$container_name' 不存在于LXD中，将跳过。"
                continue
            fi
            
            # 获取容器当前IP
            local current_ip
            current_ip=$(get_state_value ".containers.\"$container_name\".ip")
            if [ -z "$current_ip" ] || [ "$current_ip" = "null" ]; then
                current_ip=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq -r '.[0].state.network.eth0.addresses[]? | select(.family=="inet").address')
            fi
            
            if [ -n "$current_ip" ] && [ "$current_ip" != "null" ]; then
                echo -e "容器 '$container_name' 当前IP: ${C_YELLOW}$current_ip${C_RESET}"
            else
                echo -e "容器 '$container_name' 无IP地址"
            fi
            
            read -p "为容器 '$container_name' 指定IP后缀 [跳过]: " ip_suffix
            if [ -n "$ip_suffix" ]; then
                if ! [[ "$ip_suffix" =~ ^[0-9]+$ ]]; then
                    log_error "无效的IP后缀。必须是数字。"
                    continue
                fi
                
                # 检查容器是否在运行
                local status=$(sudo "$LXD_CMD" list "$container_name" --format=json | jq -r '.[0].status')
                if [ "$status" != "Running" ]; then
                    log_info "容器 '$container_name' 未运行，尝试启动..."
                    if ! sudo "$LXD_CMD" start "$container_name"; then
                        log_error "无法启动容器 '$container_name'，将跳过。"
                        continue
                    fi
                    sleep 3  # 等待容器启动
                fi
                
                log_info "为容器 '$container_name' 分配IP: ${subnet}.${ip_suffix}"
                if fix_container_network_advanced "$container_name" "$ip_suffix"; then
                    log_ok "成功为容器 '$container_name' 分配IP: ${subnet}.${ip_suffix}"
                else
                    log_error "为容器 '$container_name' 分配IP失败。"
                fi
            fi
        done
    fi
    
    # 更新所有容器的详细信息
    log_info "正在更新所有容器的详细信息..."
    for container_name in "${containers_list_array[@]}"; do
        if sudo "$LXD_CMD" list "$container_name" --format=json &>/dev/null; then
            update_container_details_file "$container_name"
        fi
    done
    
    log_ok "批量IP地址分配操作完成。"
    return 0
}

clear_single_container() {
    local containers=( $(jq -r '.containers | keys | .[]' "$STATE_FILE") )
    if [ ${#containers[@]} -eq 0 ]; then
        log_warn "没有可清除的容器记录。"
        return
    fi
    containers+=("取消")
    log_info "请选择要清除的容器:"
    select c in "${containers[@]}"; do
        if [ "$c" == "取消" ]; then return; fi
        if [ -n "$c" ]; then
            log_info "正在清除容器: $c"
            sudo "$LXD_CMD" stop -f "$c" &>/dev/null || true
            sudo "$LXD_CMD" delete -f "$c" &>/dev/null || true
            write_state "$(read_state | jq 'del(.containers."'$c'")')"
            log_ok "容器 $c 已清除。"
            break
        else
            log_warn "无效选择。"
        fi
    done
}

# 添加delete_port_mapping函数


delete_port_mapping() {
    local container_name="$1"
    shift
    local port_mappings=("$@")
    
    echo -e "${C_BLUE}请选择要删除的端口映射:${C_RESET}"
    select device_to_delete in "${port_mappings[@]}" "返回"; do
        if [ "$device_to_delete" = "返回" ]; then return; fi
        
        if [ -n "$device_to_delete" ]; then
            log_info "正在从LXD删除设备 '$device_to_delete'..."
            if sudo "$LXD_CMD" config device remove "$container_name" "$device_to_delete"; then
                log_ok "LXD设备 '$device_to_delete' 已删除。"
                # [FIXED] 调用新的同步函数来更新所有状态文件，确保数据一致
                sync_port_mappings_from_lxd "$container_name"
                # 删除成功后直接返回，避免再次显示菜单
                return
            else
                log_error "从LXD删除设备失败。"
            fi
        else
            log_error "无效选择。"
        fi
    done
}

# ====== 批量资源限制功能 ======
main_menu