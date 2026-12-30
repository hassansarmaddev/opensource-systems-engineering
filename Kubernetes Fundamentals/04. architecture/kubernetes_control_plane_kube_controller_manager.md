# Kubernetes Control Plane (`k8s-cp`): `kube-controller-manager`

A filesystem-first technical reference for **`kube-controller-manager`** on your control-plane node (`k8s-cp`), covering where it lives, how its manifest wires into PKI and `kube-apiserver`, the reconciliation loops running inside it, live inspection commands, and a troubleshooting runbook.

---

## 0. Quick Summary & Exam Cheat Sheet

### The One-Sentence Core

`kube-controller-manager` is a single static-pod binary bundling ~30+ infinite reconciliation loops that watch `kube-apiserver` (never `etcd` directly) and continuously drive the cluster's actual state toward desired state.

### Pointers to Keep in Your Head

1. **Where it lives**
   * Static Pod manifest: `/etc/kubernetes/manifests/kube-controller-manager.yaml`
   * Runs with `hostNetwork: true` → shares the node's network namespace
   * Host volume mounts: `/etc/kubernetes/pki` and `/etc/kubernetes/controller-manager.conf`
   * Logs: `/var/log/pods/kube-system_kube-controller-manager-k8s-cp_*/kube-controller-manager/0.log`

2. **Port to memorize**
   * **`10257`** = HTTPS health/metrics endpoint (`--secure-port=10257`, `--bind-address=127.0.0.1`)

3. **The golden rule**
   * Client of `kube-apiserver` (`system:kube-controller-manager` in `/etc/kubernetes/controller-manager.conf`).
   * Never touches `etcd` directly.

4. **The reconciliation loop**
   * **Observe** (Watch via API server) → **Compare** (`status` vs `spec`) → **Act** (create/update/delete via API server).

5. **PKI signing keys (exam favorite!)**
   * Holds the cluster CA private key (`--cluster-signing-key-file=/etc/kubernetes/pki/ca.key`) to sign `kubelet` CSRs during `kubeadm join` & rotation.
   * Holds `--service-account-private-key-file=/etc/kubernetes/pki/sa.key` to sign ServiceAccount JWT tokens (`kube-apiserver` holds `sa.pub` to verify).
   * Injects `--root-ca-file=/etc/kubernetes/pki/ca.crt` into every namespace as `kube-root-ca.crt`.

6. **Security flag to know**
   * `--use-service-account-credentials=true` → each controller gets its own least-privilege `ServiceAccount` instead of one monolithic identity.

7. **Key controllers inside the binary**
   * **Node:** marks nodes `NotReady` (~40s) and evicts Pods (default `5m` `pod-eviction-timeout`).
   * **Deployment / ReplicaSet:** rolls out `ReplicaSet`s and maintains `spec.replicas`.
   * **EndpointSlice / Endpoints:** maps `Service` selectors → Pod IPs for `kube-proxy`.
   * **CSR Signing / SA Token:** signs node certs (`ca.key`) and JWT tokens (`sa.key`).
   * **Job / CronJob / Namespace / GC:** batch runs and orphaned child cleanup.

8. **Leader election (HA)**
   * `--leader-elect=true` → only **one** active instance reconciles via the `Lease` object `kube-controller-manager` in `kube-system`.

9. **Troubleshooting reflexes**
   * Deployments/ReplicaSets not spawning Pods → check `curl -k https://127.0.0.1:10257/readyz`, check the `Lease`, check `crictl logs`.
   * `kubeadm join` stuck on TLS bootstrapping → check `kubectl get csr` and `ca.key` mount.
   * SA token errors → verify `sa.key` here matches `sa.pub` on `kube-apiserver`.

10. **Self-healing manifest rule**
    * Editing `/etc/kubernetes/manifests/kube-controller-manager.yaml` triggers `kubelet` to auto-recreate the pod in ~30–60s.

### The Exam-Critical Nuggets (if you only remember 5 things)

1. **Port `10257`** (HTTPS health/metrics on localhost)
2. **Holds `ca.key` (signs CSRs) and `sa.key` (signs SA tokens)**
3. **Every controller runs: Observe → Compare → Act through `kube-apiserver` only**
4. **HA uses `--leader-elect=true` with a `Lease` in `kube-system`**
5. **Node eviction timeout is `5m`; `NotReady` transition is `40s`**

*That's the crux — everything below is detailed elaboration on these ten points.*

---

## 1. Where `kube-controller-manager` Lives on `k8s-cp`

In a `kubeadm`-bootstrapped cluster, `kube-controller-manager` runs as a **Static Pod** managed directly by the control-plane `kubelet`.

- **Static Pod Manifest:** `/etc/kubernetes/manifests/kube-controller-manager.yaml`
- **Container Runtime Image:** `registry.k8s.io/kube-controller-manager:v1.x.x` (running inside `containerd`)
- **Network Mode (`hostNetwork: true`):** Shares `k8s-cp`'s Linux network namespace directly.
- **Listen Port:** Binds HTTPS on **TCP Port `10257`** (`--secure-port=10257`) for health checks (`/healthz`) and Prometheus metrics (`/metrics`).
- **Host Volume Mounts:** Mounts `/etc/kubernetes/pki` and `/etc/kubernetes/controller-manager.conf` from `k8s-cp`.
- **Logs Location:** `/var/log/pods/kube-system_kube-controller-manager-k8s-cp_*/kube-controller-manager/0.log`

**Key mental model:** `kube-controller-manager` is a **single binary that bundles ~30+ independent reconciliation loops ("controllers")**. Like `kube-scheduler`, it is a **client** of `kube-apiserver` and never touches `etcd` directly.

---

## 2. Inside `/etc/kubernetes/manifests/kube-controller-manager.yaml`: Flag & File Wiring

When you inspect `/etc/kubernetes/manifests/kube-controller-manager.yaml`, look at `spec.containers.command`:

### A. Identity & Secure Endpoint (Port `10257`)
- `--secure-port=10257`  
  Binds the controller manager's own HTTPS health/metrics endpoint to port `10257`.
- `--bind-address=127.0.0.1`  
  Listens only on localhost.
- `--authentication-kubeconfig=/etc/kubernetes/controller-manager.conf`  
- `--authorization-kubeconfig=/etc/kubernetes/controller-manager.conf`  
  Delegates authN/authZ of callers hitting port `10257` to `kube-apiserver`.

### B. Connecting to `kube-apiserver`
- `--kubeconfig=/etc/kubernetes/controller-manager.conf`  
  The kubeconfig pointing to `https://127.0.0.1:6443` with client certificate identity `system:kube-controller-manager`.
- `--use-service-account-credentials=true`  
  Crucial security flag! Instead of running all controllers under one monolithic identity, each individual controller runs with its own dedicated `ServiceAccount` (`deployment-controller`, `node-controller`, etc.) with least-privilege RBAC.

### C. Signing Certificates & ServiceAccount Tokens (Critical PKI Role!)
Unlike `kube-scheduler`, **`kube-controller-manager` holds the cluster CA private key** so it can issue certs and tokens:
- `--cluster-signing-cert-file=/etc/kubernetes/pki/ca.crt`  
- `--cluster-signing-key-file=/etc/kubernetes/pki/ca.key`  
  Used by the `csrsigning` controller to approve and sign CertificateSigningRequests (e.g., when a worker node joins via `kubeadm join` and requests its `kubelet` client cert!).
- `--service-account-private-key-file=/etc/kubernetes/pki/sa.key`  
  Used by the `tokens` controller to sign JWT ServiceAccount tokens. The matching public key (`sa.pub`) is held by `kube-apiserver` to verify them.
- `--root-ca-file=/etc/kubernetes/pki/ca.crt`  
  Injected into every namespace as the `kube-root-ca.crt` ConfigMap so Pods trust `kube-apiserver`.

### D. Networking & Leader Election
- `--allocate-node-cidrs=true` / `--cluster-cidr=<pod-cidr>`  
  Allocates a Pod CIDR block to each node (if enabled for the CNI).
- `--leader-elect=true`  
  Ensures only one `kube-controller-manager` instance is actively reconciling in an HA control plane via a `Lease` object named `kube-controller-manager` in `kube-system`.
- `--controllers=*,bootstrapsigner,tokencleaner`  
  Controls which controllers are enabled (`*` = all default controllers).

---

## 3. Core Responsibilities: Key Controllers Inside the Binary

Every controller runs the same infinite **Reconciliation Loop**:
> **Observe** current state (via `kube-apiserver` Watch) → **Compare** to desired state (`spec`) → **Act** (create/update/delete objects via `kube-apiserver` to close the gap).

| Controller | What It Watches | What It Does |
| :--- | :--- | :--- |
| **Node Controller** | `Node` heartbeats (`Lease`) | Marks nodes `NotReady` if unreachable (default 40s), adds `unreachable`/`not-ready` taints, and evicts Pods after 5m (`pod-eviction-timeout`). |
| **Deployment Controller** | `Deployment` | Creates/scales/rolls out `ReplicaSet` objects for rolling updates & rollbacks. |
| **ReplicaSet Controller** | `ReplicaSet` & `Pod` | Ensures the exact desired number of Pods are running; creates or deletes Pods to match `spec.replicas`. |
| **EndpointSlice / Endpoints** | `Service` & `Pod` | Watches Pods matching a Service selector and updates `EndpointSlice` IPs so `kube-proxy` can route traffic. |
| **ServiceAccount & Token** | `Namespace` & `ServiceAccount` | Creates the `default` ServiceAccount in new namespaces and signs tokens with `sa.key`. |
| **CSR Signing Controller** | `CertificateSigningRequest` | Signs worker node `kubelet` TLS certs during `kubeadm join` and rotation using `ca.key`. |
| **Job / CronJob Controller** | `Job` / `CronJob` | Runs batch Pods to completion or on a cron schedule. |
| **Namespace / Garbage Collector** | `Namespace` & OwnerRefs | Cleans up orphaned child objects (Pods owned by a deleted ReplicaSet). |

---

## 4. Comprehensive Live Inspection on `k8s-cp`

### A. Manifest, Config & Process
```bash
# 1. Read the entire kube-controller-manager static pod manifest
sudo cat /etc/kubernetes/manifests/kube-controller-manager.yaml

# 2. Extract critical flags (ports, PKI signing keys, kubeconfig, leader-elect)
sudo grep -E "secure-port|kubeconfig|cluster-signing|service-account-private-key|root-ca-file|use-service-account-credentials|leader-elect|controllers" /etc/kubernetes/manifests/kube-controller-manager.yaml

# 3. Inspect the kubeconfig used to talk to kube-apiserver
sudo cat /etc/kubernetes/controller-manager.conf

# 4. Check running container & live process
sudo crictl ps --name kube-controller-manager
ps -ef | grep '[k]ube-controller-manager'
```

### B. Logs, Ports & Health
```bash
# 5. Verify kube-controller-manager is listening on TCP port 10257
sudo ss -tulpn | grep 10257

# 6. Probe health endpoints locally
curl -k https://127.0.0.1:10257/healthz
curl -k https://127.0.0.1:10257/livez
curl -k https://127.0.0.1:10257/readyz

# 7. View recent logs via CRI
sudo crictl logs --tail=40 $(sudo crictl ps --name kube-controller-manager -q)
```

### C. Leader Election, Certs & RBAC
```bash
# 8. Confirm which instance holds the active Lease
kubectl -n kube-system get lease kube-controller-manager -o yaml

# 9. Inspect the client certificate embedded in controller-manager.conf
sudo grep client-certificate-data /etc/kubernetes/controller-manager.conf | awk '{print $2}' | base64 -d | openssl x509 -noout -subject -issuer -dates

# 10. Check the root CA cert & key permissions on disk
sudo ls -la /etc/kubernetes/pki/ca.crt /etc/kubernetes/pki/ca.key /etc/kubernetes/pki/sa.key
```

---

## 5. Troubleshooting Runbook

- **Deployments/ReplicaSets aren't creating Pods:** Check `kube-controller-manager` health (`curl -k https://127.0.0.1:10257/readyz`), verify it holds the `Lease`, and check its logs for RBAC or API server connection errors.
- **Worker `kubeadm join` stuck on TLS bootstrapping:** Check CSRs with `kubectl get csr` and inspect `csrsigning` controller logs in `kube-controller-manager`. Ensure `/etc/kubernetes/pki/ca.key` is mounted and valid.
- **ServiceAccount token errors:** Confirm `--service-account-private-key-file=/etc/kubernetes/pki/sa.key` matches `--service-account-key-file=/etc/kubernetes/pki/sa.pub` on `kube-apiserver`.