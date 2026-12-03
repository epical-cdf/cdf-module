BeforeAll {
    # Dot-source the function under test.
    $testFolder = Split-Path -Parent $PSCommandPath
    $sourceFile = (Split-Path -Leaf $PSCommandPath).Replace('.Tests.', '.')
    . (Join-Path $testFolder $sourceFile)
}

Describe 'Build-ApimDomainProductTemplates' {

    BeforeEach {
        Mock Write-Host { }
    }

    It 'throws, even with -ErrorAction SilentlyContinue, when a product name does not start with the domain name' {
        $productDir = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'domain/domain-products') -Force
        @{ name = 'otherdom-product'; type = 'simple' } | ConvertTo-Json | Set-Content -Path (Join-Path $productDir 'otherdom-product.json')
        $config = @{ Application = @{ ResourceNames = @{ apimName = 'apim-test' } } }

        {
            $config | Build-ApimDomainProductTemplates -DomainName 'testdom' -DomainPath (Join-Path $TestDrive 'domain') `
                -SharedPath (Join-Path $TestDrive 'shared') -BuildPath (Join-Path $TestDrive 'build') -ErrorAction SilentlyContinue
        } | Should -Throw "Domain products must have name starting with domain name.*otherdom-product*testdom-*"
    }
}
