#!/usr/bin/env bash
# FLOP Testnet 矿工一键安装脚本（按官方 miner-pack-testnet-20261126 README）
# 用法：
#   sudo bash flop-miner-setup.sh 你的域名.example.com
#   sudo bash flop-miner-setup.sh 你的域名.example.com --tunnel   # 自己做隧道，不用官方 Caddy TLS
#
# 注意：
# - 仅支持 Ubuntu 22.04 / 24.04，需 root
# - 需要一块至少 23,774 MiB 显存的 NVIDIA GPU；不够会在赞助和启动前退出
# - 需要固定公网域名，并开放入站 TCP 80/443（或使用 --tunnel）
# - 测试网当前不计分，测试 FLOP 无价值
# - 助记词、signer、密码不要发给任何人（包括帮你写脚本的人）
set -euo pipefail

PACK_BASE="https://flop.network/releases/cli/miner-pack-testnet-20261126"
PACK_TGZ="flop-miner-pack-testnet-20261126.tar.gz"
PACK_SHA256="2d9a2046286fe84ad75f33cb1a9586c8c1977efec7c50e3a9a31aa7167e41b8b"
INSTALL_DIR="/opt/flop-miner"
MODEL_REPO="Qwen/Qwen3-8B"
MODEL_REV="b968826d9c46dd6066d109eabc6255188de91218"
MODEL_DIR="/opt/flop-miner/models/qwen3-8b"
MIN_VRAM_MIB=23774
LIMITS_URL="https://faucet.flop.network/limits"
GENESIS="0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800"

NAME=""
USE_TUNNEL=0
ASSUME_YES=0

log() { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'U'
用法：
  sudo bash flop-miner-setup.sh <公网域名>
  sudo bash flop-miner-setup.sh <公网域名> --tunnel
  sudo bash flop-miner-setup.sh <公网域名> --yes

--tunnel  不启用官方 docker-compose.tls.yml，你需要自己把固定域名隧道到 http://127.0.0.1:8645
--yes     在限额检查通过后，不再询问是否赞助
U
  exit 2
}

for arg in "$@"; do
  case "$arg" in
    --tunnel) USE_TUNNEL=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    -h|--help) usage ;;
    -*) die "未知参数：$arg" ;;
    *)
      if [ -z "$NAME" ]; then
        NAME="$arg"
      else
        die "只能指定一个域名"
      fi
      ;;
  esac
done

[ -n "$NAME" ] || usage
[[ "$NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
  || die "域名格式不对：$NAME（不要带 http://，只要主机名，例如 miner.example.com）"
[ "$(id -u)" = 0 ] || die "请用 root 运行：sudo bash $0 $NAME"

if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
else
  die "读不到 /etc/os-release"
fi
[ "${ID:-}" = "ubuntu" ] || die "官方要求 Ubuntu 22.04 或 24.04，当前是 ${ID:-unknown}"
case "${VERSION_ID:-}" in
  22.04|24.04) ;;
  *) die "官方要求 Ubuntu 22.04 或 24.04，当前是 Ubuntu ${VERSION_ID:-unknown}" ;;
esac

if grep -qi microsoft /proc/version 2>/dev/null; then
  log "检测到 WSL。官方方案需要稳定公网域名和入站 80/443，WSL 通常不适合直接当矿工主机。"
fi

export DEBIAN_FRONTEND=noninteractive

install_base_packages() {
  log "安装基础软件：jq curl openssl ca-certificates gnupg lsb-release apt-transport-https"
  apt-get update -y
  apt-get install -y jq curl openssl ca-certificates gnupg lsb-release apt-transport-https
}

install_docker() {
  if need_cmd docker && docker compose version >/dev/null 2>&1; then
    log "Docker 和 Compose 已安装，跳过"
    systemctl enable --now docker >/dev/null 2>&1 || true
    return
  fi
  log "安装 Docker CE 和 Compose 插件"
  install -m 0755 -d /etc/apt/keyrings
  if [ ! -f /etc/apt/keyrings/docker.asc ]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
  fi
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
  docker compose version >/dev/null || die "docker compose 安装失败"
}

install_nvidia_toolkit() {
  if ! need_cmd nvidia-smi; then
    die "没有 nvidia-smi。请先在这台机器上安装 NVIDIA 驱动，重启后再重新运行本脚本。不要在未装驱动时继续。"
  fi
  if docker info 2>/dev/null | grep -qi nvidia && need_cmd nvidia-ctk; then
    log "NVIDIA Container Toolkit 已可用，跳过"
    return
  fi
  log "安装 NVIDIA Container Toolkit"
  if [ ! -f /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg ]; then
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
      | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  fi
  curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
    | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
    > /etc/apt/sources.list.d/nvidia-container-toolkit.list
  apt-get update -y
  apt-get install -y nvidia-container-toolkit
  nvidia-ctk runtime configure --runtime=docker
  systemctl restart docker
  docker info 2>/dev/null | grep -qi nvidia || die "Docker 还看不到 NVIDIA runtime，请检查驱动和 nvidia-container-toolkit"
}

check_gpu() {
  log "检查 GPU 显存（官方最低 ${MIN_VRAM_MIB} MiB）"
  local lines max=0 mem
  lines="$(nvidia-smi --query-gpu=index,name,memory.total --format=csv,noheader,nounits)"
  printf '%s\n' "$lines"
  while IFS=',' read -r _idx _name mem; do
    mem="$(echo "$mem" | tr -d ' ')"
    [[ "$mem" =~ ^[0-9]+$ ]] || continue
    if [ "$mem" -gt "$max" ]; then
      max="$mem"
    fi
  done <<< "$lines"
  if [ "$max" -lt "$MIN_VRAM_MIB" ]; then
    cat >&2 <<MSG

显存不够，已停止，不会下载模型，也不会执行赞助。
官方 Qwen3-8B 需要至少 ${MIN_VRAM_MIB} MiB；16 GB / 20 GB 的卡也装不下。
这台机器当前最大显存约为 ${max} MiB。
请换一台至少约 24 GB 显存的 NVIDIA 机器后再运行本脚本。
MSG
    exit 1
  fi
  log "显存检查通过：最大 ${max} MiB"
}

open_http_ports() {
  if [ "$USE_TUNNEL" = 1 ]; then
    log "使用 --tunnel，不为 80/443 改防火墙。请自行把固定域名转到 http://127.0.0.1:8645"
    return
  fi
  if need_cmd ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
    log "UFW 已启用，放行 80/443"
    ufw allow 80/tcp
    ufw allow 443/tcp
  else
    log "请确认云厂商安全组或防火墙已放行入站 TCP 80 和 443"
  fi
}

download_pack() {
  log "下载并校验矿工包"
  mkdir -p "$INSTALL_DIR"
  local tmp
  tmp="$(mktemp -d /tmp/flop-pack.XXXXXX)"
  trap 'rm -rf "$tmp"' RETURN
  curl -fL "$PACK_BASE/$PACK_TGZ" -o "$tmp/$PACK_TGZ"
  curl -fL "$PACK_BASE/README.md" -o "$tmp/README.md"
  echo "$PACK_SHA256  $tmp/$PACK_TGZ" | sha256sum -c - || die "SHA-256 校验失败，不要解压"
  if [ ! -f "$INSTALL_DIR/sponsor.sh" ] || [ ! -f "$INSTALL_DIR/miner.env.example" ]; then
    tar xzf "$tmp/$PACK_TGZ" -C "$INSTALL_DIR" --strip-components=1
  else
    log "检测到 $INSTALL_DIR 已有矿工包文件，跳过解压"
  fi
  chmod +x "$INSTALL_DIR"/*.sh
  cp -n "$tmp/README.md" "$INSTALL_DIR/README.md" 2>/dev/null || true
  cd "$INSTALL_DIR"
}

create_account() {
  cd "$INSTALL_DIR"
  local CLI
  CLI="$(sed -n 's/^FLOP_CLI=//p' miner.env.example)"
  [ -n "$CLI" ] || die "读不到 miner.env.example 里的 FLOP_CLI"
  if [ -s miner.json ] && [ -s signer ]; then
    log "已存在 miner.json 和 signer，跳过建号。地址：$(jq -r .address miner-key.json 2>/dev/null || echo 见 miner-key.json)"
    return
  fi
  log "离线创建矿工账户（sr25519）"
  docker pull "$CLI"
  (umask 077; docker run --rm --network none "$CLI" --offline keys generate --type sr25519 --name flop-miner --show-secret --json > miner-key.json)
  (umask 077; jq -r .mnemonic miner-key.json > signer)
  chmod 600 miner-key.json signer
  if [ -z "${FLOP_KEY_PASSWORD:-}" ]; then
    [ -t 0 ] || die "需要在终端里输入密钥密码，或先设置环境变量 FLOP_KEY_PASSWORD 再运行"
    local p1 p2
    read -r -s -p "设置矿工密钥密码（输入时不显示）：" p1; echo
    read -r -s -p "再输入一次密码：" p2; echo
    [ -n "$p1" ] || die "密码不能为空"
    [ "$p1" = "$p2" ] || die "两次密码不一致"
    export FLOP_KEY_PASSWORD="$p1"
  fi
  export MINER_SECRET
  MINER_SECRET="$(cat signer)"
  docker run --rm --network none \
    -e MINER_SECRET -e FLOP_KEY_PASSWORD \
    -v "$INSTALL_DIR:/work" \
    "$CLI" --offline keys import --type sr25519 --secret-env MINER_SECRET --out /work/miner.json --password-env FLOP_KEY_PASSWORD
  unset MINER_SECRET
  chmod 600 miner.json
  echo "miner address: $(jq -r .address miner-key.json)"
  echo "请立刻把 miner-key.json、signer 离线备份。不要发给任何人，包括 FLOP。"
}

check_limits_and_sponsor() {
  cd "$INSTALL_DIR"
  log "查询赞助限额 $LIMITS_URL"
  local limits status
  limits="$(curl -fsSL "$LIMITS_URL")" || die "读不到 $LIMITS_URL"
  status="$(printf '%s' "$limits" | jq -r '.sponsor.miner.status // "unknown"')"
  echo "$limits" | jq '{network, asOf, sponsor: .sponsor.miner}'
  if [ "$status" != "open" ]; then
    die "当前 sponsor.miner.status 是 ${status}，不是 open。不要循环重试 ./sponsor.sh。请稍后再跑本脚本，或先查看 $LIMITS_URL"
  fi
  if [ "$ASSUME_YES" != 1 ]; then
    [ -t 0 ] || die "非交互环境请加上 --yes，才会在限额为 open 时自动赞助"
    local ans
    read -r -p "限额为 open。现在执行 ./sponsor.sh 吗？输入 yes 继续：" ans
    [ "$ans" = "yes" ] || die "已取消赞助。确认后再运行本脚本"
  fi
  log "执行 ./sponsor.sh（官方会注册并锁定测试网质押；请马上进入启动步骤）"
  set +e
  ./sponsor.sh
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    # 409 表示已经赞助过；sponsor.sh 本身可能直接以非零退出，这里再提示
    log "sponsor.sh 退出码 $rc。如果输出里是 409，通常表示已经赞助过，可以继续；否则请根据官方说明处理（503 等一分钟，429 是额度满了）"
    return 0
  fi
}

prepare_env_and_start() {
  cd "$INSTALL_DIR"
  if [ -n "$(ls -A "$MODEL_DIR" 2>/dev/null)" ]; then
    log "模型目录已存在且非空，跳过下载：$MODEL_DIR"
  else
    log "下载模型 $MODEL_REPO@$MODEL_REV（文件较大，需要一些时间）"
    ./fetch-model.sh "$MODEL_REPO" "$MODEL_REV" "$MODEL_DIR"
  fi

  install -d -m 700 session-keys
  if [ ! -e session-keys/enclave.seed ]; then
    (umask 077; set -C; openssl rand -hex 32 > session-keys/enclave.seed)
    log "已生成 session-keys/enclave.seed（只生成一次，请备份，不要覆盖）"
  else
    log "已存在 enclave.seed，不覆盖"
  fi
  install -d -m 700 audit-keys
  if [ ! -e audit-keys/evidence.key ]; then
    (umask 077; set -C; openssl rand -hex 32 > audit-keys/evidence.key)
    log "已生成 audit-keys/evidence.key（只生成一次，请备份，不要覆盖）"
  else
    log "已存在 evidence.key，不覆盖"
  fi

  if [ ! -f miner.env ]; then
    cp miner.env.example miner.env
    chmod 600 miner.env
    local api token
    api="$(openssl rand -hex 32)"
    token="$(openssl rand -hex 32)"
    sed -i -e "s/^SESSION_PUBLIC_HOST=.*/SESSION_PUBLIC_HOST=$NAME/" \
      -e "s/^INFERENCE_API_KEY=.*/INFERENCE_API_KEY=$api/" \
      -e "s/^SESSION_AUTH_TOKEN=.*/SESSION_AUTH_TOKEN=$token/" miner.env
    log "已写入 miner.env 中的域名和随机 token"
  else
    log "已存在 miner.env，只更新 SESSION_PUBLIC_HOST，不改已有 token"
    if grep -q '^SESSION_PUBLIC_HOST=' miner.env; then
      sed -i -e "s/^SESSION_PUBLIC_HOST=.*/SESSION_PUBLIC_HOST=$NAME/" miner.env
    else
      echo "SESSION_PUBLIC_HOST=$NAME" >> miner.env
    fi
    chmod 600 miner.env
  fi

  local files=( -f docker-compose.miner.yml -f docker-compose.backend.yml )
  if [ "$USE_TUNNEL" = 0 ]; then
    files+=( -f docker-compose.tls.yml )
  else
    log "已省略 docker-compose.tls.yml"
  fi
  local C=( docker compose --env-file miner.env "${files[@]}" )

  log "写入 decode policy 并启动 Compose"
  ./decode-policy.sh miner.env
  "${C[@]}" pull
  "${C[@]}" up -d

  log "等待会话接口就绪（证书可能需要一两分钟）"
  local i code="000" url
  if [ "$USE_TUNNEL" = 0 ]; then
    url="https://$NAME/session/info"
  else
    url="http://127.0.0.1:8645/session/info"
  fi
  for i in $(seq 1 18); do
    code="$(curl -sk -o /dev/null -w '%{http_code}' "$url" || true)"
    if [ "$code" = "401" ]; then
      log "接口已响应 401，符合官方预期：$url"
      break
    fi
    log "当前 HTTP $code，10 秒后重试（$i/18）"
    sleep 10
  done
  if [ "$code" != "401" ]; then
    log "还没有看到 401（最后是 $code）。可稍后再执行：curl -s -o /dev/null -w '%{http_code}\\n' $url"
  fi

  log "检查 worker 是否已申报 GPU"
  "${C[@]}" logs worker 2>/dev/null | grep -F '[gpu]' || log "暂时没有 [gpu] declared 日志，可稍后执行：docker compose --env-file miner.env ${files[*]} logs worker | grep '\\[gpu\\]'"

  log "运行只读自检 sudo ./self-check.sh"
  local check_args=()
  if [ "$USE_TUNNEL" = 1 ]; then
    check_args+=( --no-tls )
  fi
  set +e
  ./self-check.sh "${check_args[@]}"
  set -e

  cat <<MSG

启动流程已跑完。请继续观察校准进度：https://testnet.flopscan.io/
保持矿工一直运行；未应答的校准任务会被罚。
自检通过不代表已经被网关收录或已接到付费任务。

当前仍是不计分测试网：测试 FLOP 无价值，空投积分只从之后公布的激活区块起算。

请保管好：miner-key.json、signer、密钥密码、session-keys/enclave.seed、audit-keys/evidence.key
不要把这些内容发给任何人。
MSG
}

install_base_packages
install_docker
install_nvidia_toolkit
check_gpu
open_http_ports
download_pack
create_account
check_limits_and_sponsor
prepare_env_and_start
