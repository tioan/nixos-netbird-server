# Evaluates every module of the flake in an x86_64-linux system, without
# building it, so it also runs on a workstation of another system: the
# options with their defaults, the units the modules render and their key
# settings. Builds a file reading "ok", or fails evaluation naming the check.
{
  pkgs,
  nixpkgs,
  modules,
}:
let
  inherit (nixpkgs) lib;
  eval =
    config:
    (lib.nixosSystem {
      system = "x86_64-linux";
      modules = modules ++ [
        {
          system.stateVersion = lib.trivial.release;
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
          # Writers become units only with the collector on.
          services.textfileMetrics.enable = true;
        }
        config
      ];
    }).config;

  combined = eval {
    services.netbirdCombined = {
      enable = true;
      domain = "netbird.example.com";
      port = 8095;
      openFirewall = true;
      store.engine = "postgres";
      database.createLocally = true;
      secretFiles = {
        "server.authSecret" = "/run/secrets/relay";
        "server.store.encryptionKey" = "/run/secrets/store";
      };
      settings.server.logLevel = "debug";
      setupPat = true;
      geolocation.enable = false;
      geoliteMetrics = {
        enable = true;
        metricPrefix = "lab_";
      };
      traefik = {
        enable = true;
        name = "mesh";
        dashboardUrl = "http://127.0.0.1:8091";
        middlewares = {
          all = [ "headers" ];
          api = [ "api-limit" ];
        };
      };
    };
  };
  server = combined.systemd.services.netbird-server;
  rendered = combined.services.netbirdCombined.settings.server;
  routers = combined.services.traefik.dynamicConfigOptions.http.routers;

  plainCombined = eval {
    services.netbirdCombined = {
      enable = true;
      domain = "netbird.example.com";
    };
  };

  # The messages of the failed assertions with these trusted proxies, set
  # through the option or directly in `settings`.
  proxyErrors =
    config:
    map (a: a.message) (
      lib.filter (a: !a.assertion && lib.hasInfix "trustedProxies" a.message)
        (eval {
          services.netbirdCombined = {
            enable = true;
            domain = "netbird.example.com";
          }
          // config;
        }).assertions
    );
  rejected =
    p:
    lib.any (lib.hasInfix "\"${p}\"") (proxyErrors {
      trustedProxies = [ p ];
    });

  proxy = eval {
    services.netbirdProxy = {
      enable = true;
      domain = "proxy.example.com";
      managementAddress = "http://127.0.0.1:8095";
      allowInsecure = true;
      tokenFile = "/run/secrets/proxy-token";
      listenAddress = "127.0.0.1:8443";
      proxyProtocol = true;
      trustedProxies = [ "127.0.0.1" ];
      wgPort = 51821;
      openFirewall = true;
    };
  };
  proxyUnit = proxy.systemd.services.netbird-proxy;

  upload = eval {
    services.netbirdUpload = {
      enable = true;
      name = "netbird-debug-upload";
      serverUrl = "https://upload.example.com";
      trustedProxies = [ "127.0.0.1/32" ];
      metrics.enable = true;
    };
  };
  uploadUnit = upload.systemd.services.netbird-debug-upload;

  nothing = eval { };

  checks = {
    "combined: listen, exposed address, issuer from the options" =
      rendered.listenAddress == "127.0.0.1:8095"
      && rendered.exposedAddress == "https://netbird.example.com:443"
      && rendered.auth.issuer == "https://netbird.example.com/oauth2";
    "combined: settings win over defaults" = rendered.logLevel == "debug";
    "combined: local postgres stores" =
      rendered.store.engine == "postgres"
      && rendered.authStore.dsn == "host=/run/postgresql user=netbird dbname=netbird_idp sslmode=disable"
      &&
        combined.services.postgresql.ensureDatabases == [
          "netbird"
          "netbird_events"
          "netbird_idp"
        ];
    "combined: loopback trusted" = rendered.reverseProxy.trustedPeers == [ "127.0.0.1/32" ];
    "combined: secrets as credentials, config rendered at start" =
      server.serviceConfig.LoadCredential == [
        "secret-server-authSecret:/run/secrets/relay"
        "secret-server-store-encryptionKey:/run/secrets/store"
      ]
      && lib.hasSuffix "--config /run/netbird-server/config.json" server.serviceConfig.ExecStart;
    "combined: environment" =
      server.environment.NB_SETUP_PAT_ENABLED == "true"
      && server.environment.NB_DISABLE_GEOLOCATION == "true";
    "combined: postgres ordering" = lib.elem "postgresql-setup.service" server.requires;
    "combined: STUN port open" = combined.networking.firewall.allowedUDPPorts == [ 3478 ];
    "combined: admin wrapper" = lib.any (
      p: p.name or "" == "netbird-server-admin"
    ) combined.environment.systemPackages;
    "combined: GeoLite writer with its timer" = combined.systemd.timers ? netbird-geolite;
    "traefik: routers with grouped middlewares" =
      routers.mesh-api.middlewares == [
        "headers"
        "api-limit"
      ]
      &&
        routers.mesh-setup.middlewares == [
          "headers"
          "mesh-deny"
        ]
      && routers.mesh-dashboard.service == "mesh-dashboard"
      && routers.mesh-grpc.entryPoints == [ "websecure" ];
    "combined without options: sqlite, loopback trusted, no Traefik" =
      plainCombined.services.netbirdCombined.settings.server.store.engine == "sqlite"
      &&
        plainCombined.services.netbirdCombined.settings.server.reverseProxy.trustedPeers
        == [ "127.0.0.1/32" ]
      && !(plainCombined.services.netbirdCombined.settings.server ? activityStore)
      && !(plainCombined.systemd.services.netbird-server.environment ? NB_SETUP_PAT_ENABLED)
      && !(plainCombined.services.postgresql.enable);
    "combined: valid trusted proxies accepted" =
      proxyErrors {
        trustedProxies = [
          "10.0.0.2/32"
          "192.168.0.0/16"
          "0.0.0.0/0"
          "::1/128"
          "2001:db8::/32"
        ];
      } == [ ];
    "combined: trusted proxies netbird-server would drop are rejected" = lib.all rejected [
      "10.0.0.2"
      "10.0.0.256/32"
      "10.0.0.2/33"
      "10.0.0.02/32"
      "10.0.0/24"
      "::1"
      "2001:db8::/129"
      "2001:xyz::/32"
      "proxy.example.com"
      ""
    ];
    "combined: trusted proxies in settings are checked too" =
      proxyErrors { settings.server.reverseProxy.trustedPeers = [ "10.0.0.2" ]; } != [ ];
    "combined: trusted proxies ignored with a configFile" =
      proxyErrors {
        configFile = "/run/secrets/netbird.json";
        trustedProxies = [ "10.0.0.2" ];
      } == [ ];
    "proxy: environment and token credential" =
      proxyUnit.environment.NB_PROXY_ADDRESS == "127.0.0.1:8443"
      && proxyUnit.environment.NB_PROXY_ALLOW_INSECURE == "true"
      && proxyUnit.environment.NB_PROXY_TRUSTED_PROXIES == "127.0.0.1"
      && proxyUnit.environment.NB_PROXY_WG_PORT == "51821"
      && !(proxyUnit.environment ? NB_PROXY_TOKEN)
      && proxyUnit.serviceConfig.LoadCredential == [ "token:/run/secrets/proxy-token" ];
    "proxy: no extra capability on a high port" = proxyUnit.serviceConfig.CapabilityBoundingSet == "";
    "traefik: entrypoint timeouts off for the streams" =
      combined.services.traefik.staticConfigOptions.entryPoints.websecure.transport.respondingTimeouts.readTimeout
      == "0s";
    "proxy: wg port open" = proxy.networking.firewall.allowedUDPPorts == [ 51821 ];
    "upload: unit, store and retention timer under its name" =
      uploadUnit.environment.STORE_DIR == "/run/netbird-debug-upload"
      && uploadUnit.environment.SERVER_URL == "https://upload.example.com"
      && uploadUnit.serviceConfig.RuntimeDirectory == "netbird-debug-upload"
      && upload.systemd.timers ? netbird-debug-upload-clean;
    "upload: metrics job" = upload.services.stateMetrics.jobs ? netbird-debug-upload;
    "nothing enabled: no units" =
      !(nothing.systemd.services ? netbird-server)
      && !(nothing.systemd.services ? netbird-proxy)
      && !(nothing.systemd.services ? netbird-upload)
      && !(nothing.services.traefik.enable);
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
if failed == [ ] then
  pkgs.writeText "netbird-server-eval" "ok\n"
else
  throw "netbird-server eval checks failed: ${lib.concatStringsSep "; " failed}"
