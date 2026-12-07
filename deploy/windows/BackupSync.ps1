$snapshotPattern = '^ftm-prod-(?<stamp>\d{8}T\d{6}Z)-[0-9a-f]{8}$'
$snapshotFiles = @('database.dump', 'manifest.json')
$incomingPattern = '^\.incoming-[0-9a-f]{32}$'
$stagingMarker = '.family-task-manager-staging.json'

function Get-LocalPath([string]$Path) {
    $fullPath = [IO.Path]::GetFullPath($Path, $PWD.ProviderPath)
    if ($fullPath -notmatch '^[a-zA-Z]:\\') { throw 'Укажите путь на локальном диске Windows.' }
    for ($parent = $fullPath; $parent; $parent = [IO.Path]::GetDirectoryName($parent)) {
        $item = Get-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType) { throw "Путь содержит символическую ссылку или точку подключения ($parent)." }
    }
    $fullPath
}

function Test-NestedPath([string]$Path, [string]$Directory) {
    $relative = [IO.Path]::GetRelativePath($Directory, $Path)
    !([IO.Path]::IsPathRooted($relative) -or $relative -eq '..' -or $relative.StartsWith('..\'))
}

function Get-BackupStagingPath([string]$Directory, [string]$YandexRoot) {
    if (!$Directory -or !$YandexRoot) { throw 'Путь к временному каталогу не настроен. Повторите регистрацию задания.' }
    $staging = Get-LocalPath $Directory
    $cloud = Get-LocalPath $YandexRoot
    if ([IO.Path]::GetPathRoot($staging) -ine [IO.Path]::GetPathRoot($cloud) -or
        (Test-NestedPath $staging $cloud) -or (Test-NestedPath $cloud $staging)) {
        throw 'Укажите отдельный StagingDirectory вне Яндекс Диска на том же томе Windows.'
    }
    $staging
}

function Assert-BackupStagingAcl([string]$Directory, [Security.Principal.SecurityIdentifier]$Identity) {
    $acl = Get-Acl -LiteralPath $Directory -ErrorAction Stop
    $allowed = @($Identity.Value, 'S-1-5-18')
    $foreignRules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
        Where-Object { $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin $allowed }
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]) -ne $Identity -or !$acl.AreAccessRulesProtected -or $foreignRules) {
        throw "Временный каталог не принадлежит владельцу задания или доступен другим пользователям ($Directory)."
    }
}

function Assert-BackupStaging([string]$Directory, [string]$YandexRoot) {
    $marker = Get-Item -LiteralPath (Join-Path $Directory $stagingMarker) -Force -ErrorAction Stop
    if ($marker.PSIsContainer -or $marker.LinkType) { throw "Недопустимый маркер временного каталога ($Directory)." }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
    Assert-BackupStagingAcl $Directory $identity
    $info = Read-BackupJson $marker.FullName
    if ($info.application -cne 'family-task-manager' -or $info.owner_sid -cne $identity.Value -or $info.yandex_disk_root -ine $YandexRoot) {
        throw "Маркер временного каталога принадлежит другой настройке ($Directory)."
    }
}

function Initialize-BackupStaging([string]$Directory, [string]$YandexRoot) {
    $staging = Get-BackupStagingPath $Directory $YandexRoot
    $marker = Join-Path $staging $stagingMarker
    if (![IO.File]::Exists($marker)) {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($principal in @($identity, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($principal, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
        }
        $item = Get-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
        if ($item) {
            $owner = (Get-Acl -LiteralPath $staging -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier])
            if (!$item.PSIsContainer -or $item.LinkType -or $owner -ne $identity -or
                (Get-ChildItem -LiteralPath $staging -Force -ErrorAction Stop)) {
                throw "Для загрузок требуется пустой выделенный каталог владельца ($staging)."
            }
            [IO.FileSystemAclExtensions]::SetAccessControl($item, $acl)
        } else {
            # Владелец новой папки по умолчанию зависит от токена Windows.
            $acl.SetOwner($identity)
            $null = [IO.FileSystemAclExtensions]::CreateDirectory($acl, $staging)
        }
        Assert-BackupStagingAcl $staging $identity
        if (Get-ChildItem -LiteralPath $staging -Force -ErrorAction Stop) {
            throw "Для загрузок требуется пустой выделенный каталог владельца ($staging)."
        }
        Write-BackupJson $marker @{ application = 'family-task-manager'; owner_sid = $identity.Value; yandex_disk_root = $YandexRoot }
    }
    Assert-BackupStaging $staging $YandexRoot
    $staging
}

function Open-BackupLock([string]$StateDirectory) {
    try {
        [IO.File]::Open((Join-Path $StateDirectory 'sync.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        throw 'Не удалось получить блокировку. Проверьте права на каталог состояния или дождитесь текущей синхронизации.'
    }
}

function Write-BackupJson([string]$Path, $Value) {
    $temporaryPath = "$Path.tmp"
    $json = ConvertTo-Json -InputObject $Value -Depth 8
    [IO.File]::WriteAllText($temporaryPath, $json + "`n")
    [IO.File]::Move($temporaryPath, $Path, $true)
}

function Read-BackupJson([string]$Path) {
    ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path)) -DateKind String -AsHashtable
}

function Get-BackupManifest($Manifest) {
    foreach ($key in @('id', 'application', 'environment', 'created_utc', 'release_sha', 'sha256')) {
        if ($Manifest.$key -isnot [string]) { throw "Не задано текстовое поле манифеста $key." }
    }
    $snapshotMatch = [regex]::Match([string]$Manifest.id, $snapshotPattern)
    if (!$snapshotMatch.Success -or
        $Manifest.application -cne 'family-task-manager' -or $Manifest.environment -cne 'production' -or
        $Manifest.release_sha -cnotmatch '^[0-9a-f]{40}$' -or $Manifest.sha256 -cnotmatch '^[0-9a-f]{64}$') {
        throw 'Манифест снимка имеет неподдерживаемый формат.'
    }
    $stamp = $snapshotMatch.Groups['stamp'].Value
    $date = [DateTimeOffset]::ParseExact($Manifest.created_utc, 'yyyy-MM-ddTHH:mm:ssZ',
        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
    if ($stamp -cne $date.ToString('yyyyMMddTHHmmssZ') -or $date -gt [DateTimeOffset]::UtcNow.AddMinutes(5)) {
        throw "Дата манифеста не соответствует идентификатору или ещё не наступила ($($Manifest.id))."
    }
    [PSCustomObject]@{ Manifest = $Manifest; Date = $date; Id = $Manifest.id }
}

function Read-BackupPair([string]$Directory) {
    $item = Get-Item -LiteralPath $Directory -Force -ErrorAction Stop
    if (!$item.PSIsContainer -or $item.LinkType -or $item.Name -cnotmatch $snapshotPattern) {
        throw "Неподдерживаемый каталог снимка $Directory."
    }
    $files = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop)
    if ($files.Count -ne $snapshotFiles.Count -or
        ($files | Where-Object { $_.PSIsContainer -or $_.LinkType -or $_.Name -cnotin $snapshotFiles })) {
        throw "В каталоге снимка есть посторонние или отсутствуют ожидаемые файлы ($Directory)."
    }
    $snapshot = Get-BackupManifest (Read-BackupJson (Join-Path $Directory 'manifest.json'))
    if ($snapshot.Id -cne $item.Name) { throw "Манифест относится к другому снимку ($Directory)." }
    $snapshot
}

function Get-LocalBackupPairs([string]$BackupDirectory) {
    foreach ($directory in Get-ChildItem -LiteralPath $BackupDirectory -Directory -Force -ErrorAction Stop) {
        if ($directory.Name -cmatch $snapshotPattern) {
            try { Read-BackupPair $directory.FullName } catch { Write-Verbose $_.Exception.Message }
        }
    }
}

function Assert-BackupHash([string]$Path, [string]$Hash) {
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash -ine $Hash) {
        throw "SHA256 снимка не совпадает ($Path)."
    }
}

function Test-BackupPin([string]$Path) {
    $attributes = [uint32][IO.File]::GetAttributes($Path)
    # FILE_ATTRIBUTE_PINNED, UNPINNED, OFFLINE, RECALL_ON_OPEN и RECALL_ON_DATA_ACCESS.
    ($attributes -band 0x80000) -and !($attributes -band 0x541000)
}

function Set-BackupPin([string]$Path) {
    $current = [int][IO.File]::GetAttributes($Path)
    $pinned = ($current -band (-bnot 0x100000)) -bor 0x80000
    [IO.File]::SetAttributes($Path, [Enum]::ToObject([IO.FileAttributes], $pinned))
    if (!(Test-BackupPin $Path)) {
        throw "Не удалось закрепить файл для офлайн-доступа ($Path)."
    }
}

function Remove-BackupPair([string]$Directory) {
    $null = Read-BackupPair $Directory
    foreach ($file in $snapshotFiles) { [IO.File]::Delete((Join-Path $Directory $file)) }
    [IO.Directory]::Delete($Directory)
}

function Remove-BackupArchive([string]$BackupDirectory, [string]$Confirmation) {
    $directory = Get-LocalPath $BackupDirectory
    if ($directory -notmatch '\\family-task-manager\\backup$' -or
        $Confirmation -cne "DELETE FROM YANDEX DISK $directory") {
        throw "Для удаления файлов на ПК и в облаке подтвердите точный путь: DELETE FROM YANDEX DISK $directory"
    }
    if (![IO.Directory]::Exists($directory)) { return }
    $entries = @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)
    foreach ($entry in $entries) { $null = Read-BackupPair $entry.FullName }
    foreach ($entry in $entries) { Remove-BackupPair $entry.FullName }
    [IO.Directory]::Delete($directory)
}

function Remove-StagedBackupPair($Item) {
    if (!$Item.PSIsContainer -or $Item.LinkType -or $Item.Name -cnotmatch $incomingPattern) {
        throw "Неподдерживаемый временный каталог ($($Item.FullName))."
    }
    $files = @(Get-ChildItem -LiteralPath $Item.FullName -Force -ErrorAction Stop)
    if ($files | Where-Object { $_.PSIsContainer -or $_.LinkType -or $_.Name -cnotin $snapshotFiles }) {
        throw "Во временном каталоге есть посторонние файлы ($($Item.FullName))."
    }
    foreach ($file in $files) { [IO.File]::Delete($file.FullName) }
    [IO.Directory]::Delete($Item.FullName)
}

function New-BackupPair([string]$BackupDirectory, [string]$StagingDirectory, $Snapshot, [scriptblock]$ReceiveDump, [scriptblock]$PinFile) {
    $target = Join-Path $BackupDirectory $Snapshot.Id
    $temporary = Join-Path $StagingDirectory ".incoming-$([Guid]::NewGuid().ToString('N'))"
    $null = [IO.Directory]::CreateDirectory($temporary)
    $published = $false
    try {
        $dump = Join-Path $temporary 'database.dump'
        $null = & $ReceiveDump $Snapshot.Id $dump
        Assert-BackupHash $dump $Snapshot.Manifest.sha256
        [IO.File]::WriteAllText((Join-Path $temporary 'manifest.json'), (ConvertTo-Json -InputObject $Snapshot.Manifest) + "`n")
        foreach ($file in $snapshotFiles) { $null = & $PinFile (Join-Path $temporary $file) }
        [IO.Directory]::Move($temporary, $target)
        $published = $true
        foreach ($file in $snapshotFiles) { $null = & $PinFile (Join-Path $target $file) }
    } catch {
        if ($published) { Remove-BackupPair $target }
        throw
    } finally {
        if ([IO.Directory]::Exists($temporary)) { Remove-StagedBackupPair (Get-Item -LiteralPath $temporary -Force) }
    }
}

function Update-BackupPair([string]$BackupDirectory, [string]$StagingDirectory, $Snapshot, [scriptblock]$ReceiveDump, [scriptblock]$PinFile) {
    $target = Join-Path $BackupDirectory $Snapshot.Id
    if (Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue) {
        $existing = Read-BackupPair $target
        foreach ($key in @('created_utc', 'release_sha', 'sha256')) {
            if ($existing.Manifest.$key -cne $Snapshot.Manifest.$key) { throw "Локальный манифест отличается от серверного ($target)." }
        }
        Assert-BackupHash (Join-Path $target 'database.dump') $Snapshot.Manifest.sha256
        foreach ($file in $snapshotFiles) { $null = & $PinFile (Join-Path $target $file) }
    } else {
        New-BackupPair $BackupDirectory $StagingDirectory $Snapshot $ReceiveDump $PinFile
    }
}

function Get-NewestVerifiedBackup([string]$BackupDirectory, $Pairs) {
    foreach ($snapshot in ($Pairs | Sort-Object Date -Descending)) {
        $target = Join-Path $BackupDirectory $snapshot.Id
        try {
            if ((Test-BackupPin (Join-Path $target 'manifest.json')) -and (Test-BackupPin (Join-Path $target 'database.dump'))) {
                Assert-BackupHash (Join-Path $target 'database.dump') $snapshot.Manifest.sha256
                return $snapshot
            }
        } catch { Write-Verbose $_.Exception.Message }
    }
}

function Get-BackupFreshness([DateTimeOffset]$ConfiguredUtc, [string]$NewestDate) {
    $now = [DateTimeOffset]::UtcNow
    if ($NewestDate) {
        if ($now - [DateTimeOffset]::Parse($NewestDate) -gt [TimeSpan]::FromHours(48)) { return 'stale' }
        return 'fresh'
    }
    if ($now - $ConfiguredUtc -gt [TimeSpan]::FromHours(48)) { return 'stale' }
    return 'pending'
}

function Find-UnavailableBackupDays([DateTimeOffset]$Since, [DateTimeOffset]$Until, $Pairs) {
    $cursor = $Since.UtcDateTime.Date
    $last = $Until.UtcDateTime.Date.AddDays(-1)
    $knownDays = $Pairs | ForEach-Object { $_.Date.UtcDateTime.Date } | Sort-Object -Unique
    foreach ($day in $knownDays) {
        if ($day -lt $cursor) { continue }
        if ($day -gt $last) { break }
        if ($day -gt $cursor) {
            @{ first = $cursor.ToString('yyyy-MM-dd'); last = $day.AddDays(-1).ToString('yyyy-MM-dd') }
        }
        $cursor = $day.AddDays(1)
    }
    if ($cursor -le $last) { @{ first = $cursor.ToString('yyyy-MM-dd'); last = $last.ToString('yyyy-MM-dd') } }
}

function Invoke-BackupSync {
    param(
        [string]$BackupDirectory,
        [string]$YandexRoot,
        [string]$StagingDirectory,
        [string]$StateDirectory,
        [DateTimeOffset]$ConfiguredUtc,
        [scriptblock]$GetRemoteSnapshots,
        [scriptblock]$ReceiveDump,
        [scriptblock]$PinFile
    )
    $lock = Open-BackupLock $StateDirectory
    try {
        $path = Join-Path $StateDirectory 'status.json'
        $status = [ordered]@{
            last_attempt_utc = [DateTimeOffset]::UtcNow.ToString('o')
            last_successful_sync_utc = $null
            newest_verified_snapshot_utc = $null
            unavailable_utc_date_ranges = @()
            freshness = 'pending'
            result = 'running'
            error = $null
        }
        if ([IO.File]::Exists($path)) {
            $previous = Read-BackupJson $path
            foreach ($key in @('last_successful_sync_utc', 'newest_verified_snapshot_utc', 'unavailable_utc_date_ranges')) {
                $status[$key] = $previous[$key]
            }
            $status.freshness = Get-BackupFreshness $ConfiguredUtc $status.newest_verified_snapshot_utc
        }
        Write-BackupJson $path $status

        $failures = [Collections.Generic.List[string]]::new()
        $directoryReady = $false
        $remote = @()
        try {
            $BackupDirectory = Get-LocalPath $BackupDirectory
            if (![IO.Directory]::Exists($BackupDirectory)) { throw "Каталог резервных копий недоступен ($BackupDirectory)." }
            $directoryReady = $true
            $YandexRoot = Get-LocalPath $YandexRoot
            $StagingDirectory = Get-BackupStagingPath $StagingDirectory $YandexRoot
            Assert-BackupStaging $StagingDirectory $YandexRoot
            foreach ($item in Get-ChildItem -LiteralPath $StagingDirectory -Force -ErrorAction Stop) {
                if ($item.Name -cmatch $incomingPattern) {
                    try { Remove-StagedBackupPair $item } catch { $failures.Add($_.Exception.Message) }
                }
            }
            $remote = @(& $GetRemoteSnapshots | ForEach-Object { Get-BackupManifest $_ } | Sort-Object Date)
            if (($remote.Id | Sort-Object -Unique | Measure-Object).Count -ne $remote.Count) {
                throw 'Сервер вернул повторяющиеся идентификаторы снимков.'
            }
            foreach ($snapshot in $remote) {
                try { Update-BackupPair $BackupDirectory $StagingDirectory $snapshot $ReceiveDump $PinFile }
                catch { $failures.Add("$($snapshot.Id): $($_.Exception.Message)") }
            }
        } catch { $failures.Add($_.Exception.Message) }

        try {
            $local = @(if ($directoryReady) { Get-LocalBackupPairs $BackupDirectory })
            $newest = Get-NewestVerifiedBackup $BackupDirectory $local
            $status.newest_verified_snapshot_utc = if ($newest) { $newest.Manifest.created_utc } else { $null }
            $status.freshness = Get-BackupFreshness $ConfiguredUtc $status.newest_verified_snapshot_utc
            if ($status.freshness -eq 'stale') { $failures.Add('За последние 48 часов нет проверенного локального снимка.') }
            if ($failures.Count -eq 0 -and $remote.Count -gt 0) {
                if (!$newest) { throw 'После синхронизации нет доступного офлайн проверенного снимка.' }
                $since = if ($status.last_successful_sync_utc) { [DateTimeOffset]::Parse($status.last_successful_sync_utc) } else { $ConfiguredUtc }
                $gaps = @(Find-UnavailableBackupDays $since $remote[0].Date $local)
                $cutoff = [DateTimeOffset]::UtcNow.AddDays(-30)
                foreach ($old in $local | Where-Object { $_.Date -lt $cutoff -and $_.Id -cne $newest.Id }) {
                    Remove-BackupPair (Join-Path $BackupDirectory $old.Id)
                }
                if ($gaps.Count -gt 0) { $status.unavailable_utc_date_ranges = @($status.unavailable_utc_date_ranges) + $gaps }
                $status.last_successful_sync_utc = [DateTimeOffset]::UtcNow.ToString('o')
            }
        } catch { $failures.Add($_.Exception.Message) }

        $status.result = if ($failures.Count) { 'error' } else { 'ok' }
        if ($failures.Count) { $status.error = $failures -join "`n" }
        Write-BackupJson $path $status
        [IO.File]::AppendAllText((Join-Path $StateDirectory 'sync.log'), ((ConvertTo-Json -InputObject $status -Depth 8 -Compress) + "`n"))
        if ($failures.Count) { throw $status.error }
    } finally { $lock.Dispose() }
}
