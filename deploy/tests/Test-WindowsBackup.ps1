#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../windows/BackupSync.ps1"

function Assert-True($Condition, $Message) {
    if (!$Condition) { throw $Message }
}

function New-TestSnapshot([DateTimeOffset]$Date) {
    $stamp = $Date.ToString('yyyyMMddTHHmmssZ')
    $id = "ftm-prod-$stamp-abcdef01"
    $bytes = [byte[]](0, 27, 128, 255, 13, 10)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    return [PSCustomObject]@{
        id = $id
        application = 'family-task-manager'
        environment = 'production'
        created_utc = $Date.ToString('yyyy-MM-ddTHH:mm:ssZ')
        release_sha = '1' * 40
        sha256 = $hash
    }
}

function Save-TestSnapshot($Directory, $Snapshot) {
    $target = [IO.Directory]::CreateDirectory((Join-Path $Directory $Snapshot.id)).FullName
    [IO.File]::WriteAllBytes((Join-Path $target 'database.dump'), [byte[]](0, 27, 128, 255, 13, 10))
    $Snapshot | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $target 'manifest.json') -Encoding utf8
    Set-BackupPin (Join-Path $target 'database.dump')
    Set-BackupPin (Join-Path $target 'manifest.json')
}

function Invoke-TestSync($Backup, $State, $ConfiguredUtc, [switch]$ExpectError) {
    $failure = $null
    $cloud = [IO.Directory]::GetParent([IO.Directory]::GetParent($Backup).FullName).FullName
    $stage = Initialize-BackupStaging (Join-Path $State 'staging') $cloud
    try {
        Invoke-BackupSync -BackupDirectory $Backup -YandexRoot $cloud -StagingDirectory $stage -StateDirectory $State -ConfiguredUtc $ConfiguredUtc `
            -GetRemoteSnapshots { $script:Remote } `
            -ReceiveDump {
                param($Id, $Path)
                Assert-True (!(Test-NestedPath $Path $cloud) -and (Test-NestedPath $Path $stage)) 'Transfer must write only in the private staging directory outside the Yandex root'
                $script:Downloads.Add($Id)
                if ($script:Mode -eq 'corrupt') {
                    [IO.File]::WriteAllBytes($Path, [byte[]](255, 0, 200))
                } else {
                    [IO.File]::WriteAllBytes($Path, [byte[]](0, 27, 128, 255, 13, 10))
                }
                if ($script:Mode -eq 'interrupted') { throw 'SSH disconnected' }
            } `
            -PinFile {
                param($Path)
                $script:Pins.Add($Path)
                if ($script:Mode -eq 'pin-failure' -and [IO.Path]::GetFileName($Path) -eq 'manifest.json') {
                    throw 'Simulated pin failure for manifest'
                }
                Set-BackupPin $Path
            }
    } catch { $failure = $_ }
    if ($ExpectError) {
        Assert-True ($null -ne $failure) 'An unsuccessful attempt must return an error'
    } elseif ($failure) { throw $failure }
    Get-Content -Raw -LiteralPath (Join-Path $State 'status.json') | ConvertFrom-Json -DateKind String
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) "ftm-windows-test-$([Guid]::NewGuid().ToString('N'))"
$cloud = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'Yandex Disk')).FullName
$backup = [IO.Directory]::CreateDirectory((Join-Path $cloud 'family-task-manager/backup')).FullName
$state = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'state')).FullName
$today = [DateTimeOffset]::UtcNow
$configured = $today.AddDays(-40)
$oldArchive = New-TestSnapshot $configured
$latestArchive = New-TestSnapshot ($today.AddDays(-1))
$lastWeek = New-TestSnapshot ($today.AddDays(-6))
$oldButProtected = New-TestSnapshot ($today.AddDays(-39))
$foreign = Join-Path $backup 'subtitles.dump'
$script:Downloads = [Collections.Generic.List[string]]::new()
$script:Pins = [Collections.Generic.List[string]]::new()
try {
    $staging = Initialize-BackupStaging (Join-Path $state 'staging') $cloud
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $stagingAcl = Get-Acl -LiteralPath $staging
    Assert-True ($stagingAcl.GetOwner([Security.Principal.SecurityIdentifier]) -eq $identity -and $stagingAcl.AreAccessRulesProtected) `
        'Fresh staging must use the current user as its owner and a protected ACL independently of the default token owner'
    $unownedStage = [IO.Directory]::CreateDirectory((Join-Path $state 'unowned-staging')).FullName
    $unownedFile = Join-Path $unownedStage 'other-work.txt'
    [IO.File]::WriteAllText($unownedFile, 'leave unchanged')
    try { $null = Initialize-BackupStaging $unownedStage $cloud } catch {
        Assert-True ($_.Exception.Message -like '*выделенный каталог*') 'A pre-existing nonempty directory must be rejected'
    }
    Assert-True ((Get-Content -Raw -LiteralPath $unownedFile) -eq 'leave unchanged' -and
        @(Get-ChildItem -LiteralPath $unownedStage -Force).Count -eq 1) 'Reject the existing directory without adopting or altering its contents'
    $interrupted = [IO.Directory]::CreateDirectory((Join-Path $staging ".incoming-$([Guid]::NewGuid().ToString('N'))")).FullName
    [IO.File]::WriteAllBytes((Join-Path $interrupted 'database.dump'), [byte[]](100))
    $unapprovedStage = Join-Path $cloud 'another-subdirectory'
    try { $null = Initialize-BackupStaging $unapprovedStage $cloud } catch {
        Assert-True ($_.Exception.Message -like '*StagingDirectory*') 'The staging path in any Yandex subdirectory must be rejected'
    }
    Assert-True (!(Test-Path -LiteralPath $unapprovedStage)) 'Reject a cloud staging path before creating files there'

    [IO.File]::WriteAllText($foreign, 'another project')
    Save-TestSnapshot $backup $oldArchive
    Save-TestSnapshot $backup $oldButProtected
    [IO.File]::WriteAllText((Join-Path $backup "$($oldButProtected.id)/note.txt"), 'leave this directory alone')

    $script:Remote = @($lastWeek, $latestArchive)
    $failureMessages = [ordered]@{ corrupt = 'SHA256'; interrupted = 'SSH disconnected'; 'pin-failure' = 'Simulated pin failure' }
    foreach ($script:Mode in $failureMessages.Keys) {
        $status = Invoke-TestSync $backup $state $configured -ExpectError
        Assert-True ($status.error -like "*$($failureMessages[$script:Mode])*") 'The task must report the cause of the failed attempt'
        Assert-True (Test-Path -LiteralPath (Join-Path $backup "$($oldArchive.id)/database.dump")) 'A failed sync must never rotate a good archive'
        Assert-True (!$status.last_successful_sync_utc) 'A failed sync must never set the last success time'
        Assert-True (!(Test-Path -LiteralPath (Join-Path $backup $lastWeek.id))) 'A failed publication must leave no final snapshot directory'
        Assert-True ($status.freshness -eq 'stale') 'An old local copy must stay marked stale'
        Assert-True (!(Test-Path -LiteralPath $interrupted)) 'On restart remove an owned interrupted transfer safely'
    }

    $script:Mode = 'success'
    $script:Downloads.Clear()
    $status = Invoke-TestSync $backup $state $configured
    Assert-True ($script:Downloads.Count -eq 2) 'The sync must catch up every completed server snapshot'
    Assert-True ($status.freshness -eq 'fresh') 'A fresh verified snapshot must clear the stale error'
    Assert-True ($status.last_successful_sync_utc) 'Successful sync must record last success'
    $gap = $status.unavailable_utc_date_ranges[0]
    Assert-True ($gap.first -eq $today.AddDays(-39).ToString('yyyy-MM-dd') -and $gap.last -eq $today.AddDays(-7).ToString('yyyy-MM-dd')) 'The dates lost outside server retention must be reported'
    Assert-True ($script:Pins.Where({ $_ -eq (Join-Path $backup "$($latestArchive.id)/manifest.json") }).Count -gt 0) 'The published manifest must be pinned'
    Assert-True ($script:Pins.Where({ $_ -eq (Join-Path $backup "$($latestArchive.id)/database.dump") }).Count -gt 0) 'The published dump must be pinned'
    Assert-True (!(Test-Path -LiteralPath (Join-Path $backup $oldArchive.id))) 'Successful sync must rotate bot snapshots older than 30 days'
    Assert-True (Test-Path -LiteralPath (Join-Path $backup "$($oldButProtected.id)/note.txt")) 'Rotation must preserve foreign contents even inside a similarly named directory'
    Assert-True ((Get-Content -Raw -LiteralPath $foreign) -eq 'another project') 'Foreign files must survive rotation'

    $script:Downloads.Clear()
    $null = Invoke-TestSync $backup $state $configured
    Assert-True ($script:Downloads.Count -eq 0) 'A valid published snapshot should not be downloaded again'
    [IO.File]::WriteAllBytes((Join-Path $backup "$($latestArchive.id)/database.dump"), [byte[]](100))
    $status = Invoke-TestSync $backup $state $configured -ExpectError
    Assert-True ($status.freshness -eq 'stale') 'Existing corrupted files must not count as verified recent snapshots'

    $previousSuccess = $status.last_successful_sync_utc
    $newestArchive = New-TestSnapshot ($today.AddMinutes(-1))
    $script:Remote = @($lastWeek, $latestArchive, $newestArchive)
    Save-TestSnapshot $backup $oldArchive
    $status = Invoke-TestSync $backup $state $configured -ExpectError
    Assert-True ($status.error -like "*$($latestArchive.id)*" -and $status.error -like '*SHA256*') 'The task must identify the corrupt historical pair'
    Assert-True ($status.newest_verified_snapshot_utc -eq $newestArchive.created_utc) 'A corrupt historical pair must not block a newer verified snapshot'
    Assert-True ($status.freshness -eq 'fresh') 'The valid newest local snapshot must clear the stale error even when an older pair is damaged'
    Assert-True ($status.last_successful_sync_utc -eq $previousSuccess) 'A sync with a validation failure must preserve the previous success time'
    Assert-True (Test-Path -LiteralPath (Join-Path $backup "$($oldArchive.id)/database.dump")) 'A sync with a validation failure must skip rotation'

    $emptyBackup = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'empty/Yandex Disk/family-task-manager/backup')).FullName
    $emptyState = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'empty/state')).FullName
    $script:Remote = @()
    $status = Invoke-TestSync $emptyBackup $emptyState ([DateTimeOffset]::UtcNow.AddHours(-49)) -ExpectError
    Assert-True ($status.freshness -eq 'stale') 'A missing first snapshot after 48 hours must be stale'
    Save-TestSnapshot $emptyBackup $oldArchive
    $status = Invoke-TestSync $emptyBackup $emptyState $configured -ExpectError
    Assert-True (Test-Path -LiteralPath (Join-Path $emptyBackup "$($oldArchive.id)/database.dump")) 'The last old copy must survive rotation'

    $unexpected = [IO.Directory]::CreateDirectory((Join-Path $staging ".incoming-$([Guid]::NewGuid().ToString('N'))")).FullName
    $unexpectedFile = Join-Path $unexpected 'subtitles.dump'
    [IO.File]::WriteAllText($unexpectedFile, 'another project')
    $status = Invoke-TestSync $backup $state $configured -ExpectError
    Assert-True ($status.error -like "*$([IO.Path]::GetFileName($unexpected))*") 'Cleanup must report an ambiguous staging directory'
    Assert-True (Test-Path -LiteralPath $unexpectedFile) 'Cleanup must preserve foreign staging files'

    $lock = Open-BackupLock $state
    try {
        $status = Invoke-TestSync $backup $state $configured -ExpectError
        Assert-True ($status.last_attempt_utc) 'A competing invocation cannot erase status'
    } finally { $lock.Dispose() }

    Set-BackupPin $foreign
    Assert-True (([int][IO.File]::GetAttributes($foreign) -band 0x80000) -ne 0) 'Windows marks a regular file as pinned'

    $purge = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'purge/family-task-manager/backup')).FullName
    Save-TestSnapshot $purge $oldArchive
    try { Remove-BackupArchive $purge '' } catch { Assert-True ($_.Exception.Message -like '*DELETE FROM YANDEX DISK*') 'The exact folder confirmation must be required' }
    Assert-True (Test-Path -LiteralPath (Join-Path $purge $oldArchive.id)) 'No files may be removed without the cloud deletion confirmation'
    $confirmation = "DELETE FROM YANDEX DISK $purge"
    $unrelated = Join-Path $purge 'another-project.dump'
    [IO.File]::WriteAllText($unrelated, 'foreign archive')
    try { Remove-BackupArchive $purge $confirmation } catch { Assert-True ($_.Exception.Message -like '*another-project.dump*') 'Purge must refuse an unowned file' }
    Assert-True (Test-Path -LiteralPath (Join-Path $purge $oldArchive.id)) 'Purge must check all entries before deletion'
    Assert-True (Test-Path -LiteralPath $unrelated) 'Purge must preserve foreign contents'
    [IO.File]::Delete($unrelated)
    Remove-BackupArchive $purge $confirmation
    Remove-BackupArchive $purge $confirmation
    Assert-True (!(Test-Path -LiteralPath $purge)) 'Confirmed purge must remove safe bot snapshots and be repeatable'

    Write-Output 'Windows backup scenarios passed'
} finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
