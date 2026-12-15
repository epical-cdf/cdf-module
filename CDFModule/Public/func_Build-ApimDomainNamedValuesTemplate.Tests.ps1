BeforeAll {
    # Dot-source the function under test.
    $testFolder = Split-Path -Parent $PSCommandPath
    $sourceFile = (Split-Path -Leaf $PSCommandPath).Replace('.Tests.', '.')
    . (Join-Path $testFolder $sourceFile)

    # Writes the three named-value files, with one wrongly named entry in the given file.
    function New-NamedValuesTestDomain {
        param([string]$BadFile)
        $root = Join-Path $TestDrive ([guid]::NewGuid())
        $dir = New-Item -ItemType Directory -Path (Join-Path $root 'domain/domain-namedvalues') -Force
        foreach ($file in 'constants', 'env-variables', 'env-secrets') {
            $content = $file -eq $BadFile ? '[{ "name": "bad-value", "kvSecretName": "otherdom-bad-value" }]' : '[]'
            Set-Content -Path (Join-Path $dir "$file.json") -Value $content
        }
        return $root
    }
}

Describe 'Build-ApimDomainNamedValuesTemplate' {

    BeforeEach {
        Mock Write-Host { }
    }

    It 'throws, even with -ErrorAction SilentlyContinue, for a <BadFile> secret name that does not start with the domain name' -ForEach @(
        @{ BadFile = 'constants' }
        @{ BadFile = 'env-variables' }
        @{ BadFile = 'env-secrets' }
    ) {
        $root = New-NamedValuesTestDomain -BadFile $BadFile
        $config = @{ Application = @{ ResourceNames = @{ keyVaultName = 'kv-app'; apimName = 'apim-test' }; Config = @{} } }

        {
            $config | Build-ApimDomainNamedValuesTemplate -DomainName 'testdom' -DomainPath (Join-Path $root 'domain') `
                -SharedPath (Join-Path $root 'shared') -BuildPath (Join-Path $root 'build') -ErrorAction SilentlyContinue
        } | Should -Throw "Domain $BadFile must have keyvault secret name*starting with domain name.*otherdom-bad-value*$BadFile.json*testdom-*"
    }
}
