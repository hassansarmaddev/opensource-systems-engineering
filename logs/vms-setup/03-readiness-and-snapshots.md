# Part 3: Pre-Flight Readiness Verification & Cluster Snapshots

This guide covers the third phase of building the local **Kubernetes (LFS258)** lab: validating that swap, kernel modules, `sysctl` forwarding rules, hostnames, static IPs, and DNS resolution are properly configured across all three cluster nodes, followed by taking synchronized **`pre-k8s-ready`** snapshots before installing Kubernetes binaries.

---

## Table of Contents
1. [Cluster Pre-Flight Readiness Script (`chk.sh`)](#1-cluster-pre-flight-readiness-script-chksh)
2. [Troubleshooting Swap & Masking `swap.img.swap`](#2-troubleshooting-swap--masking-swapimgswap)
3. [Verifying Expected Pre-Flight Output](#3-verifying-expected-pre-flight-output)
4. [Understanding Full Clone vs. Linked Clone Icons in VMware](#4-understanding-full-clone-vs-linked-clone-icons-in-vmware)
5. [Taking Synchronized Pre-Kubernetes Snapshots (`pre-k8s-ready`)](#5-taking-synchronized-pre-kubernetes-snapshots-pre-k8s-ready)
6. [How to Roll Back & Reset Your Cluster During LFS258 Labs](#6-how-to-roll-back--reset-your-cluster-during-lfs258-labs)

---

## 1. Cluster Pre-Flight Readiness Script (`chk.sh`)

Before installing `containerd`, `kubeadm`, `kubelet`, and `kubectl`, run a comprehensive pre-flight check across **`k8s-cp`** (`192.168.15.10`), **`k8s-worker-1`** (`192.168.15.11`), and **`k8s-worker-2`** (`192.168.15.12`) to catch any subtle OS or networking misconfigurations early.

### Create and Run `chk.sh` on All 3 Nodes
```bash
cat <<'EOF' > ~/chk.sh
#!/usr/bin/env bash

echo "=== 1. HOSTNAME & STATIC IP ==="
hostname && ip -4 -brief addr show ens33

echo -e "
=== 2. CPU & RAM (kubeadm requires >=2 CPUs, >=2GB RAM) ==="
nproc && free -h | grep -E "Mem:|Swap:"

echo -e "
=== 3. SWAP CHECK (Must be empty & commented in /etc/fstab) ==="
swapon --show
grep -i swap /etc/fstab

echo -e "
=== 4. KERNEL MODULES (overlay & br_netfilter must appear) ==="
lsmod | grep -E "overlay|br_netfilter"

echo -e "
=== 5. SYSCTL PARAMETERS (All 3 must equal 1) ==="
sysctl net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward

echo -e "
=== 6. CLUSTER NAME RESOLUTION & INTERNET ==="
ping -c 1 -W 2 k8s-cp >/dev/null && echo "k8s-cp: OK" || echo "k8s-cp: FAIL"
ping -c 1 -W 2 k8s-worker-1 >/dev/null && echo "k8s-worker-1: OK" || echo "k8s-worker-1: FAIL"
ping -c 1 -W 2 k8s-worker-2 >/dev/null && echo "k8s-worker-2: OK" || echo "k8s-worker-2: FAIL"
ping -c 1 -W 2 google.com >/dev/null && echo "Internet/DNS: OK" || echo "Internet/DNS: FAIL"
EOF

chmod +x ~/chk.sh
./chk.sh
```

---

## 2. Troubleshooting Swap & Masking `swap.img.swap`

### Common Issue: Swap Re-Enabling on Ubuntu (`/swap.img`)
If `free -h` or `swapon --show` reports active swap (such as `/swap.img file 3.8G`), `kubelet` will fail to start during `kubeadm init` or `kubeadm join` unless swap is completely disabled and masked in `systemd`.

### Permanent Fix (Run on Any Node Showing Active Swap)
```bash
sudo swapoff -a
sudo sed -i '/swap/s/^/#/' /etc/fstab
sudo systemctl mask swap.img.swap
```

### Confirm Swap Is Disabled
```bash
free -h | grep Swap && swapon --show && grep swap /etc/fstab
```
* `free -h` must output `Swap: 0B 0B 0B`.
* `swapon --show` must return **empty output**.
* `/etc/fstab` must show the swap entry commented out (`#/swap.img none swap sw 0 0`).

---

## 3. Verifying Expected Pre-Flight Output

Every node (`k8s-cp`, `k8s-worker-1`, and `k8s-worker-2`) must satisfy all six criteria before proceeding to Kubernetes installation:

| Check | Expected Result | Why `kubeadm` / Certification Labs Require It |
| :--- | :--- | :--- |
| **1. Hostname & IP** | `k8s-cp` (`.10`), `k8s-worker-1` (`.11`), `k8s-worker-2` (`.12`) | `kubelet` registers each node by hostname; static IPs prevent API endpoint breaks across reboots. |
| **2. CPU & RAM** | `2` CPUs, `~3.3–3.8Gi` Mem, **`Swap: 0B`** | `kubeadm init` fails pre-flight checks if CPU `< 2` or RAM `< 1700 MB`. |
| **3. Swap Check** | `swapon --show` prints **nothing**; `/etc/fstab` line starts with **`#`** | `kubelet` refuses to run with active swap by default. |
| **4. Kernel Modules** | Both **`overlay`** and **`br_netfilter`** listed in `lsmod` | `overlay` enables container filesystem layers; `br_netfilter` allows `iptables` to inspect bridged Pod traffic. |
| **5. Sysctl Rules** | All three parameters print **`= 1`** | Enables packet forwarding across nodes and ensures CNI plugins and Services route traffic properly. |
| **6. Connectivity** | All four checks print **`OK`** | Confirms `/etc/hosts` resolves all peer hostnames and NAT gateway `192.168.15.2` routes external container image pulls. |

---

## 4. Understanding Full Clone vs. Linked Clone Icons in VMware

In VMware Workstation Pro's Library sidebar, you may notice two slightly different VM icons:
* **Two overlapping squares (`ubuntuk8s-base`, `k8s-cp`):** Indicates a standalone VM or **Full Clone** with its own independent `.vmdk` virtual disk.
* **Three overlapping squares (`k8s-worker-1`, `k8s-worker-2`):** Indicates a **Linked Clone** referencing the read-only base disk from `ubuntuk8s-base`.

> **Note:** Both Full Clones and Linked Clones perform identically in networking, snapshots, CPU, RAM, and Kubernetes behavior. Because VMware virtual disks are thin-provisioned by default, a Full Clone only consumes the actual OS footprint (~4–5 GB) rather than the full 30 GB maximum size.

---

## 5. Taking Synchronized Pre-Kubernetes Snapshots (`pre-k8s-ready`)

Once all three nodes pass `./chk.sh`, create a clean baseline snapshot on each VM **while powered off** so you have an instant, known-good restore point before installing Kubernetes packages.

### Step 1: Power Off All 3 Nodes Cleanly
Run the following command in all three SSH sessions (`k8s-cp`, `k8s-worker-1`, `k8s-worker-2`):
```bash
sudo shutdown -h now
```
*(Do **not** reset `/etc/machine-id` at this stage—each node already has its own unique hostname and static IP.)*

### Step 2: Take the `pre-k8s-ready` Snapshot on Each VM
1. **Control Plane (`k8s-cp`):**
   * Right-click **`k8s-cp`** -> **Snapshot -> Take Snapshot...**
   * **Name:** `pre-k8s-ready`
   * **Description:** `Static IP 192.168.15.10, swap disabled & masked, k8s kernel modules ready`
   * Click **Take Snapshot**.
2. **Worker Node 1 (`k8s-worker-1`):**
   * Right-click **`k8s-worker-1`** -> **Snapshot -> Take Snapshot...**
   * **Name:** `pre-k8s-ready`
   * **Description:** `Static IP 192.168.15.11, swap disabled & masked, k8s kernel modules ready`
   * Click **Take Snapshot**.
3. **Worker Node 2 (`k8s-worker-2`):**
   * Right-click **`k8s-worker-2`** -> **Snapshot -> Take Snapshot...**
   * **Name:** `pre-k8s-ready`
   * **Description:** `Static IP 192.168.15.12, swap disabled & masked, k8s kernel modules ready`
   * Click **Take Snapshot**.

### Why Use Identical Snapshot Names Across All 3 Nodes?
* Snapshots are stored inside each VM's individual directory (`C:\VMs\Labs\k8s-cp\`, etc.), so identical names never collide.
* Because Kubernetes control-plane (`etcd`) and worker nodes track shared cluster state, giving all three VMs the exact same milestone name (`pre-k8s-ready`) ensures you always roll back all three nodes to the exact same synchronized state.

---

## 6. How to Roll Back & Reset Your Cluster During LFS258 Labs

Whenever you want to practice `kubeadm init` from scratch or recover from a broken lab:
1. Power off **`k8s-cp`**, **`k8s-worker-1`**, and **`k8s-worker-2`**.
2. On each VM, right-click -> **Snapshot -> Revert to Snapshot: `pre-k8s-ready`** (or open **Snapshot Manager** with `Ctrl + M`, select `pre-k8s-ready`, and click **Go To**).
3. Power all three VMs back on—every node returns immediately to `192.168.15.10`, `.11`, and `.12` with swap disabled, kernel modules loaded, and NAT networking intact.

> **Pro Tip for LFS258:** After installing `containerd`, `kubeadm`, `kubelet`, and `kubectl` matching your LFS258 course version—right before running `kubeadm init`—take one additional synchronized snapshot named **`k8s-binaries-installed`** so you can reset clusters in seconds without re-downloading packages.
