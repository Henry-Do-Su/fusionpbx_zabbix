# Zabbix FreeSWITCH / FusionPBX Monitor

Monitor FreeSWITCH via Zabbix Agent UserParameters — no SNMP, no mod_snmp, no FreeSWITCH restarts.

Uses read-only `fs_cli -x` queries, so there is no impact on active calls. Works with Zabbix agent 2 or the classic agent, and the template imports into Zabbix 7.0 or newer.

## What you get

- **Sessions and capacity:** current / 5-minute peak / max sessions, CPS against the CPS limit, idle CPU against `min-idle-cpu`
- **Calls:** active calls, channels, gateway (trunk) channels, SIP registrations
- **Per-gateway discovery:** health, registration state, OPTIONS ping time, inbound / outbound / failed calls per minute, and a down alert that also covers IP-authenticated trunks
- **Health:** ready state, uptime, restart detection, version changes

## How it works

The template polls three JSON "master" items. Every other item is a Zabbix *dependent item* that reads its value from one of them with JSONPath:

| Master item | Source | Interval |
|---|---|---|
| `freeswitch.status.json` | `json {"command":"status"}` | `{$FS.INTERVAL}` (30s) |
| `freeswitch.counts.json` | `show calls/channels/registrations count`, gateway channels | `{$FS.INTERVAL}` (30s) |
| `freeswitch.gateways.json` | `sofia xmlstatus gateway` | `{$FS.GW.INTERVAL}` (1m) |
| `freeswitch.status.ready` | ready check (plain 0/1 item) | `{$FS.INTERVAL}` (30s) |

That works out to 6 or 7 `fs_cli` runs per poll instead of one per item, and all values in a poll come from the same moment.

If FreeSWITCH can't be queried (it's down, the ESL password is wrong, or the fs_cli path is wrong), the items show as **not supported, with the reason**, instead of recording a misleading 0. `freeswitch.status.ready` is the exception: it returns 0 so the "FreeSWITCH is down" alert fires.

## Metrics

| Item key | Description |
|---|---|
| `freeswitch.status.ready` | 1 = ready, 0 = down / not ready / unreachable over ESL |
| `freeswitch.sessions.current` | Active sessions |
| `freeswitch.sessions.peak` / `.peak5min` | Peak sessions since start / last 5 minutes |
| `freeswitch.sessions.max` | Configured max-sessions |
| `freeswitch.sessions_per_sec.current` / `.peak5min` | CPS now / 5-minute peak |
| `freeswitch.sessions_per_sec.max` | Configured CPS limit |
| `freeswitch.cpu.idle` / `.idle_min` | Idle CPU / configured min-idle-cpu (0 = disabled) |
| `freeswitch.uptime.seconds` | Uptime |
| `freeswitch.version` | FreeSWITCH version |
| `freeswitch.calls.total` | Active calls |
| `freeswitch.channels.count` | Active channels |
| `freeswitch.gateway.channels` | Channels through a FreeSWITCH gateway (mostly outbound trunk legs; IP-auth inbound calls arrive on the profile) |
| `freeswitch.registrations.count` | SIP registrations |
| `freeswitch.gateways.total` / `.failed` | Gateways / gateways not healthy |

**Gateway discovery** creates these for each gateway: `freeswitch.gateway.ok[]`, `.state[]`, `.status[]`, `.pingtime[]`, `.calls_in.rate[]`, `.calls_out.rate[]`, `.failed_calls_out.rate[]`. FusionPBX names gateways by UUID, so item names and alerts use the gateway's proxy.

A gateway counts as **down** when FreeSWITCH reports its status as `DOWN` (registration failed, or OPTIONS pings failing on a non-registering trunk) or its state is `FAILED`, `FAIL_WAIT`, `TIMEOUT`, `EXPIRED`, `DOWN` or `UNREGED`.

## Triggers

| Severity | Trigger |
|---|---|
| DISASTER | FreeSWITCH is down or not responding on the event socket (2 checks) |
| HIGH | Gateway {proxy} is down for `{$FS.GW.DOWN.PERIOD}` |
| HIGH | Sessions above `{$FS.SESSIONS.MAX.WARN}`% of max-sessions for 5m |
| HIGH | High call volume: weekdays 07:00–18:00 ≥ `{$MAX_CALLS}` calls, out of hours and weekends ≥ `{$MAX_OOH}` calls (for 1m, Zabbix server time) |
| WARNING | CPS 5-minute peak reached `{$FS.CPS.MAX.WARN}`% of the CPS limit |
| WARNING | Idle CPU below `{$FS.CPU.IDLE.MIN.WARN}`% for 5m |
| WARNING | FreeSWITCH restarted (uptime < 10m) |
| INFO | FreeSWITCH version changed |

## Macros

| Macro | Default | Purpose |
|---|---|---|
| `{$MAX_CALLS}` | `160` | Calls that count as high volume, weekdays 07:00–18:00 |
| `{$MAX_OOH}` | `20` | Calls that count as high volume out of hours and at weekends |
| `{$FS.INTERVAL}` | `30s` | Status / counts polling interval |
| `{$FS.GW.INTERVAL}` | `1m` | Gateway polling interval |
| `{$FS.SESSIONS.MAX.WARN}` | `80` | % of max-sessions to alert at |
| `{$FS.CPS.MAX.WARN}` | `80` | % of the CPS limit to alert at |
| `{$FS.CPU.IDLE.MIN.WARN}` | `20` | Idle CPU % to alert below |
| `{$FS.GW.DOWN.PERIOD}` | `3m` | How long a gateway must be down before alerting |
| `{$FS.GW.NAME.MATCHES}` / `NOT_MATCHES` | `.*` / `CHANGE_IF_NEEDED` | Filter discovered gateways by name |
| `{$FS.GW.PROXY.MATCHES}` / `NOT_MATCHES` | `.*` / `CHANGE_IF_NEEDED` | Filter discovered gateways by proxy, e.g. to skip test trunks |

## Requirements

- Zabbix server/proxy **7.0 or newer** (for the template)
- Zabbix agent 2 or the classic agent (`zabbix_agentd`) on the FreeSWITCH host
- `fs_cli` usable by the agent user (see [Event socket password](#event-socket-password))

## Quick install

```bash
git clone https://github.com/Henry-Do-Su/fusionpbx_zabbix
cd fusionpbx_zabbix
sudo bash scripts/install.sh --restart
```

Then import `templates/freeswitch_template.yaml` into Zabbix and link it to your FreeSWITCH/FusionPBX hosts.

The installer:
1. Detects your Zabbix agent config, its `Include=` directory and the agent's user
2. Installs the metric script to `/etc/zabbix/scripts/` (root-owned, executable by the agent group only)
3. Installs the UserParameter config into the include directory
4. Creates or updates `/etc/zabbix/freeswitch_monitor.conf`, keeping your existing settings
5. Finds `fs_cli` automatically (or uses `--fs-cli`) and writes the path into the config
6. Runs smoke tests as the agent user and reports anything that fails
7. Optionally restarts the agent

The installer is safe to re-run, and re-running it is also how you upgrade.

### Installer options

```bash
# Explicit fs_cli path (e.g. source installs)
sudo bash scripts/install.sh --fs-cli /usr/local/freeswitch/bin/fs_cli

# Restart the agent when done
sudo bash scripts/install.sh --restart

# Environment variables (for Ansible/automation)
sudo FS_CLI=/usr/bin/fs_cli RESTART_AGENT=1 bash scripts/install.sh
```

## Event socket password

`fs_cli` connects to FreeSWITCH's event socket (127.0.0.1:8021). If you have changed the event socket password from the default (you should), the agent user needs it too. Put it in `/etc/fs_cli.conf`:

```ini
[default]
host => 127.0.0.1
port => 8021
password => YOUR_EVENT_SOCKET_PASSWORD
```

```bash
sudo chown root:zabbix /etc/fs_cli.conf
sudo chmod 640 /etc/fs_cli.conf
```

Don't pass the password with `-p` in `FS_CLI_ARGS`: command-line arguments are visible to every user in `ps`.

> **Security note:** anyone who can use the event socket can control FreeSWITCH, not just read it. Giving the Zabbix agent user `fs_cli` access gives it that power too. Keep the event socket bound to localhost with its ACL in place, and treat the agent host account accordingly.

## Configuration

`/etc/zabbix/freeswitch_monitor.conf` is read by the metric script on every run:

```bash
FS_CLI="/usr/bin/fs_cli"         # fs_cli path (set by install.sh)
FS_TIMEOUT=5                     # seconds per fs_cli command
FS_CLI_ARGS=""                   # extra fs_cli args, e.g. "-H 127.0.0.1 -P 8021" (no passwords)
```

## Upgrading from the previous version

1. On each FreeSWITCH host: `git pull && sudo bash scripts/install.sh --restart`.
   - This also fixes the `FS_CLI` path if an earlier install left a wrong one in the config.
2. Import the new template over the old one, with **Delete missing** ticked for items, triggers and graphs. Existing items keep their history.

Update the agents first. The old single-value agent keys are still defined, so hosts linked to the old template keep working until you import the new one.

`freeswitch.calls.inbound` and `freeswitch.calls.outbound` have been removed from the template. FreeSWITCH ignores the inbound/outbound argument of `show calls count`, so they always equalled `freeswitch.calls.total`. Per-gateway inbound/outbound call rates replace them.

## Manual install

```bash
mkdir -p /etc/zabbix/scripts
install -o root -g zabbix -m 750 scripts/freeswitch_metric.sh /etc/zabbix/scripts/
install -o root -g zabbix -m 640 conf/freeswitch_monitor.conf.example /etc/zabbix/freeswitch_monitor.conf
install -o root -g root -m 644 conf/userparameter_freeswitch.conf /etc/zabbix/zabbix_agent2.d/
# Edit FS_CLI in /etc/zabbix/freeswitch_monitor.conf to match your system
systemctl restart zabbix-agent2
```

## Testing

```bash
# Via the agent
zabbix_agent2 -t freeswitch.status.ready
zabbix_agent2 -t freeswitch.status.json
zabbix_agent2 -t freeswitch.gateways.json

# The script directly, as the agent user (checks permissions, ESL access and parsing in one go)
sudo -u zabbix /etc/zabbix/scripts/freeswitch_metric.sh status_json
sudo -u zabbix /etc/zabbix/scripts/freeswitch_metric.sh counts_json
sudo -u zabbix /etc/zabbix/scripts/freeswitch_metric.sh gateways_json
```

## Troubleshooting

Unsupported items show the reason in Zabbix (Monitoring → Latest data, or the item's error icon).

| Message | Fix |
|---|---|
| `fs_cli not found or not executable at ...` | Re-run `install.sh --fs-cli PATH`, or set `FS_CLI` |
| `fs_cli could not query FreeSWITCH` | FreeSWITCH not running, event socket not listening on 127.0.0.1, or wrong password: see [Event socket password](#event-socket-password) |
| `fs_cli timed out` | FreeSWITCH under heavy load: raise `FS_TIMEOUT`, and set `Timeout=10` or more in the agent config |

## Repo structure

```
├── README.md
├── LICENSE
├── conf/
│   ├── userparameter_freeswitch.conf       # Zabbix UserParameter definitions
│   └── freeswitch_monitor.conf.example     # Example config (fs_cli path, timeouts)
├── scripts/
│   ├── freeswitch_metric.sh                # Metric collection script (called by the agent)
│   └── install.sh                          # Installer / upgrader (no interactive prompts)
└── templates/
    └── freeswitch_template.yaml            # Zabbix 7.0 template
```

## Design decisions

- **Master + dependent items:** a few `fs_cli` calls per poll instead of one per metric, with consistent values.
- **Structured sources:** `json status` and `sofia xmlstatus gateway` are parsed instead of human-readable console output, so FreeSWITCH formatting changes don't break parsing.
- **Fail loudly:** errors make items unsupported with a reason, rather than recording 0.
- **Plain shell + POSIX awk:** no jq or Python needed on the PBX. Tested with mawk (Debian default) and gawk.
- **Read-only, least privilege:** the script is root-owned, `UnsafeUserParameters` stays off, and it only runs read-only `fs_cli` queries.
- **Config separate from code:** paths and timeouts live in `/etc/zabbix/freeswitch_monitor.conf`, so upgrades don't overwrite them.

## Why UserParameters instead of SNMP?

- **No mod_snmp** — no extra FreeSWITCH modules to compile or maintain
- **No restarts** — deploy and update without touching running calls
- **Simple** — plain shell, easy to debug and extend

## Contributing

PRs welcome. Ideas:
- Per-domain/tenant metrics via LLD (registrations and calls per FusionPBX domain)
- Sofia profile discovery (profile state, calls per profile)
- Codec distribution metrics

## License

MIT
