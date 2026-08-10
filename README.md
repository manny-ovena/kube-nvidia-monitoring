# k3s NVIDIA GPU Telemetry

Development-environment setup for collecting NVIDIA GPU metrics from Kubernetes
workloads with DCGM Exporter, Prometheus, and Grafana. This repository uses
k3s and containerd.

## Architecture

1. The NVIDIA device plugin advertises `nvidia.com/gpu` resources to k3s.
2. GPU workloads request those resources.
3. DCGM Exporter reads GPU and workload metrics and publishes a
   `ServiceMonitor`.
4. Prometheus discovers that `ServiceMonitor`; Grafana can visualize the
   resulting metrics.

## Prerequisites

This setup is tested on Ubuntu 26.04 LTS and supports Ubuntu-based development
hosts with:

- An NVIDIA GPU and a working host driver (`nvidia-smi` must succeed).
- Internet access, `sudo`, `curl`, and `apt`.

Driver installation and upgrades are deliberately outside the setup script:
they are host-specific and can require a reboot. Run the non-mutating
prerequisite check first:

```sh
./scripts/check-prerequisites.sh
```

## Install

Run the idempotent setup script:

```sh
./scripts/setup-k3s-gpu-telemetry.sh
```

It installs, the following:

- k3s
- NVIDIA Container Toolkit, using an APT keyring and `signed-by` repository entry
- Helm
- NVIDIA device plugin in the `nvidia-device-plugin` namespace
- DCGM Exporter in the `gpu-telemetry` namespace
- `kube-prometheus-stack` in the `prometheus` namespace
- NVIDIA's DCGM Exporter Grafana dashboard, provisioned automatically

Existing packages, services, Helm repositories, and Helm releases are skipped.
To reconcile existing Helm releases after changing a values file, run:

```sh
./scripts/setup-k3s-gpu-telemetry.sh --upgrade
```

## Configuration

`prometheus-values.yaml` exposes Prometheus through NodePort `30090`, Grafana
through k3s's LoadBalancer on port `3000`, and configures Prometheus to
discover ServiceMonitors from any Helm release.

`dcgm-exporter-values.yaml` explicitly enables the DCGM Exporter
ServiceMonitor and Kubernetes pod labels. Prometheus uses this resource instead
of a hand-written scrape configuration. GPU metrics for workloads such as
`llama-server` include `app="llama-server"`, allowing them to be filtered in
Grafana with selectors such as `DCGM_FI_DEV_GPU_UTIL{app="llama-server"}`.

`nvidia-device-plugin-values.yaml` disables the device-plugin chart's default
Node Feature Discovery affinity because this setup does not install Node
Feature Discovery and selects k3s's automatically detected `nvidia` runtime
class. The DCGM Exporter and `llama-server` chart use the same runtime class.

The setup script downloads NVIDIA's DCGM Exporter Dashboard (ID `12239`) and
creates a labeled ConfigMap in the `prometheus` namespace. The Grafana
sidecar provided by `kube-prometheus-stack` imports that ConfigMap
automatically. Its workload selector uses the exported pod name rather than
the DCGM Exporter's IP address.

The setup script uses these direct, official Helm charts:

| Release | Namespace | Chart |
| --- | --- | --- |
| `nvdp` | `nvidia-device-plugin` | `nvdp/nvidia-device-plugin` |
| `dcgm-exporter` | `gpu-telemetry` | `gpu-helm-charts/dcgm-exporter` |
| `prometheus` | `prometheus` | `prometheus-community/kube-prometheus-stack` |

## Download a Model

The `llama-server` chart mounts `/srv/ai-models` from the GPU node at
`/models`. Download the Llama 3.1 8B Q4_K_M GGUF model there:

```sh
sudo apt install python3.14-venv python3-pip -y
curl -LsSf https://hf.co/cli/install.sh | bash
sudo mkdir -p /srv/ai-models
sudo groupadd -f hf
sudo usermod -aG hf $USER
sudo chown -R :hf /srv/ai-models
sudo chmod -R 775 /srv/ai-models
newgrp hf

hf download hf://lmstudio-community/Meta-Llama-3.1-8B-Instruct-GGUF/Meta-Llama-3.1-8B-Instruct-Q4_K_M.gguf \
--local-dir "/srv/ai-models"
```

## Deploy Llama Server

After installing the telemetry stack and downloading the model, deploy the
repository's local `llama-server` chart:

```sh
helm upgrade --install llama-server ./charts/llama-server \
  --namespace llama --create-namespace \
  --wait

kubectl get pods,svc --namespace llama
```

The deployment requests one GPU and exposes its API on port `8080` through a
`LoadBalancer` service. It schedules by the requested `nvidia.com/gpu`
resource; use `nodeSelector` in the chart values only if your cluster provides
the corresponding node label. Re-run the same `helm upgrade --install` command
after changing the chart or its values.

The chart uses the CUDA-enabled server-only image
`ghcr.io/ggml-org/llama.cpp:server-cuda13`. Its entrypoint is `llama-server`,
so `args` should contain only server options such as `-m` and `--port`.
Because it requests the node's only GPU, the Deployment uses a `Recreate`
strategy when updating the server. It includes startup, readiness, and liveness
probes against `/health`.

## Operate Llama Server

Confirm the service is healthy and its model is loaded:

```sh
curl http://<node-ip>:8080/health
curl http://<node-ip>:8080/v1/models
```

Stream server logs while testing inference requests:

```sh
kubectl logs --namespace llama deployment/llama-server --follow
```

## Validate

```sh
kubectl get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.capacity.nvidia\\.com/gpu
kubectl get pods -n nvidia-device-plugin
kubectl get pods -n gpu-telemetry
kubectl get servicemonitors -n gpu-telemetry
kubectl get pods -n prometheus
kubectl get service -n prometheus prometheus-kube-prometheus-prometheus
```

Open Prometheus at `http://<node-ip>:30090`. In the Prometheus targets page,
the DCGM Exporter target should be `UP`. GPU workload metrics are produced only
after a pod requests `nvidia.com/gpu`.

## Access Grafana

Retrieve the generated admin password:

```sh
kubectl get secret -n prometheus prometheus-grafana \
  -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

Open [NVIDIA's DCGM Exporter Dashboard](http://localhost:3000/d/Oxed_c6Wz/nvidia-dcgm-exporter-dashboard)
after the sidecar has loaded it.

## Uninstall

```sh
helm uninstall llama-server -n llama
helm uninstall prometheus -n prometheus
helm uninstall dcgm-exporter -n gpu-telemetry
helm uninstall nvdp -n nvidia-device-plugin
```

These commands leave k3s, the NVIDIA Container Toolkit, and the host NVIDIA
driver installed.