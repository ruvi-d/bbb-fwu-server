# bbb-fwu-server

A self-hosted [Eclipse hawkBit](https://eclipse.dev/hawkbit/) server, in
Docker Compose, that BeagleBone Black boards running the `bbb-ota` build of
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky) poll for
firmware updates. The device side is in
[README-OTA.md](https://github.com/ruvi-d/yocto-hockey-poky/blob/main/README-OTA.md).

The server only stores and hands out `.swu` bundles that the build has
already signed and encrypted. It never holds the signing key, the bundles' CA key
or the AES key.

hawkBit's device API is published on one network interface of the host, the
*device link*, which you name when starting the server. Any interface with an
IPv4 address that the boards can reach will do: a LAN port, Wi-Fi, or a direct
Ethernet link run by
[quick-dhcp-server](https://github.com/ruvi-d/quick-dhcp-server). The examples
here use the last one, where the host is `10.0.0.1/24`.

```
 board (10.0.0.x)  --- https://10.0.0.1/DEFAULT/controller/v1/bbb-<mac> -->  proxy (nginx)
                                                                              |  mutual TLS, DDI paths only
 localhost only:                                                              v
   http://127.0.0.1:8080  Management API, Swagger UI  ------------------->  hawkbit  -->  postgres
   http://127.0.0.1:8088  web UI (hawkbit-ui)  --> Management API            (monolith)  -->  artifacts volume
```

| Service | Image | Published on |
|---|---|---|
| `proxy` | `nginx:1.30.9-alpine` | the device link's address, port 443 (HTTPS): only `/{tenant}/controller/...` (DDI), everything else 404. Port 80 only redirects to HTTPS |
| `hawkbit` | `hawkbit/hawkbit-update-server:1.2.2` (DDI + Management API) | `127.0.0.1:8080` |
| `ui` | `hawkbit/hawkbit-ui:1.2.2` | `127.0.0.1:8088` |
| `postgres` | `postgres:17.12-alpine` | not published |

The device link uses TLS, with a certificate from a private CA that `hawkbit.sh`
makes and the boards have in their image: see [Certificates](#certificates).
Each board logs in with a certificate of its own, which names its controller ID:
see [Enrolling a board](#enrolling-a-board). It gives access as that board only,
and can be revoked.

## Terminology

One build produces one bundle, and it keeps a one-to-one mapping all the way
to the board:

```
 .swu bundle  =  artifact  -->  software module  -->  distribution set  -- assigned to -->  target
 (SWUpdate)      (the file)     (name, version,       (what gets            = an action     (a board)
                                 type os or full)      deployed)
```

### hawkBit (server)

| Term | Meaning here |
|---|---|
| Tenant | An isolated set of targets, software and settings. Only `DEFAULT` is used. It is part of the device URL: `/DEFAULT/controller/...`. |
| Target | One board. It is created on the board's first poll, with no need to register it first. |
| Controller ID | The target's unique ID, chosen by the device: `bbb-<eth0 MAC, no colons>`. |
| Attributes | Key/value pairs that the device reports about itself: `board`, `hwrevision`, `version`. Target filters can use them. |
| Artifact | An uploaded file: the `.swu`. |
| Software module | A named, versioned holder for artifacts. Its *type* says what is inside: `os` or `full`. |
| Distribution set | What is deployed to a target: a named, versioned group of software modules. Its *type* (`hockey-ota`) says which module types it may hold. Here it always holds one module. |
| Assignment, action | Assigning a set to a target creates an action, which tracks that one deployment until the device reports success or failure. |
| Target filter | A saved query that selects targets, such as `attribute.board==beaglebone-black`. |
| Rollout | Assigns one set to all targets that match a filter, group by group, and stops if too many fail. |
| DDI API | Direct Device Integration: the HTTP API that devices poll. The only API reachable from the device link. |
| Management API | The REST API behind the UI and the scripts here. Localhost only. |
| Enrolling | Giving a board its own certificate, with `./hawkbit.sh enroll`. Not a hawkBit term. |
| Gateway token | A secret shared by all devices of the tenant, which they send with every DDI request. Here only for boards that don't have a certificate yet (`DEVICE_AUTH=both`). |

### SWUpdate (device)

| Term | Meaning here |
|---|---|
| `.swu` bundle | A cpio archive with `sw-description`, its signature, and the files to install. |
| `sw-description` | The bundle's manifest: which file goes to which partition, for which board, and what to run or set afterwards. |
| suricatta | SWUpdate's daemon mode that polls a server, here hawkBit over DDI. Configured in `/etc/swupdate.cfg`. |
| Hardware compatibility | The board name and revision the device passes with `-H` (`beaglebone-black:1.0`). SWUpdate refuses a bundle whose `sw-description` does not list them. |
| Software set and mode | The part of `sw-description` to install, chosen on the device with `-e <set>,<mode>`. Here the set is `stable` and the mode is `copy-a` or `copy-b`. |
| Slot (A/B) | One of the two root filesystem partitions. An update is written to the slot that is not running, and the board then boots from it. |
| `bootenv` | U-Boot variables that SWUpdate writes last, to make U-Boot try the new slot. |
| `ustate` | The update state, kept in the U-Boot environment across the reboot: installed, confirmed or failed. SWUpdate reports it to hawkBit, which closes the action. |

SWUpdate's "software set" and hawkBit's "distribution set" are unrelated.

## Requirements

- Linux with Docker and the Compose v2 plugin, your user in the `docker`
  group. No root needed.
- `curl`, `jq`, `ip`, `openssl` (3.0 or later), and `ssh` to enroll boards.
- A network interface with an IPv4 address, on the boards' network
  (`ip -br -4 addr` lists them). If it has several, the first is used. The
  address should not change, because it is built into the boards' image: use a
  static address or a DHCP reservation.
- A DHCP server for the boards, with a range larger than the number of boards
  you expect to support.
- An NTP server that the boards can reach: they need the right time to accept
  the server's certificate. The default, `pool.ntp.org`, needs internet access
  (`HOCKEY_NTP_SERVERS` in the device build).

With quick-dhcp-server, `sudo ./setup.sh start <iface>` provides the address, DHCP
and internet access (NAT):

- It gives the interface the address `10.0.0.1`. Run it before `./hawkbit.sh up`.
- For the DHCP range, before starting it, set `CLIENT_IP_START` and `CLIENT_IP_END` at the
  top of its `setup.sh`: for example, `10.0.0.2` to `10.0.0.20` gives 19
  addresses. Leave some spare, since a lease stays taken for 12 hours after a
  board is unplugged. If both are the same address, only one board gets a lease.

## Use

```sh
./hawkbit.sh init         # once: .env with random passwords and gateway token (mode 600, git-ignored)
./hawkbit.sh up <iface>   # make certificates if needed, start/update the containers, wait, configure the tenant
./hawkbit.sh restart <iface> # down, then up (the database and artifacts volumes stay)
./hawkbit.sh status       # containers, and checks of both endpoints
./hawkbit.sh enroll <ip>  # give the board at <ip> its own certificate
./hawkbit.sh devices      # the boards: version, last poll, certificate
./hawkbit.sh revoke <id>  # refuse a board's certificate from now on
./hawkbit.sh local-conf   # HOCKEY_HAWKBIT_* lines for yocto local.conf
./hawkbit.sh ca-cert      # the CA certificate for the boards' image
./hawkbit.sh logs hawkbit # follow a service's logs
./hawkbit.sh down         # stop (the database and artifacts volumes stay)
./hawkbit.sh purge        # stop and delete those volumes too (asks first; -y to skip)
```

`<iface>` is the device link, for example `eth1`. It is not remembered: give it
each time. To move the server to another interface, run `up` with the new one,
and see [Changing the server's address](#changing-the-servers-address).

`up` runs `configure`, which can also be run on its own. It is idempotent and:

- sets how boards log in, from `DEVICE_AUTH` (see [Enrolling a board](#enrolling-a-board));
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
from `.env`. To change one, edit `.env` and run `./hawkbit.sh up <iface>`. This does
not work for `DB_PASSWORD`: Postgres only reads it when it creates its volume.

### Certificates

`up` and `restart` make these in `tls/` (git-ignored) when they are needed:

| File | What | Lifetime |
|---|---|---|
| `tls/ca/ca.cert.pem` | CA certificate, in the boards' image. Print it with `./hawkbit.sh ca-cert`. | 10 years, never replaced by the script |
| `tls/ca/ca.key.pem` | CA key. Only needed to issue a server certificate, so it can be kept elsewhere in between. Not mounted in any container. | |
| `tls/server/server.{cert,key}.pem` | The proxy's certificate, for the device link's IP address, and its key | 825 days |
| `tls/device-ca/ca.{cert,key}.pem` | A second CA, which issues the boards' own certificates, and its key. Needed to enroll a board. Not mounted in any container. | 20 years, never replaced by the script |
| `tls/device-ca/issued/`, `revoked/` | A copy of each board's certificate (never its key) | 10 years |
| `tls/server/device-ca.cert.pem`, `revoked.conf` | What the proxy checks the boards' certificates with | |

`up` issues a new server certificate if the address has changed or fewer than 90
days are left. The boards notice nothing: they trust the CA. So run `up` at
least once in the 90 days before the expiry date that `./hawkbit.sh status`
shows. **If the certificate expires, no board gets updates** until the next `up`.

A lost or new CA locks out every board until it gets an image with the new CA
certificate, by a local install or a reflash. Back up `tls/ca`. `purge` keeps it.
Losing `tls/device-ca` is less bad: every board has to be enrolled again.

The CA in `tls/ca` is not the one that signs the bundles, which this server never has.

### Enrolling a board

```sh
./hawkbit.sh enroll 10.0.0.14
```

This logs in to the board as `root` over SSH. The board makes a key, which never
leaves it, and the script signs a certificate for the board's controller ID. Both end
up in `/data/hockey/tls/device.pem` on the board. Updates keep that file, and SWUpdate
uses it from its next poll. A board needs it once, and again after a reflash, which
wipes `/data`.

If the board already has a certificate, the script asks first (`-y` to skip), and
revokes the old one. `./hawkbit.sh devices` lists the boards that are enrolled.

The proxy checks the certificate and passes its controller ID to hawkBit, which only
accepts it for that board's own URLs. `DEVICE_AUTH` in `.env` says what else is accepted:

| `DEVICE_AUTH` | Boards log in with |
|---|---|
| `mtls` (in a new `.env`) | Their certificate only |
| `both` (if it is not set) | Their certificate or the shared gateway token |

`./hawkbit.sh revoke <id>` shuts out a board at once, with 403. With `both`, it can
still use the gateway token.

Without SSH, `./hawkbit.sh sign-csr <id> <file>` signs a certificate request and prints
the certificate. The board's file is the key followed by the certificate.

To move boards from the token to certificates:

1. With `DEVICE_AUTH=both`, enroll every board. An image without mutual TLS ignores the
   certificate.
2. Deploy an image built with `HOCKEY_HAWKBIT_MTLS = "1"`. A board that is not enrolled
   refuses it, and the action fails.
3. When every board uses its certificate (`cert=<controller ID>` in
   `./hawkbit.sh logs proxy`), set `DEVICE_AUTH=mtls` and run `./hawkbit.sh up <iface>`.
   A board that goes back to an image with only the token can't poll after that.

## Device build ([yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky))

With the server running, copy the CA certificate into the OTA keys folder (not
tracked by git, and visible in the dev container):

```sh
./hawkbit.sh ca-cert > ~/projects/yocto-hockey-poky/keys/hockey-ota/hawkbit-ca.pem
```

Then add the output of `./hawkbit.sh local-conf` to
`bitbake-builds/hockey-bbb-ota/build/conf/local.conf` (not tracked by git):

```
HOCKEY_HAWKBIT_URL = "https://10.0.0.1"
HOCKEY_HAWKBIT_CAFILE = "${HOCKEY_KEYS_DIR}/hawkbit-ca.pem"
HOCKEY_HAWKBIT_TENANT = "DEFAULT"
HOCKEY_HAWKBIT_MTLS = "1"
```

After flashing a board, [enroll it](#enrolling-a-board). Until then it can't poll, but
keeps trying.

The URL must be `https://`: the HTTP port only redirects, and on plain HTTP anyone on
the network could send the board elsewhere. Leave `HOCKEY_HAWKBIT_NOCHECKCERT` unset,
or the board accepts any server.

A board confirms an update without contacting the server, so an update with a
wrong URL or CA certificate is not rolled back. Try such a change on one board
first. Boards with an image from before TLS need a reflash.

Each board shows up as
`bbb-<eth0 MAC, no colons>` on its first poll (`HOCKEY_HAWKBIT_POLLDELAY`
seconds after SWUpdate starts, then every polling time), with the
attributes `board`, `hwrevision` and `version`.

### Changing the server's address

The URL is built into the image, so boards keep polling the old address until
they run an image with the new one:

1. Put the new `HOCKEY_HAWKBIT_URL` in `local.conf`, bump `HOCKEY_OTA_VERSION`
   and build a bundle.
2. Deploy it while the server is still on the old address, then run
   `./hawkbit.sh up <new iface>`, which also issues a certificate for the new
   address. Boards that missed it need a local install
   with `swupdate-client`, or a reflash.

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
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc \
    -keyout /tmp/bbb-test.key -subj /CN=bbb-test -out /tmp/bbb-test.csr
./hawkbit.sh sign-csr bbb-test /tmp/bbb-test.csr > /tmp/bbb-test.crt
curl --cacert tls/ca/ca.cert.pem --cert /tmp/bbb-test.crt --key /tmp/bbb-test.key \
    https://<device link address>/DEFAULT/controller/v1/bbb-test
```

The reply has `config.polling.sleep`. After a set is assigned to `bbb-test`
it also has `_links.deploymentBase`. That document's
`chunks[].artifacts[]._links.download-http.href` downloads the bundle with
the same certificate, and honours `Range:` (HTTP 206). Another board's URL gets 401, a
revoked certificate 403, and no certificate 400 (401 with `DEVICE_AUTH=both`, unless
there is a gateway token). On the device link, anything outside
`/{tenant}/controller/` gets 404, and port 8080 is closed. Port 80 answers everything with a redirect (308).
Afterwards, run `./hawkbit.sh revoke bbb-test`, and delete `bbb-test` in the UI or with
`curl -u admin:$HAWKBIT_ADMIN_PASSWORD -X DELETE http://127.0.0.1:8080/rest/v1/targets/bbb-test`.

## Supporting another board or image

One server can serve several boards and images at once. Most of the work is
in the device build. The server needs no new containers or proxy rules: any device
that is enrolled and polls the DDI API shows up as a target.

Only the BeagleBone Black with `hockey-ota-image` has been built and tested.
Treat the steps below as a checklist, not as a tested port. Paths are in
`meta-hockey-ota/` of
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky) unless
noted.

### 1. Choose the names

The examples below add a Raspberry Pi 4:

| Name | BeagleBone Black | Example | Where it is used |
|---|---|---|---|
| Yocto machine | `beaglebone-yocto` | `raspberrypi4-64` | Bundle file name |
| SWUpdate board and revision | `beaglebone-black:1.0` | `raspberrypi4:1.0` | `-H`, `sw-description`, `board` and `hwrevision` attributes |
| Controller ID prefix | `bbb-` | `rpi4-` | Target names in hawkBit |
| Module and set name | `hockey-update-os` | `hockey-update-os-rpi4` | `swu-upload.sh --name` |

### 2. Device build: a different image on the same board

To only add packages, change `hockey-ota-image` and publish as usual. Nothing
else is needed. For a separate image:

1. Create the image recipe next to `recipes-core/images/hockey-ota-image.bb`
   and have it `require` that file. It then keeps what updates depend on:
   `packagegroup-hockey-ota`, the A/B partition layout, the `ext4.zst` output
   and the 1 GiB root filesystem size.
2. Create a bundle recipe next to `recipes-core/bundles/hockey-update-os_1.0.bb`,
   with its own `sw-description` in a folder named after the recipe. After
   `require hockey-update.inc`, set:

   ```
   HOCKEY_OTA_IMAGE = "my-image"
   SWUPDATE_IMAGES_FSTYPES[my-image] = ".rootfs.ext4.zst"
   ```

3. Keep the two images apart. The hardware check cannot do it, because the
   board is the same: each image's boards would accept the other's bundles.
   Give the new image its own build configuration in `hockey-poky.conf.json`
   (repo root), modelled on `bbb-ota`, and its own keys: set `HOCKEY_KEYS_DIR`
   in that build's `local.conf`. A bundle for the other image then fails the
   signature check.
4. To let hawkBit filter on the image, add an `identify` entry (for example
   `image`) to `recipes-core/hockey-ota-base/files/swupdate.cfg.in`. All images
   of a build share this file, so fill the value in from a variable, as
   `hockey-ota-base_1.0.bb` does for `@VERSION@`.

### 3. Device build: a different board

1. Add a configuration to `hockey-poky.conf.json` (repo root), modelled on
   `bbb-ota`, with the new `machine/<machine>` fragment and any BSP layer it
   needs.
2. Go through the board-specific files. To keep the BeagleBone Black build
   working, put the new board's copy of a recipe's file in a `<machine>/`
   folder next to the original, where BitBake looks first, and use `:<machine>`
   overrides in recipes. The U-Boot files are the exception: `files/hockey-ota/`
   is searched before `files/<machine>/`, so give the new board's files other
   names and list them in `SRC_URI` for that machine.

   | File | What to change |
   |---|---|
   | `recipes-core/bundles/*/sw-description` | The `beaglebone-black` section name, `hardware-compatibility`, and the partition devices |
   | `recipes-core/hockey-ota-base/files/09-hockey-swupdate-args` | `-H <board>:<revision>`, the `bbb-` prefix, and `eth0` if the interface has another name |
   | `recipes-core/hockey-ota-base/files/swupdate.cfg.in` | The `board` and `hwrevision` attributes |
   | `recipes-core/hockey-ota-base/files/hockey-boot-ok`, `hockey-grow-data` | Partition devices, bootloader file names |
   | `recipes-core/base-files/base-files_%.bbappend` | The `/data` partition in `fstab` |
   | `recipes-core/images/` | The `.wks` partition layout and `IMAGE_BOOT_FILES` |
   | `recipes-core/bundles/hockey-update-full_1.0.bb` | The bootloader files (`MLO` is specific to TI SoCs) |
   | `recipes-bsp/u-boot/files/hockey-ota/` | `boot.cmd` (MMC device, console, kernel format), and the environment location in both `hockey-ota.cfg` and `fw_env.config` |
   | `COMPATIBLE_MACHINE` in the image, bundle and `hockey-ota-base` recipes | Allow the new machine |

3. Keep the boot contract that updates and rollbacks rely on. The bootloader
   must boot the slot in `hockey_slot`, pass `hockey.slot=<a|b>` to the kernel,
   count boots while `upgrade_available=1`, and after too many go back to the
   other slot with `ustate=3`. A board that does not boot with U-Boot needs its
   own way to do this.

The board name in `-H`, in `sw-description` and in the `board` attribute should
be the same. The first two are what stops a board from installing a bundle
made for another one.

### 4. Server

1. Add the output of `./hawkbit.sh local-conf` to the new build's `local.conf`.
   Enroll each board after flashing it.
2. Check that the DHCP range has room for the new boards (see
   [Requirements](#requirements)).
3. Upload with a name of its own:

   ```sh
   ./swu-upload.sh --version 0.2.0 --name hockey-update-os-rpi4 \
       hockey-update-os-raspberrypi4-64.swu
   ```

   Without `--name`, the script names every `hockey-update-os-*` bundle
   `hockey-update-os`, whatever the board. The second board's upload of the
   same version is then refused as a duplicate. A bundle whose file name starts
   with neither `hockey-update-os-` nor `hockey-update-full-` needs `--type`
   (`os` or `full`) as well. To avoid the options, add the new file name to the
   `case "$BASE"` block in [swu-upload.sh](swu-upload.sh).
4. Limit every rollout to the right boards with a target filter:
   `attribute.board==raspberrypi4`, or `controllerId==rpi4-*`.

**hawkBit does not check that a set fits a board.** As set up here, it lets you
assign a BeagleBone Black set to any target. The device then refuses the
bundle, provided the hardware names differ, and the action fails.

To have hawkBit refuse it too, give each board its own distribution set type,
and a *target type* that is compatible only with that set type. This needs
changes to the scripts, which use `hockey-ota` for everything: create the types
in `cmd_configure` in [hawkbit.sh](hawkbit.sh), and choose the set type in
[swu-upload.sh](swu-upload.sh). Boards register without a target type, and a
target without one accepts any set, so also set the type on each new target.

### 5. Only for a new kind of bundle

`os` and `full` suit any board. If a bundle holds something else, such as only
an application, add a software module type:

1. Create it in `cmd_configure` in [hawkbit.sh](hawkbit.sh), as is done for
   `full`, and add it to the distribution set type's `optionalmodules`.
2. Accept it in the `--type` check in [swu-upload.sh](swu-upload.sh).

On a server that already has sets, use a new distribution set type instead of
extending `hockey-ota`. hawkBit locks a set type once a set uses it, and
`configure` does not change one that exists. The alternative is
`./hawkbit.sh purge`, which deletes everything.

### 6. Try it on one board

1. Flash the factory image, and check that the target appears in the UI with
   the right controller ID and `board` attribute.
2. On the board, do a dry run with `swupdate-client -d <bundle>.swu`. It checks
   the signature, decryption and hashes without writing anything. Try a bundle
   for another board too: it must be refused.
3. Upload a bundle with `--assign <controller ID>`, and check that the action
   closes as a success after the reboot.
4. Test a rollback with an image that fails its health check, before the first
   rollout.

## Operations

- **Backups**: back up the `bbb-fwu-server_db` and `bbb-fwu-server_artifacts`
  volumes **together**: the database refers to artifacts by hash. With
  the containers stopped:

  ```sh
  ./hawkbit.sh down
  for v in db artifacts; do
      docker run --rm -v bbb-fwu-server_$v:/v:ro -v "$PWD/backup":/b alpine tar czf /b/$v.tgz -C /v .
  done
  (umask 077; tar czf backup/tls.tgz tls)   # has the CA keys
  ./hawkbit.sh up <iface>
  ```

  Restore the same way into empty volumes (`tar xzf`), with the same `.env`
  (database password, token) and `tls/`. Test the restore before relying on it.
- **Starting over**: `./hawkbit.sh purge` removes the containers and both
  volumes: targets, action history, software modules and uploaded bundles.
  `.env` and `tls/` are kept, so after `./hawkbit.sh up <iface>` the boards register again with
  the same certificates. There is no undo: take a backup first if in doubt.
  For new passwords and a new token as well, delete `.env` after the purge
  (not before) and run `./hawkbit.sh init`.
- **Upgrading hawkBit**: change `HAWKBIT_VERSION` in `.env` (both
  hawkBit images use it) and run `./hawkbit.sh up <iface>`. hawkBit migrates the
  database at start-up, so try the new version on a copy of the volumes
  first, and read the release notes.
- **Logs and metrics** (Spring Boot actuator) are only reachable on
  `127.0.0.1:8080`, never through the proxy.
- **Replacing a board's certificate**: `./hawkbit.sh enroll <ip>` again, before it
  expires (`./hawkbit.sh devices` shows when) or if its key may have leaked.
- **After a host reboot**: nothing starts by itself. Start
  quick-dhcp-server if you use it, then run `./hawkbit.sh up <iface>`. The same goes for a
  container that crashes: it stays down until the next `up`.
- **Reflashing a board with bbb-flasher** on the same NIC, with quick-dhcp-server: stop
  quick-dhcp-server first (two DHCP servers can't share the link), start it
  again afterwards, then run `./hawkbit.sh up <iface>` if the proxy is down (it
  normally keeps running: the published port comes back with the address).
  The freshly flashed board keeps its bbb-flasher lease (`192.168.77.x`)
  until it renews it, and can't reach `10.0.0.1` until then: power-cycle
  it, or run `ifdown eth0; ifup eth0` on its serial console. A reflash
  clears the board's U-Boot environment, so its old action state
  is gone, and so is its certificate: enroll it again. hawkBit keeps the target
  and its history.

## Not done yet

- A DNS name for the server on the device link, in the certificate and the boards'
  URL, so that its address can change without a new image.

## License

MIT — see [LICENSE](LICENSE).
