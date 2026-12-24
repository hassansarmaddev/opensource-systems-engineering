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

## 3. End-to-End: One Workload from Request to Worker Response

Use the [control-plane and worker interaction map](./kubernetes-control-plane-architecture.svg) as the visual index for this sequence. It connects the files on disk to the requests each component makes; it is not a complete map of every Kubernetes subsystem.

1. **Client submits desired state.** `kubectl` reads its kubeconfig (on this control plane, `/etc/kubernetes/admin.conf`) and sends an HTTPS request to `kube-apiserver:6443`, for example `POST /apis/apps/v1/namespaces/<ns>/deployments`. Creating a Pod directly uses `POST /api/v1/namespaces/<ns>/pods`.
2. **API server authorizes and persists.** The API server authenticates the client, authorizes the request, runs admission and validation, then stores accepted state in etcd. This host's active API server manifest uses `https://127.0.0.1:2379` and the etcd CA plus `/etc/kubernetes/pki/apiserver-etcd-client.crt` and `.key` for mTLS. Rejected requests are not persisted and do not proceed to scheduling.
3. **Controllers create the requested children.** For a Deployment, `kube-controller-manager` watches objects through the API using `/etc/kubernetes/controller-manager.conf`, then creates or updates a ReplicaSet; the ReplicaSet controller creates Pod objects through the API. A directly submitted Pod skips this Deployment/ReplicaSet chain. The controller manager does not connect to etcd directly.
4. **Scheduler selects a node.** `kube-scheduler` uses `/etc/kubernetes/scheduler.conf` to watch unscheduled Pods and Node state through the API. It filters for constraints such as allocatable resources, selectors/affinity, taints, and volume requirements, scores feasible Nodes, then submits a Binding (the Pod's `binding` subresource). The API server records `spec.nodeName`. The scheduler does not start containers.
5. **Assigned worker realizes the Pod.** The selected node's kubelet watches the API for Pods assigned to its Node and confirms the assignment. It resolves required configuration, Secrets, volumes, and image pull credentials, then asks the container runtime over CRI to pull the image, create the Pod sandbox, and start containers. The configured CNI plugin sets up Pod networking. Local image, mount, runtime, or probe failures can still prevent the Pod from becoming Ready even after successful scheduling.
6. **Worker reports back through the API.** The kubelet updates Pod status and renews the Node Lease in `kube-node-lease`; these are API requests to `kube-apiserver`, not direct etcd writes. The API server persists accepted status in etcd and serves watch events. Controllers react to readiness/failure (for example, updating EndpointSlices or replacing a failed replica); the Node controller reacts to missing heartbeats.

In this host's active kubeconfigs, the scheduler and controller manager use `https://192.168.15.10:6443`; the API server's etcd endpoint is loopback `https://127.0.0.1:2379`. The worker-side config paths in the SVG show the typical kubeadm layout; the actual worker's configuration can vary by installation.

The reverse API-server-to-worker path is separate from Pod startup: `kubectl logs`, `exec`, and `port-forward` require the API server to reach kubelet `:10250` using its kubelet client certificate, either directly or through optional Konnectivity. Pod-to-Pod and Service traffic uses the cluster network (CNI and, where deployed, kube-proxy or an equivalent), not etcd.

---

## 4. Core Responsibilities of `kube-apiserver`

1. **Primary Cluster Hub:** Serves as the single front door for all external user commands (`kubectl`) and internal control-plane/node communication (`kube-scheduler`, `kube-controller-manager`, `kubelet`).
2. **Request Processing & Validation:** Authenticates requests (mTLS/tokens), checks permissions (RBAC), runs admission controllers, and validates object schemas (Pods, Services, Deployments).
3. **State Frontend (`etcd`):** Translates REST operations (`GET`, `POST`, `PATCH`, `DELETE`) into reads and writes against `etcd`, ensuring data consistency across the cluster.

---

## 5. The Konnectivity Service (Introduced Beta in Kubernetes v1.18)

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

## 6. Live Inspection Commands on `k8s-cp`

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
