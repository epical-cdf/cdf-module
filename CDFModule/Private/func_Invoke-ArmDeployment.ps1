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
    2. If New-Az*Deployment still answers DeploymentActive (another deploy started in between, or several
       waiters raced when the holder finished), waits at least one interval and retries. Retries are bounded
       only by the wait budget, so losing a race never ends the wait early.
    3. Tags the deployment with BuildRepo, BuildRun and BuildBranch, so a run that waits for it can log which
       run holds the name.

    It never cancels or deletes the active deployment.

    Why wait instead of unique names or cancelling: see the change request "wait for an active ARM deployment
    instead of failing with DeploymentActive" (2026-11-28). Unique names allow concurrent writes to the same
    resources (last write wins) and break one-entry-per-scope history; cancelling can leave resources
    half-updated.

    Settings (environment, optional, explicit defaults; a value that is not a whole number throws):
      CDF_DEPLOYMENT_WAIT_TIMEOUT   Seconds to wait in total, default 1800. 0 turns waiting off: no pre-check,
                                    no retry, no deployment tags.
      CDF_DEPLOYMENT_WAIT_INTERVAL  Polling interval in seconds, default 20, minimum 1.

    The waited time is the sum of the polling sleeps, not wall-clock time.

    Errors: New-Az*Deployment runs with its errors collected (-ErrorVariable) rather than streamed. The helper
    then re-emits every error it did not handle through $PSCmdlet.WriteError and returns the deployment
    object, if any. So the caller's -ErrorAction, $? and $result behave as they did for the direct call,
    including a Failed deployment object returned alongside its errors. Errors the helper handled (a
    "not found" from the pre-check, a DeploymentActive that was retried) are removed from $Error, so callers
    that print $Error on failure do not show them as causes. A wait timeout always throws.

    .PARAMETER Scope
    'ResourceGroup' (New-AzResourceGroupDeployment) or 'Subscription' (New-AzDeployment; New-AzSubscriptionDeployment is its alias).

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

    if (-not $Deployment.Name) { throw "Invoke-ArmDeployment: the Deployment parameters must contain 'Name'." }
    if ($Scope -eq 'ResourceGroup' -and -not $Deployment.ResourceGroupName) {
        throw "Invoke-ArmDeployment: the Deployment parameters must contain 'ResourceGroupName' for the ResourceGroup scope."
    }
    if ($Deployment.ContainsKey('ErrorAction')) {
        throw "Invoke-ArmDeployment: pass -ErrorAction to Invoke-ArmDeployment, not in the Deployment parameters."
    }

    $timeout = Get-DeploymentWaitSetting -Name 'CDF_DEPLOYMENT_WAIT_TIMEOUT' -Default 1800 -Minimum 0
    $interval = Get-DeploymentWaitSetting -Name 'CDF_DEPLOYMENT_WAIT_INTERVAL' -Default 20 -Minimum 1
    $waitEnabled = $timeout -gt 0

    $params = $Deployment.Clone()
    if ($waitEnabled) {
        $tags = @{
            BuildRepo   = $env:GITHUB_REPOSITORY ?? $env:BUILD_REPOSITORY_NAME ?? 'local'
            BuildRun    = $env:GITHUB_RUN_ID ?? $env:BUILD_BUILDNUMBER ?? 'local'
            BuildBranch = $env:GITHUB_REF_NAME ?? $env:BUILD_SOURCEBRANCH ?? 'local'
        }
        if ($params.Tag) { foreach ($key in $params.Tag.Keys) { $tags[$key] = $params.Tag[$key] } }
        $params.Tag = $tags
    }

    $waited = 0
    $retrying = $false
    while ($true) {
        if ($waitEnabled) {
            # After a DeploymentActive refusal, sleep at least once even if the read shows nothing active, so
            # retries cannot spin; the timeout in Wait-ArmDeploymentInactive bounds the retries.
            $waited = Wait-ArmDeploymentInactive -Scope $Scope -Deployment $params -Timeout $timeout `
                -Interval $interval -Waited $waited -WaitAtLeastOnce:$retrying
        }

        $deployErrors = @()
        $result = $null
        try {
            $result = if ($Scope -eq 'ResourceGroup') {
                New-AzResourceGroupDeployment @params -ErrorAction SilentlyContinue -ErrorVariable deployErrors
            }
            else {
                New-AzDeployment @params -ErrorAction SilentlyContinue -ErrorVariable deployErrors
            }
        }
        catch {
            # A terminating error (e.g. parameter binding, or an Az cmdlet that throws) is collected the same way.
            # -ErrorVariable then also holds the bare exception, which duplicates $_; keep only ErrorRecords.
            $deployErrors = @($deployErrors | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) + $_
        }

        $activeRefusal = @($deployErrors | Where-Object { Test-DeploymentActiveError $_ })
        if ($waitEnabled -and $activeRefusal.Count -gt 0 -and $null -eq $result) {
            foreach ($err in $deployErrors) { $Error.Remove($err) }
            Write-Host "CDF: deployment '$($params.Name)' was refused with DeploymentActive (another run holds the name); waiting and retrying."
            $retrying = $true
            continue
        }

        # Re-emit through this function, so the caller's -ErrorAction applies and $? is False after an error.
        foreach ($err in $deployErrors) { $PSCmdlet.WriteError($err) }
        return $result
    }
}

Function Test-DeploymentActiveError {
    [CmdletBinding()]
    [OutputType([bool])]
    Param(
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )
    return "$($ErrorRecord.Exception.Message) $($ErrorRecord.ErrorDetails.Message)" -match '\bDeploymentActive\b'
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
        $readErrors = @()
        try {
            $active = if ($Scope -eq 'ResourceGroup') {
                Get-AzResourceGroupDeployment @get -ErrorAction SilentlyContinue -ErrorVariable readErrors
            }
            else {
                Get-AzDeployment @get -ErrorAction SilentlyContinue -ErrorVariable readErrors
            }
        }
        catch {
            $readErrors = @($readErrors | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) + $_
        }
        if ($readErrors.Count -gt 0) {
            # Not found is the normal first-deploy case. Any other read failure: go on and let the deployment
            # report its own error, rather than block on a state we cannot see. Either way the record is
            # handled here, so keep it out of $Error.
            foreach ($err in $readErrors) { $Error.Remove($err) }
            Write-Verbose "CDF: no readable deployment '$name' in $scopeText ($($readErrors[0].Exception.Message))."
        }

        $state = $active.ProvisioningState
        $busy = $null -ne $active -and $state -notin @('Succeeded', 'Failed', 'Canceled')
        if (-not $busy -and -not $mustWait) { return $Waited }

        if ($Waited -ge $Timeout) {
            $what = $busy ? "active deployment '$name' in $scopeText (state '$state')" : "deployment '$name' in $scopeText to stop being refused with DeploymentActive"
            throw "CDF: timed out after $Waited s waiting for $what. Any active deployment was left running. Retry later, or raise CDF_DEPLOYMENT_WAIT_TIMEOUT (now $Timeout s)."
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
