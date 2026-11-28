BeforeAll {
    # Dot-source the function under test.
    $testFolder = Split-Path -Parent $PSCommandPath
    $sourceFile = (Split-Path -Leaf $PSCommandPath).Replace('.Tests.', '.')
    . (Join-Path $testFolder $sourceFile)

    # Stubs shadow the Az cmdlets and the module's private helpers, so the tests need neither Azure nor
    # Az.PostgreSql/Az.PostgreSqlFlexibleServer installed. Parameters are the ones both modules support.
    function New-AzPostgreSqlFlexibleServerFirewallRule {
        [CmdletBinding()]
        param($SubscriptionId, $ResourceGroupName, $ServerName, $Name, $StartIpAddress, $EndIpAddress)
    }
    function Remove-AzPostgreSqlFlexibleServerFirewallRule {
        [CmdletBinding()]
        param($SubscriptionId, $ResourceGroupName, $ServerName, $Name)
    }
    function Get-AzKeyVaultSecret { [CmdletBinding()] param($VaultName, $Name, [switch]$AsPlainText) }
    function Set-AzKeyVaultSecret { [CmdletBinding()] param($VaultName, $Name, $SecretValue) }
    function Get-IP { }
    function GeneratePassword { }

    function New-PostgresTestConfig {
        param([bool]$PrivateEndpoint = $false, [bool]$UsePostgres = $true)
        return @{
            Platform    = @{
                Env           = @{ subscriptionId = 'sub-platform' }
                Features      = @{ enablePostgresPE = $PrivateEndpoint }
                Config        = @{
                    platformId       = 'axlint'
                    instanceId       = '01'
                    platformPostgres = @{
                        name               = 'psql-test'
                        databaseServerFQDN = 'psql-test.postgres.database.azure.com'
                        database           = 'postgres'
                        userSecretName     = 'pg-admin-user'
                        passwordSecretName = 'pg-admin-password'
                    }
                }
                ResourceNames = @{ platformResourceGroupName = 'rg-platform'; keyVaultName = 'kv-platform' }
            }
            Application = @{
                Config = @{ applicationId = 'intg'; instanceId = '01' }
                Env    = @{ nameId = 'dev'; regionCode = 'sdc' }
            }
            Domain      = @{
                Features      = @{ usePostgres = $UsePostgres }
                Config        = @{
                    domainName     = 'core'
                    domainPostgres = @{ userSecretName = 'pg-domain-user'; passwordSecretName = 'pg-domain-password' }
                }
                ResourceNames = @{ keyVaultName = 'kv-domain' }
            }
            Service     = @{ Config = @{ serviceName = 'svc' } }
        }
    }

    # Deploy-PostgresConfig sets these for psql; restore them after the run.
    $script:savedEnv = @{}
    foreach ($var in 'PGPASSWORD', 'CDF_PG_SERVER_NAME', 'CDF_PG_DATABASE', 'CDF_PG_USER_NAME') {
        $script:savedEnv[$var] = [Environment]::GetEnvironmentVariable($var)
    }
}

AfterAll {
    foreach ($var in $script:savedEnv.Keys) { [Environment]::SetEnvironmentVariable($var, $script:savedEnv[$var]) }
}

Describe 'Deploy-PostgresConfig' {

    BeforeEach {
        Mock Get-IP { '203.0.113.7' }
        Mock GeneratePassword { ConvertTo-SecureString 'generated' -AsPlainText -Force }
        Mock Get-AzKeyVaultSecret { 'secret-value' }
        Mock Set-AzKeyVaultSecret { }
        Mock New-AzPostgreSqlFlexibleServerFirewallRule { [pscustomobject]@{ Name = $Name } }
        Mock Remove-AzPostgreSqlFlexibleServerFirewallRule { }
        # ' t': the database (or schema) already exists, so only the idempotent grant runs.
        Mock Invoke-PostgresQuery { ' t' }
        Mock Write-Host { }
    }

    Context 'public access (no private endpoint)' {

        It 'opens the firewall in the platform subscription and closes it again (<Scope> scope)' -ForEach @(
            @{ Scope = 'Domain' }
            @{ Scope = 'Service' }
        ) {
            New-PostgresTestConfig | Deploy-PostgresConfig -Scope $Scope -SchemaName 'svc'

            $ruleName = "BuildAgentIP-$Scope-axlint01-intg01-core-dev-sdc-Deployment"
            Should -Invoke New-AzPostgreSqlFlexibleServerFirewallRule -Times 1 -Exactly -ParameterFilter {
                $SubscriptionId -eq 'sub-platform' -and $ResourceGroupName -eq 'rg-platform' -and
                $ServerName -eq 'psql-test' -and $Name -eq $ruleName -and
                $StartIpAddress -eq '203.0.113.7' -and $EndIpAddress -eq '203.0.113.7'
            }
            Should -Invoke Remove-AzPostgreSqlFlexibleServerFirewallRule -Times 1 -Exactly -ParameterFilter {
                $SubscriptionId -eq 'sub-platform' -and $ResourceGroupName -eq 'rg-platform' -and
                $ServerName -eq 'psql-test' -and $Name -eq $ruleName
            }
        }

        It 'removes the rule when a psql step throws' {
            Mock Invoke-PostgresQuery { throw 'psql: connection refused' }

            { New-PostgresTestConfig | Deploy-PostgresConfig } | Should -Throw '*connection refused*'

            Should -Invoke New-AzPostgreSqlFlexibleServerFirewallRule -Times 1 -Exactly
            Should -Invoke Remove-AzPostgreSqlFlexibleServerFirewallRule -Times 1 -Exactly
        }

        It 'removes the rule when a Key Vault read throws' {
            Mock Get-AzKeyVaultSecret { throw 'Forbidden' }

            { New-PostgresTestConfig | Deploy-PostgresConfig } | Should -Throw '*Forbidden*'

            Should -Invoke Remove-AzPostgreSqlFlexibleServerFirewallRule -Times 1 -Exactly
        }

        It 'still attempts the removal when creating the rule reported an error' {
            # A create that reports an error may still have taken effect; an open rule is the worse outcome.
            Mock New-AzPostgreSqlFlexibleServerFirewallRule { Write-Error 'The operation timed out' }

            # The create call's own -ErrorAction:Continue wins over the caller's, so discard the error stream here.
            New-PostgresTestConfig | Deploy-PostgresConfig 2>$null

            Should -Invoke Invoke-PostgresQuery
            Should -Invoke Remove-AzPostgreSqlFlexibleServerFirewallRule -Times 1 -Exactly
        }

        It 'fails fast, before any change, when no module provides the firewall cmdlets' {
            Mock Get-Command { } -ParameterFilter { $Name -like '*-AzPostgreSqlFlexibleServerFirewallRule' }

            { New-PostgresTestConfig | Deploy-PostgresConfig } |
                Should -Throw '*Az.PostgreSqlFlexibleServer*Az.Accounts 5.5.3*'

            Should -Invoke New-AzPostgreSqlFlexibleServerFirewallRule -Times 0 -Exactly
            Should -Invoke Remove-AzPostgreSqlFlexibleServerFirewallRule -Times 0 -Exactly
            Should -Invoke Get-AzKeyVaultSecret -Times 0 -Exactly
            Should -Invoke Invoke-PostgresQuery -Times 0 -Exactly
        }
    }

    Context 'private endpoint' {

        It 'leaves the firewall alone and does not need the firewall cmdlets' {
            Mock Get-Command { } -ParameterFilter { $Name -like '*-AzPostgreSqlFlexibleServerFirewallRule' }

            New-PostgresTestConfig -PrivateEndpoint $true | Deploy-PostgresConfig

            Should -Invoke Invoke-PostgresQuery
            Should -Invoke New-AzPostgreSqlFlexibleServerFirewallRule -Times 0 -Exactly
            Should -Invoke Remove-AzPostgreSqlFlexibleServerFirewallRule -Times 0 -Exactly
        }
    }

    Context 'domain without PostgreSQL' {

        It 'does nothing' {
            $result = New-PostgresTestConfig -UsePostgres $false | Deploy-PostgresConfig

            $result.Count | Should -Be 0
            Should -Invoke New-AzPostgreSqlFlexibleServerFirewallRule -Times 0 -Exactly
            Should -Invoke Invoke-PostgresQuery -Times 0 -Exactly
        }
    }
}
