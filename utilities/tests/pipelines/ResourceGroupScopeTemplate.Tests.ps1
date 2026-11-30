param ([string] $RepoRootPath = (Get-Item -LiteralPath $PSScriptRoot).Parent.Parent.Parent.FullName)

Describe 'Resource-group-scope conversion of subscription-scope tests' {
    BeforeAll {
        . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'sharedScripts' 'ConvertTo-ResourceGroupScopeTemplate.ps1')

        function New-NeutralTemplate {
            [ordered]@{
                '$schema'       = 'https://schema.management.azure.com/schemas/2018-05-01/subscriptionDeploymentTemplate.json#'
                languageVersion = '2.0'
                contentVersion  = '1.0.0.0'
                parameters      = [ordered]@{ resourceGroupName = @{ type = 'string' } }
                imports         = @{ neutralExtension = @{ provider = 'NeutralGraph'; version = '1.0.0' } }
                resources       = [ordered]@{
                    reference      = [ordered]@{ existing = $true; import = 'neutralExtension'; type = 'Neutral/things@1.0'; condition = '[false()]' }
                    resourceGroup  = [ordered]@{ type = 'Microsoft.Resources/resourceGroups'; apiVersion = '2024-03-01'; name = "[parameters('resourceGroupName')]"; location = 'westeurope' }
                    existingThing  = [ordered]@{ existing = $true; type = 'Microsoft.Neutral/widgets'; apiVersion = '2024-01-01'; resourceGroup = "[parameters('resourceGroupName')]"; name = 'widget'; dependsOn = @('resourceGroup') }
                    testDeployment = [ordered]@{
                        type          = 'Microsoft.Resources/deployments'
                        apiVersion    = '2025-04-01'
                        name          = 'neutral-test'
                        resourceGroup = "[parameters('resourceGroupName')]"
                        properties    = [ordered]@{ mode = 'Incremental'; template = [ordered]@{ resources = @() } }
                        dependsOn     = @('resourceGroup', 'existingThing')
                    }
                }
            }
        }

        function Invoke-Conversion ([System.Collections.IDictionary] $Template) {
            $source = Join-Path $TestDrive 'main.test.json'
            $Template | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $source
            $target = Join-Path $TestDrive 'main.test.resourcegroup.json'
            $null = ConvertTo-ResourceGroupScopeTemplate -TemplateFilePath $source -OutputFilePath $target
            Get-Content -LiteralPath $target -Raw | ConvertFrom-Json -AsHashtable
        }
    }

    It 'Removes the resource group and every dependency on it, and keeps everything else' {
        $converted = Invoke-Conversion (New-NeutralTemplate)

        $converted['$schema'] | Should -Be 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
        @($converted.resources.Keys) | Should -Be @('reference', 'existingThing', 'testDeployment')
        @($converted.resources.testDeployment.dependsOn) | Should -Be @('existingThing')
        @($converted.resources.existingThing.dependsOn).Count | Should -Be 0
        $converted.resources.testDeployment.resourceGroup | Should -Be "[parameters('resourceGroupName')]"
        $converted.parameters.resourceGroupName.defaultValue | Should -Be '[resourceGroup().name]'
        $converted.imports.neutralExtension.provider | Should -Be 'NeutralGraph'
    }

    It 'Doesn''t pass the resource group parameter, which the deployment cmdlets reserve' {
        $action = Get-Content -LiteralPath (Join-Path $RepoRootPath '.github' 'actions' 'templates' 'avm-validateModuleDeployment' 'action.yml') -Raw
        $conversion = $action.IndexOf('$functionInput.TemplateFilePath = ConvertTo-ResourceGroupScopeTemplate')
        $removal = $action.IndexOf("`$functionInput.AdditionalParameters.Remove('resourceGroupName')")

        $conversion | Should -BeGreaterThan 0
        $removal | Should -BeGreaterThan $conversion
        $action.IndexOf('Invoke-TemplateDeploymentWithRetry @retryInput') | Should -BeGreaterThan $removal
    }

    It 'Converts an array-based template and its resourceId dependencies' {
        $template = [ordered]@{
            '$schema'  = 'https://schema.management.azure.com/schemas/2018-05-01/subscriptionDeploymentTemplate.json#'
            parameters = @{ resourceGroupName = @{ type = 'string' } }
            resources  = @(
                [ordered]@{ type = 'Microsoft.Resources/resourceGroups'; apiVersion = '2024-03-01'; name = "[parameters('resourceGroupName')]"; location = 'westeurope' }
                [ordered]@{
                    type = 'Microsoft.Resources/deployments'; apiVersion = '2025-04-01'; name = 'neutral-test'
                    resourceGroup = "[parameters('resourceGroupName')]"; properties = @{ mode = 'Incremental' }
                    dependsOn = @("[subscriptionResourceId('Microsoft.Resources/resourceGroups', parameters('resourceGroupName'))]")
                }
            )
        }

        $converted = Invoke-Conversion $template

        @($converted.resources).Count | Should -Be 1
        $converted.resources[0].name | Should -Be 'neutral-test'
        @($converted.resources[0].dependsOn).Count | Should -Be 0
    }

    It 'Keeps date-like strings unchanged' {
        $template = New-NeutralTemplate
        $template.resources.testDeployment.properties.template.metadata = @{ created = '2026-01-02T03:04:05.123+01:00' }

        $converted = Get-Content -Raw -LiteralPath (& {
                $source = Join-Path $TestDrive 'dated.json'
                $template | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $source
                ConvertTo-ResourceGroupScopeTemplate -TemplateFilePath $source -OutputFilePath (Join-Path $TestDrive 'dated.out.json')
            })

        $converted | Should -Match ([regex]::Escape('"2026-01-02T03:04:05.123+01:00"'))
    }

    It 'Rejects <kind>' -ForEach @(
        @{ kind = 'a resource-group-scope template'; change = { param ($t) $t['$schema'] = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#' } }
        @{ kind = 'a missing resource group parameter'; change = { param ($t) $t.parameters = @{ other = @{ type = 'string' } } } }
        @{ kind = 'a conditional resource group'; change = { param ($t) $t.resources.resourceGroup.condition = '[true()]' } }
        @{ kind = 'a resource group with another name'; change = { param ($t) $t.resources.resourceGroup.name = 'fixed-name' } }
        @{ kind = 'a second resource group'; change = { param ($t) $t.resources.second = @{ type = 'Microsoft.Resources/resourceGroups'; name = 'other'; location = 'westeurope' } } }
        @{ kind = 'a subscription-scope role assignment'; change = { param ($t) $t.resources.grant = @{ type = 'Microsoft.Authorization/roleAssignments'; apiVersion = '2022-04-01'; name = 'neutral'; properties = @{} } } }
        @{ kind = 'a subscription-scope nested deployment'; change = { param ($t) $t.resources.testDeployment.Remove('resourceGroup'); $t.resources.testDeployment.location = 'westeurope' } }
        @{ kind = 'a nested deployment into another group'; change = { param ($t) $t.resources.testDeployment.resourceGroup = 'other-group' } }
        @{ kind = 'a nested deployment into another subscription'; change = { param ($t) $t.resources.testDeployment.subscriptionId = '22222222-2222-2222-2222-222222222222' } }
        @{ kind = 'an extension resource with an explicit scope'; change = { param ($t) $t.resources.testDeployment.scope = '/' } }
        @{ kind = 'a subscription-scope reference'; change = { param ($t) $t.resources.existingThing.Remove('resourceGroup') } }
        @{ kind = 'an output that reads the resource group'; change = { param ($t) $t.outputs = @{ id = @{ type = 'string'; value = "[resourceInfo('resourceGroup').id]" } } } }
        @{ kind = 'a use of the deployment location'; change = { param ($t) $t.variables = @{ location = '[deployment().location]' } } }
    ) {
        $template = New-NeutralTemplate
        & $change $template

        { Invoke-Conversion $template } | Should -Throw
    }

    It 'Converts the <name> Azure Local test without changing its other resources' -ForEach @(
        @{ name = 'logical-network defaults'; path = 'avm/res/azure-stack-hci/logical-network/tests/e2e/defaults/main.test.bicep' }
        @{ name = 'virtual-machine-instance waf-aligned'; path = 'avm/res/azure-stack-hci/virtual-machine-instance/tests/e2e/waf-aligned/main.test.bicep' }
    ) {
        $source = Join-Path $RepoRootPath $path
        $original = (bicep build $source --stdout 2>$null) -join [Environment]::NewLine | ConvertFrom-Json -AsHashtable
        $target = Join-Path $TestDrive 'azure-local.json'

        $null = ConvertTo-ResourceGroupScopeTemplate -TemplateFilePath $source -OutputFilePath $target
        $converted = Get-Content -LiteralPath $target -Raw | ConvertFrom-Json -AsHashtable

        @($converted.resources.Values | Where-Object { $_.type -eq 'Microsoft.Resources/resourceGroups' }).Count | Should -Be 0
        @($converted.resources.Keys).Count | Should -Be (@($original.resources.Keys).Count - 1)
        foreach ($key in $converted.resources.Keys) {
            $expected = $original.resources[$key].Clone()
            if ($expected.Contains('dependsOn')) { $expected.dependsOn = @($expected.dependsOn | Where-Object { $_ -cne 'resourceGroup' }) }
            ($converted.resources[$key] | ConvertTo-Json -Depth 100 -Compress) | Should -Be ($expected | ConvertTo-Json -Depth 100 -Compress)
        }
    }
}
