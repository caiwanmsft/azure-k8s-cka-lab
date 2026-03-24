<#
.SYNOPSIS
    一键部署 Kubernetes Lab 环境到 Azure VM
.DESCRIPTION
    自动化部署 K8s 集群，包括：
    - Azure 基础设施 (VNet, NSG, VMs)
    - Kubernetes 安装 (kubeadm)
    - Azure Cloud Provider (CCM + CSI)
.PARAMETER Step
    指定执行的步骤：all, infra, master, workers, cloudprovider, app, info
.EXAMPLE
    .\deploy-k8s-lab.ps1                    # 执行完整部署
    .\deploy-k8s-lab.ps1 -Step infra        # 只创建基础设施
    .\deploy-k8s-lab.ps1 -Step info         # 显示集群信息
#>

param(
    [ValidateSet("all", "infra", "master", "workers", "cloudprovider", "app", "info", "cleanup")]
    [string]$Step = "all"
)

# ==================== 配置变量 ====================
$RG = "rg-k8s-lab"
$LOCATION = "malaysiawest"
$VNET = "vnet-k8s"
$SUBNET = "subnet-k8s"
$NSG = "nsg-k8s"
$VM_SIZE = "Standard_B2s_v2"
$VM_IMAGE = "Ubuntu2204"
$ADMIN_USER = "azureuser"
$SCRIPT_DIR = $PSScriptRoot

# ==================== 函数定义 ====================

function Write-Step {
    param([string]$Message)
    Write-Host "`n========================================" -ForegroundColor Cyan
    Write-Host "  $Message" -ForegroundColor Cyan
    Write-Host "========================================`n" -ForegroundColor Cyan
}

function Write-Status {
    param([string]$Message, [string]$Status = "INFO")
    $color = switch ($Status) {
        "OK"    { "Green" }
        "WARN"  { "Yellow" }
        "ERROR" { "Red" }
        default { "White" }
    }
    Write-Host "[$Status] $Message" -ForegroundColor $color
}

function Test-AzLogin {
    $account = az account show 2>$null | ConvertFrom-Json
    if (-not $account) {
        Write-Status "请先登录 Azure: az login --tenant <your-tenant-id>" "ERROR"
        exit 1
    }
    Write-Status "已登录: $($account.name)" "OK"
    return $account
}

function Get-VMPublicIP {
    param([string]$VMName)
    return az vm show -g $RG -n $VMName --show-details --query publicIps -o tsv 2>$null
}

function Invoke-SSHCommand {
    param(
        [string]$IP,
        [string]$Command,
        [switch]$Silent
    )
    if ($Silent) {
        ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR "$ADMIN_USER@$IP" $Command 2>$null
    } else {
        ssh -o StrictHostKeyChecking=no "$ADMIN_USER@$IP" $Command
    }
}

# ==================== Phase 1: 基础设施 ====================

function Deploy-Infrastructure {
    Write-Step "Phase 1: 创建 Azure 基础设施"
    
    # 资源组
    Write-Status "创建资源组: $RG"
    az group create -n $RG -l $LOCATION -o none
    
    # VNet
    Write-Status "创建 VNet: $VNET"
    az network vnet create -g $RG -n $VNET --address-prefix 10.0.0.0/16 --subnet-name $SUBNET --subnet-prefix 10.0.1.0/24 -o none
    
    # NSG
    Write-Status "创建 NSG: $NSG"
    az network nsg create -g $RG -n $NSG -o none
    
    # NSG 规则
    Write-Status "配置 NSG 规则"
    az network nsg rule create -g $RG --nsg-name $NSG -n AllowSSH --priority 100 --protocol Tcp --destination-port-ranges 22 --access Allow -o none
    az network nsg rule create -g $RG --nsg-name $NSG -n AllowK8sAPI --priority 110 --protocol Tcp --destination-port-ranges 6443 --access Allow -o none
    az network nsg rule create -g $RG --nsg-name $NSG -n AllowNodePort --priority 120 --protocol Tcp --destination-port-ranges 30000-32767 --access Allow -o none
    az network nsg rule create -g $RG --nsg-name $NSG -n AllowHTTP --priority 130 --protocol Tcp --destination-port-ranges 80 --access Allow -o none
    az network nsg rule create -g $RG --nsg-name $NSG -n AllowAzureLB --priority 140 --protocol '*' --source-address-prefixes AzureLoadBalancer --access Allow -o none
    az network nsg rule create -g $RG --nsg-name $NSG -n AllowVNetInternal --priority 105 --protocol '*' --source-address-prefixes 10.0.1.0/24 --destination-address-prefixes 10.0.1.0/24 --access Allow -o none
    
    # 关联 NSG
    az network vnet subnet update -g $RG --vnet-name $VNET -n $SUBNET --nsg $NSG -o none
    
    # 创建 VMs
    $VMs = @("k8s-master", "k8s-worker", "k8s-worker2")
    foreach ($vm in $VMs) {
        Write-Status "创建 VM: $vm"
        az vm create -g $RG -n $vm --image $VM_IMAGE --size $VM_SIZE --admin-username $ADMIN_USER --generate-ssh-keys --vnet-name $VNET --subnet $SUBNET --public-ip-sku Standard --nsg '""' --assign-identity -o none
    }
    
    # RBAC
    Write-Status "配置 RBAC 权限"
    $SUB_ID = az account show --query id -o tsv
    foreach ($vm in $VMs) {
        $principalId = az vm show -g $RG -n $vm --query identity.principalId -o tsv
        az role assignment create --assignee-object-id $principalId --role Contributor --scope "/subscriptions/$SUB_ID/resourceGroups/$RG" --assignee-principal-type ServicePrincipal -o none 2>$null
    }
    
    Write-Status "基础设施创建完成" "OK"
}

# ==================== Phase 2: 安装 K8s ====================

function Install-Kubernetes {
    Write-Step "Phase 2: 安装 Kubernetes 组件"
    
    $VMs = @(
        @{Name="k8s-master"; IP=(Get-VMPublicIP "k8s-master")},
        @{Name="k8s-worker"; IP=(Get-VMPublicIP "k8s-worker")},
        @{Name="k8s-worker2"; IP=(Get-VMPublicIP "k8s-worker2")}
    )
    
    $installScript = Join-Path $SCRIPT_DIR "install-k8s-node.sh"
    
    foreach ($vm in $VMs) {
        Write-Status "安装 K8s 到 $($vm.Name) ($($vm.IP))"
        scp -o StrictHostKeyChecking=no $installScript "$ADMIN_USER@$($vm.IP):~/" 2>$null
        Invoke-SSHCommand -IP $vm.IP -Command "chmod +x install-k8s.sh && sudo ./install-k8s.sh" -Silent
    }
    
    Write-Status "K8s 组件安装完成" "OK"
}

# ==================== Phase 3: 初始化 Master ====================

function Initialize-Master {
    Write-Step "Phase 3: 初始化 Master 节点"
    
    $MASTER_IP = Get-VMPublicIP "k8s-master"
    
    # 初始化集群
    Write-Status "执行 kubeadm init"
    $initOutput = Invoke-SSHCommand -IP $MASTER_IP -Command "sudo kubeadm init --pod-network-cidr=192.168.0.0/16 2>&1"
    
    # 配置 kubectl
    Write-Status "配置 kubectl"
    Invoke-SSHCommand -IP $MASTER_IP -Command "mkdir -p \$HOME/.kube && sudo cp /etc/kubernetes/admin.conf \$HOME/.kube/config && sudo chown \$(id -u):\$(id -g) \$HOME/.kube/config" -Silent
    
    # 安装 Calico
    Write-Status "安装 Calico CNI"
    Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.26.1/manifests/calico.yaml" -Silent
    
    # 等待 Calico 就绪
    Write-Status "等待 Calico 就绪..."
    Start-Sleep -Seconds 30
    
    # 切换到 VXLAN (关键!)
    Write-Status "配置 Calico VXLAN 模式 (Azure 必需)"
    Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl patch ippool default-ipv4-ippool --type=merge -p '{\"spec\":{\"ipipMode\":\"Never\",\"vxlanMode\":\"Always\"}}'" -Silent
    Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl rollout restart daemonset calico-node -n kube-system" -Silent
    
    # 获取 join 命令
    Write-Status "获取 Worker join 命令"
    $global:JOIN_CMD = Invoke-SSHCommand -IP $MASTER_IP -Command "kubeadm token create --print-join-command"
    
    Write-Status "Master 初始化完成" "OK"
}

# ==================== Phase 4: 加入 Workers ====================

function Join-Workers {
    Write-Step "Phase 4: Worker 节点加入集群"
    
    $MASTER_IP = Get-VMPublicIP "k8s-master"
    
    # 获取 join 命令
    if (-not $global:JOIN_CMD) {
        $global:JOIN_CMD = Invoke-SSHCommand -IP $MASTER_IP -Command "kubeadm token create --print-join-command"
    }
    
    $Workers = @("k8s-worker", "k8s-worker2")
    foreach ($worker in $Workers) {
        $ip = Get-VMPublicIP $worker
        Write-Status "加入 $worker ($ip)"
        Invoke-SSHCommand -IP $ip -Command "sudo $global:JOIN_CMD" -Silent
    }
    
    # 验证
    Start-Sleep -Seconds 10
    Write-Status "验证节点状态"
    Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl get nodes"
    
    Write-Status "Workers 加入完成" "OK"
}

# ==================== Phase 5: Cloud Provider ====================

function Install-CloudProvider {
    Write-Step "Phase 5: 安装 Azure Cloud Provider"
    
    $MASTER_IP = Get-VMPublicIP "k8s-master"
    $SUB_ID = az account show --query id -o tsv
    $TENANT_ID = az account show --query tenantId -o tsv
    
    # 创建 azure.json
    $azureJson = @"
{
    "cloud": "AzurePublicCloud",
    "tenantId": "$TENANT_ID",
    "subscriptionId": "$SUB_ID",
    "resourceGroup": "$RG",
    "location": "$LOCATION",
    "vnetName": "$VNET",
    "vnetResourceGroup": "$RG",
    "subnetName": "$SUBNET",
    "securityGroupName": "$NSG",
    "securityGroupResourceGroup": "$RG",
    "useManagedIdentityExtension": true,
    "useInstanceMetadata": true
}
"@
    
    # 保存到本地
    $azureJsonPath = Join-Path $SCRIPT_DIR "azure.json"
    $azureJson | Out-File -FilePath $azureJsonPath -Encoding utf8 -NoNewline
    
    # 上传到所有节点
    $VMs = @("k8s-master", "k8s-worker", "k8s-worker2")
    foreach ($vm in $VMs) {
        $ip = Get-VMPublicIP $vm
        Write-Status "上传 azure.json 到 $vm"
        scp -o StrictHostKeyChecking=no $azureJsonPath "$ADMIN_USER@${ip}:~/" 2>$null
        Invoke-SSHCommand -IP $ip -Command "sudo mv ~/azure.json /etc/kubernetes/" -Silent
    }
    
    # 安装 Helm
    Write-Status "安装 Helm"
    Invoke-SSHCommand -IP $MASTER_IP -Command "curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash" -Silent
    
    # 安装 CCM
    Write-Status "安装 Cloud Controller Manager"
    Invoke-SSHCommand -IP $MASTER_IP -Command @"
helm repo add cloud-provider-azure https://raw.githubusercontent.com/kubernetes-sigs/cloud-provider-azure/master/helm/repo
helm repo update
helm install azure-cloud-controller-manager cloud-provider-azure/cloud-provider-azure --namespace kube-system --set cloudControllerManager.cloudConfig=/etc/kubernetes/azure.json --set cloudControllerManager.configureCloudRoutes=false
"@ -Silent
    
    # 安装 CSI Driver
    Write-Status "安装 Azure Disk CSI Driver"
    Invoke-SSHCommand -IP $MASTER_IP -Command @"
helm repo add azuredisk-csi-driver https://raw.githubusercontent.com/kubernetes-sigs/azuredisk-csi-driver/master/charts
helm install azuredisk-csi-driver azuredisk-csi-driver/azuredisk-csi-driver --namespace kube-system --set controller.cloudConfig=/etc/kubernetes/azure.json --set node.cloudConfig=/etc/kubernetes/azure.json
"@ -Silent
    
    # 创建 StorageClass
    Write-Status "创建 StorageClass"
    Invoke-SSHCommand -IP $MASTER_IP -Command @"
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
"@ -Silent
    
    Write-Status "Cloud Provider 安装完成" "OK"
}

# ==================== Phase 6: 部署应用 ====================

function Deploy-Application {
    Write-Step "Phase 6: 部署验证应用 (WordPress)"
    
    $MASTER_IP = Get-VMPublicIP "k8s-master"
    $wordpressYaml = Join-Path $SCRIPT_DIR "wordpress.yaml"
    
    if (Test-Path $wordpressYaml) {
        Write-Status "上传 wordpress.yaml"
        scp -o StrictHostKeyChecking=no $wordpressYaml "$ADMIN_USER@${MASTER_IP}:~/" 2>$null
        
        Write-Status "部署 WordPress"
        Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl apply -f ~/wordpress.yaml"
        
        Write-Status "等待部署完成..."
        Start-Sleep -Seconds 60
        
        Write-Status "检查部署状态"
        Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl get pods -n wp-lab && kubectl get svc -n wp-lab"
    } else {
        Write-Status "wordpress.yaml 不存在，跳过应用部署" "WARN"
    }
}

# ==================== 显示信息 ====================

function Show-ClusterInfo {
    Write-Step "集群信息"
    
    $MASTER_IP = Get-VMPublicIP "k8s-master"
    $WORKER_IP = Get-VMPublicIP "k8s-worker"
    $WORKER2_IP = Get-VMPublicIP "k8s-worker2"
    
    Write-Host "`n访问信息:" -ForegroundColor Green
    Write-Host "  Master SSH:  ssh $ADMIN_USER@$MASTER_IP"
    Write-Host "  Worker1 SSH: ssh $ADMIN_USER@$WORKER_IP"
    Write-Host "  Worker2 SSH: ssh $ADMIN_USER@$WORKER2_IP"
    
    Write-Host "`n节点状态:" -ForegroundColor Green
    Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl get nodes"
    
    Write-Host "`n服务状态:" -ForegroundColor Green
    Invoke-SSHCommand -IP $MASTER_IP -Command "kubectl get svc -A | grep -E 'LoadBalancer|wordpress'" 2>$null
    
    Write-Host "`n复制 kubeconfig 到本地:" -ForegroundColor Yellow
    Write-Host "  scp $ADMIN_USER@${MASTER_IP}:~/.kube/config ~/.kube/config-k8s-lab"
}

# ==================== 清理 ====================

function Remove-Lab {
    Write-Step "清理资源"
    
    $confirm = Read-Host "确定要删除资源组 $RG 及其所有资源吗? (yes/no)"
    if ($confirm -eq "yes") {
        Write-Status "正在删除资源组..."
        az group delete -n $RG --yes --no-wait
        Write-Status "删除命令已提交，资源将在后台删除" "OK"
    } else {
        Write-Status "取消删除" "WARN"
    }
}

# ==================== 主程序 ====================

Write-Host @"
╔═══════════════════════════════════════════════════════════════╗
║         Kubernetes Lab 一键部署脚本                           ║
║         Azure VM + kubeadm + Calico + Azure Cloud Provider   ║
╚═══════════════════════════════════════════════════════════════╝
"@ -ForegroundColor Cyan

# 验证登录
$account = Test-AzLogin

switch ($Step) {
    "all" {
        Deploy-Infrastructure
        Install-Kubernetes
        Initialize-Master
        Join-Workers
        Install-CloudProvider
        Deploy-Application
        Show-ClusterInfo
    }
    "infra" { Deploy-Infrastructure }
    "master" { 
        Install-Kubernetes
        Initialize-Master 
    }
    "workers" { Join-Workers }
    "cloudprovider" { Install-CloudProvider }
    "app" { Deploy-Application }
    "info" { Show-ClusterInfo }
    "cleanup" { Remove-Lab }
}

Write-Host "`n部署完成!" -ForegroundColor Green
