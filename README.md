# nixos-netbird-server

NixOS modules for a self-hosted [NetBird](https://netbird.io) control plane, for the parts nixpkgs packages but has no module for (26.11 included):

- **Combined server** (`services.netbirdCombined`): NetBird's `netbird-server` – management API and gRPC, signal, relay (WebSocket), STUN and the embedded identity provider in one process. Configuration as Nix with secrets from files that never enter the store, SQLite or a local PostgreSQL created for it, an admin command, and an optional Traefik part with the routes NetBird's own reverse proxy template has.
- **Reverse proxy** (`services.netbirdProxy`): `netbird-proxy`, which publishes services defined in NetBird (dashboard, API, Terraform) under their own names, terminates TLS, checks their authentication and reaches the targets through embedded NetBird peers – the targets need no public port.
- **Debug bundle upload server** (`services.netbirdUpload`): `netbird-upload`, so client debug bundles (they hold the peer's private key and every name it resolved) stay on your host instead of going to NetBird's public service. Bundles live in tmpfs and are deleted after a retention time; a root-only tool lists them and shows their DNS lines without key material.
- **GeoLite age** (`services.netbirdCombined.geoliteMetrics`): metrics comparing the server's GeoLite files with what upstream offers, for servers started with `disableGeoliteUpdate`.

Tested with nixpkgs 26.11 (x86_64-linux) and NetBird 0.82. The dashboard is nixpkgs' own module (`services.netbird.server.dashboard`).

| Output | What it is |
|---|---|
| `nixosModules.default` | All modules below, with [nixos-textfile-metrics](https://github.com/tioan/nixos-textfile-metrics) for the units' sandbox and the metrics |
| `nixosModules.combined` | `services.netbirdCombined` with its Traefik part and GeoLite metrics |
| `nixosModules.proxy` | `services.netbirdProxy` |
| `nixosModules.upload` | `services.netbirdUpload` |
| `packages.<system>.netbird-debug-bundle` | The bundle tool on its own |

The units use nixos-textfile-metrics' shared sandbox (`systemd.services.<name>.hardening`). Metrics are files for node_exporter's textfile collector: turn the collector on with `services.textfileMetrics.enable = true`. Metric names start with each part's `metricPrefix`, which defaults to `services.textfileMetrics.metricPrefix` (empty).

## Usage

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  inputs.netbird-server.url = "github:tioan/nixos-netbird-server/v0.1.0";
  inputs.netbird-server.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, netbird-server, ... }:
    {
      nixosConfigurations.mesh = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          netbird-server.nixosModules.default
          ./hosts/mesh.nix
        ];
      };
    };
}
```

### Combined server

```nix
{
  services.netbirdCombined = {
    enable = true;
    domain = "netbird.example.com";
    openFirewall = true; # STUN, UDP 3478
    secretFiles = {
      "server.authSecret" = "/run/secrets/netbird-relay";
      "server.store.encryptionKey" = "/run/secrets/netbird-store";
      "server.auth.sessionCookieEncryptionKey" = "/run/secrets/netbird-cookie";
    };
    store.engine = "postgres";
    database.createLocally = true;
    setupPat = true;
  };
}
```

`settings` is upstream's [config.yaml](https://docs.netbird.io/selfhosted/maintenance/configuration-files) as Nix; the module fills `server.*` from its options (listen and exposed address, ports, data directory, issuer, redirect URIs, stores) and anything set in `settings` wins. `secretFiles` maps a dot-separated path in that configuration to a file: systemd hands the files to the unit as credentials (so they can stay root-only), and before each start the unit writes the finished configuration to `/run/netbird-server/config.json` (0700). An empty secret file stops the start: with an empty store key netbird-server would generate a new one every time, and what the old one encrypted could not be read any more. With `configFile` you can bring a finished configuration instead.

The three secrets: `server.authSecret` signs relay credentials (rotating it only makes peers fetch new ones), `server.store.encryptionKey` encrypts setup keys and tokens at rest (lose it and they must be recreated; 32 random bytes, base64), `server.auth.sessionCookieEncryptionKey` encrypts the IdP's cookies (rotating it logs everyone out of the dashboard).

With `database.createLocally`, PostgreSQL on the host gets three databases (store, activity log, IdP; names in `database.names`) owned by the static user `netbird`, which connects over the Unix socket with peer authentication – no password anywhere. Without it, give the DSNs in `settings` or, with a password, in `secretFiles."server.store.dsn"` and so on.

`netbird-server-admin` runs `netbird-server admin …` as the service user with the service's configuration (as root): `netbird-server-admin token create --name proxy` creates the reverse proxy's token.

The owner setup (`POST /api/setup`) is open to anyone until an owner exists. With `setupPat` it also returns a personal access token (e.g. for Terraform). The Traefik part answers it with 403 (`traefik.blockSetup`), so do it on the server's own port, over SSH:

```sh
curl -sf -X POST http://127.0.0.1:8080/api/setup -H 'Content-Type: application/json' \
  -d '{"email":"admin@example.com","password":"…","name":"Admin","create_pat":true,"pat_expire_in":1}'
```

Geolocation: by default the server downloads the GeoLite databases from pkgs.netbird.io at every start – and does not start when that fails. `settings.server.disableGeoliteUpdate = true` makes it use the newest files in `/var/lib/netbird-server` (it still downloads when there are none); `geoliteMetrics.enable` then watches how old they are. `geolocation.enable = false` turns geolocation off entirely (no peer locations in the dashboard, no download).

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `package` | `pkgs.netbird-combined` | |
| `domain` | – | Public name; exposed address, issuer and redirect URIs follow from it |
| `port`, `listenAddress` | `8080`, `"127.0.0.1"` | Main port (HTTP, gRPC, relay, IdP). netbird-server binds it on all addresses regardless, plus a legacy gRPC port 33073; the module opens neither |
| `metricsPort`, `healthcheckPort` | `9090`, `9000` | |
| `stunPorts`, `openFirewall` | `[ 3478 ]`, `false` | STUN cannot go through an HTTP proxy |
| `trustedProxies` | `[ "127.0.0.1/32" ]` | Whose X-Forwarded-For counts, as CIDRs (anything else fails the evaluation); netbird-server without it trusts 0.0.0.0/0 |
| `store.engine` | `"sqlite"` | `"sqlite"` or `"postgres"` |
| `database.createLocally`, `database.names` | `false`, `netbird`/`netbird_events`/`netbird_idp` | |
| `secretFiles` | `{ }` | Config path → file |
| `settings` / `configFile` | `{ }` / `null` | |
| `setupPat` | `false` | NB_SETUP_PAT_ENABLED |
| `geolocation.enable` | `true` | Off: NB_DISABLE_GEOLOCATION |
| `environment` | `{ }` | |
| `adminWrapper` | `true` | `netbird-server-admin` |

### Traefik in front

```nix
{
  services.traefik = {
    enable = true;
    staticConfigOptions.entryPoints.websecure.address = ":443";
    # A certificate for the domain, from a resolver or as files.
  };
  services.netbirdCombined.traefik = {
    enable = true;
    tls.certResolver = "letsencrypt";
    dashboardUrl = "http://127.0.0.1:8091";
    middlewares = {
      api = [ "netbird-api-limit" ];
      login = [ "netbird-login-limit" ];
    };
  };
}
```

The part also sets the entrypoints' `respondingTimeouts` to `0s` (as defaults): signal and management are long-lived gRPC streams, and Traefik 3's 60 s `readTimeout` would cut them every minute.

Routers (prefix `traefik.name`, default `netbird`): `-grpc` (signal and management gRPC, h2c to the backend), `-relay` (`/relay`, `/ws-proxy/`), `-api` (`/api/`), `-oauth2` (the IdP), `-oauth2-meta` (its public discovery document and signing keys, `/oauth2/.well-known/` and `/oauth2/keys`), `-setup` (403 for `/api/setup`) and `-dashboard` (everything else, only with `dashboardUrl`). `middlewares.all` comes first in every chain, then the router's group (`grpc`, `relay`, `api`, `login`, `discovery`, `dashboard`); the middlewares themselves are yours to define.

Keep rate limits off `discovery`: `netbird-server` fetches the discovery document itself, through the public name, on every authentication-URL request of the reverse proxy (it does not cache it), so a limit there answers its own server with 429 and the proxy's login fails with "authentication infrastructure error".

Traefik serves no files, so the dashboard needs a file server. With nixpkgs' dashboard module and Caddy on loopback:

```nix
{ config, ... }:
{
  services.netbird.server.dashboard = {
    enable = true;
    enableNginx = false;
    domain = "netbird.example.com";
    managementServer = "https://netbird.example.com";
    settings = {
      AUTH_AUTHORITY = "https://netbird.example.com/oauth2";
      AUTH_AUDIENCE = "netbird-dashboard";
      AUTH_CLIENT_ID = "netbird-dashboard";
      AUTH_SUPPORTED_SCOPES = "openid profile email groups";
      AUTH_REDIRECT_URI = "/nb-auth";
      AUTH_SILENT_REDIRECT_URI = "/nb-silent-auth";
      USE_AUTH0 = false;
      NETBIRD_TOKEN_SOURCE = "accessToken";
    };
  };
  services.caddy = {
    enable = true;
    globalConfig = "auto_https off";
    virtualHosts."http://:8091".extraConfig = ''
      bind 127.0.0.1
      root * ${config.services.netbird.server.dashboard.finalDrv}
      try_files {path} {path}.html {path}/
      file_server
    '';
  };
}
```

With nginx instead of Traefik, the same routes (after NetBird's `getting-started.sh`):

```nginx
location ~ ^/(signalexchange\.SignalExchange|management\.ManagementService)/ {
  grpc_pass grpc://127.0.0.1:8080;
  grpc_read_timeout 1d; grpc_send_timeout 1d;
}
location ~ ^/(relay|ws-proxy/) {
  proxy_pass http://127.0.0.1:8080;
  proxy_http_version 1.1;
  proxy_set_header Upgrade $http_upgrade;
  proxy_set_header Connection "upgrade";
  proxy_read_timeout 1d;
}
location ~ ^/(api|oauth2)/ { proxy_pass http://127.0.0.1:8080; }
location = /api/setup { return 403; }
location / { root /path/to/dashboard; try_files $uri $uri.html $uri/ =404; }
```

### Reverse proxy

```nix
{
  services.netbirdProxy = {
    enable = true;
    domain = "proxy.example.com"; # services: <name>.proxy.example.com, or a CNAME to it
    managementAddress = "http://127.0.0.1:8080";
    allowInsecure = true; # plain gRPC on loopback
    tokenFile = "/run/secrets/netbird-proxy-token";
    wgPort = 51821;
    openFirewall = true;
    after = [ "netbird-server.service" ];
  };
  networking.firewall.allowedTCPPorts = [ 443 ];
}
```

By default the proxy listens on `:443` (the unit then gets `CAP_NET_BIND_SERVICE`; L4 services on other ports below 1024 need it added to `systemd.services.netbird-proxy.hardening.capabilities`) and gets one certificate per service name from Let's Encrypt (tls-alpn-01). With `acme.enable = false` it serves `tls.crt`/`tls.key` from `certificateDirectory`. Sharing 443 with another TLS server: let that one pass connections by SNI to the proxy on another address, with `proxyProtocol` and `trustedProxies` so the client address survives. With ACME and CAA records pinning an account, back up `<certificateDirectory>/acme_account+key` (through `/var/lib/private/netbird-proxy`, the unit uses `DynamicUser`).

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `package` | `pkgs.netbird-proxy` | |
| `domain` | – | The proxy cluster's name |
| `managementAddress`, `allowInsecure` | –, `false` | |
| `tokenFile` | – | Loaded as a systemd credential |
| `listenAddress` | `":443"` | |
| `proxyProtocol`, `trustedProxies`, `forwardedProto` | `false`, `[ ]`, `"auto"` | |
| `acme.enable`, `acme.challengeType` | `true`, `"tls-alpn-01"` | |
| `certificateDirectory` | `/var/lib/netbird-proxy/certs` | |
| `healthAddress` | `"127.0.0.1:8081"` | `/healthz/ready`, `/metrics` |
| `wgPort`, `openFirewall` | `null`, `false` | Fixed port for direct tunnels (single account only) |
| `logLevel` | `"info"` | |
| `environment` | `{ }` | Further `NB_PROXY_*` |
| `after` | `[ ]` | |

### Upload server

```nix
{
  services.netbirdUpload = {
    enable = true;
    serverUrl = "https://upload.example.com";
    trustedProxies = [ "127.0.0.1/32" ];
    metrics.enable = true;
  };
}
```

The server has no real authentication – the header it checks is a constant, and anyone who reaches `/upload-url` gets a signed upload URL (15 minutes, 50 MiB). Put it behind a TLS proxy that only your devices reach, or on a secret path (then set `SERVER_URL` with the secret in `environmentFile`, and `bundleTool.uploadUrlFile`). Clients require https. Point a remote debug bundle job's `upload_url` at `<serverUrl>/upload-url`; `netbird-debug-bundle url` prints it.

`netbird-debug-bundle list | dns <key> | rm <key> | url` (root): the zip stays on the host; `dns` prints the bundle's entries and the DNS-related lines of its logs and status, dropping any that mention key material.

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `package` | `pkgs.netbird-upload` | |
| `name` | `"netbird-upload"` | Unit, runtime directory (the store) and metrics job |
| `listenAddress` | `"127.0.0.1:8082"` | |
| `serverUrl` / `environmentFile` | `null` | Public base of the upload URLs |
| `trustedProxies` | `[ ]` | For the per-client rate limit |
| `retention`, `cleanInterval` | `"24h"`, `"15min"` | |
| `metrics.enable`, `metrics.metricPrefix` | `false`, the textfile prefix | `<prefix>netbird_debug_bundles`, `_bundle_bytes`, `_bundle_oldest_age_seconds` |
| `bundleTool.enable`, `.uploadUrl`, `.uploadUrlFile`, `.dnsPattern` | `true`, `<serverUrl>/upload-url`, `null`, `""` | |

### GeoLite age

```nix
{
  services.textfileMetrics.enable = true;
  services.netbirdCombined.geoliteMetrics.enable = true;
}
```

Once a day: `<prefix>netbird_geolite_files{db}`, `<prefix>netbird_geolite_local_date_seconds{db}` (the newest file on disk), `<prefix>netbird_geolite_upstream_date_seconds{db}` (from a HEAD to pkgs.netbird.io, nothing downloaded) and `<prefix>netbird_geolite_upstream_reachable{db}`, for `db` = `city` and `geonames`. Alert on no files (the next start would need the internet) and on the local date falling far behind upstream.

## Tests

`nix flake check` runs, on every system, an evaluation of all modules in an x86_64-linux system and a build (with shellcheck) of the bundle tool; on x86_64-linux also these NixOS VM tests:

- `combined`: the server on SQLite and on a local PostgreSQL (databases owned by the service user), secrets rendered at start, the admin wrapper, a restart, and the GeoLite metrics against a stand-in for pkgs.netbird.io.
- `proxy`: end to end – the server behind the Traefik part with a test CA, owner setup with a PAT (403 through Traefik), a client peer joining through Traefik, a proxy token from `netbird-server-admin`, a service created through the API, and requests through the proxy reaching the client's backend over the mesh (401 without the service's header, the backend's page with it).
- `upload`: a bundle uploaded the way clients do it, the bundle tool (no key material in `dns`), the metrics and the retention cleanup.

## Licence

MIT
