Function Deploy-PostgresConfig {
    <#
    .SYNOPSIS
    Deploy postgres database, user and permission for a domain and a schema under domain database.

    .DESCRIPTION
    The cmdlet Deploy postgres database, user and permission for a domain and a schema under domain database.

    .PARAMETER CdfConfig
    The CDFConfig object that holds the current scope configurations (Platform, Application and Domain)

    .PARAMETER Scope
    Target scope : Domain or Service

    .INPUTS
    None. You cannot pipe objects.

    .OUTPUTS
    None.

    .EXAMPLE
    Deploy-CdfPostgresConfig `
        -CdfConfig $config `
        -Scope "Domain"

    Deploy-CdfPostgresConfig `
        -CdfConfig $config `
        -Scope "Service"

    .LINK
    Deploy-CdfTemplateDomain
    Deploy-CdfService
    #>

    [CmdletBinding()]
    Param(
        [Parameter(ValueFromPipeline = $true, Mandatory = $true)]
        [Object]$CdfConfig,
        [Parameter(Mandatory = $false)]
        [string] $Scope = 'Domain',
        [Parameter(Mandatory = $false)]
        [string] $SchemaName = ''
    )

    Begin {}
    Process {
        # Set once the build-agent firewall rule has been requested; the finally block removes it.
        $firewallRule = $null
        try {
            $OutputDetails = [ordered]@{}
            if ($CdfConfig.Domain.Features.usePostgres) {
                $ServerName = $CdfConfig.Platform.Config.platformPostgres.databaseServerFQDN
                $DefaultDatabase = $CdfConfig.Platform.Config.platformPostgres.database
                $Port = 5432
                $ApplicationKey = "{0}{1}-{2}{3}" -f `
                    $CdfConfig.Platform.Config.platformId, `
                    $CdfConfig.Platform.Config.instanceId, `
                    $CdfConfig.Application.Config.applicationId, `
                    $CdfConfig.Application.Config.instanceId

                $DomainName = $CdfConfig.Domain.Config.domainName
                $DomainKey = "{0}-{1}-{2}-{3}" -f `
                    $ApplicationKey, `
                    $DomainName, `
                    $CdfConfig.Application.Env.nameId, `
                    $CdfConfig.Application.Env.regionCode
                $DomainDatabaseName = $DomainKey
                $DomainDatabaseUser = $DomainKey


                if ($Scope -eq 'Service') {
                    $ServiceName = $CdfConfig.Service.Config.serviceName
                }
                if (!$CdfConfig.Platform.Features.enablePostgresPE) {
                    Assert-PostgresFirewallCommand
                    $BuildAgentIP = Get-IP

                    $FullRuleName = "BuildAgentIP-$Scope-$DomainKey-Deployment"
                    $RuleName = $FullRuleName.Substring(0, [Math]::Min(80, $FullRuleName.Length))

                    # Explicit subscription: the session's current one is not reliably the platform's.
                    # Get-CdfConfig switches it to the config store's subscription, and the Deploy-CdfTemplateDomain
                    # and Deploy-CdfService callers only select the platform subscription after this step.
                    $firewallRule = @{
                        SubscriptionId    = $CdfConfig.Platform.Env.subscriptionId
                        ResourceGroupName = $CdfConfig.Platform.ResourceNames.platformResourceGroupName
                        ServerName        = $CdfConfig.Platform.Config.platformPostgres.name
                        Name              = $RuleName
                    }
                    $null = New-AzPostgreSqlFlexibleServerFirewallRule @firewallRule `
                        -StartIpAddress $BuildAgentIP `
                        -EndIpAddress $BuildAgentIP `
                        -ErrorAction:Continue
                }

                if ($Scope -eq 'Domain') {
                    $AdminUserName = Get-AzKeyVaultSecret `
                        -VaultName $CdfConfig.Platform.ResourceNames.keyVaultName `
                        -Name $CdfConfig.Platform.Config.platformPostgres.userSecretName `
                        -AsPlainText
                    $AdminPassword = Get-AzKeyVaultSecret `
                        -VaultName $CdfConfig.Platform.ResourceNames.keyVaultName `
                        -Name $CdfConfig.Platform.Config.platformPostgres.passwordSecretName `
                        -AsPlainText

                    $DatabaseUserSecretName = "Cdf-Domain-$DomainKey-Postgres-UserName"
                    $DatabasePasswordSecretName = "Cdf-Domain-$DomainKey-Postgres-Password"

                    Write-Host "Preparing Postgres database, user and permissions."
                    $DomainDbPassword = GeneratePassword
                    $PlainDomainDbPassword = (New-Object System.Net.NetworkCredential("", $DomainDbPassword)).Password
                    $env:PGPASSWORD = $AdminPassword
                    $env:CDF_PG_SERVER_NAME = $ServerName
                    $env:CDF_PG_DATABASE = $DefaultDatabase
                    $env:CDF_PG_USER_NAME = $AdminUserName

                    #PSQL Commands
                    $checkDbQuery = "SELECT EXISTS(SELECT 1 FROM pg_database WHERE datname = '$DomainDatabaseName');"
                    $checkRoleQuery = "SELECT EXISTS(SELECT 1 FROM pg_roles WHERE rolname = '$DomainDatabaseUser');"
                    $createDb = "CREATE DATABASE `"$DomainDatabaseName`";"
                    $createUser = "CREATE USER `"$DomainDatabaseUser`" WITH PASSWORD '$plainDomainDbPassword';"
                    $grantPermissions = "GRANT ALL PRIVILEGES ON DATABASE `"$DomainDatabaseName`" TO `"$DomainDatabaseUser`";"
                    $grantSchemaPermissions = "GRANT ALL ON SCHEMA public TO `"$DomainDatabaseUser`";"

                    $databaseExists = Invoke-PostgresQuery -Query $checkDbQuery
                    if ($databaseExists -match "f") {
                        Invoke-PostgresQuery -Query $createDb | Out-Null
                        $roleExists = Invoke-PostgresQuery -Query $checkRoleQuery
                        if ($roleExists -match "f") {
                            Invoke-PostgresQuery -Query $createUser | Out-Null
                            Invoke-PostgresQuery -Query $grantPermissions | Out-Null
                            Invoke-PostgresQuery -Query $grantSchemaPermissions -Database $DomainDatabaseName | Out-Null
                            $null = Set-AzKeyVaultSecret `
                                -VaultName $CdfConfig.Platform.ResourceNames.keyVaultName `
                                -Name $DatabasePasswordSecretName `
                                -SecretValue $DomainDbPassword
                            $DatabaseUserName = ConvertTo-SecureString -String $DomainDatabaseUser -AsPlainText -Force
                            $null = Set-AzKeyVaultSecret `
                                -VaultName $CdfConfig.Platform.ResourceNames.keyVaultName `
                                -Name  $DatabaseUserSecretName `
                                -SecretValue $DatabaseUserName
                        }
                        else {
                            Write-Host 'Strange! Domain user already exists.'
                        }
                    }
                    else {
                        Write-Host 'Domain database already exists. Ensuring schema permissions.'
                        Invoke-PostgresQuery -Query $grantSchemaPermissions -Database $DomainDatabaseName | Out-Null
                    }
                    $OutputDetails.Add("Postgres-UserSecretName", $DatabaseUserSecretName)
                    $OutputDetails.Add("Postgres-PasswordSecretName", $DatabasePasswordSecretName)
                    $OutputDetails.Add("Postgres-Database", $DomainDatabaseName)
                }
                else {
                    $DomainUserName = Get-AzKeyVaultSecret `
                        -VaultName $CdfConfig.Domain.ResourceNames.keyVaultName `
                        -Name $CdfConfig.Domain.Config.domainPostgres.userSecretName `
                        -AsPlainText
                    $DomainPassword = Get-AzKeyVaultSecret `
                        -VaultName $CdfConfig.Domain.ResourceNames.keyVaultName `
                        -Name $CdfConfig.Domain.Config.domainPostgres.passwordSecretName `
                        -AsPlainText
                    $env:PGPASSWORD = $DomainPassword
                    $env:CDF_PG_SERVER_NAME = $ServerName
                    $env:CDF_PG_DATABASE = $DomainDatabaseName
                    $env:CDF_PG_USER_NAME = $DomainUserName

                    Write-Host "Preparing Postgres database schema '$SchemaName' for service $ServiceName."
                    #$PlainDomainDbPassword = (New-Object System.Net.NetworkCredential("", $DomainPassword)).Password
                    $checkDbSchemaQuery = "SELECT EXISTS(SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = '$SchemaName');"
                    $dbSchemaExists = Invoke-PostgresQuery -Query $checkDbSchemaQuery
                    if ($dbSchemaExists -match "f") {
                        Invoke-PostgresQuery -Query "CREATE SCHEMA $SchemaName;" | Out-Null
                    }
                }
            }
            return $OutputDetails
        }
        catch {
            Write-Host $_;
            throw $_;
        }
        finally {
            # Remove the rule even when a psql or Key Vault step threw, so the build agent's IP is not left
            # allowed on the server. Attempted whenever creation was attempted: a create that reported an error
            # may still have taken effect, and a "not found" here is less harmful than an open rule.
            if ($firewallRule) {
                $null = Remove-AzPostgreSqlFlexibleServerFirewallRule @firewallRule -ErrorAction:Continue
            }
        }
    }
    End {
    }
}

Function Invoke-PostgresQuery {
    param (
        [string]$Query,
        [string]$ServerName = $env:CDF_PG_SERVER_NAME,
        [string]$UserName = $env:CDF_PG_USER_NAME,
        [string]$Database = $env:CDF_PG_DATABASE,
        [int]$Port = 5432
    )
    $result = & psql -h $ServerName -U $UserName -d $Database -p $Port -c $Query
    if ($LASTEXITCODE -ne 0) {
        throw $result
    }
    return $result
}

# Fails fast, before any firewall rule or database change, when no module provides the firewall cmdlets.
# Az.PostgreSql 1.4.x marks its flexible-server cmdlets for retirement, and the same cmdlets ship in
# Az.PostgreSqlFlexibleServer, which the Az rollup does not yet install (#74). CDF calls only parameters that
# both modules support, so either works; no manifest dependency is declared on a 0.x module.
Function Assert-PostgresFirewallCommand {
    [CmdletBinding()]
    Param()
    $missing = @('New-AzPostgreSqlFlexibleServerFirewallRule', 'Remove-AzPostgreSqlFlexibleServerFirewallRule') |
        Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) }
    if ($missing) {
        throw ("CDF: $($missing -join ', ') not found. Opening the PostgreSQL firewall for the build agent needs " +
            "the module Az.PostgreSqlFlexibleServer (Install-Module Az.PostgreSqlFlexibleServer; it requires " +
            "Az.Accounts 5.5.3 or later) or the older Az.PostgreSql.")
    }
}
