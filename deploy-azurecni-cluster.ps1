<#
.SYNOPSIS
    一键部署 Kubernetes 集群 - Azure CNI + Azure File 存储方案

.DESCRIPTION
    部署使用 Azure CNI 网络和 Azure File 存储的 K8s 集群
    - 网络: Azure CNI (Pod 直接获取 VNet IP)
    - 存储: Azure File CSI Driver
    - 更接近 AKS 真实配置

.PARAMETER Step
    执行特定步骤:
    - all: 完整部署 (默认)
    - infra: 只创建基础设施 (RG, VNet, Storage)
    - master: 只部署 Master 节点
    - worker: 只部署 Worker 节点
    - app: 只部署测试应用
    - info: 显示集群信息
    - cleanup: 清理所有资源

.PARAMETER Location
    Azure 区域 (默认: southeastasia)

.PARAMETER VMSize
    虚拟机大小 (默认: Standard_B2s)

.EXAMPLE
    .\deploy-k8s-azurecni.ps1
    .\deploy-k8s-azurecni.ps1 -Step infra
    .\deploy-k8s-azurecni.ps1 -Location japaneast
    .\deploy-k8s-azurecni.ps1 -Step cleanup
#>

param(
    [ValidateSet("all", "infra", "master", "worker", "app", "info", "cleanup")]
    [string]$Step = "all",
    
    [string]$Location = "southeastasia",
    [string]$VMSize = "Standard_B2s"
)

# ==================== 配置变量 ====================
$ErrorActionPreference = "Stop"
$RG = "rg-k8s-cni"
$VNET = "vnet-k8s-cni"
$SUBNET_NODES = "subnet-nodes"
$SUBNET_PODS = "subnet-pods"
$NSG = "nsg-k8s-cni"
$ROUTE_TABLE = "rt-k8s-pods"
$MASTER_NAME = "k8s-master-cni"
$WORKER_NAME = "k8s-worker-cni"
$IMAGE = "Ubuntu2204"
$ADMIN_USER = "azureuser"

# 存储账户名 (只在创建时生成)
$STORAGE_ACCOUNT_PREFIX = "stk8scni"

# 网络配置
$VNET_CIDR = "10.0.0.0/16"
$NODE_SUBNET_CIDR = "10.0.1.0/24"
$POD_SUBNET_CIDR = "10.0.2.0/24"
$SERVICE_CIDR = "10.96.0.0/12"
$DNS_SERVICE_IP = "10.96.0.10"

# ==================== 辅助函数 ====================
function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "=" * 60 -ForegroundColor Cyan
    Write-Host " $Message" -ForegroundColor Cyan
    Write-Host "=" * 60 -ForegroundColor Cyan
    Write-Host ""
}

function Write-Info {
    param([string]$Message)
    Write-Host "[INFO] $Message" -ForegroundColor Green
}

function Write-Warning {
    param([string]$Message)
    Write-Host "[WARN] $Message" -ForegroundColor Yellow
}

function Write-Error {
    param([string]$Message)
    Write-Host "[ERROR] $Message" -ForegroundColor Red
}

function Test-AzLogin {
    try {
        $account = az account show 2>$null | ConvertFrom-Json
        Write-Info "已登录 Azure: $($account.user.name)"
        Write-Info "订阅: $($account.name)"
        return $true
    } catch {
        Write-Error "未登录 Azure，请先执行 'az login'"
        return $false
    }
}

# ==================== 步骤: 基础设施 ====================
function Deploy-Infrastructure {
    Write-Step "1/6 创建基础设施"
    
    # 检查资源组是否存在
    $rgExists = az group exists --name $RG
    if ($rgExists -eq "true") {
        Write-Warning "资源组 $RG 已存在"
        $confirm = Read-Host "是否继续? (y/n)"
        if ($confirm -ne "y") { exit 1 }
    } else {
        Write-Info "创建资源组: $RG"
        az group create --name $RG --location $Location | Out-Null
    }
    
    # 创建 NSG
    Write-Info "创建网络安全组: $NSG"
    az network nsg create --resource-group $RG --name $NSG | Out-Null
    
    # NSG 规则
    Write-Info "配置 NSG 规则..."
    $rules = @(
        @{name="AllowSSH"; priority=100; port=22},
        @{name="AllowHTTP"; priority=110; port=80},
        @{name="AllowHTTPS"; priority=120; port=443},
        @{name="AllowK8sAPI"; priority=130; port=6443},
        @{name="AllowNodePort"; priority=140; port="30000-32767"}
    )
    
    foreach ($rule in $rules) {
        az network nsg rule create --resource-group $RG --nsg-name $NSG `
            --name $rule.name --priority $rule.priority --access Allow `
            --protocol Tcp --destination-port-ranges $rule.port 2>$null | Out-Null
    }
    
    # VNet 内部通信规则
    az network nsg rule create --resource-group $RG --nsg-name $NSG `
        --name "AllowVNetInternal" --priority 200 --access Allow `
        --protocol '*' --direction Inbound `
        --source-address-prefixes VirtualNetwork `
        --destination-address-prefixes VirtualNetwork `
        --destination-port-ranges '*' 2>$null | Out-Null
    
    # 创建 VNet 和子网
    Write-Info "创建 VNet: $VNET"
    az network vnet create `
        --resource-group $RG `
        --name $VNET `
        --address-prefixes $VNET_CIDR `
        --subnet-name $SUBNET_NODES `
        --subnet-prefixes $NODE_SUBNET_CIDR | Out-Null
    
    # 关联 NSG
    az network vnet subnet update `
        --resource-group $RG `
        --vnet-name $VNET `
        --name $SUBNET_NODES `
        --network-security-group $NSG | Out-Null
    
    # 创建 Pod 子网
    Write-Info "创建 Pod 子网: $SUBNET_PODS"
    az network vnet subnet create `
        --resource-group $RG `
        --vnet-name $VNET `
        --name $SUBNET_PODS `
        --address-prefixes $POD_SUBNET_CIDR `
        --network-security-group $NSG | Out-Null
    
    # 创建路由表
    Write-Info "创建路由表: $ROUTE_TABLE"
    az network route-table create `
        --resource-group $RG `
        --name $ROUTE_TABLE `
        --location $Location | Out-Null
    
    # 关联路由表到子网
    az network vnet subnet update `
        --resource-group $RG `
        --vnet-name $VNET `
        --name $SUBNET_NODES `
        --route-table $ROUTE_TABLE | Out-Null
    
    # 创建存储账户
    $global:STORAGE_ACCOUNT = "$STORAGE_ACCOUNT_PREFIX$(Get-Random -Maximum 9999)"
    Write-Info "创建存储账户: $global:STORAGE_ACCOUNT"
    az storage account create `
        --resource-group $RG `
        --name $global:STORAGE_ACCOUNT `
        --location $Location `
        --sku Standard_LRS `
        --kind StorageV2 | Out-Null
    
    # 获取存储密钥
    $global:STORAGE_KEY = $(az storage account keys list `
        --resource-group $RG `
        --account-name $global:STORAGE_ACCOUNT `
        --query '[0].value' -o tsv)
    
    Write-Info "基础设施创建完成"
    Write-Host ""
    Write-Host "存储账户信息 (请保存):" -ForegroundColor Yellow
    Write-Host "  Account: $global:STORAGE_ACCOUNT"
    Write-Host "  Key: $global:STORAGE_KEY"
}

# ==================== 步骤: Master 节点 ====================
function Deploy-Master {
    Write-Step "2/6 部署 Master 节点"
    
    # 创建 cloud-init 脚本
    $cloudInit = @"
#cloud-config
package_update: true
package_upgrade: true

packages:
  - apt-transport-https
  - ca-certificates
  - curl
  - gnupg

runcmd:
  # 关闭 swap
  - swapoff -a
  - sed -i '/ swap / s/^/#/' /etc/fstab
  
  # 加载内核模块
  - echo "overlay" >> /etc/modules-load.d/k8s.conf
  - echo "br_netfilter" >> /etc/modules-load.d/k8s.conf
  - modprobe overlay
  - modprobe br_netfilter
  
  # 网络配置
  - echo "net.bridge.bridge-nf-call-iptables = 1" >> /etc/sysctl.d/k8s.conf
  - echo "net.bridge.bridge-nf-call-ip6tables = 1" >> /etc/sysctl.d/k8s.conf
  - echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.d/k8s.conf
  - sysctl --system
"@
    
    $cloudInitPath = "$env:TEMP\cloud-init-master.yaml"
    $cloudInit | Out-File -FilePath $cloudInitPath -Encoding utf8
    
    Write-Info "创建 Master VM: $MASTER_NAME"
    az vm create `
        --resource-group $RG `
        --name $MASTER_NAME `
        --image $IMAGE `
        --size $VMSize `
        --vnet-name $VNET `
        --subnet $SUBNET_NODES `
        --nsg $NSG `
        --public-ip-sku Standard `
        --admin-username $ADMIN_USER `
        --generate-ssh-keys `
        --custom-data $cloudInitPath | Out-Null
    
    # 获取 IP
    $global:MASTER_PUBLIC_IP = $(az vm show -d -g $RG -n $MASTER_NAME --query publicIps -o tsv)
    $global:MASTER_PRIVATE_IP = $(az vm show -d -g $RG -n $MASTER_NAME --query privateIps -o tsv)
    
    Write-Info "Master 部署完成"
    Write-Host "  Public IP: $global:MASTER_PUBLIC_IP"
    Write-Host "  Private IP: $global:MASTER_PRIVATE_IP"
    
    # 添加路由
    Write-Info "配置 Master Pod 路由..."
    az network route-table route create `
        --resource-group $RG `
        --route-table-name $ROUTE_TABLE `
        --name "route-to-master-pods" `
        --address-prefix "10.0.2.0/25" `
        --next-hop-type VirtualAppliance `
        --next-hop-ip-address $global:MASTER_PRIVATE_IP 2>$null | Out-Null
    
    # 清理临时文件
    Remove-Item $cloudInitPath -Force
}

# ==================== 步骤: Worker 节点 ====================
function Deploy-Worker {
    Write-Step "3/6 部署 Worker 节点"
    
    Write-Info "创建 Worker VM: $WORKER_NAME"
    az vm create `
        --resource-group $RG `
        --name $WORKER_NAME `
        --image $IMAGE `
        --size $VMSize `
        --vnet-name $VNET `
        --subnet $SUBNET_NODES `
        --nsg $NSG `
        --public-ip-sku Standard `
        --admin-username $ADMIN_USER `
        --generate-ssh-keys | Out-Null
    
    $global:WORKER_PUBLIC_IP = $(az vm show -d -g $RG -n $WORKER_NAME --query publicIps -o tsv)
    $global:WORKER_PRIVATE_IP = $(az vm show -d -g $RG -n $WORKER_NAME --query privateIps -o tsv)
    
    Write-Info "Worker 部署完成"
    Write-Host "  Public IP: $global:WORKER_PUBLIC_IP"
    Write-Host "  Private IP: $global:WORKER_PRIVATE_IP"
    
    # 添加路由
    Write-Info "配置 Worker Pod 路由..."
    az network route-table route create `
        --resource-group $RG `
        --route-table-name $ROUTE_TABLE `
        --name "route-to-worker-pods" `
        --address-prefix "10.0.2.128/25" `
        --next-hop-type VirtualAppliance `
        --next-hop-ip-address $global:WORKER_PRIVATE_IP 2>$null | Out-Null
}

# ==================== 步骤: 显示安装指南 ====================
function Show-InstallGuide {
    Write-Step "4/6 K8s 安装指南"
    
    # 获取 IP (如果未设置)
    if (-not $global:MASTER_PUBLIC_IP) {
        $global:MASTER_PUBLIC_IP = $(az vm show -d -g $RG -n $MASTER_NAME --query publicIps -o tsv 2>$null)
        $global:MASTER_PRIVATE_IP = $(az vm show -d -g $RG -n $MASTER_NAME --query privateIps -o tsv 2>$null)
    }
    if (-not $global:WORKER_PUBLIC_IP) {
        $global:WORKER_PUBLIC_IP = $(az vm show -d -g $RG -n $WORKER_NAME --query publicIps -o tsv 2>$null)
        $global:WORKER_PRIVATE_IP = $(az vm show -d -g $RG -n $WORKER_NAME --query privateIps -o tsv 2>$null)
    }
    
    # 获取存储账户
    if (-not $global:STORAGE_ACCOUNT) {
        $global:STORAGE_ACCOUNT = $(az storage account list -g $RG --query '[0].name' -o tsv 2>$null)
        if ($global:STORAGE_ACCOUNT) {
            $global:STORAGE_KEY = $(az storage account keys list -g $RG -n $global:STORAGE_ACCOUNT --query '[0].value' -o tsv)
        }
    }
    
    Write-Host @"
================================================================================
                        VM 和 K8s 安装指南
================================================================================

【步骤 1】SSH 到 Master 节点
--------------------------
ssh $ADMIN_USER@$global:MASTER_PUBLIC_IP

【步骤 2】在 Master 上执行以下脚本安装 K8s
-----------------------------------------
# 复制以下脚本到 Master 执行:

# 安装 containerd
sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
sudo chmod a+r /etc/apt/keyrings/docker.gpg
echo "deb [arch=`$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu `$(. /etc/os-release && echo "`$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
sudo apt-get update
sudo apt-get install -y containerd.io
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sudo systemctl restart containerd
sudo systemctl enable containerd

# 安装 kubeadm/kubelet/kubectl
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.29/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.29/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list
sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl

# 初始化集群 (使用 Azure CNI 网络)
sudo kubeadm init --pod-network-cidr=$POD_SUBNET_CIDR --service-cidr=$SERVICE_CIDR

# 配置 kubectl
mkdir -p `$HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf `$HOME/.kube/config
sudo chown `$(id -u):`$(id -g) `$HOME/.kube/config

# 安装 CNI 插件 (bridge 模式)
sudo mkdir -p /opt/cni/bin /etc/cni/net.d
curl -L https://github.com/containernetworking/plugins/releases/download/v1.4.0/cni-plugins-linux-amd64-v1.4.0.tgz | sudo tar -xz -C /opt/cni/bin

cat <<EOF | sudo tee /etc/cni/net.d/10-bridge.conflist
{
    "cniVersion": "0.4.0",
    "name": "bridge",
    "plugins": [
        {
            "type": "bridge",
            "bridge": "cni0",
            "isGateway": true,
            "ipMasq": true,
            "ipam": {
                "type": "host-local",
                "subnet": "10.0.2.0/25",
                "rangeStart": "10.0.2.10",
                "rangeEnd": "10.0.2.126",
                "routes": [{"dst": "0.0.0.0/0"}],
                "gateway": "10.0.2.1"
            }
        },
        {"type": "portmap", "capabilities": {"portMappings": true}}
    ]
}
EOF

# 获取 join 命令
kubeadm token create --print-join-command

【步骤 3】SSH 到 Worker 节点并加入集群
-------------------------------------
ssh $ADMIN_USER@$global:WORKER_PUBLIC_IP

# 在 Worker 上执行同样的 containerd 和 kubeadm 安装步骤
# 然后执行从 Master 获取的 join 命令

# 安装 CNI 插件 (注意 IP 范围不同)
sudo mkdir -p /opt/cni/bin /etc/cni/net.d
curl -L https://github.com/containernetworking/plugins/releases/download/v1.4.0/cni-plugins-linux-amd64-v1.4.0.tgz | sudo tar -xz -C /opt/cni/bin

cat <<EOF | sudo tee /etc/cni/net.d/10-bridge.conflist
{
    "cniVersion": "0.4.0",
    "name": "bridge",
    "plugins": [
        {
            "type": "bridge",
            "bridge": "cni0",
            "isGateway": true,
            "ipMasq": true,
            "ipam": {
                "type": "host-local",
                "subnet": "10.0.2.128/25",
                "rangeStart": "10.0.2.130",
                "rangeEnd": "10.0.2.254",
                "routes": [{"dst": "0.0.0.0/0"}],
                "gateway": "10.0.2.129"
            }
        },
        {"type": "portmap", "capabilities": {"portMappings": true}}
    ]
}
EOF

【步骤 4】在 Master 上安装 Azure File CSI Driver
-----------------------------------------------
# 回到 Master

# 安装 Helm
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# 安装 Azure File CSI Driver
helm repo add azurefile-csi-driver https://raw.githubusercontent.com/kubernetes-sigs/azurefile-csi-driver/master/charts
helm repo update
helm install azurefile-csi-driver azurefile-csi-driver/azurefile-csi-driver \
    --namespace kube-system \
    --set controller.replicas=1

# 创建存储密钥 Secret
kubectl create secret generic azure-storage-secret \
    --from-literal=azurestorageaccountname=$global:STORAGE_ACCOUNT \
    --from-literal=azurestorageaccountkey=$global:STORAGE_KEY \
    -n kube-system

# 创建 StorageClass
cat <<EOF | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: azurefile-standard
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: file.csi.azure.com
parameters:
  skuName: Standard_LRS
  secretNamespace: kube-system
  secretName: azure-storage-secret
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
mountOptions:
  - dir_mode=0777
  - file_mode=0777
EOF

================================================================================
                              存储账户信息
================================================================================
存储账户: $global:STORAGE_ACCOUNT
存储密钥: $global:STORAGE_KEY

================================================================================
"@ -ForegroundColor White
}

# ==================== 步骤: 显示信息 ====================
function Show-ClusterInfo {
    Write-Step "集群信息"
    
    $masterPubIP = $(az vm show -d -g $RG -n $MASTER_NAME --query publicIps -o tsv 2>$null)
    $masterPrivIP = $(az vm show -d -g $RG -n $MASTER_NAME --query privateIps -o tsv 2>$null)
    $workerPubIP = $(az vm show -d -g $RG -n $WORKER_NAME --query publicIps -o tsv 2>$null)
    $workerPrivIP = $(az vm show -d -g $RG -n $WORKER_NAME --query privateIps -o tsv 2>$null)
    $storageAccount = $(az storage account list -g $RG --query '[0].name' -o tsv 2>$null)
    
    Write-Host @"
================================================================================
                           K8s 集群信息 (Azure CNI)
================================================================================

资源组: $RG
区域: $Location

【网络配置】
VNet: $VNET ($VNET_CIDR)
Node 子网: $SUBNET_NODES ($NODE_SUBNET_CIDR)
Pod 子网: $SUBNET_PODS ($POD_SUBNET_CIDR)
Service CIDR: $SERVICE_CIDR

【节点信息】
Master ($MASTER_NAME):
  Public IP:  $masterPubIP
  Private IP: $masterPrivIP
  SSH: ssh $ADMIN_USER@$masterPubIP

Worker ($WORKER_NAME):
  Public IP:  $workerPubIP
  Private IP: $workerPrivIP
  SSH: ssh $ADMIN_USER@$workerPubIP

【存储】
Storage Account: $storageAccount

================================================================================
"@ -ForegroundColor White
}

# ==================== 步骤: 清理 ====================
function Cleanup-Resources {
    Write-Step "清理资源"
    
    $confirm = Read-Host "确定要删除资源组 $RG 及其所有资源吗? (yes/no)"
    if ($confirm -eq "yes") {
        Write-Info "删除资源组: $RG"
        az group delete --name $RG --yes --no-wait
        Write-Info "删除请求已提交，资源将在后台清理"
    } else {
        Write-Warning "已取消清理操作"
    }
}

# ==================== 主程序 ====================
Write-Host ""
Write-Host "================================================" -ForegroundColor Magenta
Write-Host "  Kubernetes 集群部署 - Azure CNI + Azure File  " -ForegroundColor Magenta
Write-Host "================================================" -ForegroundColor Magenta
Write-Host ""

# 检查 Azure 登录
if (-not (Test-AzLogin)) {
    exit 1
}

# 根据步骤执行
switch ($Step) {
    "all" {
        Deploy-Infrastructure
        Deploy-Master
        Deploy-Worker
        Show-InstallGuide
    }
    "infra" {
        Deploy-Infrastructure
    }
    "master" {
        Deploy-Master
    }
    "worker" {
        Deploy-Worker
    }
    "app" {
        Write-Step "部署测试应用"
        Write-Host "请参考 K8s-AzureCNI-Deployment-Guide.md 中的应用部署步骤" -ForegroundColor Yellow
    }
    "info" {
        Show-ClusterInfo
    }
    "cleanup" {
        Cleanup-Resources
    }
}

Write-Host ""
Write-Host "完成!" -ForegroundColor Green
