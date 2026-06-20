# optimumpool-vm — Step-by-Step Guide (Terraform + GitLab CI/CD → Azure VM)

A walkthrough for a devops engineer joining this repo. Read top to bottom — each section
is a step, and explanations live as **comments inside the code blocks** so you can see
exactly what each line does in context.

---

## Step 0 — What you're looking at

```text
optimumpool-vm/
├── .gitlab-ci.yml     # Defines the pipeline: validate -> plan -> deploy
├── main.tf            # All Azure infrastructure (network, firewall, VM)
├── variables.tf        # Inputs Terraform expects from outside (just the VM password)
└── outputs.tf           # Values Terraform prints back to you after a successful apply

# End result: one Windows Server VM running in Azure, reachable over RDP (3389)
# and exposing port 8080 for a Spring Boot app, with state tracked inside GitLab
# instead of on anyone's laptop.
```

---

## Step 1 — Understand the Terraform backend (where state lives)

```hcl
# main.tf

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"          # Pin to v3.x of the AzureRM provider
    }
  }

  # This block is INTENTIONALLY EMPTY in the source code.
  # GitLab fills it in at runtime via `-backend-config` flags passed during
  # `terraform init` (see Step 3). This is GitLab's built-in HTTP state backend:
  # https://docs.gitlab.com/ee/user/infrastructure/iac/terraform_state.html
  # No S3 bucket / Azure Storage Account needed — GitLab stores & locks the
  # .tfstate file for you, versioned, under Operate -> Terraform states.
  backend "http" {}
}

provider "azurerm" {
  features {}
  # NOTE: no credentials here. The azurerm provider auto-reads
  # ARM_CLIENT_ID, ARM_CLIENT_SECRET, ARM_TENANT_ID, ARM_SUBSCRIPTION_ID
  # from environment variables. You MUST set these as GitLab CI/CD variables
  # or every job fails at init/plan. See Step 4.
  # Docs: https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/guides/service_principal_client_secret
}
```

---

## Step 2 — Understand the Azure resources being built

```hcl
# main.tf (continued) — read this as a build order, top to bottom.
# Each resource references the one above it, so Terraform builds them in
# dependency order automatically.

# 1) Resource Group — the folder everything else lives inside.
resource "azurerm_resource_group" "rg" {
  name     = "dev-environment-rg"
  location = "eastus2"
}

# 2) Virtual Network + Subnet — the private network the VM's NIC attaches to.
resource "azurerm_virtual_network" "vnet" {
  name                = "dev-vnet"
  address_space       = ["10.0.0.0/16"]
  location            = azurerm_resource_group.rg.location   # inherits from rg
  resource_group_name = azurerm_resource_group.rg.name
}

resource "azurerm_subnet" "subnet" {
  name                 = "internal-dev-subnet"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.1.0/24"]
}

# 3) Network Security Group — the firewall. Two inbound rules:
resource "azurerm_network_security_group" "nsg" {
  name                = "dev-vm-nsg"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  security_rule {
    name                       = "RDP"
    priority                   = 1001
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    destination_port_range     = "3389"   # Windows Remote Desktop
    source_address_prefix      = "*"      # open to the WHOLE internet — see Step 9
    destination_address_prefix = "*"
    source_port_range          = "*"
  }

  security_rule {
    name                       = "Spring-App-Gateway"
    priority                   = 1002
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    destination_port_range     = "8080"   # Your Spring Boot app's port
    source_address_prefix      = "*"      # also open to everyone
    destination_address_prefix = "*"
    source_port_range          = "*"
  }
}

# 4) Public IP — Standard SKU + Static so the address never changes between
#    reboots/applies. (Basic SKU is deprecated by Azure, hence "Standard".)
resource "azurerm_public_ip" "public_ip" {
  name                = "dev-vm-ip"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

# 5) Network Interface — glues the subnet + public IP together for the VM.
resource "azurerm_network_interface" "nic" {
  name                = "dev-vm-nic"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.subnet.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.public_ip.id
  }

  depends_on = [azurerm_subnet.subnet]   # explicit, though implied by reference above
}

# 6) The actual Windows VM.
resource "azurerm_windows_virtual_machine" "vm" {
  name                = "dev-win-vm"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  size                = "Standard_D2s_v3"            # 2 vCPU / 8GB RAM
  admin_username      = "azureuser"
  admin_password      = var.windows_admin_password    # comes from variables.tf -> CI var

  network_interface_ids = [azurerm_network_interface.nic.id]

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"   # SSD-backed managed disk
    disk_size_gb         = 127
  }

  source_image_reference {
    publisher = "MicrosoftWindowsServer"
    offer     = "WindowsServer"
    sku       = "2022-Datacenter"
    version   = "latest"
  }
}
```

```hcl
# variables.tf — the ONE input this project takes from outside.
variable "windows_admin_password" {
  type      = string
  sensitive = true   # tells Terraform to redact this from CLI/plan output logs
}
```

```hcl
# outputs.tf — printed to the job log after a successful `terraform apply`.
output "connect_via_windows_rdp" {
  value       = azurerm_public_ip.public_ip.ip_address
  description = "Target Public IP Address for Remote Desktop Connection"
}
```

📘 Reference: [azurerm provider resource docs](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs)

---

## Step 3 — Walk through the pipeline file

```yaml
# .gitlab-ci.yml

image:
  name: hashicorp/terraform:light   # Pre-built image with the `terraform` CLI baked in
  entrypoint:
    - '/usr/bin/env'
    - 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
    # ^ Overrides the image's default entrypoint so GitLab can run its own
    #   shell scripts inside the container instead of going straight to `terraform`.

variables:
  # These four wire the empty `backend "http" {}` block (Step 1) to GitLab's
  # built-in state storage. You don't set these manually — GitLab predefines
  # CI_API_V4_URL / CI_PROJECT_ID / CI_JOB_TOKEN for every pipeline.
  TF_ADDRESS: "${CI_API_V4_URL}/projects/${CI_PROJECT_ID}/terraform/state/dev-azure-vm"
  TF_HTTP_USERNAME: "gitlab-ci-token"
  TF_HTTP_PASSWORD: "${CI_JOB_TOKEN}"
  TF_HTTP_LOCK_METHOD: "POST"
  TF_HTTP_UNLOCK_METHOD: "DELETE"

cache:
  key: dev-terraform-cache
  paths:
    - .terraform/        # caches downloaded provider plugins between jobs/runs
                          # (faster pipelines, doesn't re-download azurerm every time)

stages:
  - validate
  - plan
  - deploy
  # Stages run in this order; jobs within a stage run in parallel (we only
  # have one job per stage here, so effectively fully sequential).

before_script:
  # Runs before EVERY job below. This is what actually connects Terraform
  # to GitLab's state backend (see Step 1's empty backend block).
  - terraform init
      -backend-config="address=${TF_ADDRESS}"
      -backend-config="lock_address=${TF_ADDRESS}/lock"
      -backend-config="unlock_address=${TF_ADDRESS}/lock"
      -reconfigure        # forces fresh backend config each job, no stale cache

validate:
  stage: validate
  script:
    - terraform validate   # syntax/config sanity check — no Azure API calls, fast

plan:
  stage: plan
  script:
    - terraform plan
        -var="windows_admin_password=${WIN_PASSWORD}"   # from CI/CD variable, see Step 4
        -replace="azurerm_network_security_group.nsg"    # forces NSG rebuild every run
        -out=tfplan                                       # saves the computed plan to a file
  artifacts:
    name: "plan"
    paths:
      - tfplan            # makes the plan file available to the NEXT stage
    expire_in: 2 days      # if `deploy` isn't run within 2 days, re-run `plan` first

apply:
  stage: deploy
  environment:
    name: development     # shows up under Operate -> Environments in GitLab UI
  script:
    - terraform apply -input=false tfplan
      # Applies the EXACT plan saved above — not a freshly recalculated one.
      # This guarantees "what you reviewed" == "what gets applied".
  dependencies:
    - plan                 # pulls the `tfplan` artifact from the plan job
  when: manual              # does NOT run automatically — needs a human click
  only:
    - main                  # only runnable on pipelines from the main branch
```

📘 Reference: [GitLab CI/CD `.gitlab-ci.yml` keyword reference](https://docs.gitlab.com/ee/ci/yaml/)
📘 Reference: [GitLab managed Terraform state](https://docs.gitlab.com/ee/user/infrastructure/iac/terraform_state.html)

### Pipeline flow at a glance

```text
push/MR to main
      │
      ▼
 [validate]  terraform validate
      │
      ▼
   [plan]    terraform plan ──► tfplan (artifact, 2-day expiry)
      │
      ▼
  [deploy]   ⏸ waits for a manual click in the GitLab UI
      │
      ▼
            terraform apply tfplan ──► VM created, public IP printed in logs
```

---

## Step 4 — Set up required GitLab CI/CD variables (do this BEFORE first run)

```text
# Project -> Settings -> CI/CD -> Variables -> Add variable
# Mark all of these "Masked" + "Protected".

WIN_PASSWORD          # Windows admin password. Azure rules: 12+ chars,
                       # 3 of (uppercase / lowercase / digit / symbol).

ARM_CLIENT_ID          # Service Principal "appId" — NOT referenced anywhere
ARM_CLIENT_SECRET      # in .gitlab-ci.yml or main.tf by name, but the azurerm
ARM_SUBSCRIPTION_ID    # provider reads these from the environment automatically.
ARM_TENANT_ID          # Forget one of these -> auth error at `terraform init`/`plan`.
```

```bash
# One-time setup: create the Azure Service Principal these 4 vars come from.
# Run this from a machine already logged into Azure CLI (`az login`).

az ad sp create-for-rbac \
  --name "gitlab-optimumpool-vm" \
  --role="Contributor" \
  --scopes="/subscriptions/<your-subscription-id>"

# Output maps to GitLab variables like so:
#   "appId"       -> ARM_CLIENT_ID
#   "password"    -> ARM_CLIENT_SECRET
#   "tenant"      -> ARM_TENANT_ID
# ARM_SUBSCRIPTION_ID is the <your-subscription-id> you passed in above.
```

📘 Reference: [Authenticating to Azure with a Service Principal](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/guides/service_principal_client_secret)
📘 Reference: [GitLab CI/CD variables docs](https://docs.gitlab.com/ee/ci/variables/)

---

## Step 5 — Run the pipeline (first deploy)

```text
1. Push/merge a commit to `main` (or open an MR targeting `main`).
2. GitLab auto-runs `validate` then `plan`.
   -> Open the `plan` job log and READ the proposed changes before continuing.
3. Go to Build -> Pipelines -> open the pipeline -> click the manual ▶ `apply` job.
4. Once `apply` finishes, open the job log (or Operate -> Terraform states)
   and copy the `connect_via_windows_rdp` output value — that's the VM's public IP.
```

```text
# Step 6 — Connect to the VM

Tool:      Windows: mstsc.exe (Remote Desktop Connection)
           Mac:     Microsoft Remote Desktop (App Store)
Address:   <the IP printed in Step 5.4>
Username:  azureuser
Password:  <the value you stored in WIN_PASSWORD>
```

---

## Step 7 — Making changes later

```text
- Change a resource (VM size, region, add a resource, etc.)
    -> edit main.tf -> commit to a branch -> open an MR
    -> review the `plan` job diff on the MR before merging

- Change the VM admin password
    -> update the WIN_PASSWORD CI/CD variable
    -> re-run the pipeline
    NOTE: Azure VM passwords aren't readable back by Terraform, so it won't
    detect "drift" and won't automatically rebuild the VM just because the
    variable changed — you'd need to taint/replace the VM resource manually
    if you want the live password to actually change.

- Tear everything down (no `destroy` job exists in this pipeline yet)
    -> run locally:
       terraform init -backend-config="address=${TF_ADDRESS}" ...   (see Step 3)
       terraform destroy -var="windows_admin_password=${WIN_PASSWORD}"
```


---

## Step 8 — Things worth fixing soon (flag these to your lead)

```text
1. NSG rules use source_address_prefix = "*" on BOTH 3389 and 8080 — open to
   the entire internet. Restrict to your office/VPN CIDR range instead.

2. `-replace="azurerm_network_security_group.nsg"` in the plan job forces
   the firewall to be destroyed + recreated on EVERY pipeline run — a few
   seconds of exposure/downtime each deploy. Looks like a leftover debug
   flag; safe to remove once whatever it was working around is fixed.

3. No `destroy` stage — tearing down the environment currently requires
   running Terraform locally/manually.

4. Single shared state (`dev-azure-vm`), no per-branch or per-environment
   isolation — fine for one dev VM, won't scale to staging/prod without
   restructuring (separate TF_ADDRESS per environment, or workspaces).

5. Resource group name, region, and VM size are hardcoded in main.tf rather
   than exposed as variables — any change means editing code, not passing
   a -var.
```

---

## Reference links

| Topic | Link |
|---|---|
| GitLab CI/CD `.gitlab-ci.yml` syntax | https://docs.gitlab.com/ee/ci/yaml/ |
| GitLab CI/CD variables | https://docs.gitlab.com/ee/ci/variables/ |
| GitLab-managed Terraform state (HTTP backend) | https://docs.gitlab.com/ee/user/infrastructure/iac/terraform_state.html |
| GitLab `environment` keyword | https://docs.gitlab.com/ee/ci/environments/ |
| Terraform `http` backend | https://developer.hashicorp.com/terraform/language/settings/backends/http |
| Terraform CLI: plan/apply workflow | https://developer.hashicorp.com/terraform/cli/commands/plan |
| AzureRM provider docs (all resources used here) | https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs |
| AzureRM provider — Service Principal auth | https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/guides/service_principal_client_secret |
| Azure NSG security rules | https://learn.microsoft.com/en-us/azure/virtual-network/network-security-groups-overview |
| Azure VM sizes (D-series) | https://learn.microsoft.com/en-us/azure/virtual-machines/dv3-dsv3-series |
| `az ad sp create-for-rbac` reference | https://learn.microsoft.com/en-us/cli/azure/ad/sp |


---

*Last reviewed: June 2026.*
