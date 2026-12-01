# NetBird's debug bundle upload server (services.netbirdUpload), packaged
# in nixpkgs as netbird-upload without a module.
#
# A client debug bundle holds the peer's WireGuard private key, its IPs and
# every domain name it resolved. Without a server of your own it goes to
# NetBird's public service (upload.debug.netbird.io); with this one it
# stays on your host. Remote bundle jobs (management API, parameter
# upload_url) can point here; the clients insist on https, so put a TLS
# proxy in front.
#
# The server has no real authentication: the header it checks is a
# constant, and anyone who reaches /upload-url gets a signed upload URL
# (valid 15 minutes, 50 MiB). Reachability is the access control - keep it
# behind a proxy with an allow list, or a secret path.
#
# Bundles live in the unit's RuntimeDirectory: tmpfs, 0700, never on disk
# or in a backup, gone when the service stops. A timer deletes those older
# than `retention`. Without NB_UPLOAD_SIGNING_KEY the server makes an
# ephemeral signing key, which is all short-lived URLs need.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.netbirdUpload;
  inherit (lib) mkOption types;
  storeDir = "/run/${cfg.name}";
  p = cfg.metrics.metricPrefix;

  bundleTool = pkgs.callPackage ../pkgs/netbird-debug-bundle.nix {
    inherit storeDir;
    inherit (cfg) retention;
    inherit (cfg.bundleTool) dnsPattern;
    urlCommand =
      if cfg.bundleTool.uploadUrlFile != null then
        "cat ${lib.escapeShellArg (toString cfg.bundleTool.uploadUrlFile)}"
      else if cfg.bundleTool.uploadUrl != null then
        "echo ${lib.escapeShellArg cfg.bundleTool.uploadUrl}"
      else
        "echo 'services.netbirdUpload.bundleTool: no upload URL configured' >&2; exit 1";
  };
in
{
  options.services.netbirdUpload = {
    enable = lib.mkEnableOption "NetBird's debug bundle upload server";

    package = lib.mkPackageOption pkgs "netbird-upload" { };

    name = mkOption {
      type = types.str;
      default = "netbird-upload";
      description = "Name of the unit, its runtime directory (the store) and its metrics job.";
    };

    listenAddress = mkOption {
      type = types.str;
      default = "127.0.0.1:8082";
      description = "Where the server listens (SERVER_ADDRESS), plain HTTP; the default stays clear of the combined server's and the proxy's ports.";
    };

    serverUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "https://upload.example.com";
      description = ''
        Public base of the upload URLs handed to clients (SERVER_URL),
        https. Null: set SERVER_URL in `environmentFile` instead, e.g. when
        it holds a secret path.
      '';
    };

    environmentFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Environment file for the unit (SERVER_URL, NB_UPLOAD_SIGNING_KEY).";
    };

    trustedProxies = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "127.0.0.1/32" ];
      description = ''
        Proxies whose X-Forwarded-For the rate limit (per client address)
        believes; without them every request counts as the proxy's.
      '';
    };

    retention = mkOption {
      type = types.str;
      default = "24h";
      description = "Age after which stored bundles are deleted (systemd-tmpfiles age).";
    };

    cleanInterval = mkOption {
      type = types.str;
      default = "15min";
      description = "How often the cleanup runs; systemd's own daily cleanup would let bundles live up to a day longer.";
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Extra environment for the server.";
    };

    metrics = {
      enable = lib.mkEnableOption ''
        a state-metrics job (nixos-textfile-metrics) exporting the number,
        size and oldest age of the stored bundles - a bundle older than the
        retention means the cleanup is broken and key material is lying
        around
      '';
      metricPrefix = mkOption {
        type = types.str;
        default = config.services.textfileMetrics.metricPrefix;
        defaultText = lib.literalExpression "config.services.textfileMetrics.metricPrefix";
        description = "Prefix of the metric names (`<prefix>netbird_debug_bundle*`).";
      };
    };

    bundleTool = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Install netbird-debug-bundle (root): list, inspect DNS lines of, delete stored bundles.";
      };
      uploadUrl = mkOption {
        type = types.nullOr types.str;
        default = if cfg.serverUrl != null then "${cfg.serverUrl}/upload-url" else null;
        defaultText = lib.literalExpression ''"''${serverUrl}/upload-url"'';
        description = "What `netbird-debug-bundle url` prints: the upload_url for a remote bundle job.";
      };
      uploadUrlFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "File whose content `netbird-debug-bundle url` prints instead, for a URL with a secret in it.";
      };
      dnsPattern = mkOption {
        type = types.str;
        default = "";
        example = "peer\\.example\\.com";
        description = "Extra extended regex for the log lines `netbird-debug-bundle dns` shows.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.serverUrl != null || cfg.environmentFile != null;
        message = "services.netbirdUpload: set serverUrl, or SERVER_URL in environmentFile.";
      }
    ];

    environment.systemPackages = lib.optional cfg.bundleTool.enable bundleTool;

    systemd.services.${cfg.name} = {
      description = "NetBird debug bundle upload server";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];

      environment = {
        SERVER_ADDRESS = cfg.listenAddress;
        STORE_DIR = storeDir;
      }
      // lib.optionalAttrs (cfg.serverUrl != null) { SERVER_URL = cfg.serverUrl; }
      // lib.optionalAttrs (cfg.trustedProxies != [ ]) {
        NB_API_RATE_LIMITING_TRUSTED_PROXIES = lib.concatStringsSep "," cfg.trustedProxies;
      }
      // cfg.environment;

      serviceConfig = {
        ExecStart = lib.getExe' cfg.package "netbird-upload";
        EnvironmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
        DynamicUser = true;
        RuntimeDirectory = cfg.name;
        RuntimeDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = "5s";
      };
      # textfile-metrics' shared sandbox; it listens and calls nothing.
      hardening = {
        enable = true;
        level = "strict";
        network = "loopback";
      };
    };

    # Retention: "e" only acts on the directory while it exists (it comes and
    # goes with the service). "mM:" ages files and the per-client
    # subdirectories by their modification time alone, so reading a bundle
    # (atime) does not keep it around.
    systemd.tmpfiles.rules = [ "e ${storeDir} - - - mM:${cfg.retention}" ];

    systemd.services."${cfg.name}-clean" = {
      description = "Delete NetBird debug bundles older than ${cfg.retention}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --clean --prefix=${storeDir}";
        # Optional: the directory only exists while the service runs.
        ReadWritePaths = [ "-${storeDir}" ];
      };
      # Root walks into the service's 0700 directory and deletes in it.
      hardening = {
        enable = true;
        level = "strict";
        capabilities = [
          "CAP_DAC_OVERRIDE"
          "CAP_DAC_READ_SEARCH"
          "CAP_FOWNER"
        ];
        # systemd-tmpfiles resolves %b (boot ID) in every config it reads;
        # ProcSubset=pid hides /proc/sys/kernel/random/boot_id.
        seeProcesses = true;
      };
    };
    systemd.timers."${cfg.name}-clean" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.cleanInterval;
        OnUnitActiveSec = cfg.cleanInterval;
      };
    };

    services.stateMetrics.jobs.${cfg.name} = lib.mkIf cfg.metrics.enable {
      description = "NetBird debug bundles stored on this host";
      intervalSeconds = 300;
      capabilities = [ "CAP_DAC_READ_SEARCH" ];
      path = [ pkgs.findutils ];
      script = ''
        count=0 bytes=0 oldest=0
        if [ -d ${storeDir} ]; then
          now=$(date +%s)
          while read -r size mtime; do
            count=$((count + 1))
            bytes=$((bytes + size))
            age=$((now - ''${mtime%.*}))
            if [ "$age" -gt "$oldest" ]; then oldest=$age; fi
          done < <(find ${storeDir} -type f -printf '%s %T@\n')
        fi
        echo "# HELP ${p}netbird_debug_bundles Debug bundles stored by the upload server."
        echo "# TYPE ${p}netbird_debug_bundles gauge"
        echo "${p}netbird_debug_bundles $count"
        echo "# HELP ${p}netbird_debug_bundle_bytes Total size of the stored debug bundles."
        echo "# TYPE ${p}netbird_debug_bundle_bytes gauge"
        echo "${p}netbird_debug_bundle_bytes $bytes"
        echo "# HELP ${p}netbird_debug_bundle_oldest_age_seconds Age of the oldest stored debug bundle, 0 when there is none."
        echo "# TYPE ${p}netbird_debug_bundle_oldest_age_seconds gauge"
        echo "${p}netbird_debug_bundle_oldest_age_seconds $oldest"
      '';
    };
  };
}
