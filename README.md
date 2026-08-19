# pfSense Watchdawg

A collection of `/bin/sh` scripts for monitoring and maintaining a pfSense installation.

The scripts use pfSense-specific paths and commands. Review and adapt the configuration before installing them on another system.

## Scripts

| Script | Purpose |
| --- | --- |
| [`check-nut-health.sh`](root/scripts/check-nut-health.sh) | Checks UPS status through NUT and reports success or failure. |
| [`check-nut-onbattery.sh`](root/scripts/check-nut-onbattery.sh) | Reports when the UPS is operating on battery, including available charge and runtime. |
| [`check-wan-public-ip.sh`](root/scripts/check-wan-public-ip.sh) | Detects and reports changes to the public IPv4 address. |
| [`cpu_temp_watch.sh`](root/scripts/cpu_temp_watch.sh) | Monitors CPU temperature and reports threshold transitions. |
| [`internet_self_heal.sh`](root/scripts/internet_self_heal.sh) | Checks connectivity and the WAN gateway, then renews the DHCP lease after a sustained outage. |
| [`pfsense_update_watch.sh`](root/scripts/pfsense_update_watch.sh) | Checks whether a newer pfSense version is available and reports the result. |
| [`resource_watch.sh`](root/scripts/resource_watch.sh) | Monitors memory, swap, `/tmp`, and `/var` usage. |
| [`uptime_ping.sh`](root/scripts/uptime_ping.sh) | Sends a periodic uptime heartbeat to the configured monitoring service. |

## Installation

Install the scripts under `/root/scripts/` on pfSense and connect them to the required cron jobs or monitoring hooks.

`internet_self_heal.sh` is intended to run every five minutes from root's crontab:

```cron
*/5 * * * * /root/scripts/internet_self_heal.sh
```

The scripts may require additional pfSense configuration, NUT setup, and suitable permissions. Those operational prerequisites are not included in this repository.

## Script secrets

Monitoring URLs are supplied through a local configuration overlay at:

```text
config/usr/local/etc/pfsense-script-secrets.conf
```

Create the overlay from [`config/usr/local/etc/pfsense-script-secrets.conf.example`](config/usr/local/etc/pfsense-script-secrets.conf.example), then install the resulting file as:

```text
/usr/local/etc/pfsense-script-secrets.conf
```

The real overlay is ignored by Git and must never be committed. Store its values in separate secure storage. The example contains placeholders only.

## License

This project is licensed under the MIT License. See [`LICENSE`](LICENSE) for
the complete license text.

## Limitations

- The repository does not include a Windows backup or merge utility.
- The repository does not include complete NUT installation or configuration files.
- Runtime behavior on a pfSense host has not been verified by this repository update.
