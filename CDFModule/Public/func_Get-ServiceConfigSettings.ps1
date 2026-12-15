Function Get-ServiceConfigSettings {
    <#
        .SYNOPSIS
        Get service configuration settings

        .DESCRIPTION
        Get service configuration settings

        .PARAMETER CdfConfig
        The CDFConfig object that holds the current scope configurations (Platform, Application and Domain)
        Optional, if not provided then config will be generated based on env variables

        .PARAMETER UpdateSettings
        Existing settings. New settings will be attched to it.
        Optional

        .PARAMETER Deployed
        When specified, retrieves CdfConfig from deployed state if CdfConfig is not provided.

        .PARAMETER SecretValue
        When this parameter/switch is enabled the command will fetch the actual secret value from KeyVault instead of a reference.

        .PARAMETER UseCS
        Pass -UseCS to Add-ServiceConnectionSettings to produce connection string style settings
        with Key Vault references. Used for Azure App Service / Logic Apps deployment.

        .PARAMETER UseEnv
        Pass -UseEnv to Add-ServiceConnectionSettings to produce environment variable style settings
        with uppercase suffixes and resolved secrets. Used for container local development (.env files).

        .PARAMETER ConfigFileName
        This optional parameter allows to reference a different config file name than the default 'cdf-config.json'.

        .PARAMETER InputPath
        Path to the service implementation where CDF config file resides. Defaults to current working directory.

        .PARAMETER TemplateDir
        Kept for compatibility; no longer used. The CDF_BUILD_* settings describe the solution build and are read
        from -InputPath, not from the templates.

        .INPUTS
        CDF Config can be piped to into the command

        .OUTPUTS
        Dictionary with updated service settings

        .EXAMPLE
        PS> Get-ServiceConfigSettings `
            -CdfConfig $CdfConfig `
            -UpdateSettings $UpdateSettings `
            -InputPath "./<service-name>" `
            -TemplateDir "."

        .LINK
        Deploy-CdfTemplatePlatform
        Deploy-CdfTemplateApplication
        Deploy-CdfTemplateDomain
        Deploy-CdfTemplateService
        Get-CdfGitHubPlatformConfig
        Get-CdfGitHubApplicationConfig
        Get-CdfGitHubDomainConfig
        Get-CdfGitHubServiceConfig
        Deploy-CdfStorageAccountConfig

    #>

    [CmdletBinding()]
    Param(
        [Parameter(ValueFromPipeline = $true, Mandatory = $false)]
        [hashtable]$CdfConfig,
        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$UpdateSettings,
        [Parameter(Mandatory = $false)]
        [switch] $Deployed,
        [Parameter(Mandatory = $false)]
        [switch] $SecretValue,
        [Parameter(Mandatory = $false)]
        [string] $ConfigFileName = 'cdf-config.json',
        [Parameter(Mandatory = $false)]
        [string] $InputPath = ".",
        [Parameter(Mandatory = $false)]
        [string] $TemplateDir = $env:CDF_INFRA_TEMPLATES_PATH ?? ".",
        [Parameter(Mandatory = $false)]
        [switch] $UseCS,
        [Parameter(Mandatory = $false)]
        [switch] $UseEnv

    )

    if ($null -eq $CdfConfig) {
        if ($Deployed) {
            $CdfConfig = Get-CdfConfig -Deployed
        }
        else {
            $CdfConfig = Get-CdfConfig
        }
        Write-Verbose (ConvertTo-Json $CdfConfig.Domain)
    }

    if ($null -eq $UpdateSettings) {
        $UpdateSettings = [ordered] @{}
    }

    # CDF Env details
    $UpdateSettings["CDF_ENV_DEFINITION_ID"] = $CdfConfig.Application.Env.definitionId
    $UpdateSettings["CDF_ENV_NAME_ID"] = $CdfConfig.Application.Env.nameId
    $UpdateSettings["CDF_ENV_NAME"] = $CdfConfig.Application.Env.name
    $UpdateSettings["CDF_ENV_SHORT_NAME"] = $CdfConfig.Application.Env.shortName
    $UpdateSettings["CDF_ENV_DESCRIPTION"] = $CdfConfig.Application.Env.description
    $UpdateSettings["CDF_ENV_PURPOSE"] = $CdfConfig.Application.Env.purpose
    $UpdateSettings["CDF_ENV_QUALITY"] = $CdfConfig.Application.Env.quality
    $UpdateSettings["CDF_ENV_REGION_CODE"] = $CdfConfig.Application.Env.regionCode
    $UpdateSettings["CDF_ENV_REGION_NAME"] = $CdfConfig.Application.Env.regionName

    # Service Identity
    $UpdateSettings["CDF_SERVICE_NAME"] = $CdfConfig.Service.Config.serviceName
    $UpdateSettings["CDF_SERVICE_TYPE"] = $CdfConfig.Service.Config.serviceType
    $UpdateSettings["CDF_SERVICE_GROUP"] = $CdfConfig.Service.Config.serviceGroup
    $UpdateSettings["CDF_SERVICE_TEMPLATE"] = $CdfConfig.Service.Config.serviceTemplate
    $UpdateSettings["CDF_DOMAIN_NAME"] = $CdfConfig.Domain.Config.domainName

    # Build information: the solution's build identity, which the workload reads at runtime. Outside CI it comes
    # from git in the service source (-InputPath), as in Deploy-ServiceLogicAppStd. It used git in -TemplateDir,
    # i.e. the infrastructure repository; the resource tags written by Deploy-TemplateService describe that release.
    # A git lookup that gives nothing (not a repository, detached HEAD) falls back to 'local' instead of throwing.
    $UpdateSettings["CDF_BUILD_TIME"] = (Get-Date -Format 'o' -AsUTC).ToString()
    $UpdateSettings["CDF_BUILD_COMMIT"] = $env:GITHUB_SHA ?? $env:BUILD_SOURCEVERSION ?? (Get-GitBuildValue -Path $InputPath -Arguments 'rev-parse', '--short', 'HEAD') ?? 'local'
    $UpdateSettings["CDF_BUILD_RUN"] = $env:GITHUB_RUN_ID ?? $env:BUILD_BUILDNUMBER ?? 'local'
    $UpdateSettings["CDF_BUILD_BRANCH"] = $env:GITHUB_REF_NAME ?? $env:BUILD_SOURCEBRANCH ?? (Get-GitBuildValue -Path $InputPath -Arguments 'branch', '--show-current') ?? 'local'
    $originUrl = Get-GitBuildValue -Path $InputPath -Arguments 'remote', 'get-url', 'origin'
    $UpdateSettings["CDF_BUILD_REPOSITORY"] = $env:GITHUB_REPOSITORY ?? $env:BUILD_REPOSITORY_NAME ?? ($originUrl ? (Split-Path -Leaf $originUrl) : $null) ?? 'local'
    $UpdateSettings["CDF_BUILD_PIPELINE"] = $env:GITHUB_WORKFLOW_REF ?? $env:BUILD_DEFINITIONNAME ?? 'local'

    $cdfConfigFile = Join-Path -Path $InputPath  -ChildPath $ConfigFileName
    $serviceConfig = Get-Content -Raw $cdfConfigFile | Update-ConfigToken -NoWarning -Tokens ($CdfConfig | Get-TokenValues) | ConvertFrom-Json -AsHashtable

    foreach ($serviceSettingKey in $serviceConfig.ServiceSettings.Keys) {
        Write-Verbose "Adding service internal setting: $serviceSettingKey"
        $setting = $serviceConfig.ServiceSettings[$serviceSettingKey]
        $appSettingKey = "SVC_$($serviceSettingKey.ToUpper())"
        switch ($setting.Type) {
            "Constant" {
                $UpdateSettings[$appSettingKey] = [string] $setting.Value
            }
            "Setting" {
                [string] $value = ($setting.Values | Where-Object { $_.Purpose -eq $CdfConfig.Application.Env.purpose }).Value
                $UpdateSettings[$appSettingKey] = $value
            }
            "Secret" {
                $kvSecretName = "Internal-$($CdfConfig.Service.Config.serviceName)-$($setting.Identifier)"
                if ($SecretValue) {
                    $secret = Get-AzKeyVaultSecret `
                        -DefaultProfile $azCtx `
                        -VaultName $CdfConfig.Domain.ResourceNames.keyVaultName `
                        -Name $kvSecretName `
                        -ErrorAction SilentlyContinue

                    if ($null -eq $secret) {
                        Write-Warning " KeyVault secret not found in Domain KeyVault."
                        Write-Warning " Expecting secret by name [$kvSecretName] in KeyVault [$($CdfConfig.Domain.ResourceNames.keyVaultName)]"
                    }
                    else {
                        $UpdateSettings[$appSettingKey] = [System.Net.NetworkCredential]::new("", $secret.SecretValue).Password
                        Write-Verbose "Prepared KeyVault secret [$kvSecretName] for Setting [$appSettingKey]"
                    }
                }
                else {
                    $appSettingRef = "@Microsoft.KeyVault(VaultName=$($CdfConfig.Domain.ResourceNames.keyVaultName );SecretName=$kvSecretName)"
                    $UpdateSettings[$appSettingKey] = $appSettingRef
                    Write-Verbose "Prepared KeyVault secret reference for Setting [$kvSecretName] using app setting [$appSettingKey] KeyVault ref [$appSettingRef]"
                }
            }
        }
    }

    foreach ($externalSettingKey in $serviceConfig.ExternalSettings.Keys) {
        Write-Verbose "Adding service external setting: $externalSettingKey"
        $setting = $serviceConfig.ExternalSettings[$externalSettingKey]
        $appSettingKey = "EXT_$($externalSettingKey.ToUpper())"
        switch ($setting.Type) {
            "Constant" {
                $UpdateSettings[$appSettingKey] = [string] $setting.Value
            }
            "Setting" {
                [string] $value = ($setting.Values  | Where-Object { $_.Purpose -eq $CdfConfig.Application.Env.purpose }).Value
                $UpdateSettings[$appSettingKey] = $value
            }
            "Secret" {
                $kvSecretName = "External-$($CdfConfig.Service.Config.serviceName)-$($setting.Identifier)"
                if ($SecretValue) {
                    $secret = Get-AzKeyVaultSecret `
                        -DefaultProfile $azCtx `
                        -VaultName $CdfConfig.Domain.ResourceNames.keyVaultName `
                        -Name $kvSecretName `
                        -ErrorAction SilentlyContinue

                    if ($null -eq $secret) {
                        Write-Warning " KeyVault secret not found in Domain KeyVault."
                        Write-Warning " Expecting secret by name [$kvSecretName] in KeyVault [$($CdfConfig.Domain.ResourceNames.keyVaultName)]"
                    }
                    else {
                        $UpdateSettings[$appSettingKey] = [System.Net.NetworkCredential]::new("", $secret.SecretValue).Password
                        Write-Verbose "Prepared KeyVault secret [$kvSecretName] for Setting [$appSettingKey]"
                    }
                }
                else {
                    $appSettingRef = "@Microsoft.KeyVault(VaultName=$($CdfConfig.Domain.ResourceNames.keyVaultName );SecretName=$kvSecretName)"
                    $UpdateSettings[$appSettingKey] = $appSettingRef
                    Write-Verbose "Prepared KeyVault secret reference for Setting [$kvSecretName] using app setting [$appSettingKey] KeyVault ref [$appSettingRef]"
                }
            }
        }
    }

    # Add default/override app settings if exists - override any generated app settings
    if (Test-Path "$OutputPath/app.settings.json") {
        Write-Host "Loading settings from app.settings.json"
        $defaultSettings = Get-Content -Path "$OutputPath/app.settings.json" -Raw `
        | Update-ConfigToken -NoWarning -Tokens ($CdfConfig | Get-TokenValues) `
        | ConvertFrom-Json -AsHashtable

        foreach ($key in $defaultSettings.Keys) {
            Write-Verbose "Adding/overriding parameter appsetting for [$key] value [$($defaultSettings[$key])]"
            $UpdateSettings[$key] = [string] $defaultSettings[$key]
        }
    }

    if ($serviceConfig.Connections -and $serviceConfig.Connections.Count -gt 0) {
        Write-Host "Service connections found in config file."
        $connectionDefinitions = $CdfConfig | Get-ConnectionDefinitions
        $svcConns = $serviceConfig.Connections ?? @()
        foreach ( $connectionName in $connectionDefinitions.Keys ) {
            $definition = $connectionDefinitions[$connectionName]
            if ($definition.IsEnabled -and $svcConns.Contains($connectionName)) {
                Write-Host "`tConnection setting for $connectionName"
                if ($UseCS) {
                    $UpdateSettings = Add-ServiceConnectionSettings -UseCS `
                        -Settings $UpdateSettings `
                        -CdfConfig $CdfConfig `
                        -ConnectionDefinition $definition `
                        -ConnectionName $connectionName `
                        -ParameterName $definition.ConnectionKey
                }
                elseif ($UseEnv) {
                    $UpdateSettings = Add-ServiceConnectionSettings -UseEnv `
                        -Settings $UpdateSettings `
                        -CdfConfig $CdfConfig `
                        -ConnectionDefinition $definition `
                        -ConnectionName $connectionName `
                        -ParameterName $definition.ConnectionKey
                }
                else {
                    $UpdateSettings = Add-ServiceConnectionSettings `
                        -Settings $UpdateSettings `
                        -CdfConfig $CdfConfig `
                        -ConnectionDefinition $definition `
                        -ConnectionName $connectionName `
                        -ParameterName $definition.ConnectionKey
                }
            }
        }
    }

    Write-Output -InputObject $UpdateSettings
}

# Runs a read-only git command in Path and returns its first output line, or $null when git is missing, Path is
# not in a repository, or the output is empty (e.g. 'branch --show-current' on a detached HEAD). Never throws, so
# build information cannot fail a deployment.
Function Get-GitBuildValue {
    [CmdletBinding()]
    [OutputType([string])]
    Param(
        [Parameter(Mandatory = $true)]
        [string] $Path,
        [Parameter(Mandatory = $true)]
        [string[]] $Arguments
    )
    try {
        $output = & git -C $Path @Arguments 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        $line = @($output)[0]
        if ([string]::IsNullOrWhiteSpace($line)) { return $null }
        return ([string]$line).Trim()
    }
    catch {
        return $null
    }
}
