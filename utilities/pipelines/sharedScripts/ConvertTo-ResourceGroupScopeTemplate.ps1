<#
.SYNOPSIS
Convert a subscription-scope test template into a resource-group-scope template for an existing resource group.

.DESCRIPTION
A subscription-scope test usually creates its resource group and deploys nested deployments into it. Deploying it
unchanged needs subscription-scope permissions. This function compiles the test and keeps only what can run inside
the existing group: nested deployments into that group and read-only references. It removes the resource group
resource and every dependency on it, and fails for anything else, so the converted template can't reach another
scope or resource group.

.PARAMETER TemplateFilePath
Mandatory. The subscription-scope test template (.bicep or compiled .json).

.PARAMETER OutputFilePath
Mandatory. The path of the resource-group-scope template to write.

.PARAMETER ResourceGroupParameterName
Optional. The template parameter that names the test's resource group.

.OUTPUTS
The output file path.

.EXAMPLE
ConvertTo-ResourceGroupScopeTemplate -TemplateFilePath 'avm/res/x/y/tests/e2e/defaults/main.test.bicep' -OutputFilePath 'avm/res/x/y/tests/e2e/defaults/main.test.resourcegroup.json'
#>
function ConvertTo-ResourceGroupScopeTemplate {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)] [string] $TemplateFilePath,
        [Parameter(Mandatory)] [string] $OutputFilePath,
        [ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')] [string] $ResourceGroupParameterName = 'resourceGroupName'
    )

    if ((Split-Path $TemplateFilePath -Extension) -eq '.bicep') {
        $compiled = bicep build $TemplateFilePath --stdout 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'The test template did not compile.' }
        $text = $compiled -join [Environment]::NewLine
    } else {
        $text = Get-Content -LiteralPath $TemplateFilePath -Raw -ErrorAction Stop
    }
    # Keep date-like strings as written; older PowerShell versions have no DateKind parameter.
    $jsonInput = @{ InputObject = $text; AsHashtable = $true; ErrorAction = 'Stop' }
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonInput.DateKind = 'String' }
    $template = ConvertFrom-Json @jsonInput
    if ($template -isnot [System.Collections.IDictionary] -or
        [string] $template['$schema'] -notmatch '/subscriptionDeploymentTemplate\.json#?$') {
        throw 'Only subscription-scope test templates can be converted to resource-group scope.'
    }
    if ($template.parameters -isnot [System.Collections.IDictionary] -or -not $template.parameters.Contains($ResourceGroupParameterName)) {
        throw "The test template does not declare the resource group parameter [$ResourceGroupParameterName]."
    }

    $groupExpression = "[parameters('$ResourceGroupParameterName')]"
    $resources = $template.resources
    $symbolic = $resources -is [System.Collections.IDictionary]
    $entries = if ($symbolic) {
        @($resources.GetEnumerator() | ForEach-Object { @{ Key = $_.Key; Resource = $_.Value } })
    } else {
        @($resources | ForEach-Object { @{ Key = $null; Resource = $_ } })
    }

    $groups = @($entries | Where-Object { [string] $_.Resource.type -ieq 'Microsoft.Resources/resourceGroups' })
    if ($groups.Count -ne 1 -or [string] $groups[0].Resource.name -cne $groupExpression -or
        $groups[0].Resource.Contains('condition') -or $groups[0].Resource.Contains('copy') -or $groups[0].Resource.existing -eq $true) {
        throw 'The test template must create exactly one unconditional resource group named by its resource group parameter.'
    }
    $groupReferences = @(
        $groups[0].Key
        "[subscriptionResourceId('Microsoft.Resources/resourceGroups', parameters('$ResourceGroupParameterName'))]"
        "[resourceId('Microsoft.Resources/resourceGroups', parameters('$ResourceGroupParameterName'))]"
    ) | Where-Object { $_ }

    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $entries) {
        $resource = $entry.Resource
        if ($resource -eq $groups[0].Resource) { continue }
        $label = $entry.Key ?? [string] $resource.name
        $type = [string] $resource.type
        foreach ($property in @('scope', 'managementGroup')) {
            if ($resource.Contains($property)) {
                throw "Resource [$label] targets another scope and cannot run in the existing resource group."
            }
        }
        if ($resource.Contains('subscriptionId') -and [string] $resource.subscriptionId -cne '[subscription().subscriptionId]') {
            throw "Resource [$label] targets another subscription and cannot run in the existing resource group."
        }
        if ($resource.existing -eq $true) {
            # A reference keeps its meaning only if it already names the test group or isn't an Azure resource.
            if ([string] $resource.resourceGroup -cne $groupExpression -and
                -not ($resource.Contains('import') -or $resource.Contains('extension'))) {
                throw "Reference [$label] doesn't name the test resource group; its meaning would change at resource-group scope."
            }
        } elseif ($type -ieq 'Microsoft.Resources/deployments') {
            if ([string] $resource.resourceGroup -cne $groupExpression) {
                throw "Nested deployment [$label] doesn't target the test resource group."
            }
        } else {
            throw "Resource [$label] of type [$type] is deployed at subscription scope and cannot run in the existing resource group."
        }
        if ($resource.Contains('dependsOn')) {
            $resource.dependsOn = @(@($resource.dependsOn) | Where-Object { $_ -cnotin $groupReferences })
        }
        $kept.Add($entry)
    }

    # Any other use of the removed resource group would fail or change meaning at resource-group scope.
    $rootParts = @($template.variables, $template.functions, $template.outputs) + @($kept | ForEach-Object {
            $copy = $_.Resource.Clone()
            if ($copy.properties -is [System.Collections.IDictionary] -and $copy.properties.Contains('template')) {
                $properties = $copy.properties.Clone()
                $properties.Remove('template')
                $copy.properties = $properties
            }
            $copy
        })
    $rootText = $rootParts | Where-Object { $null -ne $_ } | ConvertTo-Json -Depth 100 -Compress
    if ($symbolic -and $rootText -match "\(\s*'$([regex]::Escape($groups[0].Key))'") {
        throw 'The test template references its resource group resource; it cannot run at resource-group scope.'
    }
    if ($rootText -match "resourceGroups'\s*,\s*parameters\('$ResourceGroupParameterName'\)") {
        throw 'The test template references its resource group resource; it cannot run at resource-group scope.'
    }
    if ($rootText -match 'deployment\(\)\.location') {
        throw 'The test template uses the deployment location, which a resource-group-scope deployment does not have.'
    }

    if ($symbolic) {
        $converted = [ordered]@{}
        foreach ($entry in $kept) { $converted[$entry.Key] = $entry.Resource }
        $template.resources = $converted
    } else {
        $template.resources = @($kept | ForEach-Object { $_.Resource })
    }
    # The deployment cmdlets reserve -ResourceGroupName, so the test can't receive this parameter. Every remaining
    # reference to it now means the group the template is deployed into.
    $template.parameters[$ResourceGroupParameterName].defaultValue = '[resourceGroup().name]'
    $template['$schema'] = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
    $template | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $OutputFilePath -Encoding utf8NoBOM -ErrorAction Stop
    return $OutputFilePath
}
