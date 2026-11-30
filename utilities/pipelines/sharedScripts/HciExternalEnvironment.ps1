. (Join-Path $PSScriptRoot 'HciTestEnvironment.ps1')

<#
.SYNOPSIS
Run reserved Azure Local tests on an existing, externally prepared Azure Local instance.

.DESCRIPTION
In this mode the CI doesn't build or own the Azure Local foundation. An administrator provides:
- An existing custom location and virtual switch (secret HCI_EXISTING_FOUNDATION).
- A control resource group, used only as a lock through its tags.
- An empty test resource group, into which every test deploys at resource-group scope.
The CI never creates or deletes resource groups, and it needs no subscription-scope permission.
#>

function Get-HciExistingFoundationMaskValue {
    # The identifiers of an existing Azure Local instance that must not appear in public logs.
    [CmdletBinding()]
    [OutputType([string[]])]
    param ([string] $ExistingFoundation)

    if ([string]::IsNullOrWhiteSpace($ExistingFoundation)) { return @() }
    try {
        $foundation = ConvertFrom-Json -InputObject $ExistingFoundation -AsHashtable -ErrorAction Stop
    } catch {
        return @()
    }
    if ($foundation -isnot [System.Collections.IDictionary]) { return @() }
    $values = [System.Collections.Generic.List[string]]::new()
    $id = $foundation.customLocationResourceId
    if ($id -is [string] -and $id) {
        $values.Add($id)
        if ($id -match '/resourceGroups/(?<group>[^/]+)/.*/customLocations/(?<name>[^/]+)$') {
            $values.Add($Matches.group)
            $values.Add($Matches.name)
        }
    }
    if ($foundation.vSwitchName -is [string] -and $foundation.vSwitchName) { $values.Add($foundation.vSwitchName) }
    return $values.ToArray()
}

function Get-HciExternalEnvironmentConfig {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string] $RepoRootPath)

    $path = Join-Path $RepoRootPath 'utilities' 'e2e-template-assets' 'module-specific' 'azure-stack-hci' 'environment.json'
    $config = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($config.location -isnot [string] -or $config.location -cnotmatch '^[a-z0-9]+$' -or
        $config.controlResourceGroupName -isnot [string] -or $config.controlResourceGroupName -cnotmatch '^rg-avm-ci-azure-local-[a-z-]+$') {
        throw 'Unsupported Azure Local environment contract.'
    }
    return @{
        location                 = $config.location
        controlResourceGroupName = $config.controlResourceGroupName
        testResourceGroupName    = 'rg-avm-ci-azure-local-test'
    }
}

function ConvertFrom-HciExistingFoundation {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string] $Value,
        [Parameter(Mandatory)] [guid] $SubscriptionId,
        [Parameter(Mandatory)] [hashtable] $Config
    )

    try {
        $foundation = ConvertFrom-Json -InputObject $Value -AsHashtable -ErrorAction Stop
    } catch {
        throw 'The existing Azure Local foundation must be a JSON object.'
    }
    if ($foundation -isnot [System.Collections.IDictionary] -or
        @($foundation.Keys | Where-Object { $_ -cnotin @('customLocationResourceId', 'vSwitchName', 'kubernetesVersion') }).Count -gt 0) {
        throw 'The existing Azure Local foundation permits only customLocationResourceId, vSwitchName and kubernetesVersion.'
    }
    $id = $foundation.customLocationResourceId
    if ($id -isnot [string] -or
        $id -cnotmatch '^/subscriptions/(?<subscription>[0-9a-fA-F-]{36})/resourceGroups/(?<group>[-\w.()]{1,90})/providers/Microsoft\.ExtendedLocation/customLocations/(?<name>[-\w.]{1,63})$') {
        throw 'The existing custom location must be an exact custom location resource ID.'
    }
    $locationSubscriptionText = $Matches.subscription
    $locationGroup = $Matches.group
    $locationSubscription = [guid]::Empty
    if (-not [guid]::TryParse($locationSubscriptionText, [ref] $locationSubscription) -or $locationSubscription -ne $SubscriptionId) {
        throw 'The existing custom location must be in the reserved test subscription.'
    }
    if ($locationGroup -in @($Config.controlResourceGroupName, $Config.testResourceGroupName)) {
        throw 'The existing custom location must not be in the CI control or test resource group.'
    }
    if ($foundation.vSwitchName -isnot [string] -or $foundation.vSwitchName -cnotmatch '^[^\r\n\x00-\x1f''"\[\]]{1,128}$') {
        throw 'The existing virtual switch name is missing or invalid.'
    }
    $kubernetesVersion = $foundation.kubernetesVersion ?? ''
    if ($kubernetesVersion -isnot [string] -or ($kubernetesVersion -and $kubernetesVersion -cnotmatch '^\d+\.\d+\.\d+$')) {
        throw 'The existing Kubernetes version must be empty or a semantic version.'
    }
    return @{
        customLocationResourceId = $id
        vSwitchName              = $foundation.vSwitchName
        kubernetesVersion        = $kubernetesVersion
        resourceGroupId          = "/subscriptions/$locationSubscriptionText/resourceGroups/$locationGroup"
    }
}

function Get-HciExternalEnvironmentContext {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string] $RepoRootPath,
        [Parameter(Mandatory)] [guid] $SubscriptionId,
        [Parameter(Mandatory)] [guid] $TenantId,
        [Parameter(Mandatory)] [ValidatePattern('^[a-f0-9]{64}$')] [string] $Owner,
        [Parameter(Mandatory)] [string] $ExistingFoundation
    )

    if ($SubscriptionId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty) {
        throw 'Explicit nonempty tenant and reserved subscription identities are required.'
    }
    $azureContext = Get-AzContext -ErrorAction Stop
    if ($null -eq $azureContext -or [guid] $azureContext.Subscription.Id -ne $SubscriptionId -or
        [guid] $azureContext.Tenant.Id -ne $TenantId -or $azureContext.Environment.Name -cne 'AzureCloud') {
        throw 'The authenticated Azure context does not match the reserved environment tenant, subscription and cloud.'
    }
    $config = Get-HciExternalEnvironmentConfig -RepoRootPath $RepoRootPath
    $foundation = ConvertFrom-HciExistingFoundation -Value $ExistingFoundation -SubscriptionId $SubscriptionId -Config $config
    $subscriptionRoot = "/subscriptions/$($SubscriptionId.ToString('D'))"
    return @{
        Mode                  = 'External'
        Config                = $config
        SubscriptionId        = $SubscriptionId.ToString('D')
        TenantId              = $TenantId.ToString('D')
        Owner                 = $Owner
        Foundation            = $foundation
        ControlResourceGroupId = "$subscriptionRoot/resourceGroups/$($config.controlResourceGroupName)"
        TestResourceGroupId   = "$subscriptionRoot/resourceGroups/$($config.testResourceGroupName)"
    }
}

function Assert-HciExternalAzureContext {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable] $Context)

    $azureContext = Get-AzContext -ErrorAction Stop
    if ($null -eq $azureContext -or [guid] $azureContext.Subscription.Id -ne [guid] $Context.SubscriptionId -or
        [guid] $azureContext.Tenant.Id -ne [guid] $Context.TenantId -or $azureContext.Environment.Name -cne 'AzureCloud') {
        throw 'The Azure context changed; environment ownership cannot be used in another tenant, subscription or cloud.'
    }
}

function Get-HciExternalRegistry {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [hashtable] $Context,
        [switch] $RequireOwner
    )

    Assert-HciExternalAzureContext -Context $Context
    $registry = Get-HciArmResource -ResourceId $Context.ControlResourceGroupId -ApiVersion '2024-03-01' -AllowNotFound
    if ($null -eq $registry) {
        throw 'The control resource group does not exist. An administrator creates it once; the CI never creates or deletes it.'
    }
    if ($registry.tags -isnot [System.Collections.IDictionary] -or $registry.tags['avm-environment'] -cne 'azure-local-external' -or
        $registry.tags['avm-state'] -cnotin @('Idle', 'InUse') -or $registry.properties.provisioningState -cne 'Succeeded') {
        throw 'The control resource group is not registered as the lock of an existing Azure Local environment.'
    }
    if ($RequireOwner -and ($registry.tags['avm-state'] -cne 'InUse' -or $registry.tags['avm-active-owner'] -cne $Context.Owner)) {
        throw 'The environment is owned by another operation or is blocked pending operator investigation.'
    }
    return $registry
}

function Set-HciExternalState {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [hashtable] $Values,
        [switch] $Acquire
    )

    $registry = Get-HciExternalRegistry -Context $Context -RequireOwner:(-not $Acquire)
    if ($Acquire -and ($registry.tags['avm-state'] -cne 'Idle' -or $registry.tags['avm-active-owner'])) {
        throw 'The environment is not idle. Unfinished tests or uncertain cleanup block reuse.'
    }
    if (-not $PSCmdlet.ShouldProcess('the control resource group', 'Update the environment ownership record')) {
        throw 'The environment ownership update was not performed.'
    }
    $null = Update-AzTag -ResourceId $Context.ControlResourceGroupId -Operation Merge -Tag $Values -ErrorAction Stop
    $updated = Get-HciExternalRegistry -Context $Context
    foreach ($entry in $Values.GetEnumerator()) {
        if ($updated.tags[$entry.Key] -cne [string] $entry.Value) {
            throw 'The environment ownership record changed concurrently; no further action is safe.'
        }
    }
}

function Get-HciExternalTestGroupResource {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable] $Context)

    if ($null -eq (Get-HciArmResource -ResourceId $Context.TestResourceGroupId -ApiVersion '2024-03-01' -AllowNotFound)) {
        throw 'The test resource group does not exist. An administrator creates it once; the CI never creates or deletes it.'
    }
    $resources = [System.Collections.Generic.List[object]]::new()
    $path = "$($Context.TestResourceGroupId)/resources?api-version=2021-04-01"
    for ($page = 1; $path; $page++) {
        if ($page -gt 50) { throw 'The test resource group listing did not finish.' }
        $response = Invoke-AzRestMethod -Method GET -Path $path -ErrorAction Stop
        $content = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($response.StatusCode -ne 200 -or $content -isnot [System.Collections.IDictionary] -or $content.value -isnot [array]) {
            throw "Cannot list the test resource group: HTTP [$($response.StatusCode)]."
        }
        foreach ($item in $content.value) { $resources.Add($item) }
        $path = $null
        if ($content.nextLink) {
            $next = [uri] $content.nextLink
            if ($next.Host -cne 'management.azure.com' -or $next.Scheme -cne 'https') { throw 'Unexpected resource listing continuation.' }
            $path = $next.PathAndQuery
        }
    }
    return $resources.ToArray()
}

function Wait-HciExternalTestGroupEmpty {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)] [hashtable] $Context,
        [ValidateRange(1, 120)] [int] $Attempts = 60,
        [ValidateRange(0, 300)] [int] $IntervalSeconds = 30
    )

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $remaining = @(Get-HciExternalTestGroupResource -Context $Context)
        if ($remaining.Count -eq 0) { return $true }
        if ($attempt -lt $Attempts) {
            $types = ($remaining | Group-Object -Property { $_.type } | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '
            Write-Verbose "The test resource group still contains [$types]; checking again in [$IntervalSeconds] seconds [$attempt/$Attempts]." -Verbose
            Start-Sleep -Seconds $IntervalSeconds
        }
    }
    return $false
}

function Enter-HciExternalEnvironmentTest {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable] $Context)

    $registry = Get-HciExternalRegistry -Context $Context
    if ($registry.tags['avm-state'] -cne 'Idle' -or $registry.tags['avm-active-owner']) {
        throw 'The existing Azure Local environment is not idle; unfinished tests or cleanup must be resolved first.'
    }
    $customLocation = Get-HciArmResource -ResourceId $Context.Foundation.customLocationResourceId -ApiVersion '2021-08-15' -AllowNotFound
    if ($null -eq $customLocation -or $customLocation.properties.provisioningState -cne 'Succeeded') {
        throw 'The existing custom location is missing or not provisioned.'
    }
    if (@(Get-HciExternalTestGroupResource -Context $Context).Count -gt 0) {
        throw 'The test resource group is not empty. Remove the resources an earlier test left before reuse.'
    }
    Set-HciExternalState -Context $Context -Acquire -Values @{
        'avm-state'        = 'InUse'
        'avm-active-owner' = $Context.Owner
    }
    return $Context.Foundation
}

function Exit-HciExternalEnvironment {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable] $Context)

    $null = Get-HciExternalRegistry -Context $Context -RequireOwner
    if (-not (Wait-HciExternalTestGroupEmpty -Context $Context)) {
        throw 'The test resource group was not confirmed empty; ownership is retained.'
    }
    Set-HciExternalState -Context $Context -Values @{ 'avm-state' = 'Idle'; 'avm-active-owner' = '' }
}

function Split-HciArmArgument {
    # Split the arguments of an ARM function call at top-level commas, outside quotes and brackets.
    [CmdletBinding()]
    [OutputType([string[]])]
    param ([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $parts = [System.Collections.Generic.List[string]]::new()
    $depth = 0; $quoted = $false; $start = 0
    for ($index = 0; $index -lt $Text.Length; $index++) {
        $character = $Text[$index]
        if ($character -eq "'") { $quoted = -not $quoted; continue }
        if ($quoted) { continue }
        if ($character -in '(', '[') { $depth++ } elseif ($character -in ')', ']') { $depth-- }
        elseif ($character -eq ',' -and $depth -eq 0) { $parts.Add($Text.Substring($start, $index - $start).Trim()); $start = $index + 1 }
    }
    $parts.Add($Text.Substring($start).Trim())
    return $parts.ToArray()
}

function Test-HciConditionFalse {
    # True only when the condition is certainly false, given parameters known to be null or not null.
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)] [string] $Expression,
        [Parameter(Mandatory)] [hashtable] $Known
    )

    $text = $Expression.Trim()
    if ($text.StartsWith('[') -and $text.EndsWith(']')) { $text = $text.Substring(1, $text.Length - 2).Trim() }
    $nullOrEmpty = @('Null', 'Empty')
    if ($text -match "^equals\(parameters\('(?<name>\w+)'\), null\(\)\)$") { return $Known[$Matches.name] -cin @('NotNull', 'Empty') }
    if ($text -match "^not\(equals\(parameters\('(?<name>\w+)'\), null\(\)\)\)$") { return $Known[$Matches.name] -ceq 'Null' }
    if ($text -match "^not\(empty\(parameters\('(?<name>\w+)'\)\)\)$") { return $Known[$Matches.name] -cin $nullOrEmpty }
    if ($text -match "^not\(empty\(coalesce\(parameters\('(?<name>\w+)'\), create(Object|Array)\(\)\)\)\)$") { return $Known[$Matches.name] -cin $nullOrEmpty }
    if ($text -match '^and\((?<arguments>.*)\)$') {
        foreach ($argument in (Split-HciArmArgument -Text $Matches.arguments)) {
            if (Test-HciConditionFalse -Expression $argument -Known $Known) { return $true }
        }
    }
    return $false
}

function Get-HciNestedParameterKnowledge {
    # What is certain about each parameter of a nested template: Null, Empty (an empty literal), NotNull or unknown.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Deployment,
        [Parameter(Mandatory)] [hashtable] $Known
    )

    function Get-LiteralKnowledge ($Value) {
        if ($null -eq $Value) { return 'Null' }
        if ($Value -is [string] -and $Value.StartsWith('[')) { return $null }
        if (($Value -is [string] -and $Value.Length -eq 0) -or
            ($Value -is [System.Collections.IDictionary] -and $Value.Count -eq 0) -or
            ($Value -is [array] -and $Value.Count -eq 0)) { return 'Empty' }
        return 'NotNull'
    }

    $result = @{}
    $template = $Deployment.properties.template
    $supplied = $Deployment.properties.parameters ?? @{}
    foreach ($name in @(($template.parameters ?? @{}).Keys)) {
        $definition = $template.parameters[$name]
        $knowledge = $null
        if ($supplied.Contains($name)) {
            $entry = $supplied[$name]
            if ($entry -isnot [System.Collections.IDictionary] -or -not $entry.Contains('value')) { continue }
            $value = $entry.value
            if ($value -is [string] -and $value -match "^\[parameters\('(?<name>\w+)'\)\]$") {
                $knowledge = $Known[$Matches.name]
            } else {
                $knowledge = Get-LiteralKnowledge $value
            }
        } elseif ($definition -is [System.Collections.IDictionary] -and $definition.Contains('defaultValue')) {
            $knowledge = Get-LiteralKnowledge $definition.defaultValue
        } elseif ($definition -is [System.Collections.IDictionary] -and $definition.nullable -eq $true) {
            $knowledge = 'Null'
        }
        if ($knowledge) { $result[$name] = $knowledge }
    }
    return $result
}

function Get-HciDeployedResourceType {
    # Resource types a template may deploy. Only resources that are certainly skipped are left out.
    [CmdletBinding()]
    [OutputType([string[]])]
    param (
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Template,
        [Parameter(Mandatory)] [hashtable] $Known,
        [int] $Depth = 0
    )

    $types = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $resources = $Template.resources
    $list = $resources -is [System.Collections.IDictionary] ? @($resources.Values) : @($resources)
    foreach ($resource in $list) {
        if ($resource -isnot [System.Collections.IDictionary] -or $resource.existing -eq $true) { continue }
        if ($resource.condition -is [string] -and (Test-HciConditionFalse -Expression $resource.condition -Known $Known)) { continue }
        if ($resource.condition -is [bool] -and -not $resource.condition) { continue }
        $count = [string] $resource.copy.count
        if ($count -match "^\[length\(coalesce\((?<source>parameters|variables)\('(?<name>\w+)'\), createArray\(\)\)\)\]$") {
            $parameterName = $Matches.name
            if ($Matches.source -eq 'variables') {
                $variableName = $Matches.name
                $parameterName = $null
                $variable = [string] $Template.variables[$variableName]
                if ($variable -match "^\[map\(coalesce\(parameters\('(?<name>\w+)'\), createArray\(\)\),") { $parameterName = $Matches.name }
                # A variable copy loop over a parameter is empty when the parameter is null.
                foreach ($loop in @($Template.variables.copy)) {
                    if ($loop -is [System.Collections.IDictionary] -and $loop.name -ceq $variableName -and
                        [string] $loop.count -match "^\[length\(coalesce\(parameters\('(?<name>\w+)'\), createArray\(\)\)\)\]$") {
                        $parameterName = $Matches.name
                    }
                }
            }
            if ($parameterName -and $Known[$parameterName] -cin @('Null', 'Empty')) { continue }
        }
        $type = [string] $resource.type
        $null = $types.Add($type)
        # Markers that no allowlist names refuse what this check can't follow or doesn't permit by type alone.
        if ($resource.Contains('identity') -and $null -ne $resource.identity) { $null = $types.Add("$type (identity)") }
        if ($type -ieq 'Microsoft.Resources/deployments') {
            if ($resource.properties.template -isnot [System.Collections.IDictionary]) {
                $null = $types.Add('Microsoft.Resources/deployments (linked template)')
                continue
            }
            # The scope conversion checks the top-level deployments; inner deployments must stay in their parent's scope.
            if ($Depth -gt 0 -and @('subscriptionId', 'resourceGroup', 'scope', 'managementGroup' | Where-Object { $resource.Contains($_) }).Count -gt 0) {
                $null = $types.Add('Microsoft.Resources/deployments (other scope)')
            }
            $inner = Get-HciNestedParameterKnowledge -Deployment $resource -Known $Known
            foreach ($innerType in (Get-HciDeployedResourceType -Template $resource.properties.template -Known $inner -Depth ($Depth + 1))) { $null = $types.Add($innerType) }
        }
    }
    return [string[]] @($types)
}

function Assert-HciExternalResourceType {
    <#
    .SYNOPSIS
    Refuse a test whose template could deploy a resource type outside its module's allowlist.

    .DESCRIPTION
    Role assignments, identities, Key Vaults, deployment scripts and every other type that a module's allowlist doesn't
    name are refused before the environment is acquired. So are linked templates, which can't be inspected, nested
    deployments into another scope, and managed identities on types the allowlist doesn't name for them. Azure RBAC
    stays the real control; this check fails early and makes scope creep visible.

    .PARAMETER Template
    The test template converted to resource-group scope.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string] $RepoRootPath,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Template
    )

    $path = Join-Path $RepoRootPath 'utilities' 'e2e-template-assets' 'module-specific' 'azure-stack-hci' 'external-allowed-resource-types.json'
    $allowlist = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if (-not $allowlist.Contains($ModulePath)) {
        throw "Module [$ModulePath] has no resource type allowlist for an existing Azure Local instance."
    }
    $entry = $allowlist[$ModulePath]
    $allowed = @($entry.resourceTypes) + @('Microsoft.Resources/deployments') +
        @(@($entry.identityResourceTypes) | Where-Object { $_ } | ForEach-Object { "$_ (identity)" })
    # The prepared environment is always supplied.
    $types = @(Get-HciDeployedResourceType -Template $Template -Known @{ preparedHciEnvironment = 'NotNull' })
    $refused = @($types | Where-Object { $_ -notin $allowed } | Sort-Object -Unique)
    if ($refused.Count -gt 0) {
        throw "The test could deploy resource types outside the module's allowlist: [$($refused -join ', ')]."
    }
}
