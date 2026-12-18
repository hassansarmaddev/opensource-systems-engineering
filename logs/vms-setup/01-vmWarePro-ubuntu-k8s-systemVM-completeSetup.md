# Local Kubernetes (LFS258) & Linux System Administration Home Lab Setup

A complete, step-by-step reference guide for building a zero-cost, multi-node local lab environment on **Windows 11 Home/Pro** using **VMware Workstation Pro** and **Ubuntu 26.04.1 LTS Server**.

This architecture provides full root, kernel, `systemd`, and virtual networking control comparable to cloud IaaS instances (such as Google Compute Engine), while returning 100% of host CPU, RAM, and GPU resources back to Windows whenever the virtual machines are powered off.

---

## Table of Contents
1. [Host Hardware & Architecture Overview](#1-host-hardware--architecture-overview)
2. [Downloading & Installing VMware Workstation Pro (Free)](#2-downloading--installing-vmware-workstation-pro-free)
3. [Downloading Ubuntu Server LTS ISO (and Why Not WSL)](#3-downloading-ubuntu-server-lts-iso-and-why-not-wsl)
4. [Host Directory Structure & OneDrive Best Practices](#4-host-directory-structure--onedrive-best-practices)
5. [Creating the Base Virtual Machine in VMware Workstation Pro](#5-creating-the-base-virtual-machine-in-vmware-workstation-pro)
6. [Installing Ubuntu 26.04.1 LTS Server (Step-by-Step)](#6-installing-ubuntu-26041-lts-server-step-by-step)
7. [Preparing the Golden Base Image & Dual Snapshots](#7-preparing-the-golden-base-image--dual-snapshots)
8. [Networking Modes & Remote Access Notes](#8-networking-modes--remote-access-notes)
9. [Next Steps: Linked Clones & Cluster Deployment](#9-next-steps-linked-clones--cluster-deployment)

---

## 1. Host Hardware & Architecture Overview

### Reference Host Specifications
* **OS:** Windows 11 Home / Pro (64-bit)
* **CPU:** Intel Core i7-14700K (20 cores / 28 threads)
* **Memory:** 32 GB DDR5 RAM
* **GPU:** NVIDIA RTX 5070 (untouched by headless VMs)

### Resource Allocation & Gaming/Host Impact
* **Per-VM Sizing:** `2 vCPUs`, `4096 MB (4 GB) RAM`, `30 GB` thin-provisioned split virtual disk.
* **Why 2 vCPUs & 4 GB RAM per node:** `kubeadm init` enforces a strict minimum of **2 CPUs** on the control-plane node. Allocating 4 GB RAM per node (12 GB total across 1 control-plane + 2 workers) provides ample headroom for `kube-apiserver`, `etcd`, CoreDNS, and CNI plugins (Calico/Cilium) while leaving ~20 GB of RAM free for Windows.
* **Resource Reclamation:** When VMs are shut down cleanly (**Shut Down Guest**, not *Suspend*), Windows reclaims **100% of CPU, RAM, and GPU resources** for gaming or desktop workloads. Only the used `.vmdk` storage footprint remains on the SSD.

---

## 2. Downloading & Installing VMware Workstation Pro (Free)

VMware Workstation Pro is free for personal, educational, and commercial use without requiring a purchased license key. Broadcom hosts the installer inside the Broadcom Support Portal rather than on the public `vmware.com` marketing pages.

### Step-by-Step Download Instructions
1. **Register / Log In:** Create a free account using any personal email address on the Broadcom Support Portal (`support.broadcom.com`).
2. **Select Division:** Ensure the top-left product division dropdown is set to **VMware Cloud Foundation**.
3. **Locate Free Downloads:** Open **My Downloads** in the left sidebar and click **HERE** in the banner reading *"Free Software Downloads available HERE"* (or navigate directly while logged in to `https://support.broadcom.com/group/ecx/productdownloads?subfamily=VMware%20Workstation%20Pro&freeDownloads=true`).
4. **Select Windows Release:** Choose **VMware Workstation Pro** for **Windows** (e.g., Workstation 25H2 / 26H1) and select the latest build.
5. **Unlock the Download Icon:** Click the **"Terms and Conditions"** text link itself to open and close the terms modal—this unlocks the **I agree** checkbox and the cloud download icon.
6. **Complete Export Compliance Verification:**
   * Fill in accurate personal name and home address details (automated verification blocks placeholder/fake addresses).
   * *Note on boilerplate text:* The compliance popup includes legacy enterprise wording referencing a "licensed company." Broadcom uses one universal form across its enterprise portal; personal home use on Windows Home/Pro is permitted under Broadcom's free licensing terms.

### Windows Installation Notes
* **Microsoft Visual C++ Redistributable Reboot:** During installation, Windows may prompt to restart to finish updating the Microsoft VC Redistributable runtime. This is a standard Microsoft library update—it does **not** alter BIOS settings, enable Hyper-V, or reserve RAM. Click **Yes** to reboot, then double-click the VMware `.exe` installer again after Windows restarts to complete setup.
* **Side Channel Mitigations Warning:** When running on Windows hosts with Virtualization-Based Security (VBS) or Hyper-V components active, VMware may warn that side-channel mitigations are enabled. For a trusted local lab, you can disable this overhead per VM under **VM -> Settings -> Options -> Advanced -> Check "Disable side channel mitigations for Hyper-V enabled hosts"**.

---

## 3. Downloading Ubuntu Server LTS ISO (and Why Not WSL)

### Why a Full VMware ISO Instead of the Windows Ubuntu App (WSL)
* **WSL (Windows Subsystem for Linux):** Great for everyday CLI commands, Git, Go/C++ compilation, and SSHing into remote machines, but it shares a single Microsoft-managed Linux kernel and host network stack.
* **VMware Workstation VM:** Provides full hardware virtualization with independent kernels, `systemd` init systems, swap controls, block devices, and isolated virtual NICs (`ens33`), matching production cloud servers and LFS258 lab environments.

### Choosing the Right Ubuntu Image
1. Visit the official Ubuntu Server download page (`ubuntu.com/download/server`) and click **Get Ubuntu Server**.
2. Download the latest **LTS (Long-Term Support)** `amd64` server ISO:
   * File: **`ubuntu-26.04.1-live-server-amd64.iso`**
   * **Why 64-bit (`amd64`):** Matches modern x86_64 host processors (such as the Intel Core i7-14700K).
   * **Why Server instead of Desktop:** Eliminates desktop GUI overhead, uses minimal RAM and disk space, and mirrors real-world Linux server administration.

---

## 4. Host Directory Structure & OneDrive Best Practices

### Critical Warning: Keep VMs Out of OneDrive
By default, VMware Workstation saves virtual machines inside `C:\Users\<user>\Documents\Virtual Machines\`. On Windows 11, `Documents` is frequently synced to **OneDrive**, which causes file locking on active `.vmdk` disks, breaks snapshots/linked clones, and rapidly consumes cloud storage quota.

### Standardized Local Folder Layout
Create a short, non-synced directory structure directly at the root of `C:\`:

```text
C:\VMs\
├── _ISOs\                  # Permanent storage for downloaded .iso installers
│   └── ubuntu-26.04.1-live-server-amd64.iso
├── Templates\              # Golden base VMs (never boot directly after snapshotting)
│   └── ubuntuk8s-base\
└── Labs\                   # Active linked clones and multi-node clusters
    ├── k8s-cp\
    ├── k8s-worker-1\
    └── k8s-worker-2\
```

### Configuring VMware Default Paths
1. Open VMware Workstation Pro -> **Edit -> Preferences -> Workspace**.
2. Set **Default location for virtual machines** to `C:\VMs\Labs`.
3. Optionally create matching folders (`Templates` and `Labs`) in VMware's left sidebar (**My Computer -> Right-click -> New Folder**).

---

## 5. Creating the Base Virtual Machine in VMware Workstation Pro

1. Click **Create a New Virtual Machine**.
2. **Configuration Type:** Select **Typical (recommended)** -> **Next**.
3. **Guest Operating System Installation:** Select **I will install the operating system later** -> **Next**.
   * *Why skip the ISO on this screen:* Selecting an Ubuntu ISO early triggers VMware's automated **Easy Install** script, which is designed for Ubuntu Desktop and frequently stalls on Ubuntu Server installers.
4. **Guest Operating System:** Select **Linux**, Version: **Ubuntu 64-bit** -> **Next**.
5. **Name & Location:**
   * **Virtual machine name:** `ubuntuk8s-base`
   * **Location:** `C:\VMs\Templates`
6. **Disk Capacity:**
   * **Maximum disk size:** `30 GB`
   * Select **Split virtual disk into multiple files** (thin-provisioned; starts around ~4–5 GB on disk and grows only as data is written).
7. **Customize Hardware (Before Finishing):**
   * **Memory:** `4096 MB` (4 GB)
   * **Processors:** `2` cores
   * **New CD/DVD (SATA):** Select **Use ISO image file** -> browse to `C:\VMs\_ISOs\ubuntu-26.04.1-live-server-amd64.iso` (ensure **Connect at power on** is checked).
   * **Network Adapter:** Leave on **NAT**.
   * **Options -> Advanced:** Check **Disable side channel mitigations for Hyper-V enabled hosts**.
8. Click **Close** -> **Finish**, then click **Power on this virtual machine**.

---

## 6. Installing Ubuntu 26.04.1 LTS Server (Step-by-Step)

1. **Boot Menu:** Highlight **Try or Install Ubuntu Server** and press **Enter**.
2. **Language & Keyboard:** Select **English** -> **Done**.
3. **Type of Installation:**
   * Choose **Ubuntu Server** (standard default) -> **Done**.
   * Leave **Search for third-party drivers** unchecked.
   * *Why not `Ubuntu Server (minimized)`:* Minimized strips out everyday admin utilities (`man`, `vim`, `curl`, `less`, bash completion) that are essential for LFS258 and Linux sysadmin troubleshooting.
4. **Network Connections:** Leave on default **DHCP** -> **Done** (static IPs are assigned individually after cloning).
5. **Proxy & Archive Mirror:** Leave proxy blank and accept the default Ubuntu mirror -> **Done**.
6. **Guided Storage Configuration (Expanding LVM Root Volume):**
   * Leave **Use an entire disk** and **Set up this disk as an LVM group** checked -> **Done**.
   * **Important Disk Adjustment:** By default, Ubuntu's Subiquity installer caps the root logical volume (`ubuntu-lv`) at 50% of the volume group (~`13.996G`) so admins have unallocated space for LVM snapshots or extra volumes. For a 30 GB Kubernetes lab node, leaving half the disk unallocated causes container images to fill `/` prematurely.
   * On the **Storage configuration** summary screen, highlight **`ubuntu-lv`** under `USED DEVICES`, press **Enter -> Edit**, and change **Size** from `13.996G` to the maximum available (**`27.996G`**) -> **Save**.
   * Verify `MOUNT POINT /` reads **`27.996G`** -> select **Done** -> **Continue**.
7. **Profile Configuration:**
   * **Your name:** `hassan`
   * **Your server's name:** `k8s-base` *(clearly identifies the golden template; renamed per clone later)*
   * **Pick a username:** `hassan` *(consistent lowercase username across all nodes simplifies SSH)*
   * **Choose a password:** Set a reliable lab password -> **Done**.
8. **Ubuntu Pro:** Select **Skip for now** -> **Continue**.
9. **SSH Setup:** Press **Spacebar** to check **`[X] Install OpenSSH server`** -> **Done** *(enables SSH access from Windows Terminal for easy copy-pasting)*.
10. **Featured Server Snaps:** Leave **all checkboxes blank** -> **Done** *(avoids installing `microk8s` or `etcd` snaps that conflict with manual `kubeadm` setups)*.
11. **Reboot:** Select **Reboot Now**. When prompted *"Please remove the installation medium, then press ENTER"*, click inside the VMware console window and press **Enter**.

---

## 7. Preparing the Golden Base Image & Dual Snapshots

Connect to `k8s-base` from **Windows Terminal** using its DHCP IP (`ip -4 -brief addr` inside the VM console, then `ssh hassan@<IP>` on Windows) to prepare a dual-purpose snapshot tree on `ubuntuk8s-base`.

### Phase A: Base OS & Kubernetes Prerequisites (`clean-base-k8s`)

1. **Update packages & install VMware guest tools:**
   ```bash
   sudo apt update && sudo apt upgrade -y
   sudo apt install -y open-vm-tools curl gpg apt-transport-https ca-certificates
   ```

2. **Disable swap permanently (required by `kubelet` / `kubeadm`):**
   ```bash
   sudo swapoff -a
   sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
   free -h   # Confirm Swap row shows 0B
   ```

3. **Load required Kubernetes kernel modules:**
   ```bash
   cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
   overlay
   br_netfilter
   EOF

   sudo modprobe overlay
   sudo modprobe br_netfilter
   ```

4. **Configure `sysctl` bridge & IP forwarding parameters:**
   ```bash
   cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
   net.bridge.bridge-nf-call-iptables  = 1
   net.bridge.bridge-nf-call-ip6tables = 1
   net.ipv4.ip_forward                 = 1
   EOF

   sudo sysctl --system
   ```

5. **Reset `/etc/machine-id` & shut down cleanly:**
   * *Why this is required:* Ubuntu derives its DHCP client identifier (DUID) from `/etc/machine-id`. Truncating it before shutdown forces every linked clone to generate a fresh ID on boot so clones receive unique DHCP IP addresses instead of colliding.
   ```bash
   sudo apt autoremove -y && sudo apt clean
   sudo truncate -s 0 /etc/machine-id
   sudo rm -f /var/lib/dbus/machine-id
   sudo ln -s /etc/machine-id /var/lib/dbus/machine-id
   history -c
   sudo shutdown -h now
   ```

6. **Save Snapshot 1:**
   * Once powered off, right-click **`ubuntuk8s-base`** -> **Snapshot -> Take Snapshot...** -> Name: **`clean-base-k8s`**.

---

### Phase B: Stock Linux Sysadmin Branch (`clean-base-sysadmin`)

To preserve a stock Ubuntu Server snapshot (with swap active and no Kubernetes kernel overrides) for general Linux system administration labs:

1. Power on **`ubuntuk8s-base`**, check its newly generated DHCP IP (`ip -4 -brief addr`), and SSH in from Windows Terminal.
2. **Re-enable swap & remove Kubernetes kernel configurations:**
   ```bash
   sudo sed -i '/swap/s/^#//' /etc/fstab
   sudo swapon -a
   free -h   # Confirm swap is active again

   sudo rm -f /etc/modules-load.d/k8s.conf /etc/sysctl.d/k8s.conf
   sudo sysctl --system
   ```
3. **Reset `/etc/machine-id` & shut down:**
   ```bash
   sudo truncate -s 0 /etc/machine-id
   sudo rm -f /var/lib/dbus/machine-id
   sudo ln -s /etc/machine-id /var/lib/dbus/machine-id
   history -c
   sudo shutdown -h now
   ```
4. **Save Snapshot 2:**
   * Once powered off, right-click **`ubuntuk8s-base`** -> **Snapshot -> Take Snapshot...** -> Name: **`clean-base-sysadmin`**.
   * **Golden Rule:** Never power on `ubuntuk8s-base` directly again—always create **Linked Clones** from either `clean-base-k8s` or `clean-base-sysadmin`.

---

## 8. Networking Modes & Remote Access Notes

| VMware Network Mode | Outbound Internet (VM -> Web) | VM-to-VM & Host-to-VM | Behavior & Use Case |
| :--- | :--- | :--- | :--- |
| **NAT (Selected)** | **Yes** (works out of the box) | **Yes** (private virtual subnet) | Best default for Kubernetes clusters; pulls container images seamlessly while staying isolated behind your host. |
| **Bridged** | **Yes** | **Yes** (LAN IP from home router) | Makes the VM appear as a standalone physical device on your home Wi-Fi/Ethernet network. |
| **Host-Only** | **No** (completely offline) | **Yes** (isolated local subnet) | Useful for air-gapped security testing or isolated protocol simulations. |

* **External / Outside Access:** Neither VMware Workstation Pro nor Windows Hyper-V exposes VMs to the public internet by default because your home ISP router blocks inbound connections. If remote SSH access from outside your home network is ever needed, use a zero-config encrypted mesh VPN (such as **Tailscale** or **ZeroTier**) rather than opening router ports.

---

## 9. Next Steps: Linked Clones & Cluster Deployment

With `clean-base-k8s` and `clean-base-sysadmin` locked in:
1. Create three **Linked Clones** from **`clean-base-k8s`** into `C:\VMs\Labs\`:
   * `k8s-cp` (`C:\VMs\Labs\k8s-cp`)
   * `k8s-worker-1` (`C:\VMs\Labs\k8s-worker-1`)
   * `k8s-worker-2` (`C:\VMs\Labs\k8s-worker-2`)
2. Assign permanent hostnames (`sudo hostnamectl set-hostname <name>`) and static NAT IPs via Netplan (`/etc/netplan/50-cloud-init.yaml`) on each node.
3. Install `containerd`, `kubeadm`, `kubelet`, and `kubectl`, initialize the control plane, and join both worker nodes.
