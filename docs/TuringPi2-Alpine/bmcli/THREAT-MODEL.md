# Threat model: bmcli (Turing Pi 2 BMC CLI, REST API and web GUI)
<!-- threat-model-format: 1 -->

Draft (2026-12-30), written by an agent from the code for the owners to correct. Not yet read by an owner.

## System
bmcli is a Lua 5.4 command-line tool and REST API server for the Turing Pi 2 BMC (armv7, about 116 MB RAM),
which controls four compute nodes: power, mass-storage mode (msd), flash and erase of node storage, USB routing,
USB boot, serial speed, the board switch (node VLANs, bridge/bond mode). The service `bmc` runs the server as
root; it serves HTTPS (TLS 1.3, luasec), a static web GUI below `/gui/` and docs below `/docs/`. The image build
snippets 150/350 install it into firmware images. `tests/**` and `lib/bmcli/hal/mock.lua` do not ship.
`Enforced:` paths below are relative to `images/turingpi2-alpine.Dockerfile.d/bmcli/`.

Deployment facts. From the repository: the service is enabled by default (`BMC_API=yes`, `BMC_TLS=yes`); with a
working TLS setup the server listens on `tls::443` and the unix socket `/run/bmcli/api.sock` only; when TLS setup
fails (no luasec, bad certificate, port taken) or `BMC_TLS=no`, it listens on the `api_listen` of the shipped
`bmcli.conf`: the unix socket and `:80` plain HTTP. The default certificate is self-signed. Not in the
repository: the BMC sits on a management LAN, not reachable from the internet (assumed); one operator team
administers it, no tenants (assumed); no reverse proxy in front of it (assumed); browsers accept the
self-signed certificate after a warning (assumed).

## Principals
- P1 Network peer without credentials: anyone who reaches TCP 443 (or 80 on fallback). Controls: TCP bytes, the
  TLS ClientHello, the HTTP request (line, headers, body). Trusted for: GET/HEAD of `/`, `/gui/**`, `/docs/**`,
  POST `/api/v1/login`; nothing else.
- P2 Other web origin in the operator's browser: a page that makes the browser send requests to the BMC.
  Controls: URL, method, form or `fetch` requests without custom headers, framing. Trusted for: nothing.
- P3 Compute node: the OS on a node, or a USB gadget/boot firmware it presents. Controls: USB descriptors
  (manufacturer, product, serial, configuration), SCSI inquiry vendor/model/revision, block device layout and
  timing of rockusb/rpiboot devices. Trusted for: nothing.
- P4 Static-token holder: `Authorization: Bearer` with a line of `api_tokens_file`. Controls: requests below
  the path prefixes of its scopes. Trusted for: those scopes only, plus GET `/api/v1`.
- P5 Logged-in user: any account that the PAM service `bmcli-api` accepts (pam_unix: local users, root
  included), by Basic auth or a session (cookie or Bearer). Controls: every API route and field. Trusted for:
  full API access.
- P6 Local process on the BMC: a loopback peer with the local token (root-readable file), or any process that
  can open the unix socket (mode 0600, root). Trusted for: full API access as user `local` or `unix`.
  A non-root local user is trusted for nothing.
- P7 Root operator and image maintainer: `/etc/bmcli/bmcli.conf`, `/etc/conf.d/bmc` (sourced shell),
  `BMCLI_*` environment, the certificate, token file, PAM config, the image build. Trusted for: everything.

## Assets
- A1 Node power and reset: a wrong switch stops production workloads on the nodes.
- A2 Node storage: msd exposes, flash and erase overwrite a node's disks (eMMC, NVMe, SATA, QSPI).
- A3 Root on the BMC: the daemon, the PAM helper and the mdev hook run as root.
- A4 Secrets: PAM passwords in transit, session tokens, static tokens, the local token, the TLS private key.
- A5 Management reachability: switch VLANs, bond mode and uplinks; a bad change locks the operator out.
- A6 Persisted config: the state file, `/etc/network/interfaces.d` files written by `board save`, inventory.
- A7 API availability on a small BMC (fork per connection, one board lock).

## Wanted
- W1 A P1 peer switches node power, msd, flash/erase, USB or network, or reads board data, without valid
  credentials. Where: S1, S2, S3, S4. Why: full control of A1, A2, A5 (assumed).
- W2 A P2 origin or a node-supplied string acts with the operator's GUI session: CSRF on a switching POST, script
  in the GUI origin (XSS from API data), framing. Where: S3, S4, S6. Why: the GUI holds a full-access session
  (assumed).
- W3 Node-supplied data (P3) reaches a shell, a file path, a state/config line or a symlink target as root.
  Where: S6, S3. Why: a node becomes root on the BMC or corrupts A6 (assumed).
- W4 A credential gives more than it should: a static token outside its scope, the local token off loopback,
  a session after logout, expiry or a password change, a login without PAM success. Where: S2. Why: A4 (assumed).
- W5 TLS weaker than configured: plain HTTP or credentials in clear while TLS works, a non-TLS-1.3 session,
  the private key readable by non-root, the key leaking to request processes' output. Where: S1, S7. Why: A4
  (assumed).
- W6 One unauthenticated peer blocks the API, the board lock or BMC memory. Where: S1, S2. Why: A7 (assumed).
- W7 An API network change that is not reverted when unconfirmed and cuts management access. Where: S3.
  Why: A5 (assumed).

## Not wanted
- N1 Every account PAM accepts may log in over the API, root included. Reason: the operator's decision, restricted
  in `/etc/pam.d/bmcli-api`. Source: `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`, "Pentest, basic, of the core"
  ("user decision").
- N2 A long switching action holds the board lock; other switching requests get `busy` (409). Reason: by design.
  Source: same section of `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`.
- N3 A root process uses the unix socket without a credential. Reason: trusted principal (socket mode 0600, root).
  Source: `lib/bmcli/auth.lua` header, run-1 `architecture.md`.

## Validation
- V1 A finding names the principal (P1-P7), the listener (`tls::443`, `:80` fallback, unix socket, node USB),
  the bytes or request it sends, and the code path to the sink by file and symbol.
- V2 API, auth and network findings reproduce against the mock HAL: `BMCLI_HAL=mock` with
  `images/turingpi2-alpine.Dockerfile.d/bmcli/tests/run.sh`, or the harnesses `tests/api.lua`, `tests/auth.lua`,
  `tests/apistart.lua`, `tests/net.lua` (argument: a temp dir), in the target image's rootfs (lua5.4, luaposix,
  cjson, luasec); `tests/checkpassword.lua` stands in for the PAM helper.
- V3 Node-data findings show the descriptor or inquiry bytes a node or gadget can present (inquiry vendor 8,
  model 16 bytes) and the sink they reach; the mock sysfs is set by `tests/mockctl.lua`. Hardware, mdev and real
  PAM are not available offline: such steps are read in the code and marked so.
- V4 GUI findings show the API field, the `app.js` code that renders it, and why CSP `default-src 'self'` does
  not stop it (assumed).
- V5 A denial of service counts when one peer within the per-address limits (`api_max_conn_host`,
  `api_max_fail`) causes it (assumed). `api_max_conn` is global (corrected after audit run-2).

## Surfaces
### S1 TCP listener, TLS and HTTP parser
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/http.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/tls.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/api.lua`
- reached by: P1, P2, P4, P5, P6
- input: raw TCP bytes, the TLS handshake, request line, headers, Content-Length, body
- invariants:
  - I1 A request head is at most 16 KiB, a body at most 64 KiB, the whole request within 10 s; Content-Length is
    digits only (at most 12); Transfer-Encoding is refused (501). Enforced: `lib/bmcli/http.lua` `M.read_request`.
  - I2 Header values are trimmed without a backtracking pattern. Enforced: `lib/bmcli/http.lua` `parse_head`.
  - I3 TLS contexts are server mode, protocol `tlsv1_3` only; certificate and key are read once in the server
    before any fork; the handshake runs in the request process within 5 s. Enforced: `lib/bmcli/tls.lua`
    `M.context`, `M.accept`; `lib/bmcli/api.lua` `api.run`.
  - I4 TCP peers: at most `api_max_conn` (16) request processes, `api_max_conn_host` (4) of them from one
    address (IPv6: one /64); an address (IPv6: one /64) with `api_max_fail` (10) failed
    logins in 60 s gets 429 (over TLS after the handshake), past `api_max_fail_all` (60) of all addresses
    in 60 s so does every address with one failed login; unix socket peers are exempt. Enforced:
    `lib/bmcli/api.lua` `api.serve`, `tls_connection`, `api.EXIT_AUTH_FAILED`.
  - I5 An internal error answers a generic 500 from the connection wrapper; the access log line uses the raw
    target and the failed-login name with control characters replaced. Enforced: `lib/bmcli/api.lua` `connection`.
- sinks: fork per connection (memory), `posix.poll` waits, the TLS key in server memory

### S2 Authentication and sessions
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/auth.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/src/bmcli-checkpassword-pam.c`, `images/turingpi2-alpine.Dockerfile.d/bmcli/etc/pam.d/bmcli-api`
- reached by: P1, P2, P4, P5, P6
- input: `Authorization` (Basic, Bearer), cookie `bmcli_session`, login JSON `user`/`password`, the peer address
- invariants:
  - I6 Every request that is not a static path or POST `/api/v1/login` passes `auth:check` before routing,
    `/metrics` and GET `/api/v1` included; the unix peer is user `unix`. Enforced: `lib/bmcli/api.lua`
    `api.handle`; `lib/bmcli/auth.lua` `M:check`.
  - I7 Passwords go to the checkpassword program on fd 3 only; user+password over 480 bytes or with NUL are
    refused before it; the helper reads at most 512 bytes and wipes its buffer. Enforced: `lib/bmcli/auth.lua`
    `M:checkpassword`; `src/bmcli-checkpassword-pam.c` `main`, `wipe`.
  - I8 Session tokens are 32 bytes of `/dev/urandom` as 64 hex, checked for that form before any file access;
    a session file (0600, directory 0700) expires idle after 1800 s, absolutely after 43200 s, and when the
    shadow mark of the user changes; at most every 60 s the user goes through the PAM account phase again
    (`bmcli-checkpassword-pam -a`), refused there the session ends. Enforced: `lib/bmcli/auth.lua` `valid_token`,
    `M:session`, `M:new_session`, `M:account_mark`, `M:account_ok`.
  - I9 Token compares are constant time for equal lengths. Enforced: `lib/bmcli/auth.lua` `same`.
  - I10 A static token passes only for paths equal to or below `/api/v1/<scope>` (`/metrics` for `metrics`),
    checked on the same decoded path that routing uses. Enforced: `lib/bmcli/auth.lua` `M.in_scope`;
    `lib/bmcli/api.lua` `api.handle`.
  - I11 The local token passes only from a loopback peer (127.0.0.0/8, ::1, ::ffff:127.x); from elsewhere it is
    a failed login. It is new at each server start, written 0600 via a temporary file and rename, removed at stop.
    Enforced: `lib/bmcli/auth.lua` `M:check`, `M.loopback`, `M:new_local_token`, `M:remove_local_token`.
  - I12 The session cookie is `HttpOnly; SameSite=Strict; Path=/`, plus `Secure` by default when a `tls:`
    listener is configured; a failed login waits `fail_delay_ms`. Enforced: `lib/bmcli/auth.lua` `M:cookie`,
    `M:login`; `lib/bmcli/cli.lua` `apicmd.start`.
- sinks: fork/exec of `api_auth_cmd` as root, PAM, session files below `/run/bmcli/sessions`

### S3 API routes and actions
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/api.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/actions.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/ops.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/net.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/ifaces.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/lock.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/board.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/board/*.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/hal/linux.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/hal/dryrun.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/metrics.lua`
- reached by: P2, P4, P5, P6
- input: route path, query string, JSON body fields (`nodes`, seconds, image, dev, vids, pvid, mode, ...)
- invariants:
  - I13 A POST is refused (415) unless `Content-Type` is `application/json`; the body must be a JSON object;
    an unknown field is refused (400); each route has one method, GET routes do not switch. Enforced:
    `lib/bmcli/api.lua` `fields`, `api.handle`; routes from `lib/bmcli/cli.lua` via `api.routes`.
  - I14 `nodes` is parsed and range checked; wait fields are finite, 0 to 3600 s. Enforced: `lib/bmcli/actions.lua`
    `A.parse_nodes`, `A.MAX_WAIT_MS`; `lib/bmcli/api.lua` `api.handle`.
  - I15 Switching actions run under the board lock. Enforced: `lib/bmcli/actions.lua` `locked`; `lib/bmcli/lock.lua`.
  - I16 Flash takes only an image from the image list; a disk name is `[%w][%w_.-]*` and its `/dev/nodeN/` link
    must resolve to a disk of node N in msd; a USB boot image name has no `..`, `//` or leading special
    character. Enforced: `lib/bmcli/ops.lua` `ops:flash_image`, `ops:node_disk`, `ops:boot`.
  - I17 VIDs and PVIDs are parsed to numbers before use; mode and uplink changes are applied with a detached
    revert timer and kept only after confirm. Enforced: `lib/bmcli/net.lua` `net.parse_vids`, `net.parse_pvid`,
    `net.try`, `net.revert`.
- sinks: GPIO and sysfs writes, `hal.run`/`hal.exec`/`hal.spawn` (shell via `io.popen`), dd-like writes to node
  disks, `ip`/`bridge` commands, files in `/etc/network/interfaces.d`, the state file

### S4 Static files and web GUI
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/www/gui/*`, `images/turingpi2-alpine.Dockerfile.d/bmcli/docs/*`, `images/turingpi2-alpine.Dockerfile.d/bmcli/src/render-docs.sh`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/api.lua`
- reached by: P1, P2, P5
- input: the request path below `/gui/`, `/docs/`; in the browser: API JSON (node data included), `location.hash`
- invariants:
  - I18 Static paths are served before auth, GET/HEAD only, from `api_www` only: decoded path of `[%w._/-]`,
    no `.` or `..` segment, no `//`, `lstat` regular file (no symlinks), a directory serves its `index.html`.
    Enforced: `lib/bmcli/api.lua` `api.static`.
  - I19 Static answers carry `Content-Security-Policy: default-src 'self'`, `X-Content-Type-Options: nosniff`,
    `X-Frame-Options: DENY`, a content type by extension. Enforced: `lib/bmcli/api.lua` `STATIC_HEADERS`, `plain`.
  - I20 The GUI builds the DOM through `createElement`, `textContent` and `setAttribute`, never `innerHTML`.
    Enforced: `www/gui/app.js` `h`.
  - I21 The GUI calls the API same-origin with `X-Requested-With`; the session token stays in the HttpOnly
    cookie (sessionStorage holds the user name only). Enforced: `www/gui/app.js` `call`.
  - I22 The docs are rendered at build time with lowdown, raw HTML dropped, no scripts. Enforced:
    `src/render-docs.sh`.
- sinks: file reads as root below `api_www`, script execution in the GUI origin

### S5 Unix socket and local CLI
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/bin/bmcli`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/cli.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/client.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/dispatch.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/etc/bash_completion.d/*`
- reached by: P6, P7
- input: argv, environment `BMCLI_*`, the socket path and its answers
- invariants:
  - I23 The unix socket is chmod 0600 after bind, its parent directory made 0755; a socket path is removed only
    when no server answers on it. Enforced: `lib/bmcli/api.lua` `api.listen`, `api.unix_free`, `api.run`.
  - I24 The Lua search paths are absolute only (no `./?.lua`). Enforced: `bin/bmcli`.
- sinks: the full API as `unix`, local hardware access by root

### S6 Node-supplied hardware data
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/ops.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/state.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/metrics.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/etc/mdev.d/node-storage`
- reached by: P3
- input: sysfs USB strings, SCSI inquiry vendor/model/rev, USB ids and topology of node devices
- invariants:
  - I25 The mdev hook names a link only `[A-Za-z0-9_.-]` from the inquiry string, only for `node[1-9]`, and
    links below `/dev/nodeN/`. Enforced: `etc/mdev.d/node-storage` `inquiry_name`.
  - I26 The inquiry name used as `node_name` is sanitised the same way; the bus comes from an allowlist.
    Enforced: `lib/bmcli/ops.lua` `ops:usbboot_disks`, `BUSES`.
  - I27 Metric label values escape `\`, newline and `"`. Enforced: `lib/bmcli/metrics.lua` `esc`.
- sinks: state file, JSON answers and the GUI, `/metrics`, terminal tables, `ln -sfn` as root

### S7 Service, TLS certificate and configuration
- paths: `images/turingpi2-alpine.Dockerfile.d/bmcli/etc/init.d/bmc`, `images/turingpi2-alpine.Dockerfile.d/bmcli/etc/conf.d/*`, `images/turingpi2-alpine.Dockerfile.d/bmcli/etc/bmcli/bmcli.conf`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/config.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/log.lua`, `images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/syslog.lua`
- reached by: P7 (the hostname and global addresses enter the self-signed certificate)
- input: conf.d variables, `bmcli.conf` keys, the certificate file, hostname
- invariants:
  - I28 With `BMC_TLS=yes` and a working TLS setup, the API gets `BMC_TLS_LISTEN` plus only the `unix:`
    listeners of `api_listen`: no plain TCP. Enforced: `etc/init.d/bmc` `tls_listen_opts`, `api_start`.
  - I29 A self-signed certificate is made under umask 077, chmod 0600, through a temporary file and `mv`, again
    when the hostname changes or it expires within a day; a certificate whose key does not match is not used.
    Enforced: `etc/init.d/bmc` `tls_make_cert`, `tls_cert`.
  - I30 `api_tokens_file` with group/other bits is warned about at start. Enforced: `lib/bmcli/cli.lua`
    `apicmd.start`.
- sinks: `openssl req` as root, `/etc/ssl/bmcli/`, start-stop-daemon

### S8 Image build
- paths: `images/turingpi2-alpine.Dockerfile.d/150_bmcli_install_pkgs.sh`, `images/turingpi2-alpine.Dockerfile.d/350_bmcli_add_files.sh`
- reached by: P7
- input: the source tree, Alpine packages from the configured mirror
- invariants:
  - I31 The PAM helper is built with `-Wall -Wextra -Werror`, stripped, its build packages removed; code is
    installed 0644, executables 0755, `hal/mock.lua` is not installed. Enforced: `150_bmcli_install_pkgs.sh`,
    `350_bmcli_add_files.sh`.
- sinks: files in the firmware image, the mdev rule, enabled services

## Global invariants
- G1 Every external command gets each argument single-quoted. Enforced: `lib/bmcli/hal/linux.lua` `shquote`
  (in `run`, `hal.exec`, `hal.pipe`, `hal.spawn`).
- G2 State values are written plain only for `[%w_.:,/+-]`, else double-quoted with `"\$` and backtick replaced;
  state files are written via a temporary file and rename. Enforced: `lib/bmcli/state.lua` `shell_value`,
  `state.format`; `hal.write_atomic`.
- G3 JSON answers escape quotes, backslash and every control character. Enforced: `lib/bmcli/api.lua` `encode`.
