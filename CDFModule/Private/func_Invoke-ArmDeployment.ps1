Function Invoke-ArmDeployment {
    <#
    .SYNOPSIS
    Starts a fixed-name ARM deployment, waiting for an active deployment with the same name first.

    .DESCRIPTION
    CDF gives every ARM deployment a fixed name per scope (e.g. 'service-<platformEnvKey>-<applicationEnvKey>-
    <domain>-<service>-<region>'), so the deployment history has one entry per scope. ARM refuses to save a
    deployment whose name matches one that is still running in the same scope (error code DeploymentActive).
    Two overlapping deploys of the same scope (two CI runs, CI and a local deploy.ps1, or two API services
    sharing the domain-level APIM deployment names) would then fail even though the second one would succeed
    a few minutes later.

    This helper:
    1. Before deploying, reads the deployment with that name and waits while its ProvisioningState is not
       terminal (Succeeded, Failed, Canceled), logging what it waits for.
    2. If New-Az*Deployment still answers DeploymentActive (another deploy started in between), waits again
       and retries, up to a small fixed number of attempts.
    3. Tags the deployment with BuildRepo, BuildRun and BuildBranch, so a run that waits for it can log which
       run holds the name.

    It never cancels or deletes the active deployment. Waiting is bounded by one budget across all attempts.

    Why wait instead of unique names or cancelling: see the change request "wait for an active ARM deployment
    instead of failing with DeploymentActive" (2026-11-28). Unique names allow concurrent writes to the same
    resources (last write wins) and break one-entry-per-scope history; cancelling can leave resources
    half-updated.

    Settings (environment, optional, explicit defaults; a value that is not a whole number throws):
      CDF_DEPLOYMENT_WAIT_TIMEOUT   Seconds to wait in total, default 1800. 0 turns waiting off: the deployment
                                    is started exactly as before (no pre-check, no retry, no deployment tags).
      CDF_DEPLOYMENT_WAIT_INTERVAL  Polling interval in seconds, default 20, minimum 1.

    The waited time is the sum of the polling sleeps, not wall-clock time.

    Errors: anything other than DeploymentActive is passed on as a non-terminating error, so the caller's
    -ErrorAction decides as it did for the direct New-Az*Deployment call. A wait timeout always throws.

    .PARAMETER Scope
    'ResourceGroup' (New-AzResourceGroupDeployment) or 'Subscription' (New-AzSubscriptionDeployment).

    .PARAMETER Deployment
    The parameters for New-Az*Deployment, splatted as given. Must contain Name, and ResourceGroupName for
    the ResourceGroup scope. DefaultProfile, if present, is also used to read the active deployment.
    A Tag entry is merged with the build tags (the caller's values win). Do not include ErrorAction; pass
    -ErrorAction to this helper instead.

    .EXAMPLE
    $result = Invoke-ArmDeployment -Scope ResourceGroup -ErrorAction Continue -Deployment @{
        DefaultProfile          = $azCtx
        Name                    = $deploymentName
        ResourceGroupName       = $rgName
        TemplateFile            = $templateFile
        TemplateParameterObject = $templateParams
        WarningAction           = 'SilentlyContinue'
    }
    #>
    [CmdletBinding()]
    Param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('ResourceGroup', 'Subscription')]
        [string]$Scope,
        [Parameter(Mandatory = $true)]
        [hashtable]$Deployment
    )

    # DeploymentActive retries after the pre-check. Small and fixed: each retry already waits, and the
    # wait budget (CDF_DEPLOYMENT_WAIT_TIMEOUT) is the real bound.
    $maxAttempts = 4

    if (-not $Deployment.Name) { throw "Invoke-ArmDeployment: the Deployment parameters must contain 'Name'." }
    if ($Scope -eq 'ResourceGroup' -and -not $Deployment.ResourceGroupName) {
        throw "Invoke-ArmDeployment: the Deployment parameters must contain 'ResourceGroupName' for the ResourceGroup scope."
    }
    if ($Deployment.ContainsKey('ErrorAction')) {
        throw "Invoke-ArmDeployment: pass -ErrorAction to Invoke-ArmDeployment, not in the Deployment parameters."
    }

    $timeout = Get-DeploymentWaitSetting -Name 'CDF_DEPLOYMENT_WAIT_TIMEOUT' -Default 1800 -Minimum 0
    $interval = Get-DeploymentWaitSetting -Name 'CDF_DEPLOYMENT_WAIT_INTERVAL' -Default 20 -Minimum 1

    $params = $Deployment.Clone()

    if ($timeout -eq 0) {
        # Waiting off: exactly the pre-wait behaviour. The caller's -ErrorAction applies via the preference.
        if ($Scope -eq 'ResourceGroup') { return New-AzResourceGroupDeployment @params }
        return New-AzSubscriptionDeployment @params
    }

    $tags = @{
        BuildRepo   = $env:GITHUB_REPOSITORY ?? $env:BUILD_REPOSITORY_NAME ?? 'local'
        BuildRun    = $env:GITHUB_RUN_ID ?? $env:BUILD_BUILDNUMBER ?? 'local'
        BuildBranch = $env:GITHUB_REF_NAME ?? $env:BUILD_SOURCEBRANCH ?? 'local'
    }
    if ($params.Tag) { foreach ($key in $params.Tag.Keys) { $tags[$key] = $params.Tag[$key] } }
    $params.Tag = $tags

    $waited = 0
    $attempt = 0
    while ($true) {
        $attempt++
        # After a DeploymentActive refusal, sleep at least once even if the read shows nothing active yet,
        # so retries cannot spin without waiting.
        $waited = Wait-ArmDeploymentInactive -Scope $Scope -Deployment $params -Timeout $timeout `
            -Interval $interval -Waited $waited -WaitAtLeastOnce:($attempt -gt 1)
        try {
            if ($Scope -eq 'ResourceGroup') { return New-AzResourceGroupDeployment @params -ErrorAction Stop }
            return New-AzSubscriptionDeployment @params -ErrorAction Stop
        }
        catch {
            $isActive = "$($_.Exception.Message) $($_.ErrorDetails.Message)" -match '\bDeploymentActive\b'
            if ($isActive -and $attempt -lt $maxAttempts) {
                Write-Host "CDF: deployment '$($params.Name)' was started by another run before this one could start (DeploymentActive); waiting and retrying (attempt $($attempt + 1) of $maxAttempts)."
                continue
            }
            if ($isActive) {
                Write-Host "CDF: deployment '$($params.Name)' still refused with DeploymentActive after $maxAttempts attempts."
            }
            # Non-terminating, so the caller's -ErrorAction decides (as with the direct New-Az*Deployment call).
            $PSCmdlet.WriteError($_)
            return
        }
    }
}

# Waits while a deployment with the same name is active in the scope. Returns the total seconds waited.
# Throws when the wait budget is spent; never touches the active deployment.
Function Wait-ArmDeploymentInactive {
    [CmdletBinding()]
    Param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('ResourceGroup', 'Subscription')]
        [string]$Scope,
        [Parameter(Mandatory = $true)]
        [hashtable]$Deployment,
        [Parameter(Mandatory = $true)]
        [int]$Timeout,
        [Parameter(Mandatory = $true)]
        [int]$Interval,
        [Parameter(Mandatory = $true)]
        [int]$Waited,
        [Parameter(Mandatory = $false)]
        [switch]$WaitAtLeastOnce
    )

    $name = $Deployment.Name
    $scopeText = $Scope -eq 'ResourceGroup' ? "resource group '$($Deployment.ResourceGroupName)'" : 'subscription scope'
    $get = @{ Name = $name }
    if ($Deployment.DefaultProfile) { $get.DefaultProfile = $Deployment.DefaultProfile }
    if ($Scope -eq 'ResourceGroup') { $get.ResourceGroupName = $Deployment.ResourceGroupName }

    $mustWait = $WaitAtLeastOnce.IsPresent
    while ($true) {
        $active = $null
        try {
            $active = if ($Scope -eq 'ResourceGroup') { Get-AzResourceGroupDeployment @get -ErrorAction Stop }
            else { Get-AzSubscriptionDeployment @get -ErrorAction Stop }
        }
        catch {
            # Not found is the normal first-deploy case. Any other read failure: start the deployment and let
            # it report its own error, rather than blocking on a state we cannot see.
            Write-Verbose "CDF: no readable deployment '$name' in $scopeText ($($_.Exception.Message))."
        }

        $state = $active.ProvisioningState
        $busy = $null -ne $active -and $state -notin @('Succeeded', 'Failed', 'Canceled')
        if (-not $busy -and -not $mustWait) { return $Waited }

        if ($Waited -ge $Timeout) {
            throw "CDF: timed out after $Waited s waiting for active deployment '$name' in $scopeText (state '$state'). The active deployment was left running. Retry later, or raise CDF_DEPLOYMENT_WAIT_TIMEOUT (now $Timeout s)."
        }

        if ($busy) {
            $details = @("state '$state'")
            if ($active.Timestamp) { $details += "last updated $($active.Timestamp.ToString('u'))" }
            if ($active.CorrelationId) { $details += "correlation ID $($active.CorrelationId)" }
            foreach ($tag in 'BuildRepo', 'BuildRun', 'BuildBranch') {
                if ($active.Tags -and $active.Tags[$tag]) { $details += "$tag=$($active.Tags[$tag])" }
            }
            Write-Host "CDF: waiting for active deployment '$name' in $scopeText ($($details -join ', ')); waited $Waited s of $Timeout s."
        }

        $sleep = [Math]::Min($Interval, $Timeout - $Waited)
        Start-Sleep -Seconds $sleep
        $Waited += $sleep
        $mustWait = $false
    }
}

# Reads an optional whole-number setting from the environment. Unset or empty: the documented default.
# Anything else that is not a whole number >= Minimum throws, so a typo cannot silently become the default.
Function Get-DeploymentWaitSetting {
    [CmdletBinding()]
    Param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [int]$Default,
        [Parameter(Mandatory = $true)]
        [int]$Minimum
    )

    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $value = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$value) -or $value -lt $Minimum) {
        throw "CDF: $Name must be a whole number of seconds >= $Minimum, got '$raw'."
    }
    return $value
}
