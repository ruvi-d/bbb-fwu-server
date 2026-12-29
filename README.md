# bbb-fwu-server

A self-hosted [Eclipse hawkBit](https://eclipse.dev/hawkbit/) server, in
Docker Compose, that BeagleBone Black boards running the `bbb-ota` build of
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky) poll for
firmware updates. The device side is in
[README-OTA.md](https://github.com/ruvi-d/yocto-hockey-poky/blob/main/README-OTA.md).

The server only stores and hands out `.swu` bundles that the build has
already signed and encrypted. It never holds the signing key, the CA key or
the AES key.

The boards sit on the direct Ethernet link run by
[quick-dhcp-server](https://github.com/ruvi-d/quick-dhcp-server) (host `10.0.0.1/24`, DHCP
from `10.0.0.2`, NAT to the internet). hawkBit's device API is published
on that link's host address, so it needs nothing from quick-dhcp-server
beyond the address being up.

```
 board (10.0.0.x)  --- http://10.0.0.1/DEFAULT/controller/v1/bbb-<mac> --->  proxy (nginx)
                                                                              |  DDI paths only
 localhost only:                                                              v
   http://127.0.0.1:8080  Management API, Swagger UI  ------------------->  hawkbit  -->  postgres
   http://127.0.0.1:8088  web UI (hawkbit-ui)  --> Management API            (monolith)  -->  artifacts volume
```

| Service | Image | Published on |
|---|---|---|
| `proxy` | `nginx:1.30.9-alpine` | `10.0.0.1:80`: only `/{tenant}/controller/...` (DDI), everything else 404 |
| `hawkbit` | `hawkbit/hawkbit-update-server:1.2.2` (DDI + Management API) | `127.0.0.1:8080` |
| `ui` | `hawkbit/hawkbit-ui:1.2.2` | `127.0.0.1:8088` |
| `postgres` | `postgres:17.12-alpine` | not published |

**Lab only: plain HTTP.** There is no TLS on the device link. The gateway
token travels in the clear, and so do the bundles, which are signed and
encrypted anyway. Use this only on an isolated segment like
quick-dhcp-server's.

## Requirements

- Linux with Docker and the Compose v2 plugin, your user in the `docker`
  group. No root needed.
- `curl`, `jq`, `ip`.
- quick-dhcp-server started on the device NIC (`sudo ./setup.sh
  start <iface>`), so `10.0.0.1` exists. Docker refuses to start the proxy
  until it does.
- A DHCP range larger than the number of boards you expect to support. Before
  starting quick-dhcp-server, set `CLIENT_IP_START` and `CLIENT_IP_END` at the
  top of its `setup.sh`: for example, `10.0.0.2` to `10.0.0.20` gives 19
  addresses. Leave some spare, since a lease stays taken for 12 hours after a
  board is unplugged. If both are the same address, only one board gets a lease.

## Use

```sh
./hawkbit.sh init         # once: .env with random passwords and gateway token (mode 600, git-ignored)
./hawkbit.sh up           # start/update the containers, wait, configure the tenant
./hawkbit.sh restart      # down, then up (the database and artifacts volumes stay)
./hawkbit.sh status       # containers, and checks of both endpoints
./hawkbit.sh local-conf   # HOCKEY_HAWKBIT_* lines for yocto local.conf
./hawkbit.sh logs hawkbit # follow a service's logs
./hawkbit.sh down         # stop (the database and artifacts volumes stay)
./hawkbit.sh purge        # stop and delete those volumes too (asks first; -y to skip)
```

`up` runs `configure`, which can also be run on its own. It is idempotent and:

- turns on gateway token authentication with `HAWKBIT_GATEWAY_TOKEN`;
- sets the polling time and overdue time (`HAWKBIT_POLLING_TIME`,
  `HAWKBIT_POLLING_OVERDUE_TIME`, 5 minutes each);
- creates the software model:

  | Kind | Key | Holds |
  |---|---|---|
  | Software module type | `os` (built in, max 1 per set) | `hockey-update-os-*.swu`: root filesystem only |
  | Software module type | `full` (max 1 per set, needs an artifact) | `hockey-update-full-*.swu`: root filesystem and bootloader |
  | Distribution set type | `hockey-ota` (tenant default) | one module of either type |

The UI is at <http://127.0.0.1:8088>. The Management API and its Swagger UI
are at <http://127.0.0.1:8080> (`/swagger-ui/index.html`). From another
machine, use an SSH tunnel: `ssh -L 8088:127.0.0.1:8088 -L 8080:127.0.0.1:8080 <host>`.

### Users

Both users are in tenant `DEFAULT`, with passwords from `.env`:

| User | Role | For |
|---|---|---|
| `admin` | `TENANT_ADMIN` | UI, assignments, rollouts, tenant configuration. The default `admin`/`admin` no longer works. |
| `ci` | `REPOSITORY_ADMIN` | Uploads only: software modules, artifacts, distribution sets. It cannot assign to targets or change the tenant. |

Passwords are set in plain text (`{noop}`) in the container's environment,
from `.env`. To change one, edit `.env` and run `./hawkbit.sh up`. This does
not work for `DB_PASSWORD`: Postgres only reads it when it creates its volume.

## Device build ([yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky))

Add the output of `./hawkbit.sh local-conf` to
`bitbake-builds/hockey-bbb-ota/build/conf/local.conf` (not tracked by git):

```
HOCKEY_HAWKBIT_URL = "http://10.0.0.1"
HOCKEY_HAWKBIT_TENANT = "DEFAULT"
HOCKEY_HAWKBIT_GATEWAY_TOKEN = "<from .env>"
```

Leave `HOCKEY_HAWKBIT_CAFILE` and `HOCKEY_HAWKBIT_NOCHECKCERT` unset: with
an `http://` URL there is no certificate. Each board shows up as
`bbb-<eth0 MAC, no colons>` on its first poll (`HOCKEY_HAWKBIT_POLLDELAY`
seconds after SWUpdate starts, then every polling time), with the
attributes `board`, `hwrevision` and `version`.

## Publish an update

Build the bundle with a new `HOCKEY_OTA_VERSION`, then:

```sh
./swu-upload.sh --version 0.2.0 \
    ~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb-ota/build/tmp/deploy/images/beaglebone-yocto/hockey-update-os-beaglebone-yocto.swu
```

It creates the software module (`hockey-update-os` / `hockey-update-full`,
type `os` / `full`, from the file name), uploads the `.swu` as its only artifact (the
symlink is resolved, so hawkBit gets the timestamped name, and hawkBit
checks the SHA-256), and creates a distribution set with the same name and
version. It prints the set's id on stdout. A name and version that
already exist are refused: bump the version.

To deploy it to one board at once, add `--assign bbb-<mac>` (repeatable;
this uses the `admin` user). Or assign in the UI (drag the set onto the
target), or start a rollout there.

In CI, the script needs only `curl`, `jq` and `sha256sum`, and takes the server
and credentials from the environment instead of `.env`: `HAWKBIT_MGMT_URL`,
`HAWKBIT_USER`, `HAWKBIT_PASSWORD` (the `ci` user), and for `--assign`
`HAWKBIT_ASSIGN_USER` / `HAWKBIT_ASSIGN_PASSWORD`.

### Deployment rules (from the device side)

- **One `.swu` per software module, one module per distribution set.** The
  device downloads at most one artifact per action, and skips any whose name
  does not end in `.swu`.
- **Action type `forced` or `soft`**: both install at once. **Never set a
  maintenance window.** Outside the window, hawkBit tells the device to skip,
  and the device closes the action as *success* without installing.
- **An action takes a reboot to finish.** The device reports "Update
  Installed, Testing Pending" and reboots. The action is closed only after
  the new slot boots: success once it is confirmed, or failure after up to
  4 boots and a rollback (several minutes). While an install is still
  unconfirmed, the device ignores new actions. hawkBit has no action timeout
  by default; keep it that way, or allow at least 15 minutes.
- **Rollouts**: groups with an error threshold, for example 1 board, then
  10 %, then the rest, stopping when a group's error rate goes over the
  threshold. Roll out `full` sets more slowly, with a smaller first
  group: the bootloader is not A/B, and a board whose bootloader update fails
  needs a reflash.

## Checking the server

Simulate a device (this creates target `bbb-test`):

```sh
. ./.env
curl -H "Authorization: GatewayToken $HAWKBIT_GATEWAY_TOKEN" http://10.0.0.1/DEFAULT/controller/v1/bbb-test
```

The reply has `config.polling.sleep`. After a set is assigned to `bbb-test`
it also has `_links.deploymentBase`. That document's
`chunks[].artifacts[]._links.download-http.href` downloads the bundle with
the same header, and honours `Range:` (HTTP 206). Without the token, every
DDI call gets 401. On the device link, anything outside
`/{tenant}/controller/` gets 404, and port 8080 is closed. Delete `bbb-test`
afterwards, in the UI or with
`curl -u admin:$HAWKBIT_ADMIN_PASSWORD -X DELETE http://127.0.0.1:8080/rest/v1/targets/bbb-test`.

## Operations

- **Backups**: back up the `bbb-fwu-server_db` and `bbb-fwu-server_artifacts`
  volumes **together**: the database refers to artifacts by hash. With
  the containers stopped:

  ```sh
  ./hawkbit.sh down
  for v in db artifacts; do
      docker run --rm -v bbb-fwu-server_$v:/v:ro -v "$PWD/backup":/b alpine tar czf /b/$v.tgz -C /v .
  done
  ./hawkbit.sh up
  ```

  Restore the same way into empty volumes (`tar xzf`), with the same `.env`
  (database password, token). Test the restore before relying on it.
- **Starting over**: `./hawkbit.sh purge` removes the containers and both
  volumes: targets, action history, software modules and uploaded bundles.
  `.env` is kept, so after `./hawkbit.sh up` the boards register again with
  the same gateway token. There is no undo: take a backup first if in doubt.
  For new passwords and a new token as well, delete `.env` after the purge
  (not before) and run `./hawkbit.sh init`.
- **Upgrading hawkBit**: change `HAWKBIT_VERSION` in `.env` (both
  hawkBit images use it) and run `./hawkbit.sh up`. hawkBit migrates the
  database at start-up, so try the new version on a copy of the volumes
  first, and read the release notes.
- **Logs and metrics** (Spring Boot actuator) are only reachable on
  `127.0.0.1:8080`, never through the proxy.
- **Rotating the gateway token**: there is one token per tenant. First ship
  a device update that carries the new token, while the old one still
  works. Then change `HAWKBIT_GATEWAY_TOKEN` in `.env` and run
  `./hawkbit.sh configure`. Boards that missed the update stop reaching the
  server. Move to per-target tokens before production.
- **After a host reboot**: nothing starts by itself. Start
  quick-dhcp-server, then run `./hawkbit.sh up`. The same goes for a
  container that crashes: it stays down until the next `up`.
- **Reflashing a board with bbb-flasher** on the same NIC: stop
  quick-dhcp-server first (two DHCP servers can't share the link), start it
  again afterwards, then run `./hawkbit.sh up` if the proxy is down (it
  normally keeps running: the published port comes back with the address).
  The freshly flashed board keeps its bbb-flasher lease (`192.168.77.x`)
  until it renews it, and can't reach `10.0.0.1` until then: power-cycle
  it, or run `ifdown eth0; ifup eth0` on its serial console. A reflash
  clears the board's U-Boot environment, so its old action state
  is gone. hawkBit keeps the target and its history.

## Not done yet

- TLS on the device link: a reverse proxy certificate from a private CA
  (`HOCKEY_HAWKBIT_CAFILE` on the device), with an IP SAN for `10.0.0.1`
  or a DNS name served on the link.
- Per-target security tokens, or mutual TLS, instead of the shared gateway
  token.
- Failure-path tests (rollback, wrong signing key).

## License

MIT — see [LICENSE](LICENSE).
