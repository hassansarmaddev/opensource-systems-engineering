# Kube-Scheduler Deep Dive: Architecture & Hands-On Lab

A filesystem-first technical reference and hands-on lab for **`kube-scheduler`**, covering where it lives, how it watches `kube-apiserver` via `scheduler.conf`, its two-stage **Filter → Score → Bind** pipeline, and live troubleshooting commands.

---

## 0. Quick Summary & Exam Cheat Sheet

### The One-Sentence Core

`kube-scheduler` is a stateless, event-driven static pod that watches `kube-apiserver` for Pods with empty `spec.nodeName`, runs **Filter → Score → Bind**, and writes the chosen node back to `kube-apiserver` — it never starts containers and never touches `etcd`.

### Pointers to Keep in Your Head

1. **Where it lives**
   * Static Pod manifest: `/etc/kubernetes/manifests/kube-scheduler.yaml`
   * Kubeconfig: `/etc/kubernetes/scheduler.conf` (`CN=system:kube-scheduler`)
   * Optional profile config: `/etc/kubernetes/scheduler-config.yaml` (`--config`)
   * Runs with `hostNetwork: true`

2. **Port to memorize**
   * **`10259`** = HTTPS health/metrics endpoint (`--secure-port=10259`, `--bind-address=127.0.0.1`)

3. **The golden rule**
   * Only talks to `kube-apiserver` (`system:kube-scheduler` RBAC). Never touches `etcd` directly.
   * **Does not start containers** — `kubelet` on the bound worker starts them.

4. **The decision pipeline (memorize this order)**
   * **Filter (hard constraint):** eliminates infeasible nodes (`NodeResourcesFit`, `TaintToleration`, `NodeAffinity`, `NodeUnschedulable`, `VolumeBinding`).
   * **Score (soft preference):** ranks surviving nodes (`LeastAllocated`, `NodeResourcesBalancedAllocation`, `ImageLocality`).
   * **Bind:** writes `spec.nodeName` via the Pod's `binding` subresource.

5. **Requests vs Limits (classic exam trap!)**
   * `kube-scheduler` **only** checks `resources.requests`, **never** `limits`:
     $$\text{node.Allocatable} - \text{node.Requested} \ge \text{pod.Requests}$$

6. **Taints & Tolerations effects**
   * `NoSchedule` = **hard** Filter constraint (no toleration → rejected).
   * `PreferNoSchedule` = **soft** Score preference (no toleration → lower score).
   * `NoExecute` = evicts already-running Pods too.

7. **Queues & retries**
   * Unscheduled Pods enter `activeQ`. If no node fits, they go to `unschedulableQ` and retry with exponential backoff (`1s` → `10s`).

8. **Leader election (HA)**
   * `--leader-elect=true` → only **one** active scheduler via the `Lease` object `kube-scheduler` in `kube-system`.

9. **Bypassing the scheduler**
   * Setting `spec.nodeName: <node>` manually in a Pod manifest bypasses `kube-scheduler` completely (static pods and manual pinning work this way).

10. **Troubleshooting reflexes**
    * Pod stuck in `Pending` → `kubectl describe pod <name>` → read `FailedScheduling` events (`Insufficient cpu`, `untolerated taint`, `node(s) didn't match Pod's node affinity`).
    * Check if scheduler is healthy: `curl -k https://127.0.0.1:10259/readyz` and `sudo crictl ps --name kube-scheduler`.

### The Exam-Critical Nuggets (if you only remember 5 things)

1. **Port `10259`** (HTTPS health/metrics on localhost)
2. **Filter (hard) → Score (soft) → Bind (`spec.nodeName`)**
3. **Scheduler ONLY checks `requests`, NOT `limits`**
4. **`Pending` Pods = check `kubectl describe pod` Events for `FailedScheduling`**
5. **Setting `spec.nodeName` manually bypasses `kube-scheduler` entirely**

*That's the crux — everything below is detailed hands-on lab elaboration on these ten points.*

---

## Step 1: Locate the kube-scheduler's "Physical Form"

**Command** *(run on control plane node)*:
```bash
ls -la /etc/kubernetes/manifests/
```

**What you should see:** `kube-scheduler.yaml` should be in the list.

### Theoretical Perspective
`kube-scheduler` is not a binary that you manually start with `systemctl start`. In a `kubeadm`-deployed cluster, it exists as a **static Pod**. The `kubelet` monitors the `/etc/kubernetes/manifests/` directory, and when it sees `kube-scheduler.yaml`, it creates the Pod directly, without going through the API Server's scheduling process.

> **Key Takeaway:** The scheduler itself is also a Pod, but it is a "self-scheduled" special Pod.

---

## Step 2: View the kube-scheduler Static Pod Manifest

**Command:**
```bash
cat /etc/kubernetes/manifests/kube-scheduler.yaml
```

**What to look for:**
- `image:` — scheduler image version
- `command:` — startup parameters, especially `--kubeconfig` and `--config`
- `volumeMounts:` — where the `kubeconfig` and config files are mounted
- `hostNetwork: true` — typically uses host network

### Theoretical Perspective
This manifest defines "how the scheduler runs." Key fields include:

| Field | Meaning |
| :--- | :--- |
| `--kubeconfig=/etc/kubernetes/scheduler.conf` | Scheduler's identity credential for connecting to API Server |
| `--config=/etc/kubernetes/scheduler-config.yaml` | (if present) Scheduling Profile configuration |
| `--authentication-kubeconfig` / `--authorization-kubeconfig` | Used for the scheduler's own HTTPS service authentication/authorization |

The scheduler's identity is `system:kube-scheduler`, and its permissions are granted by the RBAC `ClusterRole` **`system:kube-scheduler`**.

---

## Step 3: View the Scheduler's kubeconfig

**Command:**
```bash
cat /etc/kubernetes/scheduler.conf
```

**What you should see:**
- `server:` — API Server address
- `client-certificate-data:` — base64-encoded client certificate
- `client-key-data:` — private key
- `contexts:` — context name is typically `system:kube-scheduler@kubernetes`

### Theoretical Perspective
This is the communication lifeline between the scheduler and API Server. The scheduler does **not** connect directly to `etcd`; all reads and writes go through the API Server. The client certificate's `CN` is `system:kube-scheduler`, which is the identity used by RBAC for authorization.

The scheduler's core permissions include:
- `list` / `watch` **Pods** (to discover unscheduled Pods)
- `list` / `watch` **Nodes** (to understand node resources and labels)
- `create` **Pods' `binding` subresource** (to complete binding)
- `list` / `watch` **PVs, PVCs, StorageClasses** (for volume scheduling)

---

## Step 4: View the Scheduler Configuration (if any)

**Command:**
```bash
ls /etc/kubernetes/ | grep scheduler
cat /etc/kubernetes/scheduler-config.yaml 2>/dev/null || echo "no separate config file"
```

### Theoretical Perspective
If `--config` is not specified, `kube-scheduler` uses the default Scheduling Profile. The default enabled plugins include:

| Extension Point | Default Plugins (partial) |
| :--- | :--- |
| `preFilter` / `filter` | `NodeAffinity`, `NodePorts`, `NodeUnschedulable`, `NodeResourcesFit`, `VolumeBinding`, `TaintToleration` |
| `score` | `NodeResourcesFit` (LeastAllocated policy), `NodeResourcesBalancedAllocation`, `ImageLocality` |
| `postFilter` | `DefaultPreemption` |
| `reserve` | `VolumeBinding` |
| `bind` | `DefaultBinder` |

> **Key Understanding:** The "pluggable algorithm" is implemented through these plugins. Each plugin registers at one or more extension points, and the scheduler invokes them in a fixed order.

---

## Step 5: Observe How the Scheduler "Discovers" Unscheduled Pods

**Command** *(open a terminal and run)*:
```bash
kubectl get pods -A --field-selector spec.nodeName=
```

**What you should see:** All Pods with empty `spec.nodeName` (i.e., not yet scheduled).

### Theoretical Perspective
The scheduler does not "push" Pods; it watches the API Server. The Watch loop is roughly:
1. The scheduler establishes a **Watch** on the API Server for Pods with `spec.nodeName == ""`.
2. When a new Pod is created (or an existing Pod's `nodeName` is cleared), the API Server pushes an event.
3. The scheduler puts the Pod into its internal scheduling queue (`activeQ`).
4. The scheduling cycle takes a Pod from the queue and begins filtering and scoring.

If no node is feasible, the Pod enters the `unschedulableQ`, and the scheduler retries with exponential backoff (default initial `1s`, maximum `10s`).

---

## Step 6: Manually Create a Pod and Observe the Scheduling Decision

**Command:**
```bash
kubectl run lab-pod --image=nginx:alpine --restart=Never
kubectl get pod lab-pod -o wide
```

**What you should see:** `lab-pod` is quickly assigned to a node.

### Theoretical Perspective
The scheduling cycle for this Pod goes through:

**1. Filtering phase — eliminates nodes that don't satisfy conditions:**
- `NodeResourcesFit`: Does the node have enough CPU/memory for the Pod's requests?
- `NodeAffinity`: Does the node's labels match the Pod's `nodeSelector`/affinity?
- `TaintToleration`: Does the node's taints have corresponding tolerations in the Pod?
- `VolumeBinding`: Can the node's storage volumes be bound?
- `NodeUnschedulable`: Is the node marked as unschedulable?

**2. Scoring phase — ranks the surviving nodes:**
- `NodeResourcesFit` (LeastAllocated): Higher score for nodes with more remaining resources
- `NodeResourcesBalancedAllocation`: Higher score for nodes with more balanced CPU/memory usage
- `ImageLocality`: Higher score if the node already has the image cached

The node with the highest total score wins. If tied, a node is selected at random.

**3. Binding phase:**
The scheduler sends a `Binding` object to the API Server (via the Pod's `binding` subresource), writing `spec.nodeName`. The `kubelet` on that node sees the Pod assigned to it and starts creating containers.

---

## Step 7: Verify Scheduling Decision Details with Events

**Command:**
```bash
kubectl describe pod lab-pod | grep -A 20 "Events"
```

**What you should see:** A `Scheduled` event, with `Successfully assigned default/lab-pod to <node-name>`.

### Theoretical Perspective
The `Scheduled` event is emitted by the scheduler after binding succeeds. If scheduling fails, you will see `FailedScheduling`, and the event message will contain the reason for Filter failure (e.g., `0/3 nodes are available: 3 Insufficient cpu`).

This is the most direct "paper trail" for troubleshooting scheduling problems.

---

## Step 8: Observe the Effect of Taints and Tolerations on Scheduling

**1. Taint a node first:**
```bash
# Check node names first
kubectl get nodes

# Apply a taint to a node (replace <node-name>)
kubectl taint nodes <node-name> lab=no-schedule:NoSchedule
```

**2. Create a Pod without a toleration:**
```bash
kubectl run no-tol-pod --image=nginx:alpine --restart=Never
kubectl get pod no-tol-pod -o wide
```

**What you should see:** If the cluster has other untainted nodes, the Pod will be scheduled to other nodes. If all nodes are tainted, the Pod will remain in `Pending`.

**3. Create a Pod with a toleration:**
```bash
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: with-tol-pod
spec:
  tolerations:
    - key: "lab"
      operator: "Equal"
      value: "no-schedule"
      effect: "NoSchedule"
  containers:
    - name: nginx
      image: nginx:alpine
EOF

kubectl get pod with-tol-pod -o wide
```

**What you should see:** `with-tol-pod` can be scheduled to the tainted node.

### Theoretical Perspective
The `TaintToleration` plugin in the Filter phase checks: for each taint on the node, does the Pod have a matching toleration? Matching rules:
- `operator: Equal` requires `key` and `value` to match exactly
- `operator: Exists` only requires `key` to exist (`value` can be empty)
- `effect` must match (`NoSchedule` / `PreferNoSchedule` / `NoExecute`)

`NoSchedule` is a **hard constraint**: if there is no matching toleration, Filter directly rejects the node. `PreferNoSchedule` is a **soft constraint**: Filter does not reject, but Score gives a lower score.

---

## Step 9: Observe Resource Requests' Hard Constraints on Scheduling

**Command:**
```bash
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: huge-pod
spec:
  containers:
    - name: nginx
      image: nginx:alpine
      resources:
        requests:
          cpu: "100"
          memory: "100Gi"
EOF

kubectl get pod huge-pod -o wide
kubectl describe pod huge-pod | grep -A 10 "Events"
```

**What you should see:** The Pod remains in `Pending`, and the Events show `Insufficient cpu` / `Insufficient memory`.

### Theoretical Perspective
The `NodeResourcesFit` plugin in the Filter phase checks:

$$\text{node.Allocatable} - \text{node.Requested} \ge \text{pod.Requests}$$

If no node satisfies this, the Pod is unschedulable.

> **Note:** The scheduler **only** looks at `Requests`, not `Limits`. `Limits` only affect runtime QoS and eviction, not scheduling decisions.

---

## Step 10: View the Scheduler's Internal State (Advanced)

**Command:**
```bash
kubectl get --raw /metrics | grep scheduler
```

**What you should see:** A series of scheduler-related Prometheus metrics, such as `scheduler_pending_pods`, `scheduler_schedule_attempts_total`, etc.

### Theoretical Perspective
These metrics expose the scheduler's internal queue state:
- `scheduler_pending_pods{queue="active"}`: Number of Pods in the active queue
- `scheduler_pending_pods{queue="unschedulable"}`: Number of Pods in the unschedulable queue
- `scheduler_schedule_attempts_total{result="scheduled"}`: Cumulative successful schedulings
- `scheduler_schedule_attempts_total{result="unschedulable"}`: Cumulative scheduling failures

This is key data for observing scheduler behavior at the architect level.

---

## Step 11: Clean Up Lab Resources

**Command:**
```bash
kubectl delete pod lab-pod no-tol-pod with-tol-pod huge-pod --ignore-not-found
kubectl taint nodes <node-name> lab=no-schedule:NoSchedule-
```

---

## Architecture-Level Summary

The complete communication chain of `kube-scheduler` is:

```text
kubelet (watches /etc/kubernetes/manifests/kube-scheduler.yaml)
    │
    ▼
kube-scheduler Pod starts
    │
    ├── Reads /etc/kubernetes/scheduler.conf (kubeconfig, CN=system:kube-scheduler)
    │
    ├── Watches API Server: Pods with spec.nodeName == ""
    │
    ├── Scheduling Queue (activeQ / unschedulableQ / backoffQ)
    │
    ├── Scheduling Cycle (serial):
    │     PreFilter → Filter (NodeResourcesFit, TaintToleration, NodeAffinity, ...)
    │     → PostFilter (if no feasible node) → PreScore → Score → NormalizeScore
    │     → Reserve
    │
    └── Binding Cycle (concurrent):
          PreBind → Bind (writes spec.nodeName via binding subresource) → PostBind
```

### Core Understanding
1. **Stateless Decision-Maker:** The scheduler is a stateless decision-maker; all state is in the API Server.
2. **Two-Stage Decisions:** Scheduling decisions are two-stage: **Filter** is a hard constraint (feasible/infeasible), **Score** is a soft preference (ranking).
3. **Pluggable Framework:** "Pluggable algorithm" = Scheduling Framework plugins; each plugin registers at one or more extension points, invoked in configuration order.
4. **Secure Communication:** Communication relies entirely on `kubeconfig` + RBAC; the scheduler does not directly access `etcd`.
5. **Resilient Retries:** Unschedulable Pods are not "stuck"; they enter the backoff queue and are retried with exponential backoff.

---

## Next Steps for Further Exploration
You can now continue to explore in depth:
- Modify `scheduler-config.yaml` to disable a plugin and observe changes in scheduling behavior.
- Use `--v=5` to view the scheduler's detailed decision logs.