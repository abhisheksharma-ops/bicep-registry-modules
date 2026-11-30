param ([string] $RepoRootPath = (Get-Item -LiteralPath $PSScriptRoot).Parent.Parent.Parent.FullName)

Describe 'Cleanup with template API versions' {
    BeforeAll {
        $helper = Join-Path $RepoRootPath 'utilities' 'pipelines' 'e2eValidation' 'resourceRemoval' 'helper'
        . (Join-Path $helper 'Get-TemplateApiVersionMap.ps1')
        . (Join-Path $helper 'Remove-Deployment.ps1')
        . (Join-Path $helper 'Invoke-ResourceRemoval.ps1')
        . (Join-Path $helper 'Invoke-ResourceLockRemoval.ps1')
        . (Join-Path $helper 'Remove-ResourceList.ps1')
        . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'e2eValidation' 'resourceRemoval' 'Initialize-DeploymentRemoval.ps1')
        function Get-AzResource { param ($ResourceId, $ApiVersion, $ResourceGroupName, $Name) }
        function Remove-AzResource { param ($ResourceId, [switch] $Force, $ApiVersion) }
        function Get-AzContext {}
        function Invoke-AzRestMethod { param ($Method, $Path) }

        $script:groupId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/retained-neutral-fixture'
        $script:networkId = "$script:groupId/providers/Microsoft.AzureStackHCI/logicalNetworks/neutral-network"
        $script:template = @{
            '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
            resources = @{
                outer = @{
                    type = 'Microsoft.Resources/deployments'; apiVersion = '2025-04-01'; name = 'outer'
                    properties = @{ template = @{ resources = @(
                                @{ type = 'Microsoft.AzureStackHCI/logicalNetworks'; apiVersion = '2025-09-01-preview'; name = 'neutral-network' }
                                @{ type = 'Microsoft.AzureStackHCI/virtualMachineInstances'; apiVersion = '2025-06-01-preview'; name = 'default' }
                                @{ type = 'Microsoft.HybridCompute/machines/extensions'; apiVersion = '2024-07-10'; name = 'neutral/extension' }
                            ) } }
                }
            }
        }
    }

    BeforeEach {
        $script:templatePath = Join-Path $TestDrive 'main.test.resourcegroup.json'
        $script:template | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $script:templatePath
    }

    It 'Maps every type, including nested deployments, to its API version' {
        $map = Get-TemplateApiVersionMap -TemplateFilePath $script:templatePath

        $map['Microsoft.Resources/deployments'] | Should -Be '2025-04-01'
        $map['microsoft.azurestackhci/LOGICALNETWORKS'] | Should -Be '2025-09-01-preview'
        $map.Count | Should -Be 4
    }

    It 'Finds the API version for <kind>' -ForEach @(
        @{ kind = 'a resource'; id = '/subscriptions/1/resourceGroups/g/providers/Microsoft.AzureStackHCI/logicalNetworks/n'; expected = '2025-09-01-preview' }
        @{ kind = 'a child resource'; id = '/subscriptions/1/resourceGroups/g/providers/Microsoft.HybridCompute/machines/m/extensions/e'; expected = '2024-07-10' }
        @{ kind = 'an extension resource'; id = '/subscriptions/1/resourceGroups/g/providers/Microsoft.HybridCompute/machines/m/providers/Microsoft.AzureStackHCI/virtualMachineInstances/default'; expected = '2025-06-01-preview' }
        @{ kind = 'an unknown type'; id = '/subscriptions/1/resourceGroups/g/providers/Microsoft.Neutral/widgets/w'; expected = $null }
        @{ kind = 'a resource group'; id = '/subscriptions/1/resourceGroups/g'; expected = $null }
    ) {
        $map = Get-TemplateApiVersionMap -TemplateFilePath $script:templatePath

        Get-CleanupApiVersion -ResourceId $id -ApiVersionMap $map | Should -Be $expected
    }

    It 'Passes the API version to the absence check' {
        Mock Get-AzResource { @() }
        { Test-CleanupResourceAbsent -ResourceId $script:networkId -ApiVersion '2025-09-01-preview' } | Should -Throw '*did not confirm*'

        Should -Invoke Get-AzResource -Times 1 -Exactly -ParameterFilter { $ApiVersion -eq '2025-09-01-preview' }
    }

    It 'Passes the API version to the default removal only when it is known' {
        Mock Invoke-ResourceLockRemoval {}
        Mock Remove-AzResource {}

        Invoke-ResourceRemoval -Type 'Microsoft.AzureStackHCI/logicalNetworks' -ResourceId $script:networkId -ApiVersion '2025-09-01-preview'
        Invoke-ResourceRemoval -Type 'Microsoft.AzureStackHCI/logicalNetworks' -ResourceId $script:networkId

        Should -Invoke Remove-AzResource -Times 1 -Exactly -ParameterFilter { $ApiVersion -eq '2025-09-01-preview' }
        Should -Invoke Remove-AzResource -Times 1 -Exactly -ParameterFilter { -not $ApiVersion }
    }

    It 'Hands the template''s API versions to the removal of a retained group''s contents' {
        Mock Get-AzContext { @{ Subscription = @{ Id = '11111111-1111-1111-1111-111111111111' } } }
        Mock Remove-ResourceList { $script:removalMap = $ApiVersionMap }

        Initialize-DeploymentRemoval -ResourceIds @($script:networkId) -TemplateFilePath $script:templatePath -RetainedResourceGroupIds $script:groupId

        $script:removalMap['Microsoft.AzureStackHCI/logicalNetworks'] | Should -Be '2025-09-01-preview'
    }
}
