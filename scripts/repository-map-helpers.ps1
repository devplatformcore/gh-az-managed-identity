function Get-RepositoryTargets {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceType,

        [Parameter(Mandatory)]
        [string] $RepositoryMapPath,

        [string] $TargetBranch
    )

    if (-not (Test-Path -LiteralPath $RepositoryMapPath -PathType Leaf)) {
        throw "Repository map '$RepositoryMapPath' does not exist."
    }

    try {
        $repositoryMap = Get-Content -LiteralPath $RepositoryMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Unable to read repository map '$RepositoryMapPath': $($_.Exception.Message)"
    }

    $resources = @($repositoryMap.resources | Where-Object { $_.resourceType -ceq $ResourceType })
    if ($resources.Count -ne 1) {
        throw "Resource type '$ResourceType' must have exactly one entry in '$RepositoryMapPath'."
    }

    if (-not $repositoryMap.centralRepository) {
        throw "Repository map '$RepositoryMapPath' does not define centralRepository."
    }
    if ([string]::IsNullOrWhiteSpace([string]$repositoryMap.branch) -or
        $repositoryMap.branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw "Repository map '$RepositoryMapPath' must define a valid branch."
    }
    $resourceBranch = [string]$resources[0].branch
    if ([string]::IsNullOrWhiteSpace($resourceBranch)) {
        $resourceBranch = [string]$repositoryMap.branch
    }
    if ($resourceBranch -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw "Resource '$ResourceType' in '$RepositoryMapPath' must define a valid branch."
    }
    if (-not [string]::IsNullOrWhiteSpace($TargetBranch)) {
        if ($TargetBranch -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
            throw "Target branch '$TargetBranch' is invalid."
        }
        $resourceBranch = $TargetBranch
    }

    [pscustomobject]@{
        CentralRepository = $repositoryMap.centralRepository
        Resource          = $resources[0]
        Branch            = [string]$repositoryMap.branch
        ResourceBranch    = $resourceBranch
    }
}
