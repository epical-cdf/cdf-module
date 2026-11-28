BeforeAll {
    # Dot-source the function under test.
    $testFolder = Split-Path -Parent $PSCommandPath
    $sourceFile = (Split-Path -Leaf $PSCommandPath).Replace('.Tests.', '.')
    . (Join-Path $testFolder $sourceFile)

    # Stubs that shadow the Az.Resources cmdlets (functions resolve before cmdlets): hermetic whether or not
    # Az is installed, and free of New-Az*Deployment's template-driven dynamic parameters.
    function New-AzResourceGroupDeployment { [CmdletBinding()] param($Name, $ResourceGroupName, $DefaultProfile, $Tag, $TemplateFile, $TemplateParameterObject) }
    function New-AzSubscriptionDeployment { [CmdletBinding()] param($Name, $Location, $DefaultProfile, $Tag, $TemplateFile, $TemplateParameterObject) }
    function Get-AzResourceGroupDeployment { [CmdletBinding()] param($Name, $ResourceGroupName, $DefaultProfile) }
    function Get-AzSubscriptionDeployment { [CmdletBinding()] param($Name, $DefaultProfile) }

    function New-ActiveDeployment {
        param([string]$State)
        [pscustomobject]@{
            ProvisioningState = $State
            Timestamp         = [datetime]'2026-11-28T10:00:00Z'
            CorrelationId     = 'corr-123'
            Tags              = @{ BuildRepo = 'org/repo'; BuildRun = '4242'; BuildBranch = 'feat/x' }
        }
    }

    $script:rgDeployment = @{
        Name              = 'service-p-a-dom-svc-sdc'
        ResourceGroupName = 'rg-dom'
        TemplateFile      = 'main.bicep'
    }
    $script:envNames = 'CDF_DEPLOYMENT_WAIT_TIMEOUT', 'CDF_DEPLOYMENT_WAIT_INTERVAL', 'GITHUB_REPOSITORY', 'GITHUB_RUN_ID', 'GITHUB_REF_NAME'
}

Describe 'Invoke-ArmDeployment' {
    BeforeEach {
        $script:savedEnv = @{}
        foreach ($n in $script:envNames) { $script:savedEnv[$n] = [Environment]::GetEnvironmentVariable($n) }
        $env:CDF_DEPLOYMENT_WAIT_TIMEOUT = '60'
        $env:CDF_DEPLOYMENT_WAIT_INTERVAL = '20'
        $env:GITHUB_REPOSITORY = 'org/this-repo'
        $env:GITHUB_RUN_ID = '9999'
        $env:GITHUB_REF_NAME = 'main'

        Mock Start-Sleep {}
        Mock Write-Host {}
        Mock New-AzResourceGroupDeployment { [pscustomobject]@{ ProvisioningState = 'Succeeded'; Outputs = @{} } }
    }
    AfterEach {
        foreach ($n in $script:envNames) { [Environment]::SetEnvironmentVariable($n, $script:savedEnv[$n]) }
    }

    Context 'no active deployment' {
        It 'deploys once without waiting, and tags the deployment with the build run' {
            Mock Get-AzResourceGroupDeployment { throw 'DeploymentNotFound' }

            $result = Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment

            $result.ProvisioningState | Should -Be 'Succeeded'
            Should -Invoke Start-Sleep -Times 0 -Exactly
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'service-p-a-dom-svc-sdc' -and $ResourceGroupName -eq 'rg-dom' -and
                $Tag.BuildRepo -eq 'org/this-repo' -and $Tag.BuildRun -eq '9999' -and $Tag.BuildBranch -eq 'main'
            }
        }

        It 'does not wait for a previous deployment in a terminal state (<State>)' -ForEach @(
            @{ State = 'Succeeded' }, @{ State = 'Failed' }, @{ State = 'Canceled' }
        ) {
            Mock Get-AzResourceGroupDeployment { New-ActiveDeployment -State $State }

            Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment | Out-Null

            Should -Invoke Start-Sleep -Times 0 -Exactly
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
        }

        It "merges the caller's Tag, the caller's values winning" {
            Mock Get-AzResourceGroupDeployment {}
            $deployment = $script:rgDeployment.Clone()
            $deployment.Tag = @{ Owner = 'team-a'; BuildRun = 'custom' }

            Invoke-ArmDeployment -Scope ResourceGroup -Deployment $deployment | Out-Null

            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly -ParameterFilter {
                $Tag.Owner -eq 'team-a' -and $Tag.BuildRun -eq 'custom' -and $Tag.BuildRepo -eq 'org/this-repo'
            }
        }
    }

    Context 'an active deployment that finishes' {
        It 'waits until it is terminal, logs what it waits for, then deploys' {
            $script:states = [System.Collections.Generic.Queue[string]]::new([string[]]@('Running', 'Running', 'Succeeded'))
            Mock Get-AzResourceGroupDeployment { New-ActiveDeployment -State $script:states.Dequeue() }

            $result = Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment

            $result.ProvisioningState | Should -Be 'Succeeded'
            Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 20 }
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
            Should -Invoke Write-Host -ParameterFilter {
                "$Object" -match "waiting for active deployment 'service-p-a-dom-svc-sdc' in resource group 'rg-dom'" -and
                "$Object" -match 'corr-123' -and "$Object" -match 'BuildRun=4242' -and "$Object" -match 'BuildRepo=org/repo'
            }
        }
    }

    Context 'an active deployment that does not finish in time' {
        It 'throws an error naming the deployment, and never starts its own' {
            Mock Get-AzResourceGroupDeployment { New-ActiveDeployment -State 'Running' }

            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment } |
                Should -Throw "*timed out after 60 s waiting for active deployment 'service-p-a-dom-svc-sdc'*left running*"

            Should -Invoke Start-Sleep -Times 3 -Exactly
            Should -Invoke New-AzResourceGroupDeployment -Times 0 -Exactly
        }

        It 'does not sleep past the timeout when the interval does not divide it' {
            $env:CDF_DEPLOYMENT_WAIT_TIMEOUT = '50'
            Mock Get-AzResourceGroupDeployment { New-ActiveDeployment -State 'Running' }

            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment } | Should -Throw '*timed out after 50 s*'

            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 10 }
        }
    }

    Context 'DeploymentActive from New-AzResourceGroupDeployment' {
        # Az writes DeploymentActive as a NON-terminating error, as the caller sees it under -ErrorAction Continue.
        It 'waits and retries when another run started between the check and the call' {
            Mock Get-AzResourceGroupDeployment {}
            $script:calls = 0
            Mock New-AzResourceGroupDeployment {
                $script:calls++
                if ($script:calls -eq 1) { Write-Error 'Code=DeploymentActive; Message=The deployment ... is still active.'; return }
                [pscustomobject]@{ ProvisioningState = 'Succeeded' }
            }
            $Error.Clear()

            $result = Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment -ErrorAction Continue

            $result.ProvisioningState | Should -Be 'Succeeded'
            Should -Invoke New-AzResourceGroupDeployment -Times 2 -Exactly
            # Slept at least once before the retry even though the read showed nothing active.
            Should -Invoke Start-Sleep -Times 1 -Exactly
            # The handled refusal is not left in $Error for a later failure branch to print as a cause.
            "$Error" | Should -Not -Match 'DeploymentActive'
        }

        It 'retries a terminating DeploymentActive the same way' {
            Mock Get-AzResourceGroupDeployment {}
            $script:calls = 0
            Mock New-AzResourceGroupDeployment {
                $script:calls++
                if ($script:calls -eq 1) { throw 'Code=DeploymentActive; Message=still active.' }
                [pscustomobject]@{ ProvisioningState = 'Succeeded' }
            }

            (Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment).ProvisioningState | Should -Be 'Succeeded'
            Should -Invoke New-AzResourceGroupDeployment -Times 2 -Exactly
        }

        It 'keeps retrying lost races until the wait budget is spent, not a fixed attempt count' {
            $env:CDF_DEPLOYMENT_WAIT_TIMEOUT = '200'
            Mock Get-AzResourceGroupDeployment {}
            Mock New-AzResourceGroupDeployment { Write-Error 'Code=DeploymentActive; Message=still active.' }

            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment -ErrorAction Continue } |
                Should -Throw "*timed out after 200 s waiting for deployment 'service-p-a-dom-svc-sdc'*DeploymentActive*"

            # 200 s / 20 s: one attempt up front and one after each of the 10 sleeps.
            Should -Invoke New-AzResourceGroupDeployment -Times 11 -Exactly
        }
    }

    Context 'other deployment errors' {
        It 'does not retry, and honours the caller -ErrorAction (Stop)' {
            Mock Get-AzResourceGroupDeployment {}
            Mock New-AzResourceGroupDeployment { Write-Error 'Code=InvalidTemplate; Message=bad template.' }

            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment -ErrorAction Stop } |
                Should -Throw '*InvalidTemplate*'

            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
        }

        It 'passes a terminating error on without retrying' {
            Mock Get-AzResourceGroupDeployment {}
            Mock New-AzResourceGroupDeployment { throw 'Code=InvalidTemplate; Message=bad template.' }

            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment -ErrorAction Stop } |
                Should -Throw '*InvalidTemplate*'

            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
        }

        It 'returns the Failed deployment object alongside its error, with $? False (the default-ErrorAction callers rely on both)' {
            Mock Get-AzResourceGroupDeployment {}
            Mock New-AzResourceGroupDeployment {
                Write-Error 'Code=DeploymentFailed; Message=resource X failed.'
                [pscustomobject]@{ ProvisioningState = 'Failed'; OutputsString = '' }
            }

            $result = Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment -ErrorAction SilentlyContinue -ErrorVariable deployErr
            $succeeded = $?

            $succeeded | Should -BeFalse
            $result.ProvisioningState | Should -Be 'Failed'
            "$deployErr" | Should -Match 'DeploymentFailed'
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
        }

        It 'keeps a pre-check "not found" out of $Error' {
            Mock Get-AzResourceGroupDeployment { Write-Error "Deployment 'x' could not be found." }
            $Error.Clear()

            Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment | Out-Null

            "$Error" | Should -Not -Match 'could not be found'
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
        }
    }

    Context 'waiting turned off (CDF_DEPLOYMENT_WAIT_TIMEOUT=0)' {
        BeforeEach { $env:CDF_DEPLOYMENT_WAIT_TIMEOUT = '0' }

        It 'deploys directly: no read, no tags' {
            Mock Get-AzResourceGroupDeployment {}

            Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment | Out-Null

            Should -Invoke Get-AzResourceGroupDeployment -Times 0 -Exactly
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly -ParameterFilter { $null -eq $Tag }
        }

        It 'does not retry DeploymentActive, and reports it with $? False' {
            Mock New-AzResourceGroupDeployment { Write-Error 'Code=DeploymentActive; Message=still active.' }

            $result = Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment -ErrorAction SilentlyContinue -ErrorVariable deployErr
            $succeeded = $?

            $succeeded | Should -BeFalse
            $result | Should -BeNullOrEmpty
            "$deployErr" | Should -Match 'DeploymentActive'
            Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 0 -Exactly
        }
    }

    Context 'subscription scope' {
        It 'reads and deploys with the subscription cmdlets' {
            Mock New-AzSubscriptionDeployment { [pscustomobject]@{ ProvisioningState = 'Succeeded' } }
            $script:states = [System.Collections.Generic.Queue[string]]::new([string[]]@('Running', 'Succeeded'))
            Mock Get-AzSubscriptionDeployment { New-ActiveDeployment -State $script:states.Dequeue() }

            Invoke-ArmDeployment -Scope Subscription -Deployment @{ Name = 'platform-p-sdc'; Location = 'swedencentral' } | Out-Null

            Should -Invoke Get-AzSubscriptionDeployment -Times 2 -Exactly -ParameterFilter { $Name -eq 'platform-p-sdc' }
            Should -Invoke New-AzSubscriptionDeployment -Times 1 -Exactly -ParameterFilter { $Location -eq 'swedencentral' }
            Should -Invoke New-AzResourceGroupDeployment -Times 0 -Exactly
            Should -Invoke Write-Host -ParameterFilter { "$Object" -match 'in subscription scope' }
        }
    }

    Context 'settings and input validation' {
        It 'uses the documented defaults when the settings are unset' {
            $env:CDF_DEPLOYMENT_WAIT_TIMEOUT = $null
            $env:CDF_DEPLOYMENT_WAIT_INTERVAL = $null
            Mock Get-AzResourceGroupDeployment { New-ActiveDeployment -State 'Running' }

            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment } | Should -Throw '*timed out after 1800 s*'

            Should -Invoke Start-Sleep -Times 90 -Exactly -ParameterFilter { $Seconds -eq 20 }
        }

        It 'throws on a timeout that is not a whole number' {
            $env:CDF_DEPLOYMENT_WAIT_TIMEOUT = '30m'
            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment } |
                Should -Throw "*CDF_DEPLOYMENT_WAIT_TIMEOUT must be a whole number of seconds >= 0, got '30m'*"
        }

        It 'throws on an interval below 1' {
            $env:CDF_DEPLOYMENT_WAIT_INTERVAL = '0'
            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $script:rgDeployment } |
                Should -Throw '*CDF_DEPLOYMENT_WAIT_INTERVAL must be a whole number of seconds >= 1*'
        }

        It 'requires ResourceGroupName for the ResourceGroup scope' {
            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment @{ Name = 'x' } } | Should -Throw "*must contain 'ResourceGroupName'*"
        }

        It 'rejects ErrorAction inside the deployment parameters' {
            $deployment = $script:rgDeployment.Clone()
            $deployment.ErrorAction = 'Continue'
            { Invoke-ArmDeployment -Scope ResourceGroup -Deployment $deployment } | Should -Throw '*pass -ErrorAction to Invoke-ArmDeployment*'
        }
    }
}
