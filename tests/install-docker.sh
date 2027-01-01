#!/usr/bin/env bash
# Docker like on a new server, for a test machine of GitHub: takes away the one that is there, with all its data.
#   install-docker.sh <version of Docker>
set -euo pipefail

[ "${GITHUB_ACTIONS:-}" = true ] # nowhere else
version=$1
containerd="" # the newest, or the one that belongs to it
case $version in 29.3.1) compose=5.1.1 containerd="=2.2.2-1~ubuntu.24.04~noble" ;; 29.5.2) compose=5.1.4 ;; 29.10.1) compose=5.8.1 ;; esac
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo tee /etc/apt/keyrings/docker.asc > /dev/null
echo "1500c1f56fa9e26b9b8f42452a553675796ade0807cdce11975eb98170b3a570  /etc/apt/keyrings/docker.asc" | sha256sum -c -
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" |
  sudo tee /etc/apt/sources.list.d/docker.list
sudo systemctl stop docker.socket docker containerd
sudo rm -rf /var/lib/docker /var/lib/containerd # with old data Docker keeps the older image store
sudo apt-get update -q
sudo apt-get install -y -q --allow-downgrades "docker-ce=5:$version-1~ubuntu.24.04~noble" \
  "docker-ce-cli=5:$version-1~ubuntu.24.04~noble" "docker-compose-plugin=$compose-1~ubuntu.24.04~noble" docker-buildx-plugin "containerd.io$containerd"
sudo systemctl restart containerd docker
[ "$(sudo docker version -f '{{.Server.Version}} {{.Client.Version}}')" = "$version $version" ]
[ "$(sudo docker compose version --short)" = "$compose" ]
sudo docker info -f '{{.DriverStatus}}' | grep io.containerd.snapshotter
