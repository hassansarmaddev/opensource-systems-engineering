# Kubernetes Control Plane (`k8s-cp`): `etcd` (Distributed Key-Value Store)

A filesystem-first technical reference for **`etcd`** on your control-plane node (`k8s-cp`), covering where it lives, how its manifest wires into PKI and storage, how it uses the Raft consensus protocol, how it interacts with `kube-apiserver` (and *only* `kube-apiserver`), live inspection commands, and backup/restore/troubleshooting runbooks.

---

## 0. Quick Summary & Exam Cheat Sheet

### The One-Sentence Core
`etcd` is the cluster's single source of truth — a distributed key-value store that **only `kube-apiserver`** talks to, running as a static pod on the control plane, with its data on the host at `/var/lib/etcd`.

### Pointers to Keep in Your Head

1. **Where it lives**
   - Static Pod manifest: `/etc/kubernetes/manifests/etcd.yaml`
   - Data on host disk: `/var/lib/etcd/member/snap/db` (the actual `bbolt`/B+tree database) + `wal/` (write-ahead log)
   - Runs with `hostNetwork: true` → shares the node's network namespace
2. **The three ports (memorize these)**
   - **`2379`** = client API (`kube-apiserver` + `etcdctl`)
   - **`2380`** = peer/Raft replication (HA members)
   - **`2381`** = localhost metrics/health (`/health`, `/metrics`)
3. **The golden rule**
   - Only `kube-apiserver` talks to `etcd`. Scheduler, controller-manager, `kubelet` — they all watch the API server, never `etcd` directly.
4. **PKI wiring (exam favorite)**
   - `etcd` has its own CA: `/etc/kubernetes/pki/etcd/ca.crt` (separate from cluster CA)
   - Server cert/key: `server.crt` / `server.key`
   - Peer cert/key: `peer.crt` / `peer.key`
   - `kube-apiserver`'s client cert: `apiserver-etcd-client.crt`
   - `--client-cert-auth=true` = strict mTLS, no cert = rejected
5. **Raft in one breath**
   - Leader–follower; one leader handles all writes, followers replicate + vote
   - Quorum = `(N/2) + 1` → odd numbers (3, 5, 7) for HA
   - Learners = non-voting replicas (join safely before promoting)
6. **Storage model**
   - Append-only MVCC (B+tree/`bbolt`), keys under `/registry/<resource>/<namespace>/<name>`
   - Old revisions kept until compaction; default quota 2GB → `database space exceeded` = compact + defrag
   - Optimistic concurrency → HTTP `409 Conflict` on version mismatch (`resourceVersion`)
7. **Backup vs Restore — the critical distinction**
   - `snapshot save` = **ONLINE**, talks to `https://127.0.0.1:2379` with certs (`cacert`/`cert`/`key`)
   - `snapshot restore` = **OFFLINE** filesystem operation, **NO certs, NO endpoints** — just reads the `.db` file and writes a new `data-dir`
   - Never restore over live `/var/lib/etcd` → restore to a new dir (e.g. `/var/lib/etcd-from-backup`), then edit the `hostPath` in `etcd.yaml` (**not** `--data-dir` inside `command` — that stays `/var/lib/etcd`)
8. **The `etcdctl` command shape (you'll need this)**
   ```bash
   etcdctl --endpoints=https://127.0.0.1:2379 \
     --cacert=/etc/kubernetes/pki/etcd/ca.crt \
     --cert=/etc/kubernetes/pki/etcd/server.crt \
     --key=/etc/kubernetes/pki/etcd/server.key \
     <endpoint status | member list | endpoint hashkv | get /registry --prefix --keys-only | snapshot save>
   ```
   - `endpoint hashkv` = checksum of DB → same hash across all members = in sync
   - `endpoint status` / `member list` = health + cluster membership
9. **Version note**
   - `etcd` v3.5+: `snapshot restore`/`status` moved from `etcdctl` → `etcdutl` (both work; know which binary is on the box)
10. **Troubleshooting reflexes**
    - CrashLoop / apiserver can't connect → check `df -h /var/lib/etcd`, cert expiry (`openssl x509 -noout -dates`), `crictl logs`
    - `mvcc: database space exceeded` → compact + defrag
    - After editing manifest → `kubelet` auto-recreates pod in ~30–60s; verify with `crictl ps --name etcd`

### The Exam-Critical Nuggets (if you only remember 5 things)
1. **`2379` client / `2380` peer / `2381` metrics**
2. **Only `kube-apiserver` → `etcd`; everyone else → `kube-apiserver`**
3. **`snapshot save` needs certs; `snapshot restore` needs neither certs nor endpoints**
4. **Restore to a NEW dir, then change `hostPath` in the manifest**
5. **`etcd` has its own CA at `/etc/kubernetes/pki/etcd/ca.crt`**

*That's the crux — everything below is detailed elaboration on these ten points.*

---

## 1. Where `etcd` Lives on `k8s-cp`

In a `kubeadm`-bootstrapped cluster (stacked etcd topology), `etcd` runs as a **Static Pod** managed directly by the control-plane `kubelet`, just like `kube-apiserver`, `kube-scheduler`, and `kube-controller-manager`.

* **Static Pod Manifest:** `/etc/kubernetes/manifests/etcd.yaml`

* **Container Runtime Image:** `registry.k8s.io/etcd:3.5.x-0` (running inside `containerd`)

* **Network Mode (`hostNetwork: true`):** Shares `k8s-cp`'s Linux network namespace directly.

* **Listen Ports:**

  * **TCP Port `2379`:** Client API port (used exclusively by `kube-apiserver` for reads/writes and by `etcdctl` for admin/backup).

  * **TCP Port `2380`:** Peer-to-peer port (used for Raft consensus replication between `etcd` cluster members in HA setups).

  * **TCP Port `2381`:** Metrics & health endpoint (`--listen-metrics-urls=http://127.0.0.1:2381`).

* **Host Volume Mounts:**

  * `/etc/kubernetes/pki/etcd` → mTLS certificates & CA specific to `etcd`.

  * `/var/lib/etcd` → Persistent data directory on the host disk (the actual database files!).

* **Logs Location:** `/var/log/pods/kube-system_etcd-k8s-cp_*/etcd/0.log` (or via `sudo crictl logs <container-id>`).

**Key mental model:** `etcd` is a distributed, highly reliable **key-value store (specifically, a B+tree backed by `bbolt`)** that serves as the **single source of truth** (the brain's memory) for the entire Kubernetes cluster. It stores all cluster data—including state, configuration, networking information, Pods, Services, ConfigMaps, Secrets, Nodes, Leases, and RBAC objects—under the `/registry/` key prefix. **No component other than `kube-apiserver` is allowed to talk to `etcd`.**

### Understanding the Endpoint IP (`https://127.0.0.1:2379`), On-Disk Folder & `hashkv`

Those two things—the **IP/port** and the **folder on disk**—work together:

#### 1. What `https://127.0.0.1:2379` means

* **`127.0.0.1` (localhost):** This is the loopback address of the control plane VM (`k8s-cp`) itself. It means the database server (`etcd`) is running right on this machine, listening for local connections.

* **`2379`:** This is the standard client port that `etcd` listens on for API requests (reads/writes from `kube-apiserver`, or status checks from your `etcdctl` command).

* **`https://`:** Connections are encrypted with mTLS, which is why you have to pass `--cacert`, `--cert`, and `--key`.

Because `etcd` runs as a **static pod** with `hostNetwork: true`, it shares the control plane VM's network directly. When you talk to `https://127.0.0.1:2379`, you are talking directly to the `etcd` process over the VM's network stack.

#### 2. Where everything is actually stored (the folder)

`etcd` stores all of its data in a regular folder on your control plane VM's filesystem:

```text
/var/lib/etcd/
└── member/
    ├── snap/
    │   ├── db          <-- The actual bbolt (B+tree) MVCC database (all K8s objects live here)
    │   └── *.snap      <-- Periodic Raft snapshots
    └── wal/
        └── *.wal       <-- Write-Ahead Log (every change is written here first)
```

Even though `etcd` runs inside a container, its static pod manifest (`/etc/kubernetes/manifests/etcd.yaml`) mounts `/var/lib/etcd` from the host VM directly into the container using a `hostPath` volume. That way, if the `etcd` container restarts or crashes, your cluster data stays safely on the VM's disk.

#### 3. What `HASH` (e.g., `2477695786` from `endpoint hashkv`) means

That number is a **checksum (fingerprint)** of the entire key-value store stored inside `snap/db` at the current revision.

* In a single-node lab, it proves `etcd` can read and hash its database cleanly.

* In a multi-node (HA) cluster with 3 control plane nodes, you run `hashkv` across all 3 endpoints—if all 3 return the exact same hash, you know all three `/var/lib/etcd/member/snap/db` files are completely in sync.

## 2. Inside `/etc/kubernetes/manifests/etcd.yaml`: Flag & File Wiring

When you inspect `/etc/kubernetes/manifests/etcd.yaml`, look at `spec.containers.command`. Each CLI flag points directly to a file, directory, or network endpoint on `k8s-cp`:

### A. Data Storage & Cluster Identity

* `--data-dir=/var/lib/etcd`

  The host directory where `etcd` persists its write-ahead log (WAL) and boltdb snapshot database (`member/snap/db`). **If you lose this directory without a backup, you lose the entire cluster state.**

* `--name=k8s-cp`

  Human-readable name for this `etcd` member (matches the node hostname).

* `--initial-cluster=k8s-cp=https://<k8s-cp-IP>:2380`

  Defines all members of the `etcd` cluster for Raft consensus.

* `--snapshot-count=10000`

  Number of committed transactions before `etcd` triggers a snapshot to disk.

### B. Client Endpoint (Port `2379` — Talking to `kube-apiserver`)

* `--listen-client-urls=https://127.0.0.1:2379,https://<k8s-cp-IP>:2379`

  Where `etcd` listens for `kube-apiserver` (and `etcdctl`).

* `--advertise-client-urls=https://<k8s-cp-IP>:2379`

  The URL advertised to clients.

* `--cert-file=/etc/kubernetes/pki/etcd/server.crt`

  Server certificate `etcd` presents to `kube-apiserver` during TLS handshake.

* `--key-file=/etc/kubernetes/pki/etcd/server.key`

  Private key proving ownership of `server.crt`.

* `--trusted-ca-file=/etc/kubernetes/pki/etcd/ca.crt`

  CA used to verify `kube-apiserver`'s client certificate (`/etc/kubernetes/pki/apiserver-etcd-client.crt`).

* `--client-cert-auth=true`

  Enforces strict **mTLS**: any client without a valid cert signed by `/etc/kubernetes/pki/etcd/ca.crt` is rejected immediately.

### C. Peer Endpoint (Port `2380` — HA Raft Replication)

* `--listen-peer-urls=https://<k8s-cp-IP>:2380`

  Where this `etcd` node listens for other `etcd` members.

* `--initial-advertise-peer-urls=https://<k8s-cp-IP>:2380`

  Advertised peer URL.

* `--peer-cert-file=/etc/kubernetes/pki/etcd/peer.crt`

* `--peer-key-file=/etc/kubernetes/pki/etcd/peer.key`

* `--peer-trusted-ca-file=/etc/kubernetes/pki/etcd/ca.crt`

* `--peer-client-cert-auth=true`

  Enforces mTLS between `etcd` cluster peers.

### D. Health & Metrics (Port `2381`)

* `--listen-metrics-urls=http://127.0.0.1:2381`

  Localhost-only HTTP endpoint used by `kubelet` liveness/readiness probes (`/health`, `/metrics`).

## 3. Core Responsibilities, Architecture Theory & Role in Other Components

1. **Cluster State Persistence (B+tree, Append-Only & Compaction):** Stores all Kubernetes API objects (state, configuration, and networking information) as key-value pairs in a **B+tree** structure (`bbolt`) under `/registry/<resource>/<namespace>/<name>`. Unlike traditional databases, `etcd` **appends new values rather than overwriting existing ones**, keeping revision history and marking older entries for removal during a **compaction** process.

2. **HTTP-Based Operations & Watch Queries (`MVCC`):** `etcd` supports **HTTP-based operations** (e.g., via `curl` for health/metrics and gRPC-gateway endpoints) and maintains Multi-Version Concurrency Control (revisions) with efficient **watch queries** for real-time updates. `kube-apiserver` consumes storage changes and serves Kubernetes watch streams to `kube-scheduler`, `kube-controller-manager`, and `kubelet`. Those components watch the API server; they do **not** subscribe to `etcd` directly.

3. **Serialized Updates & Optimistic Concurrency (`HTTP 409 Conflict`):** All updates to `etcd` pass through `kube-apiserver`, which **serializes requests to prevent conflicts**. For example, if two simultaneous requests attempt to update the same value, the first succeeds, while the second receives an **HTTP `409` error** due to a version mismatch (`resourceVersion`). Clients must handle (and retry) such errors to ensure robust interactions.

4. **Leader–Follower Model, Learners & Raft Consensus (HA):** `etcd` operates with a **leader–follower model** powered by Raft:

   * A **single leader** processes all writes.

   * **Followers** replicate data from the leader and vote in leader elections.

   * **Non-voting learners** replicate data without participating in voting (useful when safely joining new members before promoting them).

   * Strong consistency requires a quorum majority (`(N/2) + 1`) across odd-numbered voting clusters (3, 5, 7 nodes). **Leader elections** ensure high availability in case of leader failures.

5. **Leader Election Storage:** Holds Kubernetes `Lease` objects (under `/registry/leases/kube-system/`) so HA instances of `kube-scheduler` and `kube-controller-manager` know which instance is the active leader.

6. **Security Boundary:** `etcd` has its **own separate CA** (`/etc/kubernetes/pki/etcd/ca.crt`), isolated from the main cluster CA (`/etc/kubernetes/pki/ca.crt`).

### How `etcd` Interacts With Every Other Component

* **`kube-apiserver`:** The **only** component that connects to `etcd:2379`. It translates REST calls into `etcd` transactions and enforces optimistic concurrency (`HTTP 409`).

* **`kube-scheduler` & `kube-controller-manager`:** Never touch `etcd` directly; they watch state and update `Lease` objects *through* `kube-apiserver`.

* **`kubelet` (CP):** Launches `etcd` from `/etc/kubernetes/manifests/etcd.yaml` and monitors its health on port `2381`.

## 4. Comprehensive Live Inspection on `k8s-cp`

### A. Manifest, Process & Storage

```bash
# 1. Read the entire etcd static pod manifest
sudo cat /etc/kubernetes/manifests/etcd.yaml

# 2. Extract key storage, port, and PKI flags
sudo grep -E "data-dir|listen-client-urls|listen-peer-urls|cert-file|key-file|trusted-ca-file|client-cert-auth|listen-metrics-urls" /etc/kubernetes/manifests/etcd.yaml

# 3. Check disk usage of the etcd database directory
sudo du -sh /var/lib/etcd/member/snap/db
sudo ls -lh /var/lib/etcd/member/snap/

# 4. Check the running etcd container inside containerd
sudo crictl ps --name etcd
sudo crictl logs --tail=30 $(sudo crictl ps --name etcd -q)
```

### B. Network, Ports & Health

```bash
# 5. Verify etcd is listening on 2379 (client), 2380 (peer), and 2381 (metrics)
sudo ss -tulpn | grep -E "2379|2380|2381"

# 6. Probe etcd health via localhost metrics port (HTTP)
curl -s http://127.0.0.1:2381/health
```

### C. Direct Querying with `etcdctl` (Using PKI Certs)

```bash
# 7. Check etcd cluster health & endpoint status
sudo ETCDCTL_API=3 etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  endpoint status --write-out=table

# 8. List etcd cluster members
sudo ETCDCTL_API=3 etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  member list --write-out=table

# 9. Verify database checksum / replica consistency across endpoints
ETCD_FLAGS="--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt --key=/etc/kubernetes/pki/etcd/healthcheck-client.key"
sudo ETCDCTL_API=3 etcdctl $ETCD_FLAGS endpoint hashkv -w table

# 10. List Kubernetes keys stored in etcd (first 30)
sudo ETCDCTL_API=3 etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  get /registry --prefix --keys-only | head -n 30
```

### D. PKI Certificate Expiration Check

```bash
# 11. Check expiration of etcd server & peer certificates
sudo openssl x509 -in /etc/kubernetes/pki/etcd/server.crt -noout -subject -dates
sudo openssl x509 -in /etc/kubernetes/pki/etcd/peer.crt -noout -subject -dates
sudo openssl x509 -in /etc/kubernetes/pki/apiserver-etcd-client.crt -noout -subject -dates
```

## 5. Backup, Restore & Troubleshooting Runbook (Theory + Lab Steps)

### Theory: How `snapshot save` and `snapshot restore` Actually Work

* **Why Regular Backups Are Critical:** As the persistent state of the cluster, `etcd` requires careful protection. Regular backups using `etcdctl` (`snapshot save` and `snapshot restore`) are **essential before performing upgrades or maintenance**.

* **Online Backup (`snapshot save`):** You do **not** need to stop `etcd` or `kube-apiserver` to take a backup. When you run `snapshot save`, `etcdctl` connects over HTTPS (`2379`) using mTLS and asks the running `etcd` process to stream a **point-in-time consistent copy** of its `bbolt` (B+tree) database (`member/snap/db`) to a file (e.g., `/opt/etcd-backup.db`). Because `etcd` uses append-only MVCC, live writes happening during the backup won't corrupt the snapshot.

* **Offline Restore (`snapshot restore`):** Restoring is a **filesystem operation**, not a network API call. It does **not** talk to `https://127.0.0.1:2379` and does **not** require `--cacert`, `--cert`, or `--key`. Instead, it reads the `.db` snapshot file and builds a brand-new `member/snap/db` + `member/wal/` directory structure on disk with a fresh Raft cluster ID so it doesn't collide with old peers.

* **Why Always Restore to a *New* Directory:** Never overwrite `/var/lib/etcd` while `etcd` is running (it will corrupt the live `bbolt` file). Always restore to a new path (e.g., `/var/lib/etcd-from-backup`) and then point `/etc/kubernetes/manifests/etcd.yaml` to it.

* **`etcdctl` vs `etcdutl` (Lab/Exam Note):** In `etcd` v3.5+, `snapshot restore` and `snapshot status` were deprecated in `etcdctl` in favor of **`etcdutl`**, though many CKA/CKAD labs still use `ETCDCTL_API=3 etcdctl`. Both work the same way—just be aware of which binary is installed on your lab VM.

### A. Lab Step 1: Taking a Live Snapshot Backup (`snapshot save`)

```bash
# Always grab the exact endpoints and cert paths from /etc/kubernetes/manifests/etcd.yaml first!
sudo ETCDCTL_API=3 etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /opt/etcd-backup.db
```

**Verify the snapshot immediately (critical in labs):**

```bash
sudo ETCDCTL_API=3 etcdctl snapshot status /opt/etcd-backup.db --write-out=table
# (Or with etcdutl: sudo etcdutl snapshot status /opt/etcd-backup.db -w table)
```

Look at the table output: verify **`HASH`**, **`REVISION`**, **`TOTAL KEYS`**, and **`TOTAL SIZE`** are non-zero.

### B. Lab Step 2: Restoring from a Snapshot (`snapshot restore`)

1. **Restore the snapshot to a brand-new directory** (no certs/endpoints needed):

   ```bash
   sudo ETCDCTL_API=3 etcdctl snapshot restore /opt/etcd-backup.db \
     --data-dir=/var/lib/etcd-from-backup
   # (Or with etcdutl: sudo etcdutl snapshot restore /opt/etcd-backup.db --data-dir=/var/lib/etcd-from-backup)
   ```

   Verify the new directory has the same `member/snap/db` layout:

   ```bash
   sudo ls -lh /var/lib/etcd-from-backup/member/snap/
   ```

2. **Update the `etcd` Static Pod Manifest (`/etc/kubernetes/manifests/etcd.yaml`):**
   Find the `volumes:` section at the bottom of the file and change **`etcd-data`**'s `hostPath.path` from `/var/lib/etcd` to `/var/lib/etcd-from-backup`:

   ```yaml
   volumes:
   - hostPath:
       path: /var/lib/etcd-from-backup   # <--- Changed from /var/lib/etcd
       type: DirectoryOrCreate
     name: etcd-data
   ```

   *(Do **not** change `--data-dir=/var/lib/etcd` inside `command:`—inside the container, the volume is still mounted at `/var/lib/etcd`!)*

3. **Wait for `kubelet` to restart `etcd` & verify cluster recovery:**
   `kubelet` watches `/etc/kubernetes/manifests/` and automatically recreates the `etcd` pod within ~30–60 seconds.

   ```bash
   # Check that etcd container recreated cleanly
   sudo crictl ps --name etcd

   # Confirm kube-apiserver is back and your cluster objects are restored
   kubectl get nodes
   kubectl get pods -A
   ```

### C. Common Failure Modes

* **`etcd` CrashLooping / `kube-apiserver` failing to connect:** Check disk space (`df -h /var/lib/etcd`), verify `etcd` certificate expiration, and inspect `sudo crictl logs $(sudo crictl ps -a --name etcd -q | head -n 1)`.

* **`etcdserver: mvcc: database space exceeded`:** Default DB quota is 2GB. Because `etcd` is append-only, you must compact old revisions and run `etcdctl defrag`.