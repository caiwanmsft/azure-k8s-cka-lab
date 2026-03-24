# Kubernetes Lab 快速部署指南

> **用途**: 在 Azure VM 上快速部署自建 K8s 集群  
> **预计时间**: 30-45 分钟  
> **验证日期**: 2026-03-16

---

## 目录

1. [前提条件](#一前提条件)
2. [快速部署 (一键脚本)](#二快速部署)
3. [分步部署](#三分步部署)
4. [新增 Worker 节点](#四新增-worker-节点)
5. [部署验证应用](#五部署验证应用)
6. [清理资源](#六清理资源)

---

## 一、前提条件

### 1.1 环境要求

- Azure 订阅 (有 Contributor 权限)
- Azure CLI 已安装
- SSH 客户端

### 1.2 登录 Azure

```powershell
# 使用设备码登录 (推荐)
- 如果已经login in, 请跳过;
- 否则, 使用 az login --use-device-code 提示登录

# 设置订阅 (如有多个订阅)
az account set --subscription "<虽然copilot根据上下文也能找到sub id,建议替换成你自己的FIDP sub id>"

# 验证登录
az account show
```

---

## 二、快速部署

### 2.1 一键部署脚本

```powershell
# 下载并执行部署脚本 (在 PowerShell 中运行) ####下面换成自己的路径!就这两处替换
cd <本项目目录>
.\deploy-calico-cluster.ps1

# 或者分步执行
.\deploy-calico-cluster.ps1 -Step "infra"      # 只创建基础设施
.\deploy-calico-cluster.ps1 -Step "master"     # 只配置 Master
.\deploy-calico-cluster.ps1 -Step "workers"    # 只配置 Workers
```

### 2.2 部署完成后

```powershell
# 获取访问信息
.\deploy-calico-cluster.ps1 -Step "info"

# 输出:
# Master SSH: ssh azureuser@<master-ip>
# Worker SSH: ssh azureuser@<worker-ip>
# kubeconfig: 已复制到 ~/.kube/config
```

---

## 三、分步部署

### Phase 1: 创建 Azure 基础设施

#### 1.1 定义变量

```bash
# 在 PowerShell 中设置变量
$RG="rg-k8s-lab"
$LOCATION="malaysiawest"
$VNET="vnet-k8s"
$SUBNET="subnet-k8s"
$NSG="nsg-k8s"
```

#### 1.2 创建资源组和网络

```bash
# 资源组
az group create -n $RG -l $LOCATION

# VNet 和 Subnet
az network vnet create -g $RG -n $VNET --address-prefix 10.0.0.0/16 --subnet-name $SUBNET --subnet-prefix 10.0.1.0/24

# NSG
az network nsg create -g $RG -n $NSG

# NSG 规则
az network nsg rule create -g $RG --nsg-name $NSG -n AllowSSH --priority 100 --protocol Tcp --destination-port-ranges 22 --access Allow
az network nsg rule create -g $RG --nsg-name $NSG -n AllowK8sAPI --priority 110 --protocol Tcp --destination-port-ranges 6443 --access Allow
az network nsg rule create -g $RG --nsg-name $NSG -n AllowNodePort --priority 120 --protocol Tcp --destination-port-ranges 30000-32767 --access Allow
az network nsg rule create -g $RG --nsg-name $NSG -n AllowHTTP --priority 130 --protocol Tcp --destination-port-ranges 80 --access Allow
az network nsg rule create -g $RG --nsg-name $NSG -n AllowAzureLB --priority 140 --protocol '*' --source-address-prefixes AzureLoadBalancer --access Allow
az network nsg rule create -g $RG --nsg-name $NSG -n AllowVNetInternal --priority 105 --protocol '*' --source-address-prefixes 10.0.1.0/24 --destination-address-prefixes 10.0.1.0/24 --access Allow

# 关联 NSG 到 Subnet
az network vnet subnet update -g $RG --vnet-name $VNET -n $SUBNET --nsg $NSG
```

#### 1.3 创建 VM

```bash
# Master 节点
az vm create -g $RG -n k8s-master --image Ubuntu2204 --size Standard_B2s_v2 --admin-username azureuser --generate-ssh-keys --vnet-name $VNET --subnet $SUBNET --public-ip-sku Standard --nsg "" --assign-identity

# Worker 节点 1
az vm create -g $RG -n k8s-worker --image Ubuntu2204 --size Standard_B2s_v2 --admin-username azureuser --generate-ssh-keys --vnet-name $VNET --subnet $SUBNET --public-ip-sku Standard --nsg "" --assign-identity

# Worker 节点 2 (可选)
az vm create -g $RG -n k8s-worker2 --image Ubuntu2204 --size Standard_B2s_v2 --admin-username azureuser --generate-ssh-keys --vnet-name $VNET --subnet $SUBNET --public-ip-sku Standard --nsg "" --assign-identity
```

#### 1.4 配置 RBAC

```bash
# 获取订阅 ID
$SUB_ID=$(az account show --query id -o tsv)

# 为每个 VM 分配 Contributor 权限
az role assignment create --assignee-object-id $(az vm show -g $RG -n k8s-master --query identity.principalId -o tsv) --role Contributor --scope /subscriptions/$SUB_ID/resourceGroups/$RG --assignee-principal-type ServicePrincipal

az role assignment create --assignee-object-id $(az vm show -g $RG -n k8s-worker --query identity.principalId -o tsv) --role Contributor --scope /subscriptions/$SUB_ID/resourceGroups/$RG --assignee-principal-type ServicePrincipal

az role assignment create --assignee-object-id $(az vm show -g $RG -n k8s-worker2 --query identity.principalId -o tsv) --role Contributor --scope /subscriptions/$SUB_ID/resourceGroups/$RG --assignee-principal-type ServicePrincipal
```

#### 1.5 获取 VM IP

```bash
$MASTER_IP=$(az vm show -g $RG -n k8s-master --show-details --query publicIps -o tsv)
$WORKER_IP=$(az vm show -g $RG -n k8s-worker --show-details --query publicIps -o tsv)
$WORKER2_IP=$(az vm show -g $RG -n k8s-worker2 --show-details --query publicIps -o tsv)

Write-Host "Master: $MASTER_IP"
Write-Host "Worker: $WORKER_IP"
Write-Host "Worker2: $WORKER2_IP"
```

---

### Phase 2: 安装 Kubernetes (所有节点)

#### 2.1 上传安装脚本到所有节点

```bash
# 上传脚本
scp -o StrictHostKeyChecking=no install-k8s.sh azureuser@${MASTER_IP}:~/
scp -o StrictHostKeyChecking=no install-k8s.sh azureuser@${WORKER_IP}:~/
scp -o StrictHostKeyChecking=no install-k8s.sh azureuser@${WORKER2_IP}:~/
```

#### 2.2 在所有节点执行安装脚本

```bash
# Master
ssh azureuser@$MASTER_IP 'chmod +x install-k8s.sh && sudo ./install-k8s.sh'

# Worker 1
ssh azureuser@$WORKER_IP 'chmod +x install-k8s.sh && sudo ./install-k8s.sh'

# Worker 2
ssh azureuser@$WORKER2_IP 'chmod +x install-k8s.sh && sudo ./install-k8s.sh'
```

---

### Phase 3: 初始化集群 (仅 Master)

#### 3.1 初始化 Master

```bash
ssh azureuser@$MASTER_IP

# 在 Master 上执行
sudo kubeadm init --pod-network-cidr=192.168.0.0/16

# 配置 kubectl
mkdir -p $HOME/.kube
sudo cp /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config

# 保存 join 命令 (输出中会显示，类似如下)
# kubeadm join 10.0.1.4:6443 --token xxx --discovery-token-ca-cert-hash sha256:xxx
```

#### 3.2 安装 Calico CNI (VXLAN 模式)

```bash
# 在 Master 上执行
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.26.1/manifests/calico.yaml

# 等待 Calico 就绪
kubectl get pods -n kube-system -l k8s-app=calico-node -w

# ⚠️ 关键: 切换到 VXLAN 模式 (Azure 不支持 IPIP)
kubectl patch ippool default-ipv4-ippool --type=merge -p '{"spec":{"ipipMode":"Never","vxlanMode":"Always"}}'

# 重启 Calico
kubectl rollout restart daemonset calico-node -n kube-system
```

#### 3.3 Worker 加入集群

```bash
# 在每个 Worker 上执行 (使用 kubeadm init 输出的命令)
ssh azureuser@$WORKER_IP 'sudo kubeadm join 10.0.1.4:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>'

ssh azureuser@$WORKER2_IP 'sudo kubeadm join 10.0.1.4:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>'

# 如果 token 过期，在 Master 上重新生成
kubeadm token create --print-join-command
```

#### 3.4 验证集群

```bash
# 在 Master 上
kubectl get nodes
# 期望: 3 个节点都是 Ready 状态
```

---

### Phase 4: 配置 Azure Cloud Provider

#### 4.1 创建 azure.json 配置文件

```bash
# 在 Master 上创建 azure.json
cat <<EOF | sudo tee /etc/kubernetes/azure.json
{
    "cloud": "AzurePublicCloud",
    "tenantId": "$(curl -s -H Metadata:true 'http://169.254.169.254/metadata/instance/compute/subscriptionId?api-version=2021-02-01&format=text' | xargs -I{} az account show --query tenantId -o tsv 2>/dev/null || echo 'YOUR_TENANT_ID')",
    "subscriptionId": "$(curl -s -H Metadata:true 'http://169.254.169.254/metadata/instance/compute/subscriptionId?api-version=2021-02-01&format=text')",
    "resourceGroup": "rg-k8s-lab",
    "location": "malaysiawest",
    "vnetName": "vnet-k8s",
    "vnetResourceGroup": "rg-k8s-lab",
    "subnetName": "subnet-k8s",
    "securityGroupName": "nsg-k8s",
    "securityGroupResourceGroup": "rg-k8s-lab",
    "useManagedIdentityExtension": true,
    "useInstanceMetadata": true
}
EOF
```

**注意**: 如果自动获取 tenantId 失败，手动替换:
```bash
az account show --query tenantId -o tsv
```

#### 4.2 复制配置到所有节点

```bash
# 从 Master 复制到 Workers
scp /etc/kubernetes/azure.json azureuser@10.0.1.5:~/
scp /etc/kubernetes/azure.json azureuser@10.0.1.6:~/

# 在 Workers 上移动到正确位置
ssh azureuser@10.0.1.5 'sudo mv ~/azure.json /etc/kubernetes/'
ssh azureuser@10.0.1.6 'sudo mv ~/azure.json /etc/kubernetes/'
```

#### 4.3 安装 Helm

```bash
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
```

#### 4.4 安装 Cloud Controller Manager

```bash
helm repo add cloud-provider-azure https://raw.githubusercontent.com/kubernetes-sigs/cloud-provider-azure/master/helm/repo
helm repo update

helm install azure-cloud-controller-manager cloud-provider-azure/cloud-provider-azure \
  --namespace kube-system \
  --set cloudControllerManager.cloudConfig=/etc/kubernetes/azure.json \
  --set cloudControllerManager.configureCloudRoutes=false
```

#### 4.5 安装 Azure Disk CSI Driver

```bash
helm repo add azuredisk-csi-driver https://raw.githubusercontent.com/kubernetes-sigs/azuredisk-csi-driver/master/charts
helm repo update

helm install azuredisk-csi-driver azuredisk-csi-driver/azuredisk-csi-driver \
  --namespace kube-system \
  --set controller.cloudConfig=/etc/kubernetes/azure.json \
  --set node.cloudConfig=/etc/kubernetes/azure.json
```

#### 4.6 创建 StorageClass

```bash
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: azuredisk-standard
provisioner: disk.csi.azure.com
parameters:
  skuName: Standard_LRS
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
EOF
```

#### 4.7 验证 Cloud Provider

```bash
# 检查 CCM 和 CSI
kubectl get pods -n kube-system | grep -E "cloud-controller|csi"

# 检查 StorageClass
kubectl get storageclass
```

---

## 四、新增 Worker 节点

### 4.1 创建新 VM

```bash
# 设置变量
$NEW_WORKER="k8s-worker3"
$RG="rg-k8s-lab"

# 创建 VM
az vm create -g $RG -n $NEW_WORKER --image Ubuntu2204 --size Standard_B2s_v2 --admin-username azureuser --generate-ssh-keys --vnet-name vnet-k8s --subnet subnet-k8s --public-ip-sku Standard --nsg "" --assign-identity

# 分配 RBAC
$SUB_ID=$(az account show --query id -o tsv)
az role assignment create --assignee-object-id $(az vm show -g $RG -n $NEW_WORKER --query identity.principalId -o tsv) --role Contributor --scope /subscriptions/$SUB_ID/resourceGroups/$RG --assignee-principal-type ServicePrincipal

# 获取 IP
$NEW_WORKER_IP=$(az vm show -g $RG -n $NEW_WORKER --show-details --query publicIps -o tsv)
```

### 4.2 安装 K8s 组件

```bash
# 上传安装脚本
scp -o StrictHostKeyChecking=no install-k8s.sh azureuser@${NEW_WORKER_IP}:~/

# 执行安装
ssh azureuser@$NEW_WORKER_IP 'chmod +x install-k8s.sh && sudo ./install-k8s.sh'
```

### 4.3 复制 Azure 配置

```bash
# 从 Master 复制 azure.json
scp azureuser@$MASTER_IP:/etc/kubernetes/azure.json ./
scp azure.json azureuser@${NEW_WORKER_IP}:~/
ssh azureuser@$NEW_WORKER_IP 'sudo mv ~/azure.json /etc/kubernetes/'
```

### 4.4 加入集群

```bash
# 在 Master 上获取 join 命令
ssh azureuser@$MASTER_IP 'kubeadm token create --print-join-command'

# 在新 Worker 上执行 join 命令
ssh azureuser@$NEW_WORKER_IP 'sudo kubeadm join 10.0.1.4:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>'
```

### 4.5 验证

```bash
ssh azureuser@$MASTER_IP 'kubectl get nodes'
# 新节点应该显示 Ready
```

---

## 五、部署验证应用

### 5.1 部署 WordPress + MySQL

```bash
kubectl apply -f wordpress.yaml
```

### 5.2 验证部署

```bash
# 检查 Pod
kubectl get pods -n wp-lab -w

# 检查 Service (等待 EXTERNAL-IP)
kubectl get svc -n wp-lab

# 检查 PVC
kubectl get pvc -n wp-lab
```

### 5.3 访问应用

```bash
# 获取 LoadBalancer IP
kubectl get svc wordpress-lb -n wp-lab -o jsonpath='{.status.loadBalancer.ingress[0].ip}'

# 浏览器访问 http://<EXTERNAL-IP>
```

---

## 六、清理资源

### 6.1 停止 VM (节省费用)

```bash
az vm deallocate -g rg-k8s-lab -n k8s-master --no-wait
az vm deallocate -g rg-k8s-lab -n k8s-worker --no-wait
az vm deallocate -g rg-k8s-lab -n k8s-worker2 --no-wait
```

### 6.2 启动 VM

```bash
az vm start -g rg-k8s-lab -n k8s-master --no-wait
az vm start -g rg-k8s-lab -n k8s-worker --no-wait
az vm start -g rg-k8s-lab -n k8s-worker2 --no-wait
```

### 6.3 删除所有资源

```bash
az group delete -n rg-k8s-lab --yes --no-wait
```

---

## 附录: 常见问题

### Q1: kubeadm join token 过期怎么办？

```bash
# 在 Master 上重新生成
kubeadm token create --print-join-command
```

### Q2: Pod 跨节点无法通信？

```bash
# 检查 Calico 是否使用 VXLAN
kubectl get ippool -o yaml | grep -E "ipipMode|vxlanMode"

# 确保是 ipipMode: Never, vxlanMode: Always
kubectl patch ippool default-ipv4-ippool --type=merge -p '{"spec":{"ipipMode":"Never","vxlanMode":"Always"}}'
kubectl rollout restart daemonset calico-node -n kube-system
```

### Q3: LoadBalancer 一直 Pending？

```bash
# 检查 CCM 日志
kubectl logs -n kube-system -l component=cloud-controller-manager

# 常见原因: azure.json 缺少 securityGroupName
```

### Q4: PVC 一直 Pending？

```bash
# 检查 CSI Driver
kubectl get pods -n kube-system | grep csi

# 检查 StorageClass
kubectl get storageclass

# 检查 CSI Controller 日志
kubectl logs -n kube-system -l app=csi-azuredisk-controller
```

---

**脚本位置**: 
- `install-k8s-node.sh` - K8s 节点安装脚本
- `deploy-calico-cluster.ps1` - 一键部署脚本
- `wordpress.yaml` - WordPress 应用 manifest
- `azure.json` - Azure Cloud Provider 配置

