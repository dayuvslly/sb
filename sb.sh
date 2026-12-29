#!/usr/bin/env bash
# sb - sing-box 一键管理脚本
# 协议: VLESS+Reality(Vision, 无域名) / Hysteria2 / TUIC / AnyTLS
# 首次运行:  bash sb.sh      之后直接输入  sb  打开菜单
# 依赖: root、systemd、Debian/Ubuntu/CentOS/RHEL 系

SB_DIR="${SB_DIR:-/etc/sing-box}"
DATA="$SB_DIR/sb.d"
CERT_DIR="$SB_DIR/cert"
STATE="$DATA/state.json"
CONF="$SB_DIR/config.json"
CERT="$CERT_DIR/hy2.crt"      # 自签证书，Hy2 / TUIC / AnyTLS 共用
KEY="$CERT_DIR/hy2.key"
SVC="sing-box"
SELF="${SB_SELF:-/usr/local/bin/sb}"
# 脚本仓库: https://github.com/dayuvslly/sb  (fork 后改成自己的，或用环境变量 SB_SCRIPT_URL 覆盖)
SCRIPT_URL="${SB_SCRIPT_URL:-https://raw.githubusercontent.com/dayuvslly/sb/main/sb.sh}"
BACKUP_ROOT="${SB_BACKUP:-/var/backups/sb}"
CACHE_DIR="${SB_CACHE:-/run}"
VER="1.6"
SCHEMA_VER=1                  # state.json 结构版本，与脚本版本分开记录

R='\033[31m'; G='\033[32m'; Y='\033[33m'; C='\033[36m'; N='\033[0m'
msg()  { echo -e "${C}$*${N}"; }
ok()   { echo -e "${G}$*${N}"; }
warn() { echo -e "${Y}$*${N}"; }
err()  { echo -e "${R}$*${N}" >&2; }
die()  { err "$*"; exit 1; }

need_root() { [[ $EUID -eq 0 ]] || die "请使用 root 运行"; }

# ================================================================ 基础环境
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
  command -v sing-box >/dev/null && return 0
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
  local t="$SELF.new" nv
  if curl -fsSL "$SCRIPT_URL" -o "$t" && bash -n "$t"; then
    nv=$(grep -m1 '^VER=' "$t" | cut -d'"' -f2)
    msg "脚本版本: $VER -> ${nv:-未知}"
    if [[ -n $nv && $nv == "$VER" ]]; then ok "已是最新版本"
    else install -m 755 "$t" "$SELF" && ok "脚本已更新，请重新运行 sb (配置状态会在启动时自动迁移)"; fi
  else
    err "下载或语法检查失败，未更新"
  fi
  rm -f "$t"
}

# ================================================================ 状态文件
sget() { jq -r "$1 // empty" "$STATE"; }
sset() { # sset '<jq filter>' [--arg k v ...]
  local f="$1"; shift
  jq "$@" "$f" "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
has() { [[ $(sget ".$1.enabled") == true ]] || { warn "尚未配置 $1"; return 1; }; }
tx()  { cp -a "$STATE" "$STATE.prev" 2>/dev/null; }   # 修改前保存状态，apply 失败时恢复

migrate_state() { # 以后改 state 结构时，在这里按版本号逐级迁移
  local cur; cur=$(jq -r '.schema_version // 0' "$STATE")
  (( cur >= SCHEMA_VER )) && return 0
  if (( cur < 1 )); then sset '.schema_version = 1'; fi   # v0 -> v1: 仅补版本号，原字段不变
}

init_state() {
  mkdir -p "$DATA" "$CERT_DIR"
  chmod 700 "$DATA"; chmod 755 "$CERT_DIR"
  [[ -f $STATE ]] || echo '{}' > "$STATE"
  migrate_state
}

ensure_ready() {
  install_deps
  command -v ss >/dev/null || { if command -v apt-get >/dev/null; then apt-get install -y iproute2; else yum install -y iproute; fi; } >/dev/null 2>&1
  install_singbox
  init_state
  if [[ ! -f $DATA/.tuned ]]; then enable_bbr; touch "$DATA/.tuned"; fi
}

fix_perm() {
  if getent group sing-box >/dev/null 2>&1; then chgrp sing-box "$1"; chmod 640 "$1"; else chmod 600 "$1"; fi
}

# ================================================================ 备份 / 回滚
backup_snapshot() { # 备份 配置 + 状态 + 证书，保留最近 5 份，输出备份目录
  local d; d="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$d" && chmod 700 "$BACKUP_ROOT" "$d"
  [[ -f $CONF ]] && cp -a "$CONF" "$d/"
  [[ -d $DATA ]] && cp -a "$DATA" "$d/"
  [[ -d $CERT_DIR ]] && cp -a "$CERT_DIR" "$d/"
  sing-box version 2>/dev/null | head -1 > "$d/core-version.txt"
  ls -1dt "$BACKUP_ROOT"/*/ 2>/dev/null | tail -n +6 | xargs -r rm -rf
  echo "$d"
}

restore_snapshot() { # restore_snapshot <目录>
  local d="$1"
  [[ -d $d ]] || { err "备份不存在: $d"; return 1; }
  [[ -d $d/sb.d ]] && cp -a "$d/sb.d/." "$DATA/"
  [[ -d $d/cert ]] && cp -a "$d/cert/." "$CERT_DIR/"
  [[ -f $d/config.json ]] && { cp -a "$d/config.json" "$CONF"; fix_perm "$CONF"; }
  systemctl restart "$SVC" && ok "已从 $d 恢复并重启"
}

restore_menu() {
  local list i=0 d c
  mapfile -t list < <(ls -1dt "$BACKUP_ROOT"/*/ 2>/dev/null)
  [[ ${#list[@]} -eq 0 ]] && { warn "没有备份"; return; }
  for d in "${list[@]}"; do i=$((i+1)); echo " $i) ${d%/}   $(cat "$d/core-version.txt" 2>/dev/null)"; done
  read -rp "恢复哪一份? (0 取消): " c
  [[ $c =~ ^[1-9][0-9]*$ ]] && (( c <= ${#list[@]} )) && restore_snapshot "${list[$((c-1))]%/}"
}

# ================================================================ 地址 / IPv4 / IPv6
valid_ip() { # valid_ip 4|6 <str>
  if [[ $1 == 4 ]]; then [[ $2 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
  else [[ $2 =~ ^[0-9a-fA-F:]+$ && $2 == *:* ]]; fi
}

refresh_ip() { rm -f "$CACHE_DIR/sb_ip4" "$CACHE_DIR/sb_ip6"; }

detect_ip() { # detect_ip 4|6  探测对外 IP，结果(含失败)缓存 10 分钟，避免菜单卡顿
  local fam="$1" cf="$CACHE_DIR/sb_ip$1" ip="" u age v
  if [[ -f $cf ]]; then
    age=$(( $(date +%s) - $(stat -c %Y "$cf" 2>/dev/null || echo 0) ))
    if (( age < 600 )); then v=$(<"$cf"); [[ $v == "-" ]] || echo "$v"; return 0; fi
  fi
  for u in https://api64.ipify.org https://ifconfig.me https://ip.sb; do
    ip=$(curl -"$fam" -fsS --max-time 4 "$u" 2>/dev/null | tr -d '[:space:]')
    valid_ip "$fam" "$ip" && break
    ip=""
  done
  echo "${ip:--}" > "$cf" 2>/dev/null
  [[ -n $ip ]] && echo "$ip"
  return 0
}

get_ip() { # 优先级: SB_IP 环境变量 > 手动设置的地址 > IPv4 > IPv6
  [[ -n ${SB_IP:-} ]] && { echo "$SB_IP"; return; }
  local a v4; a=$(sget .addr)
  [[ -n $a ]] && { echo "$a"; return; }
  v4=$(detect_ip 4); [[ -n $v4 ]] && { echo "$v4"; return; }
  detect_ip 6
}

fmt_host() { [[ $1 == *:* ]] && echo "[$1]" || echo "$1"; }
has_v6_egress() { [[ -n $(detect_ip 6) ]]; }

listen_addr() {
  if [[ -e /proc/net/if_inet6 && $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null) != 1 ]]; then echo "::"; else echo "0.0.0.0"; fi
}

srv_strategy() {
  if command -v ip >/dev/null && ! ip -4 route show default 2>/dev/null | grep -q . && ip -6 route show default 2>/dev/null | grep -q .; then
    echo prefer_ipv6
  else
    echo prefer_ipv4
  fi
}

set_host() {
  local v4 v6 c a
  refresh_ip; v4=$(detect_ip 4); v6=$(detect_ip 6)
  echo "当前客户端连接地址: $(get_ip)"
  echo "  1) IPv4: ${v4:-无}"
  echo "  2) IPv6: ${v6:-无}"
  echo "  3) 自定义 (域名 / 其它 IP)"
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

# ================================================================ 通用工具
port_used() { ss -H -l"$1"n 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$2$"; }
ask() { local v; read -rp "$1 [$2]: " v; echo "${v:-$2}"; }

ask_port() { # ask_port <t|u> <默认> [允许占用的当前端口]
  local p
  while :; do
    p=$(ask "端口" "$2")
    if ! [[ $p =~ ^[0-9]+$ ]] || ((p < 1 || p > 65535)); then warn "端口无效"; continue; fi
    if port_used "$1" "$p" && [[ "$p" != "${3:-}" ]]; then warn "端口 $p 已被占用"; continue; fi
    echo "$p"; return
  done
}

rand_port() { # rand_port <t|u>  20000-60000 内未占用的随机端口
  local p
  while :; do
    p=$(shuf -i 20000-60000 -n 1 2>/dev/null || echo $(( (RANDOM << 15 | RANDOM) % 40001 + 20000 )))
    port_used "$1" "$p" || { echo "$p"; return; }
  done
}

net_of()   { case $1 in reality|anytls) echo t ;; *) echo u ;; esac; }       # 协议 -> t/u
netname()  { [[ $1 == t ]] && echo tcp || echo udp; }
urlenc()   { jq -rn --arg s "$1" '$s | @uri'; }

open_port() { # open_port <tcp|udp> <port>
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$2/$1" >/dev/null && msg "ufw 已放行 $2/$1"
  elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$2/$1" >/dev/null && firewall-cmd --reload >/dev/null && msg "firewalld 已放行 $2/$1"
  fi
  warn "如使用云厂商，请同时在安全组放行 $1 $2"
}

close_port() { # close_port <tcp|udp> <port>
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "$2/$1" >/dev/null 2>&1
  elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --remove-port="$2/$1" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
  fi
}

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

gen_cert() { # gen_cert <CN>
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "$KEY" -out "$CERT" -subj "/CN=$1" -days 3650 >/dev/null 2>&1 || die "自签证书生成失败"
  chmod 644 "$CERT"; fix_perm "$KEY"
}

cert_pin() { # 证书公钥 SHA256 (base64)，用于客户端证书固定
  openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null \
    | openssl dgst -sha256 -binary | base64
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
  if [[ $cc == bbr && $qd == fq ]]; then ok "已开启 BBR + FQ（对 TCP 协议生效；Hy2/TUIC 走 QUIC，自带拥塞控制）"
  else warn "设置后当前为: $cc / $qd，请重启 VPS 后再检查"; fi
}

# ================================================================ 伪装域名: 按 VPS 地区测速挑选
SNI_GLOBAL=(www.microsoft.com www.apple.com addons.mozilla.org www.amazon.com www.nvidia.com)

country_code() {
  local c u
  for u in https://ipinfo.io/country https://ifconfig.co/country-iso https://api.country.is; do
    c=$(curl -fsS --max-time 4 "$u" 2>/dev/null | tr -d '[:space:]"')
    [[ $u == *country.is ]] && c=$(jq -r '.country // empty' <<<"$(curl -fsS --max-time 4 "$u" 2>/dev/null)" 2>/dev/null)
    [[ $c =~ ^[A-Za-z]{2}$ ]] && { echo "${c^^}"; return; }
  done
}

sni_pool() { # 按国家给出候选(会实时测试，不合格的自动剔除)
  case "$1" in
    US|CA)                       echo www.cisco.com www.oracle.com www.intel.com www.amd.com ;;
    JP)                          echo www.sony.co.jp www.toyota.co.jp www.nintendo.co.jp www.rakuten.co.jp ;;
    KR)                          echo www.samsung.com www.lge.co.kr www.hyundai.com ;;
    SG|HK|TW|MY|TH|ID|VN|PH)     echo www.dbs.com www.singtel.com www.shopee.sg www.lazada.sg ;;
    GB|IE)                       echo www.bbc.co.uk www.bt.com www.vodafone.co.uk ;;
    DE|NL|FR|IT|ES|SE|CH|AT|PL|FI|CZ) echo www.sap.com www.siemens.com www.bosch.com www.philips.com www.ikea.com ;;
    AU|NZ)                       echo www.telstra.com.au www.commbank.com.au www.qantas.com ;;
  esac
}

sni_probe() { # 通过 TLS1.3 + H2 + X25519 检测的域名，输出 "连接毫秒 域名"
  local h="$1" out t
  out=$(timeout 7 openssl s_client -connect "$h:443" -servername "$h" -tls1_3 -alpn h2 -curves X25519 </dev/null 2>/dev/null) || return 1
  grep -q "TLSv1.3" <<<"$out" && grep -qi "ALPN protocol: h2" <<<"$out" || return 1
  t=$(curl -so /dev/null --max-time 6 -w '%{time_connect}' "https://$h" 2>/dev/null) || return 1
  awk -v t="$t" -v h="$h" 'BEGIN{printf "%d %s\n", t*1000, h}'
}

pick_sni() { # 菜单选择伪装域名，结果输出到 stdout
  local cc pool h res line i=0 c
  cc=$(country_code)
  [[ -n $cc ]] && msg "VPS 所在地区: $cc" >&2 || warn "未能识别 VPS 所在地区，只测试通用候选" >&2
  pool=($(sni_pool "$cc") "${SNI_GLOBAL[@]}")
  msg "测试 ${#pool[@]} 个候选域名 (TLS1.3 + H2 + X25519，按连接延迟排序) ..." >&2
  res=$(for h in "${pool[@]}"; do sni_probe "$h" & done; wait)
  res=$(sort -n <<<"$res" | awk 'NF' | head -6)
  if [[ -z $res ]]; then
    warn "没有候选通过检测（可能是 VPS 网络受限），请手动输入" >&2
    h=$(ask "伪装域名(不带 https://)" "www.microsoft.com"); h=${h#https://}; echo "${h%%/*}"; return
  fi
  while read -r line; do i=$((i+1)); echo " $i) ${line#* }   ${line%% *} ms" >&2; done <<<"$res"
  echo " 0) 手动输入" >&2
  read -rp "选择 [1]: " c
  c=${c:-1}
  if [[ $c =~ ^[1-9]$ ]] && (( c <= i )); then
    sed -n "${c}p" <<<"$res" | awk '{print $2}'
  else
    [[ $c == 0 ]] && read -rp "伪装域名(不带 https://): " c
    c=${c#https://}; echo "${c%%/*}"
  fi
}

check_tls13() {
  if timeout 6 openssl s_client -connect "$1:443" -servername "$1" -tls1_3 </dev/null 2>/dev/null | grep -q "TLSv1.3"; then
    ok "$1 支持 TLS 1.3"
  else
    warn "无法确认 $1 支持 TLS 1.3，Reality 可能不可用，建议换一个域名"
  fi
}

# ================================================================ 服务端配置生成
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
      }),
      (select(.tuic.enabled == true) | .tuic | {
        type: "tuic", tag: "tuic-in", listen: $l, listen_port: .port,
        users: [ { uuid: .uuid, password: .password } ],
        congestion_control: "bbr",
        tls: { enabled: true, alpn: ["h3"], certificate_path: .cert, key_path: .key }
      }),
      (select(.anytls.enabled == true) | .anytls | {
        type: "anytls", tag: "anytls-in", listen: $l, listen_port: .port,
        users: [ { password: .password } ],
        tls: { enabled: true, certificate_path: .cert, key_path: .key }
      })
    ],
    outbounds: [ { type: "direct", tag: "direct" } ],
    route: { default_domain_resolver: { server: "local", strategy: $st } }
  }' "$STATE"
}

apply() {
  build_config > "$CONF.new" || { err "生成配置失败"; rm -f "$CONF.new"; return 1; }
  [[ -f $CONF ]] && cp -a "$CONF" "$CONF.bak"
  mv "$CONF.new" "$CONF"; fix_perm "$CONF"

  if [[ $(jq '.inbounds | length' "$CONF") -eq 0 ]]; then
    systemctl stop "$SVC"; warn "没有任何协议，服务已停止"; rm -f "$STATE.prev"; return 0
  fi
  if ! sing-box check -c "$CONF"; then
    mv -f "$CONF" "$CONF.failed"
    [[ -f $CONF.bak ]] && mv -f "$CONF.bak" "$CONF"
    [[ -f $STATE.prev ]] && mv -f "$STATE.prev" "$STATE" && warn "已恢复修改前的状态"
    err "配置校验失败，已回滚。失败的配置保存在: $CONF.failed"
    return 1
  fi
  rm -f "$STATE.prev"
  systemctl restart "$SVC"; sleep 1
  if systemctl is-active --quiet "$SVC"; then ok "sing-box 已运行"; else err "启动失败，请执行: sb log"; return 1; fi
}

# ================================================================ 添加协议
tls_setup() { # 设置 T_CERT T_KEY T_SNI T_INS (Hy2 / TUIC / AnyTLS 共用)
  local cert key
  read -rp "已有域名证书路径(fullchain.pem)，留空则使用自签证书: " cert
  if [[ -n $cert ]]; then
    read -rp "私钥路径: " key
    [[ -f $cert && -f $key ]] || { err "证书或私钥文件不存在"; return 1; }
    T_SNI=$(ask "证书对应域名" "example.com"); T_CERT=$cert; T_KEY=$key; T_INS=false
  else
    local def="bing.com" cn
    if [[ -f $CERT ]]; then
      cn=$(openssl x509 -in "$CERT" -noout -subject 2>/dev/null | sed -n 's/.*CN *= *//p'); [[ -n $cn ]] && def=$cn
    fi
    T_SNI=$(ask "自签证书 CN / 客户端 SNI (Hy2/TUIC/AnyTLS 共用同一张自签证书)" "$def")
    if [[ ! -f $CERT || ! -f $KEY ]]; then gen_cert "$T_SNI"; fi
    T_CERT=$CERT; T_KEY=$KEY; T_INS=true
  fi
}

add_reality() {
  if [[ $(sget .reality.enabled) == true ]]; then
    read -rp "Reality 已存在，覆盖重建? [y/N]: " a; [[ $a == [yY] ]] || return
  fi
  local port sni uuid kp priv pub sid
  port=$(ask_port t "$(rand_port t)")
  sni=$(pick_sni)
  [[ -n $sni ]] || { err "未选择域名"; return 1; }
  uuid=$(sing-box generate uuid)
  kp=$(sing-box generate reality-keypair)
  priv=$(awk '/PrivateKey/{print $2}' <<<"$kp")
  pub=$(awk '/PublicKey/{print $2}' <<<"$kp")
  sid=$(sing-box generate rand --hex 8)
  tx
  sset '.reality={enabled:true,port:($p|tonumber),sni:$s,uuid:$u,private_key:$k,public_key:$b,short_id:$i}' \
    --arg p "$port" --arg s "$sni" --arg u "$uuid" --arg k "$priv" --arg b "$pub" --arg i "$sid"
  open_port tcp "$port"
  apply && show_info
}

add_tls_proto() { # add_tls_proto hy2|tuic|anytls
  local n="$1" port pass uuid net
  if [[ $(sget ".$n.enabled") == true ]]; then
    read -rp "$n 已存在，覆盖重建? [y/N]: " a; [[ $a == [yY] ]] || return
  fi
  net=$(net_of "$n")
  port=$(ask_port "$net" "$(rand_port "$net")")
  tls_setup || return 1
  pass=$(openssl rand -hex 16)
  tx
  sset ".$n={enabled:true,port:(\$p|tonumber),sni:\$s,password:\$w,cert:\$c,key:\$k,insecure:(\$i==\"true\")}" \
    --arg p "$port" --arg s "$T_SNI" --arg w "$pass" --arg c "$T_CERT" --arg k "$T_KEY" --arg i "$T_INS"
  [[ $n == tuic ]] && sset '.tuic.uuid=$u' --arg u "$(sing-box generate uuid)"
  open_port "$(netname "$net")" "$port"
  apply && show_info
}
add_hy2()    { add_tls_proto hy2; }
add_tuic()   { add_tls_proto tuic; }
add_anytls() { add_tls_proto anytls; }

# ================================================================ 查看 / 分享链接
show_info() {
  local ip h found=0 n port sni pass uuid ins link self_signed=0
  ip=$(get_ip); [[ -z $ip ]] && ip="<服务器IP>"; h=$(fmt_host "$ip")

  if [[ $(sget .reality.enabled) == true ]]; then
    found=1
    local pub sid
    port=$(sget .reality.port); sni=$(sget .reality.sni); uuid=$(sget .reality.uuid)
    pub=$(sget .reality.public_key); sid=$(sget .reality.short_id)
    link="vless://${uuid}@${h}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#SB-Reality"
    echo -e "\n${G}=== VLESS + Reality (Vision) ===${N}"
    echo "地址: $ip   端口: $port (TCP)"
    echo "UUID: $uuid"
    echo "Flow: xtls-rprx-vision   SNI: $sni"
    echo "PublicKey: $pub"
    echo "ShortID: $sid"
    echo -e "链接:\n${C}$link${N}"
    show_qr "$link"
  fi

  for n in hy2 tuic anytls; do
    [[ $(sget ".$n.enabled") == true ]] || continue
    found=1
    port=$(sget ".$n.port"); sni=$(sget ".$n.sni"); pass=$(sget ".$n.password"); uuid=$(sget ".$n.uuid")
    ins=$(jq -r --arg n "$n" '.[$n].insecure // false | if . then 1 else 0 end' "$STATE")
    [[ $ins == 1 ]] && self_signed=1
    case $n in
      hy2)    link="hy2://${pass}@${h}:${port}?sni=${sni}&insecure=${ins}#SB-Hy2"
              echo -e "\n${G}=== Hysteria2 ===${N}"; echo "地址: $ip   端口: $port (UDP)"; echo "密码: $pass" ;;
      tuic)   link="tuic://${uuid}:${pass}@${h}:${port}?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=${sni}&allow_insecure=${ins}#SB-TUIC"
              echo -e "\n${G}=== TUIC v5 ===${N}"; echo "地址: $ip   端口: $port (UDP)"; echo "UUID: $uuid"; echo "密码: $pass" ;;
      anytls) link="anytls://${pass}@${h}:${port}?sni=${sni}&insecure=${ins}#SB-AnyTLS"
              echo -e "\n${G}=== AnyTLS ===${N}"; echo "地址: $ip   端口: $port (TCP)"; echo "密码: $pass" ;;
    esac
    echo "SNI: $sni   跳过证书验证: $([[ $ins == 1 ]] && echo 是 || echo 否)"
    echo -e "链接:\n${C}$link${N}"
    show_qr "$link"
  done

  [[ $found -eq 0 ]] && warn "还没有添加任何协议"
  [[ $self_signed -eq 1 ]] && warn "自签证书: 第三方客户端需开启「跳过证书验证」；SFA 配置使用证书指纹固定，更安全。"
  return 0
}

# ================================================================ 修改 / 删除
pick_proto() { # 选择一个已配置的协议，结果放在 P
  local c
  echo " 1) Reality  2) Hysteria2  3) TUIC  4) AnyTLS  0) 返回"
  read -rp "选择协议: " c
  case $c in 1) P=reality ;; 2) P=hy2 ;; 3) P=tuic ;; 4) P=anytls ;; *) return 1 ;; esac
  has "$P"
}

change_menu() {
  local P c p old net kp
  pick_proto || return
  net=$(net_of "$P")
  echo " 1) 修改端口   2) 重置密钥/密码$([[ $P == reality ]] && echo "   3) 更换伪装域名")   0) 返回"
  read -rp "选择: " c
  tx
  case $c in
    1) old=$(sget ".$P.port")
       p=$(ask_port "$net" "$old" "$old")
       sset ".$P.port=(\$p|tonumber)" --arg p "$p"
       [[ $p != "$old" ]] && close_port "$(netname "$net")" "$old"
       open_port "$(netname "$net")" "$p" ;;
    2) case $P in
         reality)
           kp=$(sing-box generate reality-keypair)
           sset '.reality.uuid=$u|.reality.private_key=$k|.reality.public_key=$b|.reality.short_id=$i' \
             --arg u "$(sing-box generate uuid)" \
             --arg k "$(awk '/PrivateKey/{print $2}' <<<"$kp")" \
             --arg b "$(awk '/PublicKey/{print $2}' <<<"$kp")" \
             --arg i "$(sing-box generate rand --hex 8)" ;;
         tuic)
           sset '.tuic.uuid=$u|.tuic.password=$w' --arg u "$(sing-box generate uuid)" --arg w "$(openssl rand -hex 16)" ;;
         *)
           sset ".$P.password=\$w" --arg w "$(openssl rand -hex 16)" ;;
       esac ;;
    3) [[ $P == reality ]] || return
       p=$(pick_sni); [[ -n $p ]] || return
       sset '.reality.sni=$s' --arg s "$p" ;;
    *) rm -f "$STATE.prev"; return ;;
  esac
  apply && show_info
}

del_proto() {
  local P
  pick_proto || return
  tx
  close_port "$(netname "$(net_of "$P")")" "$(sget ".$P.port")"
  sset "del(.$P)"
  apply
}

# ================================================================ 客户端配置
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
      { "domain_suffix": ["youtube.com", "youtu.be", "youtube-nocookie.com", "withyoutube.com", "ytimg.com", "googlevideo.com", "ggpht.com", "youtubei.googleapis.com", "imasdk.googleapis.com"], "server": "dns_proxy" },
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
      "auto_route": true,
      "mtu": 1400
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
      { "protocol": "quic", "action": "reject" },
      { "rule_set": ["geosite-category-ads-all"], "action": "reject" },
      { "ip_is_private": true, "outbound": "direct" },
      { "domain_suffix": ["youtube.com", "youtu.be", "youtube-nocookie.com", "withyoutube.com", "ytimg.com", "googlevideo.com", "ggpht.com", "youtubei.googleapis.com", "imasdk.googleapis.com"], "outbound": "proxy" },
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

client_selfcheck() { # 用 VPS 上的内核校验导出的客户端配置，提前发现字段错误
  command -v sing-box >/dev/null || return 0
  local o rc v; o=$(sing-box check -c "$1" 2>&1); rc=$?
  v=$(sing-box version 2>/dev/null | head -1 | awk '{print $3}')
  if (( rc != 0 )); then
    warn "客户端配置未通过本机内核($v)校验:" >&2; head -5 <<<"$o" >&2
    warn "若本机内核低于 1.14，请在 工具 里切换为兼容模板；手机端 SFA 内核可能与 VPS 不同，仅供参考" >&2
  fi
}

legacy_on() { [[ ${SB_LEGACY:-} == 1 || $(sget .legacy) == true ]]; }

client_config() { # client_config [输出文件]
  local out="${1:-/root/sfa-client.json}" ip obs pin="" st=ipv4_only
  ip=$(get_ip); [[ -z $ip ]] && { err "获取服务器 IP 失败，可用 SB_IP=1.2.3.4 指定，或菜单里设置连接地址"; return 1; }
  [[ -f $CERT ]] && pin=$(cert_pin "$CERT")
  obs=$(jq -c --arg ip "$ip" --arg pin "$pin" '
    def tlsb($alpn):
      { enabled: true, server_name: .sni }
      + (if .insecure then (if $pin != "" then { certificate_public_key_sha256: [$pin] } else { insecure: true } end) else {} end)
      + $alpn;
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
        password: .password, tls: tlsb({ alpn: ["h3"] })
      }),
      (select(.tuic.enabled == true) | .tuic | {
        type: "tuic", tag: "tuic", server: $ip, server_port: .port,
        uuid: .uuid, password: .password, congestion_control: "bbr", udp_relay_mode: "native",
        tls: tlsb({ alpn: ["h3"] })
      }),
      (select(.anytls.enabled == true) | .anytls | {
        type: "anytls", tag: "anytls", server: $ip, server_port: .port,
        password: .password, tls: tlsb({})
      })
    ]' "$STATE")
  [[ $(jq 'length' <<<"$obs") -gt 0 ]] || { err "还没有配置任何协议"; return 1; }
  if [[ ${SB_V6:-} == 1 ]] || { [[ -z ${SB_V6:-} ]] && has_v6_egress; }; then st=prefer_ipv4; fi
  base_client | jq --argjson o "$obs" --arg st "$st" '
    .outbounds = ([ { type: "selector", tag: "proxy", outbounds: ($o | map(.tag)), default: $o[0].tag } ] + $o + .outbounds)
    | .dns.strategy = $st
    | (.route.rules[] | select(.action == "resolve")).strategy = $st
  ' > "$out.tmp" || { err "生成失败"; rm -f "$out.tmp"; return 1; }
  if [[ ${SB_PROFILE:-} == simple ]]; then # 诊断模板: 全局代理，去掉所有分流/广告/QUIC 规则
    jq '.dns.rules = [] | .route.rule_set = []
        | .route.rules = [ { action: "sniff" }, { protocol: "dns", action: "hijack-dns" }, { ip_is_private: true, outbound: "direct" } ]' \
      "$out.tmp" > "$out.tmp2" && mv "$out.tmp2" "$out.tmp"
  fi
  if [[ ${SB_PROFILE:-} == fakeip ]]; then # 实验: FakeIP，海外域名交给服务器解析，客户端不再逐个查 DNS
    jq '(.dns.rules[] | select(.domain_suffix != null) | .domain_suffix) as $yt
        | .dns.servers += [ { type: "fakeip", tag: "dns_fakeip", inet4_range: "198.18.0.0/15", inet6_range: "fc00::/18" } ]
        | .dns.rules = [
            { rule_set: ["geosite-category-ads-all"], action: "reject" },
            { domain_suffix: $yt, server: "dns_fakeip" },
            { rule_set: ["geosite-cn"], server: "dns_direct" },
            { query_type: ["A", "AAAA"], server: "dns_fakeip" }
          ]
        | .route.rules |= map(select(.action != "resolve" and .rule_set != ["geoip-cn"]))
        | .route.rule_set |= map(select(.tag != "geoip-cn"))
        | .experimental.cache_file.store_fakeip = true' \
      "$out.tmp" > "$out.tmp2" && mv "$out.tmp2" "$out.tmp"
  fi
  if legacy_on; then # 兼容 sing-box < 1.14 的客户端: 去掉 http_clients，改用 download_detour
    jq 'del(.http_clients) | del(.route.default_http_client)
        | .route.rule_set |= map(. + { download_detour: "proxy" })' "$out.tmp" > "$out" && rm -f "$out.tmp"
    ok "SFA 客户端配置已生成(兼容旧版 <1.14): $out  (DNS 策略: $st)"
  else
    mv "$out.tmp" "$out"
    ok "SFA 客户端配置已生成: $out  (DNS 策略: $st)"
  fi
  client_selfcheck "$out"
}

toggle_legacy() {
  if [[ $(sget .legacy) == true ]]; then sset 'del(.legacy)'; ok "客户端模板: 新版 (sing-box 1.14+)"
  else sset '.legacy=true'; ok "客户端模板: 兼容旧版 (sing-box < 1.14)"; fi
}

# ================================================================ SFA 扫码导入 (一次性 HTTP)
sfa_cleanup() {
  [[ -n ${SFA_PID:-} ]] && kill "$SFA_PID" 2>/dev/null
  [[ -n ${SFA_PORT:-} ]] && close_port tcp "$SFA_PORT"
  [[ -n ${SFA_TMP:-} ]] && rm -rf "$SFA_TMP"
  SFA_PID=""; SFA_PORT=""; SFA_TMP=""
}

sfa_qr() { # 临时起一个一次性 HTTP 服务，二维码内容为 sing-box 远程配置链接
  command -v python3 >/dev/null || { err "需要 python3，请先安装: apt install -y python3"; return 1; }
  local ip tok url uri fam=4
  ip=$(get_ip); [[ -z $ip ]] && { err "获取服务器 IP 失败"; return 1; }
  # IPv6 字面量，或域名且本机支持双栈 -> 双栈监听
  if [[ $ip == *:* ]] || { ! [[ $ip =~ ^[0-9.]+$ ]] && [[ $(listen_addr) == "::" ]]; }; then fam=6; fi
  SFA_TMP=$(mktemp -d); chmod 700 "$SFA_TMP"
  trap 'sfa_cleanup' EXIT INT TERM
  client_config "$SFA_TMP/profile.json" >/dev/null || { sfa_cleanup; trap - EXIT INT TERM; return 1; }
  SFA_PORT=$(rand_port t); tok=$(openssl rand -hex 12)
  url="http://$(fmt_host "$ip"):${SFA_PORT}/${tok}.json"
  uri="sing-box://import-remote-profile?url=$(urlenc "$url")#sb"
  open_port tcp "$SFA_PORT"
  python3 - "$SFA_PORT" "$tok" "$SFA_TMP/profile.json" "$fam" <<'PY' &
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
    def server_bind(self):
        if fam == '6':
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()
srv = S(('::' if fam == '6' else '0.0.0.0', port), H)
threading.Timer(300, srv.shutdown).start()
srv.serve_forever()
PY
  SFA_PID=$!
  sleep 1
  if ! kill -0 "$SFA_PID" 2>/dev/null; then err "临时服务启动失败"; sfa_cleanup; trap - EXIT INT TERM; return 1; fi
  echo -e "\n${G}用 SFA 扫码：Profiles → + → Scan QR code${N}"
  show_qr "$uri"
  echo -e "链接(也可在手机浏览器打开):\n${C}$uri${N}"
  warn "此链接 5 分钟内有效、只能下载一次；传输为明文 HTTP，请勿外泄二维码。等待手机导入中 (Ctrl+C 取消)..."
  wait "$SFA_PID" 2>/dev/null
  sfa_cleanup; trap - EXIT INT TERM
  ok "临时服务已关闭"
}

# ================================================================ 导出 / 自检
ssh_port() {
  local p; p=$(awk '{print $4}' <<<"${SSH_CONNECTION:-}")
  [[ -z $p ]] && p=$(awk 'tolower($1)=="port"{print $2; exit}' /etc/ssh/sshd_config 2>/dev/null)
  echo "${p:-22}"
}

export_file() { # 生成 sfa.json 并打印桌面端下载命令
  local out="${1:-/root/sfa.json}" host port user a
  [[ -z $out ]] && out=/root/sfa.json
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

export_simple() { # 诊断用: 简化配置(全局代理)，用来判断问题是否出在分流规则
  warn "这是排查用的简化配置: 所有流量(除局域网)都走代理，不做国内外分流，不拦截广告和 QUIC。"
  SB_PROFILE=simple export_file "${1:-/root/sfa-simple.json}"
}

export_fakeip() { # 实验: FakeIP 配置
  warn "实验配置: 海外域名使用 FakeIP，由服务器解析；国内域名仍直连。如有 App 异常，换回 sb file 的普通配置。"
  SB_PROFILE=fakeip export_file "${1:-/root/sfa-fakeip.json}"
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

export_print() {
  local d; d=$(mktemp -d); client_config "$d/sfa.json" >/dev/null || { rm -rf "$d"; return 1; }
  echo -e "${C}----- 复制下面全部内容，保存为 sfa.json -----${N}"
  cat "$d/sfa.json"
  echo -e "${C}----- 结束 -----${N}"
  rm -rf "$d"
}

doctor() {
  local v4 v6 n ports=""
  refresh_ip; v4=$(detect_ip 4); v6=$(detect_ip 6)
  echo -e "${C}== 地址${N}"
  echo "IPv4: ${v4:-无}   IPv6: ${v6:-无}   客户端连接地址: $(get_ip)   监听: $(listen_addr)"
  [[ -z $v4 && -n $v6 ]] && warn "仅有 IPv6：手机当前网络必须支持 IPv6 才能连上"
  echo -e "${C}== 内核 / 模板${N}"
  echo "$(sing-box version 2>/dev/null | head -1)   客户端模板: $(legacy_on && echo "兼容旧版(<1.14)" || echo "新版(1.14+)")"
  echo -e "${C}== 服务${N}"
  systemctl is-active "$SVC"
  echo -e "${C}== 监听端口${N}"
  ss -H -lntup 2>/dev/null | grep -i sing-box || warn "没有看到 sing-box 监听"
  echo -e "${C}== 配置校验${N}"
  [[ -f $CONF ]] && sing-box check -c "$CONF" && ok "配置正常"
  echo -e "${C}== BBR${N}"
  echo "$(sysctl -n net.ipv4.tcp_congestion_control) / $(sysctl -n net.core.default_qdisc)"
  echo -e "${C}== 安全组需放行${N}"
  for n in reality hy2 tuic anytls; do
    [[ $(sget ".$n.enabled") == true ]] && ports+="$([[ $(net_of $n) == t ]] && echo TCP || echo UDP) $(sget ".$n.port")   "
  done
  echo "${ports:-无}"
}

# ================================================================ 服务管理
update_sb() { # update_sb [版本号|beta]   默认装官方最新稳定版
  local want="${1:-}" old oldv snap args=()
  old=$(sing-box version 2>/dev/null | head -1); oldv=$(awk '{print $3}' <<<"$old")
  case $want in "") ;; beta) args=(--beta) ;; *) args=(--version "${want#v}") ;; esac
  snap=$(backup_snapshot); msg "升级前已备份到: $snap"
  curl -fsSL https://sing-box.app/install.sh | sh -s -- "${args[@]}" || { err "更新失败，配置未改动"; return 1; }
  msg "内核: ${oldv:-?}  ->  $(sing-box version | head -1 | awk '{print $3}')"
  if apply; then
    ok "更新完成，配置已按新内核重新生成并校验通过"
    local dep; sleep 1; dep=$(journalctl -u "$SVC" --since "-2min" --no-pager 2>/dev/null | grep -i deprecat | tail -5)
    [[ -n $dep ]] && { warn "新内核运行日志提示以下写法已弃用(当前仍可用，后续大版本会移除)，请留意 sb self-update:"; echo "$dep"; }
  else
    err "新内核无法加载当前配置，正在回退 ..."
    if [[ -n $oldv ]]; then
      warn "尝试把内核回退到 $oldv ..."
      curl -fsSL https://sing-box.app/install.sh | sh -s -- --version "$oldv" \
        || warn "自动回退内核失败(rpm 系统可能需要: dnf downgrade sing-box-$oldv)，请手动处理"
    fi
    restore_snapshot "$snap"
  fi
}

uninstall_all() {
  read -rp "确认卸载 sing-box 及全部配置? [y/N]: " a; [[ $a == [yY] ]] || return
  local snap; snap=$(backup_snapshot)
  warn "已备份到 $snap（含 UUID/密钥/证书，不再需要请手动删除）"
  systemctl disable --now "$SVC" >/dev/null 2>&1
  if command -v apt-get >/dev/null; then apt-get remove -y --purge sing-box
  elif command -v dnf >/dev/null; then dnf remove -y sing-box
  elif command -v yum >/dev/null; then yum remove -y sing-box
  fi
  rm -rf "$DATA" "$CERT_DIR" "$CONF" "$CONF.bak" "$CONF.failed"
  rm -f "$SELF"
  ok "已卸载"
  exit 0
}

status_line() {
  local s v p="" n
  s=$(systemctl is-active "$SVC" 2>/dev/null)
  v=$(sing-box version 2>/dev/null | head -1 | awk '{print $3}')
  echo -e "内核: ${v:-未安装}   状态: $([[ $s == active ]] && echo -e "${G}运行中${N}" || echo -e "${R}${s:-未运行}${N}")"
  for n in reality hy2 tuic anytls; do
    [[ $(sget ".$n.enabled") == true ]] && p+="$n:$(sget ".$n.port")/$(netname "$(net_of $n)")  "
  done
  echo "已配置: ${p:-无}"
  echo "连接地址: $(get_ip)"
}

# ================================================================ 菜单
add_menu() {
  cat <<'EOF'
 1) 无域名 REALITY · VLESS + Vision
 2) Hysteria2 · HY2
 3) TUIC
 4) AnyTLS
 0) 返回
EOF
  local c; read -rp "选择: " c
  case $c in 1) add_reality ;; 2) add_hy2 ;; 3) add_tuic ;; 4) add_anytls ;; esac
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
  cat <<EOF
 1) 开启 BBR+FQ         2) 自检诊断
 3) 更新本脚本          4) 备份当前配置
 5) 从备份恢复          6) 切换客户端模板 (当前: $(legacy_on && echo "兼容旧版 <1.14" || echo "新版 1.14+"))
 0) 返回
EOF
  local c; read -rp "选择: " c
  case $c in
    1) enable_bbr ;;
    2) doctor ;;
    3) update_script ;;
    4) ok "已备份到: $(backup_snapshot)" ;;
    5) restore_menu ;;
    6) toggle_legacy ;;
  esac
}

export_menu() {
  cat <<'EOF'
 导出到客户端
 1) 导出 sfa.json，并显示 SSH 下载到桌面的命令   (推荐)
 2) 用 sz 通过 SSH 终端直接发到桌面              (Xshell/MobaXterm/SecureCRT)
 3) 在终端打印 JSON，复制粘贴
 4) SFA 扫码导入 (一次性 URL 二维码)
 5) 分享链接 + 二维码 (vless:// hy2:// tuic:// anytls://，给第三方客户端)
 6) 导出「诊断用简化配置」(全局代理，排查官方客户端卡顿)
 7) 导出「实验: FakeIP 配置」(解决冷启动 DNS 等待)
 0) 返回
EOF
  local c; read -rp "选择: " c
  case $c in
    1) export_file ;;
    2) export_sz ;;
    3) export_print ;;
    4) sfa_qr ;;
    5) show_info ;;
    6) export_simple ;;
    7) export_fakeip ;;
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
 8) 工具(BBR/自检/备份)
 9) 更新 sing-box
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
  (无参数)                     打开菜单
  add reality|hy2|tuic|anytls  添加配置
  change                       更改配置
  info                         查看配置 / 分享链接 / 二维码
  del                          删除配置
  export                       导出菜单
  file [路径]                  导出 sfa.json 并显示 SSH 下载命令
  simple [路径]                导出诊断用简化配置(全局代理)
  fakeip [路径]                导出实验用 FakeIP 配置
  sz                           通过 SSH 终端(ZMODEM)直接发到桌面
  print                        在终端打印 sfa.json
  qr                           SFA 扫码导入二维码
  host                         设置连接地址 (IPv4/IPv6/域名)
  sni                          按 VPS 地区测速挑选伪装域名(仅测试)
  bbr | doctor                 开启 BBR+FQ / 自检诊断
  backup | restore             备份 / 恢复配置
  start|stop|restart|status|log
  update [版本号|beta]         更新 sing-box 内核(默认稳定版；自动备份+校验+回退)
  self-update                  更新本脚本
  uninstall                    卸载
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
                 tuic)          add_tuic ;;
                 anytls)        add_anytls ;;
                 *) usage ;;
               esac ;;
    info|url)  show_info ;;
    change)    change_menu ;;
    del)       del_proto ;;
    export)    export_menu ;;
    file|client) export_file "${2:-}" ;;
    simple)    export_simple "${2:-}" ;;
    fakeip)    export_fakeip "${2:-}" ;;
    sz)        export_sz ;;
    print)     export_print ;;
    qr)        sfa_qr ;;
    host)      set_host ;;
    sni)       echo "推荐: $(pick_sni)" ;;
    bbr)       enable_bbr ;;
    doctor)    doctor ;;
    backup)    ok "已备份到: $(backup_snapshot)" ;;
    restore)   restore_menu ;;
    start|stop|restart) systemctl "$1" "$SVC" ;;
    status)    systemctl status "$SVC" --no-pager ;;
    log)       journalctl -u "$SVC" -f ;;
    update)    update_sb "${2:-}" ;;
    self-update) update_script ;;
    uninstall) uninstall_all ;;
    *)         usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
