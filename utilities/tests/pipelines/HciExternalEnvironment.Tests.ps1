param ([string] $RepoRootPath = (Get-Item -LiteralPath $PSScriptRoot).Parent.Parent.Parent.FullName)

Describe 'Existing Azure Local environment' {
    BeforeAll {
        . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'sharedScripts' 'Invoke-HciTestConsumer.ps1')
        function Get-AzContext {}
        function Invoke-AzRestMethod { param ($Method, $Path, $Payload) }
        function Update-AzTag { param ($ResourceId, $Operation, $Tag) }
        function New-AzResourceGroup { param ($Name, $Location, $Tag) }
        function New-AzSubscriptionDeployment { param ($Name, $Location, $TemplateFile, $TemplateParameterObject) }

        $script:subscriptionId = '11111111-1111-1111-1111-111111111111'
        $script:tenantId = '22222222-2222-2222-2222-222222222222'
        $script:labGroupId = "/subscriptions/$script:subscriptionId/resourceGroups/neutral-lab"
        $script:customLocationId = "$script:labGroupId/providers/Microsoft.ExtendedLocation/customLocations/neutral-location"
        $script:controlId = "/subscriptions/$script:subscriptionId/resourceGroups/rg-avm-ci-azure-local-control"
        $script:testGroupId = "/subscriptions/$script:subscriptionId/resourceGroups/rg-avm-ci-azure-local-test"
        $script:foundationJson = @{ customLocationResourceId = $script:customLocationId; vSwitchName = 'NeutralSwitch(Compute)' } | ConvertTo-Json -Compress

        function Add-Group([string] $Id, [hashtable] $Tags = @{}) {
            $script:resources[$Id] = @{ id = $Id; location = 'australiaeast'; tags = $Tags.Clone(); properties = @{ provisioningState = 'Succeeded' } }
        }
        function Add-ReadyEnvironment([string] $State = 'Idle', [string] $Owner = '') {
            Add-Group $script:controlId @{ 'avm-environment' = 'azure-local-external'; 'avm-state' = $State; 'avm-active-owner' = $Owner }
            Add-Group $script:testGroupId
            $script:resources[$script:customLocationId] = @{ id = $script:customLocationId; properties = @{ provisioningState = 'Succeeded' } }
        }
        function New-ExternalContext {
            Get-HciExternalEnvironmentContext -RepoRootPath $RepoRootPath -SubscriptionId $script:subscriptionId -TenantId $script:tenantId `
                -Owner ('a' * 64) -ExistingFoundation $script:foundationJson
        }
    }

    BeforeEach {
        $script:resources = @{}
        $script:groupContents = [System.Collections.Generic.List[object]]::new()
        Mock Get-AzContext { @{ Subscription = @{ Id = $script:subscriptionId }; Tenant = @{ Id = $script:tenantId }; Environment = @{ Name = 'AzureCloud' } } }
        Mock Start-Sleep {}
        Mock Invoke-AzRestMethod {
            $id = ($Path -split '\?')[0]
            if ($Method -ne 'GET') { throw "Unexpected $Method request." }
            if ($id -ceq "$script:testGroupId/resources") {
                return [pscustomobject] @{ StatusCode = 200; Content = @{ value = @($script:groupContents) } | ConvertTo-Json -Depth 5 }
            }
            $body = $script:resources[$id]
            if ($null -eq $body) {
                $code = $id -match '/resourceGroups/[^/]+$' ? 'ResourceGroupNotFound' : 'ResourceNotFound'
                return [pscustomobject] @{ StatusCode = 404; Content = @{ error = @{ code = $code; target = $id } } | ConvertTo-Json }
            }
            return [pscustomobject] @{ StatusCode = 200; Content = $body | ConvertTo-Json -Depth 20 }
        }
        Mock Update-AzTag {
            foreach ($entry in $Tag.GetEnumerator()) { $script:resources[$ResourceId].tags[$entry.Key] = [string] $entry.Value }
        }
        Mock New-AzResourceGroup { throw 'The CI must not create resource groups.' }
        Mock New-AzSubscriptionDeployment { throw 'The CI must not deploy at subscription scope.' }
    }

    Context 'Foundation input' {
        It 'Accepts a custom location in the reserved subscription and derives its resource group' {
            $context = New-ExternalContext

            $context.Mode | Should -Be 'External'
            $context.Foundation.customLocationResourceId | Should -Be $script:customLocationId
            $context.Foundation.resourceGroupId | Should -Be $script:labGroupId
            $context.Foundation.kubernetesVersion | Should -Be ''
            $context.ControlResourceGroupId | Should -Be $script:controlId
            $context.TestResourceGroupId | Should -Be $script:testGroupId
        }

        It 'Rejects <kind>' -ForEach @(
            @{ kind = 'malformed JSON'; value = '{"customLocationResourceId":' }
            @{ kind = 'an unknown field'; value = '{"customLocationResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/neutral-lab/providers/Microsoft.ExtendedLocation/customLocations/neutral-location","vSwitchName":"s","password":"x"}' }
            @{ kind = 'another resource type'; value = '{"customLocationResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/neutral-lab/providers/Microsoft.AzureStackHCI/clusters/neutral","vSwitchName":"s"}' }
            @{ kind = 'another subscription'; value = '{"customLocationResourceId":"/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/neutral-lab/providers/Microsoft.ExtendedLocation/customLocations/neutral-location","vSwitchName":"s"}' }
            @{ kind = 'a custom location in the test group'; value = '{"customLocationResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-avm-ci-azure-local-test/providers/Microsoft.ExtendedLocation/customLocations/neutral-location","vSwitchName":"s"}' }
            @{ kind = 'a missing virtual switch'; value = '{"customLocationResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/neutral-lab/providers/Microsoft.ExtendedLocation/customLocations/neutral-location"}' }
            @{ kind = 'a virtual switch with quotes'; value = '{"customLocationResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/neutral-lab/providers/Microsoft.ExtendedLocation/customLocations/neutral-location","vSwitchName":"a''b"}' }
            @{ kind = 'an invalid Kubernetes version'; value = '{"customLocationResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/neutral-lab/providers/Microsoft.ExtendedLocation/customLocations/neutral-location","vSwitchName":"s","kubernetesVersion":"latest"}' }
        ) {
            $script:foundationJson = $value
            { New-ExternalContext } | Should -Throw
            $script:foundationJson = @{ customLocationResourceId = $script:customLocationId; vSwitchName = 'NeutralSwitch(Compute)' } | ConvertTo-Json -Compress
        }

        It 'Rejects an Azure sign-in to another subscription' {
            Mock Get-AzContext { @{ Subscription = @{ Id = '33333333-3333-3333-3333-333333333333' }; Tenant = @{ Id = $script:tenantId }; Environment = @{ Name = 'AzureCloud' } } }
            { New-ExternalContext } | Should -Throw '*does not match*'
        }
    }

    Context 'Lock and readiness' {
        It 'Acquires an idle environment and releases it after the test group is empty' {
            Add-ReadyEnvironment
            $context = New-ExternalContext

            $foundation = Enter-HciExternalEnvironmentTest -Context $context
            $foundation.vSwitchName | Should -Be 'NeutralSwitch(Compute)'
            $script:resources[$script:controlId].tags['avm-state'] | Should -Be 'InUse'
            $script:resources[$script:controlId].tags['avm-active-owner'] | Should -Be ('a' * 64)

            Exit-HciExternalEnvironment -Context $context
            $script:resources[$script:controlId].tags['avm-state'] | Should -Be 'Idle'
            $script:resources[$script:controlId].tags['avm-active-owner'] | Should -Be ''
            Should -Invoke Update-AzTag -Times 2 -Exactly -ParameterFilter { $ResourceId -ceq $script:controlId }
        }

        It 'Refuses <kind>' -ForEach @(
            @{ kind = 'an environment in use'; setup = { Add-ReadyEnvironment -State 'InUse' -Owner ('b' * 64) } }
            @{ kind = 'a control group without the external tag'; setup = { Add-ReadyEnvironment; $script:resources[$script:controlId].tags['avm-environment'] = 'azure-local' } }
            @{ kind = 'a missing control group'; setup = { Add-ReadyEnvironment; $script:resources.Remove($script:controlId) } }
            @{ kind = 'a missing test group'; setup = { Add-ReadyEnvironment; $script:resources.Remove($script:testGroupId) } }
            @{ kind = 'a test group with leftovers'; setup = { Add-ReadyEnvironment; $script:groupContents.Add(@{ id = "$script:testGroupId/providers/Microsoft.AzureStackHCI/logicalNetworks/left"; type = 'Microsoft.AzureStackHCI/logicalNetworks' }) } }
            @{ kind = 'a missing custom location'; setup = { Add-ReadyEnvironment; $script:resources.Remove($script:customLocationId) } }
            @{ kind = 'a failed custom location'; setup = { Add-ReadyEnvironment; $script:resources[$script:customLocationId].properties.provisioningState = 'Failed' } }
        ) {
            & $setup
            $context = New-ExternalContext

            { Enter-HciExternalEnvironmentTest -Context $context } | Should -Throw
            Should -Invoke Update-AzTag -Times 0 -Exactly
        }

        It 'Keeps ownership when the test group is not empty after the test' {
            Add-ReadyEnvironment
            $context = New-ExternalContext
            $null = Enter-HciExternalEnvironmentTest -Context $context
            $script:groupContents.Add(@{ id = "$script:testGroupId/providers/Microsoft.AzureStackHCI/logicalNetworks/left"; type = 'Microsoft.AzureStackHCI/logicalNetworks' })

            { Exit-HciExternalEnvironment -Context $context } | Should -Throw '*not confirmed empty*'
            $script:resources[$script:controlId].tags['avm-state'] | Should -Be 'InUse'
        }

        It 'Refuses to release an environment another run owns' {
            Add-ReadyEnvironment -State 'InUse' -Owner ('b' * 64)
            $context = New-ExternalContext

            { Exit-HciExternalEnvironment -Context $context } | Should -Throw '*owned by another*'
            Should -Invoke Update-AzTag -Times 0 -Exactly
        }
    }

    Context 'Test consumer' {
        BeforeEach {
            $runnerTemp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $runnerTemp
            $pool = @(@{ id = $script:subscriptionId; name = 'reserved'; tag = 'Azure Local' }) | ConvertTo-Json -Compress -AsArray
            $key = Get-HciEnvironmentKey -Value $script:subscriptionId
            $consumerInput = @{
                RepoRootPath        = $RepoRootPath
                ModulePath          = 'avm/res/azure-stack-hci/logical-network'
                TestCase            = @{ subscriptionIndex = 0; subscriptionKey = $key; environmentConcurrencyGroup = "avm-hci-$key"; path = 'tests/e2e/defaults/main.test.bicep'; e2eIgnore = $false }
                TestSubscriptionIds = $pool
                TenantId            = $script:tenantId
                RunIdentity         = 'offline/repository|123|1'
                RunnerTempPath      = $runnerTemp
                ExistingFoundation  = $script:foundationJson
            }
            $script:consumerDefinitions = @{ resourceGroupName = @{ type = 'string' }; preparedHciEnvironment = @{ type = 'object' } }
            $script:consumerResources = [ordered]@{
                resourceGroup  = @{ type = 'Microsoft.Resources/resourceGroups'; apiVersion = '2024-03-01'; name = "[parameters('resourceGroupName')]"; location = 'westeurope' }
                testDeployment = @{
                    type = 'Microsoft.Resources/deployments'; apiVersion = '2025-04-01'; name = 'neutral-test'
                    resourceGroup = "[parameters('resourceGroupName')]"; dependsOn = @('resourceGroup')
                    properties = @{ mode = 'Incremental'; template = @{ resources = @(@{ type = 'Microsoft.AzureStackHCI/logicalNetworks'; apiVersion = '2025-09-01-preview'; name = 'neutral' }) } }
                }
            }
            Mock bicep {
                $global:LASTEXITCODE = 0
                @{
                    '$schema'  = 'https://schema.management.azure.com/schemas/2018-05-01/subscriptionDeploymentTemplate.json#'
                    parameters = $script:consumerDefinitions
                    resources  = $script:consumerResources
                } | ConvertTo-Json -Depth 20
            }
        }

        It 'Deploys into the test group, protects the control and lab groups and releases the lock' {
            Add-ReadyEnvironment

            Initialize-HciTestConsumer @consumerInput
            $data = Get-ModuleDeploymentData -FilePath (Join-Path $runnerTemp 'avm-module-deployment-data.json')
            $prepared = $data.ParameterOverrides.preparedHciEnvironment | ConvertFrom-Json

            $prepared.customLocationResourceId | Should -Be $script:customLocationId
            $prepared.vSwitchName | Should -Be 'NeutralSwitch(Compute)'
            $prepared.kubernetesVersion | Should -Be ''
            $data.ParameterOverrides.resourceGroupName | Should -Be 'rg-avm-ci-azure-local-test'
            $data.DeploymentResourceGroupName | Should -Be 'rg-avm-ci-azure-local-test'
            $data.RetainedResourceGroupIds | Should -Be @($script:testGroupId)
            $data.ProtectedResourceIds | Should -Be @($script:controlId, $script:labGroupId)
            $script:resources[$script:controlId].tags['avm-state'] | Should -Be 'InUse'
            Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }

            Complete-HciTestConsumer -ContextFile (Join-Path $runnerTemp 'avm-hci-test-context.json') -DeploymentOutcome success -CleanupStatus confirmed
            $script:resources[$script:controlId].tags['avm-state'] | Should -Be 'Idle'
        }

        It 'Keeps the lock after a failed deployment' {
            Add-ReadyEnvironment
            Initialize-HciTestConsumer @consumerInput

            { Complete-HciTestConsumer -ContextFile (Join-Path $runnerTemp 'avm-hci-test-context.json') -DeploymentOutcome failure -CleanupStatus confirmed } |
                Should -Throw '*ownership is retained*'
            $script:resources[$script:controlId].tags['avm-state'] | Should -Be 'InUse'
        }

        It 'Refuses the cluster test, which needs the nested environment' {
            Add-ReadyEnvironment
            $consumerInput.ModulePath = 'avm/res/azure-stack-hci/cluster'
            $script:consumerDefinitions = @{ resourceGroupName = @{ type = 'string' }; hciHostImageReferenceId = @{ type = 'secureString' } }

            { Initialize-HciTestConsumer @consumerInput } | Should -Throw '*existing Azure Local*'
            Should -Invoke Update-AzTag -Times 0 -Exactly
        }

        It 'Refuses a test that overrides its resource group' {
            Add-ReadyEnvironment
            $consumerInput.GitHubVariables = '{"CI_RESOURCEGROUPNAME":"other-group"}'

            { Initialize-HciTestConsumer @consumerInput } | Should -Throw '*resource group*'
            Should -Invoke Update-AzTag -Times 0 -Exactly
        }

        It 'Refuses a test with a resource type outside the allowlist before taking the lock' {
            Add-ReadyEnvironment
            $script:consumerResources.testDeployment.properties.template.resources += @{ type = 'Microsoft.Authorization/roleAssignments'; name = 'neutral' }

            { Initialize-HciTestConsumer @consumerInput } | Should -Throw '*Microsoft.Authorization/roleAssignments*'
            Should -Invoke Update-AzTag -Times 0 -Exactly
        }

        It 'Refuses a test that deploys outside the test group before taking the lock' {
            Add-ReadyEnvironment
            $script:consumerResources.testDeployment.resourceGroup = 'other-group'

            { Initialize-HciTestConsumer @consumerInput } | Should -Throw '*test resource group*'
            Should -Invoke Update-AzTag -Times 0 -Exactly
        }
    }

    Context 'Resource type allowlist' {
        BeforeAll {
            function New-Deployment ([hashtable] $InnerParameters, [hashtable] $Supplied, [object[]] $Resources, [string] $Condition) {
                $deployment = @{
                    type = 'Microsoft.Resources/deployments'
                    properties = @{
                        parameters = $Supplied
                        template   = @{ parameters = $InnerParameters; variables = @{}; resources = $Resources }
                    }
                }
                if ($Condition) { $deployment.condition = $Condition }
                $deployment
            }
            function Get-Type ([hashtable] $Template) {
                @(Get-HciDeployedResourceType -Template $Template -Known @{ preparedHciEnvironment = 'NotNull' } | Sort-Object)
            }
            $script:grant = @{ type = 'Microsoft.Authorization/roleAssignments'; name = 'grant' }
            $script:network = @{ type = 'Microsoft.AzureStackHCI/logicalNetworks'; name = 'network' }
        }

        It 'Allows the <name> Azure Local test' -ForEach @(
            @{ name = 'logical-network defaults'; module = 'avm/res/azure-stack-hci/logical-network'; case = 'defaults' }
            @{ name = 'virtual-machine-instance waf-aligned'; module = 'avm/res/azure-stack-hci/virtual-machine-instance'; case = 'waf-aligned' }
        ) {
            $converted = Join-Path $TestDrive 'converted.json'
            $null = ConvertTo-ResourceGroupScopeTemplate -TemplateFilePath (Join-Path $RepoRootPath $module 'tests' 'e2e' $case 'main.test.bicep') -OutputFilePath $converted
            $template = Get-Content -LiteralPath $converted -Raw | ConvertFrom-Json -AsHashtable

            { Assert-HciExternalResourceType -RepoRootPath $RepoRootPath -ModulePath $module -Template $template } | Should -Not -Throw
        }

        It 'Refuses <name>' -ForEach @(
            @{ name = 'virtual-hard-disk max, which assigns Owner'; module = 'avm/res/azure-stack-hci/virtual-hard-disk'; case = 'max'; expected = '*Microsoft.Authorization/roleAssignments*' }
            @{ name = 'AKS Arc, which has no allowlist'; module = 'avm/res/hybrid-container-service/provisioned-cluster-instance'; case = 'defaults'; expected = '*no resource type allowlist*' }
        ) {
            $converted = Join-Path $TestDrive 'converted.json'
            $null = ConvertTo-ResourceGroupScopeTemplate -TemplateFilePath (Join-Path $RepoRootPath $module 'tests' 'e2e' $case 'main.test.bicep') -OutputFilePath $converted
            $template = Get-Content -LiteralPath $converted -Raw | ConvertFrom-Json -AsHashtable

            { Assert-HciExternalResourceType -RepoRootPath $RepoRootPath -ModulePath $module -Template $template } | Should -Throw $expected
        }

        It 'Marks <kind>' -ForEach @(
            @{ kind = 'a linked template'; marker = 'Microsoft.Resources/deployments (linked template)'; resource = @{ type = 'Microsoft.Resources/deployments'; properties = @{ templateLink = @{ uri = 'https://example.org/template.json' } } } }
            @{ kind = 'a nested deployment into another group'; marker = 'Microsoft.Resources/deployments (other scope)'; resource = @{ type = 'Microsoft.Resources/deployments'; resourceGroup = 'other'; properties = @{ template = @{ resources = @() } } } }
            @{ kind = 'a nested subscription-scope deployment'; marker = 'Microsoft.Resources/deployments (other scope)'; resource = @{ type = 'Microsoft.Resources/deployments'; subscriptionId = '[subscription().subscriptionId]'; location = 'westeurope'; properties = @{ template = @{ resources = @() } } } }
            @{ kind = 'a nested resource group'; marker = 'Microsoft.Resources/resourceGroups'; resource = @{ type = 'Microsoft.Resources/resourceGroups'; name = 'nested' } }
            @{ kind = 'a managed identity'; marker = 'Microsoft.AzureStackHCI/logicalNetworks (identity)'; resource = @{ type = 'Microsoft.AzureStackHCI/logicalNetworks'; identity = @{ type = 'SystemAssigned' } } }
        ) {
            $template = @{ resources = @((New-Deployment -Resources @($resource))) }

            Get-Type $template | Should -Contain $marker
        }

        It 'Refuses a managed identity unless the module''s allowlist names its type' {
            $machine = @{ type = 'Microsoft.HybridCompute/machines'; identity = @{ type = 'SystemAssigned' } }
            $template = @{ resources = @((New-Deployment -Resources @($machine))) }

            { Assert-HciExternalResourceType -RepoRootPath $RepoRootPath -ModulePath 'avm/res/azure-stack-hci/virtual-machine-instance' -Template $template } | Should -Not -Throw
            { Assert-HciExternalResourceType -RepoRootPath $RepoRootPath -ModulePath 'avm/res/azure-stack-hci/logical-network' -Template $template } | Should -Throw '*(identity)*'
        }

        It 'Leaves out a cold-build deployment that the prepared environment skips' {
            $template = @{ resources = @(
                    (New-Deployment -Condition "[equals(parameters('preparedHciEnvironment'), null())]" -Resources @($script:grant))
                    (New-Deployment -Resources @($script:network))
                ) }

            Get-Type $template | Should -Be @('Microsoft.AzureStackHCI/logicalNetworks', 'Microsoft.Resources/deployments')
        }

        It 'Counts a resource whose condition it cannot decide' {
            $conditional = $script:grant.Clone(); $conditional.condition = "[parameters('assignRoles')]"
            $template = @{ resources = @((New-Deployment -InnerParameters @{ assignRoles = @{ type = 'bool' } } -Resources @($conditional))) }

            Get-Type $template | Should -Contain 'Microsoft.Authorization/roleAssignments'
        }

        It 'Leaves out a role assignment loop over <kind>' -ForEach @(
            @{ kind = 'an unsupplied nullable parameter'; supplied = @{}; definition = @{ type = 'array'; nullable = $true } }
            @{ kind = 'an empty default'; supplied = @{}; definition = @{ type = 'array'; defaultValue = @() } }
            @{ kind = 'a parent parameter that is null'; supplied = @{ roleAssignments = @{ value = $null } }; definition = @{ type = 'array'; nullable = $true } }
        ) {
            $loop = $script:grant.Clone(); $loop.copy = @{ name = 'grants'; count = "[length(coalesce(parameters('roleAssignments'), createArray()))]" }
            $template = @{ resources = @((New-Deployment -InnerParameters @{ roleAssignments = $definition } -Supplied $supplied -Resources @($loop))) }

            Get-Type $template | Should -Not -Contain 'Microsoft.Authorization/roleAssignments'
        }

        It 'Counts a role assignment loop over a supplied list' {
            $loop = $script:grant.Clone(); $loop.copy = @{ name = 'grants'; count = "[length(coalesce(parameters('roleAssignments'), createArray()))]" }
            $supplied = @{ roleAssignments = @{ value = @(@{ roleDefinitionIdOrName = 'Owner'; principalId = 'neutral' }) } }
            $template = @{ resources = @((New-Deployment -InnerParameters @{ roleAssignments = @{ type = 'array'; nullable = $true } } -Supplied $supplied -Resources @($loop))) }

            Get-Type $template | Should -Contain 'Microsoft.Authorization/roleAssignments'
        }
    }
}
