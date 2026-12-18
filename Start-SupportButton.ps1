<#
.SYNOPSIS
    "I need support" tray button for company workstations: one click sends the IT team a
    message with the machine details, the user's problem, a screenshot and a voice note.

.DESCRIPTION
    Runs in the notification area. The user clicks the tray icon, types what is wrong,
    optionally records a voice note and takes a screenshot, and presses Send. The script
    posts everything to the webhook in the config file (Telegram bot, Slack, Teams, or a
    generic endpoint) and keeps a local CSV log of every request so nothing gets lost.

    Collected automatically: computer name, user, domain, IPv4 address, operating system,
    local time, and the name of the person who is logged on.

    Nothing is installed. One .ps1, one .bat, one config file, one log file.

.PARAMETER ConfigPath
    Path to the JSON config. Default: support-button.config.json next to the script.

.PARAMETER DryRun
    Build the request package (message + attachments) in -OutputFolder and print it,
    without sending anything. Useful for testing the setup.

.PARAMETER SelfTest
    Run the logic self-test. No window, no network, no audio device needed.

.EXAMPLE
    .\Start-SupportButton.ps1

.EXAMPLE
    .\Start-SupportButton.ps1 -DryRun -OutputFolder C:\Temp\support-test

.EXAMPLE
    .\Start-SupportButton.ps1 -SelfTest

.NOTES
    Windows PowerShell 5.1 or PowerShell 7 on Windows. No modules, no installs.
    The token lives in the config file only, never in this script. Sample data uses contoso.
#>

[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$DryRun,
    [string]$OutputFolder,
    [switch]$TestSend,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$Script:AppName = 'NeedSupport'

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

function Get-DefaultConfig {
    return [pscustomobject]@{
        WebhookType        = 'generic'          # generic | telegram | slack | teams
        WebhookUrl         = ''                 # used by generic/slack/teams
        TelegramBotToken   = ''                 # telegram only
        TelegramChatId     = ''                 # telegram only
        AttachScreenshot   = $true
        AllowVoiceNote     = $true
        MaxRecordSeconds   = 60
        LogFile            = ''                 # empty = %LOCALAPPDATA%\NeedSupport\support-log.csv
        TeamName           = 'IT Support'
        IncludeIpAddress   = $true
    }
}

function Read-Config {
    param([string]$Path)
    $cfg = Get-DefaultConfig
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Config = $cfg; Source = 'defaults'; Error = '' }
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        $fromFile = $raw | ConvertFrom-Json -ErrorAction Stop
        foreach ($p in $fromFile.PSObject.Properties) {
            if ($cfg.PSObject.Properties.Name -contains $p.Name) { $cfg.($p.Name) = $p.Value }
        }
        return [pscustomobject]@{ Config = $cfg; Source = 'file'; Error = '' }
    }
    catch {
        return [pscustomobject]@{ Config = $cfg; Source = 'defaults'; Error = $_.Exception.Message }
    }
}

function Test-ConfigReady {
    param($Config)
    $problems = New-Object System.Collections.ArrayList
    switch ($Config.WebhookType) {
        'telegram' {
            if ([string]::IsNullOrWhiteSpace($Config.TelegramBotToken)) { [void]$problems.Add('TelegramBotToken is empty') }
            if ([string]::IsNullOrWhiteSpace($Config.TelegramChatId)) { [void]$problems.Add('TelegramChatId is empty') }
        }
        'generic' { if ([string]::IsNullOrWhiteSpace($Config.WebhookUrl)) { [void]$problems.Add('WebhookUrl is empty') } }
        'slack' { if ([string]::IsNullOrWhiteSpace($Config.WebhookUrl)) { [void]$problems.Add('WebhookUrl is empty') } }
        'teams' { if ([string]::IsNullOrWhiteSpace($Config.WebhookUrl)) { [void]$problems.Add('WebhookUrl is empty') } }
        default { [void]$problems.Add('WebhookType must be generic, telegram, slack or teams') }
    }
    return @($problems)
}

# ---------------------------------------------------------------------------
# Pure helpers
# ---------------------------------------------------------------------------

function New-RequestId {
    param([datetime]$Now)
    $suffix = -join ((48..57) + (97..102) | Get-Random -Count 4 | ForEach-Object { [char]$_ })
    return ($Now.ToString('yyyyMMdd-HHmmss', $Inv) + '-' + $suffix)
}

function Get-SafeFileName {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'file' }
    $clean = ($Text.Trim() -replace '[\\/:*?"<>|]', '-')
    $clean = ($clean -replace '\s+', '-')
    $clean = $clean.Trim('-')
    if ([string]::IsNullOrWhiteSpace($clean)) { return 'file' }
    if ($clean.Length -gt 60) { $clean = $clean.Substring(0, 60) }
    return $clean
}

function Get-SystemInfo {
    $os = ''
    try {
        if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
            $os = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
        }
        else {
            $os = ([System.Environment]::OSVersion.VersionString)
        }
    }
    catch { $os = 'unknown' }

    $domain = ''
    try { $domain = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().DomainName } catch { $domain = '' }
    if ($domain -match '^\(none\)$') { $domain = '' }
    if ([string]::IsNullOrWhiteSpace($domain)) { $domain = $env:USERDOMAIN }
    if ($domain -match '^\(none\)$') { $domain = '' }
    if ([string]::IsNullOrWhiteSpace($domain)) { $domain = 'contoso' }

    $user = $env:USERNAME
    if ([string]::IsNullOrWhiteSpace($user)) { $user = [System.Environment]::UserName }
    $account = $user
    if (-not [string]::IsNullOrWhiteSpace($domain)) { $account = $domain + '\' + $user }

    $ip = ''
    try {
        $candidates = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
            Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and -not $_.IsLoopback }
        if ($candidates) { $ip = [string]($candidates | Select-Object -First 1) }
    }
    catch { $ip = '' }

    return [pscustomobject]@{
        ComputerName = [System.Environment]::MachineName
        UserName     = $user
        Account      = $account
        Domain       = $domain
        IpAddress    = $ip
        OS           = $os
        CollectedAt  = (Get-Date)
    }
}

function Format-SupportMessage {
    param(
        $Info,
        [string]$Problem,
        [string[]]$Attachments,
        [string]$RequestId,
        [string]$TeamName = 'IT Support',
        [bool]$IncludeIp = $true
    )
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('**Support request** ' + $RequestId)
    [void]$lines.Add('')
    [void]$lines.Add('Computer : ' + $Info.ComputerName)
    [void]$lines.Add('User     : ' + $Info.Account)
    [void]$lines.Add('Domain   : ' + $Info.Domain)
    if ($IncludeIp -and -not [string]::IsNullOrWhiteSpace($Info.IpAddress)) { [void]$lines.Add('IP       : ' + $Info.IpAddress) }
    [void]$lines.Add('Windows  : ' + $Info.OS)
    [void]$lines.Add('Time     : ' + ([datetime]$Info.CollectedAt).ToString('yyyy-MM-dd HH:mm', $Inv))
    [void]$lines.Add('')
    [void]$lines.Add('Problem:')
    if ([string]::IsNullOrWhiteSpace($Problem)) { [void]$lines.Add('(no text - see the voice note)') }
    else { [void]$lines.Add($Problem.Trim()) }
    if ($Attachments -and $Attachments.Count -gt 0) {
        [void]$lines.Add('')
        [void]$lines.Add('Attachments: ' + ($Attachments -join ', '))
    }
    [void]$lines.Add('')
    [void]$lines.Add('-- ' + $TeamName)
    return ($lines -join [Environment]::NewLine)
}

function Format-SupportMessageHtml {
    param([string]$Text)
    $html = $Text -replace '&', '&amp;'
    $html = $html -replace '<', '&lt;'
    $html = $html -replace '>', '&gt;'
    $html = $html -replace '\*\*(.+?)\*\*', '<b>$1</b>'
    return ('<pre style="font-family:Consolas,monospace">' + $html + '</pre>')
}

function ConvertTo-CsvLine {
    param([string[]]$Fields)
    $out = foreach ($f in $Fields) {
        $v = [string]$f
        if ($v -match '[",\r\n]') { $v = '"' + ($v -replace '"', '""') + '"' }
        $v
    }
    return ($out -join ',')
}

function Get-LogPath {
    param($Config)
    if (-not [string]::IsNullOrWhiteSpace($Config.LogFile)) { return $Config.LogFile }
    $root = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($root)) { $root = [System.IO.Path]::GetTempPath() }
    return (Join-Path (Join-Path $root $Script:AppName) 'support-log.csv')
}

function Add-LogEntry {
    param(
        [string]$LogPath,
        [string]$RequestId,
        [string]$ComputerName,
        [string]$Account,
        [string]$Problem,
        [string]$Attachments,
        [string]$Status,
        [datetime]$When
    )
    $dir = Split-Path -Parent $LogPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $newFile = -not (Test-Path -LiteralPath $LogPath)
    $line = ConvertTo-CsvLine -Fields @(
        $When.ToString('yyyy-MM-dd HH:mm:ss', $Inv),
        $RequestId, $ComputerName, $Account,
        ($Problem -replace '\r?\n', ' '), $Attachments, $Status
    )
    if ($newFile) {
        Set-Content -LiteralPath $LogPath -Value ('Time,RequestId,Computer,Account,Problem,Attachments,Status' + [Environment]::NewLine + $line) -Encoding UTF8
    }
    else {
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    }
    return $line
}

# ---------------------------------------------------------------------------
# Sending
# ---------------------------------------------------------------------------

function Send-GenericWebhook {
    param([string]$Url, [string]$Text, [string]$Type = 'generic')
    $payload = @{ text = $Text }
    if ($Type -eq 'teams') { $payload = @{ text = $Text } }
    $json = ConvertTo-Json -InputObject $payload -Depth 4 -Compress
    $resp = Invoke-RestMethod -Uri $Url -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 30
    return $resp
}

function Send-TelegramMessage {
    param([string]$Token, [string]$ChatId, [string]$Text)
    $url = 'https://api.telegram.org/bot' + $Token + '/sendMessage'
    $body = @{ chat_id = $ChatId; text = $Text; parse_mode = 'Markdown' }
    $json = ConvertTo-Json -InputObject $body -Compress
    return (Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 30)
}

function Send-TelegramFile {
    param([string]$Token, [string]$ChatId, [string]$Path, [string]$Caption = '')
    Add-Type -AssemblyName System.Net.Http | Out-Null
    $url = 'https://api.telegram.org/bot' + $Token + '/sendDocument'
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    $form = New-Object System.Net.Http.MultipartFormDataContent
    try {
        $form.Add((New-Object System.Net.Http.StringContent($ChatId)), 'chat_id')
        if (-not [string]::IsNullOrWhiteSpace($Caption)) {
            $form.Add((New-Object System.Net.Http.StringContent($Caption)), 'caption')
        }
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $fileContent = New-Object System.Net.Http.ByteArrayContent($bytes)
        $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
        $form.Add($fileContent, 'document', [System.IO.Path]::GetFileName($Path))
        $response = $client.PostAsync($url, $form).Result
        $text = $response.Content.ReadAsStringAsync().Result
        return [pscustomobject]@{ Ok = $response.IsSuccessStatusCode; Body = $text }
    }
    finally {
        $form.Dispose()
        $client.Dispose()
    }
}

function Send-SupportRequest {
    param(
        $Config,
        [string]$Message,
        [string[]]$AttachmentPaths
    )
    $result = [pscustomobject]@{ Sent = $false; Detail = '' }
    try {
        switch ($Config.WebhookType) {
            'telegram' {
                $null = Send-TelegramMessage -Token $Config.TelegramBotToken -ChatId $Config.TelegramChatId -Text $Message
                foreach ($p in $AttachmentPaths) {
                    if (Test-Path -LiteralPath $p) {
                        $null = Send-TelegramFile -Token $Config.TelegramBotToken -ChatId $Config.TelegramChatId -Path $p
                    }
                }
                $result.Sent = $true
                $result.Detail = 'telegram'
            }
            default {
                $text = $Message
                if ($AttachmentPaths -and $AttachmentPaths.Count -gt 0) {
                    $text += [Environment]::NewLine + 'Attachments kept on the machine: ' + ($AttachmentPaths -join ', ')
                }
                if ($Config.WebhookType -eq 'slack' -or $Config.WebhookType -eq 'teams') {
                    $null = Send-GenericWebhook -Url $Config.WebhookUrl -Text $text -Type $Config.WebhookType
                }
                else {
                    $null = Send-GenericWebhook -Url $Config.WebhookUrl -Text $text -Type 'generic'
                }
                $result.Sent = $true
                $result.Detail = $Config.WebhookType
            }
        }
    }
    catch {
        $result.Sent = $false
        $result.Detail = $_.Exception.Message
    }
    return $result
}

# ---------------------------------------------------------------------------
# Capture helpers (Windows)
# ---------------------------------------------------------------------------

function Save-ScreenShot {
    param([string]$Path)
    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    Add-Type -AssemblyName System.Drawing | Out-Null
    $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try { $graphics.CopyFromScreen($bounds.Left, $bounds.Top, 0, 0, $bitmap.Size) } finally { $graphics.Dispose() }
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
        return $Path
    }
    finally { $bitmap.Dispose() }
}

function Start-VoiceRecording {
    param([string]$AliasName = 'needsupportrec')
    if (-not ('Native.WinMM' -as [type])) {
        Add-Type -MemberDefinition '[DllImport("winmm.dll", CharSet=CharSet.Auto)] public static extern int mciSendString(string command, System.Text.StringBuilder returnString, int returnLength, System.IntPtr callback);' -Name WinMM -Namespace Native
    }
    $null = [Native.WinMM]::mciSendString(('open new type waveaudio alias ' + $AliasName), $null, 0, [IntPtr]::Zero)
    $null = [Native.WinMM]::mciSendString(('record ' + $AliasName), $null, 0, [IntPtr]::Zero)
}

function Stop-VoiceRecording {
    param([string]$Path, [string]$AliasName = 'needsupportrec')
    $null = [Native.WinMM]::mciSendString(('stop ' + $AliasName), $null, 0, [IntPtr]::Zero)
    $null = [Native.WinMM]::mciSendString(('save ' + $AliasName + ' "' + $Path + '"'), $null, 0, [IntPtr]::Zero)
    $null = [Native.WinMM]::mciSendString(('close ' + $AliasName), $null, 0, [IntPtr]::Zero)
    return $Path
}

# ---------------------------------------------------------------------------
# Package builder (used by the window and by -DryRun)
# ---------------------------------------------------------------------------

function New-SupportPackage {
    param(
        $Config,
        [string]$Problem,
        [string]$Folder,
        [string]$VoicePath,
        [switch]$SkipScreenshot
    )
    if (-not (Test-Path -LiteralPath $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
    $info = Get-SystemInfo
    $id = New-RequestId -Now (Get-Date)
    $files = New-Object System.Collections.ArrayList

    if (-not $SkipScreenshot -and $Config.AttachScreenshot) {
        $shot = Join-Path $Folder ('screen-' + $id + '.png')
        try { $null = Save-ScreenShot -Path $shot; [void]$files.Add($shot) }
        catch { Write-Warning ('Screenshot failed: ' + $_.Exception.Message) }
    }
    if (-not [string]::IsNullOrWhiteSpace($VoicePath) -and (Test-Path -LiteralPath $VoicePath)) {
        $voice = Join-Path $Folder ('voice-' + $id + '.wav')
        Copy-Item -LiteralPath $VoicePath -Destination $voice -Force
        [void]$files.Add($voice)
    }

    $names = @()
    foreach ($f in $files) { $names += [System.IO.Path]::GetFileName($f) }
    $message = Format-SupportMessage -Info $info -Problem $Problem -Attachments $names -RequestId $id -TeamName $Config.TeamName -IncludeIp ([bool]$Config.IncludeIpAddress)

    $messagePath = Join-Path $Folder ('request-' + $id + '.txt')
    Set-Content -LiteralPath $messagePath -Value $message -Encoding UTF8

    return [pscustomobject]@{
        RequestId     = $id
        Message       = $message
        MessagePath   = $messagePath
        Attachments   = @($files)
        Info          = $info
        Folder        = $Folder
    }
}

# ---------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------

function Invoke-SelfTest {
    $script:Checks = 0
    $script:Failures = 0

    function Test-That {
        param([string]$Name, $Actual, $Expected)
        $script:Checks++
        if ([string]$Actual -ceq [string]$Expected) { Write-Host ('  PASS  ' + $Name) }
        else {
            $script:Failures++
            Write-Host ('  FAIL  ' + $Name + ' (expected: ' + [string]$Expected + ' / got: ' + [string]$Actual + ')')
        }
    }

    Write-Host '== Logic self-test =='

    # Config
    $cfg = Get-DefaultConfig
    Test-That 'default webhook type' $cfg.WebhookType 'generic'
    Test-That 'default max record' $cfg.MaxRecordSeconds '60'
    Test-That 'config problems for generic without url' ((Test-ConfigReady -Config $cfg) -join ';') 'WebhookUrl is empty'
    $cfgTelegram = Get-DefaultConfig
    $cfgTelegram.WebhookType = 'telegram'
    Test-That 'telegram problems' ((Test-ConfigReady -Config $cfgTelegram) -join ';') 'TelegramBotToken is empty;TelegramChatId is empty'
    $cfgTelegram.TelegramBotToken = 'x'
    $cfgTelegram.TelegramChatId = 'y'
    Test-That 'telegram ready' ((Test-ConfigReady -Config $cfgTelegram).Count) '0'
    $bad = Read-Config -Path '/definitely/not/here.json'
    Test-That 'missing config falls back' $bad.Source 'defaults'

    # Request id and file names
    $rid = New-RequestId -Now ([datetime]'2026-12-18 21:30:05')
    Test-That 'request id shape' ($rid -match '^20261218-213005-[0-9a-f]{4}$') 'True'
    Test-That 'safe file name strips path' (Get-SafeFileName 'C:\Users\a\My File (1).png') 'C--Users-a-My-File-(1).png'
    Test-That 'safe file name empty' (Get-SafeFileName '   ') 'file'

    # System info never throws
    $info = Get-SystemInfo
    Test-That 'system info has computer' ([string]::IsNullOrWhiteSpace($info.ComputerName)) 'False'
    Test-That 'system info has account' ([string]::IsNullOrWhiteSpace($info.Account)) 'False'

    # Message
    $fake = [pscustomobject]@{
        ComputerName = 'PC-042'; UserName = 'a.smith'; Account = 'contoso\a.smith'
        Domain = 'contoso'; IpAddress = '10.0.0.42'; OS = 'Windows 11 Pro'
        CollectedAt = [datetime]'2026-12-18 21:30:00'
    }
    $msg = Format-SupportMessage -Info $fake -Problem 'Outlook will not open since the update.' -Attachments @('screen.png', 'voice.wav') -RequestId 'REQ-1' -TeamName 'IT Support' -IncludeIp $true
    Test-That 'message has computer' ($msg.Contains('PC-042')) 'True'
    Test-That 'message has account' ($msg.Contains('contoso\a.smith')) 'True'
    Test-That 'message has ip' ($msg.Contains('10.0.0.42')) 'True'
    Test-That 'message has problem' ($msg.Contains('Outlook will not open')) 'True'
    Test-That 'message lists attachments' ($msg.Contains('screen.png, voice.wav')) 'True'
    $msgNoIp = Format-SupportMessage -Info $fake -Problem 'x' -Attachments @() -RequestId 'REQ-2' -TeamName 'IT' -IncludeIp $false
    Test-That 'ip can be hidden' ($msgNoIp.Contains('10.0.0.42')) 'False'
    Test-That 'empty problem noted' ((Format-SupportMessage -Info $fake -Problem '  ' -Attachments @() -RequestId 'R' -TeamName 'IT' -IncludeIp $true).Contains('no text')) 'True'
    Test-That 'html escapes and bolds' ((Format-SupportMessageHtml -Text '**x** <b>') -match '<b>x</b> &lt;b&gt;') 'True'

    # CSV log
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('needsupport-test-' + [guid]::NewGuid().ToString('N') + '.csv')
    $line = Add-LogEntry -LogPath $tmp -RequestId 'REQ-1' -ComputerName 'PC-042' -Account 'contoso\a.smith' -Problem 'Outlook, broken' -Attachments 'a.png' -Status 'sent' -When ([datetime]'2026-12-18 21:30:00')
    $rows = @(Import-Csv -LiteralPath $tmp)
    Test-That 'log has one row' $rows.Count '1'
    Test-That 'log keeps comma in problem' $rows[0].Problem 'Outlook, broken'
    Test-That 'log status' $rows[0].Status 'sent'
    Add-LogEntry -LogPath $tmp -RequestId 'REQ-2' -ComputerName 'PC-042' -Account 'contoso\a.smith' -Problem 'second' -Attachments '' -Status 'failed' -When ([datetime]'2026-12-18 21:31:00') | Out-Null
    Test-That 'log appends' (@(Import-Csv -LiteralPath $tmp).Count) '2'
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue

    # Package builder without screenshot
    $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('needsupport-pkg-' + [guid]::NewGuid().ToString('N'))
    $pkg = New-SupportPackage -Config (Get-DefaultConfig) -Problem 'Printer offline on floor 2' -Folder $folder -SkipScreenshot
    Test-That 'package writes message file' (Test-Path -LiteralPath $pkg.MessagePath) 'True'
    Test-That 'package message has problem' ($pkg.Message.Contains('Printer offline on floor 2')) 'True'
    Test-That 'package has no attachments' ($pkg.Attachments.Count) '0'
    Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue

    Write-Host ''
    if ($script:Failures -eq 0) {
        Write-Host ('All good: ' + $script:Checks + ' checks passed.')
        return 0
    }
    Write-Host ('There are ' + $script:Failures + ' failed checks out of ' + $script:Checks + '.')
    return 1
}

# ---------------------------------------------------------------------------
# Window and tray
# ---------------------------------------------------------------------------

function Show-SupportWindow {
    param($Config, [string]$LogPath)

    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    Add-Type -AssemblyName System.Drawing | Out-Null
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'I need support'
    $form.ClientSize = New-Object System.Drawing.Size(560, 470)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = 'What is wrong?'
    $title.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
    $title.SetBounds(16, 12, 520, 26)
    $form.Controls.Add($title)

    $txtProblem = New-Object System.Windows.Forms.TextBox
    $txtProblem.Multiline = $true
    $txtProblem.ScrollBars = 'Vertical'
    $txtProblem.SetBounds(16, 44, 528, 150)
    $form.Controls.Add($txtProblem)

    $chkShot = New-Object System.Windows.Forms.CheckBox
    $chkShot.Text = 'Attach a screenshot of my screen'
    $chkShot.Checked = [bool]$Config.AttachScreenshot
    $chkShot.SetBounds(16, 204, 320, 24)
    $form.Controls.Add($chkShot)

    $btnVoice = New-Object System.Windows.Forms.Button
    $btnVoice.Text = 'Record a voice note'
    $btnVoice.SetBounds(16, 236, 170, 32)
    $btnVoice.Enabled = [bool]$Config.AllowVoiceNote
    $form.Controls.Add($btnVoice)

    $lblTimer = New-Object System.Windows.Forms.Label
    $lblTimer.Text = ''
    $lblTimer.SetBounds(196, 242, 120, 20)
    $form.Controls.Add($lblTimer)

    $lblInfo = New-Object System.Windows.Forms.Label
    $lblInfo.SetBounds(16, 280, 528, 60)
    $lblInfo.ForeColor = [System.Drawing.Color]::FromArgb(90, 90, 90)
    $form.Controls.Add($lblInfo)

    $btnSend = New-Object System.Windows.Forms.Button
    $btnSend.Text = 'Send to IT'
    $btnSend.SetBounds(16, 350, 170, 38)
    $form.Controls.Add($btnSend)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.SetBounds(200, 350, 120, 38)
    $form.Controls.Add($btnClose)

    $txtLog = New-Object System.Windows.Forms.TextBox
    $txtLog.Multiline = $true
    $txtLog.ReadOnly = $true
    $txtLog.ScrollBars = 'Vertical'
    $txtLog.SetBounds(16, 398, 528, 60)
    $form.Controls.Add($txtLog)

    $state = @{ Recording = $false; VoicePath = ''; Started = $null }
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000

    $info = Get-SystemInfo
    $lblInfo.Text = ('Sending from ' + $info.ComputerName + ' (' + $info.Account + ') - ' + $info.OS)

    $timer.Add_Tick({
            if ($state.Recording) {
                $elapsed = [int]((Get-Date) - $state.Started).TotalSeconds
                $lblTimer.Text = ('recording ' + $elapsed + 's / ' + $Config.MaxRecordSeconds + 's')
                if ($elapsed -ge [int]$Config.MaxRecordSeconds) { $btnVoice.PerformClick() }
            }
        })

    $btnVoice.Add_Click({
            try {
                if (-not $state.Recording) {
                    $state.VoicePath = Join-Path ([System.IO.Path]::GetTempPath()) ('needsupport-' + (New-RequestId -Now (Get-Date)) + '.wav')
                    Start-VoiceRecording
                    $state.Recording = $true
                    $state.Started = Get-Date
                    $btnVoice.Text = 'Stop recording'
                    $timer.Start()
                }
                else {
                    Stop-VoiceRecording -Path $state.VoicePath | Out-Null
                    $state.Recording = $false
                    $timer.Stop()
                    $btnVoice.Text = 'Record a voice note'
                    $lblTimer.Text = 'voice note ready'
                }
            }
            catch {
                $txtLog.AppendText('Recording failed: ' + $_.Exception.Message + [Environment]::NewLine)
            }
        })

    $btnSend.Add_Click({
            try {
                $btnSend.Enabled = $false
                $txtLog.AppendText('Preparing the request...' + [Environment]::NewLine)
                $work = Join-Path ([System.IO.Path]::GetTempPath()) ('needsupport-' + (New-RequestId -Now (Get-Date)))
                $pkg = New-SupportPackage -Config $Config -Problem $txtProblem.Text -Folder $work -VoicePath $state.VoicePath -SkipScreenshot:(-not $chkShot.Checked)
                $result = Send-SupportRequest -Config $Config -Message $pkg.Message -AttachmentPaths $pkg.Attachments
                $status = 'failed'
                if ($result.Sent) { $status = 'sent' }
                Add-LogEntry -LogPath $LogPath -RequestId $pkg.RequestId -ComputerName $pkg.Info.ComputerName -Account $pkg.Info.Account -Problem $txtProblem.Text -Attachments (($pkg.Attachments | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join '; ') -Status $status -When (Get-Date) | Out-Null
                if ($result.Sent) {
                    $txtLog.AppendText('Sent. The IT team has your request.' + [Environment]::NewLine)
                    $txtProblem.Text = ''
                    $state.VoicePath = ''
                    $lblTimer.Text = ''
                }
                else {
                    $txtLog.AppendText('Could not send: ' + $result.Detail + [Environment]::NewLine)
                }
            }
            catch {
                $txtLog.AppendText('Error: ' + $_.Exception.Message + [Environment]::NewLine)
            }
            finally {
                $btnSend.Enabled = $true
            }
        })

    $btnClose.Add_Click({ $form.Hide() })

    return @{ Form = $form; Timer = $timer; TextBox = $txtLog }
}

function Start-SupportTray {
    param($Config, [string]$LogPath)

    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    Add-Type -AssemblyName System.Drawing | Out-Null
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $window = Show-SupportWindow -Config $Config -LogPath $LogPath
    $form = $window.Form
    $timer = $window.Timer

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $itemOpen = $menu.Items.Add('I need support...')
    $itemLog = $menu.Items.Add('Open the request log')
    $itemExit = $menu.Items.Add('Exit')

    $icon = New-Object System.Windows.Forms.NotifyIcon
    $icon.Text = 'I need support'
    try { $icon.Icon = [System.Drawing.SystemIcons]::Information } catch { }
    $icon.Visible = $true
    $icon.ContextMenuStrip = $menu

    $itemOpen.Add_Click({ $form.Show(); $form.Activate() })
    $itemLog.Add_Click({
            $dir = Split-Path -Parent $LogPath
            if (Test-Path -LiteralPath $dir) { Start-Process explorer.exe $dir }
        })
    $itemExit.Add_Click({
            $icon.Visible = $false
            $timer.Stop()
            [System.Windows.Forms.Application]::Exit()
        })
    $icon.Add_MouseClick({ param($s, $e) if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $form.Show(); $form.Activate() } })

    $form.Add_FormClosing({ param($s, $e) if ($e.CloseReason -eq 'UserClosing') { $e.Cancel = $true; $form.Hide() } })

    $form.Show()
    $form.Activate()
    [System.Windows.Forms.Application]::Run()
    $icon.Visible = $false
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

if ($SelfTest) { exit (Invoke-SelfTest) }

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot 'support-button.config.json'
}
$loaded = Read-Config -Path $ConfigPath
$config = $loaded.Config
if ($loaded.Error) { Write-Warning ('Config could not be read (' + $loaded.Error + '); using defaults.') }

if ($TestSend) {
    $problems = Test-ConfigReady -Config $config
    if ($problems.Count -gt 0) {
        Write-Host ('Config problems: ' + ($problems -join '; '))
        exit 1
    }
    $info = Get-SystemInfo
    $testMessage = Format-SupportMessage -Info $info -Problem 'Test message from the support button. Nothing is wrong.' -Attachments @() -RequestId ('TEST-' + (New-RequestId -Now (Get-Date))) -TeamName $config.TeamName -IncludeIp ([bool]$config.IncludeIpAddress)
    $result = Send-SupportRequest -Config $config -Message $testMessage -AttachmentPaths @()
    if ($result.Sent) { Write-Host ('Test message sent (' + $result.Detail + ').'); exit 0 }
    Write-Host ('Test message failed: ' + $result.Detail)
    exit 2
}

if ($DryRun) {
    if ([string]::IsNullOrWhiteSpace($OutputFolder)) {
        $OutputFolder = Join-Path ([System.IO.Path]::GetTempPath()) ('needsupport-dryrun-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    }
    $problems = Test-ConfigReady -Config $config
    if ($problems.Count -gt 0) { Write-Host ('Config problems: ' + ($problems -join '; ')) }
    $pkg = New-SupportPackage -Config $config -Problem 'Dry run: this request was not sent.' -Folder $OutputFolder -SkipScreenshot
    Write-Host ('Request id : ' + $pkg.RequestId)
    Write-Host ('Folder     : ' + $pkg.Folder)
    Write-Host ''
    Write-Host $pkg.Message
    exit 0
}

$problems = Test-ConfigReady -Config $config
if ($problems.Count -gt 0) {
    [System.Windows.Forms.MessageBox]::Show(('The support button is not configured yet:' + [Environment]::NewLine + ($problems -join [Environment]::NewLine) + [Environment]::NewLine + [Environment]::NewLine + 'Edit ' + $ConfigPath + ' and start it again.'), 'Need support', 'OK', 'Warning') | Out-Null
    exit 1
}

Start-SupportTray -Config $config -LogPath (Get-LogPath -Config $config)
