# Kubernetes Control Plane (`k8s-cp`): `kube-apiserver` & Konnectivity(For CSPs like azure)

A filesystem-first technical reference for **`kube-apiserver`** on your control-plane node (`k8s-cp`), covering where it lives, how its manifest wires into PKI and `etcd`, how the Konnectivity service routes traffic, and the exact commands to inspect everything live.

---

## 1. Where `kube-apiserver` Lives on `k8s-cp`

In a `kubeadm`-bootstrapped cluster, `kube-apiserver` is not a standard Linux `systemd` service—it runs as a **Static Pod** managed directly by `kubelet`.

* **Static Pod Manifest:** `/etc/kubernetes/manifests/kube-apiserver.yaml`
* **Container Runtime Image:** `registry.k8s.io/kube-apiserver:v1.x.x` (running inside `containerd`)
* **Network Mode (`hostNetwork: true`):** Shares `k8s-cp`'s Linux network namespace directly, binding to **TCP Port `6443`**.
* **Host Volume Mounts:** Mounts `/etc/kubernetes/pki` from `k8s-cp` straight into `/etc/kubernetes/pki` inside the container so certificate paths match 1-to-1.
* **Logs Location:** `/var/log/pods/kube-system_kube-apiserver-k8s-cp_*/kube-apiserver/0.log` (or via `sudo crictl logs <container-id>`).

---

## 2. Inside `/etc/kubernetes/manifests/kube-apiserver.yaml`: Flag & File Wiring

When you inspect `/etc/kubernetes/manifests/kube-apiserver.yaml`, look at `spec.containers.command`. Each CLI flag points directly to a file or network endpoint on `k8s-cp`:

### A. Incoming Traffic & Server Identity (Port `6443`)
* `--secure-port=6443`  
  Binds the Go HTTPS REST API server to TCP port `6443`.
* `--advertise-address=<k8s-cp-IP>`  
  The IP address `kube-apiserver` publishes to the rest of the cluster so `kubectl` and worker nodes know where to reach it.
* `--tls-cert-file=/etc/kubernetes/pki/apiserver.crt`  
  The public server certificate `kube-apiserver` presents during TLS handshakes.
* `--tls-private-key-file=/etc/kubernetes/pki/apiserver.key`  
  The private key used to prove ownership of `apiserver.crt`.

### B. Authenticating & Authorizing Clients (mTLS, RBAC, ServiceAccounts)
* `--client-ca-file=/etc/kubernetes/pki/ca.crt`  
  The Certificate Authority `kube-apiserver` trusts to verify incoming client certificates (`kubectl`, `kube-scheduler`, `kubelet`).
* `--authorization-mode=Node,RBAC`  
  Enables Node authorization and Role-Based Access Control (RBAC) once mTLS verifies the caller's identity.
* `--service-account-key-file=/etc/kubernetes/pki/sa.pub`  
  The public key used to verify JWT bearer tokens sent by Pods calling the API server.

### C. Connecting to `etcd` (The Database Link)
`kube-apiserver` is the **only** component in the cluster permitted to talk directly to `etcd`.
* `--etcd-servers=https://127.0.0.1:2379`  
  Points `kube-apiserver` to the local `etcd` instance on `k8s-cp`.
  127.0.0.1 (localhost) here because in your setup—likely a single control-plane node (or a kubeadm-managed node where etcd runs as a static pod alongside kube-apiserver)—the database lives on the same machine as kube-apiserver.
* `--etcd-cafile=/etc/kubernetes/pki/etcd/ca.crt`  
  Verifies `etcd`'s server certificate.
* `--etcd-certfile=/etc/kubernetes/pki/apiserver-etcd-client.crt`  
  Client certificate `kube-apiserver` presents to authenticate itself to `etcd`.
* `--etcd-keyfile=/etc/kubernetes/pki/apiserver-etcd-client.key`  
  Private key for `etcd` mTLS authentication.

### D. Outbound Connections to Worker `kubelet`s
* `--kubelet-client-certificate=/etc/kubernetes/pki/apiserver-kubelet-client.crt`  
  Client certificate `kube-apiserver` presents when initiating outbound connections to worker nodes on port `10250` (e.g., `kubectl logs`, `kubectl exec`, `kubectl port-forward`).
* `--kubelet-client-key=/etc/kubernetes/pki/apiserver-kubelet-client.key`  
  Private key for outbound `kubelet` mTLS authentication.

---

## 3. Core Responsibilities of `kube-apiserver`

1. **Primary Cluster Hub:** Serves as the single front door for all external user commands (`kubectl`) and internal control-plane/node communication (`kube-scheduler`, `kube-controller-manager`, `kubelet`).
2. **Request Processing & Validation:** Authenticates requests (mTLS/tokens), checks permissions (RBAC), runs admission controllers, and validates object schemas (Pods, Services, Deployments).
3. **State Frontend (`etcd`):** Translates REST operations (`GET`, `POST`, `PATCH`, `DELETE`) into reads and writes against `etcd`, ensuring data consistency across the cluster.

---

## 4. The Konnectivity Service (Introduced Beta in Kubernetes v1.18)

### The Network Problem It Solves
* **Standard Traffic (`Worker -> Control Plane`):** `kubelet` initiates outbound HTTPS connections to `kube-apiserver` on port `6443`.
* **Reverse Traffic (`Control Plane -> Worker`):** Commands like `kubectl logs`, `kubectl exec`, and `kubectl port-forward` require `kube-apiserver` to dial *into* worker node `kubelet`s on port `10250`. In hardened or cloud networks, firewalls often block control-plane nodes from initiating connections directly into worker subnets.

### How Konnectivity Works
```
[k8s-cp: kube-apiserver] ──(Unix Socket / mTLS)──► [k8s-cp: Konnectivity Server]
                                                               ▲
                                                               │ (Persistent gRPC Tunnel)
                                                               │
                                                   [Worker: Konnectivity Agent]
```

1. **Traffic Separation:** Separates user/node-initiated traffic (`Worker -> CP`) from server-initiated traffic (`CP -> Worker`) for better security, performance, and scalability.
2. **Konnectivity Server (`k8s-cp`):** Runs on the control plane and is wired into `kube-apiserver` via the `--egress-selector-config-file` flag.
3. **Konnectivity Agent (Worker Nodes):** Dials *outbound* to `k8s-cp` to establish a persistent gRPC tunnel.
4. **Tunnel Routing:** When `kube-apiserver` needs to reach a worker node for `logs` or `exec`, it routes the request through the Konnectivity Server over the already-open gRPC tunnel—requiring zero inbound firewall openings on worker nodes.

*(Note: Standard `kubeadm` clusters do not deploy Konnectivity by default; it is primarily used in managed Kubernetes services like EKS/GKE or hardened production environments.)*

---

## 5. Live Inspection Commands on `k8s-cp`

Run these commands directly on `k8s-cp` to inspect the manifest, flags, running container, logs, and active network sockets:

```bash
# 1. Read the entire kube-apiserver static pod manifest
sudo cat /etc/kubernetes/manifests/kube-apiserver.yaml

# 2. Extract only the PKI, etcd, port, and kubelet flags from the manifest
sudo grep -E "secure-port|advertise-address|tls-cert-file|tls-private-key-file|client-ca-file|authorization-mode|service-account-key-file|etcd-|kubelet-client|egress-selector" /etc/kubernetes/manifests/kube-apiserver.yaml

# 3. Check the running kube-apiserver container inside containerd
sudo crictl ps --name kube-apiserver

# 4. View recent logs from the kube-apiserver container
sudo crictl logs --tail=30 $(sudo crictl ps --name kube-apiserver -q)

# 5. Verify kube-apiserver is listening on TCP port 6443
sudo ss -tulpn | grep 6443

# 6. View live TCP connections: incoming clients (:6443) and outgoing database links to etcd (:2379)
sudo ss -tnp | grep -E "6443|2379"
```
