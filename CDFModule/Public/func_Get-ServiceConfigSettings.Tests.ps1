BeforeAll {
    # Dot-source the function under test.
    $testFolder = Split-Path -Parent $PSCommandPath
    $sourceFile = (Split-Path -Leaf $PSCommandPath).Replace('.Tests.', '.')
    . (Join-Path $testFolder $sourceFile)

    # Stubs for the module functions the settings build calls; the tests cover only the CDF_BUILD_* values.
    function Get-TokenValues { [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)] $CdfConfig) process { @{} } }
    function Update-ConfigToken {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline = $true)] [string] $InputString, $Tokens, [switch] $NoWarning)
        process { $InputString }
    }

    # CI sets GITHUB_* (and Azure Pipelines BUILD_*); every test controls them, and they are restored afterwards.
    $script:buildVars = @(
        'GITHUB_SHA', 'GITHUB_RUN_ID', 'GITHUB_REF_NAME', 'GITHUB_REPOSITORY', 'GITHUB_WORKFLOW_REF',
        'BUILD_SOURCEVERSION', 'BUILD_BUILDNUMBER', 'BUILD_SOURCEBRANCH', 'BUILD_REPOSITORY_NAME', 'BUILD_DEFINITIONNAME',
        'CDF_INFRA_TEMPLATES_PATH'
    )
    $script:savedEnv = @{}
    foreach ($var in $script:buildVars) { $script:savedEnv[$var] = [Environment]::GetEnvironmentVariable($var) }

    # Remove-Item, not SetEnvironmentVariable($var, $null): PowerShell passes $null to a .NET string parameter as
    # '', which would leave an empty variable that '??' takes as a value.
    function Clear-BuildVariables {
        foreach ($var in $script:buildVars) { Remove-Item -Path "Env:$var" -ErrorAction SilentlyContinue }
    }

    function New-TestRepository {
        param([string]$Path, [string]$Branch, [string]$Origin)
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
        git -C $Path init -q -b $Branch
        # The message differs per repository: two empty commits with the same author, time and message share a hash.
        git -C $Path -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "test $Origin"
        git -C $Path remote add origin $Origin
        return (git -C $Path rev-parse --short HEAD)
    }

    function New-ServiceFolder {
        param([string]$Path)
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
        '{ "ServiceSettings": {}, "ExternalSettings": {}, "Connections": [] }' | Set-Content -Path (Join-Path $Path 'cdf-config.json')
        return $Path
    }

    function Get-TestSettings {
        param([string]$InputPath)
        $config = @{
            Application = @{ Env = @{ purpose = 'development' } }
            Domain      = @{ Config = @{ domainName = 'testdom' } }
            Service     = @{ Config = @{ serviceName = 'svc' } }
        }
        return $config | Get-ServiceConfigSettings -InputPath $InputPath -UpdateSettings ([ordered]@{})
    }
}

AfterAll {
    Clear-BuildVariables
    foreach ($var in $script:savedEnv.Keys) {
        if ($null -ne $script:savedEnv[$var]) { Set-Item -Path "Env:$var" -Value $script:savedEnv[$var] }
    }
}

Describe 'Get-ServiceConfigSettings CDF_BUILD_* values' {

    BeforeEach {
        Clear-BuildVariables
        Mock Write-Host { }
    }

    It 'reads git in the service source (-InputPath), not in the templates' {
        $infraCommit = New-TestRepository -Path "$TestDrive/infra" -Branch 'infra-branch' -Origin 'https://example.invalid/org/infra-repo.git'
        $env:CDF_INFRA_TEMPLATES_PATH = "$TestDrive/infra"
        $solutionCommit = New-TestRepository -Path "$TestDrive/solution" -Branch 'feature-x' -Origin 'https://example.invalid/org/solution-repo.git'
        $servicePath = New-ServiceFolder -Path "$TestDrive/solution/cs-service"

        $settings = Get-TestSettings -InputPath $servicePath

        $settings.CDF_BUILD_COMMIT | Should -BeExactly $solutionCommit
        $settings.CDF_BUILD_COMMIT | Should -Not -BeExactly $infraCommit
        $settings.CDF_BUILD_BRANCH | Should -BeExactly 'feature-x'
        $settings.CDF_BUILD_REPOSITORY | Should -BeExactly 'solution-repo.git'
        $settings.CDF_BUILD_RUN | Should -BeExactly 'local'
        $settings.CDF_BUILD_PIPELINE | Should -BeExactly 'local'
    }

    It 'falls back to local, without throwing, when the service source is not in a git repository' {
        $servicePath = New-ServiceFolder -Path (Join-Path ([IO.Path]::GetTempPath()) "cdf-nogit-$([guid]::NewGuid())")
        try {
            $settings = Get-TestSettings -InputPath $servicePath

            $settings.CDF_BUILD_COMMIT | Should -BeExactly 'local'
            $settings.CDF_BUILD_BRANCH | Should -BeExactly 'local'
            $settings.CDF_BUILD_REPOSITORY | Should -BeExactly 'local'
        }
        finally {
            Remove-Item -Recurse -Force $servicePath
        }
    }

    It 'falls back to local for the branch on a detached HEAD' {
        $commit = New-TestRepository -Path "$TestDrive/detached" -Branch 'main' -Origin 'https://example.invalid/org/detached-repo.git'
        git -C "$TestDrive/detached" checkout -q --detach
        $servicePath = New-ServiceFolder -Path "$TestDrive/detached/svc"

        $settings = Get-TestSettings -InputPath $servicePath

        $settings.CDF_BUILD_COMMIT | Should -BeExactly $commit
        $settings.CDF_BUILD_BRANCH | Should -BeExactly 'local'
        $settings.CDF_BUILD_REPOSITORY | Should -BeExactly 'detached-repo.git'
    }

    It 'takes GitHub Actions variables before git' {
        New-TestRepository -Path "$TestDrive/gh" -Branch 'feature-x' -Origin 'https://example.invalid/org/solution-repo.git' | Out-Null
        $servicePath = New-ServiceFolder -Path "$TestDrive/gh/svc"
        $env:GITHUB_SHA = 'abc123full'
        $env:GITHUB_RUN_ID = '987'
        $env:GITHUB_REF_NAME = 'main'
        $env:GITHUB_REPOSITORY = 'org/solution-repo'
        $env:GITHUB_WORKFLOW_REF = 'org/solution-repo/.github/workflows/deploy.yml@refs/heads/main'

        $settings = Get-TestSettings -InputPath $servicePath

        $settings.CDF_BUILD_COMMIT | Should -BeExactly 'abc123full'
        $settings.CDF_BUILD_RUN | Should -BeExactly '987'
        $settings.CDF_BUILD_BRANCH | Should -BeExactly 'main'
        $settings.CDF_BUILD_REPOSITORY | Should -BeExactly 'org/solution-repo'
        $settings.CDF_BUILD_PIPELINE | Should -BeExactly 'org/solution-repo/.github/workflows/deploy.yml@refs/heads/main'
    }

    It 'takes Azure Pipelines variables when GitHub Actions variables are absent' {
        $servicePath = New-ServiceFolder -Path "$TestDrive/ado/svc"
        $env:BUILD_SOURCEVERSION = 'def456full'
        $env:BUILD_BUILDNUMBER = '20261215.1'
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $env:BUILD_REPOSITORY_NAME = 'solution-repo'
        $env:BUILD_DEFINITIONNAME = 'deploy'

        $settings = Get-TestSettings -InputPath $servicePath

        $settings.CDF_BUILD_COMMIT | Should -BeExactly 'def456full'
        $settings.CDF_BUILD_RUN | Should -BeExactly '20261215.1'
        $settings.CDF_BUILD_BRANCH | Should -BeExactly 'refs/heads/main'
        $settings.CDF_BUILD_REPOSITORY | Should -BeExactly 'solution-repo'
        $settings.CDF_BUILD_PIPELINE | Should -BeExactly 'deploy'
    }
}
