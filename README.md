# macping

Ask your Mac over Telegram whether it is **online** and **plugged in** – and where it is.

A tiny macOS LaunchAgent written in plain bash. No Homebrew, no Python, no
open ports: the Mac polls a Telegram bot, so it works behind any NAT or
firewall.

```
You:    status
Bot:    ✅ Online · 23 Dec 16:52:00
        🔌 On AC power since 09:10 (7 h 42 min)
        Battery 99%, finishing charge

        📊 Average of the last 10 min
        CPU 48% ▲ higher than usual
           usually 7–20%
           last 24 h: average 14%, peak 85% (10:30)
           busiest app: Google Chrome (45% of one core)
        RAM 70% ● normal
           usually 62–70%
           last 24 h: average 67%, peak 74% (15:10)

        ⏱ Up 7 d 23 h
        💤 No data for 8 h 15 min of the last 24 h (asleep or off)
```

## Features

- **Status in perspective** – send any message to get power source, battery, CPU, RAM and uptime. CPU and RAM are the average of the last 10 minutes, compared with *your* normal range of the last 7 days and with the last 24 hours. The comparison starts after 6 hours of data.
- **History** – `/history` shows the last 24 hours as bars, the last 7 days as averages, and what happened: unplugged, plugged in, asleep, off, no internet.
- **Location on demand** – `/location` returns a map pin. Uses CoreLocation (Wi-Fi positioning, typically 10–50 m) and falls back to IP geolocation (city level).
- **Watch mode** – `/watch` sends an "alive" ping with the full status every 5 minutes and an alert within about a second of the charger being unplugged (and when it is plugged in again). `/stop` ends it. The mode survives restarts, and the Mac does not go into idle sleep while it is on.
- **Theft alarm** – in watch mode, unplugging the charger also starts a persistent alarm sound whose volume rises step by step (10 % for 30 s, then 20 %, 30 % … up to a cap). It stops automatically when power is back, or at any time with `/stop`. The alarm always rings through the **built-in speakers**, even if headphones are connected; your previous output device and volume are restored afterwards. It does not need the network.
- **Low battery warning** – a message at 20 % and again at 10 % when the Mac is not plugged in, also without watch mode. Change or switch off the levels with `LOW_BATTERY` at the top of `macping.sh`.
- **Silence alarm (optional)** – closing the lid or cutting the Wi-Fi also cuts macping off. With a small script on your own server, the server notices the silence and raises the alarm instead. See [Silence alarm](#silence-alarm).
- **Watch other programs (optional)** – get an alert when a background program of yours stops working. See [Watching other programs](#watching-other-programs).
- **Nothing gets lost** – alerts wait in an outbox until Telegram has accepted them, so they arrive even after an outage. Messages you send while the Mac is asleep, offline or restarting are answered later, in order.
- **Tidy chat** – previous replies and your request are deleted, but only after the new answer has arrived.
- **Private** – only reacts to messages from your own chat ID; everything else is ignored.
- **Zero dependencies** – uses only tools that ship with macOS (`bash`, `awk`, `curl`, `pmset`, `launchctl`). The Xcode Command Line Tools are needed only for the optional helpers (precise location, forcing the built-in speakers).

## Requirements

- macOS (tested on Intel, macOS 15)
- A Telegram account
- Optional, for precise `/location`: Xcode Command Line Tools (`xcode-select --install`)

## Install

1. Create a bot with [@BotFather](https://t.me/BotFather) (`/newbot`) and copy the token.
   Use a **dedicated bot** – see [Limitations](#limitations).
2. Send `/start` to your new bot.
3. Run the installer **without `sudo`**:

   ```bash
   git clone https://github.com/lars4/macping.git
   cd macping
   bash install.sh
   ```

   The installer asks for the token, detects your chat ID, builds the location helper (if the Command Line Tools are present) and starts the agent. You should get a status message within seconds.

4. For precise location, grant access once:

   ```bash
   open ~/.macping/MacPingLoc.app
   ```

   Allow the location prompt. Location Services must be enabled in System Settings.

## Usage

| Message | Reply |
| --- | --- |
| `/status` or any text | Power, battery, CPU and RAM in perspective, uptime |
| `/history` | Last 24 hours, last 7 days, events |
| `/location` | Location link and map pin |
| `/watch` | Start watch mode: status every 5 min, instant alert and rising alarm on unplug |
| `/stop` | End watch mode and silence the alarm |
| `/help` | List of commands |

No reply means the Mac is off, asleep or offline. It answers as soon as it is back.

### How "usual" is calculated

Every 30 seconds macping takes a CPU and RAM sample and condenses them into 10-minute blocks. The usual range is the middle 80 % of all blocks of the last 7 days. A value is only called higher or lower than usual if it lies outside that range **and** at least 5 points away from the middle.

RAM is app memory + wired + compressed, the same definition as "Memory Used" in Activity Monitor.

## Silence alarm

While watch mode is on, macping can check in with a server of yours every minute. If the check-ins stop, the server knows that the Mac is asleep, off, offline or gone, and can alert you. Add two lines to `~/.macping/config` and restart macping:

```
HEARTBEAT_URL=https://example.com/mac.php
HEARTBEAT_KEY=a-long-random-key
```

macping sends a POST request with these fields and expects the plain text answer `ok`:

| Field | Value |
| --- | --- |
| `key` | your `HEARTBEAT_KEY` |
| `watch` | `on`, or `off` once when watch mode ends |
| `power` | `ac` or `battery` |
| `battery` | percent, may be empty |
| `t` | time of the check-in (Unix time) |

The server part is up to you: remember the time of the last request with `watch=on`, and let a cron job send you a message if it is older than about three minutes. `watch=off` is repeated until the server has confirmed it, so ending watch mode does not cause a false alarm. In watch mode, macping's messages show whether the silence alarm is armed.

## Watching other programs

A background program can't tell you that it has crashed, but macping can. The program touches a file in `~/.macping/alive/` regularly, for example every minute:

```bash
echo ok > ~/.macping/alive/Backup
```

The file name is what you see in Telegram. If the file isn't touched for 15 minutes while the Mac is awake (`ALIVE_MAX`), you get an alert, and another message when the program is back. If the first line is `problem`, macping reports that too. `/status` lists all watched programs. To stop watching one, delete its file.

These alerts go through Telegram, so pick a name that doesn't say more than you want Telegram to know.

[session-simplex-bridge](https://github.com/lars4/session-simplex-bridge) supports this out of the box (`ALIVE_FILE`).

## How it works

Four small processes share the work, so a slow network never delays the alarm:

| Process | Job |
| --- | --- |
| main | receives messages (long polling) and answers them one at a time; restarts a helper if it dies |
| sampler | measures CPU, RAM and battery every 30 s, keeps the history, notices sleep |
| watcher | checks the power source every second, rings the alarm |
| sender | delivers alerts and pings, retries until Telegram has accepted them |

Files live in `~/.macping/`:

| File | Purpose |
| --- | --- |
| `config` | `BOT_TOKEN` and `CHAT_ID` (mode 600) |
| `macping.sh` | the agent script; settings are at the top |
| `MacPingLoc.app` | small Swift helper, ad-hoc signed, runs on demand |
| `audio-out` | small C helper (CoreAudio) that switches the output to the built-in speakers during the alarm |
| `samples` | samples of the last 2 hours |
| `history`, `events` | 10-minute blocks and events of the last 30 days |
| `outbox/` | alerts waiting for delivery |
| `msg_ids` | IDs of recent messages, used for cleanup |
| `watch`, `beat` | present while watch mode is on (start time, last ping) |
| `low` | battery level already warned about |
| `heart` | time of the last check-in your server has confirmed |
| `alive/` | sign-of-life files of the programs you watch |
| `alarm*` | present only while the alarm rings (loop PID, volume and output device to restore) |
| `err.log` | problems, with time stamps |

The LaunchAgent is `~/Library/LaunchAgents/com.macping.agent.plist`.

## Limitations

- **One consumer per bot.** Telegram delivers updates to a single poller or webhook. If another program already polls the same bot (or a webhook is set), macping and that program will conflict. Use a separate bot for macping.
- **Sleeping Macs don't answer.** A closed MacBook on power normally sleeps. Watch mode prevents idle sleep, but closing the lid still puts the Mac to sleep. To stay reachable while plugged in, use a clamshell setup or `sudo pmset -c sleep 0`.
- **Starts at login.** LaunchAgents run in a user session, so the Mac must be logged in after a reboot (consider enabling automatic login).
- **The alarm only rings while the Mac is awake.** It rises 10 % every 30 s up to 100 %. It uses the built-in speakers only if the `audio-out` helper was built (needs the Command Line Tools); without it, it plays through whatever output is active. Forcing the speakers while a wired headset is plugged in works on Macs that expose the "Internal Speakers" data source, which is best effort. Adjust `ALARM_START`, `ALARM_STEP`, `ALARM_STEP_SECONDS`, `ALARM_MAX` and `ALARM_SOUND` at the top of `macping.sh`.
- **Message cleanup is limited to 48 hours** by Telegram. Older messages are left alone.
- **IP geolocation is coarse** and shows the VPN exit if a VPN is active.
- macOS has no GPS; precise location comes from Wi-Fi positioning and needs nearby Wi-Fi networks.

## Troubleshooting

```bash
launchctl list | grep macping      # is the agent loaded?
cat ~/.macping/err.log             # errors from the agent
```

Test token and chat ID directly:

```bash
source ~/.macping/config
curl -s "https://api.telegram.org/bot${BOT_TOKEN}/getMe"
curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" -d "chat_id=${CHAT_ID}" -d "text=test"
```

Restart after editing the config:

```bash
launchctl kickstart -k gui/$(id -u)/com.macping.agent
```

| Symptom | Cause / fix |
| --- | --- |
| `chat not found` | You never pressed Start in your bot, or `CHAT_ID` is wrong |
| `the bot can't send messages to the bot` | `CHAT_ID` is the ID of the bot; it has to be your own |
| Bot never replies | Another process polls the bot, or you never sent `/start` to it |
| `CoreLocation failed (ERR not_authorized)` | Run `open ~/.macping/MacPingLoc.app` and allow access |
| `CoreLocation failed (ERR denied)` | Enable it for *MacPingLoc* in Privacy & Security > Location Services |
| `ERR timeout` | No Wi-Fi networks in range (Ethernet-only Mac); IP fallback is used |
| `swiftc` "SDK is not supported by the compiler" | Mismatched Command Line Tools: `sudo rm -rf /Library/Developer/CommandLineTools && xcode-select --install`, then re-run `install.sh` |

## Security notes

- Only the configured chat ID gets answers. Keep your bot token private; anyone holding it can read messages sent to the bot.
- `/location` sends your Mac's position to Telegram. Only use this on a Mac and Telegram account you control.
- The config file is created with mode 600, and the token is never passed on a command line, where other users of the Mac could read it.

## Uninstall

```bash
bash uninstall.sh
```

## License

MIT – see [LICENSE](LICENSE).
