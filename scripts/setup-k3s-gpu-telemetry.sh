#!/usr/bin/env bash
set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPOSITORY_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly K3S_KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
readonly TOOLKIT_KEYRING="/etc/apt/keyrings/nvidia-container-toolkit-keyring.gpg"
readonly TOOLKIT_LIST="/etc/apt/sources.list.d/nvidia-container-toolkit.list"
readonly DCGM_DASHBOARD_URL="https://grafana.com/api/dashboards/12239/revisions/latest/download"
readonly DCGM_DASHBOARD_CONFIGMAP="nvidia-dcgm-exporter-dashboard"
readonly HELM_TIMEOUT="10m"

upgrade_releases=false
if (($# > 0)); then
  # Normal runs preserve healthy releases; --upgrade intentionally reconciles
  # them with the repository's current values files.
  if [[ $1 == "--upgrade" ]]; then
    upgrade_releases=true
  else
    printf 'Usage: %s [--upgrade]\n' "$0" >&2
    exit 2
  fi
fi

log() {
  printf '\n==> %s\n' "$1"
}

skip() {
  printf 'SKIP: %s\n' "$1"
}

kubectl_cmd() {
  kubectl "$@"
}

helm_cmd() {
  helm "$@"
}

wait_for_k3s_api() {
  # systemd can report k3s active before its Kubernetes API is responsive.
  log "waiting for k3s API"
  until sudo k3s kubectl get nodes >/dev/null 2>&1; do
    sleep 2
  done
}

helm_release_is_deployed() {
  local release=$1
  local namespace=$2

  [[ $(helm_cmd status "$release" --namespace "$namespace" 2>/dev/null |
    awk '/^STATUS:/{print $2}') == "deployed" ]]
}

ensure_k3s() {
  if systemctl is-active --quiet k3s; then
    skip "k3s is active"
  else
    log "installing k3s"
    curl -sfL https://get.k3s.io | sudo sh -
  fi

  wait_for_k3s_api
}

ensure_kubeconfig() {
  local target_user=${SUDO_USER:-$USER}
  local target_home
  local target_kubeconfig

  target_home="$(getent passwd "$target_user" | cut -d: -f6)"
  target_kubeconfig="$target_home/.kube/config"

  if [[ -f $target_kubeconfig ]]; then
    # Do not overwrite a user's existing kubectl configuration.
    skip "kubeconfig already exists at $target_kubeconfig"
    return
  fi

  log "creating kubeconfig at $target_kubeconfig"
  sudo install -d -m 0755 -o "$target_user" -g "$target_user" "$target_home/.kube"
  sudo install -m 0600 -o "$target_user" -g "$target_user" "$K3S_KUBECONFIG" "$target_kubeconfig"
}

ensure_toolkit() {
  local repository_added=false

  if [[ -f $TOOLKIT_KEYRING && -f $TOOLKIT_LIST ]] &&
    grep -Fq "signed-by=$TOOLKIT_KEYRING" "$TOOLKIT_LIST"; then
    skip "NVIDIA Container Toolkit APT repository is configured"
  else
    log "configuring NVIDIA Container Toolkit APT repository"
    # A dedicated keyring keeps this third-party signing key scoped to NVIDIA's
    # repository instead of trusting it globally through apt-key.
    sudo install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey |
      sudo gpg --dearmor --yes -o "$TOOLKIT_KEYRING"
    sudo chmod a+r "$TOOLKIT_KEYRING"
    curl --fail --location --silent --show-error \
      https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list |
      sed "s#deb https://#deb [signed-by=$TOOLKIT_KEYRING] https://#g" |
      sudo tee "$TOOLKIT_LIST" >/dev/null
    repository_added=true
  fi

  if dpkg-query -W -f='${Status}' nvidia-container-toolkit 2>/dev/null |
    grep -Fq 'install ok installed'; then
    skip "nvidia-container-toolkit is installed"
  else
    log "installing NVIDIA Container Toolkit"
    sudo apt-get update
    sudo apt-get install -y nvidia-container-toolkit
    sudo systemctl restart k3s
    # k3s detects NVIDIA runtime support during startup.
    wait_for_k3s_api
  fi

  if [[ $repository_added == true ]]; then
    log "NVIDIA Container Toolkit repository configured"
  fi
}

ensure_helm() {
  if command -v helm >/dev/null 2>&1; then
    skip "Helm is installed"
    return
  fi

  log "installing Helm"
  local installer
  installer="$(mktemp)"
  trap 'rm -f "$installer"' RETURN
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 -o "$installer"
  chmod 0700 "$installer"
  "$installer"
  rm -f "$installer"
  trap - RETURN
}

ensure_helm_repo() {
  local name=$1
  local url=$2

  if helm_cmd repo list | awk 'NR > 1 {print $1}' | grep -Fxq "$name"; then
    skip "Helm repository $name is configured"
  else
    log "adding Helm repository $name"
    helm_cmd repo add "$name" "$url"
  fi
}

install_release() {
  local release=$1
  local namespace=$2
  local chart=$3
  local values_file=$4

  # A failed release must be reconciled even during a normal run; treating any
  # existing release as healthy would leave broken installations untouched.
  if helm_release_is_deployed "$release" && [[ $upgrade_releases == false ]]; then
    skip "Helm release $release in namespace $namespace exists"
    return
  fi

  log "installing or upgrading $release"
  local -a helm_args=(
    upgrade --install "$release" "$chart"
    --namespace "$namespace"
    --create-namespace
    --wait
    --timeout "$HELM_TIMEOUT"
  )
  if [[ -n $values_file ]]; then
    helm_args+=(--values "$values_file")
  fi
  helm_cmd "${helm_args[@]}"
}

install_dcgm_dashboard() {
  log "installing NVIDIA DCGM Exporter Grafana dashboard"
  local dashboard_file
  dashboard_file="$(mktemp)"
  trap 'rm -f "$dashboard_file"' RETURN

  curl --fail --location --silent --show-error "$DCGM_DASHBOARD_URL" \
    --output "$dashboard_file"
  # The upstream dashboard declares an import-time datasource variable. The
  # Grafana sidecar imports ConfigMaps directly, so bind it to this stack's
  # provisioned datasource before creating the ConfigMap.
  sed -i 's/${DS_PROMETHEUS}/prometheus/g' "$dashboard_file"
  # DCGM exposes workload attribution through exported_pod. Selecting by it is
  # more useful than selecting the exporter instance IP on multi-workload nodes.
  sed -i \
    -e 's/"name": "instance"/"name": "pod"/g' \
    -e 's/label_values(DCGM_FI_DEV_GPU_TEMP, instance)/label_values(DCGM_FI_DEV_GPU_TEMP, exported_pod)/g' \
    -e 's/instance=~\\"${instance}\\"/exported_pod=~\\"${pod}\\"/g' \
    "$dashboard_file"

  kubectl_cmd create configmap "$DCGM_DASHBOARD_CONFIGMAP" \
    --namespace prometheus \
    --from-file=dcgm-exporter-dashboard.json="$dashboard_file" \
    --dry-run=client \
    --output yaml |
    kubectl_cmd apply --filename -
  kubectl_cmd label configmap "$DCGM_DASHBOARD_CONFIGMAP" \
    --namespace prometheus \
    --overwrite \
    grafana_dashboard=1

  rm -f "$dashboard_file"
  trap - RETURN
}

validate_installation() {
  log "validating GPU telemetry resources"
  kubectl_cmd get runtimeclass nvidia >/dev/null
  kubectl_cmd get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.capacity.nvidia\\.com/gpu

  local allocatable_gpus
  # Capacity can be present while the device plugin is unhealthy; scheduling
  # requires the allocatable extended resource instead.
  allocatable_gpus="$(kubectl_cmd get nodes \
    -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}')"
  if ! grep -Eq '^[1-9][0-9]*$' <<<"$allocatable_gpus"; then
    printf 'No node advertises an allocatable nvidia.com/gpu resource.\n' >&2
    exit 1
  fi
  printf 'PASS: NVIDIA GPU resource is allocatable\n'

  kubectl_cmd get pods --namespace nvidia-device-plugin
  kubectl_cmd get pods --namespace gpu-telemetry
  kubectl_cmd get servicemonitors --namespace gpu-telemetry
  kubectl_cmd get pods --namespace prometheus
  kubectl_cmd get configmap --namespace prometheus "$DCGM_DASHBOARD_CONFIGMAP"

  local node_port
  node_port="$(kubectl_cmd get service --namespace prometheus prometheus-kube-prometheus-prometheus \
    -o jsonpath='{.spec.ports[0].nodePort}')"
  if [[ $node_port != "30090" ]]; then
    printf 'Prometheus NodePort is %s; expected 30090\n' "$node_port" >&2
    exit 1
  fi
  printf 'PASS: Prometheus is exposed through NodePort %s\n' "$node_port"

  local grafana_service_type
  grafana_service_type="$(kubectl_cmd get service --namespace prometheus prometheus-grafana \
    -o jsonpath='{.spec.type}')"
  local grafana_port
  grafana_port="$(kubectl_cmd get service --namespace prometheus prometheus-grafana \
    -o jsonpath='{.spec.ports[0].port}')"
  if [[ $grafana_service_type != "LoadBalancer" || $grafana_port != "3000" ]]; then
    printf 'Grafana service is %s on port %s; expected LoadBalancer on port 3000\n' \
      "$grafana_service_type" "$grafana_port" >&2
    exit 1
  fi
  printf 'PASS: Grafana is exposed through LoadBalancer port %s\n' "$grafana_port"
}

main() {
  "$SCRIPT_DIR/check-prerequisites.sh"
  ensure_k3s
  ensure_kubeconfig
  ensure_toolkit
  ensure_helm

  ensure_helm_repo nvdp https://nvidia.github.io/k8s-device-plugin
  ensure_helm_repo gpu-helm-charts https://nvidia.github.io/dcgm-exporter/helm-charts
  ensure_helm_repo prometheus-community https://prometheus-community.github.io/helm-charts
  if [[ $upgrade_releases == true ]]; then
    log "updating Helm repository indexes"
    helm_cmd repo update
  fi

  install_release nvdp nvidia-device-plugin nvdp/nvidia-device-plugin \
    "$REPOSITORY_ROOT/nvidia-device-plugin-values.yaml"
  install_release prometheus prometheus prometheus-community/kube-prometheus-stack \
    "$REPOSITORY_ROOT/prometheus-values.yaml"
  install_release dcgm-exporter gpu-telemetry gpu-helm-charts/dcgm-exporter \
    "$REPOSITORY_ROOT/dcgm-exporter-values.yaml"
  install_dcgm_dashboard
  validate_installation
}

main
