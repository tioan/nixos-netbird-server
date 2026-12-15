# Traefik in front of services.netbirdCombined (opt-in): HTTP routers for
# the gRPC services, the relay, the REST API, the IdP and the dashboard,
# after NetBird's own reverse proxy template (infrastructure_files/
# getting-started.sh, render_nginx_conf). TLS, the certificate and the
# entrypoint are Traefik's own configuration; middlewares (headers, rate
# limits, a WAF) are named per router group.
#
# The dashboard is static files, which Traefik cannot serve: run a file
# server for services.netbird.server.dashboard.finalDrv (nixpkgs' dashboard
# module, enableNginx = false) and point `dashboardUrl` at it. The README
# has a Caddy example.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.netbirdCombined;
  tcfg = cfg.traefik;
  inherit (lib) mkOption types;
  n = suffix: "${tcfg.name}-${suffix}";
  backend = "127.0.0.1:${toString cfg.port}";

  middlewareGroup =
    description:
    mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Traefik middlewares for ${description}, after `middlewares.all`.";
    };
in
{
  options.services.netbirdCombined.traefik = {
    enable = lib.mkEnableOption "Traefik routers for the combined server (services.traefik must be on)";

    name = mkOption {
      type = types.str;
      default = "netbird";
      description = "Prefix of the routers, services and middlewares this part defines.";
    };

    entryPoints = mkOption {
      type = types.listOf types.str;
      default = [ "websecure" ];
      description = "Entrypoints of the routers.";
    };

    tls = mkOption {
      type = types.attrsOf types.anything;
      default = { };
      example = {
        certResolver = "letsencrypt";
      };
      description = "The routers' `tls` section; `{ }` means TLS with a certificate from Traefik's store.";
    };

    dashboardUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "http://127.0.0.1:8091";
      description = "Where the dashboard's files are served; null leaves out the catch-all dashboard router.";
    };

    blockSetup = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Answer `/api/setup` with 403 through Traefik. The owner setup is open
        to anyone until an owner exists; with this on, it is only reachable
        on the server's own port (e.g. over SSH).
      '';
    };

    middlewares = {
      all = middlewareGroup "every router, first in each chain";
      grpc = middlewareGroup "the gRPC router (signal, management)";
      relay = middlewareGroup "the relay and WebSocket proxy router";
      api = middlewareGroup "the REST API router";
      login = middlewareGroup "the IdP router (/oauth2/)";
      discovery = middlewareGroup "the IdP's public metadata router (/oauth2/.well-known/, /oauth2/keys)";
      dashboard = middlewareGroup "the dashboard router";
    };
  };

  config = lib.mkIf (cfg.enable && tcfg.enable) {
    # Signal and management are long-lived gRPC streams, the relay a
    # WebSocket: Traefik 3's default readTimeout of 60 s on an entrypoint
    # cuts them every minute (504 on the management stream). Defaults only,
    # for the entrypoints the routers use.
    services.traefik.staticConfigOptions.entryPoints = lib.genAttrs tcfg.entryPoints (_: {
      transport.respondingTimeouts = lib.mapAttrs (_: lib.mkDefault) {
        readTimeout = "0s";
        writeTimeout = "0s";
        idleTimeout = "0s";
      };
    });

    services.traefik.dynamicConfigOptions.http = {
      routers =
        lib.mapAttrs
          (
            _: r:
            r
            // {
              inherit (tcfg) entryPoints tls;
              middlewares = tcfg.middlewares.all ++ r.middlewares or [ ];
            }
          )
          (
            {
              # Explicit priorities: Traefik's default (rule length) would
              # rank PathPrefix(`/api/`) above Path(`/api/setup`).
              ${n "grpc"} = {
                rule = "Host(`${cfg.domain}`) && (PathPrefix(`/signalexchange.SignalExchange/`) || PathPrefix(`/management.ManagementService/`))";
                priority = 90;
                middlewares = tcfg.middlewares.grpc;
                service = n "grpc";
              };
              # Traefik upgrades WebSockets on its own.
              ${n "relay"} = {
                rule = "Host(`${cfg.domain}`) && (PathPrefix(`/relay`) || PathPrefix(`/ws-proxy/`))";
                priority = 80;
                middlewares = tcfg.middlewares.relay;
                service = n "api";
              };
              ${n "api"} = {
                rule = "Host(`${cfg.domain}`) && PathPrefix(`/api/`)";
                priority = 70;
                middlewares = tcfg.middlewares.api;
                service = n "api";
              };
              ${n "oauth2"} = {
                rule = "Host(`${cfg.domain}`) && PathPrefix(`/oauth2/`)";
                priority = 70;
                middlewares = tcfg.middlewares.login;
                service = n "api";
              };
              # The IdP's discovery document and signing keys: public, and
              # fetched by netbird-server itself through the public name -
              # on every authentication-URL request of the reverse proxy,
              # without a cache - so a rate limit in `login` would answer
              # its own server with 429 ("failed to create OIDC provider").
              ${n "oauth2-meta"} = {
                rule = "Host(`${cfg.domain}`) && (PathPrefix(`/oauth2/.well-known/`) || Path(`/oauth2/keys`))";
                priority = 75;
                middlewares = tcfg.middlewares.discovery;
                service = n "api";
              };
            }
            // lib.optionalAttrs tcfg.blockSetup {
              ${n "setup"} = {
                rule = "Host(`${cfg.domain}`) && Path(`/api/setup`)";
                priority = 100;
                middlewares = [ (n "deny") ];
                service = n "api";
              };
            }
            // lib.optionalAttrs (tcfg.dashboardUrl != null) {
              ${n "dashboard"} = {
                rule = "Host(`${cfg.domain}`)";
                priority = 10;
                middlewares = tcfg.middlewares.dashboard;
                service = n "dashboard";
              };
            }
          );

      # An allow list with an address nobody has (TEST-NET-1) is Traefik's
      # way to answer 403.
      middlewares = lib.mkIf tcfg.blockSetup {
        ${n "deny"}.ipAllowList.sourceRange = [ "192.0.2.1/32" ];
      };

      services = {
        ${n "grpc"}.loadBalancer.servers = [ { url = "h2c://${backend}"; } ];
        ${n "api"}.loadBalancer.servers = [ { url = "http://${backend}"; } ];
      }
      // lib.optionalAttrs (tcfg.dashboardUrl != null) {
        ${n "dashboard"}.loadBalancer.servers = [ { url = tcfg.dashboardUrl; } ];
      };
    };
  };
}
