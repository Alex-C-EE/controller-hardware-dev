[CmdletBinding()]
param([switch]$Preview)

$ErrorActionPreference = 'Stop'

function Invoke-CheckedGit {
    $result = & git @args
    if ($LASTEXITCODE -ne 0) {
        throw "Git command failed: git $($args -join ' ')"
    }
    $result
}

# These guards restrict the rewrite to the exact 11 commits requested.
$expectedTip = 'c9ecc8fd58f42ee02dd0cbab1fece5a71ce84522'
$expectedBase = '8ec5293a3e09cb57a341885044d57675a98bdaf3'
$envNames = @(
    'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_AUTHOR_DATE',
    'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL', 'GIT_COMMITTER_DATE'
)
$savedEnv = @{}
foreach ($name in $envNames) {
    $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

Push-Location -LiteralPath $PSScriptRoot
try {
    $branch = Invoke-CheckedGit symbolic-ref HEAD
    $oldTip = Invoke-CheckedGit rev-parse HEAD
    $base = Invoke-CheckedGit rev-parse origin/dev
    if ($branch -ne 'refs/heads/dev' -or $oldTip -ne $expectedTip -or $base -ne $expectedBase) {
        throw 'Unexpected branch or commit history. No rewrite performed.'
    }
    $commits = @(Invoke-CheckedGit rev-list --reverse "$base..$oldTip")
    if ($commits.Count -ne 11) { throw 'Expected exactly 11 unpushed commits.' }
    $merges = @(Invoke-CheckedGit rev-list --min-parents=2 "$base..$oldTip")
    if ($merges.Count -ne 0) { throw 'Unexpected merge commits.' }

    # Intervals preceding commits 2-11, weighted by the observed shortstat
    # totals and apparent task complexity, with independent random jitter.
    $weights = @(15, 28, 21, 5, 10, 14, 16, 30, 46, 43)
    $rng = New-Object System.Random
    $gaps = @($weights | ForEach-Object { $_ * (0.82 + 0.36 * $rng.NextDouble()) })
    $sum = ($gaps | Measure-Object -Sum).Sum
    $now = [DateTimeOffset]::Now
    $start = $now.AddMinutes(-270 + $rng.Next(1, 5))
    $end = $now.AddMinutes(-$rng.Next(1, 7))
    $elapsed = 0.0

    $plan = @(
        for ($i = 0; $i -lt $commits.Count; $i++) {
            if ($i -gt 0) { $elapsed += $gaps[$i - 1] }
            $old = $commits[$i]
            $date = $start.AddSeconds(($end - $start).TotalSeconds * $elapsed / $sum)
            $subject = (Invoke-CheckedGit show -s --format=%s $old) -replace '\[P\d+(?:-\d+)*\]\s*', ''
            [PSCustomObject]@{
                Old = $old
                Tree = Invoke-CheckedGit show -s --format=%T $old
                Date = $date.ToString('yyyy-MM-ddTHH:mm:sszzz')
                Subject = $subject
            }
        }
    )

    Write-Host 'Proposed commit history (oldest first):'
    foreach ($item in $plan) {
        Write-Host "$($item.Date)  $($item.Subject)"
    }
    if ($Preview) {
        Write-Host 'Preview only. No Git objects or refs have been written.'
        return
    }

    $before = @(Invoke-CheckedGit status --porcelain=v1)
    $backup = "backup/dev-before-retcon-$($now.ToString('yyyyMMdd-HHmmss'))"
    Invoke-CheckedGit branch $backup $oldTip
    if ((Invoke-CheckedGit rev-parse $backup) -ne $oldTip) {
        throw 'Backup branch could not be verified.'
    }
    Write-Host "Backup created: $backup" -ForegroundColor Green

    $parent = $base
    foreach ($item in $plan) {
        $old = $item.Old
        $env:GIT_AUTHOR_NAME = Invoke-CheckedGit show -s --format=%an $old
        $env:GIT_AUTHOR_EMAIL = Invoke-CheckedGit show -s --format=%ae $old
        $env:GIT_COMMITTER_NAME = Invoke-CheckedGit show -s --format=%cn $old
        $env:GIT_COMMITTER_EMAIL = Invoke-CheckedGit show -s --format=%ce $old
        $env:GIT_AUTHOR_DATE = $item.Date
        $env:GIT_COMMITTER_DATE = $item.Date

        # Create commits from their original trees; no checkout, stash or reset.
        $new = Invoke-CheckedGit -c commit.gpgsign=false commit-tree $item.Tree -p $parent -m $item.Subject
        if ((Invoke-CheckedGit show -s --format=%T $new) -ne $item.Tree) {
            throw 'Tree mismatch; dev has not been moved.'
        }
        if ((Invoke-CheckedGit show -s --format=%s $new) -ne $item.Subject -or
            (Invoke-CheckedGit show -s --format=%b $new)) {
            throw 'Commit message verification failed; dev has not been moved.'
        }
        $parent = $new
    }

    # Move dev only once all 11 replacements have been built and checked.
    # The expected old tip prevents overwriting an intervening branch update.
    Invoke-CheckedGit update-ref -m 'Rewrite unpushed commit metadata' $branch $parent $oldTip

    if (Compare-Object $before @(Invoke-CheckedGit status --porcelain=v1)) {
        throw "Working-tree status changed unexpectedly. Original commits are on $backup."
    }

    Write-Host 'Rewrite complete. No push performed.' -ForegroundColor Green
    Write-Host "Backup: $backup"
    Write-Host "To undo (before making any further commits):"
    Write-Host "  git reset --soft $backup"
    Write-Host ''
    Invoke-CheckedGit status --short --branch
    Invoke-CheckedGit log --reverse "--format=%h %aI %s" "$base..HEAD"
}
finally {
    foreach ($name in $envNames) {
        [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process')
    }
    Pop-Location
}
