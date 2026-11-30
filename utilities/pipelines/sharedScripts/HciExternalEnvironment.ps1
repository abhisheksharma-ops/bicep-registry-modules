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
