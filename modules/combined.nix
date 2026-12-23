# NetBird's combined server: management API + gRPC, signal, relay
# (WebSocket), STUN (UDP) and the embedded identity provider in one process,
# `netbird-server` from the netbird-combined package. nixpkgs packages it
# but has no module for it (its services.netbird.server is the older split
# stack), hence services.netbirdCombined.
#
# The configuration is upstream's config.yaml (JSON is valid YAML), built
# from `settings`. Secrets never enter the Nix store: `secretFiles` maps a
# path in the configuration to a file, systemd hands the files to the unit as
# credentials, and the unit writes the finished configuration to its
# runtime directory before every start. The command netbird-server-admin
# runs `netbird-server admin …` against the same configuration and store, as
# the service user.
#
# Optional parts in files of their own: ./combined-traefik.nix (routers for
# Traefik in front) and ./geolite.nix (age of the GeoLite files as
# metrics).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.netbirdCombined;
  inherit (lib) mkOption types;

  json = pkgs.formats.json { };

  user = "netbird";
  stateDir = "/var/lib/netbird-server";
  runtimeConfig = "/run/netbird-server/config.json";

  postgres = cfg.store.engine == "postgres";
  local = postgres && cfg.database.createLocally;
  dbNames = with cfg.database.names; [
    store
    activity
    auth
  ];

  # Unix socket + peer auth: the service user is the role, no password.
  # sslmode=disable because the socket is local - the IdP (Dex) defaults to
  # verify-full otherwise.
  dsn = db: "host=/run/postgresql user=${user} dbname=${db} sslmode=disable";

  # A secret's credential name: its configuration path with dots as dashes.
  credName = path: "secret-${lib.replaceStrings [ "." ] [ "-" ] path}";
  secrets = lib.mapAttrsToList (path: file: {
    inherit path file;
    name = credName path;
    jqPath = builtins.toJSON (lib.splitString "." path);
  }) cfg.secretFiles;

  settingsFile = json.generate "netbird-server.json" cfg.settings;

  # netbird-server drops an entry that Go's netip.ParsePrefix rejects without
  # a word, and with none left it trusts every client's X-Forwarded-For. So:
  # CIDRs with an explicit prefix length and no leading zeros. Idea from
  # NetworkBocian/nixos-netbird-combined.
  isCidr =
    s:
    let
      number = "(0|[1-9][0-9]{0,2})";
      v4 = builtins.match "${number}[.]${number}[.]${number}[.]${number}/${number}" s;
      v6 = builtins.tryEval (builtins.deepSeq (lib.network.ipv6.fromString s) true);
    in
    if v4 != null then
      lib.all (n: lib.toInt n <= 255) (lib.init v4) && lib.toInt (lib.last v4) <= 32
    else
      builtins.match ".*:.*/${number}" s != null && v6.success;
  reverseProxy = cfg.settings.server.reverseProxy;
  badProxies = lib.filter (p: !isCidr p) (
    lib.unique (reverseProxy.trustedHTTPProxies ++ reverseProxy.trustedPeers)
  );

  # render <credentials dir> <output>: the settings with every secret set
  # from <credentials dir>/<credential name>, one trailing newline dropped.
  # An empty file is an error: with an empty store key netbird-server would
  # generate a new one at every start, and what the old one encrypted could
  # not be read any more.
  render = pkgs.writeShellScript "netbird-server-config" ''
    set -euo pipefail
    umask 077
    ${lib.getExe pkgs.jq} \
      ${
        lib.concatMapStrings (
          s: "--rawfile ${lib.replaceStrings [ "-" ] [ "_" ] s.name} \"$1\"/${s.name} "
        ) secrets
      } \
      'def secret($path):
        if test("\\S") then rtrimstr("\n") else error("the file for \($path) is empty") end;
      .${
        lib.concatMapStrings (
          s:
          " | setpath(${s.jqPath}; \$${
             lib.replaceStrings [ "-" ] [ "_" ] s.name
           } | secret(${builtins.toJSON s.path}))"
        ) secrets
      }' ${settingsFile} > "$2.tmp"
    mv "$2.tmp" "$2"
  '';

  configPath = if cfg.configFile != null then cfg.configFile else runtimeConfig;

  admin = pkgs.writeShellScriptBin "netbird-server-admin" (
    ''
      set -euo pipefail
      if [ "$(id -u)" -ne 0 ]; then
        echo "netbird-server-admin: run as root" >&2
        exit 1
      fi
    ''
    + (
      if cfg.configFile != null then
        ''
          cd ${stateDir}
          exec ${pkgs.util-linux}/bin/runuser -u ${user} -- ${lib.getExe' cfg.package "netbird-server"} --config ${cfg.configFile} admin "$@"
        ''
      else
        ''
          # The configuration as the service would render it, in a private
          # directory that only lives as long as this command.
          dir=$(mktemp -d -p /run netbird-server-admin.XXXXXX)
          trap 'rm -rf "$dir"' EXIT
          mkdir "$dir/credentials"
          ${lib.concatMapStrings (s: ''
            cat ${lib.escapeShellArg (toString s.file)} > "$dir/credentials/${s.name}"
          '') secrets}
          ${render} "$dir/credentials" "$dir/config.json"
          rm -rf "$dir/credentials"
          chown -R ${user}:${user} "$dir"
          cd ${stateDir}
          ${pkgs.util-linux}/bin/runuser -u ${user} -- ${lib.getExe' cfg.package "netbird-server"} --config "$dir/config.json" admin "$@"
        ''
    )
  );
in
{
  imports = [
    ./combined-traefik.nix
    ./geolite.nix
  ];

  options.services.netbirdCombined = {
    enable = lib.mkEnableOption "NetBird's combined server (management, signal, relay, STUN, embedded IdP)";

    package = lib.mkPackageOption pkgs "netbird-combined" { };

    domain = mkOption {
      type = types.str;
      example = "netbird.example.com";
      description = ''
        Public name of the control plane, which clients and the dashboard
        use. Sets the defaults of `server.exposedAddress`, the IdP's issuer
        and the dashboard's redirect URIs in `settings`.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 8080;
      description = ''
        The main port: HTTP API, gRPC (h2c), the relay's WebSocket and the
        IdP. netbird-server binds it on all addresses whatever
        `listenAddress` says (seen with 0.80 to 0.82), and a legacy gRPC
        listener on 33073 too; neither is opened in the firewall here.
      '';
    };

    listenAddress = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "Address for `server.listenAddress`, in front of `port`.";
    };

    metricsPort = mkOption {
      type = types.port;
      default = 9090;
      description = "Prometheus metrics (`/metrics`), on all addresses.";
    };

    healthcheckPort = mkOption {
      type = types.port;
      default = 9000;
      description = "Health check, on 127.0.0.1.";
    };

    stunPorts = mkOption {
      type = types.listOf types.port;
      default = [ 3478 ];
      description = "UDP ports of the STUN server. STUN cannot go through an HTTP proxy.";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open `stunPorts` (UDP). The main port stays closed: put a TLS proxy in front.";
    };

    trustedProxies = mkOption {
      type = types.listOf types.str;
      default = [ "127.0.0.1/32" ];
      example = [ "10.0.0.2/32" ];
      description = ''
        Proxies whose X-Forwarded-For the server believes (both
        `trustedHTTPProxies` and `trustedPeers`). netbird-server without
        these settings trusts 0.0.0.0/0 - every client could spoof its
        address in the activity log - hence a default of loopback, where a
        proxy on the same host connects from. CIDRs only, a single address
        as `/32` or `/128`: netbird-server ignores anything else.
      '';
    };

    store = {
      engine = mkOption {
        type = types.enum [
          "sqlite"
          "postgres"
        ];
        default = "sqlite";
        description = "Store for management, activity events and the IdP.";
      };
    };

    database = {
      createLocally = mkOption {
        type = types.bool;
        default = false;
        description = ''
          With engine `postgres`: create the three databases on this host's
          PostgreSQL (services.postgresql), owned by the service user, and
          connect over the Unix socket with peer authentication. Otherwise
          set the DSNs in `settings` (or, with a password, in
          `secretFiles."server.store.dsn"` and so on).
        '';
      };
      names = {
        store = mkOption {
          type = types.str;
          default = "netbird";
          description = "Database of the management store.";
        };
        activity = mkOption {
          type = types.str;
          default = "netbird_events";
          description = "Database of the activity log.";
        };
        auth = mkOption {
          type = types.str;
          default = "netbird_idp";
          description = "Database of the embedded IdP.";
        };
      };
    };

    secretFiles = mkOption {
      type = types.attrsOf types.path;
      default = { };
      example = {
        "server.authSecret" = "/run/secrets/netbird-relay";
        "server.store.encryptionKey" = "/run/secrets/netbird-store";
        "server.auth.sessionCookieEncryptionKey" = "/run/secrets/netbird-cookie";
      };
      description = ''
        Configuration values read from files at every start, by their path
        in the configuration (dot-separated). The files are loaded as
        systemd credentials, so they can stay readable by root only; one
        trailing newline is dropped, an empty file stops the start. The
        three in the example are the secrets netbird-server has: the relay's
        credential signing key (rotating it only makes peers fetch fresh
        relay credentials), the store's encryption key for setup keys and
        tokens (losing it means recreating them) and the IdP's cookie key
        (rotating it logs everybody out of the dashboard).
      '';
    };

    settings = mkOption {
      type = json.type;
      default = { };
      description = ''
        netbird-server's configuration, as upstream's config.yaml
        (<https://docs.netbird.io/selfhosted/maintenance/configuration-files>).
        The module fills `server.*` defaults from its options; anything set
        here wins. Secrets belong in `secretFiles`.
      '';
    };

    configFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        A finished configuration file to use instead of `settings` and
        `secretFiles`, readable by the user `netbird`.
      '';
    };

    setupPat = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Let the one-time owner setup (`POST /api/setup`, open to anyone
        until an owner exists) also return a personal access token, e.g. for
        Terraform (NB_SETUP_PAT_ENABLED). Inert once the owner exists.
      '';
    };

    geolocation.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Peer locations from the GeoLite databases in the data directory,
        downloaded from pkgs.netbird.io when missing (or at every start
        without `server.disableGeoliteUpdate`). Off sets
        NB_DISABLE_GEOLOCATION: no database, no download.
      '';
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Extra environment for the server.";
    };

    adminWrapper = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install netbird-server-admin: `netbird-server admin …` as the service
        user, with the service's configuration (root only). For instance
        `netbird-server-admin token create --name proxy` for
        services.netbirdProxy.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.configFile == null || cfg.secretFiles == { };
        message = "services.netbirdCombined: secretFiles only apply to the rendered configuration, not to configFile.";
      }
      {
        assertion = cfg.configFile != null || badProxies == [ ];
        message = "services.netbirdCombined: trustedProxies (settings.server.reverseProxy) must be CIDRs such as \"10.0.0.2/32\", netbird-server silently ignores anything else: ${
          lib.concatMapStringsSep ", " (p: "\"${p}\"") badProxies
        }.";
      }
      {
        assertion = !cfg.database.createLocally || postgres;
        message = "services.netbirdCombined.database.createLocally needs store.engine = \"postgres\".";
      }
    ];

    services.netbirdCombined.settings.server = lib.mapAttrsRecursive (_: lib.mkDefault) (
      {
        listenAddress = "${cfg.listenAddress}:${toString cfg.port}";
        exposedAddress = "https://${cfg.domain}:443";
        inherit (cfg) stunPorts metricsPort;
        healthcheckAddress = "127.0.0.1:${toString cfg.healthcheckPort}";
        logLevel = "info";
        logFile = "console";
        dataDir = stateDir;
        auth = {
          issuer = "https://${cfg.domain}/oauth2";
          # As upstream's getting-started.sh writes it.
          signKeyRefreshEnabled = true;
          dashboardRedirectURIs = [
            "https://${cfg.domain}/nb-auth"
            "https://${cfg.domain}/nb-silent-auth"
          ];
          cliRedirectURIs = [ "http://localhost:53000/" ];
        };
        store.engine = cfg.store.engine;
      }
      // {
        reverseProxy = {
          trustedHTTPProxies = cfg.trustedProxies;
          trustedPeers = cfg.trustedProxies;
        };
      }
      // lib.optionalAttrs local {
        store = {
          engine = "postgres";
          dsn = dsn cfg.database.names.store;
        };
        activityStore = {
          engine = "postgres";
          dsn = dsn cfg.database.names.activity;
        };
        authStore = {
          engine = "postgres";
          dsn = dsn cfg.database.names.auth;
        };
      }
    );

    # Static user, not DynamicUser: PostgreSQL peer auth needs a stable
    # name that matches the role.
    users.users.${user} = {
      isSystemUser = true;
      group = user;
      home = stateDir;
    };
    users.groups.${user} = { };

    services.postgresql = lib.mkIf local {
      enable = true;
      ensureDatabases = dbNames;
      ensureUsers = [
        {
          name = user;
          ensureDBOwnership = lib.elem user dbNames;
        }
      ];
    };
    # ensureDBOwnership only covers the database named like the role; the
    # others are handed over the same way (ALTER DATABASE ... OWNER), which
    # since PostgreSQL 15 also grants CREATE on their public schema.
    systemd.services.postgresql-setup.postStart = lib.mkIf local (
      lib.concatMapStrings (db: ''
        psql -tAc 'ALTER DATABASE "${db}" OWNER TO "${user}"'
      '') (lib.remove user dbNames)
    );

    environment.systemPackages = lib.optional cfg.adminWrapper admin;

    systemd.services.netbird-server = {
      description = "NetBird combined server (management, signal, relay, STUN, IdP)";
      documentation = [ "https://docs.netbird.io/selfhosted/maintenance/configuration-files" ];
      after = [ "network-online.target" ] ++ lib.optional local "postgresql-setup.service";
      wants = [ "network-online.target" ];
      requires = lib.optional local "postgresql-setup.service";
      wantedBy = [ "multi-user.target" ];

      environment =
        lib.optionalAttrs cfg.setupPat { NB_SETUP_PAT_ENABLED = "true"; }
        // lib.optionalAttrs (!cfg.geolocation.enable) { NB_DISABLE_GEOLOCATION = "true"; }
        // cfg.environment;

      serviceConfig = {
        ExecStartPre = lib.mkIf (
          cfg.configFile == null
        ) "${render} \${CREDENTIALS_DIRECTORY} ${runtimeConfig}";
        ExecStart = "${lib.getExe' cfg.package "netbird-server"} --config ${configPath}";
        LoadCredential = map (s: "${s.name}:${toString s.file}") secrets;
        User = user;
        Group = user;
        StateDirectory = "netbird-server";
        StateDirectoryMode = "0750";
        RuntimeDirectory = "netbird-server";
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = stateDir;
        Restart = "on-failure";
        RestartSec = "5s";
      };
      # textfile-metrics' shared sandbox; unix for PostgreSQL, inet for the rest.
      hardening = {
        enable = true;
        level = "strict";
        network = "any";
      };
    };

    networking.firewall.allowedUDPPorts = lib.mkIf cfg.openFirewall cfg.stunPorts;
  };
}
