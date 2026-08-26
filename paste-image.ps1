Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-HerdrPasteImageConfig {
    $environment = @{
        Directory = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', 'Process')
        KeepDays = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', 'Process')
        Quiet = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', 'Process')
    }
    $config = @{}
    $configDirectory = [Environment]::GetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', 'Process')

    if ([string]::IsNullOrWhiteSpace($configDirectory)) {
        $configDirectory = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config/herdr/plugins/config/herdr-paste-image'
    }

    $configFile = Join-Path $configDirectory 'config.env'
    if (Test-Path -LiteralPath $configFile -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $configFile) {
            if ($line -match '^\s*(HERDR_PASTE_IMAGE_DIR|HERDR_PASTE_IMAGE_KEEP_DAYS|HERDR_PASTE_IMAGE_QUIET)\s*=\s*(.*?)\s*$') {
                $value = $matches[2]
                if ($value.Length -ge 2 -and (
                    ($value[0] -eq "'" -and $value[$value.Length - 1] -eq "'") -or
                    ($value[0] -eq '"' -and $value[$value.Length - 1] -eq '"')
                )) {
                    $value = $value.Substring(1, $value.Length - 2)
                }
                $config[$matches[1]] = $value
            }
        }
    }

    $defaultDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'herdr-paste-image'
    $directory = if (-not [string]::IsNullOrWhiteSpace($environment.Directory)) { $environment.Directory } elseif ($config.ContainsKey('HERDR_PASTE_IMAGE_DIR')) { $config['HERDR_PASTE_IMAGE_DIR'] } else { $defaultDirectory }
    $keepDaysValue = if (-not [string]::IsNullOrWhiteSpace($environment.KeepDays)) { $environment.KeepDays } elseif ($config.ContainsKey('HERDR_PASTE_IMAGE_KEEP_DAYS')) { $config['HERDR_PASTE_IMAGE_KEEP_DAYS'] } else { '14' }
    $quiet = if (-not [string]::IsNullOrWhiteSpace($environment.Quiet)) { $environment.Quiet } elseif ($config.ContainsKey('HERDR_PASTE_IMAGE_QUIET')) { $config['HERDR_PASTE_IMAGE_QUIET'] } else { '0' }
    $keepDays = 14

    if (-not [int]::TryParse($keepDaysValue, [ref]$keepDays)) {
        $keepDays = 14
    }

    [pscustomobject]@{
        Directory = [System.IO.Path]::GetFullPath($directory)
        KeepDays = $keepDays
        Quiet = $quiet
    }
}

function Get-HerdrPasteImageQuiet {
    $quiet = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', 'Process')
    if (-not [string]::IsNullOrWhiteSpace($quiet)) {
        return $quiet
    }

    try {
        $configDirectory = [Environment]::GetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', 'Process')
        if ([string]::IsNullOrWhiteSpace($configDirectory)) {
            $configDirectory = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config/herdr/plugins/config/herdr-paste-image'
        }

        $configFile = Join-Path $configDirectory 'config.env'
        if (Test-Path -LiteralPath $configFile -PathType Leaf) {
            foreach ($line in Get-Content -LiteralPath $configFile) {
                if ($line -match '^\s*HERDR_PASTE_IMAGE_QUIET\s*=\s*(.*?)\s*$') {
                    $quiet = $matches[1]
                    if ($quiet.Length -ge 2 -and (
                        ($quiet[0] -eq "'" -and $quiet[$quiet.Length - 1] -eq "'") -or
                        ($quiet[0] -eq '"' -and $quiet[$quiet.Length - 1] -eq '"')
                    )) {
                        $quiet = $quiet.Substring(1, $quiet.Length - 2)
                    }
                    return $quiet
                }
            }
        }
    }
    catch {
        return $null
    }

    return '0'
}

function Get-HerdrClipboardPayload {
    Add-Type -AssemblyName System.Windows.Forms
    $image = [System.Windows.Forms.Clipboard]::GetImage()

    if ($null -ne $image) {
        $save = {
            param([string]$Path)
            try {
                $image.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
            }
            finally {
                $image.Dispose()
            }
        }.GetNewClosure()

        return [pscustomobject]@{
            Kind = 'Image'
            Save = $save
        }
    }

    $files = [System.Windows.Forms.Clipboard]::GetFileDropList()
    if ($null -ne $files -and $files.Count -gt 0) {
        return [pscustomobject]@{
            Kind = 'File'
            Path = [string]$files[0]
        }
    }

    return [pscustomobject]@{ Kind = 'Empty' }
}

function Test-HerdrImageFile {
    param([string]$Path)

    return $Path -match '(?i)\.(png|jpg|jpeg|gif|webp|bmp|svg|avif|tiff|tif|ico|heic)$'
}

function New-HerdrReservedImagePath {
    param([string]$Directory, [datetime]$Now)

    $timestamp = $Now.ToString('yyyy-MM-dd_HH-mm-ss-fff')
    for ($sequence = 0; $sequence -lt 1000; $sequence += 1) {
        $suffix = if ($sequence -eq 0) { '' } else { "_$sequence" }
        $path = Join-Path $Directory "image_$timestamp$suffix.png"
        $stream = $null

        try {
            $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            return $path
        }
        catch [System.IO.IOException] {
            if (-not (Test-Path -LiteralPath $path)) {
                throw
            }
        }
        finally {
            if ($null -ne $stream) {
                $stream.Dispose()
            }
        }
    }

    throw 'Could not reserve a unique image path after 1000 attempts.'
}

function Remove-HerdrExpiredImages {
    param([string]$Directory, [int]$KeepDays, [datetime]$Now)

    if ($KeepDays -le 0 -or -not (Test-Path -LiteralPath $Directory -PathType Container)) {
        return
    }

    $cutoff = $Now.AddDays(-$KeepDays)
    Get-ChildItem -LiteralPath $Directory -File -Filter 'image_*' | Where-Object { $_.LastWriteTime -lt $cutoff } | Remove-Item -Force
}

function ConvertTo-HerdrPasteText {
    param([string]$Path)

    if ($Path -match '\s') {
        return "`"$Path`" "
    }

    return "$Path "
}

function Invoke-HerdrPasteImage {
    param(
        [string]$PaneId = $env:HERDR_PANE_ID,
        [scriptblock]$ClipboardReader,
        [scriptblock]$Now,
        [scriptblock]$SendText,
        [scriptblock]$Notifier
    )

    if ($null -eq $ClipboardReader) {
        $ClipboardReader = { Get-HerdrClipboardPayload }
    }
    if ($null -eq $Now) {
        $Now = { Get-Date }
    }
    if ($null -eq $SendText) {
        $herdr = if ([string]::IsNullOrWhiteSpace($env:HERDR_BIN_PATH)) { 'herdr' } else { $env:HERDR_BIN_PATH }
        $SendText = {
            param([string]$TargetPane, [string]$Text)
            & $herdr pane send-text $TargetPane $Text
            if ($LASTEXITCODE -ne 0) {
                throw 'Could not send the image path to the focused pane.'
            }
        }.GetNewClosure()
    }
    if ($null -eq $Notifier) {
        $herdr = if ([string]::IsNullOrWhiteSpace($env:HERDR_BIN_PATH)) { 'herdr' } else { $env:HERDR_BIN_PATH }
        $Notifier = {
            param([string]$Title, [string]$Body)
            & $herdr notification show $Title --body $Body *> $null
            if ($LASTEXITCODE -ne 0) {
                throw 'Could not show notification.'
            }
        }.GetNewClosure()
    }

    $config = $null

    try {
        $config = Get-HerdrPasteImageConfig
        if ([string]::IsNullOrWhiteSpace($PaneId)) {
            throw 'No focused pane to paste into.'
        }

        $currentTime = & $Now
        try {
            Remove-HerdrExpiredImages -Directory $config.Directory -KeepDays $config.KeepDays -Now $currentTime
        }
        catch {
        }
        $clipboard = & $ClipboardReader
        $path = $null

        switch ($clipboard.Kind) {
            'Image' {
                New-Item -ItemType Directory -Path $config.Directory -Force | Out-Null
                $path = New-HerdrReservedImagePath -Directory $config.Directory -Now $currentTime
                try {
                    & $clipboard.Save $path
                }
                catch {
                    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
                    throw
                }
                if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -eq 0) {
                    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
                    throw 'No image in the clipboard.'
                }
            }
            'File' {
                $path = [string]$clipboard.Path
                if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -eq 0 -or -not (Test-HerdrImageFile $path)) {
                    throw "Clipboard holds a file, but not an image: $([System.IO.Path]::GetFileName($path))"
                }
                $path = [System.IO.Path]::GetFullPath($path)
            }
            default {
                throw 'No image in the clipboard.'
            }
        }

        & $SendText $PaneId (ConvertTo-HerdrPasteText $path)
        if ($config.Quiet -ne '1') {
            try {
                & $Notifier 'Image pasted' ([System.IO.Path]::GetFileName($path))
            }
            catch {
            }
        }

        return $path
    }
    catch {
        $quiet = if ($null -eq $config) { Get-HerdrPasteImageQuiet } else { $config.Quiet }
        if ($quiet -ne '1') {
            try {
                & $Notifier 'Paste image' $_.Exception.Message
            }
            catch {
            }
        }
        throw $_.Exception.Message
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-HerdrPasteImage | Out-Null
    }
    catch {
        [Console]::Error.WriteLine("herdr-paste-image: $($_.Exception.Message)")
        exit 1
    }
}
