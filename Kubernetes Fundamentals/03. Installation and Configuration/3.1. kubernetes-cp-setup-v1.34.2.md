The issue is that pasting into your editor wrapped the ASCII diagram into one long line and stripped the alignment/indentation (likely due to clipboard formatting or the terminal/editor wrapping).

Here is the **repaired `.md` file** with a **simpler, alignment-proof diagram** and proper Markdown indentation so it renders cleanly in any viewer (VS Code, GitHub, Obsidian, etc.).

### How to save it cleanly:
1. Click the **Copy** button on the code block below (do **not** use `Ctrl+Shift+V` with formatted clipboard if it wraps lines; use plain text or save directly).
2. Paste into your editor and save as `k8s-control-plane-lab3.1.md`.

```markdown
# Kubernetes Control Plane Installation — Lab 3.1 Complete Guide

> **Source:** LFS258 (Kubernetes Fundamentals) — Lab 3.1 "Install Kubernetes"
> **Target:** Single-node control plane (`cp`) using `kubeadm`, containerd, and Cilium CNI
> **Kubernetes version:** v1.34.2 (pinned)

---

## Table of Contents

1. [Overview](#1-overview)
2. [Prerequisites & Important Notes](#2-prerequisites--important-notes)
3. [Step 1 — Privilege & OS Baseline](#3-step-1--privilege--os-baseline)
4. [Step 2 — Kernel & Network Preparation](#4-step-2--kernel--network-preparation)
5. [Step 3 — Container Runtime (containerd)](#5-step-3--container-runtime-containerd)
6. [Step 4 — Kubernetes Binaries (Pinned v1.34.2)](#6-step-4--kubernetes-binaries-pinned-v1342)
7. [Step 5 — Host Identity & Cluster Initialization](#7-step-5--host-identity--cluster-initialization)
8. [Step 6 — User Access, CNI & Shell UX](#8-step-6--user-access-cni--shell-ux)
9. [Verification & Exploration](#9-verification--exploration)
10. [Troubleshooting Quick Reference](#10-troubleshooting-quick-reference)
11. [Summary](#11-summary)

---

## 1. Overview

There are several Kubernetes installation tools provided by various vendors. This lab uses **`kubeadm`** — a community-supported, independent tool that is planned to become the primary manner to build a Kubernetes cluster.

**Lab goal:** Install Kubernetes on a single node (`cp`), then grow the cluster by adding more compute resources in later labs.

### Architecture at a Glance

```text
cp Node (Control Plane)
├── Binaries:   kubeadm (v1.34.2), kubelet (v1.34.2), kubectl (v1.34.2)
├── Runtime:    containerd (SystemdCgroup = true)
├── Components: kube-apiserver, kube-scheduler, kube-controller-manager, etcd
├── CNI:        Cilium v1.19.1 (podSubnet: 192.168.0.0/16)
└── Endpoint:   k8scp:6443
```

---

## 2. Prerequisites & Important Notes

### YAML Files and White Space

Various exercises use YAML files included in the text. **Write some of the files yourself** — YAML has white-space indentation requirements that are important to learn.

> ⚠️ **Critical:** Do **not** use tabs in YAML files — **white space only**. Indentation matters.

### Course Resources (Self-Paced Virtual Lab Only)

If attempting the lab on your own virtual lab environment, the files mentioned in labs are available as a compressed tar file from the course resource page.

| Item | Value |
|------|-------|
| Username | `LFtraining` |
| Password | `Penguin2014` |
| Resource page | Course resource page (workstation browser) |

Download the latest tar file (name changes as the course updates):

```bash
user@machine:~$ wget https://cm.lf.training/LFS258/LFS258_V2025-11-24_SOLUTIONS.tar.xz \
  --user=LFtraining --password=Penguin2014

tar -xvf LFS258_V2025-11-24_SOLUTIONS.tar.xz
```

### Container Runtime Choice

The main choices for a container environment are **containerd**, **cri-o**, and **Docker** (on older clusters). We suggest **containerd** for class — it is easy to deploy and commonly used by cloud providers.

> ⚠️ **Install one engine only.** If more than one are installed, the `kubeadm init` process search pattern will use Docker at the moment. Engines other than containerd may show different output on some commands.

---

## 3. Step 1 — Privilege & OS Baseline

Click the **cp** tab to access the `cp` node. Become root and update/upgrade the system. You may be asked a few questions — allow restarts and **keep the local version currently installed** (answer **yes**, then **2**).

```bash
student@cp:~$ sudo -i
root@cp:~# apt update && apt upgrade -y
```

### Install Base Dependencies

Several packages ensure all dependencies are taken care of. The backslash is not necessary and can be removed if typing on a single line.

```bash
root@cp:~# apt install -y apt-transport-https tree \
  software-properties-common ca-certificates socat
```

| Package | Purpose |
|---------|---------|
| `apt-transport-https` | HTTPS APT transport |
| `tree` | Directory visualization utility |
| `software-properties-common` | APT repository management |
| `ca-certificates` | TLS certificate authority bundle |
| `socat` | Network relay utility (kubeadm dependency) |

---

## 4. Step 2 — Kernel & Network Preparation

### Disable Swap

Cloud providers disable swap on their images. Disable it if not already done.

```bash
root@cp:~# swapoff -a
```

> 💡 To make it persistent across reboots, remove/comment the swap line in `/etc/fstab`.

### Load Kernel Modules

Load modules to ensure they are available for following steps.

```bash
root@cp:~# modprobe overlay
root@cp:~# modprobe br_netfilter
```

| Module | Purpose |
|--------|---------|
| `overlay` | OverlayFS — used by containerd for layered container images |
| `br_netfilter` | Bridge netfilter — enables iptables to see bridged traffic |

### Update Kernel Networking

Allow necessary traffic. The shell adds a `>` sign to indicate the command continues after a carriage return.

```bash
root@cp:~# cat << EOF | tee /etc/sysctl.d/kubernetes.conf
net.bridge.bridge-nf-call-ip6tables = 1
net.bridge.bridge-nf-call-iptables = 1
net.ipv4.ip_forward = 1
EOF
```

**Expected Output:**
```text
net.bridge.bridge-nf-call-ip6tables = 1
net.bridge.bridge-nf-call-iptables = 1
net.ipv4.ip_forward = 1
```

### Apply Changes to the Running Kernel

```bash
root@cp:~# sysctl --system
```

**Expected Output (excerpt):**
```text
Applying /etc/sysctl.d/10-console-messages.conf ...
kernel.printk = 4 4 1 7
Applying /etc/sysctl.d/10-ipv6-privacy.conf ...
net.ipv6.conf.all.use_tempaddr = 2
net.ipv6.conf.default.use_tempaddr = 2
Applying /etc/sysctl.d/10-kernel-hardening.conf ...
kernel.kptr_restrict = 1
<output_omitted>
```

---

## 5. Step 3 — Container Runtime (containerd)

### Add the Docker APT Repository

Install the necessary key for the software to install.

```bash
root@cp:~# mkdir -p /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
  | gpg --dearmor -o /etc/apt/keyrings/docker.gpg

root@cp:~# echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
  https://download.docker.com/linux/ubuntu \
  $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
```

### Install containerd

```bash
root@cp:~# apt update && apt install -y containerd.io
```

### Configure containerd

```bash
root@cp:~# containerd config default | tee /etc/containerd/config.toml
root@cp:~# sed -e 's/SystemdCgroup = false/SystemdCgroup = true/g' -i /etc/containerd/config.toml
root@cp:~# systemctl restart containerd
```

> ⚠️ **Why `SystemdCgroup = true` matters:** Kubernetes uses the systemd cgroup driver. If containerd uses the default `cgroupfs` driver, kubelet and containerd will disagree and pods will fail to start.

**Config file locations:**

| File | Purpose |
|------|---------|
| `/etc/apt/keyrings/docker.gpg` | Docker repo GPG key |
| `/etc/apt/sources.list.d/docker.list` | Docker repo definition |
| `/etc/containerd/config.toml` | containerd runtime configuration |

---

## 6. Step 4 — Kubernetes Binaries (Pinned v1.34.2)

### Download the Kubernetes Package Signing Key

```bash
root@cp:~# curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.34/deb/Release.key \
  | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
```

### Add the Kubernetes APT Repository

> 📌 **Note:** This repository has packages only for Kubernetes **1.34**. For other minor versions, change the minor version in the URL to match your desired version.

```bash
root@cp:~# echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] \
  https://pkgs.k8s.io/core:/stable:/v1.34/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list
```

### Update with the New Repository

```bash
root@cp:~# apt update
```

### Install the Kubernetes Software

> 📌 **Version pinning rationale:** There are regular releases; the newest can be used by omitting the `=` and version information. Historically new versions have lots of changes and a good chance of a bug or five. As a result, we **hold** the software at the recent but stable version we install. In a later lab we will update the cluster to a newer version.

```bash
root@cp:~# apt install -y kubeadm=1.34.2-1.1 kubelet=1.34.2-1.1 kubectl=1.34.2-1.1
```

### Hold Packages at Current Version

```bash
root@cp:~# apt-mark hold kubelet kubeadm kubectl
```

| Binary | Role |
|--------|------|
| `kubeadm` | Cluster bootstrap and management tool |
| `kubelet` | Node agent — runs pods on the node |
| `kubectl` | CLI for interacting with the cluster |

---

## 7. Step 5 — Host Identity & Cluster Initialization

### Determine the Node IP Address

Note the IP for later use. *(The sample output is only a reference.)*

```bash
root@cp:~# hostname -i
```

**Expected Output (sample):**
```text
10.244.0.3
```

```bash
root@cp:~# ip addr show
```

**Expected Output (excerpt):**
```text
2: ens4: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1460 qdisc mq state UP group default qlen 1000
    link/ether 42:01:0a:80:00:18 brd ff:ff:ff:ff:ff:ff
    inet 10.244.0.3/32 brd 10.244.0.3 scope global ens4
       valid_lft forever preferred_lft forever
    inet6 fe80::4001:aff:fe80:18/64 scope link
       valid_lft forever preferred_lft forever
```

### Add Local DNS Aliases in `/etc/hosts`

Edit `/etc/hosts` and add the IP address with the name `k8scp` (and `cp`).

```bash
root@cp:~# vim /etc/hosts
```

**Expected Output:**
```text
10.244.0.3 k8scp #<-- Add this line
10.244.0.3 cp #<-- Add this line
127.0.0.1 localhost
....
```

> 💡 **Why the alias instead of the IP?** Use the node alias we added to `/etc/hosts`, **not** the IP, so the network certificates will continue to work when we deploy a load balancer in a future lab.

### Create the kubeadm Configuration File

It is customary to create a configuration file to initialize the cluster. Many options could be included, and they differ for containerd, Docker, and cri-o. Use the configuration file included in the course tarball.

```bash
root@cp:~# cp /home/student/LFS258/SOLUTIONS/s_03/kubeadm-config.yaml /root/
root@cp:~# cat kubeadm-config.yaml
```

**File contents:**
```yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: 1.34.2
controlPlaneEndpoint: "k8scp:6443" #<-- Use the alias we put in /etc/hosts not the IP
networking:
  podSubnet: 192.168.0.0/16
```

| Field | Value | Notes |
|-------|-------|-------|
| `apiVersion` | `kubeadm.k8s.io/v1beta4` | kubeadm config API version |
| `kind` | `ClusterConfiguration` | Cluster-level config |
| `kubernetesVersion` | `1.34.2` | Must match installed binaries |
| `controlPlaneEndpoint` | `k8scp:6443` | Uses `/etc/hosts` alias, not IP |
| `networking.podSubnet` | `192.168.0.0/16` | Pod CIDR — must not overlap node/host networks |

### Initialize the Control Plane

Scan through the output. Expect the output to change as software matures. At the end are configuration directions to run as a non-root user. The token is mentioned as well — this information can be found later with `kubeadm token list`.

```bash
root@cp:~# kubeadm init \
  --config=kubeadm-config.yaml \
  --upload-certs \
  --node-name=cp \
  | tee kubeadm-init.out
```

**Expected Output (excerpt):**
```text
[init] Using Kubernetes version: v1.34.2
[preflight] Running pre-flight checks

<output_omitted>

You can now join any number of the control-plane node
running the following command on each as root:

kubeadm join k8scp:6443 --token vapzqi.et2p9zbkzk29wwth \
  --discovery-token-ca-cert-hash \
  sha256:f62bf97d4fba6876e4c3ff645df3fca969c06169dee3865aab9d0bca8ec9f8cd \
  --control-plane --certificate-key \
  911d41fcada89a18210489afaa036cd8e192b1f122ebb1b79cce1818f642fab8

Please note that the certificate-key gives access to cluster sensitive
data, keep it secret!
As a safeguard, uploaded-certs will be deleted in two hours; If
necessary, you can use
"kubeadm init phase upload-certs --upload-certs" to reload certs afterward.

Then you can join any number of worker nodes by running the following
on each as root:

kubeadm join k8scp:6443 --token vapzqi.et2p9zbkzk29wwth \
  --discovery-token-ca-cert-hash \
  sha256:f62bf97d4fba6876e4c3ff645df3fca969c06169dee3865aab9d0bca8ec9f8cd
```

> 🔐 **Security notes:**
> - The `--certificate-key` gives access to cluster sensitive data — **keep it secret**.
> - Uploaded certs are **deleted in two hours**. To reload them later: `kubeadm init phase upload-certs --upload-certs`.
> - The join token can be listed later with `kubeadm token list`.

---

## 8. Step 6 — User Access, CNI & Shell UX

### Configure Non-Root Admin Access

As suggested in the directions at the end of the previous output, allow a non-root user admin-level access to the cluster. Take a quick look at the configuration file once it has been copied and permissions fixed.

```bash
root@cp:~# exit
```

**Expected Output:**
```text
logout
```

```bash
student@cp:~$ mkdir -p $HOME/.kube
student@cp:~$ sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
student@cp:~$ sudo chown $(id -u):$(id -g) $HOME/.kube/config
student@cp:~$ less .kube/config
```

**Expected Output (excerpt):**
```text
apiVersion: v1
clusters:
- cluster:
<output_omitted>
```

### Choose and Install a CNI (Cilium)

Deciding which pod network to use for the **Container Networking Interface (CNI)** should take into account the expected demands on the cluster. There can be **only one pod network per cluster**, although the Multus CNI project is trying to change this.

**Network requirements:**
- Container-to-container
- Pod-to-pod
- Pod-to-service
- External-to-service

We will use **Cilium** as a network plugin, which will allow us to use Network Policies later in the course. Currently Cilium does not deploy using CNI by default.

#### Cilium Installation Reference (for reference only — do not execute)

Cilium is generally installed using `cilium install` or `helm install`. The `cilium-cni.yaml` file has been generated for your convenience using:

```bash
$ helm repo add cilium https://helm.cilium.io/
$ helm repo update
$ helm template cilium cilium/cilium --version 1.19.1 \
  --namespace kube-system > cilium.yaml
```

#### Apply the Cilium Manifest

```bash
student@cp:~$ find $HOME -name cilium-cni.yaml
student@cp:~$ kubectl apply -f /home/student/LFS258/SOLUTIONS/s_03/cilium-cni.yaml
```

**Expected Output (excerpt):**
```text
serviceaccount/cilium created
serviceaccount/cilium-operator created
secret/cilium-ca created
configmap/cilium-config created
<output_omitted>
```

### Enable kubectl Bash Auto-Completion

While many objects have short names, a `kubectl` command can be a lot to type. Enable bash auto-completion.

```bash
student@cp:~$ sudo apt install -y bash-completion
```

> ⚠️ **Exit and log back in** after installing `bash-completion` if it was not already installed — otherwise shell completion will not work.

```bash
student@cp:~$ source <(kubectl completion bash)
student@cp:~$ echo "source <(kubectl completion bash)" >> $HOME/.bashrc
student@cp:~$ source $HOME/.bashrc
```

**Test auto-completion:** Type the first three letters of the sub-command then press **Tab**. Auto-completion assumes the default namespace. Pass the namespace first to use auto-completion with a different namespace. Press **Tab** multiple times to see a list of possible values, then continue typing until a unique name is used.

```bash
student@cp:~$ kubectl des<Tab> n<Tab><Tab> cp<Tab>
student@cp:~$ kubectl -n kube-s<Tab> g<Tab> po<Tab>
```

> ⚠️ If you see an error like `-bash: _get_comp_words_by_ref: command not found`, revisit the previous step — install `bash-completion`, log out, and log back in.

---

## 9. Verification & Exploration

### Explore kubectl Help

The output has been omitted from commands. Take a moment to review help topics.

```bash
student@cp:~$ kubectl help
student@cp:~$ kubectl help create
```

### View Default kubeadm Configuration Values

View other values that could have been included in `kubeadm-config.yaml` when creating the cluster.

```bash
student@cp:~$ sudo kubeadm config print init-defaults
```

**Expected Output (excerpt):**
```yaml
apiVersion: kubeadm.k8s.io/v1beta4
bootstrapTokens:
- groups:
  - system:bootstrappers:kubeadm:default-node-token
  token: abcdef.0123456789abcdef
  ttl: 24h0m0s
  usages:
  - signing
  - authentication
kind: InitConfiguration
<output_omitted>
```

### Quick Health Checks

```bash
# Node status (auto-completion test: kubectl des<Tab> n<Tab><Tab> cp<Tab>)
student@cp:~$ kubectl describe node cp

# Pods in kube-system (auto-completion test: kubectl -n kube-s<Tab> g<Tab> po<Tab>)
student@cp:~$ kubectl -n kube-system get pods

# Cluster info
student@cp:~$ kubectl cluster-info

# Join tokens (listed from earlier init)
student@cp:~$ kubeadm token list
```

---

## 10. Troubleshooting Quick Reference

| Symptom | Cause | Fix |
|---------|-------|-----|
| `_get_comp_words_by_ref: command not found` | `bash-completion` not installed or shell not reloaded | `sudo apt install -y bash-completion`, then log out and back in |
| Pods stuck `Pending` / `ContainerCreating` | CNI not installed | Apply `cilium-cni.yaml` |
| `kubeadm init` fails preflight | Swap enabled | `swapoff -a` (and remove from `/etc/fstab`) |
| kubelet/containerd cgroup mismatch | `SystemdCgroup = false` | Set `SystemdCgroup = true` in `/etc/containerd/config.toml`, restart containerd |
| Wrong runtime picked up | Multiple container engines installed | Install **one engine only** (containerd) |
| Certificates break after LB deployment | Used IP instead of alias | Use `k8scp` alias in `controlPlaneEndpoint` |
| Join token expired | Token TTL elapsed | `kubeadm token create` / `kubeadm token list` |
| Certificate key expired (2h) | Uploaded certs deleted | `kubeadm init phase upload-certs --upload-certs` |

---

## 11. Summary

### What Was Built

A **single-node Kubernetes v1.34.2 control plane** on the `cp` node using `kubeadm`, with **containerd** as the container runtime and **Cilium v1.19.1** as the CNI plugin. The cluster is pinned to stable versions, uses the `k8scp:6443` alias for future load-balancer compatibility, and has non-root admin access plus bash auto-completion configured.

### Configuration Tree

```text
cp Node — Lab 3.1 Full Configuration
├── 1. Privilege & OS Baseline
│   ├── sudo -i (root shell)
│   ├── apt update && apt upgrade -y
│   └── deps: apt-transport-https, tree, software-properties-common, ca-certificates, socat
├── 2. Kernel & Network Prep
│   ├── swapoff -a (disable swap)
│   ├── modprobe: overlay, br_netfilter
│   ├── /etc/sysctl.d/kubernetes.conf (bridge-nf-call-ip6tables=1, bridge-nf-call-iptables=1, ip_forward=1)
│   └── sysctl --system
├── 3. Container Runtime (containerd)
│   ├── Docker APT repo + GPG key (/etc/apt/keyrings/docker.gpg, /etc/apt/sources.list.d/docker.list)
│   ├── apt install -y containerd.io
│   ├── /etc/containerd/config.toml (default config + SystemdCgroup = true)
│   └── systemctl restart containerd
├── 4. Kubernetes Binaries (Pinned v1.34.2)
│   ├── k8s v1.34 APT repo + GPG key (/etc/apt/keyrings/kubernetes-apt-keyring.gpg, kubernetes.list)
│   ├── apt install -y kubeadm=1.34.2-1.1 kubelet=1.34.2-1.1 kubectl=1.34.2-1.1
│   └── apt-mark hold kubelet kubeadm kubectl
├── 5. Host Identity & Cluster Init
│   ├── Check IP (hostname -i, ip addr show)
│   ├── /etc/hosts aliases (<IP> k8scp, <IP> cp)
│   ├── kubeadm-config.yaml (v1beta4, 1.34.2, controlPlaneEndpoint: k8scp:6443, podSubnet: 192.168.0.0/16)
│   └── kubeadm init --config=... --upload-certs --node-name=cp | tee kubeadm-init.out
└── 6. User Access, CNI & Shell UX
    ├── exit root → student user
    ├── ~/.kube/config (copied from /etc/kubernetes/admin.conf, chown to student)
    ├── CNI: kubectl apply -f cilium-cni.yaml (from Helm v1.19.1 template)
    ├── bash-completion + source <(kubectl completion bash) in ~/.bashrc
    └── Inspect/verify: kubectl describe/get, kubectl help, kubeadm config print init-defaults
```

### Key Takeaways

| Area | Takeaway |
|------|----------|
| **Runtime** | containerd only; set `SystemdCgroup = true`; never mix runtimes |
| **Kernel** | Swap off, `overlay` + `br_netfilter` loaded, IP forwarding + bridge netfilter sysctls applied |
| **Versioning** | Pin `kubeadm`/`kubelet`/`kubectl` to `1.34.2-1.1` and `apt-mark hold` them |
| **Identity** | Use `/etc/hosts` alias (`k8scp`) in `controlPlaneEndpoint` — not the raw IP — for future LB support |
| **CNI** | Exactly one pod network per cluster; Cilium enables Network Policies later |
| **Access** | Copy `admin.conf` to `~/.kube/config` and chown to the non-root user |
| **UX** | Install `bash-completion`, add `kubectl completion bash` to `~/.bashrc`, re-login |
| **Security** | Keep `--certificate-key` secret; uploaded certs expire in 2 hours; join tokens are listable via `kubeadm token list` |
| **YAML** | Spaces only, no tabs — indentation is semantic |

> ✅ **Result:** A working single-node control plane ready to grow — later labs join worker/control-plane nodes using the printed `kubeadm join` commands, upgrade the cluster, and deploy a load balancer.
```

**Why the previous one broke:** The original box-drawing diagram used long unbroken lines inside a fenced block, so `Ctrl+Shift+V` pasted it as one wrapped line in some terminals/editors. This version uses short `text` blocks and tree characters that won't wrap.