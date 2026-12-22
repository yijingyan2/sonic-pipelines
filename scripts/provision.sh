#!/bin/bash

set -exo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

apt-get -y purge --auto-remove needrestart || true
apt-mark hold needrestart || true
 
mkdir -p /etc/needrestart/conf.d
cat > /etc/needrestart/conf.d/99-no-prompt.conf <<'EOF'
$nrconf{restart} = 'a';
$nrconf{kernelhints} = 0;
$nrconf{ucodehints} = 0;
EOF

ARCH=$1
DEFAULT_ARCH=$(dpkg --print-architecture)
[ -z "$ARCH" ] && [ -f /etc/docker-arch ] && ARCH=$(cat /etc/docker-arch)
[ -z "$ARCH" ] && ARCH=$DEFAULT_ARCH

apt-get update
apt-get -y purge needrestart || true
NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" -y dist-upgrade
apt-get install -y ca-certificates curl gnupg lsb-release

apt-get update
apt-get install -y acl

# install git lfs
curl -s https://packagecloud.io/install/repositories/github/git-lfs/script.deb.sh | bash
apt-get update
apt-get install -y git-lfs

if [ "$ARCH" == "armhf" ] && [ "$ARCH" != "$DEFAULT_ARCH" ]; then
  dpkg --add-architecture armhf
fi
 
mkdir -p /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg --batch --yes
echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list

apt-get update
apt-get install -y docker-ce:$ARCH docker-ce-cli:$ARCH containerd.io:$ARCH docker-compose-plugin:$ARCH

# Customize for armhf
if [ "$ARCH" == "armhf" ] && [ "$ARCH" != "$DEFAULT_ARCH" ]; then
  # Configure docker service
  mkdir -p /etc/systemd/system/docker.service.d
  echo "[Service]" > /etc/systemd/system/docker.service.d/override.conf
  echo "ExecStart=" >> /etc/systemd/system/docker.service.d/override.conf
  echo "ExecStart=/usr/bin/setarch linux32 -B /usr/bin/dockerd -H unix:// --storage-driver overlay2 --data-root /data/docker --ipv6 --fixed-cidr-v6=2603:10a0:100:830::0/64 --experimental" >> /etc/systemd/system/docker.service.d/override.conf

  # Configure container service
  mkdir -p /etc/systemd/system/containerd.service.d
  echo "[Service]" > /etc/systemd/system/containerd.service.d/override.conf
  echo "ExecStart=" >> /etc/systemd/system/containerd.service.d/override.conf
  echo "ExecStart=/usr/bin/setarch linux32 -B /usr/bin/containerd" >> /etc/systemd/system/containerd.service.d/override.conf

  # reload docker container service
  systemctl daemon-reload
  service docker restart
  service containerd restart

  # Verify docker armhf is ready
  machine=$(docker run --rm publicmirror.azurecr.io/debian:bookworm uname -m)
  if [ "$machine" != "armv7l" ] && [ "$machine" != "armv8l" ]; then
    echo "The machine=$machine is not correct, provision failed" 1>&2
    exit 1
  fi
else
  systemctl stop docker
  sed -i 's/^ExecStart=.*$/& --data-root \/data\/docker/' /lib/systemd/system/docker.service
  systemctl daemon-reload
  systemctl start docker
fi
usermod -a -G docker azureuser || true
cat /etc/passwd /etc/group || true

# Install build tools (and waiting docker ready)
apt-get install -y build-essential nfs-common python3-setuptools python-is-python3

# Keep security-sensitive runtimes and tool caches patched on amd64 agents.
if [ "$ARCH" == "amd64" ]; then
  apt-get install -y --only-upgrade libbrotli1

  # Configure Microsoft's package repository and upgrade the installed PowerShell package.
  if ! dpkg-query -W -f='${Status}' packages-microsoft-prod 2>/dev/null | grep -q 'install ok installed'; then
    curl -fL "https://packages.microsoft.com/config/ubuntu/$(lsb_release -rs)/packages-microsoft-prod.deb" \
      -o /tmp/packages-microsoft-prod.deb
    dpkg -i /tmp/packages-microsoft-prod.deb
    rm -f /tmp/packages-microsoft-prod.deb
  fi
  apt-get update
  apt-mark unhold powershell >/dev/null 2>&1 || true
  apt-get install -y --only-upgrade powershell
  pwsh -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'

  # Replace obsolete Node.js tool-cache versions rather than leaving vulnerable binaries in place.
  rm -rf /opt/hostedtoolcache/node/20.* /opt/hostedtoolcache/node/22.21.1 /opt/hostedtoolcache/node/24.12.0
  for node_version in 22.24.0 24.24.0; do
    node_dir="/opt/hostedtoolcache/node/${node_version}/x64"
    node_archive="/tmp/node-v${node_version}-linux-x64.tar.xz"
    curl -fL "https://nodejs.org/dist/v${node_version}/node-v${node_version}-linux-x64.tar.xz" -o "$node_archive"
    mkdir -p "$node_dir"
    tar -xJf "$node_archive" --strip-components=1 -C "$node_dir"
    rm -f "$node_archive"
  done

  # Remove unsupported .NET 8/9 installations and install the current .NET 10 SDK/runtime.
  rm -rf /usr/share/dotnet/sdk/8.0.* /usr/share/dotnet/sdk/9.0.* \
         /usr/share/dotnet/shared/Microsoft.NETCore.App/8.0.* \
         /usr/share/dotnet/shared/Microsoft.NETCore.App/9.0.* \
         /usr/share/dotnet/shared/Microsoft.AspNetCore.App/8.0.* \
         /usr/share/dotnet/shared/Microsoft.AspNetCore.App/9.0.*
  curl -fL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  bash /tmp/dotnet-install.sh --channel 10.0 --install-dir /usr/share/dotnet
  rm -f /tmp/dotnet-install.sh
  ln -sfn /usr/share/dotnet/dotnet /usr/bin/dotnet

  # dotnet-install.sh installs beside older runtimes, so remove stale .NET 10 runtimes left by the base image.
  min_dotnet_runtime=10.0.16
  dotnet_runtime=$(/usr/share/dotnet/dotnet --list-runtimes \
    | awk '$1 == "Microsoft.NETCore.App" && $2 ~ /^10\.0\.[0-9]+$/ { print $2 }' | sort -V | tail -n 1)
  if [ -z "$dotnet_runtime" ] || \
     [ "$(printf '%s\n' "$min_dotnet_runtime" "$dotnet_runtime" | sort -V | head -n 1)" != "$min_dotnet_runtime" ]; then
    echo "ERROR: .NET runtime ${dotnet_runtime:-none} is older than $min_dotnet_runtime" >&2
    exit 1
  fi
  for framework in Microsoft.NETCore.App Microsoft.AspNetCore.App; do
    framework_dir="/usr/share/dotnet/shared/$framework"
    if [ ! -d "$framework_dir/$dotnet_runtime" ]; then
      echo "ERROR: $framework $dotnet_runtime is not installed" >&2
      exit 1
    fi
    for runtime_dir in "$framework_dir"/10.0.*; do
      if [ "$runtime_dir" = "$framework_dir/$dotnet_runtime" ]; then
        continue
      fi
      if dpkg-query -S "$runtime_dir" >/dev/null 2>&1; then
        echo "ERROR: $runtime_dir is owned by a package; remove it with apt instead" >&2
        exit 1
      fi
      rm -rf -- "$runtime_dir"
    done
  done

  /usr/share/dotnet/dotnet --list-sdks
  /usr/share/dotnet/dotnet --list-runtimes
fi

# Install uv (system-wide) and use it to install Python packages without pip
curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh
uv pip install --system jinja2 j2cli markupsafe

# Validate dependencies using the agent account and its sudo environment.
if ! sudo -u azureuser -- bash -e <<'EOF'
for tool in docker git-lfs make python3; do
  if ! command -v "$tool" >/dev/null; then
    echo "ERROR: Missing agent dependency: $tool" >&2
    exit 1
  fi
done

sudo -n uv --version
EOF
then
  echo "ERROR: Agent dependency validation failed" >&2
  exit 1
fi

if [ -f /var/run/reboot-required ]; then
  echo "WARNING: A reboot is required; automatic reboot skipped during provisioning."
fi
