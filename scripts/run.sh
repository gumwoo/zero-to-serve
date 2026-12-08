#!/bin/bash
set -e
if ! command -v kubectl >/dev/null; then
  apt-get update -qq >/dev/null && apt-get install -y -qq curl git ca-certificates procps >/dev/null
  curl -sSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/v1.34.1/bin/linux/amd64/kubectl" && chmod +x /usr/local/bin/kubectl
fi
export KUBECONFIG=/work/kubeconfig PLATFORM=kubernetes BIN_DIR=/usr/local/bin PATH=/usr/local/bin:$PATH
cd /work
bash "$@"
