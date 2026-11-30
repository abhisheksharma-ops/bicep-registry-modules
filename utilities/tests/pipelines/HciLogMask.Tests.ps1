param ([string] $RepoRootPath = (Get-Item -LiteralPath $PSScriptRoot).Parent.Parent.Parent.FullName)

Describe 'Azure Local CI log masks' {
    BeforeAll {
        . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'sharedScripts' 'HciExternalEnvironment.ps1')
    }

    It 'Masks each value in its original, lower and upper case' {
        $output = @(Register-HciLogMask -Value @('Neutral-Value', $null, ' ') -AdditionalMasks "Lab-Name`r`nnode-one;node-two")

        $output | Should -Contain '::add-mask::Neutral-Value'
        $output | Should -Contain '::add-mask::neutral-value'
        $output | Should -Contain '::add-mask::NEUTRAL-VALUE'
        $output | Should -Contain '::add-mask::Lab-Name'
        $output | Should -Contain '::add-mask::node-one'
        $output | Should -Contain '::add-mask::NODE-TWO'
        @($output | Where-Object { $_ -notlike '::add-mask::*' }).Count | Should -Be 0
    }

    It 'Refuses a mask entry shorter than 4 characters' {
        { Register-HciLogMask -AdditionalMasks "valid-entry`nabc" } | Should -Throw '*at least 4 characters*'
    }

    It 'Masks the identifiers of an existing Azure Local instance' {
        $id = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/neutral-lab/providers/Microsoft.ExtendedLocation/customLocations/neutral-location'
        $values = Get-HciExistingFoundationMaskValue -ExistingFoundation (@{ customLocationResourceId = $id; vSwitchName = 'NeutralSwitch(Compute)' } | ConvertTo-Json)

        $values | Should -Be @($id, 'neutral-lab', 'neutral-location', 'NeutralSwitch(Compute)')
    }

    It 'Returns no values for <kind>' -ForEach @(
        @{ kind = 'no input'; value = '' }
        @{ kind = 'malformed JSON'; value = '{"customLocationResourceId":' }
        @{ kind = 'a JSON array'; value = '[]' }
    ) {
        @(Get-HciExistingFoundationMaskValue -ExistingFoundation $value).Count | Should -Be 0
    }

    It 'Registers masks in the consumer before the login step can print an identifier' {
        Import-Module powershell-yaml -ErrorAction Stop
        $workflow = Get-Content -LiteralPath (Join-Path $RepoRootPath '.github' 'workflows' 'avm.template.hci.consumer.yml') -Raw | ConvertFrom-Yaml
        $steps = @($workflow.jobs.job_module_deploy_validation.steps)
        $resolve = [array]::FindIndex($steps, [Predicate[object]] { param ($step) $step.id -eq 'subscription' })
        $login = [array]::FindIndex($steps, [Predicate[object]] { param ($step) $step.uses -like 'azure/login@*' })

        $resolve | Should -BeGreaterOrEqual 0
        $resolve | Should -BeLessThan $login
        $script = $steps[$resolve].run
        $script.IndexOf('Register-HciLogMask') | Should -BeGreaterThan 0
        $script.IndexOf('Register-HciLogMask') | Should -BeLessThan $script.IndexOf('GITHUB_OUTPUT')
        $script | Should -Match 'HCI_LOG_MASKS is required with HCI_EXISTING_FOUNDATION'
        $steps[$resolve].env.HCI_LOG_MASKS | Should -Be '${{ secrets.HCI_LOG_MASKS }}'
        foreach ($earlier in $steps[0..($resolve - 1)]) {
            if ($earlier.name -eq 'Refuse Azure identifiers in variables on forks') { continue }
            ($earlier | ConvertTo-Json -Depth 10) | Should -Not -Match 'subscriptionId|SUBSCRIPTION_ID|TENANT_ID|CLIENT_ID|HCI_EXISTING_FOUNDATION'
        }
        $script | Should -Match 'neutral pool name of at least 4 characters'
        $script | Should -Match ([regex]::Escape('@($poolName | Where-Object { $_.Trim().Length -ge 4 })'))
    }

    It 'Fails <job> in <workflow> first when Azure identifiers are variables on a fork' -ForEach @(
        @{ workflow = 'avm.template.hci.consumer.yml'; job = 'job_module_deploy_validation' }
        @{ workflow = 'avm.template.hci.module.yml'; job = 'job_psrule_must' }
        @{ workflow = 'avm.template.hci.module.yml'; job = 'job_psrule_opt' }
        @{ workflow = 'avm.template.hci.module.yml'; job = 'job_initialize_subscription_selection' }
    ) {
        Import-Module powershell-yaml -ErrorAction Stop
        $definition = Get-Content -LiteralPath (Join-Path $RepoRootPath '.github' 'workflows' $workflow) -Raw | ConvertFrom-Yaml
        $steps = @($definition.jobs[$job].steps)
        $index = [array]::FindIndex($steps, [Predicate[object]] { param ($step) $step.name -eq 'Refuse Azure identifiers in variables on forks' })
        $guard = $steps[$index]

        $index | Should -BeGreaterOrEqual 0
        foreach ($earlier in @($steps | Select-Object -First $index)) {
            ($earlier | ConvertTo-Json -Depth 10) | Should -Not -Match 'vars\.|secrets\.'
        }
        $guard.name | Should -Be 'Refuse Azure identifiers in variables on forks'
        $guard.if | Should -BeIn @($null, '${{ !fromJson(inputs.testCase).e2eIgnore }}')
        @($guard.env.Keys) | Should -Be @('ID_VARIABLES_SET')
        foreach ($name in 'VALIDATE_SUBSCRIPTION_IDS', 'TEST_SUBSCRIPTION_IDS', 'VALIDATE_SUBSCRIPTION_ID', 'VALIDATE_TENANT_ID', 'VALIDATE_CLIENT_ID', 'VALIDATE_MANAGEMENT_GROUP_ID', 'ARM_MGMTGROUP_ID') {
            $guard.env.ID_VARIABLES_SET | Should -Match ([regex]::Escape("vars.$name != ''"))
        }
        # Only a boolean reaches the step header, never a variable's value.
        $guard.env.ID_VARIABLES_SET -replace "vars\.\w+ != ''", '' -replace '\|\||\s|\$\{\{|\}\}', '' | Should -BeNullOrEmpty
        $saved = $env:GITHUB_REPOSITORY
        $env:ID_VARIABLES_SET = 'true'
        try {
            $env:GITHUB_REPOSITORY = 'neutral-owner/bicep-registry-modules'
            { & ([scriptblock]::Create($guard.run)) } | Should -Throw '*environment secrets, not variables*'
            $env:GITHUB_REPOSITORY = 'Azure/bicep-registry-modules'
            { & ([scriptblock]::Create($guard.run)) } | Should -Not -Throw
        } finally {
            Remove-Item Env:\ID_VARIABLES_SET
            $env:GITHUB_REPOSITORY = $saved
        }
    }

    It 'Stops a hung consumer job after 4 hours' {
        Import-Module powershell-yaml -ErrorAction Stop
        $workflow = Get-Content -LiteralPath (Join-Path $RepoRootPath '.github' 'workflows' 'avm.template.hci.consumer.yml') -Raw | ConvertFrom-Yaml

        $workflow.jobs.job_module_deploy_validation['timeout-minutes'] | Should -Be 240
    }
}
