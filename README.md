# UniFi Cam Volume Alert

Monitor a UniFi Protect or other RTSP camera stream for loud audio and send a
Pushover notification when the measured mean volume crosses a configured
threshold.

This is useful for the long-requested UniFi Protect sound alert workflow:

* https://community.ui.com/questions/UniFi-Protect-Sound-Alert-Noise-Alert-Decibel-Alert-2-Year-Follow-Up/89e12217-ffc8-41d5-8084-d52503c37e4d
* https://community.ui.com/questions/Unifi-Protect-Sound-Alert-Noise-Alert-Decibel-Alert/79f708dd-f036-4d61-9f2e-9cd6ef27cc62
* https://www.reddit.com/r/UNIFI/comments/12a03r5/unifi_protect_g4_instant_notify_on_sound_trigger/

## How It Works

`unifi_volume_alert.sh` repeatedly samples the RTSP stream with FFmpeg's
`volumedetect` filter, parses the reported `mean_volume` dBFS value, and
compares it to `VOLUME_THRESHOLD`.

When the sample is at or above the threshold, the script sends one Pushover
message and then waits for `ALERT_SNOOZE_SECONDS` before sending another alert.
RTSP and Pushover transport failures are logged and retried with backoff instead
of crashing the monitor loop.

## Requirements

* Linux host with systemd
* Bash
* FFmpeg
* curl
* Pushover account, user key, and application API token
* RTSP enabled on the camera

Install OS dependencies on Debian or Ubuntu:

```bash
sudo apt-get update
sudo apt-get install -y ffmpeg curl
```

## Installation

Clone or copy this repository to `/opt/unifi-cam-volume-alert`:

```bash
sudo git clone https://github.com/clong/unifi-cam-volume-alert.git /opt/unifi-cam-volume-alert
sudo chmod +x /opt/unifi-cam-volume-alert/unifi_volume_alert.sh
```

Install the service and logrotate configuration:

```bash
sudo cp /opt/unifi-cam-volume-alert/unifi-cam-volume-alert.service /etc/systemd/system/
sudo cp /opt/unifi-cam-volume-alert/unifi-cam-volume-alert.logrotate /etc/logrotate.d/unifi-cam-volume-alert
```

Create the runtime configuration:

```bash
sudo cp /opt/unifi-cam-volume-alert/unifi-cam-volume-alert.env.example /etc/default/unifi-cam-volume-alert
sudo chmod 600 /etc/default/unifi-cam-volume-alert
sudo editor /etc/default/unifi-cam-volume-alert
```

Validate the configuration before starting the service:

```bash
sudo /opt/unifi-cam-volume-alert/unifi_volume_alert.sh --check-config
```

Start and enable the monitor:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now unifi-cam-volume-alert.service
```

Check logs:

```bash
journalctl -u unifi-cam-volume-alert.service -f
sudo tail -f /var/log/unifi-cam-volume-alert.log
```

## Configuration

Configuration is loaded from `/etc/default/unifi-cam-volume-alert` by default.
Use `--config PATH` to test another file.

Required values:

| Name | Description |
| --- | --- |
| `RTSP_URL` | Camera RTSP URL. |
| `PUSHOVER_APP_TOKEN` | Pushover application API token. |
| `PUSHOVER_USER_KEY` | Pushover user or group key. |

Common tuning values:

| Name | Default | Description |
| --- | --- | --- |
| `CAMERA_NAME` | `My camera` | Camera name included in the notification. |
| `SAMPLE_WINDOW` | `10` | Seconds of audio to sample per measurement. |
| `SAMPLE_INTERVAL` | `0` | Seconds to wait between normal, below-threshold samples. |
| `SILENCE_VOLUME_DBFS` | `-120` | Numeric value used when FFmpeg reports `-inf` for complete silence. |
| `VOLUME_THRESHOLD` | `-22` | Alert threshold in dBFS. Less negative is louder. |
| `ALERT_SNOOZE_SECONDS` | `120` | Cooldown after a successful alert. |
| `ERROR_BACKOFF_SECONDS` | `15` | Delay after RTSP or alert delivery failures. |
| `RTSP_TRANSPORT` | `tcp` | FFmpeg RTSP transport. Use `udp` if needed. |
| `FFMPEG_READ_TIMEOUT_SECONDS` | `20` | RTSP read timeout passed to FFmpeg. |
| `PUSHOVER_ENABLED` | `true` | Set to `false` for dry-run logging without sending notifications. |
| `ALERT_TITLE_TEMPLATE` | `Sound alert: {camera}` | Pushover message title. |
| `ALERT_BODY_TEMPLATE` | See env example | Pushover message body. Supports `{camera}`, `{volume}`, and `{threshold}`. |
| `PUSHOVER_DEVICE` | Empty | Optional Pushover device name. |
| `PUSHOVER_PRIORITY` | `0` | Pushover priority from `-2` through `2`. |
| `PUSHOVER_SOUND` | Empty | Optional Pushover sound name. |
| `PUSHOVER_URL` | Empty | Optional supplementary URL. |
| `PUSHOVER_URL_TITLE` | Empty | Optional supplementary URL title. |
| `PUSHOVER_TTL_SECONDS` | Empty | Optional message time to live in seconds. |
| `PUSHOVER_TIMEOUT_SECONDS` | `10` | curl timeout for the Pushover API call. |
| `PUSHOVER_RETRY_ATTEMPTS` | `3` | Attempts for retryable API/network failures. |
| `PUSHOVER_RETRY_DELAY_SECONDS` | `5` | Delay between retryable Pushover attempts. |
| `LOG_FILE` | `/var/log/unifi-cam-volume-alert.log` | File log path in addition to journald. |

For emergency priority notifications, set `PUSHOVER_PRIORITY=2` and configure
`PUSHOVER_EMERGENCY_RETRY_SECONDS` and `PUSHOVER_EMERGENCY_EXPIRE_SECONDS`.
Pushover requires emergency retries to be at least 30 seconds apart and the
expiration window to be no more than 10,800 seconds.

## Calibrating The Threshold

Run one sample without sending a notification:

```bash
sudo PUSHOVER_ENABLED=false /opt/unifi-cam-volume-alert/unifi_volume_alert.sh --once
```

Repeat this during normal ambient sound and during the sound you care about.
Set `VOLUME_THRESHOLD` between those values. FFmpeg reports dBFS values, where
`0` is the maximum and values farther below zero are quieter.
