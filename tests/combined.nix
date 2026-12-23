# The combined server on its two stores:
#
#   sqlite    defaults, secrets as files, the admin wrapper
#   postgres  database.createLocally: three databases owned by the service
#             user, peer authentication over the socket; a restart; the
#             GeoLite writer against a stand-in for pkgs.netbird.io
#
# Geolocation is off on both (no internet in the VM); the GeoLite files the
# writer looks at are dated empty stand-ins.
{ pkgs, modules }:
let
  secrets = {
    "netbird-test/relay".text = "relay-secret-for-the-test\n";
    "netbird-test/store".text = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
    "netbird-test/cookie".text = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
  };
  common = {
    imports = modules;
    environment.etc = secrets;
    services.netbirdCombined = {
      enable = true;
      domain = "netbird.test";
      geolocation.enable = false;
      secretFiles = {
        "server.authSecret" = "/etc/netbird-test/relay";
        "server.store.encryptionKey" = "/etc/netbird-test/store";
        "server.auth.sessionCookieEncryptionKey" = "/etc/netbird-test/cookie";
      };
    };
  };

  # Answers a HEAD like pkgs.netbird.io: the current file's name in
  # Content-Disposition.
  standIn = pkgs.writers.writePython3 "geolite-stand-in" { } ''
    from http.server import BaseHTTPRequestHandler, HTTPServer


    class H(BaseHTTPRequestHandler):
        def do_HEAD(self):
            name = "GeoLite2-City_20260115.tar.gz"
            if "CSV" in self.path:
                name = "GeoLite2-City-CSV_20260115.zip"
            self.send_response(200)
            self.send_header("Content-Disposition",
                             f'attachment; filename="{name}"')
            self.end_headers()


    HTTPServer(("127.0.0.1", 8099), H).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "netbird-server-combined";

  nodes = {
    sqlite = common;

    postgres = {
      imports = [ common ];
      virtualisation.memorySize = 1536;
      services.netbirdCombined = {
        store.engine = "postgres";
        database.createLocally = true;
        geoliteMetrics = {
          enable = true;
          metricPrefix = "test_";
          databases = {
            city = {
              pattern = "GeoLite2-City_*.mmdb";
              url = "http://127.0.0.1:8099/geolocation-dbs/GeoLite2-City/download?suffix=tar.gz";
            };
            geonames = {
              pattern = "geonames_*.db";
              url = "http://127.0.0.1:8099/geolocation-dbs/GeoLite2-City-CSV/download?suffix=zip";
            };
          };
        };
      };
      services.textfileMetrics.enable = true;
      systemd.services.geolite-stand-in = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = standIn;
      };
    };
  };

  testScript = ''
    start_all()

    def up(node):
        node.wait_for_unit("netbird-server.service")
        node.wait_until_succeeds("curl -sf http://127.0.0.1:8080/api/instance", timeout=120)
        # Answers; healthy only once the relay is reachable at the public
        # address, which needs the TLS front this test leaves out.
        node.wait_until_succeeds("curl -s -o /dev/null http://127.0.0.1:9000/health", timeout=30)

    with subtest("sqlite: server up, secrets rendered, admin wrapper"):
        up(sqlite)
        sqlite.succeed("grep -q relay-secret-for-the-test /run/netbird-server/config.json")
        sqlite.fail("grep -q relay-secret-for-the-test /nix/store/*-netbird-server.json")
        sqlite.succeed("test -f /var/lib/netbird-server/store.db")
        out = sqlite.succeed("netbird-server-admin token create --name test")
        assert "Token: nbx_" in out, out
        # The wrapper's temporary configuration is gone again.
        sqlite.fail("ls -d /run/netbird-server-admin.*")
        sqlite.succeed("curl -sf -o /tmp/metrics http://127.0.0.1:9090/metrics && grep -q '^# TYPE' /tmp/metrics")

    with subtest("an empty secret file is refused, the old key still works"):
        sqlite.succeed("cp -L /etc/netbird-test/store /root/store && rm /etc/netbird-test/store")
        for content in ["", "\\n"]:
            sqlite.succeed(f"printf '{content}' > /etc/netbird-test/store")
            sqlite.fail("systemctl restart netbird-server.service")
            sqlite.fail("netbird-server-admin token create --name refused")
        sqlite.succeed("journalctl -b -u netbird-server.service | grep -q 'the file for server.store.encryptionKey is empty'")
        sqlite.succeed("cp /root/store /etc/netbird-test/store")
        sqlite.succeed("systemctl reset-failed netbird-server.service")
        sqlite.systemctl("restart netbird-server.service")
        up(sqlite)

    with subtest("postgres: local databases owned by the service user"):
        up(postgres)
        owners = postgres.succeed(
            "runuser -u postgres -- psql -tAc \"SELECT datname || ':' || pg_get_userbyid(datdba) FROM pg_database WHERE datname LIKE 'netbird%' ORDER BY 1\""
        ).split()
        assert owners == ["netbird:netbird", "netbird_events:netbird", "netbird_idp:netbird"], owners
        postgres.fail("test -e /var/lib/netbird-server/store.db")
        out = postgres.succeed("netbird-server-admin token create --name test")
        assert "Token: nbx_" in out, out
        postgres.systemctl("restart netbird-server.service")
        up(postgres)

    with subtest("GeoLite writer: local and upstream dates"):
        postgres.wait_for_unit("geolite-stand-in.service")
        postgres.succeed(
            "touch /var/lib/netbird-server/GeoLite2-City_20251201.mmdb /var/lib/netbird-server/GeoLite2-City_20260101.mmdb"
        )
        postgres.systemctl("start netbird-geolite.service")
        prom = postgres.succeed("cat /var/lib/prometheus-node-exporter-text-files/writers/netbird-geolite/netbird-geolite.prom")
        print(prom)
        for line in [
            'test_netbird_geolite_files{db="city"} 2',
            'test_netbird_geolite_files{db="geonames"} 0',
            'test_netbird_geolite_local_date_seconds{db="city"} 1767225600',
            'test_netbird_geolite_upstream_date_seconds{db="city"} 1768435200',
            'test_netbird_geolite_upstream_reachable{db="geonames"} 1',
        ]:
            assert line in prom, line
  '';
}
