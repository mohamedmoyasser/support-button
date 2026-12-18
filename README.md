# support-button

A tray button for company workstations: the user clicks it, types what is wrong, optionally adds a screenshot and a voice note, and the IT team gets the whole thing in one message — machine name, user, domain, IP, Windows version, time, the text, and the attachments. Every request is also written to a local CSV log, so a request never disappears because a webhook was down.

## Why

Support starts with a phone call that contains none of the facts you need: which machine, which user, what does the screen say. This puts the facts in the first message, and it works for users who cannot describe a problem in writing: they press one button and talk.

## What it does

- **Runs in the notification area.** Left click opens the window, right click gives a menu: *I need support…*, *Open the request log*, *Exit*.
- **Collects automatically:** computer name, user, domain, IPv4 address, Windows version, local time.
- **Problem box:** free text.
- **Voice note:** records from the default microphone to WAV with a live timer, capped by `MaxRecordSeconds`.
- **Screenshot:** optionally captures every screen at the moment of sending.
- **Sends** to one webhook: Telegram bot, Slack, Teams, or any generic endpoint that accepts `{"text": "..."}`.
- **Logs** every request to `%LOCALAPPDATA%\NeedSupport\support-log.csv` with time, request id, computer, account, problem, attachments and status (sent or failed).
- **No install, no modules, no service.** One `.ps1`, one `.bat`, one config file.

## Setup

1. Copy these files to one folder, for example `C:\Tools\SupportButton`:
   - `Start-SupportButton.ps1`
   - `Start-SupportButton.bat`
   - `support-button.config.json` (copy it from `support-button.config.example.json`)
2. Edit `support-button.config.json`:

```json
{
  "WebhookType": "telegram",
  "WebhookUrl": "",
  "TelegramBotToken": "123456:CHANGE-ME",
  "TelegramChatId": "-1001234567890",
  "AttachScreenshot": true,
  "AllowVoiceNote": true,
  "MaxRecordSeconds": 60,
  "LogFile": "",
  "TeamName": "IT Support",
  "IncludeIpAddress": true
}
```

3. Test it without bothering anyone:

```powershell
.\Start-SupportButton.ps1 -DryRun -OutputFolder C:\Temp\support-test
```

That writes the exact message and package to a folder and sends nothing. Then send one real test message to the channel:

```powershell
.\Start-SupportButton.ps1 -TestSend
```

4. Start it: `Start-SupportButton.bat`, or put a shortcut in `shell:startup`.

### Telegram

Create a bot with @BotFather, add it to the IT group, then read the chat id from `https://api.telegram.org/bot<TOKEN>/getUpdates` after posting a message in the group. Telegram gets the text plus each attachment as a document.

### Slack, Teams, generic

Put the incoming-webhook URL in `WebhookUrl` and set `WebhookType` to `slack`, `teams` or `generic`. Those endpoints take text only, so the message lists the attachment file names and keeps the files in the local package folder.

## What the IT team receives

```
**Support request** 20261218-213005-4f1a

Computer : PC-042
User     : contoso\a.smith
Domain   : contoso
IP       : 10.0.0.42
Windows  : Microsoft Windows NT 10.0.22631.0
Time     : 2026-12-18 21:30

Problem:
Outlook will not open since the update this morning.

Attachments: screen-20261218-213005-4f1a.png, voice-20261218-213005-4f1a.wav

-- IT Support
```

## What it prints

`-DryRun` builds the real package and prints exactly what would be sent (real output, nothing was sent):

```
Config problems: WebhookUrl is empty
Request id : 20261218-212644-834b
Folder     : C:\Users\a.smith\AppData\Local\Temp\needsupport-dryrun-20261218-212644

**Support request** 20261218-212644-834b

Computer : PC-042
User     : contoso\a.smith
Domain   : contoso
IP       : 10.0.0.42
Windows  : Microsoft Windows NT 10.0.22631.0
Time     : 2026-12-18 21:26

Problem:
Dry run: this request was not sent.

-- IT Support
```

`-TestSend` sends one real message and reports the result:

```
Test message sent (generic).
```

The send path was exercised end to end against a local HTTP listener: the POST body contained the full message above and the log row was written with status `sent`.

## Files it writes

| Path | What |
| --- | --- |
| `%LOCALAPPDATA%\NeedSupport\support-log.csv` | One row per request: time, id, computer, account, problem, attachments, status |
| `%TEMP%\needsupport-<id>\` | The package for that request: `request-<id>.txt`, screenshot, voice note |
| `%TEMP%\needsupport-<id>.wav` | The recording while it is being made |

Nothing is deleted automatically. The log is append-only.

## Self-test and dry run

```powershell
.\Start-SupportButton.ps1 -SelfTest
.\Start-SupportButton.ps1 -DryRun -OutputFolder C:\Temp\support-test
.\Start-SupportButton.ps1 -TestSend
```

`-SelfTest` runs 26 checks over the logic: config defaults and validation, request id shape, file-name cleaning, message formatting (with and without IP, empty problem, escaping), CSV logging including a problem text with commas, and the package builder. It needs no window, no microphone and no network.

`-DryRun` builds a real package on the machine and prints the message. `-TestSend` sends one test message to the configured webhook and reports the result.

## Requirements and limits

- Windows with Windows PowerShell 5.1 or PowerShell 7.
- Recording uses MCI (`winmm.dll`), so no audio library is needed. The default recording device must exist.
- Screenshot capture uses `System.Drawing` and grabs the whole virtual screen.
- Slack/Teams/generic webhooks take text only; only Telegram receives the files as attachments.
- The config file holds the token. Keep it out of source control and give it file permissions the user cannot read if you can. It is never written to the log.
- The script does not install anything and does not need admin rights.

## License

MIT. See [LICENSE](LICENSE).
