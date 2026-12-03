BeforeAll {
    # Dot-source the function under test.
    $testFolder = Split-Path -Parent $PSCommandPath
    $sourceFile = (Split-Path -Leaf $PSCommandPath).Replace('.Tests.', '.')
    . (Join-Path $testFolder $sourceFile)

    # Stubs shadow the Az lookups used by the certificate branch, so the tests need no Azure login.
    function Get-AzureContext { param($SubscriptionId) }
    function Get-AzKeyVault { [CmdletBinding()] param($DefaultProfile, $Name, $ResourceGroupName) }

    $script:expectedVaultId = '/subscriptions/sub-platform/resourceGroups/rg-app/providers/Microsoft.KeyVault/vaults/kv-app'

    function New-BackendTestConfig {
        return @{
            Platform    = @{
                Env           = @{ subscriptionId = 'sub-platform' }
                ResourceNames = @{ platformResourceGroupName = 'rg-platform' }
            }
            Application = @{
                Env           = @{ definitionId = 'axl-dev' }
                ResourceNames = @{ appResourceGroupName = 'rg-app'; keyVaultName = 'kv-app'; apimName = 'apim-test' }
            }
        }
    }

    # Writes one domain-backends/<file>.json per backend, plus the shared backend templates the build copies.
    function New-BackendTestDomain {
        param([hashtable[]]$Backends)
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $backendDir = New-Item -ItemType Directory -Path (Join-Path $root 'domain/domain-backends') -Force
        $resources = New-Item -ItemType Directory -Path (Join-Path $root 'shared/resources') -Force
        foreach ($type in 'simple', 'proxy', 'certificate') {
            Set-Content -Path (Join-Path $resources "backend.$type.bicep") -Value '// stub'
        }
        foreach ($backend in $Backends) {
            $backend | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $backendDir "$($backend.title).json")
        }
        return @{
            DomainPath = Join-Path $root 'domain'
            SharedPath = Join-Path $root 'shared'
            BuildPath  = Join-Path $root 'build'
        }
    }

    function New-TestBackend {
        param([string]$Title, [string]$Type)
        return @{
            type                     = $Type
            title                    = $Title
            description              = "Backend of type $Type"
            url                      = 'https://example.invalid/'
            protocol                 = 'http'
            validateCertificateChain = $true
            validateCertificateName  = $true
        }
    }

    function Invoke-BackendBuild {
        param([hashtable]$Paths, [hashtable]$Config = (New-BackendTestConfig))
        $Config | Build-ApimDomainBackendTemplates -DomainName 'testdom' -DomainPath $Paths.DomainPath `
            -SharedPath $Paths.SharedPath -BuildPath $Paths.BuildPath
    }

    function Read-BuiltParams {
        param([hashtable]$Paths, [string]$Type, [string]$Title)
        Get-Content -Raw -Path (Join-Path $Paths.BuildPath "backend.$Type.$Title.params.json")
    }
}

Describe 'Build-ApimDomainBackendTemplates' {

    BeforeEach {
        Mock Write-Host { }
        Mock Get-AzureContext { @{ Subscription = @{ Id = 'sub-platform' } } }
        Mock Get-AzKeyVault { [pscustomobject]@{ ResourceId = '/looked/up/vault/id' } }
    }

    Context 'backend of type proxy' {

        It 'writes the application Key Vault id into all three references, without an Azure lookup' {
            $paths = New-BackendTestDomain -Backends @(New-TestBackend -Title 'testdom-proxy' -Type 'proxy')

            Invoke-BackendBuild -Paths $paths

            $raw = Read-BuiltParams -Paths $paths -Type 'proxy' -Title 'testdom-proxy'
            $raw | Should -Not -Match '#\{'
            $params = ($raw | ConvertFrom-Json -AsHashtable).parameters
            foreach ($setting in 'ProxyUrl', 'ProxyUserName', 'ProxyPassword') {
                $name = $setting.Substring(0, 1).ToLower() + $setting.Substring(1)
                $params[$name].reference.keyVault.id | Should -BeExactly $script:expectedVaultId
                $params[$name].reference.secretName | Should -BeExactly "APIM-Backend-testdom-proxy-$setting"
            }
            Should -Invoke Get-AzKeyVault -Times 0 -Exactly
        }

        It 'throws, naming <Missing>, when it is not in the config' -ForEach @(
            @{ Missing = 'Platform.Env.subscriptionId'; Clear = { param($c) $c.Platform.Env.subscriptionId = '' } }
            @{ Missing = 'Application.ResourceNames.appResourceGroupName'; Clear = { param($c) $c.Application.ResourceNames.Remove('appResourceGroupName') } }
            @{ Missing = 'Application.ResourceNames.keyVaultName'; Clear = { param($c) $c.Application.ResourceNames.keyVaultName = $null } }
        ) {
            $paths = New-BackendTestDomain -Backends @(New-TestBackend -Title 'testdom-proxy' -Type 'proxy')
            $config = New-BackendTestConfig
            & $Clear $config

            { Invoke-BackendBuild -Paths $paths -Config $config } | Should -Throw "*testdom-proxy*$Missing*"

            Join-Path $paths.BuildPath 'backend.proxy.testdom-proxy.params.json' | Should -Not -Exist
        }
    }

    Context 'other backend types (unchanged)' {

        It 'builds a simple backend without Key Vault references' {
            $paths = New-BackendTestDomain -Backends @(New-TestBackend -Title 'testdom-simple' -Type 'simple')

            Invoke-BackendBuild -Paths $paths

            $params = (Read-BuiltParams -Paths $paths -Type 'simple' -Title 'testdom-simple' | ConvertFrom-Json -AsHashtable).parameters
            $params.backendUrl.value | Should -BeExactly 'https://example.invalid/'
            $params.Keys | Should -Not -Contain 'proxyUrl'
            $params.Keys | Should -Not -Contain 'certPassword'
            Join-Path $paths.BuildPath 'backend.simple.testdom-simple.bicep' | Should -Exist
        }

        It 'still looks the vault up for a certificate backend' {
            $backend = New-TestBackend -Title 'testdom-cert' -Type 'certificate'
            $backend.certPwdSecretName = 'testdom-cert-password'
            $backend.certFileName = 'testdom-cert.pfx'
            $paths = New-BackendTestDomain -Backends @($backend)
            Set-Content -Path (Join-Path $paths.DomainPath 'domain-backends/testdom-cert.pfx.axl-dev') -Value 'cert-bytes'

            Invoke-BackendBuild -Paths $paths

            $params = (Read-BuiltParams -Paths $paths -Type 'certificate' -Title 'testdom-cert' | ConvertFrom-Json -AsHashtable).parameters
            $params.certPassword.reference.keyVault.id | Should -BeExactly '/looked/up/vault/id'
            $params.certPassword.reference.secretName | Should -BeExactly 'testdom-cert-password'
            $params.certData.value | Should -Not -BeNullOrEmpty
            Should -Invoke Get-AzKeyVault -Times 1 -Exactly -ParameterFilter { $Name -eq 'kv-app' -and $ResourceGroupName -eq 'rg-app' }
        }
    }

    Context 'title check' {

        It 'throws, even with -ErrorAction SilentlyContinue, when a title does not start with the domain name' {
            $paths = New-BackendTestDomain -Backends @(New-TestBackend -Title 'otherdom-proxy' -Type 'simple')

            {
                New-BackendTestConfig | Build-ApimDomainBackendTemplates -DomainName 'testdom' -DomainPath $paths.DomainPath `
                    -SharedPath $paths.SharedPath -BuildPath $paths.BuildPath -ErrorAction SilentlyContinue
            } | Should -Throw "Domain backends must have titles starting with domain name.*otherdom-proxy*testdom-*"
        }
    }
}
