# NetBird's reverse proxy (services.netbirdProxy): a proxy cluster of its
# own for a self-hosted account. It registers with the management server
# with an access token, gets the services defined there (dashboard, API or
# Terraform), terminates TLS for them (ACME or certificates on disk),
# enforces their authentication and forwards through embedded NetBird
# peers - the targets need no public port.
#
# nixpkgs packages it (netbird-proxy) without a module. Configuration is
# environment variables (NB_PROXY_*); the token comes from a file, loaded
# as a systemd credential, so it never sits in the unit's environment
# file or the Nix store.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.netbirdProxy;
  inherit (lib) mkOption types;
  stateDir = "/var/lib/netbird-proxy";

  start = pkgs.writeShellScript "netbird-proxy-start" ''
    NB_PROXY_TOKEN=$(< "$CREDENTIALS_DIRECTORY/token")
    export NB_PROXY_TOKEN
    exec ${lib.getExe' cfg.package "netbird-proxy"}
  '';

  bool = b: if b then "true" else "false";

  # A port below 1024 needs CAP_NET_BIND_SERVICE: the main listener, or
  # :80 for ACME's http-01. L4 services binding their own low ports need
  # it too - add it with systemd.services.netbird-proxy.hardening.
  listenPort = lib.toInt (lib.last (lib.splitString ":" cfg.listenAddress));
  bindsLowPorts = listenPort < 1024 || (cfg.acme.enable && cfg.acme.challengeType == "http-01");
in
{
  options.services.netbirdProxy = {
    enable = lib.mkEnableOption "NetBird's reverse proxy";

    package = lib.mkPackageOption pkgs "netbird-proxy" { };

    domain = mkOption {
      type = types.str;
      example = "proxy.example.com";
      description = ''
        The proxy cluster's name. Services live under `<name>.<domain>`, or
        under a name of their own that is a CNAME to it.
      '';
    };

    managementAddress = mkOption {
      type = types.str;
      example = "http://127.0.0.1:8080";
      description = ''
        The management server, e.g. services.netbirdCombined's main port on
        loopback (then set `allowInsecure`), or its public https URL.
      '';
    };

    allowInsecure = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Let the token go out over plain gRPC (NB_PROXY_ALLOW_INSECURE); the
        per-RPC credentials refuse that otherwise. Only for a management
        address on loopback.
      '';
    };

    tokenFile = mkOption {
      type = types.path;
      example = "/run/secrets/netbird-proxy-token";
      description = ''
        File with the proxy's access token (`nbx_…`), created on the server
        with `netbird-server-admin token create --name <name>`. Loaded as a
        systemd credential, so it can stay readable by root only.
      '';
    };

    listenAddress = mkOption {
      type = types.str;
      default = ":443";
      example = "127.0.0.1:8443";
      description = "Where the proxy accepts TLS connections.";
    };

    proxyProtocol = mkOption {
      type = types.bool;
      default = false;
      description = "Expect a PROXY protocol header on TCP listeners (an L4 proxy in front).";
    };

    trustedProxies = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "127.0.0.1" ];
      description = "Upstream proxies whose PROXY header and X-Forwarded-For are believed.";
    };

    forwardedProto = mkOption {
      type = types.enum [
        "auto"
        "http"
        "https"
      ];
      default = "auto";
      description = "X-Forwarded-Proto sent to the targets.";
    };

    acme = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Certificates per service name from ACME. Off, the proxy serves
          `tls.crt`/`tls.key` from the certificate directory (or wildcard
          pairs, see NB_PROXY_WILDCARD_CERT_DIR in `environment`).
        '';
      };
      challengeType = mkOption {
        type = types.enum [
          "tls-alpn-01"
          "http-01"
        ];
        default = "tls-alpn-01";
        description = "ACME challenge; tls-alpn-01 needs the proxy reachable on 443, http-01 on 80.";
      };
    };

    certificateDirectory = mkOption {
      type = types.str;
      default = "${stateDir}/certs";
      description = ''
        Certificate cache. With ACME it also holds the account key
        (`acme_account+key`): back it up when CAA records pin the account.
      '';
    };

    healthAddress = mkOption {
      type = types.str;
      default = "127.0.0.1:8081";
      description = ''
        Health probes (`/healthz/ready` and so on) and Prometheus metrics
        (`/metrics`). The default stays clear of the combined server's and
        the upload server's.
      '';
    };

    wgPort = mkOption {
      type = types.nullOr types.port;
      default = null;
      example = 51821;
      description = ''
        Fixed WireGuard port of the embedded peers, so it can be opened for
        direct (P2P) tunnels; null picks one at random (relayed unless the
        NAT cooperates). Upstream: a fixed port only works with a single
        account.
      '';
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open `wgPort` (UDP).";
    };

    logLevel = mkOption {
      type = types.str;
      default = "info";
      description = "panic, fatal, error, warn, info, debug or trace.";
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        NB_PROXY_CROWDSEC_API_URL = "http://127.0.0.1:8080";
      };
      description = "Further NB_PROXY_* settings; these win over the options.";
    };

    after = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "netbird-server.service" ];
      description = "Units to start after, e.g. the management server on the same host.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.openFirewall || cfg.wgPort != null;
        message = "services.netbirdProxy.openFirewall needs a fixed wgPort.";
      }
    ];

    systemd.services.netbird-proxy = {
      description = "NetBird reverse proxy";
      after = [ "network-online.target" ] ++ cfg.after;
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      environment = {
        NB_PROXY_DOMAIN = cfg.domain;
        NB_PROXY_MANAGEMENT_ADDRESS = cfg.managementAddress;
        NB_PROXY_ADDRESS = cfg.listenAddress;
        NB_PROXY_FORWARDED_PROTO = cfg.forwardedProto;
        NB_PROXY_ACME_CERTIFICATES = bool cfg.acme.enable;
        NB_PROXY_CERTIFICATE_DIRECTORY = cfg.certificateDirectory;
        NB_PROXY_GEO_DATA_DIR = "${stateDir}/geolocation";
        NB_PROXY_HEALTH_ADDRESS = cfg.healthAddress;
        NB_PROXY_LOG_LEVEL = cfg.logLevel;
      }
      // lib.optionalAttrs cfg.allowInsecure { NB_PROXY_ALLOW_INSECURE = "true"; }
      // lib.optionalAttrs cfg.proxyProtocol { NB_PROXY_PROXY_PROTOCOL = "true"; }
      // lib.optionalAttrs (cfg.trustedProxies != [ ]) {
        NB_PROXY_TRUSTED_PROXIES = lib.concatStringsSep "," cfg.trustedProxies;
      }
      // lib.optionalAttrs cfg.acme.enable { NB_PROXY_ACME_CHALLENGE_TYPE = cfg.acme.challengeType; }
      // lib.optionalAttrs (cfg.wgPort != null) { NB_PROXY_WG_PORT = toString cfg.wgPort; }
      // cfg.environment;

      serviceConfig = {
        ExecStart = start;
        LoadCredential = [ "token:${toString cfg.tokenFile}" ];
        # /var/lib/netbird-proxy is a symlink into /var/lib/private.
        DynamicUser = true;
        StateDirectory = "netbird-proxy";
        StateDirectoryMode = "0700";
        WorkingDirectory = stateDir;
        Restart = "on-failure";
        RestartSec = "5s";
      };
      # textfile-metrics' shared sandbox. AF_NETLINK: Go's net package
      # lists interfaces through it.
      hardening = {
        enable = true;
        level = "strict";
        network = "any";
        addressFamilies = [ "AF_NETLINK" ];
        capabilities = lib.optional bindsLowPorts "CAP_NET_BIND_SERVICE";
      };
    };

    networking.firewall.allowedUDPPorts = lib.mkIf cfg.openFirewall [ cfg.wgPort ];
  };
}
