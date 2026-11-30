# HCI Assets for deployment validation

The templates & scripts in this folder are designed to support the testing of Azure Stack HCI scenarios using nested virtualization on a VM deployed in Azure.

The module creates an Azure VM, then uses a series of PowerShell Managed Run Commands and Deployment Scripts to prepare the host VM and deploy the nested Azure Stack HCI VMs. To simplify the design, the host VM is also configured as an AD domain controller, DNS server, DHCP server, and RRAS router, in addition to a Hyper-v host. The deployment is zero-touch to support pipeline deployments.

The HCI Node VMs are brought to the point of Arc initialization. Deployment of the Azure Stack HCI cluster on top of the node VMs requires additional steps, either taken through the Portal or another IaC template.

## Capabilities

- HCI Cluster Size: The number of Azure Stack HCI nodes is determined by the `hciNodeCount` parameter. For each node, an additional data disk is added to the host VM. The host VM must be sized appropriately to accommodate the count of nodes (RAM and CPUs), but the solution is best suited for smaller clusters (1-4 nodes)
- Spot VM: The host VM can be configured as a spot VM to reduce cost; however depending on the evication rate of the chosen spot SKU, this may be problematic--for example, if the VM is evicted during deployment of the HCI cluster.
- Switched and switchless support: the module supports switched and switchless cluster designs with the `switchlessStorageConfig` parameter
- Idempotence: The deployment has been written to be idempotent in most scenarios, so re-running after fixing an issue with a failed deployment is valid.
- Existing VNET association: the host VM can be connected to an existing VNET by passing the `vnetSubnetID` parameter--which can help with troubleshooting; otherwise, a new VNET is created.
- VHDX or ISO HCI OS source: the HCI node VMs are built with the Azure Stack HCI OS installed. The OS can be sourced from either a VHDX or an ISO file using either the `hciVHDXDownloadURL` or `hciISODownloadURL` parameters.
- Deployment with a proxy and/or Arc Gateway

## Troubleshooting

### Credentials

By default, the Domain Admin account and local administrator accounts have the username `admin-hci` and the password for these accounts is set by the `localAdminPassword` parameter. If you pass a random value to this parameter, but later need the password for troubleshooting a deployment issue, here are a couple options:

- Use a Run Command on the host VM to reset the admin password. Ex: `net user admin-hci '<aNewKnownValue1>'`
- Use a Run Command to decrypt the exported password stored locally on the host VM. Note, this password is encrypted to the SYSTEM account, so you must use Run Command or a tool like PSExec to decrypt it. Ex:

  ```powershell
  $c = Import-CliXML -Path 'C:\temp\hciHostDeployAdminCred.xml'
  $c.GetNetworkCredential().password
  ```

### Logging

All Run Command scripts log activity to the `C:\temp\hciHostDeploy.log` path on the host VM.

It is also possible to review Run Command output with a REST call, making sure you expand the instance view. For example: `invoke-azrest -path '/subscriptions/<subscriptionId>/resourceGroups/<resourceGroup>/providers/Microsoft.Compute/virtualMachines/hciHost01/runCommands/runCommand6?api-version=2024-07-01&$expand=instanceView'`

## Using this module for a host through Arc initialization-only deployment

To use this Bicep module, you'll need to download a copy then supply values for the required parameters. Follow these steps:

1. Clone the repository with Git: `git clone https://github.com/Azure/bicep-registry-modules.git`
1. Navigate to this directory `avm\utilities\e2e-template-assets\templates\azure-stack-hci\modules\azureStackHCIHost` and review the parameters at the top of the `hciHostDeployment.bicep` file. Provide values as required by hardcoding them into the Bicep file or by building a parameters file.
1. Run the Bicep deployment. For example: `az deployment group create -f .\avm\utilities\e2e-template-assets\templates\azure-stack-hci\modules\azureStackHCIHost\hciHostDeployment.bicep`
1. When the deployment completes, the HCI nodes will be ready for an HCI cluster to be deployed on them. For example, you could use the Bicep module at this path `avm\res\azure-stack-hci\cluster\main.bicep` or using the Azure Portal.

## Running the CI tests on an existing Azure Local instance

Instead of the nested environment that `platform.hci.prepare.yml` builds, the module workflows can test on an existing Azure Local instance. The CI then needs no subscription-scope permission and never creates or deletes resource groups. An administrator prepares, once:

1. A control resource group named as `controlResourceGroupName` in `environment.json`, with the tags `avm-environment=azure-local-external`, `avm-state=Idle` and `avm-active-owner` (empty). The CI uses these tags as a lock, so only one test runs at a time.
1. An empty test resource group `rg-avm-ci-azure-local-test` in the region of `environment.json`. Every test deploys into it at resource-group scope, and cleanup empties it again.
1. The environment secret `HCI_EXISTING_FOUNDATION`: a JSON object with `customLocationResourceId` and `vSwitchName` of the existing instance, and optionally `kubernetesVersion`. The custom location must be in the test subscription and outside the two CI groups.
1. The environment secret `HCI_LOG_MASKS`: one name per line (at least 4 characters each) that must never appear in public logs, such as the instance's cluster, node, domain and resource bridge names. The consumer refuses to run without it. It also masks the subscription, tenant and client IDs, the subscription's name in the pool, and the custom location and virtual switch names, in their original, lower and upper case. Give the reserved subscription a neutral pool name of at least 4 characters.
1. All subscription, tenant, client and management group IDs as environment secrets of `avm-validation`, never as variables: a step prints its variables before log masks apply, so on forks the HCI jobs fail before any step reads such variables. Set no other variables either, and leave management group IDs unset: the HCI CI doesn't use them, and the workflows read them at a level whose values every step prints.
1. Custom roles for the CI identity, with explicit actions only:
   - On the control group: `Microsoft.Resources/subscriptions/resourceGroups/read` and `Microsoft.Resources/tags/write`.
   - On the custom location only: `Microsoft.ExtendedLocation/customLocations/read` and `Microsoft.ExtendedLocation/customLocations/deploy/action`.
   - On the test group: resource group and deployment read, write, delete and validate actions, `Microsoft.Authorization/locks/read`, and the read, write and delete actions of the module under test.

   The CI needs no role that can grant permissions. Tests that create role assignments, user-assigned identities, Key Vaults or deployment scripts keep their `.e2eignore` and run outside the CI. The only managed identity the CI creates is the system-assigned identity of the virtual machine test's Arc machine, which gets no role assignment. Before taking the lock, the consumer converts the test to resource-group scope and compares what it could deploy with the module's entry in `external-allowed-resource-types.json`. It refuses any other resource type, linked templates, nested deployments into another scope, and managed identities on types the entry doesn't name for them.

Cleanup never removes the control group or anything in the custom location's resource group. After a failed or uncertain test, the lock stays taken until an operator empties the test group and resets the tags. The tag lock serializes runs from one repository only: don't point the CI of two repositories at the same control and test groups.

## Using this template for an end-to-end HCI cluster deployment in Azure

This walkthrough deploys a standalone cluster. Shared CI infrastructure is prepared separately by `platform.hci.prepare.yml`; ordinary CI tests validate and use the prepared environment.

1. Clone the repository with Git: `git clone https://github.com/Azure/bicep-registry-modules.git`
1. Pick one of the E2E test templates in `avm\res\azure-stack-hci\cluster\tests\e2e`. Their `enforcedLocation` parameter defaults to the shared CI region in `utilities\e2e-template-assets\module-specific\azure-stack-hci\environment.json` (currently `australiaeast`). To choose another region for a standalone deployment, pass this parameter without changing the shared CI configuration.
1. Create a parameter object in PowerShell to pass to the deployment. For example:

   ```powershell
   $templateParameterObjectAIRS = @{
       'arbDeploymentServicePrincipalSecret' = (Read-Host -AsSecureString -Prompt 'arbDeploymentServicePrincipalSecret')
       'localAdminAndDeploymentUserPass'     = (Read-Host -AsSecureString -Prompt 'localAdminAndDeploymentUserPass')
       'arbDeploymentSPObjectId'             = '4aceef22-f89f-42e8-8d8b-5aa3fb8fb57b'
       'arbDeploymentAppId'                  = '6e9515aa-715d-4a18-bdfe-463e8a004ffe'
       'hciResourceProviderObjectId'         = 'e44d5f5e-21c6-4b3a-b697-e1236d00b006'
       'enforcedLocation'                    = 'australiaeast'
       'deploymentPrefix'                    = -join ((97..122) | Get-Random -Count 5 | ForEach-Object { [char]$_ })
   }
   ```

1. Execute the deployment. The command's `-Location` selects the subscription deployment metadata location, not the HCI resource region controlled by `enforcedLocation`. Example: `new-AzSubscriptionDeployment -TemplateFile C:\Users\mbratschun\repos\bicep-registry-modules\avm\res\azure-stack-hci\cluster\tests\e2e\2nodeswitched.defaults\main.test.bicep -TemplateParameterObject $templateParameterObjectBAMI24H2 -Location australiaeast`
