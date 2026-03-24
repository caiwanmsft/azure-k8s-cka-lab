# Azure K8s CKA Lab

> 在 Azure VM 上使用 kubeadm 快速搭建 Kubernetes 集群，用于 CKA (Certified Kubernetes Administrator) 考试练习。

---

## 一、前置条件

### 1.1 Azure 环境

- Azure 订阅（需 Contributor 权限）
- Azure CLI 已安装（≥ 2.50）
- SSH 客户端

### 1.2 登录 Azure

```powershell
# 1. 切换到 Azure Global Cloud
az cloud set -n AzureCloud

# 2. 登录（使用浏览器弹窗，禁止使用 --use-device-code）
az login --tenant "<your-tenant-id>"

# 3. 设置订阅
az account set --subscription "<your-subscription-id>"

# 4. 验证
az account show
```

### 1.3 Kubernetes 集群要求

部署脚本已自动处理以下要求，手动部署时需注意：

| 要求 | 说明 |
|------|------|
| **操作系统** | Ubuntu 22.04 LTS |
| **Swap 必须禁用** | `swapoff -a` 并注释 `/etc/fstab` 中的 swap 条目 |
| **节点在同一 VNet/Subnet** | 所有节点必须在同一子网中，确保内网互通 |
| **节点名称唯一** | 每个 VM 名称不能重复（hostname 作为 K8s node name） |
| **必需端口开放** | SSH(22)、API Server(6443)、kubelet(10250)、NodePort(30000-32767) |
| **内核模块** | `overlay` 和 `br_netfilter` 必须加载 |
| **网络转发** | `net.ipv4.ip_forward = 1`、`net.bridge.bridge-nf-call-iptables = 1` |
| **容器运行时** | containerd（已配置 SystemdCgroup = true） |
| **CNI for Azure** | Calico 必须使用 VXLAN 模式（Azure 不支持 IPIP 封装） |

---

## 二、文件说明

```
azure-k8s-cka-lab/
├── README.md                       # 本文件 — 前置条件 + 部署流程 + 使用指南
├── setup-prompt.md                 # Copilot AI 自动化部署的 Prompt 模板
├── deployment-guide.md             # 详细分步部署指南（手动操作参考）
├── deploy-calico-cluster.ps1       # 🚀 一键部署脚本（Calico CNI 方案，推荐）
├── deploy-azurecni-cluster.ps1     # 备选部署脚本（Azure CNI 方案）
└── install-k8s-node.sh             # 节点级 K8s 安装脚本（containerd + kubeadm）
```

---

## 三、部署流程

### 方式一：Copilot AI 自动部署（推荐）

参考 [`setup-prompt.md`](setup-prompt.md)，将 Prompt 粘贴到 GitHub Copilot CLI 中即可自动完成全部部署。

### 方式二：一键脚本部署

```powershell
cd <本项目目录>
.\deploy-calico-cluster.ps1               # 执行完整部署
.\deploy-calico-cluster.ps1 -Step infra   # 仅创建 Azure 基础设施
.\deploy-calico-cluster.ps1 -Step info    # 查看集群信息
```

### 方式三：手动分步部署

参考 [`deployment-guide.md`](deployment-guide.md) 逐步操作。

---

## 四、脚本执行流程

### `deploy-calico-cluster.ps1`（推荐方案：Calico CNI）

```
Phase 1: Deploy-Infrastructure          ← 创建 Azure 基础设施
    ├─ 1. 创建资源组 (rg-k8s-lab)
    ├─ 2. 创建 VNet + Subnet (10.0.0.0/16, 10.0.1.0/24)
    ├─ 3. 创建 NSG + 规则 (SSH, API, NodePort, 内网互通)
    ├─ 4. 创建 3 台 Ubuntu 22.04 VM (master + 2 workers)
    └─ 5. 配置 RBAC (Managed Identity → Contributor)

Phase 2: Install-Kubernetes              ← 所有节点安装 K8s 组件
    ├─ 1. 上传 install-k8s-node.sh 到每个 VM
    └─ 2. 执行脚本 (禁用 swap → 加载内核模块 → 安装 containerd → 安装 kubeadm/kubelet/kubectl)

Phase 3: Initialize-Master               ← 初始化 Master 控制平面
    ├─ 1. kubeadm init --pod-network-cidr=192.168.0.0/16
    ├─ 2. 配置 kubectl (~/.kube/config)
    ├─ 3. 安装 Calico CNI
    ├─ 4. 切换 Calico 到 VXLAN 模式 (Azure 必需)
    └─ 5. 生成 Worker join 命令

Phase 4: Join-Workers                    ← Worker 节点加入集群
    ├─ 1. 获取 join token
    └─ 2. 在每个 Worker 执行 kubeadm join

Phase 5: Install-CloudProvider           ← 安装 Azure 云集成
    ├─ 1. 生成 azure.json 并分发到所有节点
    ├─ 2. 安装 Helm
    ├─ 3. 安装 Azure Cloud Controller Manager (CCM)
    ├─ 4. 安装 Azure Disk CSI Driver
    └─ 5. 创建 StorageClass (azuredisk-standard)

Phase 6: Deploy-Application (可选)       ← 部署验证应用
    └─ 部署 WordPress + MySQL (需 wordpress.yaml)
```

### `install-k8s-node.sh`（在每个 VM 上执行）

```
1. 禁用 swap
2. 加载内核模块 (overlay, br_netfilter)
3. 配置 sysctl 网络参数 (ip_forward, bridge-nf-call)
4. 安装 containerd (启用 SystemdCgroup)
5. 安装 kubeadm v1.29 / kubelet / kubectl
6. 锁定版本 (apt-mark hold)
```

### `deploy-azurecni-cluster.ps1`（备选方案：Azure CNI）

```
与 Calico 方案的区别:
├─ 网络: Azure CNI (Pod 直接获取 VNet IP) 而非 Calico overlay
├─ 存储: Azure File CSI 而非 Azure Disk CSI
├─ 子网: 独立 Pod 子网 (10.0.2.0/24) + 路由表
├─ VM: 仅 1 Master + 1 Worker (更轻量)
└─ 更接近 AKS 真实网络配置
```

---

## 五、部署完成后

### 5.1 集群架构

```
┌─────────────────────────────────────────────────────────┐
│  Azure VNet: vnet-k8s (10.0.0.0/16)                    │
│  Subnet: subnet-k8s (10.0.1.0/24)                      │
│  NSG: nsg-k8s                                          │
│                                                         │
│  ┌───────────────┐  ┌──────────────┐  ┌──────────────┐ │
│  │ k8s-master    │  │ k8s-worker   │  │ k8s-worker2  │ │
│  │ control-plane │  │ worker       │  │ worker       │ │
│  └───────────────┘  └──────────────┘  └──────────────┘ │
└─────────────────────────────────────────────────────────┘
```

### 5.2 软件版本

| 组件 | 版本 |
|------|------|
| Kubernetes | v1.29.x (kubeadm) |
| Container Runtime | containerd |
| CNI | Calico (VXLAN 模式) |
| Cloud Provider | Azure CCM + Azure Disk CSI |

### 5.3 获取最新 VM IP

公网 IP 在 VM 重启后可能变化：

```powershell
az vm list -g rg-k8s-lab --show-details \
  --query "[].{name:name, publicIp:publicIps, privateIp:privateIps, powerState:powerState}" -o table
```

### 5.4 连接集群

```bash
ssh azureuser@<master-public-ip>
kubectl get nodes
```

---

## 六、日常操作

### 停止 VM（节省费用）

```powershell
az vm deallocate -g rg-k8s-lab -n k8s-master --no-wait
az vm deallocate -g rg-k8s-lab -n k8s-worker --no-wait
az vm deallocate -g rg-k8s-lab -n k8s-worker2 --no-wait
```

### 启动 VM

```powershell
az vm start -g rg-k8s-lab -n k8s-master --no-wait
az vm start -g rg-k8s-lab -n k8s-worker --no-wait
az vm start -g rg-k8s-lab -n k8s-worker2 --no-wait
```

### 重启后验证集群

VM 重启后 kubelet 会自动恢复，等待 2-3 分钟后验证：

```bash
kubectl get nodes -o wide
kubectl get pods -A
```

### 新增 Worker 节点

```bash
# 在 Master 上获取 join 命令
kubeadm token create --print-join-command
```

### 删除所有资源

```powershell
az group delete -n rg-k8s-lab --yes --no-wait
```

---

## 七、CKA 考试主题参考

| 领域 | 权重 | 练习重点 |
|------|------|---------|
| Cluster Architecture | 25% | kubeadm 升级、etcd 备份恢复、节点管理 |
| Workloads & Scheduling | 15% | Deployments、DaemonSets、调度策略 |
| Services & Networking | 20% | Service/Ingress、NetworkPolicy、DNS |
| Storage | 10% | PV/PVC、StorageClass |
| Troubleshooting | 30% | 节点/Pod/网络故障排查 |

---

## 八、故障排查速查

```bash
# kubelet 日志
sudo journalctl -u kubelet -f

# Calico 网络问题
kubectl get ippool -o yaml | grep -E "ipipMode|vxlanMode"

# CCM 日志 (LoadBalancer 问题)
kubectl logs -n kube-system -l component=cloud-controller-manager

# CSI 日志 (PVC 问题)
kubectl logs -n kube-system -l app=csi-azuredisk-controller

# Token 过期 → 重新生成
kubeadm token create --print-join-command
```
