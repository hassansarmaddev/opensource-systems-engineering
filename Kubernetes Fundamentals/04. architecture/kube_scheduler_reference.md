# Kubernetes Control Plane (`k8s-cp`): `kube-scheduler`

A filesystem-first technical reference for **`kube-scheduler`** on your control-plane node (`k8s-cp`), covering where it lives, how its manifest wires into PKI and the API server, how the scheduling cycle actually decides where a Pod goes, live inspection commands, and a complete troubleshooting runbook.

---

## 1. Where `kube-scheduler` Lives on `k8s-cp`

In a `kubeadm`-bootstrapped cluster, `kube-scheduler` is not a standard Linux `systemd` service—it runs as a **Static Pod** managed directly by `kubelet`, exactly like `kube-apiserver`.

- **Static Pod Manifest:** `/etc/kubernetes/manifests/kube-scheduler.yaml`
- **Container Runtime Image:** `registry.k8s.io/kube-scheduler:v1.x.x` (running inside `containerd`)
- **Network Mode (`hostNetwork: true`):** Shares `k8s-cp`'s Linux network namespace directly.
- **Listen Port:** Binds HTTPS on **TCP Port `10259`** by default (`--secure-port=10259`) for its health/metrics endpoint. It does **not** serve the cluster API on this port—that is `kube-apiserver`'s job on `6443`.
- **Host Volume Mounts:** Mounts `/etc/kubernetes/pki` and its kubeconfig from `k8s-cp` into the container.
- **Logs Location:** `/var/log/pods/kube-system_kube-scheduler-k8s-cp_*/kube-scheduler/0.log` (or via `sudo crictl logs <container-id>`).

**Key mental model:** `kube-scheduler` is a **client** of `kube-apiserver`, not a server to the cluster. It has no database of its own—it watches the API server for unscheduled Pods, decides, and writes the decision back.

---

## 2. Inside `/etc/kubernetes/manifests/kube-scheduler.yaml`: Flag & File Wiring

When you inspect `/etc/kubernetes/manifests/kube-scheduler.yaml`, look at `spec.containers.command`. Each CLI flag points directly to a file or network endpoint on `k8s-cp`:

### A. Identity & Secure Endpoint (Port `10259`)
- `--secure-port=10259`  
  Binds the scheduler's own HTTPS endpoint (healthz, metrics, profiling) to TCP port `10259`.
- `--bind-address=127.0.0.1`  
  Listens only on localhost—its endpoint is not meant for cluster-wide consumption.
- `--authentication-kubeconfig=/etc/kubernetes/scheduler.conf`  
  Uses the API server to authenticate anyone calling the scheduler's `10259` endpoint.
- `--authorization-kubeconfig=/etc/kubernetes/scheduler.conf`  
  Uses the API server for authorization checks on that same endpoint.

### B. Connecting to `kube-apiserver` (The Only Outbound Dependency)
`kube-scheduler` never talks to `etcd` directly. Every read and write goes through the API server.
- `--kubeconfig=/etc/kubernetes/scheduler.conf`  
  The kubeconfig the scheduler uses to reach `kube-apiserver`. Inside it, the server URL is typically `https://127.0.0.1:6443` and the client certificate is `system:kube-scheduler`, which is bound to the built-in `system:kube-scheduler` ClusterRole.
- The scheduler's client cert (embedded in `/etc/kubernetes/scheduler.conf`, with underlying PKI files under `/etc/kubernetes/pki`) authenticates via mTLS against `--client-ca-file` on the API server, and RBAC authorizes it to `watch` Pods, `list` Nodes, and `create` Binding objects.

### C. The Scheduler Config File (Pluggable Algorithm)
- `--config=/etc/kubernetes/scheduler-config.yaml`  
  Points to the `KubeSchedulerConfiguration` file on `k8s-cp` that controls how scheduling works. Rather than relying on a generic template, inspect `/etc/kubernetes/scheduler-config.yaml` directly and refer to these key sections:
  - **`clientConnection.kubeconfig`:** Confirms which kubeconfig file the scheduler uses to talk to `kube-apiserver` (typically `/etc/kubernetes/scheduler.conf`).
  - **`leaderElection`:** Check `leaderElect`, `resourceName` (`kube-scheduler`), and `resourceNamespace` (`kube-system`) to confirm how multi-control-plane failover is configured.
  - **`profiles[].schedulerName`:** Identifies the scheduler name this config serves (usually `default-scheduler`).
  - **`profiles[].plugins`:** Shows which `filter`, `score`, `preFilter`, or `postFilter` plugins are explicitly `enabled` or `disabled`, along with custom `weight` values.

*(Note: In a default `kubeadm` install, `--config` may not be present until you explicitly create `/etc/kubernetes/scheduler-config.yaml` and wire it into the manifest.)*

### D. Leader Election (Multi-Control-Plane Safety)
- `--leader-elect=true`  
  Ensures only one scheduler instance is actively making decisions when you run multiple control-plane nodes. The leader holds a Lease object named `kube-scheduler` in namespace `kube-system`.
- `--leader-elect-resource-namespace=kube-system`  
  Where that Lease lives.

### E. TLS & PKI Files (Serving Its Own Endpoint)
- `--tls-cert-file=/etc/kubernetes/pki/scheduler.crt`
- `--tls-private-key-file=/etc/kubernetes/pki/scheduler.key`  
  Present the scheduler's identity on port `10259`.

*(Note: depending on kubeadm version, some of these flags are embedded in the config file rather than passed on the command line—always read the actual manifest.)*

---

## 3. Core Responsibilities of `kube-scheduler`

1. **Watch for Unscheduled Pods:** Watches `kube-apiserver` for Pods with `spec.nodeName == ""` (no node assigned yet). These are Pods in `Pending` state waiting for placement.
2. **Filter Nodes (Feasibility):** Runs **Filter** plugins to eliminate nodes that cannot run the Pod—insufficient CPU/memory, missing node selectors, taints the Pod doesn't tolerate, unbound PVCs with no matching volume, port conflicts, etc.
3. **Score Surviving Nodes (Optimality):** Runs **Score** plugins to rank the feasible nodes—resource balance, image locality, inter-pod affinity/anti-affinity, topology spread constraints, and custom weights.
4. **Bind:** Picks the highest-scoring node and writes a `Binding` object to the API server (`POST /api/v1/namespaces/<ns>/pods/<pod>/binding`), which sets `spec.nodeName`. The target node's `kubelet` then picks up the Pod and starts it.
5. **Retry / Pending:** If no node passes Filter, the Pod stays `Pending` and the scheduler re-queues it, re-attempting on cluster changes (new node, freed resources, changed taints).

**Important:** The scheduler **only decides and binds**. It never starts containers—that is `kubelet` on the chosen node. And it has no state store—its entire view is reconstructed from watching the API server.

---

## 4. The Scheduling Cycle & Quick Reference Table

1. **Scheduling Queue:** Orders unscheduled Pods (`spec.nodeName == ""`) by priority and backoff.
2. **PreFilter:** Precomputes Pod constraints.
3. **Filter (Feasibility):** Eliminates incompatible nodes (`NodeResourcesFit`, `TaintToleration`, `NodeAffinity`, `VolumeBinding`, `PodTopologySpread`, etc.).
4. **PostFilter:** Runs only if zero nodes are feasible (for example, preemption).
5. **PreScore → Score → Normalize:** Computes a weighted score per feasible node.
6. **Reserve → Permit → PreBind:** Performs optimistic resource reservation and pre-bind checks.
7. **Bind:** Sends `POST` Binding to `kube-apiserver` to set `spec.nodeName`, after which `kubelet` on that node starts the Pod.

### Scheduler Internals & Behavior Quick Reference

| Aspect / Mechanism | How `kube-scheduler` Handles It | Key Plugin / Phase / Source |
| :--- | :--- | :--- |
| **Node Capacity** | Reads the `Node` object's `status.allocatable` field, which `kubelet` reported to `kube-apiserver`. | API server (`Node` object) |
| **Cluster State View** | Reads `Node` objects (allocatable CPU/memory, labels, taints) and `PV`/`PVC` state — all via the API server, which fronts `etcd`. | `kube-apiserver` → `etcd` |
| **Existing Node Usage** | Sums the `resources.requests` of Pods already scheduled to that node as recorded in the API server. **It does not use any live monitoring system.** | API server (`Pod` specs) |
| **Resource Fit Check** | If a Pod specifies `resources.requests.cpu: 2`, checks whether `allocatable - sum(already-requested)` is still sufficient for the new Pod's requests. | `NodeResourcesFit` (**Filter + Score**) |
| **Taints & Tolerations** | Eliminates any node carrying a `NoSchedule` / `NoExecute` taint that the Pod doesn't tolerate. The node is removed from the feasible set entirely — not merely scored down (producing events like `0/3 nodes are available: 3 node(s) had untolerated taint`). | `TaintToleration` (**Filter**) |
| **Pod Binding Flow** | Executes the full cycle: `PreFilter` → `Filter` → `PostFilter` (if needed) → `PreScore` → `Score` → `Normalize` → `Reserve` → `Permit` → `PreBind` → `Bind`. | Scheduling Framework |
| **Priority & Preemption** | `priorityClassName` sets the Pod's priority — which both orders the scheduling queue and, when no node is feasible, allows preemption of lower-priority Pods to make room. | `PostFilter` / `DefaultPreemption` |
| **ResourceQuota** | Enforced upstream by `kube-apiserver` admission — a Pod that violates quota is rejected at admission and **never reaches the scheduler**. | `kube-apiserver` Admission |

### How You Influence Decisions
1. **Node binding:** Set `spec.nodeName` directly (bypasses the scheduler entirely).
2. **Node selectors / affinity:** `nodeSelector`, `nodeAffinity`, `podAffinity`/`podAntiAffinity`, `topologySpreadConstraints`.
3. **Taints & tolerations:** Control which Pods may land where.
4. **Priority & preemption:** `priorityClassName`.
5. **Scheduler profiles / plugins:** Edit `/etc/kubernetes/scheduler-config.yaml` to disable, enable, or reweight plugins.
6. **Custom scheduler:** Deploy a second scheduler with `--config` pointing at a different profile and set `spec.schedulerName` on the Pod to route it there.

---

## 5. Comprehensive Live Inspection on `k8s-cp`

Run these directly on `k8s-cp` to verify every layer of `kube-scheduler`—from files on disk to the running process, PKI, networking, RBAC, and scheduling behavior.

### A. Static Pod Manifest & Configuration Files
```bash
# 1. Read the entire kube-scheduler static pod manifest
sudo cat /etc/kubernetes/manifests/kube-scheduler.yaml

# 2. Extract the key CLI flags (port, kubeconfig, config, leader election, TLS)
sudo grep -E "secure-port|bind-address|kubeconfig|config|leader-elect|tls-cert-file|tls-private-key-file" /etc/kubernetes/manifests/kube-scheduler.yaml

# 3. Check if a custom scheduler config file exists and inspect it
sudo ls -la /etc/kubernetes/scheduler-config.yaml
sudo cat /etc/kubernetes/scheduler-config.yaml

# 4. Read the kubeconfig (confirm API server URL & client user)
sudo cat /etc/kubernetes/scheduler.conf
```

### B. Container, Process & Logs
```bash
# 5. Check the running kube-scheduler container inside containerd
sudo crictl ps --name kube-scheduler

# 6. Inspect the live OS process and its exact runtime arguments
ps -ef | grep '[k]ube-scheduler'

# 7. View recent logs via container runtime
sudo crictl logs --tail=50 $(sudo crictl ps --name kube-scheduler -q)

# 8. Locate and tail the raw log file on disk
sudo ls -la /var/log/pods/kube-system_kube-scheduler-*/kube-scheduler/
sudo tail -n 30 /var/log/pods/kube-system_kube-scheduler-*/kube-scheduler/0.log
```

### C. Network, Ports & Health Endpoints
```bash
# 9. Verify kube-scheduler is listening on TCP port 10259
sudo ss -tulpn | grep 10259

# 10. View live TCP connections to kube-apiserver (:6443)
sudo ss -tnp | grep 6443

# 11. Probe the scheduler's health endpoints locally
curl -k https://127.0.0.1:10259/healthz
curl -k https://127.0.0.1:10259/livez
curl -k https://127.0.0.1:10259/readyz
```

### D. PKI Certificates & RBAC
```bash
# 12. Inspect the client certificate embedded in scheduler.conf (subject & expiration)
sudo grep client-certificate-data /etc/kubernetes/scheduler.conf | awk '{print $2}' | base64 -d | openssl x509 -noout -subject -issuer -dates

# 13. Check the scheduler's built-in ClusterRole permissions
kubectl describe clusterrole system:kube-scheduler

# 14. Confirm leader election (which instance holds the active lease)
kubectl -n kube-system get lease kube-scheduler -o yaml
```

### E. Scheduling Decisions & Metrics
```bash
# 15. List Pods currently Pending and inspect FailedScheduling events
kubectl get pods -A --field-selector=status.phase=Pending
kubectl describe pod <pod-name> -n <namespace> | sed -n '/Events/,$p'

# 16. View recent scheduling-related cluster events
kubectl get events -A --field-selector reason=Scheduled --sort-by='.lastTimestamp' | tail -n 15
kubectl get events -A --field-selector reason=FailedScheduling --sort-by='.lastTimestamp' | tail -n 15

# 17. Query scheduler metrics directly from port 10259
kubectl get --raw /api/v1/namespaces/kube-system/pods/kube-scheduler-k8s-cp:10259/proxy/metrics 2>/dev/null | grep -i scheduler_scheduling_attempt
```

---

## 6. Logs Monitoring & Troubleshooting (`Pending` Pods & Runtime)

### A. Important Boundary: CRI (`crictl`) vs Kubernetes vs `ctr`
- **CRI only sees runtime-level state** (containers, sandboxes, images, exit codes, raw container logs). It does **not** see Kubernetes-level admission, RBAC, quota, or scheduling failures — for those, you still need `kubectl describe` or control-plane logs.
- **Low-level runtime internals:** If you ever need low-level snapshot or lease internals beyond CRI, drop down to runtime-specific tools like **`ctr`** (for `containerd`).

### B. CRI (`crictl`) & `containerd` (`ctr`) Commands
```bash
# 1. List running kube-scheduler container(s) via CRI
sudo crictl ps --name kube-scheduler

# 2. Include stopped/exited containers (useful if kube-scheduler is crash-looping)
sudo crictl ps -a --name kube-scheduler

# 3. Inspect full container config, mounts, exit code, and restart count
sudo crictl inspect $(sudo crictl ps -a --name kube-scheduler -q | head -n 1)

# 4. View recent logs via CRI
sudo crictl logs --tail=50 $(sudo crictl ps -a --name kube-scheduler -q | head -n 1)

# 5. Stream logs live (follow mode)
sudo crictl logs -f $(sudo crictl ps --name kube-scheduler -q)

# 6. Check Pod sandbox status for kube-scheduler
sudo crictl pods --name kube-scheduler

# 7. Drop down to ctr (containerd) for low-level container/task/snapshot inspection
sudo ctr -n k8s.io containers ls | grep kube-scheduler
sudo ctr -n k8s.io tasks ls | grep kube-scheduler
sudo ctr -n k8s.io snapshots ls | head -n 20
```

### C. Control-Plane Log Monitoring (Disk & `kubectl`)
```bash
# Locate raw log files written by kubelet/containerd on k8s-cp
sudo ls -la /var/log/pods/kube-system_kube-scheduler-*/kube-scheduler/

# Tail the active log file
sudo tail -n 50 -f /var/log/pods/kube-system_kube-scheduler-*/kube-scheduler/0.log

# Check logs via kubectl (requires kube-apiserver to be healthy)
kubectl -n kube-system logs -l component=kube-scheduler --tail=50
```

### D. Quick Troubleshooting Flow for `Pending` Pods
1. **Check Pod Events first** (scheduling failures live here, not in `crictl`):
   ```bash
   kubectl get pods -A --field-selector=status.phase=Pending
   kubectl describe pod <pod-name> -n <namespace> | sed -n '/Events/,$p'
   ```
2. **Match common event messages:**
   - `0/3 nodes are available: 3 Insufficient cpu` → `NodeResourcesFit` (Filter) failed; `allocatable - sum(requests)` is too small.
   - `0/3 nodes are available: 3 node(s) had untolerated taint` → `TaintToleration` (Filter) removed all nodes from the feasible set.
   - Pod rejected immediately on `kubectl apply` with `exceeded quota` → `ResourceQuota` admission on `kube-apiserver` rejected it before it ever reached the scheduler.
3. **Confirm `kube-scheduler` is healthy and holding the leader lease:**
   ```bash
   curl -k https://127.0.0.1:10259/readyz
   kubectl -n kube-system get lease kube-scheduler -o yaml
   ```