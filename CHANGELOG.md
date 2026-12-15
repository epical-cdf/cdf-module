# Changelog

All notable changes to the **CDFModule** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `Deploy-Cdf*` commands wait for an active ARM deployment with the same name instead of failing with `DeploymentActive`: they check before deploying, retry if ARM still refuses (bounded by the time budget, not an attempt count), log which run holds the deployment, and never cancel it. Errors other than `DeploymentActive` reach the caller as before, including `$?` and a `Failed` deployment object. Bounded by `CDF_DEPLOYMENT_WAIT_TIMEOUT` (seconds, default 1800, `0` = off) and `CDF_DEPLOYMENT_WAIT_INTERVAL` (default 20). Deployments are tagged `BuildRepo`/`BuildRun`/`BuildBranch` so a waiting run can name the holder. See docs/infrastructure-development.md, "Concurrent deployments"
- `Remove-CdfRoleAssignments`: CdfConfig-driven, scope-targeted removal of CDF-managed role assignments (Platform/Application/Domain/Service; KeyVault or ResourceGroup resources), the durable remedy when a role-assignment `guid()` seed changes between deploys and orphaned assignments collide on the (principal, role, scope) triple; `-IncludeOrphans` scopes the old deleted-principal sweep, `-RemoveAll` is a hard reset; `SupportsShouldProcess`/`ConfirmImpact=High`
- Package deploy-from-cache: `Install-CdfPackage` materialises a classic-layout deploy view so `Deploy-CdfTemplate*` deploys from the cache; `settings` is the canonical config-package manifest key (`configs` accepted as a back-compat alias); the resolved registry source is logged (PR #79)
- `Write-Verbose` notice when a `CDF_SERVICE_*` env-var override is in effect (PR #77)
- `docs/template-scopes.md`: the four-scope model (Platform/Application/Domain/Service) for CDF templates (PR #82)
- CI lint gate for correctness rules across the whole module (assignment in a condition, `>` as comparison, assignment to automatic variables), alongside the diff-aware gate
- Template-bundled pre-/post-deploy hook scripts for all `Deploy-CdfTemplate*` scopes (Platform/Application/Domain/Service), as `hooks/{pre,post}-deploy.ps1` (#72)
- CDF package registry and dependency management (PR #52)
- Allow partial service configuration without requiring all parameters (PR #50)
- `-UseEnv` switch for container local-development connection settings (PR #65)
- `-UseCS` flag for `Export-CdfDotEnv` service config settings (PR #63)
- `New-Config*` parameters are now optional with `CDF_*` env-var defaults, plus a `-Force` switch (PR #71)
- Pester test harness with co-located unit tests; `test-cdfmodule` CI workflow runs PSScriptAnalyzer (diff-aware) and Pester on pull requests (PR #67, #71)
- Unit tests for `CdfRegistry`, `GeneratePassword`, and the config/token/dotenv functions (PR #67, #71)
- Pre-commit hook that auto-formats staged PowerShell with PSScriptAnalyzer, plus `tools/Install-GitHooks.ps1` to install it (PR #67)
- CDF documentation and samples; contribution guide and Copilot instructions (PR #54, #56)
- Public license (PR #22)

### Changed

- `Deploy-CdfPostgresConfig` works with `Az.PostgreSqlFlexibleServer`, the module that takes over the flexible-server cmdlets from the retiring `Az.PostgreSql`; either module is accepted, and a missing one fails fast with an install hint before any change (#74)
- Test suite migrated from the deprecated Pester v4 `Assert-MockCalled` to `Should -Invoke`; CI now runs on Pester 6 (the unbounded 5.x install began pulling Pester 6.0.0, which removed `Assert-MockCalled`)
- `Select-AzSubscription` replaced with the supported `Set-AzContext`, for Az PowerShell 16.0 (PR #75)
- Module loader and release packaging now exclude `*.Tests.ps1`, so co-located tests are neither imported at runtime nor published to the gallery (PR #67)
- `Get-Config` resolves its config schema via `$PSScriptRoot` (works under module import and dot-source) and no longer hard-fails when the module is not formally loaded (PR #71)

### Removed

- `Remove-OrphanRoleAssignments` — removed (hardcoded tenant-specific values, not reusable); use the scope-targeted `Remove-CdfRoleAssignments -IncludeOrphans` instead.
- `Invoke-ApimUnitTest` — removed (a port of a pre-module test script that never ran as a module cmdlet: it resolved fixtures relative to the module, dot-sourced a script that does not exist, and called the build cmdlets with parameters they do not have). To test APIM builds, call the `Build-CdfApim*` cmdlets from Pester with a stub configuration

### Fixed

- `CDF_BUILD_COMMIT`, `CDF_BUILD_BRANCH` and `CDF_BUILD_REPOSITORY` describe the solution's source: outside CI, `Get-CdfServiceConfigSettings` reads git in `-InputPath` (the service folder) instead of the infrastructure templates, so a local deploy no longer reports the template repository. A git lookup that gives nothing (not a repository, detached HEAD) falls back to `local` instead of failing the deployment. Resource `Build*` tags are unchanged; they describe the infrastructure release
- Deployment results are now actually checked: `if ($result.ProvisioningState = 'Succeeded')` assigned instead of compared, so failed deployments took the success path in `Deploy-TemplateService`, `Deploy-StorageAccountConfig`, `Deploy-ServiceBusConfig` and `Deploy-ManagedApiConnection`
- The post-deploy polling loops in `Deploy-Template*` and `Deploy-ManagedApiConnection` treat `Canceled` as final; a cancelled deployment made them poll forever
- `Deploy-TemplateService` and `Deploy-ManagedApiConnection` poll and list failed operations at resource-group scope (`Get-AzResourceGroupDeployment`, `Get-AzResourceGroupDeploymentOperation`); they queried subscription scope for a resource-group deployment
- Registry endpoint routing: a literal `-Registry` endpoint is now typed by host (`Get-CdfRegistryConfigFromEndpoint`) — `ghcr.io` / `*.pkg.github.com` → `oci`, `*.azurecr.io` (and anything else, for back-compat) → `acr`. Previously any dotted endpoint was assumed ACR, so `Install-CdfPackage`/`Publish-Cdf*` against `ghcr.io/...` tried an Azure token (`Get-AzAccessToken`) and failed. Applies to `Publish-CdfTemplate`, `Publish-CdfConfig`, `Install-CdfPackage`
- Service name precedence restored to explicit `-ServiceName` > `$env:CDF_SERVICE_NAME` > cdf-config `ServiceDefaults` — a `BoundParameters` check was discarding the env override (PR #77, completes #76)
- `Deploy-CdfPostgresConfig` opens and closes the PostgreSQL firewall in the platform subscription; it used the session's current subscription, which `Get-CdfConfig` had switched to the config store's, so the rule was not created and `psql` failed unless the IP was already allowed
- `Deploy-CdfPostgresConfig` removes the build-agent firewall rule even when a `psql` or Key Vault step fails; it was left behind, keeping that IP allowed on the server
- `Get-AzAccessToken` SecureString token handled for Az 14.0+/16.0: bearer-header and registry-login sites convert via a version-tolerant helper (was emitting `System.Security.SecureString`) (PR #75, #74)
- Module installs without `-AcceptLicense`: `RequireLicenseAcceptance` disabled (the Apache-2.0 license added in #22 is informational, not an acceptance gate)
- APIM backends of type `proxy` can be deployed: `Build-CdfApimDomainBackendTemplates` wrote the placeholder `#{{apim-keyvault-id}}` as the Key Vault id of the proxy URL, user name and password references, which nothing replaced, so ARM rejected the deployment. It now writes the application Key Vault's resource id, built from the config without an Azure call, and fails naming any missing config value
- `Build-CdfApimDomainBackendTemplates`, `Build-CdfApimDomainProductTemplates` and `Build-CdfApimDomainNamedValuesTemplate` throw on a name that does not start with the domain name; they wrote a non-terminating error and returned `1`, skipping the remaining entries while a direct caller went on to deploy
- Application config tokens now read from the Application layer instead of Platform (PR #48); `Application.Config.ApplicationId` is emitted correctly instead of an empty `PlatformId` (PR #71, completes #47)
- Resolve Postgres connection secrets from Key Vault at deploy time (PR #62)
- Grant schema permissions on Postgres domain database creation (PR #61)
- Guard dummy secret fallback to the development environment only (PR #60)
- Container apps env vars with both SecretRef and Value properties (PR #46, 2025-11-07)

## [1.2.0] - 2025-10-06

> Tags: v1.2.13-pre through v1.2.19-pre span the changes below.

### Added

- Feature service config file – load service configuration from file (PR #45)
- Service config from file and params (PR #43)
- Functions for creating and updating function app service (PR #44)
- Save filtered config – fetch based on key wildcard (PR #42)
- Generalize API template build (PR #40)
- Option to export ARM params file (PR #39)
- Environment configuration in external config store (PR #32)
- Changes for creating schema for postgres service (PR #34)
- Postgres port property (PR #33)

### Fixed

- Assignment from wrong variable in solution deployer (PR #41)
- Key Vault identifier naming convention in cdf-secrets (PR #37)
- Bugfix cdf config service and connections – missing azure context, missing ServiceSrcPath (PR #38)
- Bugfix for Import-CdfApimPortalConfig (PR #36)

## [1.1.2] - 2025-06-02

> Tags: v1.2.5-pre through v1.2.10-pre span the changes below.

### Added

- Function app refactoring for node and .NET deployment (PR #31)
- Feature env config 1.2 (PR #30)
- Functionality for enabling Postgres Server at Platform and Domain Level (PR #29)
- Update containerapps config on deploy (PR #28)
- Update containerapp configuration and deployment command (PR #27)
- Config alignment and fixes – cert generation, containerapp- prefix (PR #26)
- Improved service configuration – service config object replaces params (PR #25)
- Update GitHub matrix deployer properties (PR #24)
- Fetch domain config from file (PR #21)
- Refactor azure context command – telemetry opt-out (PR #20)

### Fixed

- Error when no domain config (PR #23)
- Bug fix for service env vars override from app.settings.json (PR #19)
- Bugfix api overwrite secret (PR #18)
- Bug fix Deploy-Service (PR #17)
- Upgrade workflow artifact action (v1.2.4-pre)

## [1.1.0] - 2024-12-16

> Tags: v1.1.78-pre through v1.1.86-pre span the pre-release development.

### Added

- Service configuration feature (PR #16)
- Zip include hidden files support (PR #14, #15)
- Functions-Service config related changes (PR #12)
- Functions for importing GitHub secrets into Key Vault (PR #3)
- Update container environment properties for build context (PR #1)

### Fixed

- Bugfix APIM removal (PR #10)
- Add missing applicationId for applicationKey (PR #9)
- Bugfix keyvault secrets (PR #5, #6)
- Bugfix: external settings for containers (PR #4)
- Remove default prerelease tag from module definition
- Ensure releases don't have pre-release string
- Force push of release over pre-release

### Changed

- Function app settings – commented out deployment package related settings (PR #13)
- Use PSScriptAnalyzer for code quality
- Update release workflows to publish module

## [1.0.0] - 2024-08-14

### Added

- Initial import of CDFModule version 1.1.78-pre from internal development.
- PowerShell module for Epical Cloud Deployment Framework.
- Support for Azure Container Apps, Function Apps, Logic Apps, APIM, and Service Bus deployments.
- Configuration management for platform, application, domain, and service layers.
- GitHub Actions workflow integration.
