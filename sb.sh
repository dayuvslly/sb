#!/usr/bin/env bash
# sb - sing-box 一键管理脚本（VLESS-Reality / Hysteria2）
# 首次运行:  bash sb.sh      之后直接输入  sb  即可打开菜单
# 依赖: root、systemd、Debian/Ubuntu/CentOS/RHEL 系

SB_DIR="${SB_DIR:-/etc/sing-box}"
DATA="$SB_DIR/sb.d"
CERT_DIR="$SB_DIR/cert"
STATE="$DATA/state.json"
CONF="$SB_DIR/config.json"
CERT="$CERT_DIR/hy2.crt"
KEY="$CERT_DIR/hy2.key"
SVC="sing-box"
SELF="${SB_SELF:-/usr/local/bin/sb}"
# 上传 GitHub 后，把下面的 YOUR_NAME/YOUR_REPO 改成你自己的
SCRIPT_URL="${SB_SCRIPT_URL:-https://raw.githubusercontent.com/YOUR_NAME/YOUR_REPO/main/sb.sh}"
VER="1.1"

R='\033[31m'; G='\033[32m'; Y='\033[33m'; C='\033[36m'; N='\033[0m'
msg()  { echo -e "${C}$*${N}"; }
ok()   { echo -e "${G}$*${N}"; }
warn() { echo -e "${Y}$*${N}"; }
err()  { echo -e "${R}$*${N}" >&2; }
die()  { err "$*"; exit 1; }

need_root() { [[ $EUID -eq 0 ]] || die "请使用 root 运行"; }

# ---------------------------------------------------------------- 基础环境
install_deps() {
  local need=() c
  for c in curl jq openssl; do command -v "$c" >/dev/null || need+=("$c"); done
  [[ ${#need[@]} -eq 0 ]] && return 0
  msg "安装依赖: ${need[*]}"
  if command -v apt-get >/dev/null; then
    apt-get update -y && apt-get install -y "${need[@]}"
  elif command -v dnf >/dev/null; then
    dnf install -y "${need[@]}"
  elif command -v yum >/dev/null; then
    yum install -y "${need[@]}"
  else
    die "不支持的系统，请手动安装: ${need[*]}"
  fi
}

install_singbox() {
  if command -v sing-box >/dev/null; then return 0; fi
  msg "通过官方脚本安装 sing-box ..."
  curl -fsSL https://sing-box.app/install.sh | sh || die "sing-box 安装失败"
  command -v sing-box >/dev/null || die "未找到 sing-box 可执行文件"
  systemctl enable "$SVC" >/dev/null 2>&1
}

install_self() { # 本地文件运行 -> 复制自身；一键在线运行 -> 从 SCRIPT_URL 下载
  [[ "$(readlink -f "$0" 2>/dev/null)" == "$(readlink -f "$SELF" 2>/dev/null)" ]] && return 0
  if [[ -f "$0" ]]; then
    install -m 755 "$0" "$SELF" && ok "已安装命令: sb"
  elif [[ $SCRIPT_URL != *YOUR_NAME* ]]; then
    if curl -fsSL "$SCRIPT_URL" -o "$SELF.tmp" && bash -n "$SELF.tmp"; then
      install -m 755 "$SELF.tmp" "$SELF" && ok "已安装命令: sb"
    else
      warn "下载脚本失败，未能安装 sb 命令"
    fi
    rm -f "$SELF.tmp"
  else
    warn "未设置 SCRIPT_URL，无法安装 sb 命令；请先下载 sb.sh 再用 bash sb.sh 运行"
  fi
}

update_script() {
  [[ $SCRIPT_URL == *YOUR_NAME* ]] && { warn "脚本里的 SCRIPT_URL 还是占位符"; return 1; }
  local t="$SELF.new"
  if curl -fsSL "$SCRIPT_URL" -o "$t" && bash -n "$t"; then
    install -m 755 "$t" "$SELF" && ok "脚本已更新，请重新运行 sb"
  else
    err "下载或语法检查失败，未更新"
  fi
  rm -f "$t"
}

init_state() {
  mkdir -p "$DATA" "$CERT_DIR"
  chmod 700 "$DATA"; chmod 755 "$CERT_DIR"
  [[ -f $STATE ]] || echo '{}' > "$STATE"
}

ensure_ready() {
  install_deps
  command -v ss >/dev/null || { if command -v apt-get >/dev/null; then apt-get install -y iproute2; else yum install -y iproute; fi; } >/dev/null 2>&1
  install_singbox
  init_state
  if [[ ! -f $DATA/.tuned ]]; then enable_bbr; touch "$DATA/.tuned"; fi
}

# ---------------------------------------------------------------- 状态读写
sget() { jq -r "$1 // empty" "$STATE"; }
sset() { # sset '<jq filter>' [--arg k v ...]
  local f="$1"; shift
  jq "$@" "$f" "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
has() { [[ $(sget ".$1.enabled") == true ]] || { warn "尚未配置 $1"; return 1; }; }

fix_perm() {
  if getent group sing-box >/dev/null 2>&1; then
    chgrp sing-box "$1"; chmod 640 "$1"
  else
    chmod 600 "$1"
  fi
}

# ---------------------------------------------------------------- 工具函数
detect_ip() { # detect_ip 4|6  探测本机对外的 IPv4 / IPv6
  local fam="$1" u ip
  for u in https://api64.ipify.org https://ifconfig.me https://ip.sb; do
    ip=$(curl -"$fam" -fsS --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]')
    if [[ $fam == 4 && $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "$ip"; return; fi
    if [[ $fam == 6 && $ip =~ ^[0-9a-fA-F:]+$ && $ip == *:* ]]; then echo "$ip"; return; fi
  done
}

get_ip() { # 优先级: SB_IP 环境变量 > 手动设置的地址 > IPv4 > IPv6
  [[ -n ${SB_IP:-} ]] && { echo "$SB_IP"; return; }
  local a v4; a=$(sget .addr)
  [[ -n $a ]] && { echo "$a"; return; }
  v4=$(detect_ip 4); [[ -n $v4 ]] && { echo "$v4"; return; }
  detect_ip 6
}

fmt_host() { [[ $1 == *:* ]] && echo "[$1]" || echo "$1"; }   # IPv6 在链接/URL 里要加方括号

has_v6_egress() { [[ -n $(detect_ip 6) ]]; }

listen_addr() { # 服务器没有 IPv6 时不能监听 ::
  if [[ -e /proc/net/if_inet6 && $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null) != 1 ]]; then echo "::"; else echo "0.0.0.0"; fi
}

srv_strategy() { # 服务端访问目标站点时优先用哪个 IP 版本
  if command -v ip >/dev/null && ! ip -4 route show default 2>/dev/null | grep -q . && ip -6 route show default 2>/dev/null | grep -q .; then
    echo prefer_ipv6
  else
    echo prefer_ipv4
  fi
}

set_host() {
  local v4 v6 c a
  v4=$(detect_ip 4); v6=$(detect_ip 6)
  echo "当前客户端连接地址: $(get_ip)"
  echo "  1) IPv4: ${v4:-无}"
  echo "  2) IPv6: ${v6:-无}"
  echo "  3) 自定义 (域名 / 其它 IP，例如 NAT 机或有 CDN 之外的域名)"
  echo "  4) 恢复自动 (优先 IPv4)"
  read -rp "选择: " c
  case $c in
    1) [[ -n $v4 ]] && sset '.addr=$a' --arg a "$v4" || warn "未检测到 IPv4" ;;
    2) [[ -n $v6 ]] && sset '.addr=$a' --arg a "$v6" || warn "未检测到 IPv6" ;;
    3) read -rp "地址: " a; [[ -n $a ]] && sset '.addr=$a' --arg a "$a" ;;
    4) sset 'del(.addr)' ;;
    *) return ;;
  esac
  ok "已设置，当前地址: $(get_ip)"
}

port_used() { ss -H -l"$1"n 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$2$"; }

ask() { local v; read -rp "$1 [$2]: " v; echo "${v:-$2}"; }

ask_port() { # ask_port <t|u> <默认端口> [允许占用的当前端口]
  local p
  while :; do
    p=$(ask "端口" "$2")
    if ! [[ $p =~ ^[0-9]+$ ]] || ((p < 1 || p > 65535)); then warn "端口无效"; continue; fi
    if port_used "$1" "$p" && [[ "$p" != "${3:-}" ]]; then warn "端口 $p 已被占用"; continue; fi
    echo "$p"; return
  done
}

open_port() { # open_port <tcp|udp> <port>
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$2/$1" >/dev/null && msg "ufw 已放行 $2/$1"
  elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$2/$1" >/dev/null && firewall-cmd --reload >/dev/null && msg "firewalld 已放行 $2/$1"
  fi
  warn "如使用云厂商，请同时在安全组放行 $1 $2"
}

gen_cert() { # gen_cert <CN>
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "$KEY" -out "$CERT" -subj "/CN=$1" -days 3650 >/dev/null 2>&1 || die "自签证书生成失败"
  chmod 644 "$CERT"; fix_perm "$KEY"
}

check_tls13() {
  if timeout 6 openssl s_client -connect "$1:443" -servername "$1" -tls1_3 </dev/null 2>/dev/null | grep -q "TLSv1.3"; then
    ok "$1 支持 TLS 1.3"
  else
    warn "无法确认 $1 支持 TLS 1.3，Reality 可能不可用，建议换一个域名"
  fi
}


# ---------------------------------------------------------------- 随机端口 / 二维码 / BBR
rand_port() { # rand_port <t|u>  生成 20000-60000 内未占用的随机端口
  local p
  while :; do
    p=$(shuf -i 20000-60000 -n 1 2>/dev/null || echo $(( (RANDOM << 15 | RANDOM) % 40001 + 20000 )))
    port_used "$1" "$p" || { echo "$p"; return; }
  done
}

urlenc() { jq -rn --arg s "$1" '$s | @uri'; }

ensure_qr() {
  command -v qrencode >/dev/null && return 0
  msg "安装 qrencode ..."
  if command -v apt-get >/dev/null; then apt-get install -y qrencode >/dev/null 2>&1
  elif command -v dnf >/dev/null; then dnf install -y qrencode >/dev/null 2>&1
  elif command -v yum >/dev/null; then yum install -y qrencode >/dev/null 2>&1
  fi
  command -v qrencode >/dev/null || { warn "qrencode 安装失败，无法显示二维码（链接仍可复制使用）"; return 1; }
}

show_qr() { ensure_qr && qrencode -t ANSIUTF8 -m 2 "$1"; }

close_port() { # close_port <tcp|udp> <port>
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "$2/$1" >/dev/null 2>&1
  elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --remove-port="$2/$1" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
  fi
}

enable_bbr() {
  local cc qd
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  if [[ $cc == bbr && $qd == fq ]]; then ok "BBR + FQ 已开启"; return 0; fi
  modprobe tcp_bbr 2>/dev/null
  if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    warn "当前内核不支持 BBR（需要 Linux 4.9+；OpenVZ/LXC 容器通常无法开启）"; return 1
  fi
  cat > /etc/sysctl.d/99-sb-tune.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
  sysctl -p /etc/sysctl.d/99-sb-tune.conf >/dev/null 2>&1
  cc=$(sysctl -n net.ipv4.tcp_congestion_control); qd=$(sysctl -n net.core.default_qdisc)
  if [[ $cc == bbr && $qd == fq ]]; then ok "已开启 BBR + FQ（对 Reality/TCP 生效；Hy2 走 QUIC，自带拥塞控制）"
  else warn "设置后当前为: $cc / $qd，请重启 VPS 后再检查"; fi
}

# ---------------------------------------------------------------- 服务端配置生成
build_config() {
  jq --arg l "$(listen_addr)" --arg st "$(srv_strategy)" '
  {
    log: { level: "warn", timestamp: true },
    dns: { servers: [ { type: "local", tag: "local" } ] },
    inbounds: [
      (select(.reality.enabled == true) | .reality | {
        type: "vless", tag: "vless-in", listen: $l, listen_port: .port,
        users: [ { uuid: .uuid, flow: "xtls-rprx-vision" } ],
        tls: {
          enabled: true, server_name: .sni,
          reality: {
            enabled: true,
            handshake: { server: .sni, server_port: 443 },
            private_key: .private_key,
            short_id: [ .short_id ]
          }
        }
      }),
      (select(.hy2.enabled == true) | .hy2 | {
        type: "hysteria2", tag: "hy2-in", listen: $l, listen_port: .port,
        users: [ { password: .password } ],
        tls: { enabled: true, alpn: ["h3"], certificate_path: .cert, key_path: .key }
      })
    ],
    outbounds: [ { type: "direct", tag: "direct" } ],
    route: { default_domain_resolver: { server: "local", strategy: $st } }
  }' "$STATE"
}

apply() {
  build_config > "$CONF.new" || { err "生成配置失败"; rm -f "$CONF.new"; return 1; }
  [[ -f $CONF ]] && cp "$CONF" "$CONF.bak"
  mv "$CONF.new" "$CONF"; fix_perm "$CONF"

  if [[ $(jq '.inbounds | length' "$CONF") -eq 0 ]]; then
    systemctl stop "$SVC"; warn "没有任何协议，服务已停止"; return 0
  fi
  if ! sing-box check -c "$CONF"; then
    err "配置校验失败，已回滚"
    [[ -f $CONF.bak ]] && mv "$CONF.bak" "$CONF"
    return 1
  fi
  systemctl restart "$SVC"; sleep 1
  if systemctl is-active --quiet "$SVC"; then ok "sing-box 已运行"; else err "启动失败，请执行: sb log"; return 1; fi
}

# ---------------------------------------------------------------- 添加协议
add_reality() {
  if [[ $(sget .reality.enabled) == true ]]; then
    read -rp "Reality 已存在，覆盖重建? [y/N]: " a; [[ $a == [yY] ]] || return
  fi
  local port sni uuid kp priv pub sid
  port=$(ask_port t "$(rand_port t)")
  sni=$(ask "伪装域名(不带 https://，需支持 TLS1.3)" "www.microsoft.com")
  sni=${sni#https://}; sni=${sni%%/*}
  check_tls13 "$sni"
  uuid=$(sing-box generate uuid)
  kp=$(sing-box generate reality-keypair)
  priv=$(awk '/PrivateKey/{print $2}' <<<"$kp")
  pub=$(awk '/PublicKey/{print $2}' <<<"$kp")
  sid=$(sing-box generate rand --hex 8)
  sset '.reality={enabled:true,port:($p|tonumber),sni:$s,uuid:$u,private_key:$k,public_key:$b,short_id:$i}' \
    --arg p "$port" --arg s "$sni" --arg u "$uuid" --arg k "$priv" --arg b "$pub" --arg i "$sid"
  open_port tcp "$port"
  apply && show_info
}

add_hy2() {
  if [[ $(sget .hy2.enabled) == true ]]; then
    read -rp "Hysteria2 已存在，覆盖重建? [y/N]: " a; [[ $a == [yY] ]] || return
  fi
  local port sni pass cert key insecure=true
  port=$(ask_port u "$(rand_port u)")
  read -rp "已有域名证书路径(fullchain.pem)，留空则使用自签证书: " cert
  if [[ -n $cert ]]; then
    read -rp "私钥路径: " key
    [[ -f $cert && -f $key ]] || { err "证书或私钥文件不存在"; return 1; }
    sni=$(ask "证书对应域名" "example.com"); insecure=false
  else
    sni=$(ask "自签证书 CN / 客户端 SNI" "bing.com")
    gen_cert "$sni"; cert="$CERT"; key="$KEY"
  fi
  pass=$(openssl rand -hex 16)
  sset '.hy2={enabled:true,port:($p|tonumber),sni:$s,password:$w,cert:$c,key:$k,insecure:($i=="true")}' \
    --arg p "$port" --arg s "$sni" --arg w "$pass" --arg c "$cert" --arg k "$key" --arg i "$insecure"
  open_port udp "$port"
  apply && show_info
}

# ---------------------------------------------------------------- 查看信息
show_info() {
  local ip h; ip=$(get_ip); [[ -z $ip ]] && ip="<服务器IP>"; h=$(fmt_host "$ip")
  local found=0
  if [[ $(sget .reality.enabled) == true ]]; then
    found=1
    local port sni uuid pub sid link
    port=$(sget .reality.port); sni=$(sget .reality.sni); uuid=$(sget .reality.uuid)
    pub=$(sget .reality.public_key); sid=$(sget .reality.short_id)
    link="vless://${uuid}@${h}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#SB-Reality"
    echo -e "\n${G}=== VLESS + Reality ===${N}"
    echo "地址: $ip   端口: $port (TCP)"
    echo "UUID: $uuid"
    echo "Flow: xtls-rprx-vision   SNI: $sni"
    echo "PublicKey: $pub"
    echo "ShortID: $sid"
    echo -e "链接:\n${C}$link${N}"
    show_qr "$link"
  fi
  if [[ $(sget .hy2.enabled) == true ]]; then
    found=1
    local port sni pass ins link
    port=$(sget .hy2.port); sni=$(sget .hy2.sni); pass=$(sget .hy2.password)
    ins=$(jq -r 'if .hy2.insecure then 1 else 0 end' "$STATE")
    link="hy2://${pass}@${h}:${port}?sni=${sni}&insecure=${ins}#SB-Hy2"
    echo -e "\n${G}=== Hysteria2 ===${N}"
    echo "地址: $ip   端口: $port (UDP)"
    echo "密码: $pass"
    echo "SNI: $sni   跳过证书验证: $([[ $ins == 1 ]] && echo 是 || echo 否)"
    echo -e "链接:\n${C}$link${N}"
    show_qr "$link"
  fi
  [[ $found -eq 0 ]] && warn "还没有添加任何协议"
  return 0
}

# ---------------------------------------------------------------- 修改 / 删除
change_menu() {
  echo "1) Reality 端口        2) Reality 伪装域名"
  echo "3) 重置 Reality UUID/密钥/ShortID"
  echo "4) Hy2 端口            5) 重置 Hy2 密码"
  echo "0) 返回"
  local c p; read -rp "选择: " c
  case $c in
    1) has reality || return
       p=$(ask_port t "$(sget .reality.port)" "$(sget .reality.port)")
       sset '.reality.port=($p|tonumber)' --arg p "$p"; open_port tcp "$p" ;;
    2) has reality || return
       p=$(ask "新的伪装域名" "$(sget .reality.sni)"); p=${p#https://}; p=${p%%/*}
       check_tls13 "$p"; sset '.reality.sni=$s' --arg s "$p" ;;
    3) has reality || return
       local kp; kp=$(sing-box generate reality-keypair)
       sset '.reality.uuid=$u|.reality.private_key=$k|.reality.public_key=$b|.reality.short_id=$i' \
         --arg u "$(sing-box generate uuid)" \
         --arg k "$(awk '/PrivateKey/{print $2}' <<<"$kp")" \
         --arg b "$(awk '/PublicKey/{print $2}' <<<"$kp")" \
         --arg i "$(sing-box generate rand --hex 8)" ;;
    4) has hy2 || return
       p=$(ask_port u "$(sget .hy2.port)" "$(sget .hy2.port)")
       sset '.hy2.port=($p|tonumber)' --arg p "$p"; open_port udp "$p" ;;
    5) has hy2 || return
       sset '.hy2.password=$w' --arg w "$(openssl rand -hex 16)" ;;
    *) return ;;
  esac
  apply && show_info
}

del_proto() {
  echo "1) 删除 Reality   2) 删除 Hysteria2   0) 返回"
  local c; read -rp "选择: " c
  case $c in
    1) has reality || return; sset 'del(.reality)' ;;
    2) has hy2 || return; sset 'del(.hy2)' ;;
    *) return ;;
  esac
  apply
}

# ---------------------------------------------------------------- 客户端配置
base_client() {
  cat <<'EOF'
{
  "log": { "level": "info", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "https", "tag": "dns_proxy", "server": "1.1.1.1", "detour": "proxy" },
      { "type": "https", "tag": "dns_direct", "server": "223.5.5.5" }
    ],
    "rules": [
      { "rule_set": ["geosite-category-ads-all"], "action": "reject" },
      { "rule_set": ["geosite-cn"], "server": "dns_direct" }
    ],
    "final": "dns_proxy",
    "strategy": "prefer_ipv4"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
      "auto_route": true
    }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ],
  "http_clients": [
    { "tag": "http_proxy", "detour": "proxy" }
  ],
  "route": {
    "default_domain_resolver": "dns_direct",
    "default_http_client": "http_proxy",
    "auto_detect_interface": true,
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "rule_set": ["geosite-category-ads-all"], "action": "reject" },
      { "ip_is_private": true, "outbound": "direct" },
      { "rule_set": ["geosite-cn"], "outbound": "direct" },
      { "action": "resolve", "strategy": "prefer_ipv4" },
      { "rule_set": ["geoip-cn"], "outbound": "direct" }
    ],
    "rule_set": [
      {
        "tag": "geosite-category-ads-all", "type": "remote", "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-category-ads-all.srs"
      },
      {
        "tag": "geosite-cn", "type": "remote", "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs"
      },
      {
        "tag": "geoip-cn", "type": "remote", "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs"
      }
    ],
    "final": "proxy"
  },
  "experimental": { "cache_file": { "enabled": true } }
}
EOF
}

client_config() { # client_config [输出文件]
  local out="${1:-/root/sfa-client.json}" ip obs
  ip=$(get_ip); [[ -z $ip ]] && { err "获取服务器 IP 失败，可用 SB_IP=1.2.3.4 指定"; return 1; }
  obs=$(jq -c --arg ip "$ip" '
    [
      (select(.reality.enabled == true) | .reality | {
        type: "vless", tag: "vless-reality", server: $ip, server_port: .port,
        uuid: .uuid, flow: "xtls-rprx-vision", packet_encoding: "xudp",
        tls: {
          enabled: true, server_name: .sni,
          utls: { enabled: true, fingerprint: "chrome" },
          reality: { enabled: true, public_key: .public_key, short_id: .short_id }
        }
      }),
      (select(.hy2.enabled == true) | .hy2 | {
        type: "hysteria2", tag: "hy2", server: $ip, server_port: .port,
        password: .password,
        tls: { enabled: true, server_name: .sni, insecure: .insecure, alpn: ["h3"] }
      })
    ]' "$STATE")
  [[ $(jq 'length' <<<"$obs") -gt 0 ]] || { err "还没有配置任何协议"; return 1; }
  local st=ipv4_only
  if [[ ${SB_V6:-} == 1 ]] || { [[ -z ${SB_V6:-} ]] && has_v6_egress; }; then st=prefer_ipv4; fi
  base_client | jq --argjson o "$obs" --arg st "$st" '
    .outbounds = ([ { type: "selector", tag: "proxy", outbounds: ($o | map(.tag)), default: $o[0].tag } ] + $o + .outbounds)
    | .dns.strategy = $st
    | (.route.rules[] | select(.action == "resolve")).strategy = $st
  ' > "$out" || { err "生成失败"; return 1; }
  ok "SFA 客户端配置已生成: $out  (DNS 策略: $st)"
}


sfa_qr() { # 临时起一个一次性 HTTP 服务，二维码内容为 sing-box 远程配置链接
  command -v python3 >/dev/null || { err "需要 python3，请先安装: apt install -y python3"; return 1; }
  local ip port tok tmp url uri pid
  ip=$(get_ip); [[ -z $ip ]] && { err "获取服务器 IP 失败"; return 1; }
  tmp=$(mktemp -d); chmod 700 "$tmp"
  client_config "$tmp/profile.json" >/dev/null || { rm -rf "$tmp"; return 1; }
  port=$(rand_port t); tok=$(openssl rand -hex 12)
  local fam=4; [[ $ip == *:* ]] && fam=6
  url="http://$(fmt_host "$ip"):${port}/${tok}.json"
  uri="sing-box://import-remote-profile?url=$(urlenc "$url")#sb"
  open_port tcp "$port"
  python3 - "$port" "$tok" "$tmp/profile.json" "$fam" <<'PY' &
import sys, socket, threading, http.server
port, tok, path, fam = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
data = open(path, 'rb').read()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split('?')[0] != '/' + tok + '.json':
            self.send_response(404); self.end_headers(); return
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers(); self.wfile.write(data)
        print('配置已被下载，服务关闭', flush=True)
        threading.Thread(target=srv.shutdown, daemon=True).start()
    def log_message(self, *a): pass
class S(http.server.HTTPServer):
    address_family = socket.AF_INET6 if fam == '6' else socket.AF_INET
srv = S(('::' if fam == '6' else '0.0.0.0', port), H)
threading.Timer(300, srv.shutdown).start()
srv.serve_forever()
PY
  pid=$!
  trap 'kill $pid 2>/dev/null' INT
  sleep 1
  if ! kill -0 "$pid" 2>/dev/null; then err "临时服务启动失败"; trap - INT; close_port tcp "$port"; rm -rf "$tmp"; return 1; fi
  echo -e "\n${G}用 SFA 扫码：Profiles → + → Scan QR code${N}"
  show_qr "$uri"
  echo -e "链接(也可在手机浏览器打开):\n${C}$uri${N}"
  warn "此链接 5 分钟内有效、只能下载一次；传输为明文 HTTP，请勿外泄二维码。等待手机导入中 (Ctrl+C 取消)..."
  wait "$pid" 2>/dev/null
  trap - INT
  close_port tcp "$port"; rm -rf "$tmp"
  ok "临时服务已关闭"
}


# ---------------------------------------------------------------- 导出 / 自检
ssh_port() {
  local p; p=$(awk '{print $4}' <<<"${SSH_CONNECTION:-}")
  [[ -z $p ]] && p=$(awk 'tolower($1)=="port"{print $2; exit}' /etc/ssh/sshd_config 2>/dev/null)
  echo "${p:-22}"
}

export_file() { # 生成 sfa.json 并打印桌面端下载命令
  local out="${1:-/root/sfa.json}" host port user a
  client_config "$out" >/dev/null || return 1
  chmod 600 "$out"
  host=$(awk '{print $3}' <<<"${SSH_CONNECTION:-}"); [[ -z $host ]] && host=$(get_ip)
  port=$(ssh_port); user=$(id -un)
  ok "已生成: $out （权限 600，含 UUID/密钥，传完请删除）"
  echo -e "\n${C}在【桌面电脑】的终端里执行下面任意一条，文件会直接落到桌面：${N}"
  echo -e "macOS / Linux:\n  scp -P $port ${user}@$(fmt_host "$host"):${out} ~/Desktop/sfa.json"
  echo -e "Windows PowerShell:"
  echo '  scp -P '"$port ${user}@$(fmt_host "$host"):${out}"' "$env:USERPROFILE\Desktop\sfa.json"'
  echo "(桌面被 OneDrive 重定向时，把路径改成你的实际桌面目录)"
  echo -e "\n然后: 手机收到文件 → SFA → Profiles → + → Import from file"
  read -rp "传输完成后按回车删除服务器上的文件 (输入 n 保留): " a
  [[ $a == [nN] ]] || { rm -f "$out"; ok "已删除 $out"; }
}

export_sz() { # 通过 SSH 终端 ZMODEM 直接发送到桌面 (Xshell / SecureCRT / MobaXterm)
  if ! command -v sz >/dev/null; then
    msg "安装 lrzsz ..."
    if command -v apt-get >/dev/null; then apt-get install -y lrzsz >/dev/null 2>&1
    else yum install -y lrzsz >/dev/null 2>&1; fi
  fi
  command -v sz >/dev/null || { err "lrzsz 安装失败"; return 1; }
  local d; d=$(mktemp -d); chmod 700 "$d"
  client_config "$d/sfa.json" >/dev/null || { rm -rf "$d"; return 1; }
  warn "需要终端支持 ZMODEM：Xshell / SecureCRT / MobaXterm 可用；系统自带终端、PowerShell 不支持。"
  read -rp "按回车开始发送 sfa.json (弹出保存窗口后选择桌面): " _
  (cd "$d" && sz -e sfa.json)
  rm -rf "$d"; echo; ok "完成"
}

export_print() { # 直接在终端打印，复制粘贴
  local d; d=$(mktemp -d); client_config "$d/sfa.json" >/dev/null || { rm -rf "$d"; return 1; }
  echo -e "${C}----- 复制下面全部内容，保存为 sfa.json -----${N}"
  cat "$d/sfa.json"
  echo -e "${C}----- 结束 -----${N}"
  rm -rf "$d"
}

doctor() {
  local v4 v6; v4=$(detect_ip 4); v6=$(detect_ip 6)
  echo -e "${C}== 地址${N}"
  echo "IPv4: ${v4:-无}   IPv6: ${v6:-无}   客户端连接地址: $(get_ip)   监听: $(listen_addr)"
  [[ -z $v4 && -n $v6 ]] && warn "仅有 IPv6：手机当前网络必须支持 IPv6 才能连上"
  echo -e "${C}== 服务${N}"
  systemctl is-active "$SVC"
  echo -e "${C}== 监听端口${N}"
  ss -H -lntup 2>/dev/null | grep -i sing-box || warn "没有看到 sing-box 监听"
  echo -e "${C}== 配置校验${N}"
  [[ -f $CONF ]] && sing-box check -c "$CONF" && ok "配置正常"
  echo -e "${C}== BBR${N}"
  echo "$(sysctl -n net.ipv4.tcp_congestion_control) / $(sysctl -n net.core.default_qdisc)"
  echo -e "${C}== 提醒${N}"
  echo "云厂商安全组需放行: $([[ $(sget .reality.enabled) == true ]] && echo "TCP $(sget .reality.port)  ")$([[ $(sget .hy2.enabled) == true ]] && echo "UDP $(sget .hy2.port)")"
}

# ---------------------------------------------------------------- 服务管理
update_sb() {
  msg "更新 sing-box ..."
  curl -fsSL https://sing-box.app/install.sh | sh && systemctl restart "$SVC" && ok "已更新: $(sing-box version | head -1)"
}

uninstall_all() {
  read -rp "确认卸载 sing-box 及全部配置? [y/N]: " a; [[ $a == [yY] ]] || return
  systemctl disable --now "$SVC" >/dev/null 2>&1
  if command -v apt-get >/dev/null; then apt-get remove -y --purge sing-box
  elif command -v dnf >/dev/null; then dnf remove -y sing-box
  elif command -v yum >/dev/null; then yum remove -y sing-box
  fi
  rm -rf "$DATA" "$CERT_DIR" "$CONF" "$CONF.bak"
  rm -f "$SELF"
  ok "已卸载"
  exit 0
}

status_line() {
  local s v p
  s=$(systemctl is-active "$SVC" 2>/dev/null)
  v=$(sing-box version 2>/dev/null | head -1 | awk '{print $3}')
  echo -e "内核: ${v:-未安装}   状态: $([[ $s == active ]] && echo -e "${G}运行中${N}" || echo -e "${R}${s:-未运行}${N}")"
  [[ $(sget .reality.enabled) == true ]] && p+="Reality:$(sget .reality.port)/tcp  "
  [[ $(sget .hy2.enabled) == true ]] && p+="Hy2:$(sget .hy2.port)/udp"
  echo "已配置: ${p:-无}   连接地址: $(get_ip)"
}

add_menu() {
  echo " 1) VLESS-Reality    2) Hysteria2    0) 返回"
  local c; read -rp "选择: " c
  case $c in 1) add_reality ;; 2) add_hy2 ;; esac
}

run_menu() {
  echo " 1) 启动  2) 停止  3) 重启  4) 状态  5) 日志  0) 返回"
  local c; read -rp "选择: " c
  case $c in
    1) systemctl start "$SVC" && ok "已启动" ;;
    2) systemctl stop "$SVC" && ok "已停止" ;;
    3) systemctl restart "$SVC" && ok "已重启" ;;
    4) systemctl status "$SVC" --no-pager ;;
    5) journalctl -u "$SVC" -n 80 --no-pager ;;
  esac
}

tools_menu() {
  echo " 1) 开启 BBR+FQ    2) 自检诊断    3) 更新本脚本    0) 返回"
  local c; read -rp "选择: " c
  case $c in 1) enable_bbr ;; 2) doctor ;; 3) update_script ;; esac
}

export_menu() {
  cat <<'EOF'
 导出到客户端
 1) 导出 sfa.json，并显示 SSH 下载到桌面的命令   (推荐)
 2) 用 sz 通过 SSH 终端直接发到桌面              (Xshell/MobaXterm/SecureCRT)
 3) 在终端打印 JSON，复制粘贴
 4) SFA 扫码导入 (一次性 URL 二维码)
 5) 分享链接 + 二维码 (vless:// hy2://，给第三方客户端)
 0) 返回
EOF
  local c; read -rp "选择: " c
  case $c in
    1) export_file ;;
    2) export_sz ;;
    3) export_print ;;
    4) sfa_qr ;;
    5) show_info ;;
  esac
}

menu_loop() {
  local c
  while :; do
    echo -e "\n${C}========== sing-box 管理脚本 v${VER} ==========${N}"
    status_line
    cat <<'EOF'

 1) 添加配置        2) 更改配置
 3) 查看配置/链接   4) 删除配置
 5) 导出到客户端    6) 运行管理
 7) 连接地址(IPv4/IPv6/域名)
 8) 工具(BBR/自检)  9) 更新 sing-box
10) 卸载            0) 退出
EOF
    read -rp "请选择: " c
    case $c in
      1) add_menu ;;
      2) change_menu ;;
      3) show_info ;;
      4) del_proto ;;
      5) export_menu ;;
      6) run_menu ;;
      7) set_host ;;
      8) tools_menu ;;
      9) update_sb ;;
      10) uninstall_all ;;
      0|q) exit 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

usage() {
  cat <<'EOF'
用法: sb [命令]
  (无参数)           打开菜单
  add reality|hy2    添加配置
  change             更改配置
  info               查看配置 / 分享链接 / 二维码
  del                删除配置
  export             导出菜单
  file [路径]        导出 sfa.json 并显示 SSH 下载命令
  sz                 通过 SSH 终端(ZMODEM)直接发到桌面
  print              在终端打印 sfa.json
  qr                 SFA 扫码导入二维码
  host               设置连接地址 (IPv4/IPv6/域名)
  bbr                开启 BBR+FQ
  doctor             自检诊断
  start|stop|restart|status|log
  update             更新 sing-box 内核
  self-update        更新本脚本
  uninstall
EOF
}

main() {
  need_root
  ensure_ready
  install_self
  if [[ -z ${1:-} && ! -t 0 ]]; then ok "安装完成，输入 sb 打开菜单"; exit 0; fi
  case "${1:-menu}" in
    menu)      menu_loop ;;
    add)       case "${2:-}" in
                 reality|vless) add_reality ;;
                 hy2|hysteria2) add_hy2 ;;
                 *) usage ;;
               esac ;;
    info|url)  show_info ;;
    change)    change_menu ;;
    del)       del_proto ;;
    export)    export_menu ;;
    file|client) export_file "${2:-}" ;;
    sz)        export_sz ;;
    print)     export_print ;;
    qr)        sfa_qr ;;
    host)      set_host ;;
    bbr)       enable_bbr ;;
    doctor)    doctor ;;
    start|stop|restart) systemctl "$1" "$SVC" ;;
    status)    systemctl status "$SVC" --no-pager ;;
    log)       journalctl -u "$SVC" -f ;;
    update)    update_sb ;;
    self-update) update_script ;;
    uninstall) uninstall_all ;;
    *)         usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
