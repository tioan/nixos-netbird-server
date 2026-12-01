# Age of netbird-server's GeoLite files against what pkgs.netbird.io offers,
# as metrics (services.netbirdCombined.geoliteMetrics).
#
# With `server.disableGeoliteUpdate` the server starts from the newest
# files in its data directory and never asks upstream again - which keeps
# it starting without internet (with no files, that check is fatal) - so
# nothing would notice the data going stale or the files going missing.
# Once a day this textfile-metrics writer compares the newest file on disk
# with upstream's current file name (a HEAD, nothing downloaded) and
# exports both dates. Refreshing is a restart with the update on, or new
# files dropped into the data directory.
#
# URLs and file patterns are netbird-server's own (v0.82.0):
# https://github.com/netbirdio/netbird/blob/14a45446c7ea86827ab1d324e71cd37d85a4431f/management/server/geolocation/database.go#L19-L20
# https://github.com/netbirdio/netbird/blob/14a45446c7ea86827ab1d324e71cd37d85a4431f/management/server/geolocation/geolocation.go#L66-L67
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.netbirdCombined;
  gcfg = cfg.geoliteMetrics;
  inherit (lib) mkOption types;
  server = config.systemd.services.netbird-server.serviceConfig;
  dataDir = server.WorkingDirectory;
  p = gcfg.metricPrefix;
in
{
  options.services.netbirdCombined.geoliteMetrics = {
    enable = lib.mkEnableOption ''
      a daily textfile-metrics writer for the age of the server's GeoLite
      files against upstream (services.textfileMetrics must be on)
    '';

    metricPrefix = mkOption {
      type = types.str;
      default = config.services.textfileMetrics.metricPrefix;
      defaultText = lib.literalExpression "config.services.textfileMetrics.metricPrefix";
      description = "Prefix of the metric names (`<prefix>netbird_geolite_*`).";
    };

    databases = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            pattern = mkOption {
              type = types.str;
              description = "File name pattern in the data directory; the date is the `_YYYYMMDD.` part.";
            };
            url = mkOption {
              type = types.str;
              description = "Upstream URL whose Content-Disposition names the current file.";
            };
          };
        }
      );
      default = {
        city = {
          pattern = "GeoLite2-City_*.mmdb";
          url = "https://pkgs.netbird.io/geolocation-dbs/GeoLite2-City/download?suffix=tar.gz";
        };
        geonames = {
          pattern = "geonames_*.db";
          url = "https://pkgs.netbird.io/geolocation-dbs/GeoLite2-City-CSV/download?suffix=zip";
        };
      };
      description = "The databases, by the `db` label of their metrics.";
    };
  };

  config = lib.mkIf (cfg.enable && gcfg.enable) {
    services.textfileMetrics.writers.netbird-geolite = {
      description = "Age of netbird-server's GeoLite files against upstream";
      file = "netbird-geolite.prom";
      path = [
        pkgs.curl
        pkgs.gnugrep
      ];
      # Lists the server's data directory (0750, its group); the store and
      # the configuration live elsewhere or in files the group cannot read.
      supplementaryGroups = [ server.Group ];
      hardening.network = "any";
      script = ''
        # YYYYMMDD in a file name -> Unix time, empty if there is none.
        date_of() {
          local d
          d=$(grep -oE '_[0-9]{8}\.' <<<"$1" | tr -dc 0-9) || true
          [ -n "$d" ] && date -u -d "$d" +%s || true
        }
        echo "# HELP ${p}netbird_geolite_files GeoLite files of this kind in netbird-server's data directory."
        echo "# TYPE ${p}netbird_geolite_files gauge"
        echo "# HELP ${p}netbird_geolite_local_date_seconds Date of the newest GeoLite file on disk (the one the server uses)."
        echo "# TYPE ${p}netbird_geolite_local_date_seconds gauge"
        echo "# HELP ${p}netbird_geolite_upstream_date_seconds Date of the GeoLite file pkgs.netbird.io currently offers."
        echo "# TYPE ${p}netbird_geolite_upstream_date_seconds gauge"
        echo "# HELP ${p}netbird_geolite_upstream_reachable Whether pkgs.netbird.io answered the HEAD with a dated file name."
        echo "# TYPE ${p}netbird_geolite_upstream_reachable gauge"
        ${lib.concatStrings (
          lib.mapAttrsToList (db: d: ''
            shopt -s nullglob
            files=(${lib.escapeShellArg dataDir}/${d.pattern})
            shopt -u nullglob
            echo '${p}netbird_geolite_files{db="${db}"}' "''${#files[@]}"
            if [ "''${#files[@]}" -gt 0 ]; then
              # Same choice as the server: the last match, i.e. the newest date.
              t=$(date_of "''${files[-1]##*/}")
              [ -z "$t" ] || echo '${p}netbird_geolite_local_date_seconds{db="${db}"}' "$t"
            fi
            name=$(curl -sfI -m 20 ${lib.escapeShellArg d.url} | grep -i '^content-disposition:' | grep -oE 'filename="?[^";]+' || true)
            t=$(date_of "$name")
            if [ -n "$t" ]; then
              echo '${p}netbird_geolite_upstream_date_seconds{db="${db}"}' "$t"
              echo '${p}netbird_geolite_upstream_reachable{db="${db}"} 1'
            else
              echo '${p}netbird_geolite_upstream_reachable{db="${db}"} 0'
            fi
          '') gcfg.databases
        )}
      '';
      timer = {
        OnBootSec = "15min";
        OnUnitActiveSec = "1d";
      };
      startOnActivation = false;
    };
  };
}
