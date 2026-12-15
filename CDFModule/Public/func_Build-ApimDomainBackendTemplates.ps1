Function Build-ApimDomainBackendTemplates {
    <#
    .SYNOPSIS

    Builds ARM templates for domain backend

    .DESCRIPTION
    This cmdlet builds ARM templates for domain backend specifications found in the <DomainPath>/domain-backends.

    Backends of type 'proxy' and 'certificate' pass their secrets as Key Vault references to the application Key
    Vault (Application.ResourceNames.keyVaultName). For ARM to resolve them at deployment:
    - the vault must allow template deployment (enabledForTemplateDeployment: true);
    - the deploying identity needs Microsoft.KeyVault/vaults/deploy/action on the vault;
    - the secrets must exist before the deployment. For a 'proxy' backend they are
      APIM-Backend-<title>-ProxyUrl, APIM-Backend-<title>-ProxyUserName and APIM-Backend-<title>-ProxyPassword;
      for a 'certificate' backend it is the secret named by certPwdSecretName.

    A backend whose title does not start with '<DomainName>-' stops the build with an error.

    .PARAMETER CdfConfig
    Instance config

    .PARAMETER DomainName
    Domain name of the service as provided in workflow inputs

    .PARAMETER SharedPath
    File system root path to the apim shared repository contents

    .PARAMETER DomainPath
    File system root path to the domain repository contents

    .PARAMETER OutputPath
    File system path where ARM template will be written

    .INPUTS
    None. You cannot pipe objects.

    .OUTPUTS
    None. Writes compiled policies.

    .EXAMPLE
    PS> $config | Build-ApimDomainBackendTemplates `
        -DomainName "testdom1" `
        -DomainPath "." `
        -SharedPath "shared" `
        -BuildPath "tmp/build"


    .LINK
    Build-ApimServiceTemplates

    #>

    [CmdletBinding()]
    Param(
        [Parameter(ValueFromPipeline = $true, Mandatory = $true)]
        [hashtable] $CdfConfig,
        [ValidateNotNullOrEmpty()]
        [Parameter(Mandatory = $false)]
        [string] $DomainName = $env:CDF_DOMAIN_NAME,
        [Parameter(Mandatory = $false)]
        [string] $SharedPath = $env:CDF_SHARED_SOURCE_PATH,
        [Parameter(Mandatory = $false)]
        [string] $DomainPath = '.',
        [Parameter(Mandatory = $false)]
        [string] $BuildPath = 'tmp/build'
    )

    if ($false -eq (Test-Path "$DomainPath/domain-backends")) {
        Write-Verbose "No domain backend configuration - returning"
        return
    }

    # Setup backends "build" folder.
    New-Item -Force -Type Directory "$BuildPath" | Out-Null

    $DomainBackends = Get-ChildItem -Path "$DomainPath/domain-backends" -Include '*.json' -File -Name
    foreach ($DomainBackend in $DomainBackends) {

        $BackendConfigFile = Resolve-Path "$DomainPath/domain-backends/$DomainBackend"
        $Backend = Get-Content -Path $BackendConfigFile | ConvertFrom-Json -AsHashtable

        Write-Host "Build backend: $($Backend.title)"
        # Throw, not Write-Error + return: a non-terminating error let a direct caller go on to deploy, with the
        # remaining backends silently skipped. The message keeps its original wording, which callers match on.
        if (-not ($Backend.title.StartsWith("$DomainName-"))) {
            throw "Domain backends must have titles starting with domain name. <domain name>-<backend name>. Got '$($Backend.title)' in '$DomainBackend', expected '$DomainName-<backend name>'."
        }

        # This is the "simple" type which is extended by other types below.
        $backendParams = @"
            {
                "`$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
                "contentVersion": "1.0.0.0",
                "parameters": {
                    "backendTitle": {
                        "value": "$($Backend.title)"
                    },
                    "backendDescription": {
                        "value": "$($Backend.description)"
                    },
                    "backendProtocol": {
                        "value": "$($Backend.protocol)"
                    },
                    "validateCertificateChain": {
                        "value": $($Backend.validateCertificateChain ? 'true' : 'false')
                    },
                    "validateCertificateName": {
                        "value": $($Backend.validateCertificateName ? 'true' : 'false')
                    }
                }
              }
"@


        $BicepParams = ConvertFrom-Json $backendParams -AsHashtable

        $urlKey = "url:" + $CdfConfig.Application.Env.definitionId
        $backendUrl = $Backend[$urlKey] ?? $Backend.url
        $BicepParams.parameters.Add('backendUrl', @{ 'value' = $backendUrl })

        $BicepParams.parameters.Add('platformResourceNames', @{ 'value' = $CdfConfig.Platform.ResourceNames })
        $BicepParams.parameters.Add('applicationResourceNames', @{ 'value' = $CdfConfig.Application.ResourceNames })

        if ('proxy' -eq $Backend.type) {
            # The proxy settings are secrets in the application Key Vault, as for the certificate type below. The id
            # was the placeholder '#{{apim-keyvault-id}}', which nothing replaced, so ARM rejected the deployment.
            # It is built from the config rather than looked up (Get-AzKeyVault), so the build needs no Azure login
            # and runs offline and in tests; a wrong vault still fails at ARM validation, with the vault named.
            $keyVaultId = Get-ApimBackendKeyVaultId -CdfConfig $CdfConfig -BackendTitle $Backend.title
            foreach ($setting in 'ProxyUrl', 'ProxyUserName', 'ProxyPassword') {
                $paramName = $setting.Substring(0, 1).ToLower() + $setting.Substring(1)
                $BicepParams.parameters[$paramName] = @{
                    reference = @{
                        keyVault   = @{ id = $keyVaultId }
                        secretName = "APIM-Backend-$($Backend.title)-$setting"
                    }
                }
            }
        }
        elseif ('certificate' -eq $Backend.type) {
            $azCtx = Get-AzureContext -SubscriptionId $CdfConfig.Platform.Env.subscriptionId
            $keyVault = Get-AzKeyVault `
                -DefaultProfile $azCtx `
                -Name $CdfConfig.Application.ResourceNames.keyVaultName `
                -ResourceGroupName $CdfConfig.Application.ResourceNames.appResourceGroupName

            $BicepParams.parameters.Add('certPassword', @{})
            $BicepParams.parameters.certPassword.Add('reference', @{ 'secretName' = "$($Backend.certPwdSecretName)" })
            $BicepParams.parameters.certPassword.reference.Add('keyVault', @{ 'id' = $keyVault.ResourceId })


            # Copy certificate file
            $BackendCertFile = Resolve-Path "$DomainPath/domain-backends/$($Backend.certFileName).$($CdfConfig.Application.Env.definitionId)"
            if (Test-Path $BackendCertFile) {
                # Load certificate file as base64 string parameter
                $base64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($BackendCertFile))
                $BicepParams.parameters.Add('certData', @{ 'value' = "$base64" })
            }
        }

        # Create template parameters json file
        $BicepParams | ConvertTo-Json -Depth 5 | Set-Content -Path "$BuildPath/backend.$($Backend.type).$($Backend.title).params.json"

        # Copy bicep template with type name
        Copy-Item -Force -Path "$SharedPath/resources/backend.$($Backend.type).bicep" -Destination "$BuildPath/backend.$($Backend.type).$($Backend.title).bicep" | Out-Null
    }
}

# Resource id of the application Key Vault that holds the backend secrets. The application resource group is
# deployed in the platform subscription (Deploy-CdfTemplateApplication and the APIM deployments both use it), which
# is also where the certificate branch looks the vault up. Throws, naming each missing value, rather than writing
# an incomplete id.
Function Get-ApimBackendKeyVaultId {
    [CmdletBinding()]
    [OutputType([string])]
    Param(
        [Parameter(Mandatory = $true)]
        [hashtable] $CdfConfig,
        [Parameter(Mandatory = $true)]
        [string] $BackendTitle
    )
    $values = [ordered]@{
        'Platform.Env.subscriptionId'                    = $CdfConfig.Platform.Env.subscriptionId
        'Application.ResourceNames.appResourceGroupName' = $CdfConfig.Application.ResourceNames.appResourceGroupName
        'Application.ResourceNames.keyVaultName'         = $CdfConfig.Application.ResourceNames.keyVaultName
    }
    $missing = @($values.Keys | Where-Object { [string]::IsNullOrWhiteSpace($values[$_]) })
    if ($missing.Count -gt 0) {
        throw "CDF: cannot build the Key Vault id for APIM backend '$BackendTitle': the config has no $($missing -join ', ')."
    }
    return '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.KeyVault/vaults/{2}' -f @($values.Values)
}
