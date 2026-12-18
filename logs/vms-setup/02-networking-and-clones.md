# Part 2: Linked Clones, Hostnames & Static NAT Networking Setup

This guide covers the second phase of building the local **Kubernetes (LFS258)** lab: creating thin **Linked Clones** from the golden `clean-base-k8s` snapshot, discovering your VMware NAT subnet, and configuring permanent hostnames, `/etc/hosts` name resolution, and Netplan static IP addresses across all cluster nodes.

---

## Table of Contents
1. [Creating Linked Clones from `clean-base-k8s`](#1-creating-linked-clones-from-clean-base-k8s)
2. [Checking Your VMware NAT Subnet & Gateway](#2-checking-your-vmware-nat-subnet--gateway)
3. [Cluster IP Plan & Node Topology](#3-cluster-ip-plan--node-topology)
4. [Node Configuration: `k8s-cp` (Control Plane)](#4-node-configuration-k8s-cp-control-plane)
5. [Node Configuration: `k8s-worker-1`](#5-node-configuration-k8s-worker-1)
6. [Node Configuration: `k8s-worker-2`](#6-node-configuration-k8s-worker-2)
7. [Verifying Cluster Networking & Inter-Node Connectivity](#7-verifying-cluster-networking--inter-node-connectivity)
8. [Next Steps: Installing `containerd` & `kubeadm`](#8-next-steps-installing-containerd--kubeadm)

---

## 1. Creating Linked Clones from `clean-base-k8s`

Always create **Linked Clones** rather than Full Clones or booting `ubuntuk8s-base` directly. Linked clones share the read-only base virtual disk from `clean-base-k8s` and store only node-specific changes, keeping total disk usage minimal while preserving your golden template.

### Repeat for Each of the 3 Cluster Nodes
1. In VMware Workstation Pro, right-click **`ubuntuk8s-base`** in the left Library sidebar -> **Manage -> Clone...** -> click **Next**.
2. **Clone Source:** Select **An existing snapshot** -> choose **`clean-base-k8s`** from the dropdown -> click **Next**.
3. **Clone Type:** Select **Create a linked clone** -> click **Next**.
4. **Name & Location:** Enter the exact node name and local folder path below -> click **Finish** -> **Close**:
   * **Node 1 (Control Plane):** Name: `k8s-cp` | Location: `C:\VMs\Labs\k8s-cp`
   * **Node 2 (Worker 1):** Name: `k8s-worker-1` | Location: `C:\VMs\Labs\k8s-worker-1`
   * **Node 3 (Worker 2):** Name: `k8s-worker-2` | Location: `C:\VMs\Labs\k8s-worker-2`
5. *(Optional Performance Check)* Verify under **Edit virtual machine settings -> Options -> Advanced** that **Disable side channel mitigations for Hyper-V enabled hosts** is checked on each clone.

---

## 2. Checking Your VMware NAT Subnet & Gateway

VMware Workstation assigns a private `/24` subnet to **`VMnet8` (NAT)** when installed. Before configuring static IPs, verify your host's assigned `VMnet8` subnet so your static addresses match your gateway.

### Method A: Using VMware Virtual Network Editor (Recommended)
1. In VMware Workstation Pro, open **Edit -> Virtual Network Editor...** from the top menu.
2. Select **`VMnet8`** (Type: **NAT**) in the upper table.
3. Note the **Subnet IP** (for example, **`192.168.15.0`**) and **Subnet mask** (`255.255.255.0`).
4. Click **NAT Settings...** to confirm the **Gateway IP** (in VMware NAT, the gateway is always `.2`, such as **`192.168.15.2`**).

### Method B: Checking from Inside a Booted VM
Power on a clone, log in via the VMware console, and run:
```bash
ip route
```
Look at the `default via` line (for example, `default via 192.168.15.2 dev ens33`)—this tells you both your gateway (`.2`) and your `/24` subnet prefix (`192.168.15.x`).

> **Note on Adapting IPs:** The commands below use the reference subnet **`192.168.15.0/24`** with gateway **`192.168.15.2`**. If your `VMnet8` subnet uses a different third octet (such as `192.168.152.0`), simply replace `192.168.15` with your own `192.168.<X>` prefix.

---

## 3. Cluster IP Plan & Node Topology

VMware's built-in NAT DHCP server hands out temporary leases starting at `.128` (`.128`–`.254`). Assigning static IPs in the **`.10`–`.12`** range avoids any DHCP collisions while keeping all nodes on the same `/24` network.

| Role | Hostname | Static IP Address | Subnet Mask | Default Gateway | DNS Servers |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Control Plane** | `k8s-cp` | `192.168.15.10` | `/24` (`255.255.255.0`) | `192.168.15.2` | `192.168.15.2`, `8.8.8.8` |
| **Worker Node 1** | `k8s-worker-1` | `192.168.15.11` | `/24` (`255.255.255.0`) | `192.168.15.2` | `192.168.15.2`, `8.8.8.8` |
| **Worker Node 2** | `k8s-worker-2` | `192.168.15.12` | `/24` (`255.255.255.0`) | `192.168.15.2` | `192.168.15.2`, `8.8.8.8` |

---

## 4. Node Configuration: `k8s-cp` (Control Plane)

1. Power on **`k8s-cp`**, check its temporary DHCP IP in the VMware console (`ip -4 -brief addr`), and connect from **Windows Terminal** (`ssh hassan@<TEMP_DHCP_IP>`).
2. Run the complete configuration block below to set the permanent hostname, populate `/etc/hosts`, replace the DHCP Netplan file with a static configuration on `ens33`, and apply the network changes:

```bash
# 1. Set permanent hostname
sudo hostnamectl set-hostname k8s-cp

# 2. Map all cluster nodes in /etc/hosts
cat <<EOF | sudo tee -a /etc/hosts
192.168.15.10 k8s-cp
192.168.15.11 k8s-worker-1
192.168.15.12 k8s-worker-2
EOF

# 3. Configure Netplan static IP (192.168.15.10)
sudo rm -f /etc/netplan/*.yaml
cat <<EOF | sudo tee /etc/netplan/01-static.yaml
network:
  version: 2
  ethernets:
    ens33:
      dhcp4: no
      addresses:
        - 192.168.15.10/24
      routes:
        - to: default
          via: 192.168.15.2
      nameservers:
        addresses:
          - 192.168.15.2
          - 8.8.8.8
EOF

sudo chmod 600 /etc/netplan/01-static.yaml
sudo netplan apply
```

> **Expected Behavior:** Your existing SSH session on the temporary DHCP IP will freeze or disconnect immediately after `sudo netplan apply` because `ens33` has switched to `192.168.15.10`. Reconnect in Windows Terminal using `ssh hassan@192.168.15.10`.

---

## 5. Node Configuration: `k8s-worker-1`

1. Power on **`k8s-worker-1`**, check its temporary DHCP IP (`ip -4 -brief addr`), and connect via SSH (`ssh hassan@<TEMP_DHCP_IP>`).
2. Run the configuration block for **`k8s-worker-1`** (`192.168.15.11`):

```bash
# 1. Set permanent hostname
sudo hostnamectl set-hostname k8s-worker-1

# 2. Map all cluster nodes in /etc/hosts
cat <<EOF | sudo tee -a /etc/hosts
192.168.15.10 k8s-cp
192.168.15.11 k8s-worker-1
192.168.15.12 k8s-worker-2
EOF

# 3. Configure Netplan static IP (192.168.15.11)
sudo rm -f /etc/netplan/*.yaml
cat <<EOF | sudo tee /etc/netplan/01-static.yaml
network:
  version: 2
  ethernets:
    ens33:
      dhcp4: no
      addresses:
        - 192.168.15.11/24
      routes:
        - to: default
          via: 192.168.15.2
      nameservers:
        addresses:
          - 192.168.15.2
          - 8.8.8.8
EOF

sudo chmod 600 /etc/netplan/01-static.yaml
sudo netplan apply
```

3. Reconnect from Windows Terminal using `ssh hassan@192.168.15.11`.

---

## 6. Node Configuration: `k8s-worker-2`

1. Power on **`k8s-worker-2`**, check its temporary DHCP IP (`ip -4 -brief addr`), and connect via SSH (`ssh hassan@<TEMP_DHCP_IP>`).
2. Run the configuration block for **`k8s-worker-2`** (`192.168.15.12`):

```bash
# 1. Set permanent hostname
sudo hostnamectl set-hostname k8s-worker-2

# 2. Map all cluster nodes in /etc/hosts
cat <<EOF | sudo tee -a /etc/hosts
192.168.15.10 k8s-cp
192.168.15.11 k8s-worker-1
192.168.15.12 k8s-worker-2
EOF

# 3. Configure Netplan static IP (192.168.15.12)
sudo rm -f /etc/netplan/*.yaml
cat <<EOF | sudo tee /etc/netplan/01-static.yaml
network:
  version: 2
  ethernets:
    ens33:
      dhcp4: no
      addresses:
        - 192.168.15.12/24
      routes:
        - to: default
          via: 192.168.15.2
      nameservers:
        addresses:
          - 192.168.15.2
          - 8.8.8.8
EOF

sudo chmod 600 /etc/netplan/01-static.yaml
sudo netplan apply
```

3. Reconnect from Windows Terminal using `ssh hassan@192.168.15.12`.

---

## 7. Verifying Cluster Networking & Inter-Node Connectivity

Once all three nodes are running on their static IPs, open 3 tabs in Windows Terminal (`ssh hassan@192.168.15.10`, `.11`, and `.12`) and confirm hostname resolution, static interface assignment, and outbound internet connectivity:

```bash
# Verify hostname and static IP on each node
hostname && ip -4 -brief addr

# Verify inter-node DNS/hosts resolution and outbound NAT internet access
ping -c 2 k8s-cp && ping -c 2 k8s-worker-1 && ping -c 2 k8s-worker-2 && ping -c 2 google.com
```

### Expected Checklist
* `k8s-cp` reports `192.168.15.10/24` on `ens33`
* `k8s-worker-1` reports `192.168.15.11/24` on `ens33`
* `k8s-worker-2` reports `192.168.15.12/24` on `ens33`
* All three nodes ping one another by hostname (`k8s-cp`, `k8s-worker-1`, `k8s-worker-2`) and reach `google.com` with `0% packet loss`

---

## 8. Next Steps: Installing `containerd` & `kubeadm`

With static networking and `/etc/hosts` configured across all three linked clones:
1. Install **`containerd`** as the CRI container runtime on all 3 nodes and configure `SystemdCgroup = true`.
2. Add the official Kubernetes `pkgs.k8s.io` repository and install **`kubeadm`**, **`kubelet`**, and **`kubectl`** across all 3 nodes.
3. Run `kubeadm init` on **`k8s-cp`**, deploy a Pod network CNI plugin (Calico or Cilium), and join **`k8s-worker-1`** and **`k8s-worker-2`** to the cluster.
