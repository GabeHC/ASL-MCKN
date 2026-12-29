# ASL-MCKN

ASL-MCKN is a local Bash utility for AllStarLink nodes. It selects a highly connected keyed node from the public AllStarLink statistics API and asks the local Asterisk `app_rpt` module to connect or disconnect it through the existing `rpt fun` command.

## Architecture and request flow

```text
Radio DTMF input
  -> app_rpt resolves C0-C4 in [functions<NODE>] in rpt.conf
  -> the rpt.conf cmd macro starts mckn.sh <local-node> <mode>
  -> mckn.sh validates arguments, obtains its per-node flock, and reads state
  -> for C2-C4, curl downloads the public keyed-node JSON over HTTPS
  -> Python 3 validates and ranks node records; mckn.sh validates the choice
  -> mckn.sh invokes the local Asterisk CLI: rpt fun <local-node> *<mode><remote-node>
  -> on successful CLI execution, mckn.sh atomically saves the selected node and mode
```

The project has two operational components:

- `mckn.sh` is installed at `/usr/local/sbin/mckn.sh`. It validates input, serializes concurrent requests, selects nodes, runs the Asterisk CLI and maintains state.
- `setup.sh` installs `mckn.sh`, prepares the state directory and can back up and patch `/etc/asterisk/rpt.conf` with C0-C4 macros.

The statistics request is an unauthenticated HTTPS GET to `https://api.allstarlink.org/v1/stats/keyed`. Python 3 reads the returned JSON (`nodes`, each node's `node` number and `links` array) and ranks candidates by descending link count, then ascending node number for ties. MCKN skips its own node and nodes in the recent-selection history, then chooses the highest-ranked remaining candidate. The history size is configurable; its default is three nodes.

## DTMF modes

The macros are added under `[functions<NODE>]`; `<NODE>` is the local AllStarLink node number.

| Macro | Script mode | Result |
| --- | --- | --- |
| C0 | `0` | Reconnect the saved remote node using its saved mode (2, 3 or 74). |
| C1 | `1` | Ask `app_rpt` to disconnect the current/last connection. |
| C2 | `2` | Pick the most-connected eligible keyed node and connect in monitor mode. |
| C3 | `3` | Pick the most-connected eligible keyed node and connect in transceive mode. |
| C4 | `4` | Pick the most-connected eligible keyed node and connect in local monitor mode (Asterisk mode 74). |

The generated `rpt.conf` entries are:

```ini
C0=cmd,/usr/local/sbin/mckn.sh <NODE> 0
C1=cmd,/usr/local/sbin/mckn.sh <NODE> 1
C2=cmd,/usr/local/sbin/mckn.sh <NODE> 2
C3=cmd,/usr/local/sbin/mckn.sh <NODE> 3
C4=cmd,/usr/local/sbin/mckn.sh <NODE> 4
```

Reload `app_rpt` after patching or editing the configuration:

```sh
asterisk -rx "module reload app_rpt.so"
```

Manual invocation is `mckn.sh <local-node> <mode> [number-to-skip]`. Mode defaults to `2`; the local node defaults to `50445`. The optional history size defaults to `3` and accepts values from 1 to 100. For example, `mckn.sh 50445 2 5` picks the highest-ranked node outside the five most recent selections. Production macros should pass the intended local node explicitly.

## State, locking and permissions

State is kept per local node under `/var/lib/asterisk/state/<NODE>/`:

- `last_connected_node.txt` stores recent selections, newest first, without duplicates. Its age is checked on each run; history older than 12 hours is cleared. The first line is used by C0 to reconnect.
- `last_mode.txt` stores its Asterisk connection mode (`2`, `3` or `74`).
- `mckn.log` records downloads, the ranked candidates, skipped recent nodes and Asterisk command results.
- `mckn.lock` is a persistent advisory lock file used by `flock` to prevent overlapping DTMF requests from reading or changing state concurrently.

The installer creates the state base and the runtime creates the validated per-node directory. The Asterisk service account needs write access to its state directory and lock, while the installed program remains root-owned and executable. State values are checked before use. New history and mode values are written through private temporary files in the same directory and renamed into place. The lock serializes this script's own operations; it does not lock unrelated Asterisk CLI commands.

Run `setup.sh` as root so it can install the program and update `/etc/asterisk/rpt.conf`. `mckn.sh` normally runs as the account that executes the `cmd` macro (typically `asterisk`), with that account's existing access to the local Asterisk CLI. Keep the script and its parent directories writable only by administrators. Do not make the state directory world-writable. Node numbers are restricted to positive decimal digits before being used in paths or CLI commands, and downloaded data is treated as untrusted input.

## Credentials and authentication

ASL-MCKN uses **no API credentials or authentication tokens**. It has no username/password login, API key, bearer token, JWT, OAuth flow or credential store. The stats endpoint is public and is fetched with HTTPS without an authorization header. Local access is governed by Linux file ownership and permissions and by Asterisk's local CLI permissions; this is the security boundary for command execution.

## Requirements

- ASL3 or another compatible AllStarLink installation with Asterisk `app_rpt` and a working local Asterisk CLI.
- Bash, `curl` with HTTPS/TLS support, `flock` (util-linux), `awk`, and standard core utilities (`mktemp`, `mv`, `chmod`, `install`, `stat`, `date`, `tee`, `grep`, `head`, `cat`).
- Python 3 for parsing the AllStarLink JSON statistics response.
- Root access for installation and optional `rpt.conf` patching; an `asterisk` service account for normal macro execution and state ownership.
- Network access to `api.allstarlink.org` over HTTPS for modes C2-C4. Modes C0 and C1 use saved local state and do not need statistics access.
- An existing `/etc/asterisk/rpt.conf` to auto-patch. Installing the script does not require enabling auto-patching.

`setup.sh` supports APT-based systems and pacman-based HamVoIP systems. If the installer cannot identify a supported package manager, install the listed dependencies first. Package names and service-account details can vary by distribution.

## Install

Download from the repository and run as root:

```sh
curl -fL https://raw.githubusercontent.com/GabeHC/ASL-MCKN/main/setup.sh -o setup.sh
chmod 755 setup.sh
sudo ./setup.sh
```

The installer checks dependencies, downloads `mckn.sh` via HTTPS, installs it, and asks whether to add the macros. Before changing `rpt.conf`, it creates a timestamped backup beside the file (`rpt.conf.bak.YYYYMMDD-HHMMSS`) and replaces only its ASL-MCKN marked block in the matching `[functions<NODE>]` section, or appends that section if missing. Review the backup and resulting configuration, then reload `app_rpt`.

## License

MIT

73 de **BV5DJ**

