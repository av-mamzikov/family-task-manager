#Requires -Version 7.5
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Register', 'Sync', 'Status', 'Remove', 'Purge')]
    [string]$Action,
    [string]$YandexDiskRoot,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$')]
    [string]$Server,
    [ValidateRange(1, 65535)]
    [int]$Port = 22,
    [string]$IdentityFile,
    [string]$KnownHostsFile,
    [string]$StagingDirectory,
    [string]$ConfirmPurge
)

$ErrorActionPreference = 'Stop'
if (!$IsWindows) { throw 'Для этого задания требуется Windows.' }
. "$PSScriptRoot/BackupSync.ps1"

$taskName = 'FamilyTaskManager-Production-Backup'
$taskDescription = 'Family Task Manager production backup'
$stateDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'FamilyTaskManager/ProductionBackup'
$configurationPath = Join-Path $stateDirectory 'configuration.json'
$installedScript = Join-Path $stateDirectory 'Backup.ps1'
$scheduledArguments = "-NoProfile -NonInteractive -File `"$installedScript`" -Action Sync"
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$ssh = Join-Path $env:SystemRoot 'System32/OpenSSH/ssh.exe'

function Get-OwnedBackupTask {
    $task = Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskPath -eq '\' -and $_.TaskName -eq $taskName }
    if (!$task) { return }
    if ($task.Description -cne $taskDescription -or $task.Actions.Count -ne 1 -or
        $task.Actions[0].Arguments -cne $scheduledArguments -or
        $task.Principal.UserId -notin @($identity.Name, $identity.User.Value)) {
        throw "В планировщике уже есть задание с именем $taskName, которое принадлежит другой настройке."
    }
    $task
}

function Invoke-BackupSsh($Configuration, [string]$Command, [string]$Destination) {
    $info = [Diagnostics.ProcessStartInfo]::new($ssh)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $knownHosts = $Configuration.known_hosts_file.Replace('\', '/')
    $sshArguments = @(
        '-F', 'none', '-n', '-T', '-i', $Configuration.identity_file, '-p', [string]$Configuration.port,
        '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=yes',
        '-o', 'PreferredAuthentications=publickey', '-o', 'UpdateHostKeys=no',
        '-o', 'GlobalKnownHostsFile=none', '-o', ('UserKnownHostsFile="' + $knownHosts + '"'),
        '-o', 'ClearAllForwardings=yes', '-o', 'ConnectTimeout=15', '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=3', "ftm-backup@$($Configuration.server)", $Command
    )
    foreach ($argument in $sshArguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    $output = $null
    try {
        $errorText = $process.StandardError.ReadToEndAsync()
        if ($Destination) {
            $output = [IO.File]::Open($Destination, 'CreateNew', 'Write', 'None')
            $transfer = $process.StandardOutput.BaseStream.CopyToAsync($output)
        } else {
            $transfer = $process.StandardOutput.ReadToEndAsync()
        }
        if (!$transfer.Wait([TimeSpan]::FromMinutes(30)) -or !$process.WaitForExit(20000)) {
            throw 'Время ожидания передачи SSH истекло.'
        }
        if ($process.ExitCode -ne 0) { throw "Ошибка SSH $($process.ExitCode). $($errorText.GetAwaiter().GetResult().Trim())" }
        if (!$Destination) { return $transfer.GetAwaiter().GetResult() }
    } finally {
        if (!$process.HasExited) { $process.Kill(); $null = $process.WaitForExit(5000) }
        if ($output) { $output.Dispose() }
        $process.Dispose()
    }
}

function Get-BackupTaskXml([string]$UserSid, [string]$Engine, [string]$Arguments) {
    $timeZone = [TimeZoneInfo]::FindSystemTimeZoneById('Ekaterinburg Standard Time')
    $today = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow, $timeZone).Date.AddHours(8).AddMinutes(40)
    $boundary = [DateTimeOffset]::new($today, $timeZone.GetUtcOffset($today)).ToString('yyyy-MM-ddTHH:mm:sszzz')
    $command = [Security.SecurityElement]::Escape($Engine)
    $escapedArguments = [Security.SecurityElement]::Escape($Arguments)
    @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>$taskDescription</Description></RegistrationInfo>
  <Triggers>
    <CalendarTrigger><StartBoundary>$boundary</StartBoundary><Enabled>true</Enabled>
      <ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay>
    </CalendarTrigger>
    <LogonTrigger><Enabled>true</Enabled><UserId>$UserSid</UserId></LogonTrigger>
  </Triggers>
  <Principals><Principal id="BackupOwner"><UserId>$UserSid</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT2H</ExecutionTimeLimit>
    <RestartOnFailure><Interval>PT30M</Interval><Count>4</Count></RestartOnFailure>
  </Settings>
  <Actions Context="BackupOwner"><Exec><Command>$command</Command><Arguments>$escapedArguments</Arguments></Exec></Actions>
</Task>
"@
}

if ($Action -eq 'Register') {
    if (!$YandexDiskRoot -or !$Server -or !$IdentityFile -or !$KnownHostsFile) {
        throw 'Для регистрации укажите YandexDiskRoot, Server, IdentityFile и KnownHostsFile.'
    }
    $diskRoot = Get-LocalPath $YandexDiskRoot
    $key = Get-LocalPath $IdentityFile
    $hostKey = Get-LocalPath $KnownHostsFile
    if (![IO.Directory]::Exists($diskRoot) -or ![IO.File]::Exists($key) -or ![IO.File]::Exists($hostKey) -or ![IO.File]::Exists($ssh)) {
        throw 'Проверьте локальный каталог Яндекс Диска, файлы SSH и наличие Windows OpenSSH Client.'
    }
    foreach ($path in @($key, $hostKey, $stateDirectory)) {
        if (Test-NestedPath $path $diskRoot) { throw 'Храните ключ, known_hosts и состояние вне Яндекс Диска.' }
    }
    $backupDirectory = Get-LocalPath (Join-Path $diskRoot 'family-task-manager/backup')
    $null = Get-LocalPath $stateDirectory
    $null = [IO.Directory]::CreateDirectory($stateDirectory)
    $lock = Open-BackupLock $stateDirectory
    try {
        $null = Get-OwnedBackupTask
        $configuration = [ordered]@{
            backup_directory = $backupDirectory
            yandex_disk_root = $diskRoot
            configured_utc = [DateTimeOffset]::UtcNow.ToString('o')
            server = $Server
            port = $Port
            identity_file = $key
            known_hosts_file = $hostKey
            sync_enabled = $true
        }
        if ([IO.File]::Exists($configurationPath)) {
            $previous = Read-BackupJson $configurationPath
            if ($previous.backup_directory -ine $backupDirectory) {
                throw "Задание уже настроено для $($previous.backup_directory). Перенесите каталог и конфигурацию вручную по инструкции."
            }
            $configuration.configured_utc = $previous.configured_utc
            if (!$StagingDirectory) { $StagingDirectory = $previous.staging_directory }
        }
        if (!$StagingDirectory) { $StagingDirectory = Join-Path $stateDirectory 'staging' }
        $configuration.staging_directory = Initialize-BackupStaging $StagingDirectory $diskRoot
        $null = [IO.Directory]::CreateDirectory($backupDirectory)
        foreach ($script in @('Backup.ps1', 'BackupSync.ps1')) {
            $source = Join-Path $PSScriptRoot $script
            $installed = Join-Path $stateDirectory $script
            if ($source -ine $installed) { Copy-Item -LiteralPath $source -Destination $installed -Force }
        }
        $xml = Get-BackupTaskXml $identity.User.Value (Join-Path $PSHOME 'pwsh.exe') $scheduledArguments
        $null = Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Xml $xml -Force
        Write-BackupJson $configurationPath $configuration
    } finally { $lock.Dispose() }
    Write-Output "Задание $taskName зарегистрировано. Проверьте копирование командой Backup.ps1 -Action Sync."
    return
}

$null = Get-LocalPath $stateDirectory
if (![IO.File]::Exists($configurationPath)) { throw 'Сначала зарегистрируйте задание командой Backup.ps1 -Action Register.' }
$configuration = Read-BackupJson $configurationPath
$backupDirectory = $configuration.backup_directory
$configuredUtc = [DateTimeOffset]::Parse($configuration.configured_utc)

switch ($Action) {
    'Sync' {
        if (!$configuration.sync_enabled) { throw 'Синхронизация снята с эксплуатации.' }
        $staging = $configuration.staging_directory
        Invoke-BackupSync -BackupDirectory $backupDirectory -YandexRoot $configuration.yandex_disk_root `
            -StagingDirectory $staging -StateDirectory $stateDirectory -ConfiguredUtc $configuredUtc `
            -GetRemoteSnapshots {
                $current = Read-BackupJson $configurationPath
                if (!$current.sync_enabled -or $current.backup_directory -ine $backupDirectory -or $current.staging_directory -ine $staging) {
                    throw 'Конфигурация синхронизации изменилась во время запуска.'
                }
                $json = Invoke-BackupSsh $current 'list'
                if (!$json.TrimStart().StartsWith('[')) { throw 'Сервер вернул непредусмотренный перечень снимков.' }
                ConvertFrom-Json -InputObject $json -AsHashtable -DateKind String
            } `
            -ReceiveDump {
                param($Id, $Path)
                $current = Read-BackupJson $configurationPath
                Invoke-BackupSsh $current "read $Id" $Path
            } `
            -PinFile { param($Path) Set-BackupPin $Path }
    }
    'Status' {
        $statusPath = Join-Path $stateDirectory 'status.json'
        $status = if ([IO.File]::Exists($statusPath)) { Read-BackupJson $statusPath } else { [ordered]@{} }
        $status.backup_directory = $backupDirectory
        $status.staging_directory = $configuration.staging_directory
        $status.sync_enabled = $configuration.sync_enabled
        $status.freshness = Get-BackupFreshness $configuredUtc $status.newest_verified_snapshot_utc
        ConvertTo-Json -InputObject $status -Depth 8
        if ($status.freshness -eq 'stale') { exit 1 }
    }
    'Remove' {
        $lock = Open-BackupLock $stateDirectory
        try {
            $configuration = Read-BackupJson $configurationPath
            $configuration.sync_enabled = $false
            Write-BackupJson $configurationPath $configuration
            if (Get-OwnedBackupTask) { Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false }
        } finally { $lock.Dispose() }
    }
    'Purge' {
        $lock = Open-BackupLock $stateDirectory
        try {
            $current = Read-BackupJson $configurationPath
            if ($current.sync_enabled -or (Get-OwnedBackupTask)) { throw 'Сначала снимите задание командой Backup.ps1 -Action Remove.' }
            Remove-BackupArchive -BackupDirectory $current.backup_directory -Confirmation $ConfirmPurge
            $statusPath = Join-Path $stateDirectory 'status.json'
            if ([IO.File]::Exists($statusPath)) {
                $status = Read-BackupJson $statusPath
                $status.newest_verified_snapshot_utc = $null
                Write-BackupJson $statusPath $status
            }
        } finally { $lock.Dispose() }
    }
}
