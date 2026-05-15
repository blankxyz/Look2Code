#!/usr/bin/env bash
# WSL2 一键安装脚本：containerd + nerdctl + NVIDIA Container Toolkit
# 支持 Ubuntu 20.04 / 22.04 / 24.04 (WSL2)
# 用法: sudo bash wsl-containerd-nvidia-setup.sh [选项]
#   --skip-nvidia   跳过 NVIDIA 安装（无 GPU 时使用）
#   --mirror        使用国内镜像加速下载
#   --nerdctl-ver   指定 nerdctl 版本，默认 latest
#   --containerd-ver 指定 containerd 版本，默认 latest

set -euo pipefail

# ── 颜色输出 ─────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'
NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "\n${BLUE}══════ $* ══════${NC}"; }

# ── 默认参数 ─────────────────────────────────────────────────────────────────
SKIP_NVIDIA=false
USE_MIRROR=false
NERDCTL_VERSION=""
CONTAINERD_VERSION=""

# ── 解析参数 ─────────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-nvidia)       SKIP_NVIDIA=true ;;
    --mirror)            USE_MIRROR=true ;;
    --nerdctl-ver)       NERDCTL_VERSION="$2"; shift ;;
    --containerd-ver)    CONTAINERD_VERSION="$2"; shift ;;
    -h|--help)
      echo "用法: sudo bash $0 [--skip-nvidia] [--mirror] [--nerdctl-ver X.Y.Z] [--containerd-ver X.Y.Z]"
      exit 0 ;;
    *) log_error "未知参数: $1"; exit 1 ;;
  esac
  shift
done

# ── 前置检查 ─────────────────────────────────────────────────────────────────
check_root() {
  if [[ "$EUID" -ne 0 ]]; then
    log_error "请以 root 权限运行：sudo bash $0"
    exit 1
  fi
}

check_wsl() {
  if ! grep -qi microsoft /proc/version 2>/dev/null; then
    log_warn "未检测到 WSL 环境，继续安装但可能缺少 WSL 特有配置"
  else
    log_info "检测到 WSL 环境: $(grep -oP 'microsoft[^\s]+' /proc/version | head -1)"
  fi
}

check_distro() {
  if [[ ! -f /etc/os-release ]]; then
    log_error "无法检测发行版，仅支持 Ubuntu/Debian"
    exit 1
  fi
  . /etc/os-release
  if [[ "$ID" != "ubuntu" && "$ID" != "debian" ]]; then
    log_error "当前发行版 $ID 不受支持，仅支持 Ubuntu / Debian"
    exit 1
  fi
  DISTRO_ID="$ID"
  DISTRO_CODENAME="$VERSION_CODENAME"
  log_info "发行版: $PRETTY_NAME"
}

check_arch() {
  ARCH="$(uname -m)"
  case "$ARCH" in
    x86_64)  ARCH_SHORT="amd64" ;;
    aarch64) ARCH_SHORT="arm64" ;;
    *)       log_error "不支持的架构: $ARCH"; exit 1 ;;
  esac
  log_info "架构: $ARCH ($ARCH_SHORT)"
}

# ── 获取最新版本号 ─────────────────────────────────────────────────────────────
get_latest_github_release() {
  local repo="$1"
  curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" \
    | grep '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/' | head -1
}

resolve_versions() {
  log_step "解析版本号"

  if [[ -z "$CONTAINERD_VERSION" ]]; then
    log_info "查询 containerd 最新版本..."
    CONTAINERD_VERSION="$(get_latest_github_release containerd/containerd)"
  fi
  log_info "containerd 版本: $CONTAINERD_VERSION"

  if [[ -z "$NERDCTL_VERSION" ]]; then
    log_info "查询 nerdctl 最新版本..."
    NERDCTL_VERSION="$(get_latest_github_release containerd/nerdctl)"
  fi
  log_info "nerdctl 版本: $NERDCTL_VERSION"
}

# ── 镜像地址选择 ──────────────────────────────────────────────────────────────
github_url() {
  # $1 = owner/repo, $2 = 剩余路径（如 releases/download/...）
  if [[ "$USE_MIRROR" == true ]]; then
    echo "https://ghproxy.com/https://github.com/$1/$2"
  else
    echo "https://github.com/$1/$2"
  fi
}

# ── 系统依赖 ─────────────────────────────────────────────────────────────────
install_deps() {
  log_step "安装系统依赖"
  apt-get update -qq
  apt-get install -y --no-install-recommends \
    curl wget ca-certificates gnupg lsb-release \
    iptables iproute2 socat conntrack \
    apparmor apparmor-utils
  log_info "依赖安装完成"
}

# ── containerd ────────────────────────────────────────────────────────────────
install_containerd() {
  log_step "安装 containerd v${CONTAINERD_VERSION}"

  local TAR="containerd-${CONTAINERD_VERSION}-linux-${ARCH_SHORT}.tar.gz"
  local URL
  URL="$(github_url containerd/containerd "releases/download/v${CONTAINERD_VERSION}/${TAR}")"

  log_info "下载: $URL"
  curl -fsSL "$URL" -o "/tmp/${TAR}"
  tar -C /usr/local -xzf "/tmp/${TAR}"
  rm -f "/tmp/${TAR}"

  # systemd service
  local SVC_URL
  SVC_URL="$(github_url containerd/containerd "raw/main/containerd.service")"
  curl -fsSL "$SVC_URL" -o /etc/systemd/system/containerd.service

  systemctl daemon-reload
  systemctl enable --now containerd
  log_info "containerd 已启动"
}

configure_containerd() {
  log_step "生成 containerd 默认配置"
  mkdir -p /etc/containerd
  containerd config default > /etc/containerd/config.toml

  # 将 systemd cgroup driver 打开（WSL2 使用 systemd 时必要）
  sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

  if [[ "$USE_MIRROR" == true ]]; then
    log_info "配置镜像加速 (mirrors.aliyun.com)"
    # 在 [plugins."io.containerd.grpc.v1.cri".registry] 下插入 mirror
    cat >> /etc/containerd/config.toml <<'MIRROR_EOF'

[plugins."io.containerd.grpc.v1.cri".registry.mirrors]
  [plugins."io.containerd.grpc.v1.cri".registry.mirrors."docker.io"]
    endpoint = ["https://registry.cn-hangzhou.aliyuncs.com"]
MIRROR_EOF
  fi

  systemctl restart containerd
  log_info "containerd 配置完成并已重启"
}

# ── CNI Plugins ───────────────────────────────────────────────────────────────
install_cni_plugins() {
  log_step "安装 CNI 插件"
  local CNI_VERSION
  CNI_VERSION="$(get_latest_github_release containernetworking/plugins)"
  local TAR="cni-plugins-linux-${ARCH_SHORT}-v${CNI_VERSION}.tgz"
  local URL
  URL="$(github_url containernetworking/plugins "releases/download/v${CNI_VERSION}/${TAR}")"

  log_info "CNI 版本: $CNI_VERSION"
  log_info "下载: $URL"
  mkdir -p /opt/cni/bin
  curl -fsSL "$URL" | tar -C /opt/cni/bin -xz
  log_info "CNI 插件安装完成: /opt/cni/bin"
}

# ── nerdctl (full bundle) ─────────────────────────────────────────────────────
install_nerdctl() {
  log_step "安装 nerdctl v${NERDCTL_VERSION} (full bundle 含 BuildKit)"

  # full bundle 已包含 CNI plugins 和 BuildKit，使用 full 版
  local TAR="nerdctl-full-${NERDCTL_VERSION}-linux-${ARCH_SHORT}.tar.gz"
  local URL
  URL="$(github_url containerd/nerdctl "releases/download/v${NERDCTL_VERSION}/${TAR}")"

  log_info "下载: $URL"
  curl -fsSL "$URL" -o "/tmp/${TAR}"
  tar -C /usr/local -xzf "/tmp/${TAR}"
  rm -f "/tmp/${TAR}"

  # 启动 BuildKit (nerdctl build 需要)
  systemctl enable --now buildkit || true
  log_info "nerdctl & BuildKit 安装完成"
}

# ── NVIDIA Container Toolkit ──────────────────────────────────────────────────
install_nvidia() {
  log_step "安装 NVIDIA Container Toolkit"

  # 检查 Windows 侧 NVIDIA 驱动是否已暴露到 WSL
  if ! command -v nvidia-smi &>/dev/null; then
    log_warn "未找到 nvidia-smi，请先在 Windows 安装支持 WSL2 的 NVIDIA 驱动"
    log_warn "驱动下载: https://www.nvidia.com/download/index.aspx"
    log_warn "继续安装 NVIDIA Container Toolkit，但 GPU 访问可能失败"
  else
    log_info "检测到 GPU:"
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null || true
  fi

  # 添加 NVIDIA 官方 apt 仓库
  local KEYRING_URL="https://nvidia.github.io/libnvidia-container/gpgkey"
  local LIST_URL="https://nvidia.github.io/libnvidia-container/stable/deb/\${ARCH}"

  curl -fsSL "$KEYRING_URL" | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -fsSL "https://nvidia.github.io/libnvidia-container/stable/deb/${ARCH_SHORT}/nvidia-container-toolkit.list" \
    | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
    > /etc/apt/sources.list.d/nvidia-container-toolkit.list

  apt-get update -qq
  apt-get install -y nvidia-container-toolkit

  # 配置 containerd 使用 NVIDIA runtime
  nvidia-ctk runtime configure --runtime=containerd
  # 将默认 runtime 设置为 nvidia（可选，若只想按需使用可注释掉）
  # nvidia-ctk config --set nvidia-container-cli.no-cgroups=true --in-place

  systemctl restart containerd
  log_info "NVIDIA Container Toolkit 配置完成"
}

# ── WSL2 网络修复 ─────────────────────────────────────────────────────────────
fix_wsl_network() {
  log_step "WSL2 网络兼容性配置"

  # iptables 切换到 legacy 模式（WSL2 兼容性）
  if command -v update-alternatives &>/dev/null; then
    update-alternatives --set iptables /usr/sbin/iptables-legacy 2>/dev/null || true
    update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy 2>/dev/null || true
    log_info "iptables 已切换到 legacy 模式"
  fi

  # 确保 /etc/wsl.conf 开启 systemd（WSL2 >= 0.67.6）
  if [[ ! -f /etc/wsl.conf ]] || ! grep -q '\[boot\]' /etc/wsl.conf; then
    log_info "写入 /etc/wsl.conf 开启 systemd..."
    cat >> /etc/wsl.conf <<'WSL_EOF'

[boot]
systemd=true
WSL_EOF
    log_warn "已启用 systemd，需重启 WSL 生效：在 PowerShell 中执行 'wsl --shutdown'"
  fi
}

# ── 验证安装 ─────────────────────────────────────────────────────────────────
verify_install() {
  log_step "验证安装结果"
  local ok=true

  check_cmd() {
    if command -v "$1" &>/dev/null; then
      log_info "✔ $1 $(\"$1\" --version 2>&1 | head -1)"
    else
      log_error "✘ $1 未找到"
      ok=false
    fi
  }

  check_cmd containerd
  check_cmd nerdctl
  check_cmd buildkitd
  check_cmd cni-bridge 2>/dev/null || log_warn "cni-bridge 不在 PATH，位于 /opt/cni/bin/"

  if [[ "$SKIP_NVIDIA" == false ]] && command -v nvidia-ctk &>/dev/null; then
    log_info "✔ nvidia-ctk $(nvidia-ctk --version 2>&1 | head -1)"
  fi

  if systemctl is-active --quiet containerd; then
    log_info "✔ containerd 服务运行中"
  else
    log_error "✘ containerd 服务未运行"
    ok=false
  fi

  [[ "$ok" == true ]] && log_info "所有组件安装验证通过" || log_warn "部分组件存在问题，请检查上方错误信息"
}

# ── 打印使用说明 ──────────────────────────────────────────────────────────────
print_usage() {
  echo ""
  echo -e "${GREEN}══════ 安装完成！常用命令参考 ══════${NC}"
  echo ""
  echo "  # 拉取镜像"
  echo "  sudo nerdctl pull ubuntu:22.04"
  echo ""
  echo "  # 运行容器"
  echo "  sudo nerdctl run --rm -it ubuntu:22.04 bash"
  echo ""
  if [[ "$SKIP_NVIDIA" == false ]]; then
    echo "  # 使用 GPU 运行容器"
    echo "  sudo nerdctl run --rm --gpus all nvidia/cuda:12.3.0-base-ubuntu22.04 nvidia-smi"
    echo ""
  fi
  echo "  # 构建镜像"
  echo "  sudo nerdctl build -t my-image:latest ."
  echo ""
  echo "  # 列出容器"
  echo "  sudo nerdctl ps -a"
  echo ""
  echo -e "${YELLOW}注意: 如果 WSL 首次启用 systemd，需在 PowerShell 中执行:${NC}"
  echo "  wsl --shutdown"
  echo "  然后重新打开 WSL 终端"
  echo ""
}

# ── 主流程 ───────────────────────────────────────────────────────────────────
main() {
  echo -e "${BLUE}"
  echo "╔═══════════════════════════════════════════════════╗"
  echo "║  WSL2 containerd + nerdctl + NVIDIA 一键安装脚本  ║"
  echo "╚═══════════════════════════════════════════════════╝"
  echo -e "${NC}"

  check_root
  check_wsl
  check_distro
  check_arch
  resolve_versions

  install_deps
  install_containerd
  configure_containerd
  install_cni_plugins
  install_nerdctl
  fix_wsl_network

  if [[ "$SKIP_NVIDIA" == false ]]; then
    install_nvidia
  else
    log_info "已跳过 NVIDIA 安装（--skip-nvidia）"
  fi

  verify_install
  print_usage
}

main "$@"
