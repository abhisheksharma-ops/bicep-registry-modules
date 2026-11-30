<#
.SYNOPSIS
Map the resource types a template deploys to the API versions it uses.

.DESCRIPTION
Cleanup cmdlets such as Get-AzResource and Remove-AzResource look up an API version from the subscription's
resource provider registration when none is given. That read needs a subscription-scope permission. With the
template's own API versions, cleanup can stay inside a resource group. Nested deployments are included.

.PARAMETER TemplateFilePath
Mandatory. The deployed template (.bicep or .json).

.OUTPUTS
A case-insensitive hashtable of resource type to API version.

.EXAMPLE
Get-TemplateApiVersionMap -TemplateFilePath 'avm/res/x/y/tests/e2e/defaults/main.test.resourcegroup.json'
#>
function Get-TemplateApiVersionMap {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param ([Parameter(Mandatory)] [string] $TemplateFilePath)

    if ((Split-Path $TemplateFilePath -Extension) -eq '.bicep') {
        $text = (bicep build $TemplateFilePath --stdout 2>$null) -join [Environment]::NewLine
        if ($LASTEXITCODE -ne 0) { throw 'The template did not compile.' }
    } else {
        $text = Get-Content -LiteralPath $TemplateFilePath -Raw -ErrorAction Stop
    }
    $map = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    $pending = [System.Collections.Generic.Stack[object]]::new()
    $pending.Push((ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop))
    while ($pending.Count -gt 0) {
        $template = $pending.Pop()
        $resources = $template.resources
        $list = $resources -is [System.Collections.IDictionary] ? @($resources.Values) : @($resources)
        foreach ($resource in $list) {
            if ($resource -isnot [System.Collections.IDictionary]) { continue }
            $type = [string] $resource.type
            $version = [string] $resource.apiVersion
            if ($type -match '^[\w.]+/[\w./]+$' -and $version -match '^\d{4}-\d{2}-\d{2}(-[\w]+)?$' -and -not $map.ContainsKey($type)) {
                $map[$type] = $version
            }
            if ($resource.properties -is [System.Collections.IDictionary] -and $resource.properties.template -is [System.Collections.IDictionary]) {
                $pending.Push($resource.properties.template)
            }
        }
    }
    return $map
}

<#
.SYNOPSIS
Return the API version a map holds for a resource ID's type, or nothing.

.PARAMETER ResourceId
Mandatory. The resource ID. For an extension resource, the type after the last provider segment counts.

.PARAMETER ApiVersionMap
Optional. Resource types mapped to API versions.

.EXAMPLE
Get-CleanupApiVersion -ResourceId '/subscriptions/.../providers/Microsoft.AzureStackHCI/logicalNetworks/name' -ApiVersionMap $map
#>
function Get-CleanupApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)] [string] $ResourceId,
        [hashtable] $ApiVersionMap
    )

    if ($null -eq $ApiVersionMap -or $ApiVersionMap.Count -eq 0) { return }
    $segments = ($ResourceId -split '/providers/')[-1] -split '/'
    if ($segments.Count -lt 3 -or $segments.Count % 2 -ne 1) { return }
    $typeNames = for ($index = 1; $index -lt $segments.Count; $index += 2) { $segments[$index] }
    $type = '{0}/{1}' -f $segments[0], ($typeNames -join '/')
    if ($ApiVersionMap.ContainsKey($type)) { return $ApiVersionMap[$type] }
}
