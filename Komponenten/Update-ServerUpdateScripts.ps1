# Aktualisiert vor dem Skriptlauf alle geänderten Programmdateien aus dem öffentlichen main-Branch.

# Ältere Windows-/PowerShell-Versionen verwenden TLS 1.0 als Standard. GitHub
# verlangt TLS 1.2; die Ergänzung gilt für Commitfeed, API und Raw-Dateien.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Get-ServerUpdateGitBlobSha1 {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $content = [IO.File]::ReadAllBytes($Path)
    $header = [Text.Encoding]::UTF8.GetBytes(('blob {0}' -f $content.Length))
    $gitObject = New-Object byte[] ($header.Length + 1 + $content.Length)
    [Array]::Copy($header, 0, $gitObject, 0, $header.Length)
    $gitObject[$header.Length] = 0
    [Array]::Copy($content, 0, $gitObject, $header.Length + 1, $content.Length)
    $sha1 = [Security.Cryptography.SHA1]::Create()
    try { return ([BitConverter]::ToString($sha1.ComputeHash($gitObject))).Replace('-', '').ToLowerInvariant() }
    finally { $sha1.Dispose() }
}

# Rückfall ohne GitHub-API: dieselbe feste Commit-ID wie für Raw-Downloads.
function Get-ServerUpdateArchiveManifest {
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Commit,
          [Parameter(Mandatory)][string]$ArchivePath)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    $blobs = @{}
    $totalBytes = 0L
    $prefix = 'Server-Update-Skripte-' + $Commit + '/'
    try {
        foreach ($entry in $archive.Entries) {
            if ($entry.FullName.EndsWith('/')) { continue }
            if (-not $entry.FullName.StartsWith($prefix, [StringComparison]::Ordinal)) { throw 'Archiv enthält einen unerwarteten Repository-/Commitpfad.' }
            $relative = $entry.FullName.Substring($prefix.Length)
            if (-not $relative -or $relative -match '(^|/)\.\.(/|$)|[:\\]' -or [IO.Path]::IsPathRooted($relative)) { throw 'Archiv enthält einen ungültigen Dateipfad.' }
            if ($blobs.ContainsKey($relative)) { throw 'Archiv enthält einen doppelten Dateipfad.' }
            $totalBytes += $entry.Length
            if ($entry.Length -gt 67108864 -or $totalBytes -gt 268435456) { throw 'Repositoryarchiv überschreitet die zulässige Größe.' }
            $sha = [Security.Cryptography.SHA1]::Create()
            $stream = $entry.Open()
            try {
                $header = [Text.Encoding]::UTF8.GetBytes(('blob ' + $entry.Length + [char]0))
                [void]$sha.TransformBlock($header, 0, $header.Length, $header, 0)
                $buffer = New-Object byte[] 65536
                $readTotal = 0L
                while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $readTotal += $read
                    if ($readTotal -gt $entry.Length) { throw 'Archivdatei ist größer als angekündigt.' }
                    [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
                }
                if ($readTotal -ne $entry.Length) { throw 'Archivdatei ist unvollständig.' }
                [void]$sha.TransformFinalBlock((New-Object byte[] 0),0,0)
                $blobs[$relative] = [BitConverter]::ToString($sha.Hash).Replace('-','').ToLowerInvariant()
            } finally { $stream.Dispose(); $sha.Dispose() }
        }
    } finally { $archive.Dispose() }
    if ($blobs.Count -eq 0) { throw 'Das Repositoryarchiv enthält keine Dateien.' }
    return $blobs
}

function Get-ServerUpdateRepositoryBlobsWithoutApi {
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Commit)
    $archivePath = Join-Path ([IO.Path]::GetTempPath()) ('ServerUpdateManifest-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        $url = 'https://codeload.github.com/heppo1990/Server-Update-Skripte/zip/' + $Commit
        $null = Invoke-ServerUpdateGitHubRequest -Description 'Commitarchiv' -Request {
            Invoke-WebRequest -Uri $url -OutFile $archivePath -UseBasicParsing -TimeoutSec 90 -ErrorAction Stop
        }
        return Get-ServerUpdateArchiveManifest -Commit $Commit -ArchivePath $archivePath
    } finally { Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue }
}

function Get-ServerUpdateConfiguration {
    param(
        [Parameter(Mandatory)][string]$ScriptRoot,
        [Parameter(Mandatory)][string]$ScriptName
    )

    $configuration = @{
        LinuxHosts = @()
        HomeAssistantHost = ''
        AutoUpdateScripts = $true
    }
    $configurationFiles = @(
        (Join-Path $ScriptRoot 'default_settings.json'),
        (Join-Path $ScriptRoot 'settings.json'),
        (Join-Path $ScriptRoot ($ScriptName + '.settings.json'))
    )
    $configurationFiles += @(Get-ChildItem -LiteralPath $ScriptRoot -Filter '*.settings.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $configurationFiles = @($configurationFiles | Select-Object -Unique)

    foreach ($configurationFile in $configurationFiles) {
        if (-not (Test-Path -LiteralPath $configurationFile -PathType Leaf)) { continue }
        try {
            $settings = Get-Content -LiteralPath $configurationFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($settings.LinuxSettings -and $settings.LinuxSettings.PSObject.Properties['Hosts']) {
                $configuredLinuxHosts = @($settings.LinuxSettings.Hosts | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                if ($configuredLinuxHosts.Count -gt 0) {
                    $configuration.LinuxHosts = @($configuration.LinuxHosts + $configuredLinuxHosts | Select-Object -Unique)
                }
            }
            if ($settings.HomeAssistantSettings -and $settings.HomeAssistantSettings.PSObject.Properties['Host']) {
                $configuredHomeAssistantHost = [string]$settings.HomeAssistantSettings.Host
                if (-not [string]::IsNullOrWhiteSpace($configuredHomeAssistantHost)) {
                    $configuration.HomeAssistantHost = $configuredHomeAssistantHost
                }
            }
            if ($settings.UpdateSettings -and $settings.UpdateSettings.PSObject.Properties['AutoUpdateScripts']) {
                $configuration.AutoUpdateScripts = [bool]$settings.UpdateSettings.AutoUpdateScripts
            }
        }
        catch {
            Write-ServerUpdateUpdaterDiagnostic -Operation 'Konfiguration lesen' -ErrorRecord $_ -Context ([IO.Path]::GetFileName($configurationFile))
            Write-Warning "Updateprüfung: Konfiguration '$([IO.Path]::GetFileName($configurationFile))' konnte nicht gelesen werden; optionale Skripte werden nicht zusätzlich geladen."
        }
    }

    return $configuration
}

function Get-ServerUpdateRequiredFiles {
    param(
        [Parameter(Mandatory)][string]$ScriptRoot,
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][System.Collections.IDictionary]$RepositoryBlobs,
        [System.Collections.IDictionary]$BoundParameters = @{}
    )

    $scriptName = [IO.Path]::GetFileName($ScriptPath)
    $requiredFiles = [System.Collections.Generic.List[object]]::new()
    $windowsOnlyRun = $false
    if ($scriptName -eq 'Install-ServersUpdates.ps1' -or $scriptName -eq 'Verteilung_WindowsUpdateAdmConfig.ps1') {
        $targetComputerRun = (@($BoundParameters.Keys) -contains 'TargetComputer') -and @($BoundParameters['TargetComputer'] | Where-Object { $_ }).Count -gt 0
        $cleanupOnlyRun = (@($BoundParameters.Keys) -contains 'CleanupLegacyTempOnly') -and [bool]$BoundParameters['CleanupLegacyTempOnly']
        $windowsOnlyRun = $targetComputerRun -or $cleanupOnlyRun
    }

    $configuration = @{ LinuxHosts = @(); HomeAssistantHost = '' }
    if (-not $windowsOnlyRun) {
        $configuration = Get-ServerUpdateConfiguration -ScriptRoot $ScriptRoot -ScriptName $scriptName
    }

    $linuxRequired = $configuration.LinuxHosts.Count -gt 0 -or $scriptName -eq 'Install-Linux Updates.ps1'
    $homeAssistantRequired = -not [string]::IsNullOrWhiteSpace($configuration.HomeAssistantHost) -or $scriptName -eq 'Install-HomeAssistant Updates.ps1'

    foreach ($relativePath in $RepositoryBlobs.Keys) {
        if ([string]::IsNullOrWhiteSpace($relativePath) -or [IO.Path]::IsPathRooted($relativePath) -or $relativePath -match '(^|/)\.\.(/|$)') { continue }
        if ($relativePath -match '(^|/)\.git(/|$)') { continue }

        $leafName = [IO.Path]::GetFileName($relativePath)
        if ($leafName -ieq '.gitignore' -or [IO.Path]::GetExtension($leafName) -ieq '.md') { continue }
        if ($leafName -ieq 'settings.json' -or $leafName -like '*.settings.json') { continue }
        if ($leafName -match '\.(cer|pfx|p12|key)$') { continue }
        if ($leafName -match '^\.env($|\.)|(^|[._-])(secret|secrets|credential|credentials)([._-]|$)') { continue }
        if ($relativePath -match '(^|/)(Logs|Sicherungen|Reports|Certificates|Secrets|RuntimeData)(/|$)') { continue }

        $isLinuxFile = $leafName -match '^(Install-Linux|Linux[._-])' -or $relativePath -match '(^|/)(Linux|linux)/'
        $isHomeAssistantFile = $leafName -match '^(Install-HomeAssistant|HomeAssistant[._-]|HA[._-])' -or $relativePath -match '(^|/)(HomeAssistant|HA)/'
        if ($isLinuxFile -and -not $linuxRequired) { continue }
        if ($isHomeAssistantFile -and -not $homeAssistantRequired) { continue }
        $requiredFiles.Add([PSCustomObject]@{ Path = [string]$relativePath; Sha = [string]$RepositoryBlobs[$relativePath] })
    }

    return @($requiredFiles | Sort-Object Path -Unique)
}

# Ergänzt beim Skriptupdate nur fehlende Standardwerte; vorhandene Kundenwerte bleiben erhalten.
function Copy-ServerUpdateJsonValue {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $copy = [PSCustomObject]@{}
        foreach ($property in $Value.PSObject.Properties) {
            $propertyCopy = Copy-ServerUpdateJsonValue -Value $property.Value
            Add-Member -InputObject $copy -NotePropertyName $property.Name -NotePropertyValue $propertyCopy
        }
        return $copy
    }
    if ($Value -is [array]) {
        $copy = @(
            foreach ($item in $Value) { Copy-ServerUpdateJsonValue -Value $item }
        )
        return ,$copy
    }
    return $Value
}

function Add-ServerUpdateMissingJsonProperties {
    param(
        [Parameter(Mandatory)][object]$Destination,
        [Parameter(Mandatory)][object]$Defaults
    )
    # JSON-Objekte werden auf Windows PowerShell 5 und PowerShell 7 als PSCustomObject geliefert.
    # Die konkrete Parametertypbindung auf PSCustomObject kann bei PS7 trotz passendem Laufzeittyp scheitern.
    if ($Destination -isnot [System.Management.Automation.PSCustomObject] -or
        $Defaults -isnot [System.Management.Automation.PSCustomObject]) { return 0 }

    $added = 0
    foreach ($defaultProperty in $Defaults.PSObject.Properties) {
        $destinationProperty = $Destination.PSObject.Properties[$defaultProperty.Name]
        if ($null -eq $destinationProperty) {
            $defaultValue = Copy-ServerUpdateJsonValue -Value $defaultProperty.Value
            Add-Member -InputObject $Destination -NotePropertyName $defaultProperty.Name -NotePropertyValue $defaultValue
            $added++
        }
        elseif ($destinationProperty.Value -is [System.Management.Automation.PSCustomObject] -and
                $defaultProperty.Value -is [System.Management.Automation.PSCustomObject]) {
            $added += Add-ServerUpdateMissingJsonProperties -Destination $destinationProperty.Value -Defaults $defaultProperty.Value
        }
    }
    return $added
}

function Merge-ServerUpdateJsonProperties {
    param([object]$Destination, [object]$Overrides)
    if ($Destination -isnot [System.Management.Automation.PSCustomObject] -or
        $Overrides -isnot [System.Management.Automation.PSCustomObject]) { return }

    foreach ($overrideProperty in $Overrides.PSObject.Properties) {
        $destinationProperty = $Destination.PSObject.Properties[$overrideProperty.Name]
        if ($null -ne $destinationProperty -and
            $destinationProperty.Value -is [System.Management.Automation.PSCustomObject] -and
            $overrideProperty.Value -is [System.Management.Automation.PSCustomObject]) {
            Merge-ServerUpdateJsonProperties -Destination $destinationProperty.Value -Overrides $overrideProperty.Value
        }
        else {
            $overrideValue = Copy-ServerUpdateJsonValue -Value $overrideProperty.Value
            Add-Member -InputObject $Destination -NotePropertyName $overrideProperty.Name -NotePropertyValue $overrideValue -Force
        }
    }
}

function Convert-ServerUpdateJsonToDefaultOrder {
    param([AllowNull()][object]$Value, [AllowNull()][object]$Defaults)

    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $ordered = [ordered]@{}
        if ($Defaults -is [System.Management.Automation.PSCustomObject]) {
            foreach ($defaultProperty in $Defaults.PSObject.Properties) {
                $valueProperty = $Value.PSObject.Properties[$defaultProperty.Name]
                if ($null -ne $valueProperty) {
                    $ordered[$defaultProperty.Name] = Convert-ServerUpdateJsonToDefaultOrder -Value $valueProperty.Value -Defaults $defaultProperty.Value
                }
                else {
                    $ordered[$defaultProperty.Name] = Copy-ServerUpdateJsonValue -Value $defaultProperty.Value
                }
            }
        }
        foreach ($valueProperty in $Value.PSObject.Properties) {
            if ($ordered.Contains($valueProperty.Name)) { continue }
            $ordered[$valueProperty.Name] = Convert-ServerUpdateJsonToDefaultOrder -Value $valueProperty.Value -Defaults $null
        }
        return $ordered
    }
    if ($Value -is [array]) {
        $items = @(
            foreach ($item in $Value) { Convert-ServerUpdateJsonToDefaultOrder -Value $item -Defaults $null }
        )
        return ,$items
    }
    return $Value
}

function Format-ServerUpdateJsonArrays {
    param([Parameter(Mandatory)][string]$Json)
    # ConvertTo-Json formatiert je nach PowerShell-Version mit anderen
    # Leerzeichen. Für migrierte Dateien wird deshalb das JSON selbst neu
    # eingerückt: ein Tab je Verschachtelungsebene wie in default_settings.json.
    # Zeichen innerhalb von JSON-Strings (auch Leerzeichen und Escapes) bleiben unverändert.
    $builder = [System.Text.StringBuilder]::new()
    $depth = 0
    $insideString = $false
    $escaped = $false
    $needsIndent = $false
    $newline = [Environment]::NewLine

    for ($index = 0; $index -lt $Json.Length; $index++) {
        $character = $Json[$index]
        $indentWasWritten = $false
        if ($insideString) {
            [void]$builder.Append($character)
            if ($escaped) { $escaped = $false }
            elseif ($character -eq '\') { $escaped = $true }
            elseif ($character -eq '"') { $insideString = $false }
            continue
        }

        if ([char]::IsWhiteSpace($character)) { continue }
        if ($needsIndent) {
            $indentDepth = if ($character -eq ']' -or $character -eq '}') { [Math]::Max(0, $depth - 1) } else { $depth }
            for ($tab = 0; $tab -lt $indentDepth; $tab++) { [void]$builder.Append("`t") }
            $needsIndent = $false
            $indentWasWritten = $true
        }

        switch ([string]$character) {
            '"' { $insideString = $true; [void]$builder.Append($character) }
            '{' { [void]$builder.Append($character); $depth++; [void]$builder.Append($newline); $needsIndent = $true }
            '[' { [void]$builder.Append($character); $depth++; [void]$builder.Append($newline); $needsIndent = $true }
            '}' {
                if (-not $indentWasWritten) {
                    [void]$builder.Append($newline)
                    for ($tab = 0; $tab -lt [Math]::Max(0, $depth - 1); $tab++) { [void]$builder.Append("`t") }
                }
                $depth = [Math]::Max(0, $depth - 1)
                [void]$builder.Append($character)
            }
            ']' {
                if (-not $indentWasWritten) {
                    [void]$builder.Append($newline)
                    for ($tab = 0; $tab -lt [Math]::Max(0, $depth - 1); $tab++) { [void]$builder.Append("`t") }
                }
                $depth = [Math]::Max(0, $depth - 1)
                [void]$builder.Append($character)
            }
            ',' { [void]$builder.Append(','); [void]$builder.Append($newline); $needsIndent = $true }
            ':' { [void]$builder.Append(': ') }
            default { [void]$builder.Append($character) }
        }
    }
    [void]$builder.Append($newline)
    return $builder.ToString()
}
function Remove-ServerUpdateObsoleteJsonProperties {
    param([Parameter(Mandatory)][AllowNull()][object]$Value, [int]$RemovedCount = 0)
    if ($null -eq $Value) { return $RemovedCount }
    $obsoleteNames = @('DeferredUpdateDelayMinutes', 'ServiceAccountName', 'ServiceAccountPassword', 'HypervisorAccountName', 'HypervisorAccountPassword')
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in @($Value.PSObject.Properties)) {
            if ($property.Name -in $obsoleteNames) {
                $Value.PSObject.Properties.Remove($property.Name)
                $RemovedCount++
                continue
            }
            $RemovedCount = Remove-ServerUpdateObsoleteJsonProperties -Value $property.Value -RemovedCount $RemovedCount
        }
    }
    elseif ($Value -is [array]) {
        foreach ($item in $Value) { $RemovedCount = Remove-ServerUpdateObsoleteJsonProperties -Value $item -RemovedCount $RemovedCount }
    }
    return $RemovedCount
}

function Remove-ServerUpdateJsonProperty {
    param(
        [Parameter(Mandatory)][object]$Destination,
        [Parameter(Mandatory)][string]$PropertyName
    )
    if ($Destination -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    $property = $Destination.PSObject.Properties[$PropertyName]
    if ($null -ne $property) {
        $Destination.PSObject.Properties.Remove($PropertyName)
        return $true
    }
    return $false
}

function Convert-ServerUpdateLegacySettings {
    param([Parameter(Mandatory)][object]$Settings, [Parameter(Mandatory)][string]$Path)

    if ($Settings -isnot [System.Management.Automation.PSCustomObject]) { return 0 }
    $mailProperty = @($Settings.PSObject.Properties | Where-Object { $_.Name -ieq 'MailSettings' } | Select-Object -First 1)
    if ($mailProperty.Count -eq 0 -or $mailProperty[0].Value -isnot [System.Management.Automation.PSCustomObject]) { return 0 }

    $mail = $mailProperty[0].Value
    $migrated = 0
    if (-not [string]::Equals($mailProperty[0].Name, 'MailSettings', [StringComparison]::Ordinal)) {
        $Settings.PSObject.Properties.Remove($mailProperty[0].Name)
        Add-Member -InputObject $Settings -NotePropertyName 'MailSettings' -NotePropertyValue $mail
        $migrated++
    }

    $legacySendMail = $mail.PSObject.Properties['SendMail']
    $legacySubject = $mail.PSObject.Properties['Subject']
    if (-not $legacySendMail -and -not $legacySubject) { return $migrated }

    # Nur SendMail wird anhand des Dateinamens einem Berichtslauf zugeordnet.
    # Alle übrigen Mailfelder (SMTP, Zugangsdaten, Empfänger usw.) verbleiben
    # unverändert im gemeinsamen MailSettings-Bereich.
    $actionNames = @()
    $settingsFileName = [IO.Path]::GetFileName($Path)
    if ($settingsFileName -match '(?i)^Check-ServersUpdates') { $actionNames = @('Check') }
    elseif ($settingsFileName -match '(?i)^Download-ServersUpdates') { $actionNames = @('Download') }
    elseif ($settingsFileName -match '(?i)^Install-ServersUpdates') { $actionNames = @('Install') }
    $settingsDirectory = Split-Path -Parent $Path
    $canonicalGeneralSettingsPath = Join-Path $settingsDirectory 'settings.json'
    $legacyGeneralSettingsPath = Join-Path $settingsDirectory 'default.settings.json'
    $isLegacyGeneralSettings = $settingsFileName -ieq 'default.settings.json' -and
        -not (Test-Path -LiteralPath $canonicalGeneralSettingsPath -PathType Leaf)
    $isGeneralSettings = $settingsFileName -ieq 'settings.json' -or $isLegacyGeneralSettings
    if ($isGeneralSettings) { $actionNames = @('Check', 'Download', 'Install') }
    elseif ($actionNames.Count -eq 0) { $actionNames = @() }

    # Bei einer skriptspezifischen Datei ohne allgemeine settings.json werden
    # die anderen Mailberichte ausdrücklich deaktiviert. Gibt es eine allgemeine
    # Datei, kommen deren Werte für die übrigen Läufe über fileDefaults hinzu.
    $hasGeneralSettings = (Test-Path -LiteralPath $canonicalGeneralSettingsPath -PathType Leaf) -or
        (-not (Test-Path -LiteralPath $canonicalGeneralSettingsPath -PathType Leaf) -and
            (Test-Path -LiteralPath $legacyGeneralSettingsPath -PathType Leaf))
    $actionsToInitialize = if ($isGeneralSettings -or $hasGeneralSettings) {
        $actionNames
    }
    elseif ($actionNames.Count -gt 0) {
        @('Check', 'Download', 'Install')
    }
    else { @() }

    foreach ($actionName in $actionsToInitialize) {
        $actionProperty = $mail.PSObject.Properties[$actionName]
        if (-not $actionProperty -or $null -eq $actionProperty.Value) {
            $action = [PSCustomObject]@{}
            Add-Member -InputObject $mail -NotePropertyName $actionName -NotePropertyValue $action
            $actionProperty = $mail.PSObject.Properties[$actionName]
            $migrated++
        }
        if ($actionProperty.Value -isnot [System.Management.Automation.PSCustomObject]) { continue }

        if ($legacySendMail -and ($isGeneralSettings -or $actionNames -contains $actionName)) {
            Add-Member -InputObject $actionProperty.Value -NotePropertyName 'SendMail' -NotePropertyValue $legacySendMail.Value -Force
            $migrated++
        }
        elseif ($legacySendMail -and $actionNames.Count -gt 0 -and -not $hasGeneralSettings) {
            Add-Member -InputObject $actionProperty.Value -NotePropertyName 'SendMail' -NotePropertyValue $false -Force
            $migrated++
        }
    }

    # Der frühere Betreff wird verworfen. Die aktuellen Standardbetreffe werden
    # anschließend aus default_settings.json ergänzt und beim Versand generiert.
    if ($legacySubject) { $mail.PSObject.Properties.Remove($legacySubject.Name); $migrated++ }
    if ($legacySendMail) { $mail.PSObject.Properties.Remove($legacySendMail.Name); $migrated++ }
    return $migrated
}

function Remove-ServerUpdateUnusedSettings {
    param($Settings, $Defaults)

    $removed = 0
    foreach ($sectionName in @('LinuxSettings', 'HomeAssistantSettings', 'MailSettings')) {
        $activationKey = if ($sectionName -eq 'LinuxSettings') { 'Hosts' } else { 'Host' }
        $section = $Settings.PSObject.Properties[$sectionName]
        $defaultSection = $Defaults.PSObject.Properties[$sectionName]
        $localActivation = if ($section -and $section.Value) { $section.Value.PSObject.Properties[$activationKey] }
        $inheritedActivation = if ($defaultSection -and $defaultSection.Value) { $defaultSection.Value.PSObject.Properties[$activationKey] }
        $configured = if ($sectionName -eq 'LinuxSettings') {
            ($localActivation -and @($localActivation.Value | Where-Object { $null -ne $_ }).Count -gt 0) -or
                ($inheritedActivation -and @($inheritedActivation.Value | Where-Object { $null -ne $_ }).Count -gt 0)
        } else {
            ($localActivation -and -not [string]::IsNullOrWhiteSpace([string]$localActivation.Value)) -or
                ($inheritedActivation -and -not [string]::IsNullOrWhiteSpace([string]$inheritedActivation.Value))
        }
        if ($section -and -not $configured) {
            $Settings.PSObject.Properties.Remove($sectionName)
            $removed++
        }
        if (-not $section -or -not $configured) { $Defaults.PSObject.Properties.Remove($sectionName) }
    }

    $localUpdate = $Settings.PSObject.Properties['UpdateSettings']
    $defaultUpdate = $Defaults.PSObject.Properties['UpdateSettings']
    foreach ($name in @('AdditionalComputers', 'HypervisorComputers')) {
        $localList = if ($localUpdate -and $localUpdate.Value) { $localUpdate.Value.PSObject.Properties[$name] }
        $inheritedList = if ($defaultUpdate -and $defaultUpdate.Value) { $defaultUpdate.Value.PSObject.Properties[$name] }
        if ($localList -and -not $localList.Value -and -not ($inheritedList -and $inheritedList.Value)) {
            $localUpdate.Value.PSObject.Properties.Remove($name)
            $removed++
        }
        if ($defaultUpdate -and $defaultUpdate.Value) { $defaultUpdate.Value.PSObject.Properties.Remove($name) }
    }
    foreach ($name in @('WingetExcludedPackageIds', 'WingetExcludedPackageIdsByTarget')) {
        if ($defaultUpdate -and $defaultUpdate.Value) { $defaultUpdate.Value.PSObject.Properties.Remove($name) }
        $property = if ($localUpdate -and $localUpdate.Value) { $localUpdate.Value.PSObject.Properties[$name] }
        if (-not $property) { continue }
        if ($name -eq 'WingetExcludedPackageIdsByTarget' -and $property.Value -is [pscustomobject]) {
            foreach ($target in @($property.Value.PSObject.Properties)) {
                if (-not @($target.Value | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count) {
                    $property.Value.PSObject.Properties.Remove($target.Name)
                    $removed++
                }
            }
            if (@($property.Value.PSObject.Properties).Count -gt 0) { continue }
        } elseif (@($property.Value | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) { continue }
        $localUpdate.Value.PSObject.Properties.Remove($name)
        $removed++
    }
    return $removed
}

function Update-ServerUpdateSettingsDefaults {
    param([Parameter(Mandatory)][string]$ScriptRoot)

    $defaultsPath = Join-Path $ScriptRoot 'default_settings.json'
    if (-not (Test-Path -LiteralPath $defaultsPath -PathType Leaf)) { return }
    try {
        $defaults = Get-Content -LiteralPath $defaultsPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-ServerUpdateUpdaterDiagnostic -Operation 'Standard-Einstellungen lesen' -ErrorRecord $_ -Context 'Settings-Migration'
        Write-Warning "Standard-Einstellungen konnten nicht eingelesen werden; Kundeneinstellungen bleiben unverändert. Ursache: $($_.Exception.Message)"
        return
    }

    $modulePath = Join-Path $ScriptRoot 'Module\WindowsUpdate.Common.psm1'
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        Write-Warning 'WindowsUpdate.Common.psm1 fehlt; Settings werden zur Sicherheit nicht migriert.'
        return
    }
    try {
        Import-Module -Name $modulePath -Force -ErrorAction Stop
        $settingsPasswordProtector = Get-Command -Name Protect-WindowsUpdateSettingsObjectPassword -ErrorAction Stop
    }
    catch {
        Write-ServerUpdateUpdaterDiagnostic -Operation 'DPAPI-Schutz laden' -ErrorRecord $_ -Context 'Settings-Migration'
        Write-Warning "DPAPI-Schutz konnte nicht geladen werden; Settings bleiben unverändert. Ursache: $($_.Exception.Message)"
        return
    }
    $generalSettingsPath = Join-Path $ScriptRoot 'settings.json'
    $legacyGeneralSettingsPath = Join-Path $ScriptRoot 'default.settings.json'
    if (-not (Test-Path -LiteralPath $generalSettingsPath -PathType Leaf) -and
        (Test-Path -LiteralPath $legacyGeneralSettingsPath -PathType Leaf)) {
        $generalSettingsPath = $legacyGeneralSettingsPath
    }
    $settingsPaths = [System.Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $generalSettingsPath -PathType Leaf) { $settingsPaths.Add($generalSettingsPath) }
    foreach ($scriptSettingsFile in @(Get-ChildItem -LiteralPath $ScriptRoot -Filter '*.settings.json' -File -ErrorAction SilentlyContinue)) {
        if ($scriptSettingsFile.Name -ieq 'default.settings.json' -and $generalSettingsPath -ine $legacyGeneralSettingsPath) { continue }
        if (-not $settingsPaths.Contains($scriptSettingsFile.FullName)) { $settingsPaths.Add($scriptSettingsFile.FullName) }
    }

    foreach ($settingsPath in $settingsPaths) {
        $temporaryPath = $null
        try {
            $originalSettingsText = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8
            $settings = $originalSettingsText | ConvertFrom-Json -ErrorAction Stop
            if ($settings -isnot [System.Management.Automation.PSCustomObject] -or
                $defaults -isnot [System.Management.Automation.PSCustomObject]) { continue }

            # Klartextpasswort zuerst nur im Speicher schützen. Die einzelne
            # Sicherung entsteht anschließend gemeinsam mit der Migration.
            $passwordWasProtected = [bool](& $settingsPasswordProtector -Document $settings)
            $backupSettings = Copy-ServerUpdateJsonValue -Value $settings
            # Skriptspezifische Dateien erhalten fehlende Werte aus der effektiven
            # gemeinsamen Konfiguration; ihre bereits gesetzten Werte bleiben maßgeblich.
            $fileDefaults = Copy-ServerUpdateJsonValue -Value $defaults
            if ($settingsPath -ine $generalSettingsPath -and (Test-Path -LiteralPath $generalSettingsPath -PathType Leaf)) {
                $generalSettings = Get-Content -LiteralPath $generalSettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                Merge-ServerUpdateJsonProperties -Destination $fileDefaults -Overrides $generalSettings
            }

            # Veraltete Optionen und entfernte Dienstkontoangaben kommen nicht
            # in die migrierte Datei zurück.
            $removedCount = Remove-ServerUpdateObsoleteJsonProperties -Value $settings

            $legacyMigrationCount = Convert-ServerUpdateLegacySettings -Settings $settings -Path $settingsPath
            $unusedCount = Remove-ServerUpdateUnusedSettings -Settings $settings -Defaults $fileDefaults
            $addedCount = Add-ServerUpdateMissingJsonProperties -Destination $settings -Defaults $fileDefaults
            $orderedSettings = Convert-ServerUpdateJsonToDefaultOrder -Value $settings -Defaults $fileDefaults
            $currentCompactJson = ConvertTo-Json -InputObject $settings -Depth 100 -Compress
            $orderedCompactJson = ConvertTo-Json -InputObject $orderedSettings -Depth 100 -Compress
            $orderChanged = $currentCompactJson -cne $orderedCompactJson
            $backupJson = Format-ServerUpdateJsonArrays -Json (ConvertTo-Json -InputObject $backupSettings -Depth 100)
            $updatedJson = Format-ServerUpdateJsonArrays -Json (ConvertTo-Json -InputObject $orderedSettings -Depth 100)
            # Reine Whitespace-/Einrückungsunterschiede lösen keine Migration
            # aus. Das verhindert wiederholte Sicherungen bei jeder Ausführung.
            if ($addedCount -eq 0 -and $removedCount -eq 0 -and $unusedCount -eq 0 -and $legacyMigrationCount -eq 0 -and -not $orderChanged -and -not $passwordWasProtected) { continue }

            # Eindeutiger Name: Auch parallele Update-Läufe überschreiben keine Sicherung.
            $backupDirectory = Join-Path $ScriptRoot 'Sicherungen'
            New-Item -Path $backupDirectory -ItemType Directory -Force | Out-Null
            $backupPath = Join-Path $backupDirectory ('{0}.bak.{1}_{2}' -f [IO.Path]::GetFileName($settingsPath), (Get-Date -Format 'yyyyMMdd_HHmmss_fff'), ([guid]::NewGuid().ToString('N').Substring(0, 8)))
            $temporaryPath = '{0}.{1}.tmp' -f $settingsPath, [guid]::NewGuid().ToString('N')
            [System.IO.File]::WriteAllText($backupPath, $backupJson, ([System.Text.UTF8Encoding]::new($false)))
            [System.IO.File]::WriteAllText($temporaryPath, $updatedJson, ([System.Text.UTF8Encoding]::new($false)))
            # Die geschützte Sicherung wurde bereits angelegt. Der atomare
            # Austausch erzeugt keine zweite Sicherung mit Klartextpasswort.
            $moveWithOverwrite = [System.IO.File].GetMethod('Move', [type[]]@([string], [string], [bool]))
            if ($null -ne $moveWithOverwrite) { [System.IO.File]::Move($temporaryPath, $settingsPath, $true) }
            else {
                # .NET Framework (Windows PowerShell 5.1) verlangt einen
                # gültigen Sicherungspfad für File.Replace. Diese temporäre
                # Sicherung wird direkt wieder entfernt; die dauerhafte
                # Sicherung ist bereits unter $backupPath angelegt.
                $replaceBackupPath = $temporaryPath + '.replace.bak'
                try { [System.IO.File]::Replace($temporaryPath, $settingsPath, $replaceBackupPath) }
                finally {
                    if (Test-Path -LiteralPath $replaceBackupPath -PathType Leaf) {
                        [System.IO.File]::Delete($replaceBackupPath)
                    }
                }
            }
            $temporaryPath = $null
            if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf) -or -not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
                throw 'Einstellungsdatei oder Sicherung fehlt nach dem atomaren Austausch.'
            }
            Write-Host ("{0} fehlende Standard-Einstellung(en) ergänzt, {1} veraltete Einstellung(en) entfernt und {2} Legacy-Einstellung(en) konvertiert und {3} ungenutzte entfernt; Sicherung: {4}" -f $addedCount, $removedCount, $legacyMigrationCount, $unusedCount, $backupPath) -ForegroundColor Cyan
        }
        catch {
            Write-ServerUpdateUpdaterDiagnostic -Operation 'Settings migrieren' -ErrorRecord $_ -Context ([IO.Path]::GetFileName($settingsPath))
            Write-Warning "Standardwerte konnten in '$([IO.Path]::GetFileName($settingsPath))' nicht ergänzt werden. Vorhandene Einstellungen bleiben erhalten. Ursache: $($_.Exception.Message)"
        }
        finally {
            if ($temporaryPath -and (Test-Path -LiteralPath $temporaryPath -PathType Leaf)) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Eine alleinstehende alte default.settings.json war die allgemeine
    # Kundeneinstellungsdatei. Nach erfolgreicher Migration wird sie zur heute
    # verwendeten settings.json; eine bestehende settings.json bleibt unberührt.
    if ($generalSettingsPath -ieq $legacyGeneralSettingsPath -and
        (Test-Path -LiteralPath $legacyGeneralSettingsPath -PathType Leaf) -and
        -not (Test-Path -LiteralPath (Join-Path $ScriptRoot 'settings.json') -PathType Leaf)) {
        try {
            $promotedSettings = Get-Content -LiteralPath $legacyGeneralSettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($promotedSettings -isnot [System.Management.Automation.PSCustomObject] -or
                -not $promotedSettings.PSObject.Properties['UpdateSettings']) {
                throw 'Die Datei enthält keine gültige UpdateSettings-Konfiguration.'
            }
            $promotedMailProperty = $promotedSettings.PSObject.Properties['MailSettings']
            if ($promotedMailProperty -and ($promotedMailProperty.Value.PSObject.Properties['SendMail'] -or $promotedMailProperty.Value.PSObject.Properties['Subject'])) {
                throw 'Die alte Mail-Konfiguration wurde nicht vollständig migriert; die Umbenennung wird ausgelassen.'
            }
            [System.IO.File]::Move($legacyGeneralSettingsPath, (Join-Path $ScriptRoot 'settings.json'))
            Write-Host 'Die migrierte default.settings.json wurde in settings.json umbenannt.' -ForegroundColor Cyan
        }
        catch {
            Write-ServerUpdateUpdaterDiagnostic -Operation 'Legacy-Settings umbenennen' -ErrorRecord $_ -Context 'default.settings.json nach settings.json'
            Write-Warning "Die alte default.settings.json konnte nicht sicher in settings.json umbenannt werden. Sie bleibt erhalten. Ursache: $($_.Exception.Message)"
        }
    }

    # Ältere Sicherungen aus der bisherigen Ablage werden nach der Migration
    # in den separaten Ordner verschoben. Er entsteht nur, wenn Dateien existieren.
    try {
        $backupDirectory = Join-Path $ScriptRoot 'Sicherungen'
        $legacyBackupFiles = @(Get-ChildItem -LiteralPath $ScriptRoot -Filter '*.json.bak.*' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^(?:settings|.+\.settings)\.json\.bak\.' })
        if ($legacyBackupFiles.Count -gt 0) {
            New-Item -Path $backupDirectory -ItemType Directory -Force | Out-Null
            foreach ($legacyBackupFile in $legacyBackupFiles) {
                $destination = Join-Path $backupDirectory $legacyBackupFile.Name
                if (Test-Path -LiteralPath $destination -PathType Leaf) {
                    $destination = Join-Path $backupDirectory ('{0}.{1}' -f $legacyBackupFile.Name, [guid]::NewGuid().ToString('N'))
                }
                Move-Item -LiteralPath $legacyBackupFile.FullName -Destination $destination -ErrorAction Stop
            }
        }
        # Es bleiben höchstens drei automatisch erzeugte Sicherungen liegen.
        $backupFiles = @(Get-ChildItem -LiteralPath $backupDirectory -Filter '*.json.bak.*' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^(?:settings|.+\.settings)\.json\.bak\.\d{8}_\d{6}_\d{3}(?:_[a-f0-9]{8})?$' } |
            Sort-Object -Property LastWriteTimeUtc, Name -Descending)
        foreach ($oldBackup in @($backupFiles | Select-Object -Skip 3)) {
            Remove-Item -LiteralPath $oldBackup.FullName -Force -ErrorAction Stop
        }
    }
    catch {
        Write-ServerUpdateUpdaterDiagnostic -Operation 'Settings-Sicherungen bereinigen' -ErrorRecord $_ -Context 'Retention'
        Write-Warning "Alte Sicherungen der Einstellungen konnten nicht vollständig bereinigt werden. Ursache: $($_.Exception.Message)"
    }
}

function Remove-ServerUpdateLegacyRootFiles {
    param([Parameter(Mandatory)][string]$ScriptRoot)

    $legacyFiles = @{
        'WindowsUpdate.Common.psm1' = 'Module/WindowsUpdate.Common.psm1'
        'Update-ServerUpdateScripts.ps1' = 'Komponenten/Update-ServerUpdateScripts.ps1'
        'New-WindowsUpdateAdmConfig.ps1' = 'Komponenten/New-WindowsUpdateAdmConfig.ps1'
        'Setup-ClientCertificate.ps1' = 'Komponenten/Setup-ClientCertificate.ps1'
        'Install-Linux Updates.ps1' = 'Komponenten/Install-Linux Updates.ps1'
        'Install-HomeAssistant Updates.ps1' = 'Komponenten/Install-HomeAssistant Updates.ps1'
    }

    foreach ($legacyName in $legacyFiles.Keys) {
        $legacyPath = Join-Path $ScriptRoot $legacyName
        $currentPath = Join-Path $ScriptRoot ($legacyFiles[$legacyName] -replace '/', '\')
        if (-not (Test-Path -LiteralPath $legacyPath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $currentPath -PathType Leaf)) { continue }
        try { Remove-Item -LiteralPath $legacyPath -Force -ErrorAction Stop }
        catch {
            Write-ServerUpdateUpdaterDiagnostic -Operation 'Alte Skriptdatei nach Ordnerumstellung entfernen' -ErrorRecord $_ -Context $legacyPath
            Write-Warning "Veraltete Datei '$legacyName' konnte nicht entfernt werden; verwendet wird weiterhin '$($legacyFiles[$legacyName])'."
        }
    }
}

function Remove-ServerUpdateObsoleteScripts {
    param([Parameter(Mandatory)][string]$ScriptRoot)

    foreach($relativePath in @('PendingReboot.ps1','Komponenten\Test-WindowsUpdateRemoting.ps1')) {
        $obsoleteScriptPath = Join-Path $ScriptRoot $relativePath
        if (-not (Test-Path -LiteralPath $obsoleteScriptPath -PathType Leaf)) { continue }
        try {
            Remove-Item -LiteralPath $obsoleteScriptPath -Force -ErrorAction Stop
            Write-Host "Veraltetes Skript $relativePath entfernt." -ForegroundColor DarkGray
        }
        catch {
            Write-ServerUpdateUpdaterDiagnostic -Operation 'Veraltetes Skript entfernen' -ErrorRecord $_ -Context $relativePath
            Write-Warning "Veraltetes Skript $relativePath konnte nicht entfernt werden: $(Get-ServerUpdateShortError -Exception $_.Exception)"
        }
    }
}

# Schützt Klartextpasswörter vor jeder Settings-Migration, damit weder die
# geänderte Datei noch eine dabei erzeugte Sicherung ein Klartextpasswort enthält.
function Invoke-ServerUpdateScripts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [System.Collections.IDictionary]$BoundParameters = @{},
        [object[]]$RemainingArguments = @()
    )

    $scriptRoot = Split-Path -Parent $ScriptPath
    if ([IO.Path]::GetFileName($scriptRoot) -ieq 'Komponenten') { $scriptRoot = Split-Path -Parent $scriptRoot }
    $scriptName = [IO.Path]::GetFileName($ScriptPath)
    $script:ServerUpdateUpdaterScriptName = $scriptName
    $updaterLogDirectory = Join-Path $env:ProgramData 'ServerUpdateSkripte\Logs'
    $script:ServerUpdateUpdaterLogPath = Join-Path $updaterLogDirectory ("Updater_{0}_{1}.log" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd'))
    Remove-ServerUpdateUpdaterOldLogs -LogDirectory $updaterLogDirectory -ComputerName $env:COMPUTERNAME
    # Der direkte Aufruf dieses Updaters bleibt ein manueller Updateweg.
    # Automatische Aktualisierungen aus den übrigen Skripten sind abschaltbar.
    if ($scriptName -ine 'Update-ServerUpdateScripts.ps1') {
        $updateConfiguration = Get-ServerUpdateConfiguration -ScriptRoot $scriptRoot -ScriptName $scriptName
        if (-not $updateConfiguration.AutoUpdateScripts) {
            Write-Host 'Automatische Skriptupdates sind deaktiviert (UpdateSettings.AutoUpdateScripts=false); lokaler Stand wird verwendet.' -ForegroundColor Yellow
            return
        }
    }
    $repoOwner = 'heppo1990'
    $repoName = 'Server-Update-Skripte'
    $branch = 'main'
    $cacheDirectory = Join-Path $env:ProgramData 'ServerUpdateSkripte'
    $cachePath = Join-Path $cacheDirectory 'UpdateCache.json'
    # Immer frisch abfragen: ein in dieser PowerShell-Sitzung gesetzter
    # Prozess-Environmentwert kann nach einem GitHub-Push veraltet sein.
    $latestCommit = ''
    $restartRequired = $false

    try {
        $feedUrl = "https://github.com/$repoOwner/$repoName/commits/$branch.atom"
        $feed = Invoke-ServerUpdateGitHubRequest -Description 'Commitfeed' -Request {
            Invoke-WebRequest -Uri $feedUrl -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
        }
        $commitMatch = [regex]::Match([string]$feed.Content, '::Commit/([0-9a-f]{40})')
        if (-not $commitMatch.Success) { throw 'Die aktuelle Commit-ID konnte nicht aus dem GitHub-Feed gelesen werden.' }
        $latestCommit = $commitMatch.Groups[1].Value

        $manifestCommit = ''
        $repositoryBlobs = @{}
        if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
            try {
                $existingCache = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                $manifestCommit = [string]$existingCache.ManifestCommit
                if ($existingCache.RepositoryBlobs) {
                    foreach ($property in $existingCache.RepositoryBlobs.PSObject.Properties) {
                        $repositoryBlobs[$property.Name] = [string]$property.Value
                    }
                }
            }
            catch {
                Write-ServerUpdateUpdaterDiagnostic -Operation 'Update-Cache lesen' -ErrorRecord $_ -Context $cachePath
                $repositoryBlobs = @{}
            }
        }

        if ($manifestCommit -ne $latestCommit -or $repositoryBlobs.Count -eq 0) {
            $headers = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = 'Server-Update-Skripte-Updater' }
            $treeUrl = "https://api.github.com/repos/$repoOwner/$repoName/git/trees/$latestCommit`?recursive=1"
            try {
            $treeResponse = Invoke-ServerUpdateGitHubRequest -Description 'Dateiliste' -Request {
                Invoke-RestMethod -Uri $treeUrl -Headers $headers -TimeoutSec 20 -ErrorAction Stop
            }
            if ($treeResponse.truncated) { throw 'GitHub lieferte eine unvollständige Dateiliste.' }
            $repositoryBlobs = @{}
            foreach ($item in @($treeResponse.tree | Where-Object { $_.type -eq 'blob' })) {
                $repositoryBlobs[[string]$item.path] = [string]$item.sha
            }
            if ($repositoryBlobs.Count -eq 0) { throw 'Die Dateiliste des Repositorys ist leer.' }
            } catch {
                Write-ServerUpdateUpdaterDiagnostic -Operation 'GitHub-Dateiliste: Commitarchiv verwenden' -ErrorRecord $_
                Write-Host 'GitHub-API nicht verfügbar; Dateiliste wird aus dem festen Commitarchiv ermittelt.' -ForegroundColor DarkGray
                $repositoryBlobs = Get-ServerUpdateRepositoryBlobsWithoutApi -Commit $latestCommit
            }
            $manifestCommit = $latestCommit
        }

        $requiredFiles = Get-ServerUpdateRequiredFiles -ScriptRoot $scriptRoot -ScriptPath $ScriptPath -RepositoryBlobs $repositoryBlobs -BoundParameters $BoundParameters
        $isConnectionOnlyRun = (@($BoundParameters.Keys) -contains 'ConnectionOnly') -and [bool]$BoundParameters['ConnectionOnly']

        $filesToFetch = @($requiredFiles | Where-Object {
            $localPath = Join-Path $scriptRoot $_.Path
            (Get-ServerUpdateGitBlobSha1 -Path $localPath) -ne $_.Sha
        })
        if ($filesToFetch.Count -eq 0) {
            Remove-ServerUpdateLegacyRootFiles -ScriptRoot $scriptRoot
            Remove-ServerUpdateObsoleteScripts -ScriptRoot $scriptRoot
            if (-not $isConnectionOnlyRun) { Update-ServerUpdateSettingsDefaults -ScriptRoot $scriptRoot }
            try {
                New-Item -Path $cacheDirectory -ItemType Directory -Force | Out-Null
                [PSCustomObject]@{ ManifestCommit = $manifestCommit; RepositoryBlobs = $repositoryBlobs } |
                    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cachePath -Encoding UTF8 -Force
            }
            catch {
                Write-ServerUpdateUpdaterDiagnostic -Operation 'Update-Metadaten speichern' -ErrorRecord $_ -Context $cachePath
                Write-Warning 'Update-Metadaten konnten nicht lokal gespeichert werden; beim nächsten Lauf wird erneut geprüft.'
            }
            if ($scriptName -eq 'Update-ServerUpdateScripts.ps1') {
                Write-Host 'Alle benötigten Skriptdateien sind bereits aktuell. Die Settings wurden geprüft und gegebenenfalls migriert.' -ForegroundColor Green
            }
            return
        }

        $temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) ('ServerUpdateSkripte-' + [guid]::NewGuid().ToString('N'))
        $stageDirectory = Join-Path $temporaryDirectory 'stage'
        $backupDirectory = Join-Path $temporaryDirectory 'backup'
        New-Item -Path $stageDirectory -ItemType Directory -Force | Out-Null
        New-Item -Path $backupDirectory -ItemType Directory -Force | Out-Null
        $changedFiles = [System.Collections.Generic.List[string]]::new()

        try {
            foreach ($file in $filesToFetch) {
                $relativePath = $file.Path
                $encodedPath = (($relativePath -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
                $sourceUrl = "https://raw.githubusercontent.com/$repoOwner/$repoName/$latestCommit/$encodedPath"
                $stagePath = Join-Path $stageDirectory $relativePath
                $stageParent = Split-Path -Parent $stagePath
                if (-not (Test-Path -LiteralPath $stageParent -PathType Container)) {
                    New-Item -Path $stageParent -ItemType Directory -Force | Out-Null
                }
                Invoke-ServerUpdateGitHubRequest -Description "Datei '$relativePath'" -Request {
                    Invoke-WebRequest -Uri $sourceUrl -UseBasicParsing -TimeoutSec 30 -OutFile $stagePath -ErrorAction Stop
                } | Out-Null
                if (-not (Test-Path -LiteralPath $stagePath -PathType Leaf)) {
                    throw "GitHub lieferte keine gültige Datei für '$relativePath'."
                }
                if ((Get-ServerUpdateGitBlobSha1 -Path $stagePath) -ne $file.Sha) {
                    throw "Die heruntergeladene Datei '$relativePath' stimmt nicht mit dem GitHub-Hash überein."
                }

                $localPath = Join-Path $scriptRoot $relativePath
                if ((Get-ServerUpdateGitBlobSha1 -Path $localPath) -ne $file.Sha) {
                    $changedFiles.Add($relativePath)
                }
            }

            foreach ($relativePath in $changedFiles) {
                $localPath = Join-Path $scriptRoot $relativePath
                if (Test-Path -LiteralPath $localPath -PathType Leaf) {
                    $backupPath = Join-Path $backupDirectory $relativePath
                    $backupParent = Split-Path -Parent $backupPath
                    if (-not (Test-Path -LiteralPath $backupParent -PathType Container)) {
                        New-Item -Path $backupParent -ItemType Directory -Force | Out-Null
                    }
                    Copy-Item -LiteralPath $localPath -Destination $backupPath -Force -ErrorAction Stop
                }
            }

            try {
                foreach ($relativePath in $changedFiles) {
                    $localPath = Join-Path $scriptRoot $relativePath
                    $localDirectory = Split-Path -Parent $localPath
                    if (-not (Test-Path -LiteralPath $localDirectory -PathType Container)) {
                        New-Item -Path $localDirectory -ItemType Directory -Force | Out-Null
                    }
                    Copy-Item -LiteralPath (Join-Path $stageDirectory $relativePath) -Destination $localPath -Force -ErrorAction Stop
                }
                if (-not $isConnectionOnlyRun) { Update-ServerUpdateSettingsDefaults -ScriptRoot $scriptRoot }
                Remove-ServerUpdateLegacyRootFiles -ScriptRoot $scriptRoot
                Remove-ServerUpdateObsoleteScripts -ScriptRoot $scriptRoot
            }
            catch {
                Write-ServerUpdateUpdaterDiagnostic -Operation 'Skriptdateien austauschen' -ErrorRecord $_ -Context ($changedFiles -join ', ')
                foreach ($relativePath in $changedFiles) {
                    $localPath = Join-Path $scriptRoot $relativePath
                    $backupPath = Join-Path $backupDirectory $relativePath
                    if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
                        try { Copy-Item -LiteralPath $backupPath -Destination $localPath -Force -ErrorAction Stop }
                        catch {
                            Write-ServerUpdateUpdaterDiagnostic -Operation 'Skriptdatei nach Updatefehler wiederherstellen' -ErrorRecord $_ -Context "RelativeDatei=$relativePath; Sicherung=$backupPath; Ziel=$localPath"
                            Write-Warning "Rollback für '$relativePath' fehlgeschlagen; Details stehen im Updater-Protokoll."
                        }
                    }
                    elseif (Test-Path -LiteralPath $localPath -PathType Leaf) {
                        try { Remove-Item -LiteralPath $localPath -Force -ErrorAction Stop }
                        catch {
                            Write-ServerUpdateUpdaterDiagnostic -Operation 'Neu hinzugefügte Skriptdatei nach Updatefehler entfernen' -ErrorRecord $_ -Context "RelativeDatei=$relativePath; Ziel=$localPath"
                            Write-Warning "Neue Datei '$relativePath' konnte beim Rollback nicht entfernt werden; Details stehen im Updater-Protokoll."
                        }
                    }
                }
                throw
            }

            try {
                New-Item -Path $cacheDirectory -ItemType Directory -Force | Out-Null
                [PSCustomObject]@{
                    ManifestCommit = $manifestCommit
                    RepositoryBlobs = $repositoryBlobs
                } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cachePath -Encoding UTF8 -Force
            }
            catch {
                Write-ServerUpdateUpdaterDiagnostic -Operation 'Update-Metadaten speichern' -ErrorRecord $_ -Context $cachePath
                Write-Warning 'Update-Metadaten konnten nicht lokal gespeichert werden; beim nächsten Lauf wird erneut geprüft.'
            }
        }
        finally {
            $cleanupError = $null
            for ($cleanupAttempt = 1; $cleanupAttempt -le 5; $cleanupAttempt++) {
                try {
                    if (Test-Path -LiteralPath $temporaryDirectory) {
                        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction Stop
                    }
                    if (-not (Test-Path -LiteralPath $temporaryDirectory)) {
                        $cleanupError = $null
                        break
                    }
                    throw [IO.IOException]::new("Temporäres Verzeichnis ist nach Bereinigungsversuch $cleanupAttempt weiterhin vorhanden.")
                }
                catch {
                    $cleanupError = $_
                    if ($cleanupAttempt -lt 5) { Start-Sleep -Milliseconds 400 }
                }
            }

            if ($cleanupError) {
                $remainingItems = @()
                try {
                    if (Test-Path -LiteralPath $temporaryDirectory -PathType Container) {
                        $remainingItems = @(Get-ChildItem -LiteralPath $temporaryDirectory -Force -Recurse -ErrorAction Stop |
                            Select-Object -ExpandProperty FullName)
                    }
                }
                catch { $remainingItems = @("Inventar fehlgeschlagen: $($_.Exception.Message)") }
                $cleanupContext = "Pfad=$temporaryDirectory; Versuche=5; VerbliebeneEinträge=$($remainingItems -join '; ')"
                Write-ServerUpdateUpdaterDiagnostic -Operation 'Temporäre Updater-Dateien bereinigen' -ErrorRecord $cleanupError -Context $cleanupContext
                Write-Warning 'Temporäre Updater-Dateien konnten nicht vollständig bereinigt werden; Details stehen im Updater-Protokoll.'
            }
        }

        $restartRequired = $changedFiles.Count -gt 0
    }
    catch {
        $shortCause = Get-ServerUpdateShortError -Exception $_.Exception
        Write-ServerUpdateUpdaterDiagnostic -Operation 'Automatische Skriptaktualisierung' -ErrorRecord $_ -Context "Lokaler Stand bleibt aktiv; $shortCause"
        Write-Warning "Automatische Skriptaktualisierung fehlgeschlagen; lokaler Stand wird verwendet. Ursache: $shortCause"
    }

    if ($restartRequired) {
        Write-Host ''
        Write-Host ("Skript-Update aus GitHub übernommen ({0} benötigte Datei(en)); starte mit aktualisiertem Stand neu." -f $changedFiles.Count) -ForegroundColor Cyan

        # Der Updater kann sich selbst aus der alten Ablage im Repository-Root
        # nach Komponenten verschieben. Die Legacy-Datei wird anschließend
        # entfernt; für den Neustart muss dann der neue kanonische Pfad gelten.
        $restartScriptPath = $ScriptPath
        if (-not (Test-Path -LiteralPath $restartScriptPath -PathType Leaf) -and
            $scriptName -ieq 'Update-ServerUpdateScripts.ps1') {
            $movedUpdaterPath = Join-Path $scriptRoot 'Komponenten\Update-ServerUpdateScripts.ps1'
            if (Test-Path -LiteralPath $movedUpdaterPath -PathType Leaf) {
                $restartScriptPath = $movedUpdaterPath
            }
        }
        if (-not (Test-Path -LiteralPath $restartScriptPath -PathType Leaf)) {
            throw "Der aktualisierte Einstiegspunkt '$scriptName' wurde am ursprünglichen und am erwarteten neuen Pfad nicht gefunden."
        }

        # Ein SYSTEM-Aufgabenlauf soll nach dem Austausch nicht vom erneuten
        # Aufruf der Skriptdatei im selben PowerShell-Prozess abhängen. Eine
        # frische Instanz lädt garantiert die ersetzte Datei; -Wait hält den
        # Aufgabenlauf bis zum Abschluss des eigentlichen Checks offen.
        $isSystemRun = $false
        try {
            $isSystemRun = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq 'S-1-5-18'
        }
        catch {
            Write-ServerUpdateUpdaterDiagnostic -Operation 'SYSTEM-Ausführungskontext nach Skriptupdate ermitteln' -ErrorRecord $_ -Context 'Der aktualisierte Check wird im aktuellen Prozess fortgesetzt, da der Ausführungskontext nicht sicher bestimmt werden konnte.'
            Write-Warning 'Ausführungskontext konnte nicht bestimmt werden; der aktualisierte Check wird im aktuellen Prozess fortgesetzt. Details stehen im Updater-Protokoll.'
        }
        if ($isSystemRun -and $scriptName -ieq 'Check-ServersUpdates.ps1') {
            try {
                $powerShellExecutable = (Get-Process -Id $PID -ErrorAction Stop).Path
                if ([string]::IsNullOrWhiteSpace($powerShellExecutable) -or -not (Test-Path -LiteralPath $powerShellExecutable -PathType Leaf)) {
                    throw 'Der Pfad der aktuell laufenden PowerShell konnte nicht ermittelt werden.'
                }

                $restartArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $restartScriptPath
                if ((@($BoundParameters.Keys) -contains 'TestMail') -and [bool]$BoundParameters['TestMail']) {
                    $restartArguments += ' -TestMail'
                }
                $restartProcess = Start-Process -FilePath $powerShellExecutable `
                    -ArgumentList $restartArguments `
                    -WindowStyle Hidden `
                    -Wait `
                    -PassThru `
                    -ErrorAction Stop
                Write-Host "Der aktualisierte Aufgabencheck ist beendet (Exitcode: $($restartProcess.ExitCode))."
                exit ([int]$restartProcess.ExitCode)
            }
            catch {
                Write-ServerUpdateUpdaterDiagnostic -Operation 'SYSTEM-Check nach Skriptupdate neu starten' -ErrorRecord $_ -Context $restartScriptPath
                throw "Skriptdateien wurden aktualisiert, aber der SYSTEM-Check konnte nicht neu gestartet werden: $($_.Exception.Message)"
            }
        }

        $global:LASTEXITCODE = 0
        & $restartScriptPath @BoundParameters @RemainingArguments
        $scriptExitCode = 0
        if (Test-Path variable:global:LASTEXITCODE) { $scriptExitCode = [int]$global:LASTEXITCODE }
        exit $scriptExitCode
    }

    # Nur das Installationsskript prüft PS7 über Windows PowerShell 5.1.
    # Das schützt den laufenden Updateprozess vor einem Austausch der PS7-Dateien.
    if ($scriptName -eq 'Install-ServersUpdates.ps1' -and
        $PSVersionTable.PSEdition -eq 'Core' -and
        $env:SERVER_UPDATE_POWERSHELL7_CHECKED -ne '1') {
        $windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $windowsPowerShell -PathType Leaf) {
            $restartArguments = [System.Collections.Generic.List[string]]::new()
            if ((@($BoundParameters.Keys) -contains 'DebugMode') -and [bool]$BoundParameters['DebugMode']) { $restartArguments.Add('-DebugMode') }
            if (@($BoundParameters.Keys) -contains 'TargetComputer') {
                $restartArguments.Add('-TargetComputer')
                foreach ($target in @($BoundParameters['TargetComputer'])) { $restartArguments.Add([string]$target) }
            }
            if ((@($BoundParameters.Keys) -contains 'TestDeferredMail') -and [bool]$BoundParameters['TestDeferredMail']) { $restartArguments.Add('-TestDeferredMail') }

            $statusPath = Join-Path ([IO.Path]::GetTempPath()) ('ServerUpdate-PowerShell7-' + [guid]::NewGuid().ToString('N') + '.json')
            $environmentNames = @(
                'SERVER_UPDATE_BOOTSTRAP_SCRIPT_PATH',
                'SERVER_UPDATE_BOOTSTRAP_STATUS_PATH',
                'SERVER_UPDATE_BOOTSTRAP_ARGUMENTS_JSON'
            )
            $previousEnvironment = @{}
            foreach ($name in $environmentNames) { $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
            try {
                $env:SERVER_UPDATE_BOOTSTRAP_SCRIPT_PATH = $ScriptPath
                $env:SERVER_UPDATE_BOOTSTRAP_STATUS_PATH = $statusPath
                $env:SERVER_UPDATE_BOOTSTRAP_ARGUMENTS_JSON = ConvertTo-Json -InputObject @($restartArguments.ToArray()) -Compress

                # Der Vorlauf läuft direkt in Windows PowerShell 5.1 und liegt nicht als zusätzliche Datei im Repository.
                $bootstrapSource = @'
$ErrorActionPreference = 'Stop'
$statusPath = $env:SERVER_UPDATE_BOOTSTRAP_STATUS_PATH
$noUpdateExitCodes = @(-1978335188, -1978335189, -1978335192)
$chocoPath = 'C:\ProgramData\chocolatey\bin\choco.exe'

function Invoke-WingetRepair {
    param([string]$ServerCaption)
    if ($ServerCaption -notmatch 'Windows Server (2019|2022)') {
        throw "Die WinGet-Reparatur ist nur für Windows Server 2019 und 2022 vorgesehen (erkannt: $ServerCaption)."
    }
    $commonModule = Join-Path (Join-Path (Split-Path -Parent $env:SERVER_UPDATE_BOOTSTRAP_SCRIPT_PATH) 'Module') 'WindowsUpdate.Common.psm1'
    if (-not (Test-Path -LiteralPath $commonModule -PathType Leaf)) { throw 'WindowsUpdate.Common.psm1 für die WinGet-Reparatur fehlt.' }
    Import-Module -Name $commonModule -Force -ErrorAction Stop
    if (-not (Update-WinGetClientModule)) { throw 'Microsoft.WinGet.Client konnte nicht installiert oder aktualisiert werden.' }
    $repair = Repair-WindowsUpdateWinGetPackageManager
    Write-Host "WinGet repariert ($($repair.WinGetVersion)); App Installer $($repair.AppInstallerVersion) für aktuellen Benutzer registriert."
}

function Invoke-PowerShellWingetUpdateCheck {
    $scriptRoot = Split-Path -Parent $env:SERVER_UPDATE_BOOTSTRAP_SCRIPT_PATH
    $commonModulePath = Join-Path $scriptRoot 'Module\WindowsUpdate.Common.psm1'
    if (-not (Test-Path -LiteralPath $commonModulePath -PathType Leaf)) { throw 'WindowsUpdate.Common.psm1 fehlt; das WinGet-Modul kann nicht verwendet werden.' }
    $commonModuleLiteral = "'" + $commonModulePath.Replace("'", "''") + "'"
    $checkSource = @(
        '$ErrorActionPreference = ''Stop'''
        '$commonModulePath = __COMMON_MODULE_PATH__'
        'Import-Module -Name $commonModulePath -Force -ErrorAction Stop'
        'if (-not (Update-WinGetClientModule)) { throw ''Microsoft.WinGet.Client konnte nicht bereitgestellt werden.'' }'
        '$null = Register-WindowsUpdateWinGetAppInstallerForCurrentUser'
        'Import-Module Microsoft.WinGet.Client -ErrorAction Stop'
        '$updates = @(Get-WinGetPackage -Id ''Microsoft.PowerShell'' -Source winget -MatchOption EqualsCaseInsensitive -ErrorAction Stop | Where-Object { $_.IsUpdateAvailable })'
        'if ($updates.Count -eq 0) { [pscustomobject]@{ State = ''NoUpdate''; Output = ''Kein PowerShell-7-Update verfügbar.'' } | ConvertTo-Json -Compress; return }'
        '$version = [string]($updates[0].AvailableVersions | Select-Object -First 1)'
        '$updateResult = @(Update-WinGetPackage -Id ''Microsoft.PowerShell'' -Source winget -Version $version -MatchOption EqualsCaseInsensitive -Mode Silent -Confirm:$false -ErrorAction Stop)'
        'if ($updateResult.Count -eq 0 -or [string]$updateResult[-1].Status -ne ''Ok'') { throw "Update-WinGetPackage meldete keinen erfolgreichen Abschluss (Status: $([string]$updateResult[-1].Status))." }'
        '[pscustomobject]@{ State = ''Updated''; Output = "PowerShell 7 wurde auf Version $version aktualisiert." } | ConvertTo-Json -Compress'
    ) -join "`n"
    $checkSource = $checkSource.Replace('__COMMON_MODULE_PATH__', $commonModuleLiteral)
    # Microsoft.WinGet.Client benötigt hier Windows PowerShell 5.1 (WinRT/COM).
    # Eine frische PS5-Instanz ist daher auch beim normalen Update-Check Pflicht.
    $shellPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $shellPath -PathType Leaf)) {
        return [PSCustomObject]@{ ExitCode = 1; Output = 'Windows PowerShell 5.1 wurde nicht gefunden.'; State = 'Error' }
    }
    $childSource = "try {`n$checkSource`n} catch { [pscustomobject]@{ State = 'Error'; Output = (`$_.Exception.Message -replace '\s+', ' ').Trim() } | ConvertTo-Json -Compress }"
    $encodedChild = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childSource))
    $rawOutput = @(& $shellPath -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedChild 2>&1)
    $jsonLine = @($rawOutput | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^\s*\{.*"State"\s*:' } | Select-Object -Last 1)
    if ($jsonLine.Count -eq 0) { return [PSCustomObject]@{ ExitCode = 1; Output = (($rawOutput -join ' ') -replace '\s+', ' ').Trim(); State = 'Error' } }
    try { $result = $jsonLine[0] | ConvertFrom-Json -ErrorAction Stop }
    catch {
        $rawResponse = (($rawOutput | ForEach-Object { [string]$_ }) -join [Environment]::NewLine)
        if ($rawResponse.Length -gt 4000) { $rawResponse = $rawResponse.Substring(0, 4000) + ' … [gekürzt]' }
        Write-ServerUpdateUpdaterDiagnostic -Operation 'WinGet-Ergebnis der PowerShell-Vorabprüfung auswerten' -ErrorRecord $_ -Context "Ungültige JSON-Rückgabe aus Windows PowerShell 5.1. Ausgabe: $rawResponse"
        return [PSCustomObject]@{ ExitCode = 1; Output = 'Ungültige Rückgabe von Microsoft.WinGet.Client; Details stehen im Updater-Protokoll.'; State = 'Error' }
    }
    $exitCode = if ($result.State -eq 'NoUpdate') { -1978335189 } elseif ($result.State -eq 'Updated') { 0 } else { 1 }
    return [PSCustomObject]@{ ExitCode = $exitCode; Output = [string]$result.Output; State = [string]$result.State }
}

try {
    $serverCaption = ''
    try {
        $serverCaption = [string](Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).Caption
    }
    catch {
        Write-ServerUpdateUpdaterDiagnostic -Operation 'Betriebssystem vor WinGet-Reparatur ermitteln' -ErrorRecord $_ -Context 'Reparaturfreigabe nur für Windows Server 2019/2022; automatische Reparatur wird bei unbekannter Version ausgelassen.'
        Write-Warning 'Betriebssystem konnte nicht erkannt werden; WinGet-Reparatur wird vorsorglich ausgelassen. Details stehen im Updater-Protokoll.'
    }
    $wingetRepairSupported = $serverCaption -match 'Windows Server (2019|2022)'
    Write-Host 'Prüfe mit Microsoft.WinGet.Client unter Windows PowerShell 5.1 auf ein PowerShell-7-Update ...'
    $wingetCheck = Invoke-PowerShellWingetUpdateCheck
    $packageOutput = $wingetCheck.Output
    $packageExitCode = $wingetCheck.ExitCode
    if ($packageExitCode -in $noUpdateExitCodes) { exit 0 }
    if ($packageExitCode -ne 0 -and $wingetRepairSupported) {
        Write-Warning "WinGet-Modulprüfung für PowerShell 7 fehlgeschlagen (Exitcode $packageExitCode); repariere WinGet auf $serverCaption und wiederhole die Prüfung."
        Invoke-WingetRepair -ServerCaption $serverCaption
        # Nach der Reparatur eine frische Windows-PowerShell-5.1-Instanz starten,
        # damit aktualisierte App-Installer-Registrierungen neu eingelesen werden.
        $wingetCheck = Invoke-PowerShellWingetUpdateCheck
        $packageOutput = $wingetCheck.Output
        $packageExitCode = $wingetCheck.ExitCode
        if ($packageExitCode -in $noUpdateExitCodes) { exit 0 }
    }
    if ($packageExitCode -ne 0 -and (Test-Path -LiteralPath $chocoPath -PathType Leaf)) {
        Write-Host 'Winget ist nicht installiert; prüfe mit Windows PowerShell 5.1 Chocolatey auf ein PowerShell-7-Update ...'
        $outdatedOutput = & $chocoPath outdated --limit-output 2>&1
        $chocoExitCode = $LASTEXITCODE
        if ($chocoExitCode -ne 0) {
            Write-Warning "Chocolatey konnte nicht auf veraltete Pakete prüfen (Exitcode $chocoExitCode). Der Installationslauf wird fortgesetzt. $($outdatedOutput | Out-String)"
            exit 0
        }
        $powerShellUpdateAvailable = @($outdatedOutput | Where-Object { ([string]$_).Trim() -match '^powershell-core\|' }).Count -gt 0
        if (-not $powerShellUpdateAvailable) { exit 0 }
        $packageOutput = & $chocoPath upgrade powershell-core --yes --no-progress 2>&1
        $packageExitCode = $LASTEXITCODE
        if ($packageExitCode -ne 0) {
            Write-Warning "PowerShell-7-Update mit Chocolatey fehlgeschlagen (Exitcode $packageExitCode). Der Installationslauf wird fortgesetzt. $($packageOutput | Out-String)"
            exit 0
        }
    }
    elseif ($packageExitCode -ne 0) {
        Write-Warning "PowerShell-7-Update konnte mit Microsoft.WinGet.Client nicht geprüft werden (Exitcode $packageExitCode). Der Installationslauf wird fortgesetzt. $($packageOutput | Out-String)"
        exit 0
    }

    $pwshCommand = Get-Command -Name 'pwsh.exe' -ErrorAction SilentlyContinue
    if (-not $pwshCommand) { throw 'Nach dem Paketupdate wurde pwsh.exe nicht gefunden.' }
    $continuationSource = @(
        '$ErrorActionPreference = ''Stop'''
        '$scriptArguments = @(ConvertFrom-Json -InputObject $env:SERVER_UPDATE_BOOTSTRAP_ARGUMENTS_JSON -ErrorAction Stop)'
        '$env:SERVER_UPDATE_POWERSHELL7_CHECKED = ''1'''
        '& $env:SERVER_UPDATE_BOOTSTRAP_SCRIPT_PATH @scriptArguments'
        'if ($null -ne $LASTEXITCODE) { exit ([int]$LASTEXITCODE) }'
        'exit 0'
    ) -join "`n"
    $encodedContinuation = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($continuationSource))
    Write-Host 'PowerShell 7 wurde aktualisiert; starte den Installationslauf in einem sichtbaren Fenster mit der aktualisierten Version neu.'
    # Nur dieser Fortsetzungslauf ist sichtbar. Der PS7-Updatevorlauf selbst
    # läuft weiter im verborgenen Bootstrap-Prozess.
    $continuationProcess = Start-Process -FilePath $pwshCommand.Source `
        -ArgumentList @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$encodedContinuation) `
        -Wait -PassThru -WindowStyle Normal -ErrorAction Stop
    $scriptExitCode = [int]$continuationProcess.ExitCode
    Set-Content -LiteralPath $statusPath -Value (@{ Restarted = $true; ExitCode = $scriptExitCode } | ConvertTo-Json -Compress) -Encoding UTF8 -Force
}
catch {
    Write-Warning "PS7-Aktualisierung vor dem Installationslauf fehlgeschlagen; vorhandener Lauf wird fortgesetzt. Ursache: $($_.Exception.Message)"
}
'@
                $encodedBootstrap = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($bootstrapSource))
                $bootstrapOutputRoot = Join-Path ([IO.Path]::GetTempPath()) ('ServerUpdate-PowerShell7-{0}' -f [guid]::NewGuid().ToString('N'))
                $bootstrapStdoutPath = Join-Path $bootstrapOutputRoot 'stdout.txt'
                $bootstrapStderrPath = Join-Path $bootstrapOutputRoot 'stderr.txt'
                try {
                    New-Item -ItemType Directory -Path $bootstrapOutputRoot -Force -ErrorAction Stop | Out-Null
                    $bootstrapProcess = Start-Process -FilePath $windowsPowerShell `
                        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedBootstrap) `
                        -Wait -PassThru -WindowStyle Hidden `
                        -RedirectStandardOutput $bootstrapStdoutPath -RedirectStandardError $bootstrapStderrPath -ErrorAction Stop
                    $bootstrapStdout = if (Test-Path -LiteralPath $bootstrapStdoutPath -PathType Leaf) { @(Get-Content -LiteralPath $bootstrapStdoutPath -ErrorAction Stop) } else { @() }
                    $bootstrapStderr = if (Test-Path -LiteralPath $bootstrapStderrPath -PathType Leaf) { @(Get-Content -LiteralPath $bootstrapStderrPath -ErrorAction Stop) } else { @() }
                    $restartMarker = 'PowerShell 7 wurde aktualisiert; starte Install-ServersUpdates.ps1 mit der aktualisierten Version neu.'
                    $restartMarkerIndex = [Array]::IndexOf([string[]]$bootstrapStdout, $restartMarker)
                    $preflightStdout = if ($restartMarkerIndex -ge 0) { @($bootstrapStdout | Select-Object -First ($restartMarkerIndex + 1)) } else { @($bootstrapStdout) }
                    Write-ServerUpdateUpdaterOutput -Phase 'PS7-Vorabprüfung' -Stream 'stdout' -Text ($preflightStdout -join [Environment]::NewLine)
                    Write-ServerUpdateUpdaterOutput -Phase 'PS7-Vorabprüfung' -Stream 'stderr' -Text ($bootstrapStderr -join [Environment]::NewLine)

                    foreach ($line in $preflightStdout) {
                        $text = [string]$line
                        if ($text -match '^(Prüfe mit Microsoft\.WinGet\.Client|WinGet ist nicht installiert; prüfe mit Windows PowerShell 5\.1 Chocolatey|PowerShell 7 wurde aktualisiert; starte Install-ServersUpdates)') {
                            Write-Host $text
                        }
                    }
                    $preflightWarning = @($preflightStdout + $bootstrapStderr | Where-Object { ([string]$_) -match '(?i)(WARNUNG|WARNING|FEHLER|ERROR|failed|fehlgeschlagen|Exception)' }).Count -gt 0
                    if ($preflightWarning -or $bootstrapProcess.ExitCode -ne 0) {
                        Write-Warning 'PowerShell-7-Vorabprüfung meldete einen Fehler; der Installationslauf wird fortgesetzt. Details stehen im Updater-Protokoll.'
                    }
                    if ($restartMarkerIndex -ge 0 -and $restartMarkerIndex + 1 -lt $bootstrapStdout.Count) {
                        foreach ($line in $bootstrapStdout[($restartMarkerIndex + 1)..($bootstrapStdout.Count - 1)]) { Write-Host ([string]$line) }
                    }
                }
                finally {
                    Remove-Item -LiteralPath $bootstrapOutputRoot -Recurse -Force -ErrorAction SilentlyContinue
                }
                if (Test-Path -LiteralPath $statusPath -PathType Leaf) {
                    $restartStatus = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                    if ($restartStatus.Restarted) { exit ([int]$restartStatus.ExitCode) }
                }
            }
            catch {
                Write-Warning "PS7-Aktualisierungsprüfung mit Windows PowerShell 5.1 fehlgeschlagen; Installationslauf wird fortgesetzt. Ursache: $($_.Exception.Message)"
            }
            finally {
                foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name], 'Process') }
                Remove-Item -LiteralPath $statusPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Get-ServerUpdateShortError {
    param([Parameter(Mandatory)][System.Exception]$Exception)

    $message = [string]$Exception.Message
    if ($message -match '(?i)(übertragungsverbindung|remotehost geschlossen|connection.*closed|forcibly closed|unable to read data)') {
        return 'GitHub hat die Verbindung während der Übertragung geschlossen.'
    }
    if ($message -match '(?i)(timeout|zeitüberschreitung|operation has timed out)') {
        return 'Zeitüberschreitung bei der Verbindung zu GitHub.'
    }
    $message = ([string]($message -split "`r?`n")[0]).Trim()
    $message = [regex]::Replace($message, '\s+', ' ')
    if ($message.Length -gt 180) { $message = $message.Substring(0, 177) + '...' }
    if ([string]::IsNullOrWhiteSpace($message)) { return 'Unbekannter Netzwerkfehler.' }
    return $message
}

function Remove-ServerUpdateUpdaterOldLogs {
    param([Parameter(Mandatory)][string]$LogDirectory, [Parameter(Mandatory)][string]$ComputerName)
    try {
        if (-not (Test-Path -LiteralPath $LogDirectory -PathType Container)) { return }
        $pattern = 'Updater_{0}_*.log' -f [WildcardPattern]::Escape($ComputerName)
        $oldLogs = @(Get-ChildItem -LiteralPath $LogDirectory -File -Filter $pattern -ErrorAction Stop |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip 13)
        foreach ($oldLog in $oldLogs) { Remove-Item -LiteralPath $oldLog.FullName -Force -ErrorAction Stop }
    }
    catch {
        Write-Verbose "Ältere Updater-Protokolle konnten nicht vollständig bereinigt werden: $($_.Exception.Message)"
    }
}

function Write-ServerUpdateUpdaterDiagnostic {
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [string]$Context
    )

    if ([string]::IsNullOrWhiteSpace([string]$script:ServerUpdateUpdaterLogPath)) { return }
    try {
        $logDirectory = Split-Path -Parent $script:ServerUpdateUpdaterLogPath
        if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
            New-Item -Path $logDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }
        $details = @(
            "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [ERROR] Updater: $Operation"
            "Target: $script:ServerUpdateUpdaterScriptName"
            "Context: $Context"
            "ErrorId: $($ErrorRecord.FullyQualifiedErrorId)"
            "Category: $($ErrorRecord.CategoryInfo)"
            "Position: $($ErrorRecord.InvocationInfo.PositionMessage)"
            "ScriptStackTrace: $($ErrorRecord.ScriptStackTrace)"
            "Exception: $($ErrorRecord.Exception.ToString())"
            ''
        ) -join [Environment]::NewLine
        Add-Content -LiteralPath $script:ServerUpdateUpdaterLogPath -Value $details -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        Write-Verbose "Updater-Diagnose konnte nicht in Datei geschrieben werden: $($_.Exception.Message)"
    }
}

function Write-ServerUpdateUpdaterOutput {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Stream,
        [AllowEmptyString()][string]$Text
    )

    if ([string]::IsNullOrWhiteSpace([string]$script:ServerUpdateUpdaterLogPath)) { return }
    try {
        $logDirectory = Split-Path -Parent $script:ServerUpdateUpdaterLogPath
        if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
            New-Item -Path $logDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }
        foreach ($line in ($Text -split "`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $entry = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [INFO] $Phase [$Stream] $line"
            Add-Content -LiteralPath $script:ServerUpdateUpdaterLogPath -Value $entry -Encoding UTF8 -ErrorAction Stop
        }
    }
    catch {
        Write-Verbose "Updater-Ausgabe konnte nicht protokolliert werden: $($_.Exception.Message)"
    }
}

function Invoke-ServerUpdateGitHubRequest {
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][scriptblock]$Request
    )

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            return & $Request
        }
        catch {
            $errorRecord = $_
            $shortCause = Get-ServerUpdateShortError -Exception $errorRecord.Exception
            $connectionReset = $false
            for ($exception = $errorRecord.Exception; $null -ne $exception; $exception = $exception.InnerException) {
                if ($exception -is [System.Net.Sockets.SocketException] -and
                    $exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::ConnectionReset) {
                    $connectionReset = $true
                    $shortCause = 'HTTPS-Verbindung wurde zurückgesetzt'
                    break
                }
            }
            $retryDelay = if (-not $connectionReset) { 30 } elseif ($attempt -eq 1) { 2 } else { 5 }
            $transient = $connectionReset -or $errorRecord.Exception.Message -match '(?i)(übertragungsverbindung|remotehost|connection|verbindung|timeout|zeitüberschreitung|temporar|429|\b5\d\d\b|unable to read data)'
            $context = "Versuch $attempt/3"
            if ($transient -and $attempt -lt 3) { $context += ", Wiederholung in $retryDelay Sekunden" }
            Write-ServerUpdateUpdaterDiagnostic -Operation "GitHub-$Description" -ErrorRecord $errorRecord -Context $context
            if (-not $transient -or $attempt -ge 3) {
                throw "GitHub-$Description nach $attempt Versuch(en) fehlgeschlagen: $shortCause"
            }
            Write-Warning "GitHub-${Description}: Versuch $attempt/3 fehlgeschlagen ($shortCause); nächster Versuch in $retryDelay Sekunden."
            Start-Sleep -Seconds $retryDelay
        }
    }
}

# Direkter Aufruf synchronisiert den vollständigen für die vorhandenen Settings
# benötigten Programmstand. Als Bibliothek wird diese Datei nur dot-sourced.
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-ServerUpdateScripts -ScriptPath $PSCommandPath
}
