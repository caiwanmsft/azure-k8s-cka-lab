# CKA Lab Setup Prompt

> 将以下 Prompt 粘贴到 **GitHub Copilot CLI** 中，即可自动完成 Kubernetes 练习环境的搭建。

---

## 使用步骤

### Step 1: 登录 Azure（在本地 PowerShell 终端中执行）

```powershell
az cloud set -n AzureCloud
az login --tenant "<your-tenant-id>"
az account set --subscription "<your-subscription-id>"
```

### Step 2: 粘贴以下 Prompt 到 Copilot CLI

> ⚠️ 请将 `<path-to-this-repo>` 替换为本项目在你电脑上的实际路径

```
我已登录 Azure Global tenant 并选择了 subscription。
请根据 <path-to-this-repo>\deployment-guide.md 帮我搭建 CKA (Certified Kubernetes Administrator) 考试练习的 Kubernetes 环境。
如果遇到报错，请自行 research 和解决。
```

### Step 3: 等待部署完成

Copilot 会自动执行以下操作：
1. 创建 Azure 基础设施 (VNet, NSG, VM × 3)
2. 在所有节点安装 K8s 组件 (containerd + kubeadm)
3. 初始化 Master + 安装 Calico CNI (VXLAN)
4. Worker 节点加入集群
5. 安装 Azure Cloud Provider (CCM + CSI)
6. 验证集群状态

### Step 4: 验证

```bash
ssh azureuser@<master-ip>
kubectl get nodes       # 3 个节点 Ready
kubectl get pods -A     # 所有 Pod Running
```

---

## 后续 CKA 练习 Prompt 示例

在新的 Copilot 会话中，可以这样使用：

```
请先阅读 <path-to-this-repo>\README.md 了解我的 CKA 练习环境，然后帮我...
```

**练习场景举例：**

| 场景 | Prompt |
|------|--------|
| etcd 备份恢复 | "帮我练习 etcd 备份和恢复" |
| RBAC 权限 | "创建一个只能读取 pods 的 ServiceAccount" |
| NetworkPolicy | "创建 NetworkPolicy 只允许特定 namespace 访问" |
| 调度策略 | "练习 Taints/Tolerations 和 NodeAffinity" |
| 故障排查 | "在集群中制造一个 kubelet 故障，指导我排查" |
| 应用部署 | "部署 WordPress + MySQL，使用 LoadBalancer 暴露" |
| 集群升级 | "帮我把集群从 v1.29 升级到 v1.30" |
