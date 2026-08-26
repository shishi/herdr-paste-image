$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path (Join-Path $PSScriptRoot '..') 'paste-image.ps1'
. $scriptPath

$script:Failures = 0
$script:TestCount = 0

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)

    if ($Actual -cne $Expected) {
        throw "$Message`nExpected: <$Expected>`nActual:   <$Actual>"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message, [string]$ExpectedMessage)

    try {
        & $Action
    }
    catch {
        if (-not [string]::IsNullOrEmpty($ExpectedMessage)) {
            Assert-Equal $_.Exception.Message $ExpectedMessage $Message
        }
        return
    }

    throw "$Message`nExpected an exception, but none was raised."
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)

    $script:TestCount += 1
    try {
        & $Body
        Write-Host "PASS $Name"
    }
    catch {
        $script:Failures += 1
        Write-Host "FAIL $Name"
        Write-Host $_
    }
}

function New-TestDirectory {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("herdr-paste-image-tests-" + [Guid]::NewGuid().ToString('N'))
    [System.IO.Directory]::CreateDirectory($path) | Out-Null
    return $path
}

function Invoke-InTestDirectory {
    param([scriptblock]$Body)

    $root = New-TestDirectory
    $previousConfigDir = [Environment]::GetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', 'Process')
    $previousImageDir = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', 'Process')
    $previousKeepDays = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', 'Process')
    $previousQuiet = [Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', 'Process')

    try {
        [Environment]::SetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', (Join-Path $root 'config'), 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', (Join-Path $root 'cache'), 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', $null, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', $null, 'Process')
        & $Body $root
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', $previousConfigDir, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $previousImageDir, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', $previousKeepDays, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', $previousQuiet, 'Process')
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-ImageClipboard {
    param([byte[]]$Bytes)

    $save = {
        param([string]$Path)
        [System.IO.File]::WriteAllBytes($Path, $Bytes)
    }.GetNewClosure()

    return [pscustomobject]@{
        Kind = 'Image'
        Save = $save
    }
}

Invoke-TestCase 'isolates default config and cache paths inside the temporary directory' {
    Invoke-InTestDirectory {
        param($root)

        Assert-Equal ([Environment]::GetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', 'Process')) (Join-Path $root 'config') 'The default config directory should stay inside the test directory.'
        Assert-Equal ([Environment]::GetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', 'Process')) (Join-Path $root 'cache') 'The default cache directory should stay inside the test directory.'
    }
}

Invoke-TestCase 'saves a raw image, sends its absolute path, and retains the cache file' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        $sent = [System.Collections.ArrayList]::new()
        $clipboardReader = { New-ImageClipboard ([byte[]](1, 2, 3)) }.GetNewClosure()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add([pscustomobject]@{ Pane = $pane; Text = $text })
        }.GetNewClosure()

        $result = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText $sendText -Notifier { param($title, $body) }

        $expectedPath = Join-Path $cache 'image_2026-08-26_12-34-56-789.png'
        Assert-Equal $result $expectedPath 'The selected path should be the generated cache image.'
        Assert-True (Test-Path -LiteralPath $expectedPath -PathType Leaf) 'The generated image should remain in the cache.'
        Assert-Equal ([System.IO.File]::ReadAllBytes($expectedPath).Length) 3 'The image writer should receive the selected cache path.'
        Assert-Equal $sent.Count 1 'Exactly one pane send should occur.'
        Assert-Equal $sent[0].Pane 'pane-1' 'The focused pane should be used.'
        Assert-Equal $sent[0].Text "$expectedPath " 'The sent path should include one trailing space.'
    }
}

Invoke-TestCase 'reserves unique cache paths when two pastes share a timestamp' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        $now = { [datetime]'2026-08-26T12:34:56.789' }

        $first = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader ({ New-ImageClipboard ([byte[]](1, 2)) }.GetNewClosure()) -Now $now -SendText { param($pane, $text) } -Notifier { param($title, $body) }
        $second = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader ({ New-ImageClipboard ([byte[]](3, 4, 5)) }.GetNewClosure()) -Now $now -SendText { param($pane, $text) } -Notifier { param($title, $body) }

        Assert-True ($first -cne $second) 'Pastes in the same millisecond should reserve different cache paths.'
        Assert-Equal ([System.IO.File]::ReadAllBytes($first).Length) 2 'The first paste should retain its own image bytes.'
        Assert-Equal ([System.IO.File]::ReadAllBytes($second).Length) 3 'The second paste should retain its own image bytes.'
    }
}

Invoke-TestCase 'removes a reserved cache file when saving the image fails' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        $save = {
            param([string]$Path)
            [System.IO.File]::WriteAllBytes($Path, [byte[]](1, 2, 3))
            throw 'simulated image save failure'
        }
        $clipboard = [pscustomobject]@{ Kind = 'Image'; Save = $save }
        $clipboardReader = { $clipboard }.GetNewClosure()

        Assert-Throws {
            Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -SendText { param($pane, $text) } -Notifier { param($title, $body) }
        } 'A failed image save should fail the paste.' 'simulated image save failure'
        Assert-Equal @(Get-ChildItem -LiteralPath $cache -File).Count 0 'A failed image save should not leave a partial cache file.'
    }
}

Invoke-TestCase 'double quotes a cache path containing spaces before sending it' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache with spaces'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        $sent = [System.Collections.ArrayList]::new()
        $clipboardReader = { New-ImageClipboard ([byte[]](7)) }.GetNewClosure()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add($text)
        }.GetNewClosure()

        $result = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText $sendText -Notifier { param($title, $body) }

        Assert-Equal $sent[0] "`"$result`" " 'A path containing spaces should use Windows double quotes.'
    }
}

Invoke-TestCase 'references a copied PNG file in place without creating a cache image' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        $source = Join-Path $root 'copied.PNG'
        [System.IO.File]::WriteAllBytes($source, [byte[]](1, 2, 3))
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        $sent = [System.Collections.ArrayList]::new()
        $clipboard = [pscustomobject]@{ Kind = 'File'; Path = $source }
        $clipboardReader = { $clipboard }.GetNewClosure()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add($text)
        }.GetNewClosure()

        $result = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText $sendText -Notifier { param($title, $body) }

        Assert-Equal $result $source 'The copied image should be sent in place.'
        Assert-Equal $sent[0] "$source " 'The existing image should be sent with one trailing space.'
        Assert-True (-not (Test-Path -LiteralPath $cache)) 'Referencing a copied image should not create a cache directory.'
    }
}

Invoke-TestCase 'prunes expired cache images when pasting a copied image file' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        $source = Join-Path $root 'copied.png'
        $expired = Join-Path $cache 'image_expired.png'
        New-Item -ItemType Directory -Path $cache | Out-Null
        [System.IO.File]::WriteAllBytes($source, [byte[]](1, 2, 3))
        [System.IO.File]::WriteAllBytes($expired, [byte[]](4))
        (Get-Item -LiteralPath $expired).LastWriteTime = [datetime]'2026-08-11T12:34:56'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', '14', 'Process')
        $clipboard = [pscustomobject]@{ Kind = 'File'; Path = $source }
        $clipboardReader = { $clipboard }.GetNewClosure()

        $result = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText { param($pane, $text) } -Notifier { param($title, $body) }

        Assert-Equal $result $source 'The copied image should still be sent in place.'
        Assert-True (-not (Test-Path -LiteralPath $expired)) 'A copied-file paste should prune expired cached images.'
    }
}

Invoke-TestCase 'continues pasting when lazy cleanup fails' {
    Invoke-InTestDirectory {
        param($root)
        $sent = [System.Collections.ArrayList]::new()
        $clipboardReader = { New-ImageClipboard ([byte[]](8)) }.GetNewClosure()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add($text)
        }.GetNewClosure()
        $originalCleanup = (Get-Command Remove-HerdrExpiredImages -CommandType Function).ScriptBlock

        try {
            Set-Item -Path function:Remove-HerdrExpiredImages -Value { throw 'simulated cleanup failure' }
            $result = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText $sendText -Notifier { param($title, $body) }

            Assert-True (Test-Path -LiteralPath $result) 'A cleanup failure must not prevent saving the image.'
            Assert-Equal $sent.Count 1 'A cleanup failure must not prevent sending the image path.'
        }
        finally {
            Set-Item -Path function:Remove-HerdrExpiredImages -Value $originalCleanup
        }
    }
}

Invoke-TestCase 'rejects a copied non-image file without sending text' {
    Invoke-InTestDirectory {
        param($root)
        $source = Join-Path $root 'sample.txt'
        [System.IO.File]::WriteAllText($source, 'not an image')
        $sent = [System.Collections.ArrayList]::new()
        $clipboard = [pscustomobject]@{ Kind = 'File'; Path = $source }
        $clipboardReader = { $clipboard }.GetNewClosure()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add($text)
        }.GetNewClosure()

        Assert-Throws {
            Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -SendText $sendText -Notifier { param($title, $body) }
        } 'Non-image clipboard files should fail.' 'Clipboard holds a file, but not an image: sample.txt'
        Assert-Equal $sent.Count 0 'A rejected clipboard file must not be sent to the pane.'
    }
}

Invoke-TestCase 'rejects an empty clipboard without sending text' {
    Invoke-InTestDirectory {
        param($root)
        $sent = [System.Collections.ArrayList]::new()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add($text)
        }.GetNewClosure()

        Assert-Throws {
            Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader { [pscustomobject]@{ Kind = 'Empty' } } -SendText $sendText -Notifier { param($title, $body) }
        } 'An empty clipboard should fail.' 'No image in the clipboard.'
        Assert-Equal $sent.Count 0 'An empty clipboard must not be sent to the pane.'
    }
}

Invoke-TestCase 'notifies when an invalid config path prevents a paste' {
    Invoke-InTestDirectory {
        param($root)
        $config = Join-Path $root 'invalid-config'
        New-Item -ItemType Directory -Path $config | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $config 'config.env'), "HERDR_PASTE_IMAGE_DIR=invalid$([char]0)path")
        [Environment]::SetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', $config, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $null, 'Process')
        $notifications = [System.Collections.ArrayList]::new()
        $notifier = {
            param($title, $body)
            $null = $notifications.Add("$title|$body")
        }.GetNewClosure()

        Assert-Throws {
            Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader { [pscustomobject]@{ Kind = 'Empty' } } -SendText { param($pane, $text) } -Notifier $notifier
        } 'An invalid config path should fail the paste.'
        Assert-Equal $notifications.Count 1 'A settings failure should show a failure notification.'
    }
}

Invoke-TestCase 'suppresses invalid config notifications when config.env enables quiet mode' {
    Invoke-InTestDirectory {
        param($root)
        $config = Join-Path $root 'quiet-invalid-config'
        New-Item -ItemType Directory -Path $config | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $config 'config.env'), "HERDR_PASTE_IMAGE_DIR=invalid$([char]0)path`nHERDR_PASTE_IMAGE_QUIET=1")
        [Environment]::SetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', $config, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $null, 'Process')
        $notifications = [System.Collections.ArrayList]::new()
        $notifier = {
            param($title, $body)
            $null = $notifications.Add("$title|$body")
        }.GetNewClosure()

        Assert-Throws {
            Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader { [pscustomobject]@{ Kind = 'Empty' } } -SendText { param($pane, $text) } -Notifier $notifier
        } 'An invalid config path should still fail the paste.'
        Assert-Equal $notifications.Count 0 'A readable quiet setting should suppress a settings failure notification.'
    }
}

Invoke-TestCase 'gives process configuration precedence over config.env and uses config when process values are absent' {
    Invoke-InTestDirectory {
        param($root)
        $config = Join-Path $root 'config'
        $configCache = Join-Path $root 'config cache'
        $processCache = Join-Path $root 'process cache'
        $source = Join-Path $root 'copied.png'
        $processExpired = Join-Path $processCache 'image_process_expired.png'
        $configExpired = Join-Path $configCache 'image_config_expired.png'
        New-Item -ItemType Directory -Path $config | Out-Null
        New-Item -ItemType Directory -Path $processCache | Out-Null
        New-Item -ItemType Directory -Path $configCache | Out-Null
        [System.IO.File]::WriteAllBytes($source, [byte[]](1, 2, 3))
        [System.IO.File]::WriteAllBytes($processExpired, [byte[]](4))
        [System.IO.File]::WriteAllBytes($configExpired, [byte[]](5))
        (Get-Item -LiteralPath $processExpired).LastWriteTime = [datetime]'2026-08-11T12:34:56'
        (Get-Item -LiteralPath $configExpired).LastWriteTime = [datetime]'2026-08-11T12:34:56'
        @(
            "HERDR_PASTE_IMAGE_DIR='$configCache'"
            'HERDR_PASTE_IMAGE_KEEP_DAYS=0'
            'HERDR_PASTE_IMAGE_QUIET=1'
            'UNKNOWN=value'
        ) | Set-Content -LiteralPath (Join-Path $config 'config.env')
        [Environment]::SetEnvironmentVariable('HERDR_PLUGIN_CONFIG_DIR', $config, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $processCache, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', '14', 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', '0', 'Process')
        $clipboard = [pscustomobject]@{ Kind = 'File'; Path = $source }
        $clipboardReader = { $clipboard }.GetNewClosure()
        $notifications = [System.Collections.ArrayList]::new()
        $notifier = {
            param($title, $body)
            $null = $notifications.Add("$title|$body")
        }.GetNewClosure()

        $processResult = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText { param($pane, $text) } -Notifier $notifier
        Assert-Equal $processResult $source 'Process configuration should keep copied-image paths unchanged.'
        Assert-True (-not (Test-Path -LiteralPath $processExpired)) 'Process KEEP_DAYS should override config.env and prune the process cache.'
        Assert-Equal $notifications.Count 1 'Process QUIET should override config.env and allow a success notification.'

        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $null, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', $null, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', $null, 'Process')
        $configClipboardReader = { New-ImageClipboard ([byte[]](6)) }.GetNewClosure()
        $configResult = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $configClipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText { param($pane, $text) } -Notifier $notifier
        $expectedConfigImage = Join-Path $configCache 'image_2026-08-26_12-34-56-789.png'
        Assert-Equal $configResult $expectedConfigImage 'config.env should save raw images in its configured directory.'
        Assert-True (Test-Path -LiteralPath $expectedConfigImage) 'The config.env directory should receive the raw image.'
        Assert-True (Test-Path -LiteralPath $configExpired) 'config.env KEEP_DAYS=0 should disable pruning.'
        Assert-Equal $notifications.Count 1 'config.env QUIET=1 should suppress the fallback success notification.'
    }
}

Invoke-TestCase 'lazily prunes only matching old cache images and disables pruning at zero days' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        New-Item -ItemType Directory -Path $cache | Out-Null
        $old = Join-Path $cache 'image_old.png'
        $new = Join-Path $cache 'image_new.png'
        $other = Join-Path $cache 'other_old.png'
        [System.IO.File]::WriteAllBytes($old, [byte[]](1))
        [System.IO.File]::WriteAllBytes($new, [byte[]](1))
        [System.IO.File]::WriteAllBytes($other, [byte[]](1))
        (Get-Item -LiteralPath $old).LastWriteTime = [datetime]'2026-08-11T12:34:56'
        (Get-Item -LiteralPath $new).LastWriteTime = [datetime]'2026-08-13T12:34:56'
        (Get-Item -LiteralPath $other).LastWriteTime = [datetime]'2026-08-11T12:34:56'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', '14', 'Process')

        Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader ({ New-ImageClipboard ([byte[]](2)) }.GetNewClosure()) -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText { param($pane, $text) } -Notifier { param($title, $body) } | Out-Null
        Assert-True (-not (Test-Path -LiteralPath $old)) 'An image older than 14 days should be pruned.'
        Assert-True (Test-Path -LiteralPath $new) 'A newer image should remain.'
        Assert-True (Test-Path -LiteralPath $other) 'Non-matching files should remain.'

        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_KEEP_DAYS', '0', 'Process')
        $disabled = Join-Path $cache 'image_disabled.png'
        [System.IO.File]::WriteAllBytes($disabled, [byte[]](3))
        (Get-Item -LiteralPath $disabled).LastWriteTime = [datetime]'2026-08-01T12:34:56'
        Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader ({ New-ImageClipboard ([byte[]](4)) }.GetNewClosure()) -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText { param($pane, $text) } -Notifier { param($title, $body) } | Out-Null
        Assert-True (Test-Path -LiteralPath $disabled) 'Zero keep days should disable pruning.'
    }
}

Invoke-TestCase 'quiet mode suppresses success and failure notifications without changing outcomes' {
    Invoke-InTestDirectory {
        param($root)
        $cache = Join-Path $root 'cache'
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_DIR', $cache, 'Process')
        [Environment]::SetEnvironmentVariable('HERDR_PASTE_IMAGE_QUIET', '1', 'Process')
        $notifications = [System.Collections.ArrayList]::new()
        $sent = [System.Collections.ArrayList]::new()
        $clipboardReader = { New-ImageClipboard ([byte[]](5)) }.GetNewClosure()
        $sendText = {
            param($pane, $text)
            $null = $sent.Add($text)
        }.GetNewClosure()
        $notifier = {
            param($title, $body)
            $null = $notifications.Add("$title|$body")
        }.GetNewClosure()

        $result = Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader $clipboardReader -Now { [datetime]'2026-08-26T12:34:56.789' } -SendText $sendText -Notifier $notifier
        Assert-True (Test-Path -LiteralPath $result) 'Quiet mode should not change successful saves.'
        Assert-Equal $sent.Count 1 'Quiet mode should not prevent sending text.'
        Assert-Equal $notifications.Count 0 'Quiet mode should suppress success notifications.'

        Assert-Throws {
            Invoke-HerdrPasteImage -PaneId 'pane-1' -ClipboardReader { [pscustomobject]@{ Kind = 'Empty' } } -SendText { param($pane, $text) } -Notifier $notifier
        } 'Quiet mode should not change failure behavior.' 'No image in the clipboard.'
        Assert-Equal $notifications.Count 0 'Quiet mode should suppress failure notifications.'
    }
}

if ($script:Failures -gt 0) {
    Write-Host "$script:Failures test case(s) failed."
    exit 1
}

Write-Host "All $script:TestCount test cases passed."
