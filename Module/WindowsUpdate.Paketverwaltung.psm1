# Fachmodul: WindowsUpdate.Paketverwaltung
# Wird durch WindowsUpdate.Common.psm1 in dessen Modulbereich eingebunden.

function Get-WindowsUpdateWinGetInstallScriptPayload {
    <# Prüft zuerst den lokalen Cache, vergleicht ihn mit der signierten GitHub-Version und aktualisiert ihn nur bei Bedarf. #>
    [CmdletBinding()]
    param()

    $cacheRoot = Join-Path $env:LOCALAPPDATA 'WindowsUpdateAdm\Cache'
    $cachePath = Join-Path $cacheRoot 'winget-install.ps1'
    $downloadPath = Join-Path ([IO.Path]::GetTempPath()) ('winget-install-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $downloadFailure = $null
    $selectedPath = $null
    $source = ''
    $cacheStatus = ''
    $cacheValid = $false
    $cachedVersion = $null
    $cachedHash = ''

    if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
        try {
            $cacheSignature = Get-AuthenticodeSignature -FilePath $cachePath -ErrorAction Stop
            if ($cacheSignature.Status -eq [Management.Automation.SignatureStatus]::Valid) {
                $cachedText = [IO.File]::ReadAllText($cachePath)
                $cachedVersionMatch = [regex]::Match($cachedText, '(?im)^\s*\$CurrentVersion\s*=\s*["''](?<Version>\d+(?:\.\d+){1,3})["'']')
                if ($cachedVersionMatch.Success) {
                    $cachedVersion = [version]$cachedVersionMatch.Groups['Version'].Value
                    $cachedHash = (Get-FileHash -LiteralPath $cachePath -Algorithm SHA256 -ErrorAction Stop).Hash
                    $cacheValid = $true
                }
            }
        }
        catch {
            $cacheValid = $false
            $cachedVersion = $null
            $cachedHash = ''
        }
    }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri 'https://github.com/asheroto/winget-install/releases/latest/download/winget-install.ps1' -OutFile $downloadPath -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
        if ((Get-Item -LiteralPath $downloadPath -ErrorAction Stop).Length -le 0) {
            throw 'GitHub lieferte eine leere Installationsskriptdatei.'
        }
        $signature = Get-AuthenticodeSignature -FilePath $downloadPath -ErrorAction Stop
        if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
            throw "GitHub-Installationsskript hat keine gültige Authenticode-Signatur (Status: $($signature.Status))."
        }
        $downloadedText = [IO.File]::ReadAllText($downloadPath)
        $downloadedVersionMatch = [regex]::Match($downloadedText, '(?im)^\s*\$CurrentVersion\s*=\s*["''](?<Version>\d+(?:\.\d+){1,3})["'']')
        if (-not $downloadedVersionMatch.Success) {
            throw 'Die Version des signierten GitHub-Installationsskripts konnte nicht ausgelesen werden.'
        }
        $downloadedVersion = [version]$downloadedVersionMatch.Groups['Version'].Value
        $downloadedHash = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256 -ErrorAction Stop).Hash

        if ($cacheValid -and $cachedVersion -gt $downloadedVersion) {
            $selectedPath = $cachePath
            $signature = Get-AuthenticodeSignature -FilePath $cachePath -ErrorAction Stop
            $source = 'signierter lokaler Cache (neuer als die Onlineversion)'
            $cacheStatus = "Cacheversion $cachedVersion ist neuer als Onlineversion $downloadedVersion; Cache beibehalten."
        }
        elseif ($cacheValid -and $cachedVersion -eq $downloadedVersion -and $cachedHash -eq $downloadedHash) {
            $selectedPath = $cachePath
            $signature = Get-AuthenticodeSignature -FilePath $cachePath -ErrorAction Stop
            $source = 'signierter lokaler Cache (Onlineversion geprüft; unverändert)'
            $cacheStatus = "Cacheversion $cachedVersion ist aktuell; keine Cacheaktualisierung erforderlich."
        }
        else {
            $cacheStatus = if (-not $cacheValid) {
                "Signierte Onlineversion $downloadedVersion wird erstmals im Cache abgelegt."
            } elseif ($cachedVersion -lt $downloadedVersion) {
                "Cache wird von Version $cachedVersion auf $downloadedVersion aktualisiert."
            } else {
                "Signierter Cacheinhalt wird bei unveränderter Version $downloadedVersion aktualisiert."
            }
            $selectedPath = $downloadPath
            $source = 'GitHub-Release'
            try {
                New-Item -Path $cacheRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
                $stagingPath = $cachePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
                try {
                    Copy-Item -LiteralPath $downloadPath -Destination $stagingPath -Force -ErrorAction Stop
                    if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
                        [IO.File]::Replace($stagingPath, $cachePath, $null)
                    } else {
                        Move-Item -LiteralPath $stagingPath -Destination $cachePath -Force -ErrorAction Stop
                    }
                }
                finally {
                    if (Test-Path -LiteralPath $stagingPath -PathType Leaf) {
                        Remove-Item -LiteralPath $stagingPath -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            catch {
                # Die verifizierte Onlinekopie bleibt nutzbar, auch wenn der Cache
                # auf dem Verwaltungsserver nicht aktualisiert werden kann.
                $cacheStatus += " Cache konnte nicht aktualisiert werden: $($_.Exception.Message)"
            }
        }
    }
    catch {
        $downloadFailure = $_.Exception.Message
        if ($cacheValid) {
            $selectedPath = $cachePath
            $signature = Get-AuthenticodeSignature -FilePath $cachePath -ErrorAction Stop
            $source = 'signierter lokaler Cache (GitHub nicht erreichbar)'
            $cacheStatus = "GitHub-Prüfung fehlgeschlagen; gültige Cacheversion $cachedVersion wird weiterverwendet."
        }
        if (-not $selectedPath) {
            throw "winget-install.ps1 konnte nicht von GitHub bezogen werden und es gibt keine gültige lokale Kopie. GitHub: $downloadFailure"
        }
    }
    finally {
        if ($selectedPath -ne $downloadPath -and (Test-Path -LiteralPath $downloadPath -PathType Leaf)) {
            Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
        }
    }

    $scriptText = [IO.File]::ReadAllText($selectedPath)
    $versionMatch = [regex]::Match($scriptText, '(?im)^\s*\$CurrentVersion\s*=\s*["''](?<Version>\d+(?:\.\d+){1,3})["'']')
    if (-not $versionMatch.Success) {
        throw "Die Version des signierten winget-install.ps1 aus $source konnte nicht ausgelesen werden."
    }
    $bytes = [IO.File]::ReadAllBytes($selectedPath)
    $payload = [pscustomobject]@{
        Version = $versionMatch.Groups['Version'].Value
        Source = $source
        CacheStatus = $cacheStatus
        Signer = [string]$signature.SignerCertificate.Subject
        Sha256 = (Get-FileHash -LiteralPath $selectedPath -Algorithm SHA256 -ErrorAction Stop).Hash
        ContentBase64 = [Convert]::ToBase64String($bytes)
        DownloadFailure = $downloadFailure
    }
    if ($selectedPath -eq $downloadPath -and (Test-Path -LiteralPath $downloadPath -PathType Leaf)) {
        Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
    }
    $payload
}

function Invoke-WindowsUpdatePackageWorker {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        $AuthInfo,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @(),
        [bool]$IsLocalTarget = $false,
        [switch]$NoTimeout,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [Parameter(Mandatory)][string]$OperationName,
        [scriptblock]$WriteLog
    )

    # Lokale Paketmanager-Prüfungen liefen zuvor in einem versteckten
    # Windows-PowerShell-Unterprozess. WinGet scheitert dort mit
    # 0x800706BA, während derselbe Benutzer und dieselbe Abfrage über
    # Loopback-WinRM funktionieren. Deshalb verwenden lokale und entfernte
    # Ziele denselben Remoting-Pfad.
    $workerComputerName = if ($IsLocalTarget) { $env:COMPUTERNAME } else { $ComputerName }

    if ($NoTimeout) {
        $invokeParameters = New-WindowsUpdateInvokeCommandParams -ComputerName $workerComputerName -AuthInfo $AuthInfo
        $invokeParameters.ScriptBlock = $ScriptBlock
        if ($ArgumentList.Count -gt 0) { $invokeParameters.ArgumentList = $ArgumentList }
        return @(Invoke-Command @invokeParameters)
    }

    return @(Invoke-WindowsUpdateRemoteCommandWithTimeout -ComputerName $workerComputerName -AuthInfo $AuthInfo `
        -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds -OperationName $OperationName -WriteLog $WriteLog)
}

function Resolve-WindowsUpdateJeaWinGetResults {
    param(
        [Parameter(Mandatory)][object[]]$Results,
        [Parameter(Mandatory)][string]$ComputerName,
        $AuthInfo,
        [scriptblock]$WriteLog
    )

    $resolved = @()
    $portableRepairAttempted = $false
    foreach ($item in $Results) {
        $requestProperty = if ($item) { $item.PSObject.Properties['JeaUpgradeRequest'] } else { $null }
        if (-not $requestProperty -or -not $requestProperty.Value) {
            $resolved += $item
            continue
        }

        $request = $requestProperty.Value
        $package = $request.Package
        $packageName = [string]$package.Name
        $packageId = [string]$package.Id
        $source = [string]$package.Source
        $displayName = $packageName
        $updateOutput = ''
        $exitCode = 1
        $success = $false
        $executionContextName = ''
        $rebootRequired = $false
        $nativeInstallerCode = ''
        $failureOutput = ''
        try {
            $invokeParameters = New-WindowsUpdateInvokeCommandParams -ComputerName $ComputerName `
                -AuthInfo $AuthInfo -ConfigurationName 'WindowsUpdateAdm' -OpenTimeoutSeconds 30 -OperationTimeoutSeconds 5400
            $invokeParameters.ScriptBlock = {
                param([string]$Id, [string]$Source)
                Update-WindowsUpdateAdmWinGetPackage -Id $Id -Source $Source -ErrorAction Stop
            }
            $invokeParameters.ArgumentList = @($packageId, $source)
            $update = @(Invoke-Command @invokeParameters | Select-Object -Last 1)
            if ($update.Count -gt 0 -and $update[0].PSObject.Properties['Output'] -and
                [string]$update[0].Status -eq 'Failed' -and
                [string]$update[0].Output -like '*geprüfte portable CLI im JEA-Wartungsverzeichnis fehlt*' -and
                -not $portableRepairAttempted) {
                # Nur vor dem Installerstart reparieren; echte Installerfehler nie wiederholen.
                $portableRepairAttempted = $true
                if ($WriteLog) { & $WriteLog "WinGet auf ${ComputerName}: geschützte portable CLI fehlt; einmalige Bereitstellung über JEA." $true }
                Sync-WindowsUpdateWinGetCache -ComputerName $ComputerName -AuthInfo $AuthInfo -WriteLog $WriteLog
                $repair = Invoke-WindowsUpdateJeaWinGetClientRepair -ComputerName $ComputerName -AuthInfo $AuthInfo
                if ($WriteLog) { & $WriteLog ([string]$repair.Output) $true }
                $update = @(Invoke-Command @invokeParameters | Select-Object -Last 1)
            }
            if ($update.Count -eq 0) { throw "JEA lieferte kein WinGet-Ergebnis für '$packageId'." }
            $status = [string]$update[0].Status
            $installerCode = [string]$update[0].InstallerErrorCode
            $extendedCode = [string]$update[0].ExtendedErrorCode
            $success = $status -eq 'Ok' -and $installerCode -in @('', '0') -and $extendedCode -in @('', '0')
            $exitCode = if ($success) { 0 } else { 1 }
            $updateOutput = "JEA-Update-WinGetPackage: Status=$status; InstallerErrorCode=$installerCode; ExtendedErrorCode=$extendedCode; RebootRequired=$([bool]$update[0].RebootRequired)"
            $rebootRequired = [bool]$update[0].RebootRequired
            if ($update[0].PSObject.Properties['ExecutionContext']) {
                $executionContextName = [string]$update[0].ExecutionContext
                $updateOutput += "; Ausführung=$executionContextName"
            }
            if ($update[0].PSObject.Properties['ElapsedSeconds']) { $updateOutput += "; Dauer=$($update[0].ElapsedSeconds)s" }
            if ($update[0].PSObject.Properties['Output']) {
                $failureOutput = [string]$update[0].Output
                $updateOutput += [Environment]::NewLine + $failureOutput
            }
            if ($update[0].PSObject.Properties['WorkerLog']) { $updateOutput += [Environment]::NewLine + [string]$update[0].WorkerLog }
            $nativeMatch = [regex]::Match($updateOutput,'(?im)Installer failed with exit code:\s*(-?\d+)')
            if ($nativeMatch.Success) { $nativeInstallerCode = $nativeMatch.Groups[1].Value }
        }
        catch {
            $updateOutput = [string]$_.Exception.Message
            $failureOutput = $updateOutput
            if ($updateOutput.Length -gt 1200) { $updateOutput = $updateOutput.Substring(0, 1197) + '...' }
        }

        if ($WriteLog -and $updateOutput) {
            foreach ($line in ($updateOutput -split '\r?\n' | Where-Object { $_.Trim() })) { & $WriteLog "WinGet-Update auf ${ComputerName} [$packageId]: $line" $true }
        }
        $errorSummary = if ($success) { '' } else {
            $detail = if ($nativeInstallerCode) { "Installer-Exitcode $nativeInstallerCode" } else {
                $errorLines=@($failureOutput -split '\r?\n' | Where-Object { $_ -match '(?i)failed|error|fehl|cannot|could not|kein installiert|no installed|0x[0-9a-f]+' })
                if ($errorLines.Count) { $errorLines[-1] } else { ($failureOutput -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1) }
            }
            if ([string]::IsNullOrWhiteSpace([string]$detail)) { $detail='Kein bestätigtes Installationsergebnis zurückgegeben' }
            if ($detail.Length -gt 600) { $detail=$detail.Substring(0,600)+' …' }
            "WinGet-Update für '$displayName' [$packageId] fehlgeschlagen: $detail. Manuelle Prüfung erforderlich."
        }
        $resolved += [pscustomobject]@{
            Manager = 'Winget'; Available = $true; Success = $success; Skipped = $false
            SkipReason = ''; ExitCode = $exitCode; Packages = @($package)
            AvailableOutput = [string]$request.AvailableOutput; ActionOutput = $updateOutput
            DiagnosticOutput = if ($success) { '' } else { $updateOutput }
            RequiresManualAction = -not $success
            ExecutionContext = $executionContextName; RebootRequired = $rebootRequired; NativeInstallerErrorCode = $nativeInstallerCode
            ErrorSummary = $errorSummary; ManualActionText = $errorSummary
        }
    }
    return @($resolved)
}

function Invoke-WindowsUpdateJeaWinGetClientRepair {
    param([Parameter(Mandatory)][string]$ComputerName, $AuthInfo, [ValidateRange(1,3600)][int]$TimeoutSeconds = 1800)

    $invokeParameters = New-WindowsUpdateInvokeCommandParams -ComputerName $ComputerName `
        -AuthInfo $AuthInfo -ConfigurationName 'WindowsUpdateAdm' -OpenTimeoutSeconds 30 -OperationTimeoutSeconds 1800
    $invokeParameters.ScriptBlock = { Invoke-WindowsUpdateAdmWinGetMaintenance -Action ClientRepair -ErrorAction Stop }
    $results = @(Invoke-WindowsUpdateRemoteCommandWithTimeout -ComputerName $ComputerName -AuthInfo $AuthInfo -ConfigurationName 'WindowsUpdateAdm' -ScriptBlock $invokeParameters.ScriptBlock -TimeoutSeconds $TimeoutSeconds -OperationName "WinGet-Clientreparatur auf $ComputerName" | Select-Object -Last 1)
    if ($results.Count -eq 0 -or -not [bool]$results[0].Success) {
        $details = if ($results.Count -gt 0) { [string]$results[0].Output } else { 'JEA lieferte keine strukturierte Reparaturrückgabe.' }
        throw "WinGet-Client-Reparatur über JEA fehlgeschlagen. $details"
    }
    return $results[0]
}

function Resolve-WindowsUpdateJeaChocolateyResults {
    param(
        [Parameter(Mandatory)][object[]]$Results,
        [Parameter(Mandatory)][string]$ComputerName,
        $AuthInfo
    )

    $resolved = @()
    foreach ($item in $Results) {
        $queryRequestProperty = if ($item) { $item.PSObject.Properties['JeaChocolateyQueryRequest'] } else { $null }
        if ($queryRequestProperty -and $queryRequestProperty.Value) {
            $mode = [string]$queryRequestProperty.Value.Mode
            $availableOutput = ''
            $queryExitCode = 1
            try {
                $invokeParameters = New-WindowsUpdateInvokeCommandParams -ComputerName $ComputerName `
                    -AuthInfo $AuthInfo -ConfigurationName 'WindowsUpdateAdm' -OpenTimeoutSeconds 30 -OperationTimeoutSeconds 1800
                $invokeParameters.ScriptBlock = { Get-WindowsUpdateAdmChocolateyOutdated -ErrorAction Stop }
                $queryResult = @(Invoke-Command @invokeParameters | Select-Object -Last 1)
                if ($queryResult.Count -eq 0) { throw 'JEA lieferte kein Chocolatey-Abfrageergebnis.' }
                $availableOutput = [string]$queryResult[0].Output
                $queryExitCode = [int]$queryResult[0].ExitCode
                if ($queryExitCode -eq 9009) {
                    $resolved += [pscustomobject]@{
                        Manager='Chocolatey'; Available=$false; Success=$true; Skipped=$true
                        SkipReason='Chocolatey ist nicht installiert.'; ExitCode=9009
                        Packages=@(); AvailableOutput=''; ActionOutput=''
                    }
                    continue
                }
                if (-not [bool]$queryResult[0].Success) { throw "Chocolatey-Abfrage über JEA endete mit Exitcode $queryExitCode. $availableOutput" }
            } catch {
                $resolved += [pscustomobject]@{
                    Manager='Chocolatey'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$queryExitCode
                    Packages=@(); AvailableOutput=$availableOutput; ActionOutput='Chocolatey-Abfrage über JEA fehlgeschlagen.'
                    DiagnosticOutput=$_.Exception.ToString()
                    JeaConnectionFailed=($_.Exception -is [System.Management.Automation.Remoting.PSRemotingTransportException])
                }
                continue
            }
            $queriedPackages = @($availableOutput -split "`r?`n" | Where-Object { $_ -match '^[^|]+\|[^|]+\|[^|]+' } | ForEach-Object {
                $fields = @($_ -split '\|', 4)
                if ($fields.Count -ge 3) {
                    $installedVersion = ([string]$fields[1]).Trim()
                    $availableVersion = ([string]$fields[2]).Trim()
                    if (-not [string]::Equals($installedVersion, $availableVersion, [StringComparison]::OrdinalIgnoreCase)) {
                        [pscustomobject]@{
                            Name=([string]$fields[0]).Trim(); Id=([string]$fields[0]).Trim()
                            InstalledVersion=$installedVersion; AvailableVersion=$availableVersion; Source='chocolatey'
                        }
                    }
                }
            } | Sort-Object Id -Unique)
            if ($mode -eq 'Check' -or $queriedPackages.Count -eq 0) {
                $resolved += [pscustomobject]@{
                    Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=$queryExitCode
                    Packages=$queriedPackages; AvailableOutput=$availableOutput; ActionOutput=''
                }
                continue
            }
            $item = [pscustomobject]@{
                Manager='Chocolatey'; Available=$true; Success=$true; ExitCode=0; Packages=$queriedPackages
                AvailableOutput=$availableOutput
                JeaChocolateyUpdateRequest=[pscustomobject]@{ Packages=$queriedPackages; AvailableOutput=$availableOutput }
            }
        }
        $requestProperty = if ($item) { $item.PSObject.Properties['JeaChocolateyUpdateRequest'] } else { $null }
        if (-not $requestProperty -or -not $requestProperty.Value) {
            $resolved += $item
            continue
        }

        $request = $requestProperty.Value
        $packages = @($request.Packages)
        $output = ''
        $exitCode = 1
        try {
            $invokeParameters = New-WindowsUpdateInvokeCommandParams -ComputerName $ComputerName `
                -AuthInfo $AuthInfo -ConfigurationName 'WindowsUpdateAdm' -OpenTimeoutSeconds 30 -OperationTimeoutSeconds 5400
            $invokeParameters.ScriptBlock = { Update-WindowsUpdateAdmChocolateyPackages -ErrorAction Stop }
            $remoteResult = @(Invoke-Command @invokeParameters | Select-Object -Last 1)
            if ($remoteResult.Count -eq 0) { throw 'JEA lieferte kein Chocolatey-Ergebnis.' }
            $output = [string]$remoteResult[0].Output
            $exitCode = [int]$remoteResult[0].ExitCode
        }
        catch { $output = $_.Exception.ToString(); $exitCode = 1 }

        $succeededNames = @(
            foreach ($line in ($output -split "`r?`n")) {
                $match = [regex]::Match([string]$line, '(?i)^\s*The upgrade of (?<Name>.+?) was successful\.?\s*$')
                if ($match.Success) { $match.Groups['Name'].Value.Trim() }
            }
        )
        $failedIds = @(
            foreach ($line in ($output -split "`r?`n")) {
                $match = [regex]::Match([string]$line, '(?i)^\s*-\s*(?<Id>[^\s(]+)\s+\(exited\s+(?<Code>[^)]+)\)')
                if ($match.Success) { $match.Groups['Id'].Value.Trim() }
            }
        ) | Select-Object -Unique
        $succeededPackages = @($packages | Where-Object { $succeededNames -contains [string]$_.Id -or $succeededNames -contains [string]$_.Name })
        $failedPackages = @(
            foreach ($failedId in $failedIds) {
                $match = @($packages | Where-Object { [string]$_.Id -ieq $failedId -or [string]$_.Name -ieq $failedId } | Select-Object -First 1)
                if ($match.Count -gt 0) { $match[0] }
                else { [pscustomobject]@{ Name=$failedId; Id=$failedId; InstalledVersion=''; AvailableVersion=''; Source='chocolatey' } }
            }
        )

        if ($exitCode -eq 0 -and $failedPackages.Count -eq 0 -and ($succeededPackages.Count -gt 0 -or $succeededNames.Count -eq 0)) {
            $resolved += [pscustomobject]@{
                Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                Packages=$(if ($succeededPackages.Count -gt 0) { $succeededPackages } else { $packages })
                AvailableOutput=[string]$request.AvailableOutput; ActionOutput=$output
            }
            continue
        }
        if ($failedPackages.Count -eq 0) { $failedPackages = @($packages | Where-Object { $_ -notin $succeededPackages }) }
        if ($succeededPackages.Count -gt 0) {
            $resolved += [pscustomobject]@{
                Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                Packages=$succeededPackages; AvailableOutput=[string]$request.AvailableOutput; ActionOutput=$output
            }
        }
        $resolved += [pscustomobject]@{
            Manager='Chocolatey'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$exitCode
            Packages=$failedPackages; AvailableOutput=[string]$request.AvailableOutput; ActionOutput=$output
            DiagnosticOutput=$output; RequiresManualAction=$true
            ManualActionText='Chocolatey-Updates über den eingeschränkten JEA-Endpunkt sind fehlgeschlagen. Fehlgeschlagene Pakete manuell prüfen.'
        }
    }
    return @($resolved)
}







function Get-WindowsUpdateWingetExcludedPackageIds {
    param([Parameter(Mandatory)]$UpdateSettings, [Parameter(Mandatory)][string]$ComputerName)

    $globalIds = $UpdateSettings.PSObject.Properties['WingetExcludedPackageIds']
    $targetMap = $UpdateSettings.PSObject.Properties['WingetExcludedPackageIdsByTarget']
    $targetIds = if ($targetMap -and $targetMap.Value) { $targetMap.Value.PSObject.Properties[$ComputerName] }
    $ids = @(
        if ($globalIds) { $globalIds.Value }
        if ($targetIds) { $targetIds.Value }
    )
    $ids | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique
}

function Invoke-WindowsUpdatePackageManagers {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        $AuthInfo,
        [ValidateSet('Check', 'Install')][string]$Mode = 'Check',
        [bool]$EnableWinget = $true,
        [bool]$EnableChocolatey = $true,
        [bool]$IncludeInteractiveUserUpdates = $true,
        [string[]]$ExcludeWinGetIds = @(),
        [string[]]$ExcludeChocolateyIds = @(),
        [scriptblock]$WriteLog
    )

    # Das Installationsskript wird nur beim fehlenden/defekten WinGet nachgeladen.
    # Die unveränderten signierten Bytes laufen auf dem Ziel ausdrücklich in
    # Windows PowerShell 5.1; diese Ausführung ist für AppX/WinGet erforderlich.
    $wingetInstallScriptWorker = {
        param([string]$ScriptBase64, [string]$ExpectedSha256, [string]$ScriptVersion)
        $ErrorActionPreference = 'Stop'
        $taskRoot = Join-Path ([IO.Path]::GetTempPath()) ('WindowsUpdate-WinGetInstall-' + [guid]::NewGuid().ToString('N'))
        $scriptPath = Join-Path $taskRoot 'winget-install.ps1'
        $stdoutPath = Join-Path $taskRoot 'stdout.log'
        $stderrPath = Join-Path $taskRoot 'stderr.log'
        try {
            New-Item -Path $taskRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
            $scriptBytes = [Convert]::FromBase64String($ScriptBase64)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actualSha256 = [BitConverter]::ToString($sha.ComputeHash($scriptBytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actualSha256 -ine $ExpectedSha256) { throw 'Prüfsumme des übertragenen winget-install.ps1 stimmt nicht mit der geprüften Download-Datei überein.' }
            [IO.File]::WriteAllBytes($scriptPath, $scriptBytes)
            $signature = Get-AuthenticodeSignature -FilePath $scriptPath -ErrorAction Stop
            if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
                throw "Authenticode-Signatur auf dem Ziel ist nicht gültig (Status: $($signature.Status))."
            }

            $powerShell51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
            if (-not (Test-Path -LiteralPath $powerShell51 -PathType Leaf)) { throw "Windows PowerShell 5.1 wurde nicht gefunden: $powerShell51" }
            $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '" -Force'
            $process = Start-Process -FilePath $powerShell51 -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -ErrorAction Stop
            $installerOutput = @()
            if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) { $installerOutput += Get-Content -LiteralPath $stdoutPath -Raw -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $stderrPath -PathType Leaf) { $installerOutput += Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue }
            $installerText = ($installerOutput -join [Environment]::NewLine).Trim()
            if ($process.ExitCode -ne 0) {
                throw "winget-install.ps1 $ScriptVersion endete in Windows PowerShell 5.1 mit Exitcode $($process.ExitCode). Ausgabe: $installerText"
            }

            $registeredPackage = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Ok' } | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
            if ($registeredPackage.Count -eq 0) {
                $stagedPackage = @(Get-AppxPackage -AllUsers -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                    Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.InstallLocation) } |
                    Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
                if ($stagedPackage.Count -gt 0) {
                    Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop | Out-Null
                    $registeredPackage = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                        Where-Object { $_.Status -eq 'Ok' } | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
                }
            }
            if ($registeredPackage.Count -eq 0) { throw "winget-install.ps1 endete erfolgreich, aber App Installer ist danach für den Remoting-Benutzer nicht registriert. Ausgabe: $installerText" }

            $wingetPath = Join-Path ([string]$registeredPackage[0].InstallLocation) 'winget.exe'
            if (-not (Test-Path -LiteralPath $wingetPath -PathType Leaf)) {
                $wingetPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
            }
            if (-not (Test-Path -LiteralPath $wingetPath -PathType Leaf)) { throw 'winget-install.ps1 meldete Erfolg, aber winget.exe fehlt weiterhin.' }
            $versionOutput = (& $wingetPath --version 2>&1 | Out-String).Trim()
            $wingetExitCode = $LASTEXITCODE
            if ($wingetExitCode -ne 0 -or $versionOutput -notmatch '(?m)^\s*v?\d+\.\d+') {
                throw "WinGet besteht den Starttest nach der Installation nicht (Exitcode $wingetExitCode). Ausgabe: $versionOutput"
            }
            [pscustomobject]@{
                Success = $true
                ExitCode = [int]$process.ExitCode
                PowerShellVersion = [string]$PSVersionTable.PSVersion
                ScriptVersion = $ScriptVersion
                AppInstallerVersion = [string]$registeredPackage[0].Version
                WinGetPath = $wingetPath
                WinGetVersion = $versionOutput
                Output = $installerText
            }
        }
        finally {
            if (Test-Path -LiteralPath $taskRoot -PathType Container) {
                Remove-Item -LiteralPath $taskRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Der Block läuft lokal oder innerhalb der vorhandenen WinRM-Verbindung.
    # Er gibt ausschließlich strukturierte Daten zurück; Darstellung und Bericht
    # bleiben bei den aufrufenden Skripten.
    $packageScript = {

        param([string]$ExecutionMode, [bool]$UseWinget, [bool]$UseChocolatey, [bool]$RequestWinGetSourceReset = $false, [string]$ExcludedWinGetIds = '', [string]$ExcludedChocolateyIds = '', [bool]$SourcePackageRefreshPerformed = $false, [bool]$IncludeInteractiveUserUpdates = $true, [bool]$PreferPortableWinGet = $false, [bool]$UseJeaForMachineWingetUpdates = $false, [bool]$UseJeaForChocolateyUpdates = $false, [bool]$ConfirmWinGetSource = $false)

# BEGIN GENERATED DOWNLOAD CACHE
function Invoke-WindowsUpdateCachedDownload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][uri]$Uri,
        [string]$CacheRoot = (Join-Path $env:ProgramData 'WindowsUpdateAdm\DownloadCache'),
        [string]$DestinationPath,
        [long]$ExpectedBytes = 0,
        [string]$ExpectedSha256 = '',
        [ValidateRange(1,3600)][int]$IdleTimeoutSeconds = 120,
        [ValidateRange(1,86400)][int]$MaximumSeconds = 3600,
        [long]$MaximumBytes = 1073741824,
        [switch]$AllowHttpForTest,
        [switch]$CacheOnly,
        [scriptblock]$WriteLog
    )
    $ErrorActionPreference = 'Stop'
    if ($Uri.Scheme -ne 'https' -and -not ($AllowHttpForTest -and $Uri.IsLoopback -and $Uri.Scheme -eq 'http')) { throw 'Download erfordert HTTPS.' }
    if ($ExpectedBytes -lt 0 -or $MaximumBytes -lt 1 -or $ExpectedBytes -gt $MaximumBytes) { throw 'Ungültige erwartete Downloadgröße.' }
    if ($ExpectedSha256 -and $ExpectedSha256 -notmatch '^[a-fA-F0-9]{64}$') { throw 'Ungültige SHA256-Prüfsumme.' }
    $emit = {
        param($message)
        $line = '[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date),$message
        $progressPath = Join-Path $folder 'progress.log'
        if ((Test-Path -LiteralPath $progressPath) -and (Get-Item -LiteralPath $progressPath).Length -gt 1048576) { Move-Item -LiteralPath $progressPath -Destination ($progressPath + '.1') -Force }
        Add-Content -LiteralPath $progressPath -Value $line -Encoding UTF8
        if ($WriteLog) { & $WriteLog $line | Out-Null } else { Write-Verbose $line }
    }
    New-Item -ItemType Directory -Path $CacheRoot -Force | Out-Null
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Uri.AbsoluteUri))).Replace('-','').ToLowerInvariant() } finally { $sha.Dispose() }
    $folder = Join-Path $CacheRoot $key
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $file = Join-Path $folder 'payload.bin'
    $metadata = Join-Path $folder 'payload.json'
    $partial = Join-Path $folder 'payload.part'
    $lock = $null; $client = $null; $response = $null; $inputStream = $null; $outputStream = $null
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        # FileShare.None verhindert parallele Downloads desselben Artefakts.
        while (-not $lock) {
            try { $lock = [IO.File]::Open((Join-Path $folder 'download.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
            catch [IO.IOException] {
                if ($timer.Elapsed.TotalSeconds -ge $IdleTimeoutSeconds) { throw 'Downloadcache ist durch einen anderen Lauf belegt.' }
                Start-Sleep -Milliseconds 250
            }
        }
        if ((Test-Path -LiteralPath $file) -and (Test-Path -LiteralPath $metadata)) {
            try {
                $saved = [IO.File]::ReadAllText($metadata) | ConvertFrom-Json
                $length = (Get-Item -LiteralPath $file).Length
                $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
                if ($length -gt 0 -and $length -eq [long]$saved.Bytes -and $length -le $MaximumBytes -and
                    ($ExpectedBytes -eq 0 -or $length -eq $ExpectedBytes) -and $hash -eq [string]$saved.Sha256 -and
                    (-not $ExpectedSha256 -or $hash -eq $ExpectedSha256)) {
                    & $emit "Downloadcache gültig: $length Bytes; kein Download."
                    if ($DestinationPath) { Copy-Item -LiteralPath $file -Destination $DestinationPath -Force }
                    return [pscustomobject]@{Path=$file;Bytes=$length;Sha256=$hash;Cached=$true;Seconds=$timer.Elapsed.TotalSeconds}
                }
            } catch { & $emit 'Cacheprüfung fehlgeschlagen; Datei wird erneut beschafft.' }
        }
        if ($CacheOnly) { throw 'Geprüftes WinGet-Archiv fehlt im lokalen Cache.' }
        Add-Type -AssemblyName System.Net.Http
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AutomaticDecompression = [Net.DecompressionMethods]::None
        $client = [Net.Http.HttpClient]::new($handler)
        $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('Server-Update-Skripte')
        & $emit 'Download beginnt; HTTP-Kopfzeilen werden angefordert.'
        $request = $client.GetAsync($Uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        while (-not $request.Wait(250)) {
            if ($timer.Elapsed.TotalSeconds -ge [Math]::Min($IdleTimeoutSeconds,$MaximumSeconds)) { $client.CancelPendingRequests(); throw 'Zeitlimit beim Verbindungsaufbau.' }
        }
        $response = $request.GetAwaiter().GetResult()
        [void]$response.EnsureSuccessStatusCode()
        $finalUri = $response.RequestMessage.RequestUri
        if ($finalUri.Scheme -ne 'https' -and -not ($AllowHttpForTest -and $finalUri.IsLoopback -and $finalUri.Scheme -eq 'http')) { throw 'Downloadweiterleitung auf unverschlüsselte Verbindung abgelehnt.' }
        $httpBytes = if ($null -ne $response.Content.Headers.ContentLength) { [long]$response.Content.Headers.ContentLength } else { 0 }
        if ($httpBytes -gt $MaximumBytes -or ($ExpectedBytes -gt 0 -and $httpBytes -gt 0 -and $httpBytes -ne $ExpectedBytes)) { throw 'HTTP-Dateigröße stimmt nicht mit der erlaubten Größe überein.' }
        $total = if ($ExpectedBytes -gt 0) { $ExpectedBytes } else { $httpBytes }
        & $emit "HTTP-Antwort empfangen; erwartete Größe: $total Bytes (0 = unbekannt)."
        $inputStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $outputStream = [IO.File]::Open($partial,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::Read)
        $buffer = New-Object byte[] 131072
        $received = [long]0; $lastData = $timer.Elapsed.TotalSeconds; $lastLog = $lastData; $lastBytes = [long]0
        while ($true) {
            $read = $inputStream.ReadAsync($buffer,0,$buffer.Length)
            while (-not $read.Wait(250)) {
                if ($timer.Elapsed.TotalSeconds - $lastData -ge $IdleTimeoutSeconds) { throw "Downloadstillstand: $IdleTimeoutSeconds Sekunden ohne neue Daten; empfangen: $received Bytes." }
                if ($timer.Elapsed.TotalSeconds -ge $MaximumSeconds) { throw "Absolutes Downloadzeitlimit erreicht; empfangen: $received Bytes." }
            }
            $count = $read.GetAwaiter().GetResult()
            if ($count -eq 0) { break }
            $received += $count
            if ($received -gt $MaximumBytes -or ($total -gt 0 -and $received -gt $total)) { throw "Download überschreitet erlaubte Größe: $received Bytes." }
            $outputStream.Write($buffer,0,$count)
            $lastData = $timer.Elapsed.TotalSeconds
            if ($lastData -ge $MaximumSeconds) { throw "Absolutes Downloadzeitlimit erreicht; empfangen: $received Bytes." }
            if ($lastData - $lastLog -ge 10) {
                $speed = [Math]::Round(($received - $lastBytes) / ($lastData - $lastLog) / 1048576,2)
                & $emit "Download: $received / $total Bytes; $speed MiB/s; Laufzeit $([int]$lastData)s."
                $lastLog=$lastData; $lastBytes=$received
            }
        }
        $outputStream.Dispose(); $outputStream=$null
        if ($received -eq 0 -or ($total -gt 0 -and $received -ne $total)) { throw "Download unvollständig: $received / $total Bytes." }
        & $emit "Download beendet: $received Bytes; SHA256-Prüfung beginnt."
        $hash = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash
        if ($ExpectedSha256 -and $hash -ne $ExpectedSha256) { throw 'Download-Prüfsumme stimmt nicht.' }
        if (Test-Path -LiteralPath $file) { [IO.File]::Replace($partial,$file,[Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($partial,$file) }
        @{Bytes=$received;Sha256=$hash;CompletedUtc=[DateTime]::UtcNow.ToString('o')} | ConvertTo-Json | Set-Content -LiteralPath $metadata -Encoding UTF8
        & $emit "Downloadcache übernommen; Dauer $([int]$timer.Elapsed.TotalSeconds)s."
        if ($DestinationPath) { Copy-Item -LiteralPath $file -Destination $DestinationPath -Force }
        return [pscustomobject]@{Path=$file;Bytes=$received;Sha256=$hash;Cached=$false;Seconds=$timer.Elapsed.TotalSeconds}
    } finally {
        if ($outputStream) { $outputStream.Dispose() }
        if ($inputStream) { $inputStream.Dispose() }
        if ($response) { $response.Dispose() }
        if ($client) { $client.Dispose() }
        if ($lock) { $lock.Dispose() }
        $timer.Stop()
    }
}
# END GENERATED DOWNLOAD CACHE

        # Remoting kann ein nicht vorhandenes 8.3-Profil oder Arbeitsverzeichnis
        # übernehmen. Nur einen tatsächlich vorhandenen SID-Profilpfad verwenden.
        Set-Location -LiteralPath $env:WINDIR -ErrorAction Stop
        $profilePath = ''
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $profileKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $sid
        $profileData = Get-ItemProperty -LiteralPath $profileKey -ErrorAction SilentlyContinue
        if ($profileData -and $profileData.PSObject.Properties['ProfileImagePath']) {
            $profilePath = [Environment]::ExpandEnvironmentVariables([string]$profileData.ProfileImagePath)
            if ([IO.Directory]::Exists($profilePath)) {
                $oldProfile = $env:USERPROFILE
                $env:USERPROFILE = $profilePath
                foreach ($envName in @('LOCALAPPDATA','APPDATA','TEMP','TMP')) {
                    $value = [Environment]::GetEnvironmentVariable($envName)
                    if ($oldProfile -and $value -and ($value.Equals($oldProfile, [StringComparison]::OrdinalIgnoreCase) -or $value.StartsWith($oldProfile.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))) {
                        [Environment]::SetEnvironmentVariable($envName, $profilePath + $value.Substring($oldProfile.Length))
                    }
                }
            }
        }
        if ($profilePath -and [IO.Directory]::Exists($profilePath)) {
            $localData = [IO.Path]::Combine($profilePath, 'AppData', 'Local')
            $roamingData = [IO.Path]::Combine($profilePath, 'AppData', 'Roaming')
            if (-not [IO.Directory]::Exists($env:LOCALAPPDATA) -and [IO.Directory]::Exists($localData)) { $env:LOCALAPPDATA = $localData }
            if (-not [IO.Directory]::Exists($env:APPDATA) -and [IO.Directory]::Exists($roamingData)) { $env:APPDATA = $roamingData }
            foreach ($name in @('TEMP','TMP')) {
                $path = [Environment]::GetEnvironmentVariable($name)
                if (-not [IO.Directory]::Exists($path) -and [IO.Directory]::Exists($localData)) {
                    $validTemp = [IO.Path]::Combine($localData, 'Temp')
                    [void][IO.Directory]::CreateDirectory($validTemp)
                    [Environment]::SetEnvironmentVariable($name, $validTemp)
                }
            }
        }
        function Invoke-WinGetCurrentUserAppxTask {
            param(
                [Parameter(Mandatory)][string]$ScriptText,
                [ValidateRange(30, 1800)][int]$TimeoutSeconds = 600,
                [Parameter(Mandatory)][string]$Purpose
            )
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $userName = [string]$identity.Name
            if ([string]::IsNullOrWhiteSpace($userName) -or $userName -match '^NT AUTHORITY\\SYSTEM$') {
                throw "AppX-Benutzeraufgabe für '$Purpose' benötigt ein konkretes Benutzerkonto; erkannt: '$userName'."
            }

            $taskName = 'WindowsUpdateAdm-WinGetAppX-' + [guid]::NewGuid().ToString('N')
            $taskRoot = Join-Path ([IO.Path]::GetTempPath()) $taskName
            $resultPath = Join-Path $taskRoot 'result.json'
            $taskScriptPath = Join-Path $taskRoot 'worker.ps1'
            $taskRegistered = $false
            try {
                New-Item -Path $taskRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
                $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress -InputObject @{
                    ScriptText = $ScriptText
                    ResultPath = $resultPath
                })))
                $worker = @'
$ErrorActionPreference = 'Stop'
$payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) | ConvertFrom-Json
$response = [ordered]@{ Success = $false; Output = ''; Error = '' }
try {
    $captured = @(& ([scriptblock]::Create([string]$payload.ScriptText)) *>&1)
    $response.Output = ($captured | Out-String -Width 300).Trim()
    $response.Success = $true
} catch {
    $response.Error = $_.Exception.ToString()
    $response.Output = (@($response.Output, ($_.ErrorDetails.Message), ($_.Exception.Message)) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -join [Environment]::NewLine
}
try {
    [IO.File]::WriteAllText([string]$payload.ResultPath, ($response | ConvertTo-Json -Compress -Depth 4), [Text.UTF8Encoding]::new($false))
} catch { exit 2 }
if (-not $response.Success) { exit 1 }
'@ -replace '__PAYLOAD__', $payload
                [IO.File]::WriteAllText($taskScriptPath, $worker, [Text.UTF8Encoding]::new($false))
                $powershellPath = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $action = New-ScheduledTaskAction -Execute $powershellPath -Argument ('-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $taskScriptPath)

                # Wenn das Remoting-Konto angemeldet ist, muss AppX im interaktiven
                # Profil registrieren (der auf SRVTS01 nachgewiesene PLM-Fall).
                # Ohne Sitzung wird dieselbe Identität als S4U-Aufgabe verwendet;
                # die Nutzlast liegt lokal, daher braucht die Aufgabe keinen Netzzugriff.
                $hasInteractiveSession = $false
                try {
                    $processes = @(Get-Process -Name explorer -IncludeUserName -ErrorAction Stop)
                    $hasInteractiveSession = @($processes | Where-Object { [string]$_.UserName -ieq $userName }).Count -gt 0
                } catch { }
                $logonType = if ($hasInteractiveSession) { 'Interactive' } else { 'S4U' }
                $principal = New-ScheduledTaskPrincipal -UserId $userName -LogonType $logonType -RunLevel Highest
                $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
                Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
                $taskRegistered = $true
                Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
                $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
                while (-not (Test-Path -LiteralPath $resultPath -PathType Leaf) -and (Get-Date) -lt $deadline) {
                    Start-Sleep -Milliseconds 500
                }
                if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
                    $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
                    $lastResult = if ($taskInfo) { "; LastTaskResult=$($taskInfo.LastTaskResult)" } else { '' }
                    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
                    throw "AppX-Aufgabe '$Purpose' unter '$userName' (Anmeldetyp $logonType) lieferte nach $TimeoutSeconds Sekunden kein Ergebnis$lastResult."
                }
                $response = Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                if (-not $response.Success) {
                    throw "AppX-Aufgabe '$Purpose' unter '$userName' (Anmeldetyp $logonType) fehlgeschlagen: $([string]$response.Error) $([string]$response.Output)"
                }
                return [pscustomobject]@{ UserName = $userName; LogonType = $logonType; Output = [string]$response.Output }
            }
            finally {
                if ($taskRegistered) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
                if (Test-Path -LiteralPath $taskRoot -PathType Container) { Remove-Item -LiteralPath $taskRoot -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }

        function Invoke-WindowsUpdateHiddenProcess {
            param(
                [Parameter(Mandatory)][string]$Path,
                [string[]]$Arguments = @(),
                [ValidateRange(1, 300)][int]$TimeoutSeconds = 180
            )
            $quotedArguments = foreach ($argument in $Arguments) {
                $value = [string]$argument
                if ($value -match '[\s"]') { '"' + $value.Replace('"', '\"') + '"' } else { $value }
            }
            $startInfo = [Diagnostics.ProcessStartInfo]::new()
            $startInfo.FileName = $Path
            $startInfo.Arguments = $quotedArguments -join ' '
            $startInfo.WorkingDirectory = Split-Path -Parent $Path
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $startInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $process = [Diagnostics.Process]::new()
            try {
                $process.StartInfo = $startInfo
                if (-not $process.Start()) { throw "Prozess konnte nicht gestartet werden: $Path" }
                $stdoutTask = $process.StandardOutput.ReadToEndAsync()
                $stderrTask = $process.StandardError.ReadToEndAsync()
                if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
                    try { $process.Kill() } catch { }
                    throw "Prozess überschritt das Zeitlimit von $TimeoutSeconds Sekunden: $Path"
                }
                $process.WaitForExit()
                $output = @($stdoutTask.GetAwaiter().GetResult(), $stderrTask.GetAwaiter().GetResult()) |
                    Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
                [pscustomobject]@{ ExitCode = [int]$process.ExitCode; Output = ($output -join [Environment]::NewLine).Trim() }
            }
            finally { $process.Dispose() }
        }

        function Invoke-WingetRunspaceWithTimeout {
            param(
                [Parameter(Mandatory)][scriptblock]$ScriptBlock,
                [object[]]$ArgumentList = @(),
                [ValidateRange(1, 300)][int]$TimeoutSeconds = 60
            )
            $runspace = $null
            $worker = $null
            $asyncResult = $null
            try {
                # Start-Job startet für jede Abfrage einen eigenen powershell.exe-
                # Prozess; genau diese Konsolen blitzen im interaktiven Lauf auf.
                # Ein eigener Runspace hält die Abfrage im aktuellen Prozess.
                $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
                $runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
                $runspace.Open()
                $worker = [System.Management.Automation.PowerShell]::Create()
                $worker.Runspace = $runspace
                [void]$worker.AddScript('Set-Location -LiteralPath $env:WINDIR -ErrorAction Stop')
                [void]$worker.AddStatement()
                [void]$worker.AddScript($ScriptBlock.ToString())
                foreach ($argument in $ArgumentList) { [void]$worker.AddArgument($argument) }
                $asyncResult = $worker.BeginInvoke()
                if (-not $asyncResult.AsyncWaitHandle.WaitOne($TimeoutSeconds * 1000)) {
                    $worker.Stop()
                    throw [System.TimeoutException]::new("WinGet-Abfrage hat das Zeitlimit von $TimeoutSeconds Sekunden überschritten.")
                }
                $results = @($worker.EndInvoke($asyncResult))
                if ($worker.HadErrors -and $worker.Streams.Error.Count -gt 0) {
                    throw [System.InvalidOperationException]::new([string]$worker.Streams.Error[0])
                }
                return $results
            }
            finally {
                if ($asyncResult -and $asyncResult.AsyncWaitHandle) { $asyncResult.AsyncWaitHandle.Close() }
                if ($worker) { $worker.Dispose() }
                if ($runspace) { $runspace.Dispose() }
            }
        }

        # Winget ist eine benutzerbezogene App-Installer-Anwendung. Im
        # LocalSystem-Kontext ist es nicht zuverlässig verfügbar und darf dort
        # daher weder gesucht noch ausgeführt werden.
        $isSystemContext = [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem

        function Resolve-WingetExecutable {
            if (-not [string]::IsNullOrWhiteSpace([string]$script:WindowsUpdatePortableWinGetPath) -and
                (Test-Path -LiteralPath $script:WindowsUpdatePortableWinGetPath -PathType Leaf -ErrorAction SilentlyContinue)) {
                return [string]$script:WindowsUpdatePortableWinGetPath
            }
            # Bevorzugt die EXE aus dem für diesen Benutzer registrierten
            # App-Installer-Paket. Der WindowsApps-App-Ausführungsalias kann
            # veraltet sein oder auf eine andere Paketversion zeigen.
            $registeredPackages = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Ok' -and -not [string]::IsNullOrWhiteSpace([string]$_.InstallLocation) } |
                Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending)
            foreach ($registeredPackage in $registeredPackages) {
                $registeredExecutable = Join-Path ([string]$registeredPackage.InstallLocation) 'winget.exe'
                if (Test-Path -LiteralPath $registeredExecutable -PathType Leaf -ErrorAction SilentlyContinue) {
                    return $registeredExecutable
                }
            }

            # Falls das Paket für den Benutzer nicht registriert ist, die
            # installierten WindowsApps-Pfade nach Paketversion durchsuchen.
            $programFilesRoots = @('C:\Program Files', $env:ProgramFiles) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique
            $installedCandidates = @()
            foreach ($programFilesRoot in $programFilesRoots) {
                $patterns = @()
                $patterns += Join-Path $programFilesRoot 'WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe'
                # Neuere bzw. paketierte Layouts verwenden Unterordner für Version und Architektur.
                $patterns += Join-Path $programFilesRoot 'WindowsApps\Microsoft.DesktopAppInstaller\*\winget.exe'
                $patterns += Join-Path $programFilesRoot 'WindowsApps\Microsoft.DesktopAppInstaller\*\*\winget.exe'
                foreach ($pattern in $patterns) {
                    $paths = if ($pattern -match '[*?]') {
                        @(Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
                    } elseif (Test-Path -LiteralPath $pattern -PathType Leaf -ErrorAction SilentlyContinue) {
                        @($pattern)
                    } else { @() }
                    foreach ($candidatePath in $paths) {
                        $candidateItem = Get-Item -LiteralPath $candidatePath -ErrorAction SilentlyContinue
                        if (-not $candidateItem) { continue }
                        $versionMatch = [regex]::Match($candidatePath, 'Microsoft\.DesktopAppInstaller_(?<Version>\d+(?:\.\d+){1,3})_')
                        $candidateVersion = if ($versionMatch.Success) { try { [version]$versionMatch.Groups['Version'].Value } catch { [version]'0.0' } } else { [version]'0.0' }
                        $installedCandidates += [pscustomobject]@{
                            Path = $candidatePath
                            Version = $candidateVersion
                            LastWriteTime = $candidateItem.LastWriteTime
                        }
                    }
                }
            }
            $bestInstalledCandidate = @($installedCandidates | Sort-Object Version, LastWriteTime -Descending | Select-Object -First 1)
            if ($bestInstalledCandidate.Count -gt 0 -and
                (Test-Path -LiteralPath $bestInstalledCandidate[0].Path -PathType Leaf -ErrorAction SilentlyContinue)) {
                return [string]$bestInstalledCandidate[0].Path
            }

            # Alias bzw. PATH nur als letzte Rückfalloption verwenden.
            $command = Get-Command winget -ErrorAction SilentlyContinue
            if ($command -and -not [string]::IsNullOrWhiteSpace([string]$command.Source) -and
                (Test-Path -LiteralPath ([string]$command.Source) -PathType Leaf -ErrorAction SilentlyContinue)) {
                return [string]$command.Source
            }
            if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
                $aliasPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
                if (Test-Path -LiteralPath $aliasPath -PathType Leaf -ErrorAction SilentlyContinue) { return $aliasPath }
            }
            return $null
        }

        function Get-WinGetPortableClientFromGitHub {
            # WinGet kann auf Server 2019 experimentell aus einem entpackten
            # GitHub-MSIX-Bundle ausgeführt werden. Die Releaseversion und ein
            # optionaler SHA-256-Wert kommen dynamisch aus GitHub-Metadaten.
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            try {
                $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/winget-cli/releases/latest' `
                    -Headers @{ 'User-Agent' = 'Server-Update-Skripte'; Accept = 'application/vnd.github+json' } `
                    -TimeoutSec 8 -ErrorAction Stop
            } catch {
                $onlineError = $_.Exception.Message
                try {
                    $latest = Invoke-WebRequest -Uri 'https://github.com/microsoft/winget-cli/releases/latest' -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
                    $releaseUri = if ($latest.BaseResponse.PSObject.Properties['ResponseUri']) { [uri]$latest.BaseResponse.ResponseUri } else { [uri]$latest.BaseResponse.RequestMessage.RequestUri }
                    if ($releaseUri.Host -ne 'github.com' -or $releaseUri.AbsolutePath -notmatch '^/microsoft/winget-cli/releases/tag/(v[0-9][A-Za-z0-9._-]*)$') { throw 'Unerwartete Release-Weiterleitung.' }
                    $tag = $Matches[1]
                    $release = [pscustomobject]@{ tag_name=$tag; assets=@(
                        foreach ($name in @('Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle','DesktopAppInstaller_Dependencies.zip')) {
                            [pscustomobject]@{name=$name; browser_download_url="https://github.com/microsoft/winget-cli/releases/download/$tag/$name"; digest=''}
                        }
                    ) }
                } catch {
                foreach ($fallbackRoot in @((Join-Path $env:LOCALAPPDATA 'WindowsUpdateAdm\WinGetPortable'), (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules\JEA_Updates\WinGetPortable'))) {
                    if (-not [IO.Directory]::Exists($fallbackRoot)) { continue }
                    foreach ($candidate in [IO.Directory]::EnumerateFiles($fallbackRoot, 'winget.exe', [IO.SearchOption]::AllDirectories)) {
                        try {
                            $signature = Get-AuthenticodeSignature -FilePath $candidate -ErrorAction Stop
                            if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation(?:,|$)') { continue }
                            $probe = Invoke-WindowsUpdateHiddenProcess -Path $candidate -Arguments @('--version') -TimeoutSeconds 10
                            if ($probe.ExitCode -eq 0 -and $probe.Output -match '(?m)^\s*v?(\d+\.\d+[.\d]*)\s*$') {
                                return [pscustomobject]@{Path=$candidate;Version=$Matches[1];ReleaseTag=$Matches[1];Cached=$true;OfflineCache=$true;OnlineDiagnostic=$onlineError}
                            }
                        } catch { }
                    }
                }
                throw "GitHub-Releaseabfrage fehlgeschlagen und keine signaturgeprüfte startfähige CLI im Cache gefunden: $onlineError"
                }
            }
            $releaseTag = [string]$release.tag_name
            if ([string]::IsNullOrWhiteSpace($releaseTag)) { throw 'GitHub lieferte keinen Tag für das aktuelle WinGet-Release.' }
            $asset = @($release.assets | Where-Object {
                [string]$_.name -eq 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'
            } | Select-Object -First 1)
            if ($asset.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$asset[0].browser_download_url)) {
                throw "GitHub-Release '$releaseTag' enthält nicht das erwartete App-Installer-MSIX-Bundle."
            }

            $safeTag = [regex]::Replace($releaseTag, '[^A-Za-z0-9._-]', '_')
            $cacheRoot = Join-Path $env:LOCALAPPDATA 'WindowsUpdateAdm\WinGetPortable'
            $packageRoot = Join-Path $cacheRoot $safeTag
            $cachedExecutable = @(Get-ChildItem -LiteralPath $packageRoot -Filter winget.exe -File -Recurse -ErrorAction SilentlyContinue | Where-Object {
                if ($_.FullName -match '^(?<Generation>.*[\\/]generation-[a-f0-9]{32})[\\/]') {
                    Test-Path -LiteralPath (Join-Path $Matches.Generation '.ready') -PathType Leaf
                } else { $true }
            } | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
            if ($cachedExecutable.Count -eq 0) {
                $protectedRoot = [IO.Path]::Combine($env:ProgramFiles, 'WindowsPowerShell', 'Modules', 'JEA_Updates', 'WinGetPortable', $safeTag)
                if ([IO.Directory]::Exists($protectedRoot)) {
                    $cachedExecutable = @([IO.Directory]::EnumerateFiles($protectedRoot, 'winget.exe', [IO.SearchOption]::AllDirectories) | ForEach-Object { [IO.FileInfo]::new($_) } | Select-Object -First 1)
                }
            }
            if ($cachedExecutable.Count -gt 0) {
                try {
                    $cachedSignature = Get-AuthenticodeSignature -FilePath $cachedExecutable[0].FullName -ErrorAction Stop
                    if ($cachedSignature.Status -ne 'Valid' -or $cachedSignature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation(?:,|$)') { throw 'Portable CLI im Cache hat keine gültige Microsoft-Signatur.' }
                    $cachedProbe = Invoke-WindowsUpdateHiddenProcess -Path $cachedExecutable[0].FullName -Arguments @('--version') -TimeoutSeconds 30
                    if ([int]$cachedProbe.ExitCode -eq 0 -and [string]$cachedProbe.Output -match '(?m)^\s*v?\d+\.\d+') {
                        return [pscustomobject]@{ Path = $cachedExecutable[0].FullName; Version = $releaseTag; ReleaseTag = $releaseTag; Cached = $true }
                    }
                }
                catch { }
                # Vorhandene Kopien können noch von einem früheren Worker verwendet werden.
                # Deshalb nie den gemeinsam genutzten Releaseordner löschen.
            }

            # Neue Generation separat aufbauen; vorhandene Generationen bleiben unverändert.
            $packageRoot = Join-Path $packageRoot ('generation-' + [guid]::NewGuid().ToString('N'))
            $workingRoot = Join-Path ([IO.Path]::GetTempPath()) ('WindowsUpdate-WinGet-Portable-' + [guid]::NewGuid().ToString('N'))
            $bundlePath = Join-Path $workingRoot 'DesktopAppInstaller.msixbundle'
            $packagePath = Join-Path $workingRoot 'AppInstaller_x64.msix'
            try {
                New-Item -Path $workingRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
                $downloadSize = if ($asset[0].PSObject.Properties['size']) { [long]$asset[0].size } else { 0 }
                $downloadHash = ([string]$asset[0].digest -replace '^sha256:','')
                Invoke-WindowsUpdateCachedDownload -Uri ([uri]$asset[0].browser_download_url) -DestinationPath $bundlePath -ExpectedBytes $downloadSize -ExpectedSha256 $downloadHash -MaximumSeconds 1200 -WriteLog { param($line) [Console]::Out.WriteLine($line) } | Out-Null
                if ((Get-Item -LiteralPath $bundlePath -ErrorAction Stop).Length -le 0) { throw 'Das GitHub-MSIX-Bundle ist leer.' }

                Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
                $bundleArchive = [IO.Compression.ZipFile]::OpenRead($bundlePath)
                try {
                    $x64Package = @($bundleArchive.Entries | Where-Object {
                        [IO.Path]::GetFileName([string]$_.FullName) -match '(?i)^AppInstaller_x64\.msix$'
                    } | Select-Object -First 1)
                    if ($x64Package.Count -eq 0) {
                        $availablePackages = @($bundleArchive.Entries | Where-Object {
                            [IO.Path]::GetExtension([string]$_.FullName) -in '.msix', '.appx'
                        } | ForEach-Object FullName)
                        throw "Das GitHub-Bundle enthält kein x64-App-Installer-Paket. Enthalten: $($availablePackages -join ', ')"
                    }
                    $inputStream = $x64Package[0].Open()
                    try {
                        $outputStream = [IO.File]::Create($packagePath)
                        try { $inputStream.CopyTo($outputStream) } finally { $outputStream.Dispose() }
                    } finally { $inputStream.Dispose() }
                }
                finally { $bundleArchive.Dispose() }

                # $packageRoot gehört ausschließlich diesem Vorbereitungsversuch.
                New-Item -Path $packageRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
                [IO.Compression.ZipFile]::ExtractToDirectory($packagePath, $packageRoot)
                $extractedExecutable = @(Get-ChildItem -LiteralPath $packageRoot -Filter winget.exe -File -Recurse -ErrorAction Stop | Select-Object -First 1)
                if ($extractedExecutable.Count -eq 0) { throw 'Das entpackte GitHub-App-Installer-Paket enthält keine winget.exe.' }

                $dependencyAsset = @($release.assets | Where-Object name -eq 'DesktopAppInstaller_Dependencies.zip')
                if ($dependencyAsset.Count -ne 1) { throw 'Microsoft-Abhängigkeiten fehlen.' }
                $dependencyHash = ''
                if ([string]$dependencyAsset[0].digest -match '^sha256:([a-fA-F0-9]{64})$') { $dependencyHash = $Matches[1] }
                $dependencyUri = [uri]$dependencyAsset[0].browser_download_url
                if ($dependencyUri.Scheme -ne 'https' -or $dependencyUri.Host -ne 'github.com' -or $dependencyUri.AbsolutePath -notlike '/microsoft/winget-cli/releases/download/*') { throw 'Ungültige Abhängigkeitsquelle.' }
                $dependencyZip = Join-Path $workingRoot 'Dependencies.zip'
                $dependencySize = if ($dependencyAsset[0].PSObject.Properties['size']) { [long]$dependencyAsset[0].size } else { 0 }
                Invoke-WindowsUpdateCachedDownload -Uri $dependencyUri -DestinationPath $dependencyZip -ExpectedBytes $dependencySize -ExpectedSha256 $dependencyHash -MaximumSeconds 1200 -WriteLog { param($line) [Console]::Out.WriteLine($line) } | Out-Null
                if ($dependencyHash -and (Get-FileHash -LiteralPath $dependencyZip -Algorithm SHA256).Hash -ine $dependencyHash) { throw 'Abhängigkeitsprüfsumme stimmt nicht.' }
                $dependencyRoot = Join-Path $workingRoot 'Dependencies'
                Expand-Archive -LiteralPath $dependencyZip -DestinationPath $dependencyRoot -ErrorAction Stop
                foreach ($dependencyPackage in @(Get-ChildItem -LiteralPath $dependencyRoot -Recurse -File | Where-Object { $_.Extension -in '.appx','.msix' -and $_.FullName -match '[\\/]x64[\\/]' })) {
                    $dllRoot = Join-Path $workingRoot ([guid]::NewGuid().ToString('N'))
                    [IO.Compression.ZipFile]::ExtractToDirectory($dependencyPackage.FullName, $dllRoot)
                    foreach ($dll in @(Get-ChildItem -LiteralPath $dllRoot -Recurse -Filter '*.dll' -File)) {
                        $dllSignature = Get-AuthenticodeSignature -FilePath $dll.FullName -ErrorAction Stop
                        if ($dllSignature.Status -ne 'Valid' -or $dllSignature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation(?:,|$)') { throw "Ungültige Microsoft-Signatur: $($dll.Name)" }
                        $destination = Join-Path (Split-Path -Parent $extractedExecutable[0].FullName) $dll.Name
                        if (-not (Test-Path -LiteralPath $destination)) { Copy-Item -LiteralPath $dll.FullName -Destination $destination -ErrorAction Stop }
                    }
                }
                $packageVersion = $releaseTag
                $manifestPath = Join-Path $packageRoot 'AppxManifest.xml'
                if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
                    [xml]$manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop
                    $identity = $manifest.SelectSingleNode("//*[local-name()='Identity']")
                    if ($identity -and -not [string]::IsNullOrWhiteSpace([string]$identity.Version)) { $packageVersion = [string]$identity.Version }
                }
                if ([string]$asset[0].digest -match '^sha256:(?<Hash>[0-9a-fA-F]{64})$') {
                    $expectedHash = $Matches.Hash
                    $actualHash = (Get-FileHash -LiteralPath $bundlePath -Algorithm SHA256 -ErrorAction Stop).Hash
                    if ($actualHash -ine $expectedHash) { throw 'Die Bundle-Prüfsumme weicht vom dynamischen GitHub-Release-Metadatum ab.' }
                }
                $exeSignature = Get-AuthenticodeSignature -FilePath $extractedExecutable[0].FullName -ErrorAction Stop
                if ($exeSignature.Status -ne 'Valid' -or $exeSignature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation(?:,|$)') { throw 'Neue portable CLI hat keine gültige Microsoft-Signatur.' }
                $newProbe = Invoke-WindowsUpdateHiddenProcess -Path $extractedExecutable[0].FullName -Arguments @('--version') -TimeoutSeconds 30
                if ($newProbe.ExitCode -ne 0 -or $newProbe.Output -notmatch '(?m)^\s*v?\d+\.\d+') { throw 'Neue portable CLI besteht den Starttest nicht.' }
                [IO.File]::WriteAllText((Join-Path $packageRoot '.ready'), $packageVersion, [Text.UTF8Encoding]::new($false))
                return [pscustomobject]@{ Path = $extractedExecutable[0].FullName; Version = $packageVersion; ReleaseTag = $releaseTag; Cached = $false }
            }
            catch {
                if (Test-Path -LiteralPath $packageRoot) { Remove-Item -LiteralPath $packageRoot -Recurse -Force -ErrorAction SilentlyContinue }
                throw
            }
            finally {
                if (Test-Path -LiteralPath $workingRoot) { Remove-Item -LiteralPath $workingRoot -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }

        function Ensure-WinGetSourcePackageForCurrentUser {
            param([switch]$Refresh, [switch]$RepairStaleSource)
            # Quelle online im Remoting-Kontext beschaffen, AppX danach aber
            # in einer kurzlebigen Aufgabe unter demselben Benutzer registrieren.
            # So wird der auf SRVTS01 beobachtete PLM-Zugriff aus wsmprovhost vermieden.
            $registered = @(Get-AppxPackage -Name Microsoft.Winget.Source -ErrorAction Stop |
                Where-Object { $_.Status -eq 'Ok' } | Sort-Object { [version]$_.Version } -Descending)
            $sourcePath = $null
            $cleanupDiagnostic = ''
            $sourceChanged = $false
            $sourceRefreshed = $false
            $sourceRepaired = $false
            $registrationTaskResult = $null
            try {
                if ($registered.Count -eq 0 -or $Refresh) {
                    $sourceWasRegistered = $registered.Count -gt 0
                    $sourcePath = Join-Path $env:TEMP ('winget-source-{0}.msix' -f [guid]::NewGuid().ToString('N'))
                    Invoke-WebRequest -Uri 'https://cdn.winget.microsoft.com/cache/source2.msix' `
                        -OutFile $sourcePath -UseBasicParsing -ErrorAction Stop

                    $shouldRegister = -not $sourceWasRegistered
                    if ($sourceWasRegistered) {
                        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
                        $archive = [System.IO.Compression.ZipFile]::OpenRead($sourcePath)
                        try {
                            $manifestEntry = $archive.GetEntry('AppxManifest.xml')
                            if (-not $manifestEntry) { throw 'Das WinGet-Quellenpaket enthält kein AppxManifest.xml.' }
                            $manifestReader = [System.IO.StreamReader]::new($manifestEntry.Open())
                            try { $manifest = [xml]$manifestReader.ReadToEnd() }
                            finally { $manifestReader.Dispose() }
                            $downloadVersion = [version]$manifest.Package.Identity.Version
                        } finally { $archive.Dispose() }
                        $installedVersion = [version]$registered[0].Version
                        $shouldRegister = ($downloadVersion -gt $installedVersion) -or [bool]$RepairStaleSource
                    }

                    if ($shouldRegister) {
                        $quotedSourcePath = "'" + $sourcePath.Replace("'", "''") + "'"
                        $quotedWingetPath = "'" + ([string]$wingetPath).Replace("'", "''") + "'"
                        $sourceTaskScript = if ($RepairStaleSource -and $sourceWasRegistered) {
@"
`$ErrorActionPreference = 'Stop'
`$existingSource = @(Get-AppxPackage -Name Microsoft.Winget.Source -ErrorAction Stop)
foreach (`$package in `$existingSource) { Remove-AppxPackage -Package `$package.PackageFullName -ErrorAction Stop }
Add-AppxPackage -Path $quotedSourcePath -ErrorAction Stop
`$sourceUpdateOutput = @(& $quotedWingetPath source update --name winget --disable-interactivity 2>&1)
`$sourceUpdateExitCode = `$LASTEXITCODE
`$sourceUpdateText = (`$sourceUpdateOutput | Out-String -Width 300).Trim()
if (`$sourceUpdateExitCode -ne 0 -or `$sourceUpdateText -match '(?im)^\s*(?:Abgebrochen|Cancelled)\s*$|Fehler beim Versuch, die Quelle zu aktualisieren|Failed when attempting to update source') {
    throw "Gezielter WinGet-Quellenrefresh fehlgeschlagen (Exitcode `$sourceUpdateExitCode): `$sourceUpdateText"
}
`$sourceDetailsOutput = @(& $quotedWingetPath source list --name winget --disable-interactivity 2>&1)
`$sourceDetailsExitCode = `$LASTEXITCODE
`$sourceDetailsText = (`$sourceDetailsOutput | Out-String -Width 300).Trim()
if (`$sourceDetailsExitCode -ne 0 -or `$sourceDetailsText -match '(?im)^\s*(?:Updated|Aktualisiert|SourceListUpdated)\s*:?\s+(?:Never|Nie)\s*$') {
    throw "WinGet-Quelle meldet nach Neuinstallation weiterhin 'Aktualisiert: Nie' (Exitcode `$sourceDetailsExitCode): `$sourceDetailsText"
}
"Quellenpaket V2 gezielt entfernt und mit Version $downloadVersion neu registriert. Quellenupdate: `$sourceUpdateText`n`$sourceDetailsText"
"@
                        } else {
@"
`$ErrorActionPreference = 'Stop'
Add-AppxPackage -Path $quotedSourcePath -ErrorAction Stop
"@
                        }
                        $registrationTaskResult = Invoke-WinGetCurrentUserAppxTask -Purpose $(if ($RepairStaleSource) { 'WinGet-Quellenpaket V2 gezielt reparieren' } else { 'WinGet-Quellenpaket registrieren' }) -ScriptText $sourceTaskScript
                        $registered = @(Get-AppxPackage -Name Microsoft.Winget.Source -ErrorAction Stop |
                            Where-Object { $_.Status -eq 'Ok' } | Sort-Object { [version]$_.Version } -Descending)
                        if ($registered.Count -eq 0) { throw 'Quellenpaket wurde nach der Benutzeraufgabe nicht registriert.' }
                        $sourceChanged = $true
                        $sourceRefreshed = $sourceWasRegistered
                        $sourceRepaired = [bool]($RepairStaleSource -and $sourceWasRegistered)
                    }
                }
                if ($registered.Count -eq 0) { throw 'WinGet-Quellenpaket ist für den Remoting-Benutzer nicht registriert.' }
                $marker = '__WINGETSOURCE__SUCCESS|{0}|{1}|{2}' -f [string]$registered[0].Version, $sourceChanged, $sourceRefreshed
            }
            finally {
                # FileSystemProvider kann trotz absolutem Pfad am ungültigen
                # Kurzprofil scheitern. Nur die eigene Download-Datei per .NET entfernen.
                if ($sourcePath) {
                    try { [IO.File]::Delete($sourcePath) }
                    catch { $cleanupDiagnostic = $_.Exception.ToString() }
                }
            }
            return [pscustomobject]@{
                CleanupDiagnostic = $cleanupDiagnostic
                Changed = $sourceChanged
                Repaired = $sourceRepaired
                Version = [string]$registered[0].Version
                Refreshed = $sourceRefreshed
                Output = $marker
                UserName = if ($registrationTaskResult) { [string]$registrationTaskResult.UserName } else { [string][Security.Principal.WindowsIdentity]::GetCurrent().Name }
                LogonType = if ($registrationTaskResult) { [string]$registrationTaskResult.LogonType } else { '' }
            }
        }

        function Test-WingetExecutable {
            param([string]$Path, [switch]$FreshPowerShell)
            if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                return [PSCustomObject]@{ Works = $false; Output = 'winget.exe wurde nicht gefunden.' }
            }
            try {
                if ($FreshPowerShell) {
                    # Ein Kindprozess liest nach einer Reparatur die aktualisierte
                    # Umgebung neu ein; der Pfad wird dabei trotzdem explizit übergeben.
                    $shellPath = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
                    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @{ Path = $Path; WorkingDirectory = (Split-Path -Parent $Path) } -Compress)))
                    $childSource = @'
$data = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) | ConvertFrom-Json
$wingetArguments = @($data.Arguments)
Set-Location -LiteralPath $data.WorkingDirectory
& $data.Path --version 2>&1
exit $LASTEXITCODE
'@ -replace '__PAYLOAD__', $payload
                    $encodedChild = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childSource))
                    $output = (& $shellPath -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedChild 2>&1 | Out-String -Width 300).Trim()
                    $exitCode = $LASTEXITCODE
                } else {
                    Push-Location -LiteralPath (Split-Path -Parent $Path)
                    try {
                    $output = (& $Path --version 2>&1 | Out-String -Width 300).Trim()
                    $exitCode = $LASTEXITCODE
                    } finally { Pop-Location }
                }
                $works = $exitCode -eq 0 -and $output -match '(?m)^\s*v?\d+\.\d+'
                if ($works) { return [PSCustomObject]@{ Works = $true; Output = "ExitCode=$exitCode; Ausgabe=$output" } }
                $failureSummary = if ($output -match '(?i)(Zugriff verweigert|Access is denied|access denied)') {
                    'Zugriff auf winget.exe verweigert.'
                } else {
                    @($output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1) -join ''
                }
                if ([string]::IsNullOrWhiteSpace($failureSummary)) { $failureSummary = "ExitCode=$exitCode; keine Versionsausgabe erhalten." }
                if ($failureSummary.Length -gt 200) { $failureSummary = $failureSummary.Substring(0, 197) + '...' }
                return [PSCustomObject]@{ Works = $false; Output = "ExitCode=$exitCode; $failureSummary"; DiagnosticOutput = $output }
            }
            catch {
                $diagnostic = $_.Exception.ToString()
                $failureSummary = if ($_.Exception.Message -match '(?i)(Zugriff verweigert|Access is denied|access denied)') {
                    'Zugriff auf winget.exe verweigert.'
                } else {
                    ([string]$_.Exception.Message -split "`r?`n")[0].Trim()
                }
                if ([string]::IsNullOrWhiteSpace($failureSummary)) { $failureSummary = 'WinGet-Versionsprüfung fehlgeschlagen.' }
                if ($failureSummary.Length -gt 200) { $failureSummary = $failureSummary.Substring(0, 197) + '...' }
                return [PSCustomObject]@{ Works = $false; Output = $failureSummary; DiagnosticOutput = $diagnostic }
            }
        }

        function Test-WingetModuleApi {
            param([switch]$FreshPowerShell)

            $probeScript = @'
$ErrorActionPreference = 'Stop'
try {
    Import-Module Microsoft.WinGet.Client -ErrorAction Stop
    Assert-WinGetPackageManager -ErrorAction Stop | Out-Null
    $null = @(Get-WinGetPackage -Count 1 -ErrorAction Stop)
    [Console]::Out.WriteLine("WinGet-Modulabfrage erfolgreich (Version $([string](Get-WinGetVersion))).")
    exit 0
}
catch {
    [Console]::Error.WriteLine($_.Exception.ToString())
    exit 1
}
'@
            try {
                if ($FreshPowerShell) {
                    $shellPath = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
                    if (-not (Test-Path -LiteralPath $shellPath -PathType Leaf)) {
                        throw 'Windows PowerShell 5.1 wurde für die frische WinGet-Prüfung nicht gefunden.'
                    }
                    $encodedProbe = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probeScript))
                    $output = (& $shellPath -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedProbe 2>&1 | Out-String -Width 300).Trim()
                    $exitCode = $LASTEXITCODE
                }
                else {
                    $ErrorActionPreference = 'Stop'
                    Import-Module Microsoft.WinGet.Client -ErrorAction Stop
                    Assert-WinGetPackageManager -ErrorAction Stop | Out-Null
                    $null = @(Get-WinGetPackage -Count 1 -ErrorAction Stop)
                    $output = "WinGet-Modulabfrage erfolgreich (Version $([string](Get-WinGetVersion)))."
                    $exitCode = 0
                }
                $works = $exitCode -eq 0
                $diagnostic = [string]$output
            }
            catch {
                $works = $false
                $diagnostic = $_.Exception.ToString()
            }

            $summary = if ($works) {
                ([string]$diagnostic -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1).Trim()
            }
            else {
                ([string]$diagnostic -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1).Trim()
            }
            if ([string]::IsNullOrWhiteSpace($summary)) { $summary = 'WinGet-Modulabfrage fehlgeschlagen.' }
            if ($summary.Length -gt 200) { $summary = $summary.Substring(0, 197) + '...' }
            $rpcFailure = -not $works -and $diagnostic -match '(?i)(0x800706ba|-2147023174|Failed to create instance|RPC-Server nicht verfügbar|RPC server is unavailable)'
            return [PSCustomObject]@{
                Works = $works
                RepairRequired = $rpcFailure
                Output = $summary
                DiagnosticOutput = $diagnostic
            }
        }

        function Test-WingetSourceFailureLine {
            param([string]$Line)
            return $Line -match '(?i)(Fehler bei der WinGet-Abfrage für Quelle|Fehler beim Durchsuchen der Quelle|Fehler beim Versuch, die Quelle zu aktualisieren|Fehler beim Aktualisieren der Quelle|An error occurred while searching the source|Failed when searching (?:the )?source|Failed in attempting to update the source|error occurred while updating source)'
        }

        function Test-WingetNonPackageOutputLine {
            param([AllowNull()][string]$Line)
            if ([string]::IsNullOrWhiteSpace($Line)) { return $true }
            return $Line -match '(?i)([\u2580-\u259F]|\d+(?:\.\d+)?\s*(?:KB|MB|GB)\s*/\s*\d+(?:\.\d+)?\s*(?:KB|MB|GB)|\b\d{1,3}%\b|Terms of Transaction|terms of use|Nutzungsbedingungen|Vereinbarungen der Quelle|Vereinbarungen vor der Verwendung|geographic region|geografische Region|two-letter region|zwei Buchstaben.*Region|accept.*agreement|source.{0,80}(?:requires?|agreements?|terms)|(?:requires?|agreements?).{0,80}(?:source|using)|Zustimmung.*Vereinbarung|no installed package found|es wurde kein installiertes Paket gefunden|no available upgrade|no upgrades available|kein.{0,30}upgrade gefunden|in den konfigurierten quellen|keine Paketupdates verfügbar|keine Aktualisierungen verfügbar|failed when searching|Fehler beim Durchsuchen der Quelle|Ergebnisse werden nicht einbezogen|results? (?:are )?not included|(?:packages?|pakete)\s+(?:have|verfügen über)\s+pins?|^\s*\d+\s+pakete?\s+verf.{1,2}gen\s+.{0,10}pins?\b.*(?:ergebnisse|results?)|pins?\s+(?:prevent|verhindern)\s+(?:an?\s+)?upgrade|Store terms|Store-Bedingungen)'
        }

        function Get-WingetCompactOutput {
            param([AllowNull()][string]$Text, [int]$MaximumLength = 500)
            if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
            $clean = [regex]::Replace($Text, '\x1B\[[0-?]*[ -/]*[@-~]', '')
            $lines = @($clean -split "`r?`n" | ForEach-Object { ([string]$_).Trim() } | Where-Object {
                $_ -and
                $_ -notmatch '[\u2580-\u259F]' -and
                $_ -notmatch '\u00e2\u2013' -and
                $_ -notmatch '^[-\\|/](?:\s*[-\\|/]){2,}' -and
                $_ -notmatch '(?i)\d+(?:\.\d+)?\s*(?:KB|MB|GB)\s*/\s*\d+(?:\.\d+)?\s*(?:KB|MB|GB)'
            })
            $summary = $lines -join ' '
            if ($summary.Length -gt $MaximumLength) { $summary = $summary.Substring(0, $MaximumLength - 3) + '...' }
            return $summary
        }

        function Get-WingetUpgradeLines {
            param([string]$Output, [string]$DefaultSource = 'winget')
            $rowPattern = '^\s*(?<Name>.+)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<InstalledVersion>\S+)\s+(?<AvailableVersion>\S+)(?:\s+(?<Source>\S+))?\s*$'
            $rows = foreach ($line in ($Output -split "`r?`n")) {
                if (Test-WingetSourceFailureLine -Line $line) { continue }
                if (Test-WingetNonPackageOutputLine -Line $line) { continue }
                # Je nach WinGet-Version und Umleitung heißen Tabellenköpfe
                # Name/Id/Version oder SearchName/SearchId/SearchVersion.
                # Sie sehen sonst wie eine Paketzeile aus und würden gezählt.
                $headerColumns = @($line.Trim() -split '\s+')
                if ($headerColumns.Count -ge 4 -and
                    $headerColumns[0] -in @('Name', 'SearchName') -and
                    $headerColumns[1] -in @('Id', 'SearchId') -and
                    $headerColumns[2] -in @('Version', 'SearchVersion')) { continue }
                $match = [regex]::Match($line, $rowPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if (-not $match.Success) { continue }
                if ($match.Groups['Id'].Value -in @('Id', 'SearchId') -or
                    $match.Groups['InstalledVersion'].Value -in @('Version', 'SearchVersion') -or
                    $match.Groups['AvailableVersion'].Value -in @('Available', 'AvailableHeader')) { continue }
                # Keine Prosa als Paket interpretieren: eine Zielversion enthält
                # Ziffern oder einen ausdrücklich benannten Versionsplatzhalter.
                $availableVersion = $match.Groups['AvailableVersion'].Value
                if ($availableVersion -notmatch '\d' -and $availableVersion -notin @('latest','unknown','unbekannt')) { continue }
                $source = if ($match.Groups['Source'].Success) { $match.Groups['Source'].Value } else { $DefaultSource }
                [string]::Format('{0}  {1}  {2}  {3}  {4}',
                    $match.Groups['Name'].Value.Trim(), $match.Groups['Id'].Value,
                    $match.Groups['InstalledVersion'].Value, $match.Groups['AvailableVersion'].Value, $source)
            }
            return @($rows)
        }

        function Invoke-WingetCliUpgradeQuery {
            param(
                [Parameter(Mandatory)][string]$Path,
                [ValidateSet('machine', 'user')][string]$Scope
            )
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                throw 'winget.exe wurde für den CLI-Fallback nicht gefunden.'
            }
            $cliResult = Invoke-WingetRunspaceWithTimeout -ArgumentList @($Path, $Scope) -TimeoutSeconds 210 -ScriptBlock {
                param([string]$WingetPath, [string]$QueryScope)
                $ErrorActionPreference = 'Stop'
                $runtimeContext = [pscustomobject]@{
                    Executable = $WingetPath
                    User = [Security.Principal.WindowsIdentity]::GetCurrent().Name
                    UserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
                    PowerShell = $PSVersionTable.PSVersion.ToString()
                }
                try {
                    $utf8 = [System.Text.UTF8Encoding]::new($false)
                    [Console]::OutputEncoding = $utf8
                    $OutputEncoding = $utf8
                } catch { }
                function Remove-WingetProgressOutput {
                    param([AllowNull()][string]$Text)
                    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
                    $clean = [regex]::Replace($Text, '\x1B\[[0-?]*[ -/]*[@-~]', '')
                    $clean = $clean -replace "`r`n", "`n" -replace "`r", "`n"
                    $keptLines = foreach ($line in ($clean -split "`n")) {
                        $trimmed = ([string]$line).Trim()
                        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
                        if ($trimmed -match '[\u2580-\u259F]' -or
                            $trimmed -match '(?i)\d+(?:\.\d+)?\s*(?:KB|MB|GB)\s*/\s*\d+(?:\.\d+)?\s*(?:KB|MB|GB)' -or
                            $trimmed -match '^\s*(?:[-\\|/]\s*){1,3}$' -or
                            $trimmed -match '^\s*\d{1,3}%\s*$') { continue }
                        $trimmed
                    }
                    return (@($keptLines) -join [Environment]::NewLine)
                }
                function Invoke-WingetCliHidden {
                    param([Parameter(Mandatory)][string]$Executable, [string[]]$Arguments)
                    $quotedArguments = foreach ($argument in $Arguments) {
                        $value = [string]$argument
                        if ($value -match '[\s"]') { '"' + $value.Replace('"', '\"') + '"' } else { $value }
                    }
                    $startInfo = [Diagnostics.ProcessStartInfo]::new()
                    $startInfo.FileName = $Executable
                    $startInfo.Arguments = $quotedArguments -join ' '
                    $startInfo.WorkingDirectory = Split-Path -Parent $Executable
                    $startInfo.UseShellExecute = $false
                    $startInfo.CreateNoWindow = $true
                    $startInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
                    $startInfo.RedirectStandardOutput = $true
                    $startInfo.RedirectStandardError = $true
                    $process = [Diagnostics.Process]::new()
                    try {
                        $process.StartInfo = $startInfo
                        if (-not $process.Start()) { throw 'winget.exe konnte nicht gestartet werden.' }
                        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
                        $stderrTask = $process.StandardError.ReadToEndAsync()
                        if (-not $process.WaitForExit(180000)) {
                            try { $process.Kill() } catch { }
                            throw 'winget.exe überschritt das Zeitlimit von 3 Minuten.'
                        }
                        $process.WaitForExit()
                        $output = @($stdoutTask.GetAwaiter().GetResult(), $stderrTask.GetAwaiter().GetResult()) |
                            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
                        [pscustomobject]@{ ExitCode = [int]$process.ExitCode; Output = ($output -join [Environment]::NewLine) }
                    }
                    finally { $process.Dispose() }
                }
                try {
                    $sourceListResult = Invoke-WingetCliHidden -Executable $WingetPath -Arguments @('source', 'list', '--disable-interactivity')
                    $sourceListOutput = Remove-WingetProgressOutput -Text ([string]$sourceListResult.Output)
                    $sourceListExitCode = [int]$sourceListResult.ExitCode
                    $sourceListError = ''
                }
                catch {
                    [pscustomobject]@{
                        Success = $false; SourceListOutput = ''; SourceListExitCode = -1
                        SourceListError = $_.Exception.ToString(); Context = $runtimeContext
                        Sources = @(); SkippedSources = @(); Results = @()
                    }
                    return
                }
                $explicitSourceNames = @()
                $skippedSources = @()
                if ($sourceListExitCode -eq 0) {
                    foreach ($line in ($sourceListOutput -split "`r?`n")) {
                        if ($line -match '^\s*Name\b' -or $line -match '^\s*[-=]{3,}') { continue }
                        if ($line -match '^\s*(?<Name>[^\s]+)\s+\S+\s+(?<Explicit>true|false)\s*$') {
                            $sourceName = $Matches.Name
                            if ($sourceName -ieq 'winget-font') {
                                # Integrierte, standardmäßig explizite Quelle für Schriftarten;
                                # sie ist keine allgemeine Quelle für App-Updates.
                                $skippedSources += $sourceName
                                continue
                            }
                            # Jede App-Quelle einzeln wie bei der direkten manuellen Abfrage prüfen.
                            $explicitSourceNames += $sourceName
                        }
                    }
                    $explicitSourceNames = @($explicitSourceNames | Select-Object -Unique)
                }

                if ($sourceListExitCode -ne 0) {
                    [pscustomobject]@{
                        Success = $false; SourceListOutput = $sourceListOutput; SourceListExitCode = $sourceListExitCode
                        SourceListError = ''; Context = $runtimeContext
                        Sources = @(); SkippedSources = @($skippedSources); Results = @()
                    }
                    return
                }

                $sourceResults = @()
                $queryDefinitions = @()
                foreach ($sourceName in $explicitSourceNames) {
                    $queryDefinitions += [pscustomobject]@{ Source = $sourceName; Explicit = $true }
                }
                if ($queryDefinitions.Count -eq 0) { throw 'Keine auswertbare App-Quelle in der WinGet-Quellenliste.' }
                foreach ($queryDefinition in $queryDefinitions) {
                    $sourceName = [string]$queryDefinition.Source
                    $arguments = @(
                        'upgrade',
                        '--accept-source-agreements', '--disable-interactivity'
                    )
                    if (-not [string]::IsNullOrWhiteSpace($QueryScope)) { $arguments += @('--scope', $QueryScope) }
                    if ($queryDefinition.Explicit) { $arguments += @('--source', $sourceName) }
                    try {
                        $queryResult = Invoke-WingetCliHidden -Executable $WingetPath -Arguments $arguments
                        $output = Remove-WingetProgressOutput -Text ([string]$queryResult.Output)
                        $sourceResults += [pscustomobject]@{
                            Source = $sourceName; Output = $output; ExitCode = [int]$queryResult.ExitCode; Error = ''
                        }
                    }
                    catch {
                        $sourceResults += [pscustomobject]@{
                            Source = $sourceName; Output = ''; ExitCode = -1; Error = $_.Exception.ToString()
                        }
                    }
                }
                [pscustomobject]@{
                    Success = $true; SourceListOutput = $sourceListOutput; SourceListExitCode = $sourceListExitCode
                    SourceListError = $sourceListError; Context = $runtimeContext
                    Sources = @($queryDefinitions | ForEach-Object { $_.Source }); SkippedSources = @($skippedSources)
                    Results = @($sourceResults)
                }
            } | Select-Object -Last 1
            if (-not $cliResult) { throw 'WinGet-CLI-Abfrage lieferte keine Rückgabe.' }

            $context = $cliResult.Context
            $diagnostics = @(
                "WinGet-CLI-Kontext: Benutzer=$($context.User); SID=$($context.UserSid); PowerShell=$($context.PowerShell); Pfad=$($context.Executable)"
                "Quellenliste (Exitcode $($cliResult.SourceListExitCode)):`r`n$($cliResult.SourceListOutput)"
            )
            if (-not [string]::IsNullOrWhiteSpace([string]$cliResult.SourceListError)) {
                $diagnostics += "Quellenlistenaufruf-Ausnahme:`r`n$($cliResult.SourceListError)"
            }
            if (@($cliResult.SkippedSources).Count -gt 0) {
                $diagnostics += "Übersprungene integrierte Quellen ohne App-Updates: $(@($cliResult.SkippedSources) -join ', ')."
            }
            if (-not $cliResult.Success) {
                $exception = [System.InvalidOperationException]::new('WinGet-Quellen konnten für den CLI-Fallback nicht zuverlässig ermittelt werden.')
                $exception.Data['WinGetDiagnosticOutput'] = $diagnostics -join "`r`n"
                throw $exception
            }

            $allRows = @()
            $sourceFailures = @()
            $seenPackages = @{}
            foreach ($sourceResult in @($cliResult.Results)) {
                $sourceName = [string]$sourceResult.Source
                $diagnostics += "Abfragebefehl: winget upgrade --source $sourceName --accept-source-agreements --disable-interactivity$(if ($Scope) { ' --scope ' + $Scope })"
                $sourceOutput = [string]$sourceResult.Output
                $sourceExitCode = [int]$sourceResult.ExitCode
                $sourceErrorProperty = $sourceResult.PSObject.Properties['Error']
                if ($sourceErrorProperty -and -not [string]::IsNullOrWhiteSpace([string]$sourceErrorProperty.Value)) {
                    $diagnostics += "Quelle '$sourceName' (Startfehler):`r`n$([string]$sourceErrorProperty.Value)"
                } else {
                    $diagnostics += "Quelle '$sourceName' (Exitcode $sourceExitCode):`r`n$sourceOutput"
                }
                # upgrade verwendet bei erfolgreicher Leerabfrage
                # je nach WinGet-Version/Quelle einen Nicht-Null-Exitcode.
                $reportedSourceFailure = @($sourceOutput -split "`r?`n" | Where-Object {
                    Test-WingetSourceFailureLine -Line ([string]$_)
                }).Count -gt 0
                $successfulEmptyResult = -not $reportedSourceFailure -and
                    $sourceOutput -match '(?i)(\bNoInstalledPackageFound\b|no installed package found matching input criteria|es wurde kein installiertes paket gefunden, das den eingabekriterien entspricht|no available upgrade|no upgrades available|keine paketupdates verfügbar|keine aktualisierungen verfügbar|kein verf.{1,2}gbares upgrade gefunden|keine neueren paketversionen verf.{1,2}gbar|0 upgrades? available|0 paketupdates? verfügbar)'
                $defaultSource = $sourceName
                $parsedSourceRows = @(Get-WingetUpgradeLines -Output $sourceOutput -DefaultSource $defaultSource)
                $unconfirmedEmpty = $parsedSourceRows.Count -eq 0 -and -not $successfulEmptyResult
                if (($sourceExitCode -ne 0 -and -not $successfulEmptyResult) -or $reportedSourceFailure -or $unconfirmedEmpty) {
                    $detail = if ($sourceErrorProperty -and -not [string]::IsNullOrWhiteSpace([string]$sourceErrorProperty.Value)) {
                        Get-WingetCompactOutput -Text ([string]$sourceErrorProperty.Value) -MaximumLength 500
                    } else {
                        $failureLine = @($sourceOutput -split "`r?`n" | Where-Object {
                            Test-WingetSourceFailureLine -Line ([string]$_)
                        } | Select-Object -First 1)
                        if ($failureLine.Count -gt 0) { Get-WingetCompactOutput -Text ([string]$failureLine[0]) -MaximumLength 500 }
                        else { Get-WingetCompactOutput -Text $sourceOutput -MaximumLength 500 }
                    }
                    if ([string]::IsNullOrWhiteSpace($detail)) { $detail = "winget.exe upgrade lieferte keine bestätigte Paketliste oder Leermeldung (Exitcode $sourceExitCode)." }
                    $sourceFailures += "Fehler bei der WinGet-Abfrage für Quelle '$sourceName' - $detail"
                    continue
                }

                foreach ($row in $parsedSourceRows) {
                    $match = [regex]::Match($row, '^\s*(?<Name>.+?)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<Installed>\S+)\s+(?<Available>\S+)\s+(?<Source>\S+)\s*$')
                    if (-not $match.Success) { continue }
                    $packageKey = '{0}|{1}' -f $match.Groups['Id'].Value.ToLowerInvariant(), $match.Groups['Source'].Value.ToLowerInvariant()
                    if ($seenPackages.ContainsKey($packageKey)) { continue }
                    $seenPackages[$packageKey] = $true
                    $allRows += $row
                }
            }

            [pscustomobject]@{
                Output = (@($allRows) + @($sourceFailures)) -join [Environment]::NewLine
                DiagnosticOutput = $diagnostics -join "`r`n"
                Sources = @($cliResult.Sources)
                SkippedSources = @($cliResult.SkippedSources)
                FailedSources = @($sourceFailures)
            }
        }

        function Get-WingetInteractiveUserUpgradeLines {
            param([switch]$InstallUpdates)
            # WinGet läuft im WinRM-Aufruf unter dem Remoting-Konto. Dadurch
            # fehlen benutzerbezogene Installationen anderer angemeldeter
            # Benutzer (z. B. VS Code User). Die Zusatzabfrage läuft als
            # kurzlebige interaktive Aufgabe in deren vorhandener Sitzung.
            # Im Check wird nur gelesen; beim Installieren werden die gefundenen
            # Pakete in genau diesem Benutzerkontext aktualisiert. Auf Windows
            # Servern wird diese Zusatzabfrage absichtlich ausgelassen: Dort
            # sind keine benutzerbezogenen Serverpakete vorgesehen, und Aufgaben
            # im angemeldeten interaktiven Benutzerkontext können hängen bleiben.
            $upgradeLines = @()
            $notes = @()
            $packageResults = @()
            if (-not $IncludeInteractiveUserUpdates) {
                return [pscustomobject]@{
                    Lines = @()
                    Notes = @('Benutzerbezogene WinGet-Zusatzprüfung wurde für diesen Lauf über die Settings oder per -SkipWingetUserUpdates deaktiviert.')
                    Packages = @()
                }
            }
            try {
                $operatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
                $productType = [int]$operatingSystem.ProductType
            }
            catch {
                return [pscustomobject]@{
                    Lines = @()
                    Notes = @("Benutzerbezogene WinGet-Prüfung vorsorglich ausgelassen: Windows-Produkttyp konnte nicht ermittelt werden ($($_.Exception.Message)).")
                }
            }
            if ($productType -ne 1) {
                return [pscustomobject]@{
                    Lines = @()
                    Notes = @("Benutzerbezogene WinGet-Prüfung und -Installation auf Windows Server ausgelassen (ProductType $productType). Maschinenweite WinGet-Updates und Chocolatey laufen weiter.")
                }
            }
            $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent().Name

            # Entferne verwaiste, nicht mehr laufende Aufgaben aus abgebrochenen
            # WinGet-Benutzerläufen. Aktive Aufgaben bleiben unangetastet, damit
            # parallele Installationsläufe nicht unterbrochen werden.
            try {
                $orphanedTasks = @(Get-ScheduledTask -ErrorAction Stop |
                    Where-Object { $_.TaskName -like 'WindowsUpdateAdm-WinGetCheck-*' -or $_.TaskName -like 'WindowsUpdateAdm-WinGetInstall-*' })
                $removedTaskCount = 0
                $activeTaskCount = 0
                foreach ($orphanedTask in $orphanedTasks) {
                    if ([string]$orphanedTask.State -eq 'Running') {
                        $activeTaskCount++
                        continue
                    }
                    try {
                        Unregister-ScheduledTask -TaskName $orphanedTask.TaskName -TaskPath $orphanedTask.TaskPath -Confirm:$false -ErrorAction Stop
                        $removedTaskCount++
                    } catch {
                        $notes += "Verwaiste WinGet-Aufgabe '$($orphanedTask.TaskPath)$($orphanedTask.TaskName)' konnte nicht entfernt werden: $($_.Exception.Message)"
                    }
                }
                if ($removedTaskCount -gt 0) { $notes += "$removedTaskCount verwaiste, nicht laufende WinGet-Benutzeraufgabe(n) aus früheren Läufen entfernt." }
                if ($activeTaskCount -gt 0) { $notes += "$activeTaskCount aktive WinGet-Benutzeraufgabe(n) aus früheren oder parallelen Läufen bleiben unangetastet." }
            } catch {
                $notes += "Verwaiste WinGet-Benutzeraufgaben konnten nicht geprüft werden: $($_.Exception.Message)"
            }

            $users = @{}
            $explorerProcesses = @()
            try {
                $explorerProcesses = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)
                foreach ($process in $explorerProcesses) {
                    if ([int]$process.SessionId -eq 0) { continue }
                    $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner -ErrorAction Stop
                    $ownerSid = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop
                    if ($owner.ReturnValue -ne 0 -or $ownerSid.ReturnValue -ne 0 -or
                        [string]::IsNullOrWhiteSpace([string]$ownerSid.Sid) -or $ownerSid.Sid -eq $currentSid) { continue }
                    if (-not $users.ContainsKey([string]$ownerSid.Sid)) {
                        $users[[string]$ownerSid.Sid] = '{0}\{1}' -f [string]$owner.Domain, [string]$owner.User
                    }
                }
            }
            catch {
                return [pscustomobject]@{ Lines = @(); Notes = @("Abfrage angemeldeter Benutzer nicht möglich: $($_.Exception.Message)") }
            }

            $notes += "Benutzerbezogene WinGet-Prüfung gestartet: Remoting-Konto='$currentIdentity'; interaktive Explorer-Sitzungen=$($explorerProcesses.Count); andere Benutzerprofile=$($users.Count); Modus=$(if ($InstallUpdates) { 'Install' } else { 'Check' })."

            foreach ($userSid in @($users.Keys)) {
                $userName = [string]$users[$userSid]
                $userCheckStartedAt = Get-Date
                $notes += "Benutzerabfrage vorbereitet: Konto='$userName'; SID='$userSid'; LogonType=Interactive; Quelle=winget; Scope=user."
                $taskPurpose = if ($InstallUpdates) { 'Install' } else { 'Check' }
                $taskName = "WindowsUpdateAdm-WinGet$taskPurpose-" + [guid]::NewGuid().ToString('N')
                # Die Aufgabe läuft mit dem normalen Benutzerkonto. C:\Windows\Temp
                # ist je nach ACL nicht zuverlässig beschreibbar; dann blieb die
                # Rückgabedatei aus und der Aufrufer wartete unnötig fünf Minuten.
                $userProfile = Get-CimInstance -ClassName Win32_UserProfile -Filter "SID='$userSid'" -ErrorAction SilentlyContinue |
                    Select-Object -First 1
                if (-not $userProfile -or [string]::IsNullOrWhiteSpace([string]$userProfile.LocalPath)) {
                    $notes += "Benutzerbezogene WinGet-Abfrage für '$userName' nicht möglich: Benutzerprofil wurde nicht gefunden."
                    if ($InstallUpdates) {
                        $packageResults += [pscustomobject]@{
                            Name = 'WinGet-Benutzerupdates'; Id = ''; InstalledVersion = ''
                            AvailableVersion = ''; Source = 'winget'; UserName = $userName
                            Success = $false; ExitCode = 1; Output = 'Benutzerprofil wurde nicht gefunden.'
                        }
                    }
                    continue
                }
                $userTempPath = Join-Path ([string]$userProfile.LocalPath) 'AppData\Local\Temp'
                if (-not (Test-Path -LiteralPath $userTempPath -PathType Container)) {
                    $notes += "Benutzerbezogene WinGet-Abfrage für '$userName' nicht möglich: Profil-Tempverzeichnis fehlt."
                    if ($InstallUpdates) {
                        $packageResults += [pscustomobject]@{
                            Name = 'WinGet-Benutzerupdates'; Id = ''; InstalledVersion = ''
                            AvailableVersion = ''; Source = 'winget'; UserName = $userName
                            Success = $false; ExitCode = 1; Output = 'Profil-Tempverzeichnis fehlt.'
                        }
                    }
                    continue
                }
                $resultPath = Join-Path $userTempPath "$taskName.json"
                $progressPath = Join-Path $userTempPath "$taskName.progress.json"
                $powershellPath = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
                if (-not (Test-Path -LiteralPath $powershellPath -PathType Leaf)) {
                    $notes += "Abfrage für '$userName' übersprungen: Windows PowerShell fehlt."
                    continue
                }

                $resultPathJson = ConvertTo-Json -InputObject $resultPath -Compress
                $progressPathJson = ConvertTo-Json -InputObject $progressPath -Compress
                $queryScript = @'
$ErrorActionPreference = 'Stop'
$resultPath = __RESULT_PATH__
$progressPath = __PROGRESS_PATH__
$excludedPackageIds = @(__EXCLUDED_IDS__ -split ',')
$query = [ordered]@{ Success = $false; Output = ''; ExitCode = -1; Error = ''; Packages = @(); AccountIsAdministratorMember = $false; TokenIsElevated = $false }
try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $adminGroupSid = 'S-1-5-32-544'
    $query.AccountIsAdministratorMember = @($identity.Groups | ForEach-Object { $_.Value }) -contains $adminGroupSid
    $query.TokenIsElevated = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $app = Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction Stop |
        Where-Object { $_.Status -eq 'Ok' -and -not [string]::IsNullOrWhiteSpace([string]$_.InstallLocation) } |
        Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending |
        Select-Object -First 1
    if (-not $app) { throw 'App Installer ist für diesen Benutzer nicht registriert.' }
    $winget = Join-Path ([string]$app.InstallLocation) 'winget.exe'
    if (-not (Test-Path -LiteralPath $winget -PathType Leaf)) { throw 'winget.exe wurde im Benutzerkontext nicht gefunden.' }
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $winget
    # Die Benutzerabfrage beschränkt sich auf die WinGet-Communityquelle.
    # msstore kann trotz NonInteractive-Option eine interaktive Zustimmung
    # anfordern und dadurch die geplante Aufgabe bis zum Timeout blockieren.
    $startInfo.Arguments = 'list --upgrade-available --scope user --source winget --accept-source-agreements --disable-interactivity'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $false
    $startInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Normal
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo = $startInfo
        if (-not $process.Start()) { throw 'winget.exe konnte nicht gestartet werden.' }
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(270000)) {
            try { $process.Kill() } catch { }
            throw 'winget.exe überschritt das Zeitlimit von viereinhalb Minuten.'
        }
        $process.WaitForExit()
        if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 10000)) {
            throw 'winget.exe wurde beendet, aber seine Ausgabekanäle wurden nicht geschlossen; die Benutzerabfrage wird als Fehler zurückgegeben.'
        }
        $query.ExitCode = [int]$process.ExitCode
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
    }
    finally { $process.Dispose() }
    $outputParts = @()
    if (-not [string]::IsNullOrWhiteSpace($stdout)) { $outputParts += $stdout.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($stderr)) { $outputParts += $stderr.Trim() }
    $query.Output = ($outputParts -join [Environment]::NewLine).Trim()
    $query.Success = ($query.ExitCode -eq 0 -or $query.Output -match '(?i)(no installed package found|es wurde kein installiertes paket gefunden|no available upgrade|no upgrades available|keine paketupdates verfügbar|keine aktualisierungen verfügbar)')
    if (__INSTALL_UPDATES__ -and $query.Success) {
        # Nur Zeilen innerhalb der eigentlichen WinGet-Tabelle werten. Vor
        # der Tabelle können Hinweise und Quellenabfragen dieselbe Spaltenform
        # haben und dürfen nicht als Paketupdates installiert werden.
        # Der Tabellenkopf kann durch die Windows-PowerShell-5.1-Ausgabeumleitung
        # falsch dekodierte Umlaute enthalten (z. B. "Verf├╝gbar"). Die ersten
        # drei Spaltennamen sind stabil; die Bezeichnung der vierten Spalte nicht.
        $headerPattern = '^\s*(?:Name|SearchName)\s+(?:Id|SearchId)\s+(?:Version|SearchVersion)\s+\S+(?:\s+\S+)?\s*$'
        # WinGet richtet Spalten mit variabler Breite aus. Zwischen ID und
        # Versionswerten kann dabei nur ein Leerzeichen stehen.
        $packagePattern = '^\s*(?<Name>.+?)\s{2,}(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<Installed>\S+)\s+(?<Available>\S+)(?:\s+(?<Source>\S+))?\s*$'
        $tableHeaderSeen = $false
        $tableActive = $false
        $packagesToInstall = @()
        foreach ($line in @($query.Output -split "`r?`n")) {
            if (-not $tableActive) {
                if ($line -match $headerPattern) { $tableHeaderSeen = $true; continue }
                # WinGet kann die Trennlinie als einen durchgehenden Strichlauf
                # oder in Spaltengruppen ausgeben.
                if ($tableHeaderSeen -and $line -match '^\s*-{3,}(?:\s+-{2,})*\s*$') { $tableActive = $true; continue }
                continue
            }
            if ([string]::IsNullOrWhiteSpace([string]$line)) { break }
            $match = [regex]::Match([string]$line, $packagePattern)
            if (-not $match.Success -or $match.Groups['Id'].Value -in $excludedPackageIds) { continue }
            $packagesToInstall += [ordered]@{
                Name = $match.Groups['Name'].Value.Trim()
                Id = $match.Groups['Id'].Value
                InstalledVersion = $match.Groups['Installed'].Value
                AvailableVersion = $match.Groups['Available'].Value
                Source = if ($match.Groups['Source'].Success) { $match.Groups['Source'].Value } else { 'winget' }
                Success = $false
                ExitCode = -1
                Output = ''
            }
        }
        $progress = [ordered]@{
            PackageCount = @($packagesToInstall).Count
            DetectedAtUtc = [DateTime]::UtcNow.ToString('o')
        }
        $temporaryProgressPath = "$progressPath.tmp"
        [IO.File]::WriteAllText($temporaryProgressPath, ($progress | ConvertTo-Json -Compress), [Text.Encoding]::UTF8)
        if (Test-Path -LiteralPath $progressPath -PathType Leaf) { Remove-Item -LiteralPath $progressPath -Force }
        [IO.File]::Move($temporaryProgressPath, $progressPath)
        foreach ($package in $packagesToInstall) {
            $arguments = @(
                'upgrade', '--id', $package.Id, '--exact', '--scope', 'user', '--source', $package.Source,
                '--version', $package.AvailableVersion, '--silent',
                '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'
            )
            $quotedArguments = foreach ($argument in $arguments) {
                $value = [string]$argument
                if ($value -match '[\s"]') { '"' + $value.Replace('"', '\\"') + '"' } else { $value }
            }
            $installInfo = [Diagnostics.ProcessStartInfo]::new()
            $installInfo.FileName = $winget
            $installInfo.Arguments = $quotedArguments -join ' '
            $installInfo.UseShellExecute = $false
            $installInfo.CreateNoWindow = $false
            $installInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Normal
            $installInfo.RedirectStandardInput = $true
            $installInfo.RedirectStandardOutput = $true
            $installInfo.RedirectStandardError = $true
            $installer = [Diagnostics.Process]::new()
            try {
                $installer.StartInfo = $installInfo
                if (-not $installer.Start()) { throw 'winget.exe konnte nicht gestartet werden.' }
                $installer.StandardInput.Close()
                $stdoutTask = $installer.StandardOutput.ReadToEndAsync()
                $stderrTask = $installer.StandardError.ReadToEndAsync()
                if (-not $installer.WaitForExit(900000)) {
                    try { $installer.Kill() } catch { }
                    throw "WinGet-Installation für $($package.Id) überschritt das Zeitlimit von 15 Minuten."
                }
                $installer.WaitForExit()
                $package.ExitCode = [int]$installer.ExitCode
                $installOutput = @($stdoutTask.GetAwaiter().GetResult(), $stderrTask.GetAwaiter().GetResult()) |
                    Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
                $package.Output = ($installOutput -join [Environment]::NewLine).Trim()
                $package.Success = ($package.ExitCode -eq 0 -and $package.Output -notmatch '(?i)(Installation fehlgeschlagen|installation failed|abgebrochen|cancelled)')
            }
            catch {
                $package.Output = $_.Exception.Message
                if ($package.ExitCode -lt 0) { $package.ExitCode = 1 }
                $package.Success = $false
            }
            finally { $installer.Dispose() }
            $query.Packages += $package
        }
    }
}
catch { $query.Error = $_.Exception.ToString() }
finally {
    try {
        $temporaryResultPath = "$resultPath.tmp"
        [IO.File]::WriteAllText($temporaryResultPath, ($query | ConvertTo-Json -Compress), [Text.Encoding]::UTF8)
        if (Test-Path -LiteralPath $resultPath -PathType Leaf) { Remove-Item -LiteralPath $resultPath -Force }
        [IO.File]::Move($temporaryResultPath, $resultPath)
    } catch { }
}
'@
                $queryScript = $queryScript.Replace('__RESULT_PATH__', $resultPathJson)
                $queryScript = $queryScript.Replace('__PROGRESS_PATH__', $progressPathJson)
                $excludedLiteral = "'" + $ExcludedWinGetIds.Replace("'", "''") + "'"
                $queryScript = $queryScript.Replace('__EXCLUDED_IDS__', $excludedLiteral)
                $installUpdatesLiteral = if ($InstallUpdates) { '$true' } else { '$false' }
                $queryScript = $queryScript.Replace('__INSTALL_UPDATES__', $installUpdatesLiteral)
                $encodedQuery = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($queryScript))
                $taskRegistered = $false
                try {
                    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $progressPath -Force -ErrorAction SilentlyContinue
                    $action = New-ScheduledTaskAction -Execute $powershellPath -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedQuery"
                    # Task Scheduler resolves an interactive logon more reliably by
                    # the canonical account name than by the user's SID. On some
                    # targets the SID principal is reported as not logged on even
                    # while that user's console session is active.
                    $principal = New-ScheduledTaskPrincipal -UserId $userName -LogonType Interactive -RunLevel Limited
                    $notes += "Benutzeraufgabe wird mit interaktivem Principal '$userName' (SID '$userSid') registriert."
                    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
                    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
                    $taskRegistered = $true
                    $taskStartedAt = Get-Date
                    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
                    # Die Paketabfrage erhält fünf Minuten. Danach bekommt die
                    # Aufgabe 15 Minuten je erkanntem Paket, insgesamt höchstens 90 Minuten.
                    $taskTimeoutSeconds = 300
                    $deadline = $taskStartedAt.AddSeconds($taskTimeoutSeconds)
                    $maximumDeadline = $taskStartedAt.AddMinutes(90)
                    $progressApplied = $false
                    while (-not (Test-Path -LiteralPath $resultPath -PathType Leaf) -and (Get-Date) -lt $deadline) {
                        if ($InstallUpdates -and -not $progressApplied -and (Test-Path -LiteralPath $progressPath -PathType Leaf)) {
                            try {
                                $progress = Get-Content -LiteralPath $progressPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                                $packageCount = [Math]::Max(0, [int]$progress.PackageCount)
                                $detectedAt = [DateTime]::Parse([string]$progress.DetectedAtUtc).ToLocalTime()
                                if ($packageCount -gt 0) {
                                    $packageBudgetSeconds = [Math]::Min(5400, $packageCount * 900)
                                    $packageDeadline = $detectedAt.AddSeconds($packageBudgetSeconds)
                                    $deadline = if ($packageDeadline -lt $maximumDeadline) { $packageDeadline } else { $maximumDeadline }
                                    $taskTimeoutSeconds = [Math]::Max(0, [int][Math]::Ceiling(($deadline - $taskStartedAt).TotalSeconds))
                                    $notes += "Benutzerbezogene WinGet-Installation für '$userName': $packageCount Paket(e), 15 Minuten je Paket; berechnetes Gesamtzeitlimit $([Math]::Round(($deadline - $taskStartedAt).TotalMinutes, 1)) Minuten (maximal 90)."
                                }
                                $progressApplied = $true
                            } catch {
                                $notes += "Zeitlimit für die Benutzeraufgabe von '$userName' konnte nicht aus der Paketanzahl berechnet werden: $($_.Exception.Message)"
                                $progressApplied = $true
                            }
                        }
                        $taskState = $null
                        $taskInfo = $null
                        try {
                            $taskState = (Get-ScheduledTask -TaskName $taskName -ErrorAction Stop).State
                            $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction Stop
                        } catch { }
                        if ($taskState -eq 'Ready' -and $taskInfo -and $taskInfo.LastRunTime -ge $taskStartedAt) {
                            throw "Benutzeraufgabe für '$userName' wurde beendet, ohne eine Ergebnisdatei zu schreiben (LastTaskResult=$($taskInfo.LastTaskResult))."
                        }
                        Start-Sleep -Milliseconds 500
                    }
                    if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
                        $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
                        $taskResult = if ($taskInfo) { "; LastTaskResult=$($taskInfo.LastTaskResult)" } else { '' }
                        throw "Benutzerbezogene WinGet-Aufgabe für '$userName' blieb $taskTimeoutSeconds Sekunden ohne Rückgabe$taskResult."
                    }
                    $userQuery = Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                    if (-not $userQuery.Success) {
                        $detail = if ($userQuery.Error) { [string]$userQuery.Error } else { "WinGet-Exitcode $($userQuery.ExitCode): $($userQuery.Output)" }
                        throw $detail
                    }
                    $parsedUserLines = @(Get-WingetUpgradeLines -Output ([string]$userQuery.Output))
                    foreach ($row in $parsedUserLines) {
                        $match = [regex]::Match([string]$row, '^\s*(?<Name>.+?)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<Installed>\S+)\s+(?<Available>\S+)\s+(?<Source>\S+)\s*$')
                        if (-not $match.Success) { continue }
                        $displayName = "[$userName] $($match.Groups['Name'].Value.Trim())"
                        $upgradeLines += [string]::Format('{0}  {1}  {2}  {3}  {4}', $displayName,
                            $match.Groups['Id'].Value, $match.Groups['Installed'].Value,
                            $match.Groups['Available'].Value, $match.Groups['Source'].Value)
                    }
                    foreach ($package in @($userQuery.Packages)) {
                        $packageResults += [pscustomobject]@{
                            Name = [string]$package.Name; Id = [string]$package.Id
                            InstalledVersion = [string]$package.InstalledVersion
                            AvailableVersion = [string]$package.AvailableVersion
                            Source = [string]$package.Source; UserName = $userName
                            Success = [bool]$package.Success; ExitCode = [int]$package.ExitCode
                            AccountIsAdministratorMember = [bool]$userQuery.AccountIsAdministratorMember
                            TokenIsElevated = [bool]$userQuery.TokenIsElevated
                            Output = [string]$package.Output
                        }
                    }
                    if ($InstallUpdates) {
                        if (@($userQuery.Packages).Count -eq 0) {
                            $queryOutput = [string]$userQuery.Output
                            if ([string]::IsNullOrWhiteSpace($queryOutput)) { $queryOutput = '<keine Ausgabe>' }
                            $notes += "Benutzerbezogene WinGet-Abfrage als '$userName': Parser erkannte 0 Paketzeilen (Exitcode $($userQuery.ExitCode)); Roh-Ausgabe: $queryOutput"
                        }
                        $notes += "Berechtigungsstatus für '$userName': Mitglied der lokalen Administratoren=$([bool]$userQuery.AccountIsAdministratorMember); aktueller Aufgabentoken erhöht=$([bool]$userQuery.TokenIsElevated)."
                        $notes += "Benutzerbezogene WinGet-Installation als '$userName': $(@($userQuery.Packages | Where-Object Success).Count) erfolgreich, $(@($userQuery.Packages | Where-Object { -not $_.Success }).Count) fehlgeschlagen."
                    } else {
                        $notes += "Benutzerbezogene WinGet-Abfrage als '$userName' erfolgreich: Exitcode $($userQuery.ExitCode); erkannte Updatezeilen=$($parsedUserLines.Count); Laufzeit=$([Math]::Round(((Get-Date) - $userCheckStartedAt).TotalSeconds, 1)) Sekunden."
                    }
                }
                catch {
                    $notes += "Benutzerbezogene WinGet-Abfrage für '$userName' fehlgeschlagen nach $([Math]::Round(((Get-Date) - $userCheckStartedAt).TotalSeconds, 1)) Sekunden: $($_.Exception.Message)"
                    if ($InstallUpdates) {
                        $packageResults += [pscustomobject]@{
                            Name = 'WinGet-Benutzerupdates'; Id = ''; InstalledVersion = ''
                            AvailableVersion = ''; Source = 'winget'; UserName = $userName
                            Success = $false; ExitCode = 1; Output = [string]$_.Exception.Message
                        }
                    }
                }
                finally {
                    if ($taskRegistered) {
                        try {
                            $registeredTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
                            if (-not $registeredTask) {
                                $notes += "Temporäre WinGet-Benutzeraufgabe '$taskName' für '$userName' war beim Aufräumen bereits entfernt."
                            } else {
                                if ([string]$registeredTask.State -eq 'Running' -and -not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
                                    Stop-ScheduledTask -TaskName $taskName -ErrorAction Stop
                                    $notes += "Nicht abgeschlossene WinGet-Benutzeraufgabe '$taskName' für '$userName' nach Fehler/Timeout gestoppt."
                                }
                                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
                                $notes += "Temporäre WinGet-Benutzeraufgabe '$taskName' für '$userName' entfernt."
                            }
                        } catch {
                            $notes += "Temporäre WinGet-Benutzeraufgabe '$taskName' für '$userName' konnte nicht vollständig bereinigt werden: $($_.Exception.Message)"
                        }
                    }
                    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $progressPath -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath "$progressPath.tmp" -Force -ErrorAction SilentlyContinue
                }
            }
            [pscustomobject]@{ Lines = @($upgradeLines); Notes = @($notes); Packages = @($packageResults) }
        }

        function Invoke-WingetCliPackageUpdate {
            param(
                [Parameter(Mandatory)][string]$Path,
                [Parameter(Mandatory)][string]$Id,
                [Parameter(Mandatory)][string]$Source,
                [Parameter(Mandatory)][string]$Version,
                [ValidateSet('machine', 'user')][string]$Scope
            )
            try {
                $arguments = @(
                    'upgrade', '--id', $Id, '--exact', '--source', $Source, '--version', $Version,
                    '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'
                )
                if (-not [string]::IsNullOrWhiteSpace($Scope)) {
                    $arguments = @('upgrade', '--id', $Id, '--exact', '--scope', $Scope, '--source', $Source, '--version', $Version,
                        '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
                }
                Push-Location -LiteralPath (Split-Path -Parent $Path)
                try {
                    $output = (& $Path @arguments 2>&1 | Out-String -Width 1200).Trim()
                    $exitCode = $LASTEXITCODE
                }
                finally { Pop-Location }
                $summary = if ([string]::IsNullOrWhiteSpace($output)) { "winget.exe upgrade endete mit Exitcode $exitCode." } else { $output }
                return [PSCustomObject]@{ Success=($exitCode -eq 0); ExitCode=$exitCode; Output=$summary; Result=$null }
            }
            catch {
                return [PSCustomObject]@{ Success=$false; ExitCode=1; Output=([string]$_.Exception.Message -replace '\s+', ' ').Trim(); Result=$null }
            }
        }

        function Get-WingetModuleUpdateOutput {
            try {
                # Katalogabfragen bleiben zeitlich begrenzt, laufen aber im
                # separaten Runspace desselben Prozesses statt in einem Start-Job.
                $queryResult = Invoke-WingetRunspaceWithTimeout -TimeoutSeconds 60 -ScriptBlock {
                    $ErrorActionPreference = 'Stop'
                    try {
                        Import-Module Microsoft.WinGet.Client -ErrorAction Stop
                        $packages = @(Get-WinGetPackage -ErrorAction Stop | Where-Object { $_.IsUpdateAvailable })
                        $lines = foreach ($package in $packages) {
                            $availableVersions = @($package.AvailableVersions)
                            $availableVersion = if ($availableVersions.Count -gt 0) { [string]$availableVersions[0] } else { 'unbekannt' }
                            $sourceName = [string]$package.Source
                            if ([string]::IsNullOrWhiteSpace($sourceName)) { throw "Für '$($package.Name)' [$($package.Id)] wurde keine WinGet-Quelle zurückgegeben." }
                            [string]::Format('{0}  {1}  {2}  {3}  {4}', [string]$package.Name, [string]$package.Id, [string]$package.InstalledVersion, $availableVersion, $sourceName)
                        }
                        [pscustomobject]@{ Success = $true; Output = (@($lines) -join [Environment]::NewLine); Error = '' }
                    }
                    catch {
                        $detail = ([string]$_.Exception.Message -split "`r?`n")[0].Trim()
                        if ($detail -match '(?i)(Fehler beim Durchsuchen der Quelle|Fehler beim Versuch, die Quelle zu aktualisieren|An error occurred while searching the source|Failed when searching (?:the )?source|Failed in attempting to update the source)') {
                            [pscustomobject]@{ Success = $true; Output = $detail; Error = '' }
                        }
                        else {
                            [pscustomobject]@{ Success = $false; Output = ''; Error = $_.Exception.ToString() }
                        }
                    }
                } | Select-Object -Last 1
                if (-not $queryResult) { throw 'WinGet-Katalogabfrage lieferte keine Rückgabe.' }
                if (-not $queryResult.Success) { throw [string]$queryResult.Error }
                return [string]$queryResult.Output
            }
            catch {
                if ($_.Exception -is [System.TimeoutException]) { throw }
                $detail = ([string]$_.Exception.Message -split "`r?`n")[0].Trim()
                if ($detail.Length -gt 350) { $detail = $detail.Substring(0, 347) + '...' }
                if (Test-WingetSourceFailureLine -Line $detail) { return $detail }
                throw
            }
        }

        function Invoke-WingetModulePackageUpdate {
            param(
                [Parameter(Mandatory)][string]$Id,
                [Parameter(Mandatory)][string]$Source,
                [Parameter(Mandatory)][string]$Version
            )
            try {
                Import-Module Microsoft.WinGet.Client -ErrorAction Stop
                $updateResult = @(Update-WinGetPackage -Id $Id -Source $Source -Version $Version -MatchOption EqualsCaseInsensitive -Mode Silent -Confirm:$false -ErrorAction Stop)
                if ($updateResult.Count -eq 0) { throw 'Microsoft.WinGet.Client lieferte kein Installationsresultat.' }
                $status = [string]$updateResult[-1].Status
                $installerCode = [string]$updateResult[-1].InstallerErrorCode
                $extendedCode = [string]$updateResult[-1].ExtendedErrorCode
                $summary = "Status=$status"
                if ($installerCode -and $installerCode -ne '0') { $summary += "; InstallerErrorCode=$installerCode" }
                if ($extendedCode -and $extendedCode -ne '0') { $summary += "; ExtendedErrorCode=$extendedCode" }
                foreach ($code in @($installerCode, $extendedCode)) {
                    if ($code -match '^\-?\d+$') {
                        try { $summary += ('; Fehlercode=0x{0:X8}' -f [uint32]([int64]$code)) } catch { }
                    }
                }
                if ($updateResult[-1].RebootRequired) { $summary += '; Neustart erforderlich' }
                $success = $status -eq 'Ok' -and (-not $installerCode -or $installerCode -eq '0')
                return [PSCustomObject]@{ Success=$success; ExitCode=$(if ($success) { 0 } else { 1 }); Output=$summary; Result=$updateResult[-1] }
            }
            catch {
                return [PSCustomObject]@{ Success=$false; ExitCode=1; Output=([string]$_.Exception.Message -replace '\s+', ' ').Trim(); Result=$null }
            }
        }

        function Get-WingetSourceResetState {
            $sourceStateRoot = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
                $env:LOCALAPPDATA
            } elseif (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
                $env:ProgramData
            } else {
                $env:USERPROFILE
            }
            $sourceStateDirectory = Join-Path $sourceStateRoot 'ServerUpdateSkripte'
            # Neuer Markername: ältere Skriptstände haben Standardquellen
            # einzeln zurückgesetzt. Deren Zeitmarke darf den ersten vollständigen
            # Quellenreset nach diesem Fix nicht unterdrücken.
            $markerPath = Join-Path $sourceStateDirectory 'WingetAllSourcesResetUtc.txt'
            $allowed = $true
            try {
                if (Test-Path -LiteralPath $markerPath -PathType Leaf) {
                    $lastResetUtc = [DateTime]::MinValue
                    $markerText = Get-Content -LiteralPath $markerPath -Raw -ErrorAction Stop
                    if ([DateTime]::TryParse($markerText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$lastResetUtc) -and
                        ([DateTime]::UtcNow - $lastResetUtc.ToUniversalTime()).TotalHours -lt 24) {
                        $allowed = $false
                    }
                }
            }
            catch {
                # Ein nicht lesbarer Marker darf eine notwendige Reparatur
                # nicht verhindern; der Fehler wird beim Speichern protokolliert.
                $allowed = $true
            }
            return [PSCustomObject]@{ Allowed = $allowed; Directory = $sourceStateDirectory; MarkerPath = $markerPath }
        }

        function Get-WingetMonthlySourceResetState {
            $sourceState = Get-WingetSourceResetState
            $markerPath = Join-Path $sourceState.Directory 'WingetMonthlySourcesResetUtc.txt'
            $allowed = $true
            $markerToRead = if (Test-Path -LiteralPath $markerPath -PathType Leaf) {
                $markerPath
            } elseif (Test-Path -LiteralPath $sourceState.MarkerPath -PathType Leaf) {
                # Bereits erfolgte Resets aus dem Übergangsstand zählen für den
                # Monatsrhythmus, statt direkt einen zweiten Reset auszulösen.
                $sourceState.MarkerPath
            } else {
                $null
            }
            try {
                if ($markerToRead) {
                    $lastResetUtc = [DateTime]::MinValue
                    $markerText = Get-Content -LiteralPath $markerToRead -Raw -ErrorAction Stop
                    if ([DateTime]::TryParse($markerText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$lastResetUtc) -and
                        ([DateTime]::UtcNow - $lastResetUtc.ToUniversalTime()).TotalDays -lt 30) {
                        $allowed = $false
                    }
                }
            }
            catch {
                $allowed = $true
            }
            return [PSCustomObject]@{ Allowed = $allowed; Directory = $sourceState.Directory; MarkerPath = $markerPath }
        }

        function Save-WingetSourceResetState {
            param([Parameter(Mandatory)]$State)
            if (-not (Test-Path -LiteralPath $State.Directory -PathType Container)) {
                New-Item -Path $State.Directory -ItemType Directory -Force -ErrorAction Stop | Out-Null
            }
            [IO.File]::WriteAllText($State.MarkerPath, [DateTime]::UtcNow.ToString('o'), [Text.UTF8Encoding]::new($false))
        }

        function Register-LatestWinGetAppInstallerForCurrentUser {
            $allPackages = @(Get-AppxPackage -AllUsers -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.InstallLocation) })
            $currentPackages = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.InstallLocation) })
            $latestPackage = @($allPackages + $currentPackages | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
            $targetVersion = if ($latestPackage.Count -gt 0) { [version]$latestPackage[0].Version } else { [version]'0.0' }
            $currentPackage = @($currentPackages | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
            $currentVersion = if ($currentPackage.Count -gt 0) { [version]$currentPackage[0].Version } else { [version]'0.0' }
            $registrationChanged = $currentVersion -lt $targetVersion
            $wingetAliasPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
            $aliasRegistrationRequired = -not (Test-Path -LiteralPath $wingetAliasPath -PathType Leaf)
            $registrationRequired = $registrationChanged -or $aliasRegistrationRequired
            $aliasRegistrationMessage = ''
            $installedFromGitHub = $false
            $appxTaskRuns = @()

            # Bei einem WinGet.Client/App-Installer-Versionskonflikt kann dessen
            # COM-Reparatur selbst scheitern. In diesem Fall die aktuelle offizielle
            # GitHub-Version dynamisch beziehen und im Benutzerkontext bereitstellen;
            # keine feste Paketversion oder Hashwerte voraussetzen.
            $clientModule = @(Get-Module -ListAvailable -Name Microsoft.WinGet.Client -ErrorAction SilentlyContinue |
                Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending | Select-Object -First 1)
            $moduleVersion = if ($clientModule.Count -gt 0) { try { [version]$clientModule[0].Version } catch { [version]'0.0' } } else { [version]'0.0' }
            $minimumAppInstallerVersion = if ($moduleVersion.Build -ge 0) {
                [version]::new($moduleVersion.Major, $moduleVersion.Minor, $moduleVersion.Build, [Math]::Max(0, $moduleVersion.Revision))
            } else { $moduleVersion }
            if ($moduleVersion -le [version]'0.0') {
                throw 'Microsoft.WinGet.Client ist nicht verfügbar; die erforderliche App-Installer-Version kann nicht ermittelt werden.'
            }
            if ($currentVersion -lt $minimumAppInstallerVersion) {
                $payloadRoot = Join-Path ([IO.Path]::GetTempPath()) ('WindowsUpdate-WinGet-GitHub-' + [guid]::NewGuid().ToString('N'))
                $extractRoot = Join-Path $payloadRoot 'Dependencies'
                $bundlePath = Join-Path $payloadRoot 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'
                $dependenciesZip = Join-Path $payloadRoot 'DesktopAppInstaller_Dependencies.zip'
                try {
                    New-Item -Path $extractRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
                    $releaseBase = 'https://github.com/microsoft/winget-cli/releases/latest/download'
                    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri "$releaseBase/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle" `
                        -OutFile $bundlePath -UseBasicParsing -ErrorAction Stop
                    Invoke-WebRequest -Uri "$releaseBase/DesktopAppInstaller_Dependencies.zip" `
                        -OutFile $dependenciesZip -UseBasicParsing -ErrorAction Stop
                    if ((Get-Item -LiteralPath $bundlePath).Length -le 0 -or (Get-Item -LiteralPath $dependenciesZip).Length -le 0) {
                        throw 'Ein oder mehrere GitHub-Releasepakete sind leer.'
                    }
                    Expand-Archive -LiteralPath $dependenciesZip -DestinationPath $extractRoot -Force -ErrorAction Stop
                    $dependencyPackages = @(Get-ChildItem -LiteralPath $extractRoot -Recurse -File -ErrorAction Stop |
                        Where-Object { $_.Extension -in '.appx', '.msix', '.appxbundle', '.msixbundle' -and $_.FullName -match '(?i)(x64|amd64|neutral)' } |
                        Sort-Object FullName | ForEach-Object FullName)
                    if ($dependencyPackages.Count -eq 0) { throw 'GitHub-Abhängigkeitenpaket enthält keine passenden AppX-Abhängigkeiten.' }
                    $quotedBundlePath = "'" + $bundlePath.Replace("'", "''") + "'"
                    $quotedDependencyList = @($dependencyPackages | ForEach-Object { "'" + ([string]$_).Replace("'", "''") + "'" }) -join ', '
                    $appxTaskResult = Invoke-WinGetCurrentUserAppxTask -Purpose 'aktuelle App-Installer-Version aus GitHub bereitstellen' -ScriptText @"
`$ErrorActionPreference = 'Stop'
`$dependencies = @($quotedDependencyList)
Add-AppxPackage -Path $quotedBundlePath -DependencyPath `$dependencies -ForceUpdateFromAnyVersion -ErrorAction Stop | Out-Null
"@
                    $appxTaskRuns += $appxTaskResult
                    $registeredPackage = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction Stop |
                        Where-Object { $_.Status -eq 'Ok' } | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
                    if ($registeredPackage.Count -eq 0 -or [version]$registeredPackage[0].Version -lt $minimumAppInstallerVersion) {
                        $actualVersion = if ($registeredPackage.Count -gt 0) { [string]$registeredPackage[0].Version } else { 'nicht registriert' }
                        throw "GitHub-Bereitstellung ergab App Installer $actualVersion; benötigt wird mindestens $minimumAppInstallerVersion."
                    }
                    $targetVersion = [version]$registeredPackage[0].Version
                    $currentVersion = $targetVersion
                    $registrationChanged = $true
                    $installedFromGitHub = $true
                }
                catch {
                    throw "App Installer ist für Microsoft.WinGet.Client $minimumAppInstallerVersion zu alt ($currentVersion); Bereitstellung aus dem offiziellen GitHub-Release fehlgeschlagen: $($_.Exception.ToString())"
                }
                finally {
                    Remove-Item -LiteralPath $payloadRoot -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            if ($aliasRegistrationRequired -and -not $registrationChanged) {
                $aliasRegistrationMessage = "WinGet-Ausführungsalias fehlt für den aktuellen Benutzer ($wingetAliasPath); App Installer wird erneut registriert."
            }
            if ($registrationRequired -and -not $installedFromGitHub) {
                $manifestPath = Join-Path ([string]$latestPackage[0].InstallLocation) 'AppxManifest.xml'
                if (-not $installedFromGitHub -and -not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
                    throw "App Installer $targetVersion ist vorhanden, aber sein Manifest fehlt: $manifestPath"
                }
                if (-not $installedFromGitHub) { try {
                    $appxTaskResult = Invoke-WinGetCurrentUserAppxTask -Purpose 'App Installer registrieren' -ScriptText @"
`$ErrorActionPreference = 'Stop'
Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop | Out-Null
"@
                    $appxTaskRuns += $appxTaskResult
                }
                catch {
                    $registrationError = $_
                    if ($registrationError.Exception.Message -notmatch '(?i)Microsoft\.WindowsAppRuntime|Framework.*nicht gefunden|0x80073CF3|0x80073D19') { throw }

                    $payloadRoot = Join-Path ([IO.Path]::GetTempPath()) ('WindowsUpdate-WinGet-GitHub-' + [guid]::NewGuid().ToString('N'))
                    $extractRoot = Join-Path $payloadRoot 'Dependencies'
                    $bundlePath = Join-Path $payloadRoot 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'
                    $dependenciesZip = Join-Path $payloadRoot 'DesktopAppInstaller_Dependencies.zip'
                    try {
                        New-Item -Path $extractRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
                        $releaseBase = 'https://github.com/microsoft/winget-cli/releases/latest/download'
                        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                        Invoke-WebRequest -Uri "$releaseBase/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle" `
                            -OutFile $bundlePath -UseBasicParsing -ErrorAction Stop
                        Invoke-WebRequest -Uri "$releaseBase/DesktopAppInstaller_Dependencies.zip" `
                            -OutFile $dependenciesZip -UseBasicParsing -ErrorAction Stop
                        if ((Get-Item -LiteralPath $bundlePath).Length -le 0 -or (Get-Item -LiteralPath $dependenciesZip).Length -le 0) {
                            throw 'Ein oder mehrere GitHub-Releasepakete sind leer.'
                        }
                        Expand-Archive -LiteralPath $dependenciesZip -DestinationPath $extractRoot -Force -ErrorAction Stop
                        $dependencyPackages = @(Get-ChildItem -LiteralPath $extractRoot -Recurse -File -ErrorAction Stop |
                            Where-Object {
                                $_.Extension -in '.appx', '.msix', '.appxbundle', '.msixbundle' -and
                                $_.FullName -match '(?i)(x64|amd64|neutral)'
                            } | Sort-Object FullName | ForEach-Object FullName)
                        if ($dependencyPackages.Count -eq 0) {
                            throw 'Das GitHub-Abhängigkeitenpaket enthält keine x64-/neutralen AppX-Abhängigkeiten.'
                        }
                        $quotedBundlePath = "'" + $bundlePath.Replace("'", "''") + "'"
                        $quotedDependencyList = @($dependencyPackages | ForEach-Object { "'" + ([string]$_).Replace("'", "''") + "'" }) -join ', '
                        $appxTaskResult = Invoke-WinGetCurrentUserAppxTask -Purpose 'App Installer aus GitHub-Paket bereitstellen' -ScriptText @"
`$ErrorActionPreference = 'Stop'
`$dependencies = @($quotedDependencyList)
Add-AppxPackage -Path $quotedBundlePath -DependencyPath `$dependencies -ForceUpdateFromAnyVersion -ErrorAction Stop | Out-Null
"@
                        $appxTaskRuns += $appxTaskResult
                        $registrationChanged = $true
                        $installedFromGitHub = $true
                    }
                    catch {
                        throw "App Installer konnte nicht aus dem offiziellen GitHub-Release einschließlich Abhängigkeiten bereitgestellt werden. Registrierungsfehler: $($registrationError.Exception.Message) GitHub-Fehler: $($_.Exception.Message)"
                    }
                    finally {
                        Remove-Item -LiteralPath $payloadRoot -Recurse -Force -ErrorAction SilentlyContinue
                    }
                } }
            }

            $aliasRegistered = Test-Path -LiteralPath $wingetAliasPath -PathType Leaf
            if (-not $aliasRegistered) {
                throw "App Installer $targetVersion wurde für den aktuellen Benutzer registriert, aber der WinGet-Ausführungsalias fehlt weiterhin: $wingetAliasPath"
            }

            $registeredPackage = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction Stop |
                Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
            if ($registeredPackage.Count -eq 0 -or [string]$registeredPackage[0].Status -ne 'Ok') {
                throw "App Installer $targetVersion wurde für den aktuellen Benutzer nicht erfolgreich registriert."
            }
            return [pscustomobject]@{
                Version = [string]$registeredPackage[0].Version
                RegistrationChanged = [bool]($registrationChanged -or $aliasRegistrationRequired)
                AliasRegistrationMessage = $aliasRegistrationMessage
                InstalledFromGitHub = [bool]$installedFromGitHub
                TaskRuns = @($appxTaskRuns)
            }
        }

        # Kein generisches .NET-List-Objekt: PowerShell 7 kann dieses beim
        # Rückgabewert einer verschachtelten ScriptBlock-Ausführung fehlerhaft
        # binden ("Argument types do not match"). Ein normales PS-Array ist
        # für die wenigen Paketmanager-Ergebnisse vollkommen ausreichend.
        $result = @()
        $chocoPath = 'C:\ProgramData\chocolatey\bin\choco.exe'
        if (-not $UseChocolatey) {
            $result += [PSCustomObject]@{ Manager='Chocolatey'; Available=$false; Success=$true; Skipped=$true; SkipReason='per Konfiguration deaktiviert'; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='' }
        }
        elseif ($UseJeaForChocolateyUpdates) {
            $result += [PSCustomObject]@{
                Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                Packages=@(); AvailableOutput=''; ActionOutput=''
                JeaChocolateyQueryRequest=[pscustomobject]@{ Mode=$ExecutionMode }
            }
        }
        elseif (Test-Path -LiteralPath $chocoPath) {
            try {
                $availableOutput = & $chocoPath outdated --limit-output 2>&1 | Out-String
                $chocoQueryExitCode = $LASTEXITCODE
                $chocoSourceFailurePattern = '(?i)(Unable to connect to source|Failed to fetch results from .*feed|Der Antwortstatuscode gibt keinen Erfolg an|Response status code does not indicate success|Fehler beim Abrufen der Ergebnisse.*Quelle|Quelle.*nicht erreichbar)'
                $chocoSourceFailures = @($availableOutput -split "`r?`n" | Where-Object { $_ -match $chocoSourceFailurePattern })
                $packages = @($availableOutput -split "`r?`n" | Where-Object { $_ -match '^[^|]+\|[^|]+\|[^|]+' } | ForEach-Object {
                    $fields = @($_ -split '\|', 4)
                    if ($fields.Count -ge 3) {
                        $installedVersion = ([string]$fields[1]).Trim()
                        $availableVersion = ([string]$fields[2]).Trim()
                        # Chocolatey kann bei einem nicht erreichbaren Feed trotzdem
                        # eine Zeile mit der installierten Version in beiden
                        # Versionsfeldern und Exitcode 0 ausgeben. Das ist kein Update.
                        if (-not [string]::Equals($installedVersion, $availableVersion, [StringComparison]::OrdinalIgnoreCase)) {
                            [pscustomobject]@{
                                Name = ([string]$fields[0]).Trim(); Id = ([string]$fields[0]).Trim()
                                InstalledVersion = $installedVersion; AvailableVersion = $availableVersion
                                Source = 'chocolatey'
                            }
                        }
                    }
                } | Sort-Object Id -Unique)
                $excludedChocolateyIdList = @($ExcludedChocolateyIds -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                if ($ExecutionMode -eq 'Install' -and $excludedChocolateyIdList.Count -gt 0 -and $packages.Count -gt 0) {
                    $excludedPackages = @($packages | Where-Object { [string]$_.Id -in $excludedChocolateyIdList })
                    foreach ($excludedPackage in $excludedPackages) {
                        $result += [PSCustomObject]@{
                            Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$true
                            SkipReason="Paket '$($excludedPackage.Id)' wurde bereits im PowerShell-7-Vorabpfad behandelt und wird in diesem Installationslauf nicht erneut gestartet."
                            ExitCode=0; Packages=@($excludedPackage); AvailableOutput=$availableOutput; ActionOutput=''
                        }
                    }
                    $packages = @($packages | Where-Object { [string]$_.Id -notin $excludedChocolateyIdList })
                }
                $chocoQuerySucceeded = $chocoQueryExitCode -in @(0, 2) -and $chocoSourceFailures.Count -eq 0
                $actionOutput = if ($chocoQuerySucceeded) { '' } else { 'Chocolatey-Abfrage unvollständig; Paketupdates sind nicht verlässlich bestimmbar. Details im Log.' }
                $exitCode = $chocoQueryExitCode
                $chocoSplitResultHandled = $false
                if ($ExecutionMode -eq 'Install' -and $packages.Count -gt 0) {
                    if ($UseJeaForChocolateyUpdates) {
                        $result += [pscustomobject]@{
                            Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                            Packages=@($packages); AvailableOutput=$availableOutput; ActionOutput=''
                            JeaChocolateyUpdateRequest=[pscustomobject]@{ Packages=@($packages); AvailableOutput=$availableOutput }
                        }
                        $chocoSplitResultHandled = $true
                    }
                    else {
                    $upgradeOutput = & $chocoPath upgrade all -y 2>&1 | Out-String
                    $upgradeExitCode = $LASTEXITCODE
                    if (-not [string]::IsNullOrWhiteSpace($upgradeOutput)) {
                        $actionOutput = (@($actionOutput, $upgradeOutput.Trim()) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`r`n"
                    }
                    $exitCode = $upgradeExitCode

                    # Chocolatey kann mehrere Pakete erfolgreich aktualisieren,
                    # bevor ein späteres Paket (zum Beispiel wegen einer
                    # abweichenden Prüfsumme) fehlschlägt. Erfolg und Nacharbeit
                    # pro Paket aus der Chocolatey-Zusammenfassung trennen.
                    $chocoSucceededNames = @(
                        foreach ($line in ($upgradeOutput -split "`r?`n")) {
                            $match = [regex]::Match([string]$line, '(?i)^\s*The upgrade of (?<Name>.+?) was successful\.?\s*$')
                            if ($match.Success) { $match.Groups['Name'].Value.Trim() }
                        }
                    )
                    $chocoFailedIds = @(
                        foreach ($line in ($upgradeOutput -split "`r?`n")) {
                            $match = [regex]::Match([string]$line, '(?i)^\s*-\s*(?<Id>[^\s(]+)\s+\(exited\s+(?<Code>[^)]+)\)')
                            if ($match.Success) { $match.Groups['Id'].Value.Trim() }
                        }
                    ) | Select-Object -Unique

                    $chocoSucceededPackages = @(
                        foreach ($candidate in $packages) {
                            if ($chocoSucceededNames -contains [string]$candidate.Id -or
                                $chocoSucceededNames -contains [string]$candidate.Name) { $candidate }
                        }
                    )
                    $chocoFailedPackages = @(
                        foreach ($failedId in $chocoFailedIds) {
                            $matchedPackage = @($packages | Where-Object { [string]$_.Id -ieq [string]$failedId -or [string]$_.Name -ieq [string]$failedId } | Select-Object -First 1)
                            if ($matchedPackage.Count -gt 0) { $matchedPackage[0] }
                            else {
                                [pscustomobject]@{
                                    Name = [string]$failedId; Id = [string]$failedId
                                    InstalledVersion = ''; AvailableVersion = ''; Source = 'chocolatey'
                                }
                            }
                        }
                    )

                    if ($chocoFailedPackages.Count -gt 0 -or $upgradeExitCode -ne 0) {
                        if ($chocoSucceededPackages.Count -eq 0 -and $chocoSucceededNames.Count -eq 0 -and $chocoFailedIds.Count -gt 0) {
                            $chocoFailedPackages = @($packages | Where-Object { [string]$_.Id -in $chocoFailedIds })
                        }
                        if ($chocoFailedPackages.Count -eq 0) {
                            $chocoFailedPackages = @($packages | Where-Object { $_ -notin $chocoSucceededPackages })
                        }

                        if ($chocoSucceededPackages.Count -gt 0) {
                            $result += [pscustomobject]@{
                                Manager='Chocolatey'; Available=$true; Success=$true; Skipped=$false; SkipReason=''
                                ExitCode=0; Packages=$chocoSucceededPackages; AvailableOutput=$availableOutput
                                ActionOutput=$upgradeOutput
                            }
                        }

                        $failureSummary = if ($chocoFailedIds.Count -gt 0) {
                            "Chocolatey konnte $($chocoFailedPackages.Count) Paket(e) nicht aktualisieren ($($chocoFailedIds -join ', ')). Erfolgreich abgeschlossene Pakete sind separat aufgeführt. Bitte die fehlgeschlagenen Pakete manuell prüfen; Prüfsummenprüfung bleibt aktiv."
                        } else {
                            'Chocolatey meldet einen Installationsfehler. Erfolgreich abgeschlossene Pakete sind separat aufgeführt; die übrigen gefundenen Pakete bitte manuell prüfen. Prüfsummenprüfung bleibt aktiv.'
                        }
                        $result += [pscustomobject]@{
                            Manager='Chocolatey'; Available=$true; Success=$false; Skipped=$false; SkipReason=''
                            ExitCode=$upgradeExitCode; Packages=$chocoFailedPackages; AvailableOutput=$availableOutput
                            ActionOutput=$upgradeOutput; DiagnosticOutput=$upgradeOutput
                            RequiresManualAction=$true; ManualActionText=$failureSummary
                        }
                        $chocoSplitResultHandled = $true
                    }

                    if (-not $chocoSplitResultHandled -and $chocoSucceededPackages.Count -gt 0) { $packages = $chocoSucceededPackages }
                    }
                }
                if (-not $chocoSplitResultHandled) {
                    $chocoSuccess = $chocoQuerySucceeded -and ($ExecutionMode -ne 'Install' -or $exitCode -eq 0)
                    $chocoDiagnostic = if ($chocoSourceFailures.Count -gt 0) {
                        (@($chocoSourceFailures | ForEach-Object {
                            ([string]$_ -replace '(?i)(https?://)[^/@\s]+:[^/@\s]+@', '$1<redacted>@' -replace '(?i)([?&](?:password|passwd|token|apikey|api_key|key)=)[^&\s''"]+', '$1<redacted>')
                        }) -join [Environment]::NewLine)
                    } elseif (-not $chocoQuerySucceeded) {
                        ([string]$availableOutput -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 10) -join [Environment]::NewLine
                    } else { '' }
                    $chocoResult = [PSCustomObject]@{ Manager='Chocolatey'; Available=$true; Success=$chocoSuccess; Skipped=$false; SkipReason=''; ExitCode=$exitCode; Packages=$packages; AvailableOutput=$availableOutput; ActionOutput=$actionOutput }
                    if (-not [string]::IsNullOrWhiteSpace($chocoDiagnostic)) {
                        Add-Member -InputObject $chocoResult -NotePropertyName DiagnosticOutput -NotePropertyValue $chocoDiagnostic
                    }
                    $result += $chocoResult
                }
            }
            catch {
                $result += [PSCustomObject]@{ Manager='Chocolatey'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='Chocolatey-Abfrage fehlgeschlagen; Details im Log.'; DiagnosticOutput=$_.Exception.ToString() }
            }
        }
        else {
            $result += [PSCustomObject]@{ Manager='Chocolatey'; Available=$false; Success=$true; Skipped=$false; SkipReason=''; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='' }
        }

        if (-not $UseWinget) {
            $result += [PSCustomObject]@{ Manager='Winget'; Available=$false; Success=$true; Skipped=$true; SkipReason='per Konfiguration deaktiviert'; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='' }
        }
        elseif ((Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name InstallationType -ErrorAction SilentlyContinue).InstallationType -eq 'Server Core') {
            $result += [PSCustomObject]@{ Manager='Winget'; Available=$false; Success=$true; Skipped=$true; SkipReason='Auf Server Core nicht unterstützt'; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='' }
        }
        elseif ($isSystemContext) {
            $result += [PSCustomObject]@{ Manager='Winget'; Available=$false; Success=$true; Skipped=$true; SkipReason='SYSTEM-Kontext (Winget ist benutzerbezogen)'; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='' }
        }
        else {
            $script:WindowsUpdatePortableWinGetPath = $null
            $wingetPortableMode = $false
            $isWindowsServer2019 = $false
            $portableFallbackSupported = $false
            $wingetInstallScriptSupported = $true
            $wingetBuildUnsupported = $false
            try {
                $osInformation = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
                $isWindowsServer2019 = ([int]$osInformation.ProductType -gt 1) -and ([int]$osInformation.BuildNumber -eq 17763)
                $portableFallbackSupported = ([int]$osInformation.BuildNumber -ge 17763)
                if ([int]$osInformation.BuildNumber -lt 17763) {
                    $wingetInstallScriptSupported = $false
                    $wingetBuildUnsupported = $true
                }
            }
            catch { }
            if ($wingetBuildUnsupported) {
                $result += [PSCustomObject]@{ Manager='Winget'; Available=$false; Success=$true; Skipped=$true; SkipReason='Windows-Build älter als 17763'; ExitCode=$null; Packages=@(); AvailableOutput=''; ActionOutput='' }
                return @($result)
            }
            $wingetPath = if ($PreferPortableWinGet) { $null } else { Resolve-WingetExecutable }
            $wingetBootstrapMessage = ''
            $wingetDiagnosticOutput = ''
            $wingetInteractiveUserDiagnosticOutput = ''
            $wingetPreparationSucceeded = $true
            $wingetReconnectRequired = $false
            $monthlySourceResetPerformed = $false
            $appInstallerRegistrationChanged = $false
            $wingetQuerySources = @()
            $wingetModuleUseAllowed = -not $ConfirmWinGetSource
            if ($PreferPortableWinGet) {
                if (-not $portableFallbackSupported) {
                    $result += [PSCustomObject]@{
                        Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                        Packages=@(); AvailableOutput=''; ActionOutput='Der portable WinGet-Fallback benötigt mindestens Windows-Build 17763; anschließend entscheidet der Starttest der CLI.'
                        DiagnosticOutput='Das Zielbetriebssystem erfüllt die Mindestversion des portablen WinGet-Fallbacks nicht.'
                    }
                    return @($result)
                }
                try {
                    $portableClient = Get-WinGetPortableClientFromGitHub
                    $script:WindowsUpdatePortableWinGetPath = [string]$portableClient.Path
                    $wingetPath = [string]$portableClient.Path
                    $wingetPortableMode = $true
                    $wingetModuleUseAllowed = $false
                    $cacheState = if ($portableClient.Cached) { 'aus lokalem Cache' } else { 'neu aus dem aktuellen GitHub-Release entpackt' }
                    $wingetBootstrapMessage += " Ergänze den AppX-Reparaturversuch mit winget-install.ps1 durch die portable WinGet-CLI aus dem offiziellen GitHub-Release ($($portableClient.Version), $cacheState); AppX-Paketbestand und Bereitstellung bleiben unverändert."
                }
                catch {
                    $portableFailure = $_.Exception.ToString()
                    $result += [PSCustomObject]@{
                        Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                        Packages=@(); AvailableOutput=''; ActionOutput='Portabler WinGet-Fallback aus GitHub konnte nicht bereitgestellt werden; Details im Laufprotokoll.'
                        DiagnosticOutput=$portableFailure
                    }
                    return @($result)
                }
            }
            elseif ($isWindowsServer2019) {
                $installedWingetPath = $wingetPath
                $installedWingetHealth = Test-WingetExecutable -Path $installedWingetPath
                try {
                    # Zuerst das aktuelle Release online ermitteln und
                    # bereitstellen. Bei API-/Downloadfehlern bleibt als
                    # Rückfall die lokal installierte, startfähige CLI.
                    $portableClient = Get-WinGetPortableClientFromGitHub
                    $script:WindowsUpdatePortableWinGetPath = [string]$portableClient.Path
                    $wingetPath = [string]$portableClient.Path
                    $wingetPortableMode = $true
                    $wingetModuleUseAllowed = $false
                    $cacheState = if ($portableClient.Cached) { 'aus lokalem Cache' } else { 'neu aus dem aktuellen GitHub-Release entpackt' }
                    $wingetBootstrapMessage += " Windows Server 2019: experimentelle WinGet-CLI $($portableClient.Version) $cacheState; PowerShell-Modul und AppX-Registrierungsreparatur werden umgangen."
                }
                catch {
                    $githubFailure = $_.Exception.ToString()
                    if ($installedWingetHealth.Works) {
                        $script:WindowsUpdatePortableWinGetPath = [string]$installedWingetPath
                        $wingetPath = [string]$installedWingetPath
                        $wingetPortableMode = $true
                        $wingetModuleUseAllowed = $false
                        $wingetBootstrapMessage += " WinGet-GitHub-Fallback: Der API-/Releaseabruf ist fehlgeschlagen; die geprüfte, lokal installierte CLI '$installedWingetPath' wird verwendet ($($installedWingetHealth.Output))."
                        $wingetDiagnosticOutput += "WinGet-GitHub-Fehler (lokaler Fallback verwendet):`r`n$githubFailure`r`n"
                    } else {
                        $wingetPreparationSucceeded = $false
                        $wingetBootstrapMessage += ' Experimentelle WinGet-CLI konnte weder lokal noch aus GitHub bereitgestellt werden; die GitHub-API oder der Release-Download kann beispielsweise durch ein Ratenlimit gesperrt sein.'
                        $wingetDiagnosticOutput += "Lokale WinGet-CLI:`r`n$($installedWingetHealth.DiagnosticOutput)`r`nWinGet-GitHub-Extraktion:`r`n$githubFailure`r`n"
                    }
                }
            }
            if ($ExecutionMode -in @('Check', 'Install') -and $wingetInstallScriptSupported) {
                $wingetPreflightHealth = Test-WingetExecutable -Path $wingetPath
                if (-not $wingetPreflightHealth.Works) {
                    $result += [PSCustomObject]@{
                        Manager = 'Winget'; Available = $true; Success = $false; Skipped = $false; SkipReason = ''
                        ExitCode = $null; Packages = @(); AvailableOutput = ''
                        ActionOutput = 'WinGet fehlt oder startet nicht; Reparatur über das aktuelle winget-install.ps1 erforderlich.'
                        DiagnosticOutput = [string]$wingetPreflightHealth.DiagnosticOutput
                        RequiresWinGetInstallScript = $true
                        PortableFallbackSupported = $portableFallbackSupported
                    }
                    return @($result)
                }
            }
            if ($ExecutionMode -eq 'Check' -and $wingetPath -and -not $wingetPortableMode -and $wingetPreparationSucceeded) {
                # WinGet.Client benötigt für seine COM-Abfrage eine AppX-
                # Registrierung im tatsächlich ausführenden Benutzerkonto.
                # Eine winget.exe im WindowsApps-Verzeichnis allein reicht
                # nicht: ein Paket, das nur für einen anderen Benutzer oder
                # nur für SYSTEM gestaged ist, lässt den Modulaufruf scheitern.
                try {
                    $appInstallerRegistration = Register-LatestWinGetAppInstallerForCurrentUser
                    if ($appInstallerRegistration.RegistrationChanged) {
                        $appInstallerRegistrationChanged = $true
                        $wingetPath = if ($PreferPortableWinGet) { $null } else { Resolve-WingetExecutable }
                        $wingetBootstrapMessage += " App Installer $($appInstallerRegistration.Version) für den aktuellen Remoting-Benutzer registriert; WinGet-Abfrage wird in einer neuen Verbindung fortgesetzt."
                        if (-not [string]::IsNullOrWhiteSpace([string]$appInstallerRegistration.AliasRegistrationMessage)) {
                            $wingetBootstrapMessage += " $($appInstallerRegistration.AliasRegistrationMessage)"
                        }
                        foreach ($taskRun in @($appInstallerRegistration.TaskRuns)) {
                            $wingetBootstrapMessage += " AppX-Aufgabe: Konto=$($taskRun.UserName); Anmeldetyp=$($taskRun.LogonType)."
                        }
                        if ($appInstallerRegistration.InstalledFromGitHub) {
                            $wingetBootstrapMessage += ' App Installer und fehlende Abhängigkeiten wurden aus dem offiziellen WinGet-GitHub-Release bereitgestellt.'
                        }
                        $wingetReconnectRequired = $true
                    } else {
                        $wingetBootstrapMessage += " App Installer $($appInstallerRegistration.Version) ist für den aktuellen Remoting-Benutzer bereits registriert."
                    }
                }
                catch {
                    $wingetPreparationSucceeded = $false
                    $wingetModuleUseAllowed = $false
                    $registrationFailure = $_.Exception.ToString()
                    $wingetBootstrapMessage += ' Direkte AppX-Bereitstellung/Registrierung des App Installers fehlgeschlagen; winget-install.ps1 -Force wird als alternativer Reparaturweg über Windows PowerShell 5.1 angefordert.'
                    $wingetDiagnosticOutput += "App-Installer-Registrierung (direkter GitHub/AppX-Weg):`r`n$registrationFailure`r`n"
                    if ($ExecutionMode -in @('Check', 'Install') -and $wingetInstallScriptSupported) {
                        $result += [PSCustomObject]@{
                            Manager = 'Winget'; Available = $true; Success = $false; Skipped = $false; SkipReason = ''
                            ExitCode = $null; Packages = @(); AvailableOutput = ''
                            ActionOutput = 'Direkte AppX-Bereitstellung des App Installers fehlgeschlagen; winget-install.ps1 -Force wird als alternativer Reparaturweg ausgeführt.'
                            DiagnosticOutput = $wingetDiagnosticOutput
                            RequiresWinGetInstallScript = $true
                            PortableFallbackSupported = $portableFallbackSupported
                        }
                        return @($result)
                    }
                    else {
                        $wingetBootstrapMessage += ' Das alternative winget-install.ps1 ist für dieses Ziel oder diesen Modus nicht verfügbar.'
                    }
                }
            }
            if ($ExecutionMode -in @('Check', 'Install') -and $wingetPath -and $wingetPreparationSucceeded) {
                try {
                    $sourceStatus = Invoke-WindowsUpdateHiddenProcess -Path $wingetPath -Arguments @('source','list','--name','winget','--disable-interactivity') -TimeoutSeconds 45
                    $updatedMatch = [regex]::Match([string]$sourceStatus.Output, '(?im)^\s*(?:Updated|Aktualisiert|SourceListUpdated)\s*:?\s+(?<Value>.+?)\s*$')
                    $sourceNeedsRecovery = $updatedMatch.Success -and $updatedMatch.Groups['Value'].Value.Trim() -match '^(?i:Never|Nie)$'
                    if ($ConfirmWinGetSource -and ([int]$sourceStatus.ExitCode -ne 0 -or -not $updatedMatch.Success -or $sourceNeedsRecovery)) {
                        throw "WinGet-Quelle winget in frischer Verbindung nicht als aktualisiert bestätigt: $($sourceStatus.Output)"
                    }
                    if ($sourceNeedsRecovery) {
                        $wingetBootstrapMessage += " WinGet-Quelle 'winget' meldet Aktualisiert=Nie; prüfe das offizielle Quellenpaket."
                    }
                    if (-not $ConfirmWinGetSource) {
                        $refreshSourcePackage = $RequestWinGetSourceReset -or $SourcePackageRefreshPerformed -or $sourceNeedsRecovery
                        $sourcePackageRegistration = Ensure-WinGetSourcePackageForCurrentUser -Refresh:$refreshSourcePackage -RepairStaleSource:$sourceNeedsRecovery
                        if ($sourcePackageRegistration.CleanupDiagnostic) { $wingetDiagnosticOutput += "Quellenpaket-Bereinigung: $($sourcePackageRegistration.CleanupDiagnostic)`r`n" }
                        if ($sourcePackageRegistration.Output -match '__WINGETSOURCE__SUCCESS') {
                            if ($sourcePackageRegistration.Refreshed) {
                                $wingetBootstrapMessage += " WinGet-Quellenpaket für den aktuellen Benutzer nach leerer Abfrage erneuert (Version $($sourcePackageRegistration.Version))."
                            } else {
                                $wingetBootstrapMessage += " WinGet-Quellenpaket für den aktuellen Benutzer verfügbar (Version $($sourcePackageRegistration.Version))."
                            }
                        }
                        if ($sourcePackageRegistration.Repaired -and -not $RequestWinGetSourceReset) {
                            $sourceVersionText = [string]$sourcePackageRegistration.Version
                            $reasonText = "WinGet-Quellenpaket V2 wurde gezielt neu registriert und die Quelle aktualisiert (Version $sourceVersionText)"
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                                Packages=@(); AvailableOutput=''; ActionOutput="$reasonText; Prüfung in frischer Verbindung erforderlich."
                                BootstrapMessage=$wingetBootstrapMessage; RetryAfterSourceRepair=$true; RetryReason=$reasonText
                            }
                            return @($result)
                        }
                        if (-not $RequestWinGetSourceReset -and ($sourcePackageRegistration.Changed -or $appInstallerRegistrationChanged -or $sourceNeedsRecovery)) {
                            # Registrierung und Quellenpflege zentral außerhalb der
                            # ersten Abfrage abschließen. Der zentrale Ablauf führt
                            # den vollständigen Quellenreset aus und startet danach
                            # eine frische Verbindung.
                            $sourceVersionText = [string]$sourcePackageRegistration.Version
                            $reasonText = if ($appInstallerRegistrationChanged) {
                                'App-Installer-Registrierung geändert'
                            } elseif ($sourceNeedsRecovery) {
                                "WinGet-Quelle meldet Aktualisiert=Nie; Quellenpaket $sourceVersionText geprüft/erneuert"
                            } else {
                                "Quellenpaket $sourceVersionText registriert/erneuert"
                            }
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                                Packages=@(); AvailableOutput=''; ActionOutput="$reasonText; zentrale Quelleninitialisierung und Prüfung in frischer Verbindung erforderlich."
                                BootstrapMessage=$wingetBootstrapMessage; RetryAfterSourceReset=$true; RetryReason=$reasonText
                            }
                            return @($result)
                        }
                    }
                }
                catch {
                    if ($ConfirmWinGetSource) { throw }
                    $wingetPreparationSucceeded = $false
                    $wingetBootstrapMessage += ' WinGet-Quellenpaket konnte für den aktuellen Benutzer nicht registriert werden; Details im Log.'
                    $wingetDiagnosticOutput += "WinGet-Quellenpaket:`r`n$($_.Exception.ToString())`r`n$($_.InvocationInfo.PositionMessage)`r`n$($_.ScriptStackTrace)`r`n"
                    if ($wingetPortableMode) {
                        try {
                            $sourceRecovery = Invoke-WindowsUpdateHiddenProcess -Path $wingetPath -Arguments @('source','update','--name','winget','--disable-interactivity') -TimeoutSeconds 45
                            if ($sourceRecovery.ExitCode -ne 0 -or $sourceRecovery.Output -match '(?im)^\s*(Abgebrochen|Cancelled|Canceled)\s*$|Fehler beim Versuch, die Quelle zu aktualisieren|Failed when attempting to update source') { throw "CLI-Quellenupdate nicht bestätigt: $($sourceRecovery.Output)" }
                            $wingetPreparationSucceeded = $true
                            $wingetDiagnosticOutput += "Portable CLI hat Quellenupdate nach AppX-Fehler bestätigt:`r`n$($sourceRecovery.Output)`r`n"
                        } catch {
                            $wingetDiagnosticOutput += "CLI-Quellenwiederherstellung:`r`n$($_.Exception.ToString())`r`n"
                        }
                    }
                }
            }
            if ($ExecutionMode -in @('Check', 'Install') -and $wingetPath -and $wingetPreparationSucceeded) {
                $sourceResetState = Get-WingetSourceResetState
                $monthlySourceResetState = Get-WingetMonthlySourceResetState
                if ($RequestWinGetSourceReset) {
                    if ($sourceResetState.Allowed) {
                        $contextReset = Invoke-WindowsUpdateHiddenProcess -Path $wingetPath -Arguments @('source','reset','--name','winget','--force','--disable-interactivity') -TimeoutSeconds 180
                        if ([int]$contextReset.ExitCode -ne 0) { throw "WinGet-Quellenreset im Suchkontext fehlgeschlagen: Exitcode=$($contextReset.ExitCode); $($contextReset.Output)" }
                    }
                    $contextUpdate = Invoke-WindowsUpdateHiddenProcess -Path $wingetPath -Arguments @('source','update','--name','winget','--disable-interactivity') -TimeoutSeconds 180
                    if ([int]$contextUpdate.ExitCode -ne 0 -or [string]$contextUpdate.Output -match '(?im)^\s*(Abgebrochen|Cancelled|Canceled|Fehler beim Versuch|Failed)') { throw "WinGet-Quellenupdate im Suchkontext nicht bestätigt: $($contextUpdate.Output)" }
                    $contextUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
                    if ($sourceResetState.Allowed) {
                        $wingetBootstrapMessage += " WinGet-Quelle winget im Suchkonto '$contextUser' zurückgesetzt und aktualisiert."
                        try {
                            Save-WingetSourceResetState -State $sourceResetState
                            Save-WingetSourceResetState -State $monthlySourceResetState
                        }
                        catch { $wingetBootstrapMessage += " WinGet-Resetzeit konnte nicht gespeichert werden: $($_.Exception.Message)" }
                    } else {
                        $wingetBootstrapMessage += " WinGet-Quelle winget im Suchkonto '$contextUser' aktualisiert. Der letzte Reset liegt weniger als 24 Stunden zurück."
                    }
                    $result += [PSCustomObject]@{
                        Manager='Winget'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                        Packages=@(); AvailableOutput=''; ActionOutput=''; BootstrapMessage=$wingetBootstrapMessage
                        DiagnosticOutput=$wingetDiagnosticOutput; ConfirmWinGetSource=$true
                    }
                    return @($result)
                }
                elseif (-not $ConfirmWinGetSource -and $monthlySourceResetState.Allowed -and $sourceResetState.Allowed) {
                    $result += [PSCustomObject]@{
                        Manager='Winget'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                        Packages=@(); AvailableOutput=''; ActionOutput='Monatlicher Quellenreset ist fällig; zentrale Quelleninitialisierung und Prüfung in frischer Verbindung erforderlich.'
                        BootstrapMessage=$wingetBootstrapMessage; RetryAfterMonthlySourceReset=$true; RetryReason='Monatlicher Quellenreset'
                    }
                    return @($result)
                }
                elseif ($monthlySourceResetState.Allowed -and -not $sourceResetState.Allowed) {
                    $wingetBootstrapMessage += ' Monatlicher WinGet-Quellenreset ist fällig, wird aber wegen des 24-Stunden-Schutzes beim nächsten Lauf nachgeholt.'
                }
            }
            if ($ExecutionMode -eq 'Check' -and $wingetPreparationSucceeded) {
                if (-not $wingetPortableMode -and -not $ConfirmWinGetSource) {
                # Microsoft.WinGet.Client 1.29.380+ benötigt für Aufrufe in
                # erhöhten Sitzungen auch einen App-Installer derselben
                # Mindestgeneration. Bei einem älteren DesktopAppInstaller
                # kann winrtact.dll den wsmprovhost-Prozess zum Absturz bringen;
                # der Fehler ist dann nicht mehr per PowerShell-Catch fangbar.
                $clientModule = @(Get-Module -ListAvailable -Name Microsoft.WinGet.Client -ErrorAction SilentlyContinue |
                    Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending |
                    Select-Object -First 1)
                $currentAppInstaller = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                    Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending |
                    Select-Object -First 1)
                $clientModuleVersion = if ($clientModule.Count -gt 0) { try { [version]$clientModule[0].Version } catch { [version]'0.0' } } else { [version]'0.0' }
                $appInstallerVersion = if ($currentAppInstaller.Count -gt 0) { try { [version]$currentAppInstaller[0].Version } catch { [version]'0.0' } } else { [version]'0.0' }
                $minimumElevatedAppInstallerVersion = if ($clientModuleVersion -ge [version]'1.29.380.0') {
                    $clientModuleVersion
                } else {
                    [version]'0.0'
                }

                if ($clientModuleVersion -ge $minimumElevatedAppInstallerVersion -and
                    $appInstallerVersion -lt $minimumElevatedAppInstallerVersion) {
                    $wingetBootstrapMessage += " Versionskonflikt erkannt: Microsoft.WinGet.Client $clientModuleVersion benötigt für erhöhte Abfragen App Installer $minimumElevatedAppInstallerVersion oder neuer; registriert ist $appInstallerVersion."
                    try {
                        Import-Module Microsoft.WinGet.Client -Force -ErrorAction Stop
                        $null = Repair-WinGetPackageManager -Latest -Force -ErrorAction Stop
                        $currentAppInstaller = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
                            Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending |
                            Select-Object -First 1)
                        $appInstallerVersion = if ($currentAppInstaller.Count -gt 0) { try { [version]$currentAppInstaller[0].Version } catch { [version]'0.0' } } else { [version]'0.0' }
                        if ($appInstallerVersion -lt $minimumElevatedAppInstallerVersion) {
                            throw "App-Installer-Reparatur abgeschlossen, aber registrierte Version $appInstallerVersion bleibt unter der benötigten Version $minimumElevatedAppInstallerVersion."
                        }
                        $wingetPath = if ($PreferPortableWinGet) { $null } else { Resolve-WingetExecutable }
                        $wingetBootstrapMessage += " App Installer wurde auf Version $appInstallerVersion repariert; WinGet-Abfrage wird in einer neuen Verbindung fortgesetzt."
                        $wingetReconnectRequired = $true
                    }
                    catch {
                        # Die WinGet-CLI kann weiterhin korrekt abfragen, auch
                        # wenn der PowerShell-Client nicht zur AppX-Version
                        # passt. Den inkompatiblen nativen Modulaufruf deshalb
                        # unterlassen und den Reparaturfehler nachvollziehbar
                        # protokollieren, statt den WSMan-Host abstürzen zu lassen.
                        $wingetModuleUseAllowed = $false
                        $wingetBootstrapMessage += ' App-Installer-Reparatur nicht abgeschlossen; PowerShell-Modulabfrage wird ausgelassen und die WinGet-CLI verwendet.'
                        $wingetDiagnosticOutput += "WinGet-Komponentenreparatur:`r`n$($_.Exception.ToString())`r`n"
                    }
                }
                }

                $wingetHealth = Test-WingetExecutable -Path $wingetPath
                if (-not $wingetHealth.Works -and $wingetPortableMode) {
                    $wingetPreparationSucceeded = $false
                    $wingetBootstrapMessage += " Die experimentelle WinGet-CLI aus GitHub lässt sich nicht ausführen ($($wingetHealth.Output))."
                    $wingetDiagnosticOutput += "WinGet-GitHub-CLI-Test:`r`n$($wingetHealth.DiagnosticOutput)`r`n"
                }
                elseif (-not $wingetHealth.Works) {
                    if ($ExecutionMode -in @('Check', 'Install') -and $wingetInstallScriptSupported) {
                        $result += [PSCustomObject]@{
                            Manager = 'Winget'; Available = $true; Success = $false; Skipped = $false; SkipReason = ''
                            ExitCode = $null; Packages = @(); AvailableOutput = ''
                            ActionOutput = 'WinGet fehlt oder startet nicht; das aktuelle winget-install.ps1 muss in Windows PowerShell 5.1 ausgeführt und die Prüfung danach neu gestartet werden.'
                            DiagnosticOutput = [string]$wingetHealth.DiagnosticOutput
                            RequiresWinGetInstallScript = $true
                            PortableFallbackSupported = $portableFallbackSupported
                        }
                        return $result
                    }
                    $healthProblems = @()
                    if (-not $wingetHealth.Works) { $healthProblems += "winget.exe: $($wingetHealth.Output)" }
                    $wingetBootstrapMessage += " WinGet auf $env:COMPUTERNAME ($serverCaption) ist nicht funktionsfähig ($($healthProblems -join '; ')); starte Reparatur."
                    try {
                        Import-Module Microsoft.WinGet.Client -Force -ErrorAction Stop
                        $null = Repair-WinGetPackageManager -Latest -Force -ErrorAction Stop
                        Assert-WinGetPackageManager -ErrorAction Stop | Out-Null
                        $moduleVersion = [string](Get-WinGetVersion -ErrorAction Stop)
                        $wingetBootstrapMessage += " Reparatur über Microsoft.WinGet.Client abgeschlossen ($moduleVersion)."
                        $appInstallerRegistration = Register-LatestWinGetAppInstallerForCurrentUser
                        $registrationText = if ($appInstallerRegistration.RegistrationChanged) { 'für den aktuellen Benutzer registriert' } else { 'bereits für den aktuellen Benutzer registriert' }
                        $wingetBootstrapMessage += " App Installer $($appInstallerRegistration.Version) $registrationText."
                        if (-not [string]::IsNullOrWhiteSpace([string]$appInstallerRegistration.AliasRegistrationMessage)) {
                            $wingetBootstrapMessage += " $($appInstallerRegistration.AliasRegistrationMessage)"
                        }
                        if ($appInstallerRegistration.InstalledFromGitHub) {
                            $wingetBootstrapMessage += ' App Installer und fehlende Abhängigkeiten wurden aus dem offiziellen WinGet-GitHub-Release bereitgestellt.'
                        }
                        $wingetPath = if ($PreferPortableWinGet) { $null } else { Resolve-WingetExecutable }
                        $wingetHealth = Test-WingetExecutable -Path $wingetPath -FreshPowerShell
                        if (-not $wingetHealth.Works) { throw "WinGet ist nach der Reparatur weiterhin nicht funktionsfähig: $($wingetHealth.Output)" }
                        $wingetBootstrapMessage += " Reparatur erfolgreich; $($wingetHealth.Output)"
                        $wingetReconnectRequired = $true
                    }
                    catch {
                        $wingetPreparationSucceeded = $false
                        $wingetBootstrapMessage += ' Reparatur fehlgeschlagen; Details im Log.'
                        $wingetDiagnosticOutput += "WinGet-Reparatur:`r`n$($_.Exception.ToString())`r`n"
                    }
                }
            }

            if (-not $wingetPreparationSucceeded -or $wingetReconnectRequired) {
                $retryFreshConnection = $wingetReconnectRequired -or
                    $wingetBootstrapMessage -match '(?i)(0x800706ba|-2147023174|Failed to create instance|RPC server is unavailable|RPC-Server nicht verfügbar)'
                $retryReason = if ($wingetReconnectRequired) { 'WinGet nach Reparatur oder App-Installer-Registrierung' } else { '' }
                $result += [PSCustomObject]@{
                    Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                    Packages=@(); AvailableOutput=''; ActionOutput=$wingetBootstrapMessage; BootstrapMessage=$wingetBootstrapMessage; DiagnosticOutput=$wingetDiagnosticOutput
                    RetryFreshConnection=$retryFreshConnection; RetryReason=$retryReason
                    RetryAfterMonthlySourceReset=$monthlySourceResetPerformed
                }
            }
            else {
                try {
                $env:PROCESSOR_ARCHITECTURE = 'AMD64'
                $wingetCliFallback = $false
                if ($ExecutionMode -eq 'Install') {
                    # Im Installationslauf wird der Maschinen-Scope zuerst
                    # gezielt abgefragt. Die Benutzer-Scope-Abfrage folgt erst
                    # nach Abschluss dieser Pakete in der interaktiven Sitzung.
                    $cliQueryResult = Invoke-WingetCliUpgradeQuery -Path $wingetPath -Scope machine
                    $availableOutput = [string]$cliQueryResult.Output
                    $wingetQuerySources = @($cliQueryResult.Sources)
                    $wingetCliFallback = $true
                    $machineScopeSummary = "WinGet-Installationsabfrage auf Maschinen-Scope begrenzt; Quellen $(@($cliQueryResult.Sources) -join ', ')."
                    if (@($cliQueryResult.FailedSources).Count -gt 0) {
                        $machineScopeSummary += " Quellenfehler: $(@($cliQueryResult.FailedSources).Count)."
                    }
                    $wingetDiagnosticOutput = "$machineScopeSummary`r`n$([string]$cliQueryResult.DiagnosticOutput)"
                }
                elseif (-not $wingetModuleUseAllowed) {
                    # Bei bekannt inkompatiblen Modul-/AppX-Versionen ist der
                    # PowerShell-Aufruf nicht sicher: winrtact.dll kann den
                    # gesamten WSMan-Anbieterhost beenden. Die CLI bleibt der
                    # native, versionsgebundene WinGet-Einstiegspunkt.
                    $cliQueryResult = Invoke-WingetCliUpgradeQuery -Path $wingetPath
                    $availableOutput = [string]$cliQueryResult.Output
                    $wingetQuerySources = @($cliQueryResult.Sources)
                    $wingetCliFallback = $true
                    $cliCompatibilitySummary = "WinGet-CLI-Abfrage; Quellen $(@($cliQueryResult.Sources) -join ', ')."
                    if (@($cliQueryResult.FailedSources).Count -gt 0) {
                        $cliCompatibilitySummary += " Quellenfehler: $(@($cliQueryResult.FailedSources).Count)."
                    }
                    $wingetDiagnosticOutput = "$cliCompatibilitySummary`r`n$([string]$cliQueryResult.DiagnosticOutput)"
                }
                else {
                try {
                    $availableOutput = Get-WingetModuleUpdateOutput
                }
                catch {
                    $moduleQueryFailure = ([string]$_.Exception.Message -replace '\s+', ' ').Trim()
                    $moduleQueryDiagnostic = [string]$_.Exception.ToString()
                    try {
                        $cliQueryResult = Invoke-WingetCliUpgradeQuery -Path $wingetPath
                        $availableOutput = [string]$cliQueryResult.Output
                        $wingetCliFallback = $true
                        $fallbackSummary = "Modulabfrage fehlgeschlagen; CLI-Fallback über Quellen $(@($cliQueryResult.Sources) -join ', ')."
                        if (@($cliQueryResult.FailedSources).Count -gt 0) {
                            $fallbackSummary += " Quellenfehler: $(@($cliQueryResult.FailedSources).Count)."
                        }
                        $wingetDiagnosticOutput = "$fallbackSummary`r`n$moduleQueryDiagnostic`r`nCLI-Fallback:`r`n$([string]$cliQueryResult.DiagnosticOutput)"
                    }
                    catch {
                        $cliDiagnosticProperty = $_.Exception.Data['WinGetDiagnosticOutput']
                        $cliQueryDiagnostic = if ($cliDiagnosticProperty) { [string]$cliDiagnosticProperty } else { [string]$_.Exception.ToString() }
                        $wingetDiagnosticOutput = "Modulabfrage fehlgeschlagen:`r`n$moduleQueryDiagnostic`r`nCLI-Fallback fehlgeschlagen:`r`n$cliQueryDiagnostic"
                        throw "WinGet-Modulabfrage fehlgeschlagen ($moduleQueryFailure); CLI-Fallback ebenfalls fehlgeschlagen: $($_.Exception.Message)"
                    }
                }
                # Ein erfolgreicher, aber leerer Modulaufruf gilt nicht allein
                # als Beleg dafür, dass keine Updates existieren. WinGet kann
                # über die CLI Treffer liefern, obwohl das Modul leer zurückkommt.
                # In diesem Fall dieselbe Benutzerquelle zusätzlich per CLI prüfen.
                $moduleSourceFailureLines = @($availableOutput -split "`r?`n" | Where-Object {
                    Test-WingetSourceFailureLine -Line ([string]$_)
                })
                if (-not $wingetCliFallback -and $moduleSourceFailureLines.Count -eq 0 -and
                    @(Get-WingetUpgradeLines -Output $availableOutput).Count -eq 0) {
                    $moduleEmptyOutput = [string]$availableOutput
                    $cliQueryResult = Invoke-WingetCliUpgradeQuery -Path $wingetPath
                    $availableOutput = [string]$cliQueryResult.Output
                    $wingetCliFallback = $true
                    $emptyVerificationSummary = "WinGet-Modul lieferte keine Treffer; CLI-Gegenprüfung über Quellen $(@($cliQueryResult.Sources) -join ', ')."
                    if (@($cliQueryResult.FailedSources).Count -gt 0) {
                        $emptyVerificationSummary += " Quellenfehler: $(@($cliQueryResult.FailedSources).Count)."
                    }
                    $wingetDiagnosticOutput = "$emptyVerificationSummary`r`nModulausgabe:`r`n$moduleEmptyOutput`r`nCLI-Gegenprüfung:`r`n$([string]$cliQueryResult.DiagnosticOutput)"
                }
                }
                # Im Check werden benutzerbezogene Updates zusätzlich ermittelt.
                # Bei der Installation folgt diese Abfrage erst nach den
                # maschinenweiten Paketen, damit gemeinsame Installer wie MSI
                # nicht gleichzeitig aus beiden Benutzerkontexten gestartet werden.
                if ($ExecutionMode -eq 'Check') {
                    $interactiveQuery = Get-WingetInteractiveUserUpgradeLines
                    $wingetInteractiveUserDiagnosticOutput = @($interactiveQuery.Notes) -join "`r`n"
                    $interactiveLines = @($interactiveQuery.Lines)
                    if ($interactiveLines.Count -gt 0) {
                        $knownPackages = @{}
                        foreach ($existingLine in @(Get-WingetUpgradeLines -Output $availableOutput)) {
                            $existingMatch = [regex]::Match([string]$existingLine, '^\s*(?<Name>.+?)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<Installed>\S+)\s+(?<Available>\S+)\s+(?<Source>\S+)\s*$')
                            if ($existingMatch.Success) {
                                $existingKey = '{0}|{1}|{2}' -f $existingMatch.Groups['Id'].Value.ToLowerInvariant(), $existingMatch.Groups['Source'].Value.ToLowerInvariant(), $existingMatch.Groups['Name'].Value.ToLowerInvariant()
                                $knownPackages[$existingKey] = $true
                            }
                        }
                        $additionalLines = foreach ($interactiveLine in $interactiveLines) {
                            $interactiveMatch = [regex]::Match([string]$interactiveLine, '^\s*(?<Name>.+?)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<Installed>\S+)\s+(?<Available>\S+)\s+(?<Source>\S+)\s*$')
                            if (-not $interactiveMatch.Success) { continue }
                            $interactiveKey = '{0}|{1}|{2}' -f $interactiveMatch.Groups['Id'].Value.ToLowerInvariant(), $interactiveMatch.Groups['Source'].Value.ToLowerInvariant(), $interactiveMatch.Groups['Name'].Value.ToLowerInvariant()
                            if ($knownPackages.ContainsKey($interactiveKey)) { continue }
                            $knownPackages[$interactiveKey] = $true
                            $interactiveLine
                        }
                        if (@($additionalLines).Count -gt 0) {
                            $availableOutput = (@($availableOutput, @($additionalLines)) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -join [Environment]::NewLine
                        }
                    }
                    if (@($interactiveQuery.Notes).Count -gt 0) {
                        $wingetDiagnosticOutput += "`r`nAbfrage angemeldeter Benutzer:`r`n$(@($interactiveQuery.Notes) -join "`r`n")"
                    }
                }
                $sourceFailureLines = @($availableOutput -split "`r?`n" | Where-Object {
                    Test-WingetSourceFailureLine -Line ([string]$_)
                })
                $wingetSourceRefreshOutput = ''
                # Auswertbare Pakettreffer behalten, auch wenn eine andere
                # Quelle im selben CLI-Lauf einen Fehler zurückliefert.
                $packageLines = @(Get-WingetUpgradeLines -Output $availableOutput)
                if ($ExecutionMode -eq 'Install' -and $sourceFailureLines.Count -gt 0 -and $packageLines.Count -gt 0) {
                    $initialPackageLines = @($packageLines)
                    $initialAvailableOutput = [string]$availableOutput
                    $initialSourceFailures = @($sourceFailureLines)
                    $initialFailureText = @($initialSourceFailures | ForEach-Object { Get-WingetCompactOutput -Text ([string]$_) }) -join ' '
                    $sourcesToRefresh = @(
                        foreach ($sourceName in $wingetQuerySources) {
                            if ($initialFailureText -match [regex]::Escape([string]$sourceName)) { [string]$sourceName }
                        }
                    )
                    $sourcesToRefresh = @($sourcesToRefresh | Select-Object -Unique)
                    if ($sourcesToRefresh.Count -eq 0 -and $initialFailureText -match '(?i)winget') { $sourcesToRefresh = @('winget') }
                    $refreshDiagnostics = @()
                    $sourceUpdateSucceeded = $sourcesToRefresh.Count -gt 0
                    foreach ($sourceName in $sourcesToRefresh) {
                        try {
                            $sourceUpdateResult = Invoke-WindowsUpdateHiddenProcess -Path $wingetPath -Arguments @('source', 'update', '--name', $sourceName, '--disable-interactivity') -TimeoutSeconds 120
                            $sourceUpdateOutput = Get-WingetCompactOutput -Text ([string]$sourceUpdateResult.Output) -MaximumLength 300
                            $refreshDiagnostics += "Quelle '$sourceName' direkt aktualisiert (Exitcode $($sourceUpdateResult.ExitCode)): $sourceUpdateOutput"
                            if ([int]$sourceUpdateResult.ExitCode -ne 0) { $sourceUpdateSucceeded = $false }
                        }
                        catch {
                            $sourceUpdateSucceeded = $false
                            $refreshDiagnostics += "Quelle '$sourceName' direktes Update fehlgeschlagen: $(([string]$_.Exception.Message -replace '\s+', ' ').Trim())"
                        }
                    }
                    if ($sourceUpdateSucceeded) {
                        try {
                            $sourceRetryResult = Invoke-WingetCliUpgradeQuery -Path $wingetPath -Scope machine
                            $sourceRetryOutput = [string]$sourceRetryResult.Output
                            $sourceRetryFailures = @($sourceRetryOutput -split "`r?`n" | Where-Object {
                                Test-WingetSourceFailureLine -Line ([string]$_)
                            })
                            $sourceRetryPackages = @(Get-WingetUpgradeLines -Output $sourceRetryOutput)
                            $refreshDiagnostics += "WinGet-Suche nach Quellenaktualisierung erneut ausgeführt; Quellenfehler=$($sourceRetryFailures.Count), Paketupdates=$($sourceRetryPackages.Count)."
                            $wingetDiagnosticOutput += "`r`nWinGet-Quellenwiederholung:`r`n$($refreshDiagnostics -join "`r`n")`r`n$([string]$sourceRetryResult.DiagnosticOutput)"
                            if ($sourceRetryFailures.Count -eq 0) {
                                $availableOutput = $sourceRetryOutput
                                $sourceFailureLines = @()
                                $packageLines = @($sourceRetryPackages)
                                $wingetQuerySources = @($sourceRetryResult.Sources)
                            }
                            elseif ($sourceRetryPackages.Count -gt 0) {
                                # Die Wiederholung hat weiterhin einen Quellenfehler,
                                # aber verwertbare Treffer. Die gefundenen Pakete
                                # werden trotzdem einzeln versucht; die unvollständige
                                # Quelle bleibt anschließend als manuelle Prüfung offen.
                                $availableOutput = $sourceRetryOutput
                                $sourceFailureLines = @($sourceRetryFailures)
                                $packageLines = @($sourceRetryPackages)
                                $wingetQuerySources = @($sourceRetryResult.Sources)
                            }
                            else {
                                # Bei weiterhin fehlerhafter Quelle die ursprünglich
                                # eindeutig ermittelten Updates nicht verlieren.
                                $availableOutput = $initialAvailableOutput
                                $sourceFailureLines = @($initialSourceFailures) + @($sourceRetryFailures)
                                $packageLines = @($initialPackageLines)
                            }
                        }
                        catch {
                            $refreshDiagnostics += "WinGet-Suche nach Quellenaktualisierung fehlgeschlagen: $(([string]$_.Exception.Message -replace '\s+', ' ').Trim())"
                            $wingetDiagnosticOutput += "`r`nWinGet-Quellenwiederholung:`r`n$($refreshDiagnostics -join "`r`n")"
                            # Die zuerst gefundenen Paketzeilen sind weiterhin
                            # eindeutig; unten wird jedes Update einzeln geprüft.
                            $availableOutput = $initialAvailableOutput
                            $sourceFailureLines = @($initialSourceFailures)
                            $packageLines = @($initialPackageLines)
                        }
                    }
                    else {
                        $wingetDiagnosticOutput += "`r`nWinGet-Quellenaktualisierung:`r`n$($refreshDiagnostics -join "`r`n")"
                        $availableOutput = $initialAvailableOutput
                        $sourceFailureLines = @($initialSourceFailures)
                        $packageLines = @($initialPackageLines)
                    }
                }
                $excludedIdList = @($ExcludedWinGetIds -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                $excludedPackagesFound = $false
                if ($excludedIdList.Count -gt 0 -and $packageLines.Count -gt 0) {
                    $eligiblePackageLines = @()
                    foreach ($candidatePackageLine in $packageLines) {
                        $candidateMatch = [regex]::Match(
                            [string]$candidatePackageLine,
                            '^\s*(?<Name>.+?)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<InstalledVersion>\S+)\s+(?<AvailableVersion>\S+)\s+(?<Source>[^\s]+)\s*$',
                            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
                        )
                        if ($candidateMatch.Success -and [string]$candidateMatch.Groups['Id'].Value -in $excludedIdList) {
                            $excludedPackagesFound = $true
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$true; Skipped=$true
                                SkipReason="Paket '$($candidateMatch.Groups['Id'].Value)' ist für diesen Lauf gesperrt (verfügbar: $($candidateMatch.Groups['AvailableVersion'].Value))"; ExcludedById=$true
                                ExitCode=0; Packages=@(); AvailableOutput=$availableOutput; ActionOutput=''
                            }
                        }
                        else { $eligiblePackageLines += $candidatePackageLine }
                    }
                    $packageLines = @($eligiblePackageLines)
                }
                if ($sourceFailureLines.Count -gt 0 -and $packageLines.Count -eq 0) {
                    $sourceFailureText = @($sourceFailureLines | ForEach-Object { Get-WingetCompactOutput -Text ([string]$_) }) -join ' '
                    $result += [PSCustomObject]@{
                        Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=1
                        Packages=$(if ($ExecutionMode -eq 'Check') { $packageLines } else { @() }); AvailableOutput=$availableOutput; ActionOutput=$sourceFailureText
                        DiagnosticOutput=$wingetDiagnosticOutput
                        RetryAfterSourceReset=($ExecutionMode -eq 'Check')
                    }
                    return @($result)
                }
                # Winget liefert eine formatierte Tabelle. Echte Upgrade-Zeilen
                # enden mit ihrer Paketquelle (winget oder msstore); Status- und
                # Lizenztexte tun dies nicht. Quellenfehler können ebenfalls
                # mit "winget" enden und dürfen daher nicht als Paket gelten.
                if ($ExecutionMode -eq 'Check' -and -not $excludedPackagesFound -and $packageLines.Count -eq 0 -and $sourceFailureLines.Count -eq 0) {
                    if ($RequestWinGetSourceReset -or $SourcePackageRefreshPerformed) {
                        # Die äußere Wiederholungslogik hat Quellenreset oder
                        # Quellenpaketprüfung bereits ausgeführt. Eine weiterhin
                        # leere, fehlerfreie Suche ist jetzt ein gültiges Ergebnis;
                        # sie darf keine zweite Reparaturrunde anfordern.
                    }
                    else {
                        # Ein erfolgreicher, aber leerer Suchlauf kann auf einen
                        # beschädigten lokalen Quellenzustand hindeuten. Der nötige
                        # vollständige Reset erfolgt nur, wenn keine kundeneigenen
                        # Quellen vorhanden sind.
                        $sourceResetState = Get-WingetSourceResetState
                        if ($sourceResetState.Allowed) {
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                                Packages=@(); AvailableOutput=$availableOutput
                                ActionOutput='WinGet-Suche war leer; Quellenreset und eine erneute Prüfung in neuer Verbindung erforderlich.'
                                RetryAfterSourceReset=$true
                            }
                            return @($result)
                        }
                        else {
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                                Packages=@(); AvailableOutput=$availableOutput
                                ActionOutput='WinGet-Suche war leer und der Quellenreset wurde innerhalb der letzten 24 Stunden bereits ausgeführt; das Quellenpaket muss erneuert und die Abfrage wiederholt werden.'
                                RetryAfterSourcePackageRefresh=$true
                            }
                            return @($result)
                        }
                    }
                }
                $actionOutput = ''
                $exitCode = 0
                if ($ExecutionMode -eq 'Install' -and $packageLines.Count -gt 0) {
                    # Pakete einzeln ausführen, damit ein Installationsart-Konflikt
                    # ein anderes Paket nicht am Aktualisieren hindert. Es wird
                    # bewusst kein --installer-type erzwungen und nichts entfernt.
                    $noUpdateCodes = @(-1978335188, -1978335189, -1978335192)
                    foreach ($packageLine in $packageLines) {
                        # WinGet richtet Tabellen je nach Terminalbreite und
                        # Ausgabeumleitung unterschiedlich aus. Paketname und ID
                        # sind deshalb nicht zuverlässig durch mehrere Leerzeichen
                        # getrennt. Die letzten vier Spalten (ID, installierte
                        # Version, verfügbare Version, Quelle) werden von rechts
                        # erkannt; so wird eine Versionsnummer nie als Paket-ID
                        # fehlinterpretiert.
                        $packageMatch = [regex]::Match(
                            [string]$packageLine,
                            '^\s*(?<Name>.+?)\s+(?<Id>(?=[A-Za-z0-9._+-]*[A-Za-z])[A-Za-z0-9][A-Za-z0-9._+-]*)\s+(?<InstalledVersion>\S+)\s+(?<AvailableVersion>\S+)\s+(?<Source>[^\s]+)\s*$',
                            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
                        )
                        if (-not $packageMatch.Success) {
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$false; Skipped=$true
                                SkipReason="Paket-ID konnte nicht sicher aus der WinGet-Liste gelesen werden: $($packageLine.Trim())"
                                ExitCode=$null; Packages=@(); AvailableOutput=$availableOutput; ActionOutput=''
                                RequiresManualAction=$true; ManualActionText="Paketzeile konnte nicht automatisch zugeordnet werden: $($packageLine.Trim()). Bitte dieses WinGet-Update manuell prüfen."
                            }
                            continue
                        }

                        $packageId = $packageMatch.Groups['Id'].Value
                        $packageName = $packageMatch.Groups['Name'].Value.Trim()
                        $packageSource = if ($packageMatch.Groups['Source'].Success) { $packageMatch.Groups['Source'].Value } else { 'winget' }
                        if ($UseJeaForMachineWingetUpdates) {
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$true; Skipped=$false; SkipReason=''
                                ExitCode=0; Packages=@([pscustomobject]@{
                                    Name=$packageName; Id=$packageId
                                    InstalledVersion=$packageMatch.Groups['InstalledVersion'].Value
                                    AvailableVersion=$packageMatch.Groups['AvailableVersion'].Value
                                    Source=$packageSource
                                }); AvailableOutput=$availableOutput; ActionOutput=''
                                JeaUpgradeRequest=[pscustomobject]@{
                                    Package=[pscustomobject]@{
                                        Name=$packageName; Id=$packageId
                                        InstalledVersion=$packageMatch.Groups['InstalledVersion'].Value
                                        AvailableVersion=$packageMatch.Groups['AvailableVersion'].Value
                                        Source=$packageSource
                                    }
                                    AvailableOutput=$availableOutput
                                }
                            }
                            continue
                        }
                        $packageActionOutput = ''
                        try {
                            if ($wingetCliFallback) {
                                $moduleUpdate = Invoke-WingetCliPackageUpdate -Path $wingetPath -Id $packageId -Source $packageSource -Version $packageMatch.Groups['AvailableVersion'].Value -Scope machine
                            } else {
                                $moduleUpdate = Invoke-WingetModulePackageUpdate -Id $packageId -Source $packageSource -Version $packageMatch.Groups['AvailableVersion'].Value
                                if (-not $moduleUpdate.Success) {
                                    $moduleFailureOutput = [string]$moduleUpdate.Output
                                    $cliUpdate = Invoke-WingetCliPackageUpdate -Path $wingetPath -Id $packageId -Source $packageSource -Version $packageMatch.Groups['AvailableVersion'].Value -Scope machine
                                    if ($cliUpdate.Success) {
                                        $moduleUpdate = $cliUpdate
                                    }
                                    else {
                                        $moduleUpdate = [PSCustomObject]@{
                                            Success = $false
                                            ExitCode = $cliUpdate.ExitCode
                                            Output = "Modul: $moduleFailureOutput; CLI-Fallback: $($cliUpdate.Output)"
                                            Result = $null
                                        }
                                    }
                                }
                            }
                            if (-not $packageActionOutput) { $packageActionOutput = [string]$moduleUpdate.Output }
                            $packageExitCode = [int]$moduleUpdate.ExitCode
                            # WinGet kann in seiner lokalen Quelle noch auf einen
                            # bereits entfernten Manifest-Hash zeigen. Auch dieser
                            # Quellenfehler geht in denselben zentralen
                            # Reparaturablauf wie alle anderen WinGet-Fehler.
                            if ($packageActionOutput -match '(?i)(0x80190194|GetUpstreamFile failed on source: https://cdn\.winget\.microsoft\.com/cache)') {
                                $result += [PSCustomObject]@{
                                    Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''
                                    ExitCode=$packageExitCode; Packages=@($packageLine); AvailableOutput=$availableOutput
                                    ActionOutput="WinGet-Manifestquelle lieferte HTTP 404 für '$packageId'; der zentrale Reparaturablauf wird gestartet."
                                    DiagnosticOutput=$packageActionOutput; RetryAfterSourceReset=$true; RetryReason="HTTP-404 in WinGet-Quelle für $packageId"
                                }
                                return @($result)
                            }
                            $noInstalledPackage = $packageActionOutput -match '(?i)(kein installiertes Paket gefunden|no installed package found)'
                            $technologyMismatch = $packageActionOutput -match '(?i)(Installationstechnologie unterscheidet sich|installation technology (?:is|differs from|does not match)|technology.*different from the current installed)'
                            $appxSessionFailure = $packageActionOutput -match '(?i)(0x80073D19|2147958041|Fehler aufgrund der Abmeldung eines Benutzers|An error occurred because a user was logged off)'
                            $appxRegistrationFailure = $packageActionOutput -match '(?i)(0x80070002|2147942402)' -and
                                $packageActionOutput -match '(?i)(RegisterByPackageFullName|RegisterPackageByFullName|im Repository nicht gefunden werden konnte|could not be found in the repository)'
                            if ($technologyMismatch) {
                                $result += [PSCustomObject]@{
                                    Manager='Winget'; Available=$true; Success=$false; Skipped=$true
                                    SkipReason="Paket '$packageName' [$packageId]: WinGet meldet einen Konflikt der Installationstechnologie. Es wurde nichts deinstalliert."
                                    ExitCode=$packageExitCode; Packages=@($packageLine); AvailableOutput=$availableOutput; ActionOutput=$packageActionOutput
                                    RequiresManualAction=$true; ManualActionText="Paket '$packageName' [$packageId] konnte wegen eines Konflikts der Installationstechnologie nicht automatisch aktualisiert werden. Bitte Installationsart manuell prüfen und das Paket aktualisieren."
                                }
                            }
                            elseif ($appxSessionFailure -or $appxRegistrationFailure) {
                                $manualCommand = "Import-Module Microsoft.WinGet.Client; Update-WinGetPackage -Id '$packageId' -Source '$packageSource' -Mode Interactive"
                                $failureReason = if ($appxSessionFailure) {
                                    'Windows meldet 0x80073D19 (Benutzer abgemeldet), während WinGet eine AppX-Abhängigkeit bereitstellt.'
                                } else {
                                    'WinGet konnte das AppX-Paket nach der Bereitstellung nicht im Paketrepository registrieren (0x80070002).'
                                }
                                $manualHint = "Paket '$packageName' [$packageId] konnte über WinRM nicht abgeschlossen werden. $failureReason Dieses AppX-Update muss direkt auf dem Zielsystem in einer angemeldeten PowerShell-Sitzung ausgeführt werden: $manualCommand"
                                $result += [PSCustomObject]@{
                                    Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''
                                    ExitCode=$packageExitCode; Packages=@($packageLine); AvailableOutput=$availableOutput
                                    ActionOutput=$manualHint; DiagnosticOutput=$packageActionOutput
                                    RequiresManualAction=$true; ManualActionText=$manualHint
                                }
                            }
                            elseif ($noInstalledPackage) {
                                $result += [PSCustomObject]@{
                                    Manager='Winget'; Available=$true; Success=$false; Skipped=$true
                                    SkipReason="Paket '$packageName' [$packageId] steht in der Upgrade-Liste, konnte aber per ID und exaktem Namen nicht als installiertes Paket aufgelöst werden. Es wurde übersprungen."
                                    ExitCode=$packageExitCode; Packages=@($packageLine); AvailableOutput=$availableOutput; ActionOutput=$packageActionOutput
                                    RequiresManualAction=$true; ManualActionText="Paket '$packageName' [$packageId] steht in der WinGet-Upgrade-Liste, wurde lokal aber nicht als installiert erkannt. Bitte Installation und Paket-ID manuell prüfen."
                                }
                            }
                            else {
                                $installerErrorCode = [regex]::Match($packageActionOutput, '(?i)0x[0-9a-f]{8}').Value
                                $packageErrorSummary = "Paket '$packageName' [$packageId] konnte nicht automatisch aktualisiert werden"
                                if ($installerErrorCode) { $packageErrorSummary += " ($installerErrorCode)" }
                                elseif ($null -ne $packageExitCode) { $packageErrorSummary += " (Exitcode $packageExitCode)" }
                                $packageErrorSummary += '; manuelle Prüfung erforderlich.'
                                $result += [PSCustomObject]@{
                                    Manager='Winget'; Available=$true; Success=($packageExitCode -eq 0 -or $packageExitCode -in $noUpdateCodes); Skipped=$false
                                    SkipReason=''; ExitCode=$packageExitCode; Packages=@($packageLine); AvailableOutput=$availableOutput; ActionOutput=$packageActionOutput
                                    ErrorSummary=$packageErrorSummary; DiagnosticOutput=$packageActionOutput; RequiresManualAction=($packageExitCode -ne 0 -and $packageExitCode -notin $noUpdateCodes)
                                }
                            }
                        }
                        catch {
                            $packageException = $_.Exception.Message
                            if ($packageException.Length -gt 240) { $packageException = $packageException.Substring(0, 237) + '...' }
                            $result += [PSCustomObject]@{
                                Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''
                                ExitCode=$null; Packages=@($packageLine); AvailableOutput=$availableOutput; ActionOutput=$_.Exception.Message
                                ErrorSummary="Paket '$packageName' [$packageId] konnte nicht automatisch aktualisiert werden; manuelle Prüfung erforderlich. $packageException"
                                DiagnosticOutput=$_.Exception.ToString(); RequiresManualAction=$true
                            }
                        }
                    }
                    if ($sourceFailureLines.Count -gt 0) {
                        $sourceFailureText = @($sourceFailureLines | ForEach-Object { Get-WingetCompactOutput -Text ([string]$_) }) -join ' '
                        $result += [PSCustomObject]@{
                            Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=1
                            Packages=@($packageLines); AvailableOutput=$availableOutput
                            ActionOutput="Die WinGet-Quelle konnte auch nach der einmaligen Aktualisierung nicht fehlerfrei abgefragt werden. Erkannte Pakete wurden einzeln versucht; die Suche kann unvollständig sein. Quellenfehler: $sourceFailureText"
                            DiagnosticOutput=$wingetDiagnosticOutput
                            RequiresManualAction=$true
                            ManualActionText="WinGet-Quelle blieb trotz einmaligem Aktualisierungsversuch fehlerhaft. Erkannte Pakete wurden einzeln versucht; bitte die WinGet-Suche auf Vollständigkeit prüfen. Quellenfehler: $sourceFailureText"
                            RetryAfterSourceReset=$true; RetryReason='WinGet-Quelle nach direkter Aktualisierung weiterhin fehlerhaft'
                        }
                    }
                }
                    else {
                    if ($sourceFailureLines.Count -gt 0) {
                        $wingetFailureDetails = @()
                        if (-not [string]::IsNullOrWhiteSpace($wingetBootstrapMessage)) { $wingetFailureDetails += $wingetBootstrapMessage.Trim() }
                        foreach ($failureLine in $sourceFailureLines) {
                            $compactFailure = Get-WingetCompactOutput -Text ([string]$failureLine)
                            if ($compactFailure -and $wingetFailureDetails -notcontains $compactFailure) { $wingetFailureDetails += $compactFailure }
                        }
                        $actionOutput = $wingetFailureDetails -join ' '
                    }
                    $result += [PSCustomObject]@{ Manager='Winget'; Available=$true; Success=($sourceFailureLines.Count -eq 0 -or $packageLines.Count -gt 0); Skipped=$false; SkipReason=''; ExitCode=$(if ($sourceFailureLines.Count -gt 0) { 1 } else { 0 }); Packages=$packageLines; AvailableOutput=$availableOutput; ActionOutput=$actionOutput }
                }
                if ($ExecutionMode -eq 'Install') {
                    $interactiveQuery = Get-WingetInteractiveUserUpgradeLines -InstallUpdates
                    $wingetInteractiveUserDiagnosticOutput = @($interactiveQuery.Notes) -join "`r`n"
                    $interactivePackages = @()
                    foreach ($interactivePackageCandidate in @($interactiveQuery.Packages)) {
                        if ($null -eq $interactivePackageCandidate) {
                            $nullPackageNote = 'Die WinGet-Benutzerfolgeauswertung lieferte einen leeren Paketeintrag; der Eintrag wurde ignoriert.'
                            $wingetInteractiveUserDiagnosticOutput = @(
                                $wingetInteractiveUserDiagnosticOutput
                                $nullPackageNote
                            ) -join "`r`n"
                            continue
                        }
                        $interactivePackages += $interactivePackageCandidate
                    }
                    foreach ($interactivePackage in $interactivePackages) {
                        $displayName = "[$($interactivePackage.UserName)] $($interactivePackage.Name)"
                        $packageRow = [pscustomobject]@{
                            Name = $displayName; Id = $interactivePackage.Id
                            InstalledVersion = $interactivePackage.InstalledVersion
                            AvailableVersion = $interactivePackage.AvailableVersion
                            Source = $interactivePackage.Source
                        }
                        $packageOutput = [string]$interactivePackage.Output
                        $manualAction = -not [bool]$interactivePackage.Success
                        $adminMembershipKnown = $null -ne $interactivePackage.PSObject.Properties['AccountIsAdministratorMember']
                        $tokenElevationKnown = $null -ne $interactivePackage.PSObject.Properties['TokenIsElevated']
                        $privilegeHint = if ($manualAction -and $adminMembershipKnown -and -not [bool]$interactivePackage.AccountIsAdministratorMember) {
                            'Das Konto ist kein Mitglied der lokalen Administratoren. Wenn der Installer erhöhte Rechte verlangt, kann dieser automatische Lauf keine UAC-Genehmigung oder Administratorkennwörter bereitstellen.'
                        } elseif ($manualAction -and $tokenElevationKnown -and -not [bool]$interactivePackage.TokenIsElevated) {
                            'Der Benutzeraufgaben-Token ist nicht erhöht. Wenn der Installer erhöhte Rechte verlangt, kann dieser automatische Lauf keine UAC-Genehmigung oder Administratorkennwörter bereitstellen.'
                        } else { '' }
                        $manualText = if ($manualAction) {
                            "Benutzerbezogenes WinGet-Update '$($interactivePackage.Name)' für '$($interactivePackage.UserName)' fehlgeschlagen (Exitcode $($interactivePackage.ExitCode)). $privilegeHint $packageOutput"
                        } else { '' }
                        $result += [pscustomobject]@{
                            Manager='Winget'; Available=$true; Success=([bool]$interactivePackage.Success)
                            Skipped=$false; SkipReason=''; ExitCode=[int]$interactivePackage.ExitCode
                            Packages=@($packageRow); AvailableOutput=''; ActionOutput=$packageOutput
                            RequiresManualAction=$manualAction; ManualActionText=$manualText
                            InteractiveUser=[string]$interactivePackage.UserName
                        }
                    }
                    if (@($interactiveQuery.Notes).Count -gt 0) {
                        $wingetDiagnosticOutput += "`r`nAbfrage angemeldeter Benutzer nach maschinenweiten Updates:`r`n$(@($interactiveQuery.Notes) -join "`r`n")"
                    }
                }
                }
                catch {
                    $exceptionMessage = [string]$_.Exception.Message
                    $retryFreshConnection = $exceptionMessage -match '(?i)(0x800706ba|-2147023174|Failed to create instance|RPC server is unavailable|RPC-Server nicht verfügbar)'
                    $queryTimedOut = $_.Exception -is [System.TimeoutException] -or
                        $exceptionMessage -match '(?i)(WinGet-Katalogabfrage hat das Zeitlimit|WinGet.*Zeitlimit von 5 Minuten überschritten)'
                    $retryAfterSourceReset = $queryTimedOut -and $ExecutionMode -eq 'Check'
                    $retryFreshConnection = $retryFreshConnection -or ($queryTimedOut -and $ExecutionMode -eq 'Install')
                    $exceptionDiagnostic = @(
                        $_.Exception.ToString()
                        if (-not [string]::IsNullOrWhiteSpace([string]$_.ScriptStackTrace)) { "PowerShell-Stacktrace:`r`n$($_.ScriptStackTrace)" }
                    ) -join "`r`n"
                    $diagnosticText = if ($wingetDiagnosticOutput) { "$wingetDiagnosticOutput`r`nAbfragefehler:`r`n$exceptionDiagnostic" } else { $exceptionDiagnostic }

                    # `winget list --upgrade-available --scope machine` kann
                    # eine leere Maschinen-Scope-Suche als internen Marker
                    # ausgeben. Auf Windows Servern sind Benutzerupdates
                    # absichtlich deaktiviert. Behandle diesen Fall als leeres
                    # Ergebnis, auch wenn eine nachgelagerte Auswertung dabei
                    # über ein leeres Array stolpert; sonst erscheint ein
                    # falscher WinGet-Fehler in Konsole und Zusammenfassung.
                    $emptyMachineScopeResult = $ExecutionMode -eq 'Install' -and
                        @($packageLines).Count -eq 0 -and
                        @($sourceFailureLines).Count -eq 0 -and
                        $wingetDiagnosticOutput -match '(?i)(\bNoInstalledPackageFound\b|no installed package found|es wurde kein installiertes paket gefunden)' -and
                        $wingetDiagnosticOutput -notmatch '(?i)(Fehler beim Durchsuchen der Quelle|An error occurred while searching the source|failed when searching (?:the )?source|Quellenfehler:)'

                    # Ein Fehler in einer nachgelagerten WinGet-Auswertung darf
                    # bereits erfasste Einzelresultate nicht durch einen
                    # zusätzlichen allgemeinen WinGet-Fehler überdecken. Das
                    # gilt auch, wenn ein Paket korrekt als manuelle Nacharbeit
                    # dokumentiert wurde.
                    $recordedInstallResults = @($result | Where-Object {
                        $_.Manager -eq 'Winget' -and @($_.Packages).Count -gt 0
                    })
                    if ($emptyMachineScopeResult) {
                        $result += [PSCustomObject]@{
                            Manager='Winget'; Available=$true; Success=$true; Skipped=$false; SkipReason=''; ExitCode=0
                            Packages=@(); AvailableOutput=$availableOutput
                            ActionOutput='Keine maschinenweiten WinGet-Updates verfügbar.'
                            DiagnosticOutput=$wingetDiagnosticOutput
                        }
                    }
                    elseif ($ExecutionMode -eq 'Install' -and $recordedInstallResults.Count -gt 0) {
                        foreach ($recordedResult in $recordedInstallResults) {
                            $diagnosticProperty = $recordedResult.PSObject.Properties['DiagnosticOutput']
                            $existingDiagnostic = if ($diagnosticProperty) { [string]$diagnosticProperty.Value } else { '' }
                            $combinedDiagnostic = (@($existingDiagnostic, "WinGet-Folgeauswertung nach den Einzelversuchen fehlgeschlagen; die dokumentierten Paketresultate bleiben maßgeblich:`r`n$diagnosticText" |
                                Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -join "`r`n")
                            if ($diagnosticProperty) {
                                $recordedResult.DiagnosticOutput = $combinedDiagnostic
                            }
                            else {
                                Add-Member -InputObject $recordedResult -NotePropertyName DiagnosticOutput -NotePropertyValue $combinedDiagnostic
                            }
                        }
                    }
                    else {
                        $result += [PSCustomObject]@{
                            Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                            Packages=@(); AvailableOutput=''; ActionOutput='WinGet-Abfrage fehlgeschlagen; Details im Log.'; DiagnosticOutput=$diagnosticText
                            RetryFreshConnection=$retryFreshConnection; RetryAfterSourceReset=$retryAfterSourceReset
                        }
                    }
                }
            }
            foreach ($wingetResult in @($result | Where-Object { $_.Manager -eq 'Winget' })) {
                Add-Member -InputObject $wingetResult -NotePropertyName WingetPath -NotePropertyValue ([string]$wingetPath) -Force
            }
            if (-not [string]::IsNullOrWhiteSpace($wingetDiagnosticOutput)) {
                foreach ($wingetResult in @($result | Where-Object { $_.Manager -eq 'Winget' })) {
                    if (-not $wingetResult.PSObject.Properties['DiagnosticOutput']) {
                        Add-Member -InputObject $wingetResult -NotePropertyName DiagnosticOutput -NotePropertyValue $wingetDiagnosticOutput
                    }
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($wingetInteractiveUserDiagnosticOutput)) {
                foreach ($wingetResult in @($result | Where-Object { $_.Manager -eq 'Winget' })) {
                    Add-Member -InputObject $wingetResult -NotePropertyName InteractiveUserDiagnosticOutput -NotePropertyValue $wingetInteractiveUserDiagnosticOutput -Force
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($wingetBootstrapMessage)) {
                foreach ($wingetResult in @($result | Where-Object { $_.Manager -eq 'Winget' })) {
                    Add-Member -InputObject $wingetResult -NotePropertyName BootstrapMessage -NotePropertyValue $wingetBootstrapMessage -Force
                }
            }
        }
        return @($result)
    }

    $localNames = @($env:COMPUTERNAME, [System.Net.Dns]::GetHostName()) | Where-Object { $_ }
    if (-not [string]::IsNullOrWhiteSpace($env:USERDNSDOMAIN)) { $localNames += "$env:COMPUTERNAME.$env:USERDNSDOMAIN" }
    $isLocalTarget = $localNames -contains $ComputerName
    if ($EnableWinget -and -not $isLocalTarget) {
        Sync-WindowsUpdateWinGetCache -ComputerName $ComputerName -AuthInfo $AuthInfo -WriteLog $WriteLog
    }
    $portablePreferenceRoot = Join-Path $env:LOCALAPPDATA 'WindowsUpdateAdm\PortablePreference'
    $preferenceHash = [Security.Cryptography.SHA256]::Create()
    try { $preferenceKey = [BitConverter]::ToString($preferenceHash.ComputeHash([Text.Encoding]::UTF8.GetBytes($ComputerName.ToLowerInvariant()))).Replace('-', '') }
    finally { $preferenceHash.Dispose() }
    $portablePreferencePath = Join-Path $portablePreferenceRoot ($preferenceKey + '.txt')
    $preferRememberedPortable = Test-Path -LiteralPath $portablePreferencePath -PathType Leaf
    if ($EnableWinget -and $preferRememberedPortable) {
        Write-CommonLog $WriteLog "WinGet auf ${ComputerName}: bewährten portablen Betrieb direkt verwenden."
    }
    $packageResults = @()

    if (-not $EnableWinget) {
        $packageResults = @(Invoke-WindowsUpdatePackageWorker -ComputerName $ComputerName -AuthInfo $AuthInfo `
            -ScriptBlock $packageScript -ArgumentList @($Mode, $false, $EnableChocolatey, $false, ($ExcludeWinGetIds -join ','), ($ExcludeChocolateyIds -join ','), $false, $IncludeInteractiveUserUpdates, $false, $false, (-not $isLocalTarget)) -IsLocalTarget $isLocalTarget `
            -NoTimeout -OperationName "Paketmanager-Prüfung auf $ComputerName")
        if (-not $isLocalTarget) {
            $packageResults = @(Resolve-WindowsUpdateJeaChocolateyResults -Results $packageResults -ComputerName $ComputerName -AuthInfo $AuthInfo)
        }
    }
    else {
        # Chocolatey und WinGet getrennt ausführen. So bleiben Chocolatey-
        # Ergebnisse erhalten, auch wenn WinGet hängen bleibt oder wiederholt wird.
        $baseResults = @(Invoke-WindowsUpdatePackageWorker -ComputerName $ComputerName -AuthInfo $AuthInfo `
            -ScriptBlock $packageScript -ArgumentList @($Mode, $false, $EnableChocolatey, $false, ($ExcludeWinGetIds -join ','), ($ExcludeChocolateyIds -join ','), $false, $IncludeInteractiveUserUpdates, $false, $false, (-not $isLocalTarget)) -IsLocalTarget $isLocalTarget `
            -NoTimeout -OperationName "Chocolatey-Prüfung auf $ComputerName")
        $chocolateyResults = @($baseResults | Where-Object { $_.Manager -eq 'Chocolatey' })
        if (-not $isLocalTarget) {
            $chocolateyResults = @(Resolve-WindowsUpdateJeaChocolateyResults -Results $chocolateyResults -ComputerName $ComputerName -AuthInfo $AuthInfo)
        }
        $packageResults += $chocolateyResults

        $wingetTimeoutSeconds = 300
        $hasCheckTimeout = $Mode -eq 'Check'
        $wingetCheckDeadline = if ($hasCheckTimeout) { [DateTime]::UtcNow.AddSeconds($wingetTimeoutSeconds) } else { [DateTime]::MaxValue }
        function Get-WinGetRemainingSeconds {
            param([int]$ReserveSeconds = 0, [int]$MaxSeconds = 1800)
            if (-not $hasCheckTimeout) { return $MaxSeconds }
            $remaining = [int][Math]::Floor(($wingetCheckDeadline - [DateTime]::UtcNow).TotalSeconds) - $ReserveSeconds
            if ($remaining -lt 1) { throw [TimeoutException]::new('WinGet-Gesamtzeitlimit erreicht; reservierte Zeit für die Abschlussabfrage bleibt geschützt.') }
            return [Math]::Min($remaining, $MaxSeconds)
        }
        $wingetResults = @()
        $firstWingetResult = $null
        $retryRequired = $false
        $retryRequiresSourceReset = $false
        $retryRequiresSourcePackageRefresh = $false
        $retryAfterMonthlySourceReset = $false
        $retrySourcePackageRepair = $false
        $retryRuntimeRepairRequired = $false
        $retryPreferPortableWinGet = $false
        $wingetInstallScriptRan = $false
        $clientAcquisitionFailed = $false
        $retryReason = ''
        $firstDiagnostic = ''
        $retryDiagnostic = ''
        $retryResult = $null
        if ($hasCheckTimeout) { Write-CommonLog $WriteLog "WinGet-Prüfung auf $ComputerName gestartet (Zeitlimit: 5 Minuten)." }

        try {
            $initialParameters = @{
                ComputerName = $ComputerName
                AuthInfo = $AuthInfo
                ScriptBlock = $packageScript
                ArgumentList = @($Mode, $true, $false, $false, ($ExcludeWinGetIds -join ','), ($ExcludeChocolateyIds -join ','), $false, $IncludeInteractiveUserUpdates, $preferRememberedPortable, ($Mode -eq 'Install' -and -not $isLocalTarget))
                IsLocalTarget = $isLocalTarget
                OperationName = "WinGet-Prüfung auf $ComputerName"
                WriteLog = $WriteLog
            }
            if ($hasCheckTimeout) { $initialParameters.TimeoutSeconds = Get-WinGetRemainingSeconds -MaxSeconds 120 }
            else { $initialParameters.NoTimeout = $true }
            $wingetResults = @(Invoke-WindowsUpdatePackageWorker @initialParameters | Where-Object { $_.Manager -eq 'Winget' })
            if ($Mode -eq 'Install' -and -not $isLocalTarget) {
                $wingetResults = @(Resolve-WindowsUpdateJeaWinGetResults -Results $wingetResults -ComputerName $ComputerName -AuthInfo $AuthInfo -WriteLog $WriteLog)
            }
            if ($wingetResults.Count -eq 0) { throw 'Die WinGet-Prüfung lieferte kein Ergebnis.' }
            $firstWingetResult = $wingetResults[-1]
            $firstDiagnosticProperty = $firstWingetResult.PSObject.Properties['DiagnosticOutput']
            if ($firstDiagnosticProperty) { $firstDiagnostic = [string]$firstDiagnosticProperty.Value }
            $installScriptRequiredProperty = $firstWingetResult.PSObject.Properties['RequiresWinGetInstallScript']
            $resetProperty = $firstWingetResult.PSObject.Properties['RetryAfterSourceReset']
            $sourceRepairProperty = $firstWingetResult.PSObject.Properties['RetryAfterSourceRepair']
            $sourcePackageRefreshProperty = $firstWingetResult.PSObject.Properties['RetryAfterSourcePackageRefresh']
            $monthlyResetProperty = $firstWingetResult.PSObject.Properties['RetryAfterMonthlySourceReset']
            $connectionProperty = $firstWingetResult.PSObject.Properties['RetryFreshConnection']
            $firstPackageCount = @($firstWingetResult.Packages).Count
            $isMonthlyResetOnly = $monthlyResetProperty -and [bool]$monthlyResetProperty.Value
            if ($isMonthlyResetOnly -and $hasCheckTimeout) {
                # Monatliche Wartung erhält ein eigenes Budget, damit die
                # Reparatur nicht das eigentliche Quellenreset verdrängt.
                $wingetCheckDeadline = [DateTime]::UtcNow.AddMinutes(48)
                Write-CommonLog $WriteLog "Monatliche WinGet-Wartung auf $ComputerName fällig; erweitertes Zeitbudget: 48 Minuten einschließlich Abschlussabfrage; Downloads mit Stillstandsüberwachung."
            }
            # Ein einzelner fehlgeschlagener Installer erfordert keine Clientreparatur.
            # Explizite Quellen- und Verbindungsfehler behalten ihren Reparaturpfad.
            $manualActionProperty = $firstWingetResult.PSObject.Properties['RequiresManualAction']
            $packageFailure = $Mode -eq 'Install' -and $manualActionProperty -and [bool]$manualActionProperty.Value
            $genericWinGetFailure = -not [bool]$firstWingetResult.Success -and -not $isMonthlyResetOnly -and -not $packageFailure
            if ($genericWinGetFailure -and $hasCheckTimeout) { $wingetCheckDeadline = [DateTime]::UtcNow.AddMinutes(48) }
            if ($genericWinGetFailure -and $preferRememberedPortable) {
                Remove-Item -LiteralPath $portablePreferencePath -Force -ErrorAction SilentlyContinue
                Write-CommonLog $WriteLog "Portabler WinGet-Betrieb auf $ComputerName fehlgeschlagen; Merkung entfernt, vollständige Reparatur folgt." -LogOnly $true
            }
            if (($installScriptRequiredProperty -and [bool]$installScriptRequiredProperty.Value) -or $genericWinGetFailure) {
                $retryRequired = $true
                $retryRuntimeRepairRequired = $true
                $retryRequiresSourceReset = $true
                $retryReason = 'WinGet-Installation/Reparatur über winget-install.ps1'
                try {
                    Write-CommonLog $WriteLog "WinGet fehlt oder ist defekt auf $ComputerName; starte die signaturgeprüfte winget-install.ps1-Clientreparatur ausschließlich über JEA und Windows PowerShell 5.1."
                    if ($hasCheckTimeout) { $wingetCheckDeadline = [DateTime]::UtcNow.AddMinutes(48) }
                    $installResult = Invoke-WindowsUpdateJeaWinGetClientRepair -ComputerName $ComputerName -AuthInfo $AuthInfo -TimeoutSeconds (Get-WinGetRemainingSeconds -ReserveSeconds 60 -MaxSeconds 2820)
                    if ([string]$installResult.Output -match '__WINGET_PORTABLE__|portable Microsoft-CLI erfolgreich') {
                        $retryPreferPortableWinGet = $true
                        $retryReason = 'Portable Microsoft-CLI wurde erfolgreich bereitgestellt'
                    }
                    $firstDiagnostic += [Environment]::NewLine + "JEA-Clientreparatur-Ausgabe:" + [Environment]::NewLine + [string]$installResult.Output
                    $firstWingetResult | Add-Member -NotePropertyName BootstrapMessage -NotePropertyValue "WinGet-Client über JEA bereitgestellt; die Prüfung wird in einer neuen Verbindung wiederholt." -Force
                    $wingetInstallScriptRan = $true
                    Write-CommonLog $WriteLog "WinGet-Clientreparatur auf $ComputerName über JEA erfolgreich."
                    if (-not [string]::IsNullOrWhiteSpace([string]$installResult.Output)) {
                        Write-CommonLog $WriteLog ("WinGet-Clientwartung auf " + $ComputerName + ": " + ($installResult.Output -replace '\s+', ' ')) -LogOnly $true
                    }
                }
                catch {
                    $clientAcquisitionFailed = $true
                    $failureDiagnostic = $_.Exception.ToString()
                    $firstDiagnostic += [Environment]::NewLine + 'WinGet-Installationsskript:' + [Environment]::NewLine + $failureDiagnostic
                    $portableFallbackProperty = $firstWingetResult.PSObject.Properties['PortableFallbackSupported']
                    if ($portableFallbackProperty -and [bool]$portableFallbackProperty.Value) {
                        $retryRequired = $true
                        $retryPreferPortableWinGet = $true
                        $retryReason = 'Portabler WinGet-Fallback aus GitHub als nächster Reparaturschritt'
                        Write-CommonLog $WriteLog "winget-install.ps1-Reparaturversuch auf $ComputerName abgeschlossen; wechsle zur portablen WinGet-CLI aus GitHub und wiederhole die Prüfung in einer neuen Verbindung. Details des Reparaturversuchs: $failureDiagnostic" -LogOnly $true
                    }
                    else {
                        $failure = "WinGet-Installation/Reparatur auf $ComputerName fehlgeschlagen; Details im Log."
                        $packageResults += [pscustomobject]@{
                            Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''; ExitCode=$null
                            Packages=@(); AvailableOutput=''; ActionOutput=$failure; DiagnosticOutput=$firstDiagnostic
                        }
                        Write-CommonLog $WriteLog $failure -LogOnly $true
                    }
                }
            }
            elseif ($sourceRepairProperty -and [bool]$sourceRepairProperty.Value) {
                $retryRequired = $true
                $retrySourcePackageRepair = $true
                $retryRuntimeRepairRequired = $true
                $retryRequiresSourceReset = $true
                $reasonProperty = $firstWingetResult.PSObject.Properties['RetryReason']
                $retryReason = if ($reasonProperty) { [string]$reasonProperty.Value } else { 'WinGet-Quellenpaket V2 gezielt repariert' }
            }
            elseif ($resetProperty -and [bool]$resetProperty.Value) {
                $retryRequired = $true
                $retryRuntimeRepairRequired = $true
                $retryRequiresSourceReset = $true
                $retryReason = 'Quellenreset erforderlich'
            }
            elseif ($sourcePackageRefreshProperty -and [bool]$sourcePackageRefreshProperty.Value) {
                $retryRequired = $true
                $retryRuntimeRepairRequired = $true
                $retryRequiresSourceReset = $true
                $retryRequiresSourcePackageRefresh = $true
                $retryReason = 'WinGet-Quellenpaket muss im Remoting-Benutzerkontext erneuert werden'
            }
            elseif ($monthlyResetProperty -and [bool]$monthlyResetProperty.Value) {
                $retryRequired = $true
                $retryRuntimeRepairRequired = $true
                $retryRequiresSourceReset = $true
                $retryAfterMonthlySourceReset = $true
                $retryReason = 'Monatlicher WinGet-Wartungsreset fällig; zentralen Reparaturablauf ausführen'
            }
            elseif ($connectionProperty -and [bool]$connectionProperty.Value) {
                $retryRequired = $true
                $retryRuntimeRepairRequired = $true
                $retryRequiresSourceReset = $true
                $reasonProperty = $firstWingetResult.PSObject.Properties['RetryReason']
                $retryReason = if ($reasonProperty -and -not [string]::IsNullOrWhiteSpace([string]$reasonProperty.Value)) {
                    [string]$reasonProperty.Value
                } else {
                    'WinGet-RPC-Fehler; frische Verbindung erforderlich'
                }
            }
            else { $packageResults += $wingetResults }
        }
        catch [System.TimeoutException] {
            $retryRequired = $true
            $retryRuntimeRepairRequired = $true
            $retryRequiresSourceReset = $true
            $retryReason = 'Zeitlimit erreicht; Quellenreset erforderlich'
            $firstDiagnostic = $_.Exception.ToString()
        }

        if ($retryRequired) {
            $completedInitialPackages = @($wingetResults | Where-Object {
                $_.Manager -eq 'Winget' -and [bool]$_.Success -and @($_.Packages).Count -gt 0
            })
            if ($completedInitialPackages.Count -gt 0) { $packageResults += $completedInitialPackages }
            $retryDescription = if ($retryPreferPortableWinGet) {
                'Bereitstellung der portablen WinGet-CLI aus dem aktuellen GitHub-Release und einmalige Wiederholung'
            } elseif ($retrySourcePackageRepair) {
                'zentraler WinGet-Reparaturablauf einschließlich winget-install.ps1, Quellenreset, Quellenpaketprüfung und einmaliger Wiederholung'
            } elseif ($retryAfterMonthlySourceReset) {
                'zentraler WinGet-Wartungsablauf einschließlich winget-install.ps1, Quellenreset, Quellenpaketprüfung und einmaliger Wiederholung'
            } elseif ($retryRequiresSourceReset) {
                'Quellenreset, Erneuerung des WinGet-Quellenpakets und einmalige Wiederholung'
            } elseif ($retryRequiresSourcePackageRefresh) {
                'Erneuerung des WinGet-Quellenpakets und einmalige Wiederholung'
            } else { 'einmalige Wiederholung' }
            $requestWinGetSourceReset = $false
            Write-CommonLog $WriteLog "WinGet auf ${ComputerName}: $retryReason; starte $retryDescription über eine neue Verbindung."
            try {
                if ($clientAcquisitionFailed) { throw 'CLI-Beschaffung fehlgeschlagen; kein erneuter Download oder Quellenreset im selben Lauf. Details im Reparaturprotokoll.' }
                if ($retryRuntimeRepairRequired -and -not $wingetInstallScriptRan -and -not $retryPreferPortableWinGet) {
                    Write-CommonLog $WriteLog "WinGet-Wartung auf ${ComputerName}: prüfe den Client über JEA und repariere ihn bei Bedarf."
                    try {
                    if ($hasCheckTimeout) { $wingetCheckDeadline = [DateTime]::UtcNow.AddMinutes(48) }
                    $installResult = Invoke-WindowsUpdateJeaWinGetClientRepair -ComputerName $ComputerName -AuthInfo $AuthInfo -TimeoutSeconds (Get-WinGetRemainingSeconds -ReserveSeconds 60 -MaxSeconds 2820)
                    if ([string]$installResult.Output -match '__WINGET_PORTABLE__|portable Microsoft-CLI erfolgreich') {
                        $retryPreferPortableWinGet = $true
                        $retryReason = 'Portable Microsoft-CLI wurde erfolgreich bereitgestellt'
                    }
                    $wingetInstallScriptRan = $true
                    if ([string]$installResult.Output -match 'Vorhandene CLI.*__WINGET_PORTABLE__') {
                        Write-CommonLog $WriteLog "Vorhandene portable WinGet-CLI auf $ComputerName über JEA geprüft und weiterverwendet."
                    } else {
                        Write-CommonLog $WriteLog "WinGet-Client auf $ComputerName über JEA geprüft und einsatzbereit."
                    }
                    if (-not [string]::IsNullOrWhiteSpace([string]$installResult.Output)) {
                        Write-CommonLog $WriteLog ("WinGet-Clientwartung auf " + $ComputerName + ": " + ($installResult.Output -replace '\s+', ' ')) -LogOnly $true
                    }
                    } catch {
                        $clientAcquisitionFailed = $true
                        $wingetInstallScriptRan = $true
                        $firstDiagnostic += [Environment]::NewLine + 'Clientreparatur: ' + $_.Exception.ToString()
                        Write-CommonLog $WriteLog "WinGet-Reparatur auf ${ComputerName} nicht vollständig; reservierte Abschlussabfrage wird trotzdem versucht." $true
                    }
                }
                if ($clientAcquisitionFailed) { throw 'CLI-Beschaffung fehlgeschlagen; Quellenreset und erneute Beschaffung im selben Lauf unterbleiben.' }
                if (-not $retryPreferPortableWinGet -and ($retrySourcePackageRepair -or $retryReason -match '(?i)(WinGet nach Reparatur oder App-Installer-Registrierung|winget-install\.ps1)')) {
                    # Nach einer AppX-Registrierung meldet Add-AppxPackage den
                    # Vorgang synchron als abgeschlossen, während App Installer
                    # und WinGet-Quelle im Remoting-Kontext noch kurz den neuen
                    # Paketstatus übernehmen. Ein sofortiger neuer WinRM-Job
                    # kann dann hängen; ein nachfolgender Check funktioniert,
                    # sobald die Registrierung vollständig sichtbar ist.
                    $appxSettleDelaySeconds = 15
                    Write-CommonLog $WriteLog "AppX-Registrierung auf $ComputerName wurde geändert; warte $appxSettleDelaySeconds Sekunden vor der WinGet-Wiederholung in neuer Verbindung."
                    if ($hasCheckTimeout -and (Get-WinGetRemainingSeconds) -le $appxSettleDelaySeconds) { throw [TimeoutException]::new('WinGet-Gesamtzeitlimit vor AppX-Wiederholung erreicht.') }
                    Start-Sleep -Seconds $appxSettleDelaySeconds
                }
                # Die Quellenpflege und die Reset-Zeitstempel gehören zum
                # Konto der Paketsuche. JEA prüft und repariert den Client.
                $requestWinGetSourceReset = $retryRequiresSourceReset
                $sourcePackageRefreshPerformed = $retryRequiresSourcePackageRefresh -or $requestWinGetSourceReset

                $retryParameters = @{
                    ComputerName = $ComputerName
                    AuthInfo = $AuthInfo
                    ScriptBlock = $packageScript
                    ArgumentList = @($Mode, $true, $false, $requestWinGetSourceReset, ($ExcludeWinGetIds -join ','), ($ExcludeChocolateyIds -join ','), $sourcePackageRefreshPerformed, $IncludeInteractiveUserUpdates, $retryPreferPortableWinGet, ($Mode -eq 'Install' -and -not $isLocalTarget))
                    IsLocalTarget = $isLocalTarget
                    OperationName = "WinGet-Wiederholungsprüfung auf $ComputerName"
                    WriteLog = $WriteLog
                }
                if ($hasCheckTimeout) { $retryParameters.TimeoutSeconds = Get-WinGetRemainingSeconds }
                else { $retryParameters.NoTimeout = $true }
                $retryResults = @(Invoke-WindowsUpdatePackageWorker @retryParameters | Where-Object { $_.Manager -eq 'Winget' })
                if ($Mode -eq 'Install' -and -not $isLocalTarget) {
                    $retryResults = @(Resolve-WindowsUpdateJeaWinGetResults -Results $retryResults -ComputerName $ComputerName -AuthInfo $AuthInfo -WriteLog $WriteLog)
                }
                if ($retryResults.Count -eq 0) { throw 'Die Wiederholungsprüfung lieferte kein WinGet-Ergebnis.' }
                $retryResult = $retryResults[-1]
                $retryDiagnosticProperty = $retryResult.PSObject.Properties['DiagnosticOutput']
                if ($retryDiagnosticProperty) { $retryDiagnostic = [string]$retryDiagnosticProperty.Value }
                $retryResetProperty = $retryResult.PSObject.Properties['RetryAfterSourceReset']
                $retryRefreshProperty = $retryResult.PSObject.Properties['RetryAfterSourcePackageRefresh']
                $retryConnectionProperty = $retryResult.PSObject.Properties['RetryFreshConnection']

                # Eine AppX-Registrierung kann erst nach der ersten frischen
                # Verbindung sichtbar sein. Meldet diese Verbindung danach
                # einen leeren Suchlauf, dessen Zustand einen Quellenreset
                # oder eine Quellenpaket-Erneuerung verlangt, führen wir genau
                # diesen Folgeschritt aus und prüfen ein letztes Mal in einer
                # weiteren neuen Verbindung.
                if (($retryResetProperty -and [bool]$retryResetProperty.Value) -or
                    ($retryRefreshProperty -and [bool]$retryRefreshProperty.Value)) {
                    Write-CommonLog $WriteLog "WinGet auf $ComputerName benötigt nach der Wiederholung Quellenpflege im Suchkonto."
                    $sourcePackageRefreshPerformed = $true
                    $followupParameters = @{
                        ComputerName = $ComputerName
                        AuthInfo = $AuthInfo
                        ScriptBlock = $packageScript
                        ArgumentList = @($Mode, $true, $false, $true, ($ExcludeWinGetIds -join ','), ($ExcludeChocolateyIds -join ','), $sourcePackageRefreshPerformed, $IncludeInteractiveUserUpdates, $retryPreferPortableWinGet, ($Mode -eq 'Install' -and -not $isLocalTarget))
                        IsLocalTarget = $isLocalTarget
                        OperationName = "WinGet-Folgeprüfung auf $ComputerName"
                        WriteLog = $WriteLog
                    }
                    if ($hasCheckTimeout) { $followupParameters.TimeoutSeconds = Get-WinGetRemainingSeconds }
                    else { $followupParameters.NoTimeout = $true }
                    $followupResults = @(Invoke-WindowsUpdatePackageWorker @followupParameters | Where-Object { $_.Manager -eq 'Winget' })
                    if ($Mode -eq 'Install' -and -not $isLocalTarget) {
                        $followupResults = @(Resolve-WindowsUpdateJeaWinGetResults -Results $followupResults -ComputerName $ComputerName -AuthInfo $AuthInfo -WriteLog $WriteLog)
                    }
                    if ($followupResults.Count -eq 0) { throw 'Die WinGet-Folgeprüfung nach Quellenkorrektur lieferte kein Ergebnis.' }

                    $followupResult = $followupResults[-1]
                    $followupDiagnosticProperty = $followupResult.PSObject.Properties['DiagnosticOutput']
                    if ($followupDiagnosticProperty -and -not [string]::IsNullOrWhiteSpace([string]$followupDiagnosticProperty.Value)) {
                        $followupDiagnostic = [string]$followupDiagnosticProperty.Value
                        if ([string]::IsNullOrWhiteSpace($retryDiagnostic)) {
                            $retryDiagnostic = $followupDiagnostic
                        } else {
                            $retryDiagnostic += [Environment]::NewLine + $followupDiagnostic
                        }
                    }
                    $retryResults = $followupResults
                    $retryResult = $followupResult
                    $retryResetProperty = $retryResult.PSObject.Properties['RetryAfterSourceReset']
                    $retryRefreshProperty = $retryResult.PSObject.Properties['RetryAfterSourcePackageRefresh']
                    $retryConnectionProperty = $retryResult.PSObject.Properties['RetryFreshConnection']
                }

                $sourcePreparationMessage = ''
                if ($retryResult.PSObject.Properties['ConfirmWinGetSource'] -and $retryResult.ConfirmWinGetSource) {
                    Write-CommonLog $WriteLog "WinGet-Quelle auf $ComputerName im Suchkonto aktualisiert; prüfe in einer frischen Verbindung."
                    $sourcePreparationResult = $retryResult
                    $sourcePreparationMessage = [string]$sourcePreparationResult.BootstrapMessage
                    $retryParameters.ArgumentList[3] = $false
                    $retryParameters.ArgumentList[6] = $true
                    $retryParameters.ArgumentList += @($false, $true)
                    if ($hasCheckTimeout) { $retryParameters.TimeoutSeconds = Get-WinGetRemainingSeconds }
                    $retryResults = @(Invoke-WindowsUpdatePackageWorker @retryParameters | Where-Object { $_.Manager -eq 'Winget' })
                    if ($Mode -eq 'Install' -and -not $isLocalTarget) {
                        $retryResults = @(Resolve-WindowsUpdateJeaWinGetResults -Results $retryResults -ComputerName $ComputerName -AuthInfo $AuthInfo -WriteLog $WriteLog)
                    }
                    if ($retryResults.Count -eq 0) { throw 'WinGet lieferte nach Quellenaktualisierung kein Ergebnis.' }
                    $retryResult = $retryResults[-1]
                    $retryDiagnostic += [Environment]::NewLine + [string]$sourcePreparationResult.DiagnosticOutput
                    $diagnosticProperty = $retryResult.PSObject.Properties['DiagnosticOutput']
                    if ($diagnosticProperty) { $retryDiagnostic += [Environment]::NewLine + [string]$diagnosticProperty.Value }
                    $retryResetProperty = $retryResult.PSObject.Properties['RetryAfterSourceReset']
                    $retryRefreshProperty = $retryResult.PSObject.Properties['RetryAfterSourcePackageRefresh']
                    $retryConnectionProperty = $retryResult.PSObject.Properties['RetryFreshConnection']
                    $sourcePackageRefreshPerformed = $true
                }

                if (($retryResetProperty -and [bool]$retryResetProperty.Value) -or
                    ($retryRefreshProperty -and [bool]$retryRefreshProperty.Value) -or
                    ($retryConnectionProperty -and [bool]$retryConnectionProperty.Value)) {
                    $retryDetail = ([string]$retryResult.ActionOutput -replace '\s+', ' ').Trim()
                    if ([string]::IsNullOrWhiteSpace($retryDetail)) { $retryDetail = 'WinGet lieferte erneut kein auswertbares Ergebnis.' }
                    throw "Wiederholungsprüfung blieb fehlerhaft: $retryDetail"
                }
                $retryManualAction = $retryResult.PSObject.Properties['RequiresManualAction']
                $retryPackageFailure = $Mode -eq 'Install' -and $retryManualAction -and [bool]$retryManualAction.Value
                if (-not [bool]$retryResult.Success -and -not $retryPackageFailure) {
                    $retryDetail = ([string]$retryResult.ActionOutput -replace '\s+', ' ').Trim()
                    if ([string]::IsNullOrWhiteSpace($retryDetail)) { $retryDetail = 'WinGet meldete einen Abfragefehler.' }
                    throw "Wiederholungsprüfung fehlgeschlagen: $retryDetail"
                }
                if (@($retryResult.Packages).Count -eq 0 -and -not $sourcePackageRefreshPerformed -and -not $retryPreferPortableWinGet) {
                    throw 'Leere WinGet-Suche nicht bestätigt: Quellenreset oder Quellenpaket-Erneuerung wurde nicht erfolgreich abgeschlossen.'
                }
                if ($retryPreferPortableWinGet) {
                    try {
                        New-Item -ItemType Directory -Path $portablePreferenceRoot -Force -ErrorAction Stop | Out-Null
                        [IO.File]::WriteAllText($portablePreferencePath, [DateTime]::UtcNow.ToString('o'))
                    } catch {
                        Write-CommonLog $WriteLog "Portablen WinGet-Betrieb auf $ComputerName nicht gespeichert: $($_.Exception.Message)"
                    }
                }
                $retryMessage = if ($retryPreferPortableWinGet) {
                    'WinGet-Abfrage mit portabler GitHub-CLI in neuer Sitzung abgeschlossen.'
                } elseif ($sourcePackageRefreshPerformed -and @($retryResult.Packages).Count -eq 0) {
                    'WinGet-Abfrage nach Prüfung des Quellenpakets in neuer Verbindung erfolgreich; keine Paketupdates verfügbar.'
                } elseif ($retryRequiresSourceReset) {
                    'WinGet-Wiederholungsprüfung nach Quellenreset und Erneuerung des Quellenpakets erfolgreich.'
                } elseif ($retryRequiresSourcePackageRefresh) {
                    'WinGet-Wiederholungsprüfung nach Erneuerung des Quellenpakets erfolgreich.'
                } else {
                    'WinGet-Wiederholungsprüfung in neuer Sitzung erfolgreich.'
                }
                $initialBootstrapProperty = if ($firstWingetResult) { $firstWingetResult.PSObject.Properties['BootstrapMessage'] } else { $null }
                $initialBootstrapMessage = if ($initialBootstrapProperty) { [string]$initialBootstrapProperty.Value } else { '' }
                foreach ($wingetResult in $retryResults) {
                    $bootstrapProperty = $wingetResult.PSObject.Properties['BootstrapMessage']
                    $existingMessage = if ($bootstrapProperty) { [string]$bootstrapProperty.Value } else { '' }
                    $combinedBootstrapMessage = @($initialBootstrapMessage, $sourcePreparationMessage, $existingMessage, $retryMessage) |
                        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
                        Select-Object -Unique
                    Add-Member -InputObject $wingetResult -NotePropertyName BootstrapMessage -NotePropertyValue ($combinedBootstrapMessage -join ' ') -Force
                }
                $packageResults += $retryResults
            }
            catch {
                if ([string]::IsNullOrWhiteSpace($retryDiagnostic)) { $retryDiagnostic = [string]$_.Exception.ToString() }
                $failureMessage = "WinGet-Prüfung auf $ComputerName fehlgeschlagen; Details im Log."
                $fullDiagnostic = "Erste WinGet-Prüfung:`r`n$firstDiagnostic`r`nWiederholungsprüfung:`r`n$retryDiagnostic"
                $partialResult = $retryResult
                if (-not $partialResult -or @($partialResult.Packages).Count -eq 0) { $partialResult = $firstWingetResult }
                $partialPackages = @()
                $partialOutput = ''
                if ($partialResult) {
                    $partialPackages = @($partialResult.Packages)
                    $partialOutput = [string]$partialResult.AvailableOutput
                }
                $packageResults += [pscustomobject]@{
                    Manager='Winget'; Available=$true; Success=$false; Skipped=$false; SkipReason=''
                    ExitCode=$null; Packages=$partialPackages; AvailableOutput=$partialOutput
                    ActionOutput=$failureMessage; DiagnosticOutput=$fullDiagnostic
                }
            }
        }
    }
    # Zusätzliche Schutzprüfung auf dem Aufrufer: Auch wenn Chocolatey-Zeilen
    # aus einem abweichenden/älteren Abfragepfad zurückkommen, dürfen Pakete
    # mit identischer installierter und verfügbarer Version nicht gezählt
    # oder ausgegeben werden.
    foreach ($chocoResult in @($packageResults | Where-Object { $_.Manager -eq 'Chocolatey' })) {
        $suppressedCount = 0
        $filteredPackages = @(
            foreach ($package in @($chocoResult.Packages)) {
                $installedVersion = ''
                $availableVersion = ''
                if ($package -is [string]) {
                    $fields = @(([string]$package) -split '\|', 4)
                    if ($fields.Count -ge 3) {
                        $installedVersion = ([string]$fields[1]).Trim()
                        $availableVersion = ([string]$fields[2]).Trim()
                    }
                }
                elseif ($package) {
                    $installedProperty = $package.PSObject.Properties['InstalledVersion']
                    $availableProperty = $package.PSObject.Properties['AvailableVersion']
                    if ($installedProperty) { $installedVersion = ([string]$installedProperty.Value).Trim() }
                    if ($availableProperty) { $availableVersion = ([string]$availableProperty.Value).Trim() }
                }
                if (-not [string]::IsNullOrWhiteSpace($installedVersion) -and
                    -not [string]::IsNullOrWhiteSpace($availableVersion) -and
                    [string]::Equals($installedVersion, $availableVersion, [StringComparison]::OrdinalIgnoreCase)) {
                    $suppressedCount++
                    continue
                }
                $package
            }
        )
        $chocoResult.Packages = $filteredPackages
        if ($suppressedCount -gt 0) {
            $duplicateVersionDiagnostic = "Chocolatey: $suppressedCount Paketzeile(n) mit identischer installierter und verfügbarer Version als Nicht-Updates verworfen."
            $existingDiagnostic = $chocoResult.PSObject.Properties['DiagnosticOutput']
            if ($existingDiagnostic -and -not [string]::IsNullOrWhiteSpace([string]$existingDiagnostic.Value)) {
                $chocoResult.DiagnosticOutput = ([string]$existingDiagnostic.Value + [Environment]::NewLine + $duplicateVersionDiagnostic)
            }
            else {
                Add-Member -InputObject $chocoResult -NotePropertyName DiagnosticOutput -NotePropertyValue $duplicateVersionDiagnostic
            }
        }
    }

    foreach ($packageResult in $packageResults) {
        $diagnosticProperty = $packageResult.PSObject.Properties['DiagnosticOutput']
        if ($diagnosticProperty -and -not [string]::IsNullOrWhiteSpace([string]$diagnosticProperty.Value) -and $WriteLog) {
            if ([bool]$packageResult.Success) {
                # Historische Reparaturfehler gehören nach erfolgreicher Wiederholung nur ins Log.
                $successfulDiagnosticSink = $WriteLog
                $successfulDiagnosticLogger = {
                    param($message)
                    & $successfulDiagnosticSink $message $true
                }.GetNewClosure()
                Write-WindowsUpdateDiagnostic -WriteLog $successfulDiagnosticLogger -Operation "$($packageResult.Manager)-$Mode" -Target $ComputerName -DiagnosticText ([string]$diagnosticProperty.Value)
            } else {
                Write-WindowsUpdateDiagnostic -WriteLog $WriteLog -Operation "$($packageResult.Manager)-$Mode" -Target $ComputerName -DiagnosticText ([string]$diagnosticProperty.Value)
            }
        }
        if ($packageResult.Manager -eq 'Winget') {
            $availableOutputProperty = $packageResult.PSObject.Properties['AvailableOutput']
            if ($availableOutputProperty) {
                $agreementLines = @(([string]$availableOutputProperty.Value -split "`r?`n") | Where-Object {
                    $_ -match '(?i)(Terms of Transaction|Vereinbarungen der Quelle|Nutzungsbedingungen der Quelle|geographic region|geografische Region|accept.*agreement|Zustimmung.*Vereinbarung)'
                })
                foreach ($agreementLine in $agreementLines) {
                    Write-CommonLog $WriteLog "[WinGet-Zustimmung] $(([string]$agreementLine).Trim())"
                }
            }
        }
        $bootstrapMessageProperty = $packageResult.PSObject.Properties['BootstrapMessage']
        if ($packageResult.Manager -eq 'Winget' -and $bootstrapMessageProperty -and -not [string]::IsNullOrWhiteSpace([string]$bootstrapMessageProperty.Value)) {
            $bootstrapMessage = [string]$bootstrapMessageProperty.Value
            $logOnly = ($Mode -eq 'Check' -and [bool]$packageResult.Success) -or $bootstrapMessage -match '(?i)WinGet-Abfrage war erfolgreich; keine Paketupdates verfügbar\. Quellenreset wegen des monatlichen Limits übersprungen\.|WinGet-Abfrage nach Quellenreset in neuer Sitzung erfolgreich; keine Paketupdates verfügbar\.|WinGet-Abfrage nach Prüfung des Quellenpakets in neuer Verbindung erfolgreich; keine Paketupdates verfügbar\.'
            if ($WriteLog) { & $WriteLog $bootstrapMessage ([bool]$logOnly) }
        }
    }
    return @($packageResults)
}
