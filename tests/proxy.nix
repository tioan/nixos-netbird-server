# The reverse proxy end to end, against a real combined server:
#
#   server  netbird-server (SQLite) behind Traefik on https://mesh.test:8443
#           (the Traefik part of this flake, test CA), netbird-proxy on :443
#           with a static *.proxy.test certificate, talking to management
#           on loopback like a single-host setup does
#   client  a NetBird peer with an HTTP backend on 8080, which only the
#           mesh reaches
#
# Owner setup with a PAT on the server's own port (Traefik answers it with
# 403), a setup key and the client's login through Traefik, a proxy token
# from netbird-server-admin, then a service app.proxy.test -> client:8080
# with header authentication, created through the API. The client asks the
# proxy for it: 401 without the header, the backend's page with it - so
# the request went management -> proxy -> embedded peer -> mesh -> client.
{ pkgs, modules }:
let
  certs = pkgs.callPackage ./certs.nix { };
  backendMarker = "netbird-proxy-test-backend";
  headerName = "X-Test-Key";
  headerValue = "test-header-secret";

  hosts =
    nodes:
    let
      ip = nodes.server.networking.primaryIPAddress;
    in
    {
      ${ip} = [
        "mesh.test"
        "app.proxy.test"
      ];
    };
in
pkgs.testers.runNixOSTest {
  name = "netbird-server-proxy";

  nodes = {
    server =
      { nodes, ... }:
      {
        imports = modules;
        virtualisation.memorySize = 2048;
        networking.hosts = hosts nodes;
        security.pki.certificateFiles = [ "${certs}/ca.crt" ];

        # Test secrets; a real host takes them from sops, agenix or similar.
        environment.etc = {
          "netbird-test/relay".text = "relay-secret-for-the-test\n";
          "netbird-test/store".text = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
          "netbird-test/cookie".text = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
        };

        services.netbirdCombined = {
          enable = true;
          domain = "mesh.test";
          openFirewall = true;
          setupPat = true;
          # No internet in the VM; pkgs.netbird.io would be fatal.
          geolocation.enable = false;
          secretFiles = {
            "server.authSecret" = "/etc/netbird-test/relay";
            "server.store.encryptionKey" = "/etc/netbird-test/store";
            "server.auth.sessionCookieEncryptionKey" = "/etc/netbird-test/cookie";
          };
          settings.server = {
            exposedAddress = "https://mesh.test:8443";
            auth.issuer = "https://mesh.test:8443/oauth2";
            disableAnonymousMetrics = true;
          };
          traefik = {
            enable = true;
            # A tight limit on the IdP, so the test can tell that the
            # discovery router stays out of it.
            middlewares.login = [ "test-login-limit" ];
          };
        };

        services.traefik = {
          enable = true;
          staticConfigOptions.entryPoints.websecure.address = ":8443";
          # For the diagnostics when the client cannot log in.
          staticConfigOptions.accessLog = { };
          dynamicConfigOptions.http.middlewares.test-login-limit.rateLimit = {
            average = 1;
            period = "1s";
            burst = 5;
          };
          dynamicConfigOptions.tls.certificates = [
            {
              certFile = "${certs}/mesh.crt";
              keyFile = "${certs}/mesh.key";
            }
          ];
        };

        services.netbirdProxy = {
          enable = true;
          domain = "proxy.test";
          managementAddress = "http://127.0.0.1:8080";
          allowInsecure = true;
          tokenFile = "/run/netbird-proxy-token";
          acme.enable = false;
          certificateDirectory = "${certs}/proxy";
          wgPort = 51821;
          openFirewall = true;
          logLevel = "debug";
          after = [ "netbird-server.service" ];
          environment.NB_DISABLE_GEOLOCATION = "true";
        };
        # Started by the test once the token exists.
        systemd.services.netbird-proxy.wantedBy = pkgs.lib.mkForce [ ];

        networking.firewall.allowedTCPPorts = [
          443
          8443
        ];
      };

    client =
      { config, nodes, ... }:
      {
        # The flake's modules here too: whatever they bring along (a
        # consumer's package pins, for instance) reaches the client as well.
        imports = modules;
        networking.hosts = hosts nodes;
        security.pki.certificateFiles = [ "${certs}/ca.crt" ];
        environment.systemPackages = [ pkgs.jq ];

        services.netbird.clients.test = {
          port = 51820;
          openFirewall = true;
          hardened = false;
          # The daemon's own management URL (config.json; a *url.URL, so a
          # struct): NB_MANAGEMENT_URL only reaches the CLI, and the daemon
          # would wait for api.netbird.io, never reaching NeedsLogin for the
          # module's login unit. The setup key file is written by the test.
          config.ManagementURL = {
            Scheme = "https";
            Host = "mesh.test:8443";
          };
          environment.NB_MANAGEMENT_URL = "https://mesh.test:8443";
          login = {
            enable = true;
            setupKeyFile = "/run/netbird-setup-key";
          };
          logLevel = "debug";
        };
        # Started by the test once the setup key exists.
        systemd.services.netbird-test-login.wantedBy = pkgs.lib.mkForce [ ];
        # The backend is for the mesh only.
        networking.firewall.trustedInterfaces = [ config.services.netbird.clients.test.interface ];

        systemd.services.backend = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8080 --directory ${pkgs.writeTextDir "index.html" backendMarker}";
            DynamicUser = true;
          };
        };
      };
  };

  testScript = ''
    import json

    pat = None

    def api(node, method, path, body=None):
        cmd = f"curl -sSf -X {method} -H 'Authorization: Token {pat}' -H 'Content-Type: application/json' https://mesh.test:8443{path}"
        if body is not None:
            cmd += f" -d '{json.dumps(body)}'"
        return json.loads(node.succeed(cmd))

    start_all()

    with subtest("combined server comes up behind Traefik"):
        server.wait_for_unit("netbird-server.service")
        server.wait_until_succeeds("curl -sf http://127.0.0.1:8080/api/instance", timeout=120)
        server.wait_for_unit("traefik.service")
        client.wait_until_succeeds("curl -sf https://mesh.test:8443/api/instance", timeout=60)
        # The rendered configuration carries the secrets, readable only by the service.
        server.succeed("grep -q relay-secret-for-the-test /run/netbird-server/config.json")
        server.succeed("test $(stat -c %a /run/netbird-server) = 700")

    with subtest("IdP discovery and keys bypass the login rate limit"):
        def codes(path, count=30):
            out = client.succeed(
                f"for i in $(seq {count}); do curl -s -o /dev/null -w '%{{http_code}}\\n' https://mesh.test:8443{path}; done"
            )
            return out.split()
        for path in ("/oauth2/.well-known/openid-configuration", "/oauth2/keys"):
            got = codes(path)
            assert set(got) == {"200"}, (path, got)
        # Other IdP paths stay behind the limit.
        got = codes("/oauth2/auth")
        assert "429" in got, got

    with subtest("owner setup is blocked through Traefik, open on the server's port"):
        client.succeed("test $(curl -s -o /dev/null -w '%{http_code}' -X POST https://mesh.test:8443/api/setup) = 403")
        setup = json.loads(server.succeed(
            "curl -sSf -X POST http://127.0.0.1:8080/api/setup -H 'Content-Type: application/json' "
            + "-d '{\"email\":\"admin@example.test\",\"password\":\"Netbird-test-Passw0rd!\",\"name\":\"Admin\",\"create_pat\":true,\"pat_expire_in\":1}'"
        ))
        pat = setup["personal_access_token"]
        assert pat, setup

    with subtest("client joins the mesh through Traefik"):
        key = api(client, "POST", "/api/setup-keys", {
            "name": "test", "type": "one-off", "expires_in": 86400,
            "auto_groups": [], "usage_limit": 1,
        })["key"]
        client.wait_for_unit("netbird-test.service")
        client.succeed(f"umask 077 && printf %s '{key}' > /run/netbird-setup-key")
        # A oneshot that waits for the daemon: started without blocking, so the
        # wait below (with its diagnostics) has the timeout.
        client.systemctl("start --no-block netbird-test-login.service")
        try:
            client.wait_until_succeeds(
                "netbird-test status --json | jq -e '.management.connected and .signal.connected'", timeout=120
            )
        except Exception:
            client.execute("netbird-test status -d >&2; journalctl -u netbird-test -u netbird-test-login --no-pager | tail -n 80 >&2")
            server.execute("journalctl -u traefik --no-pager | tail -n 40 >&2")
            raise
        client.wait_for_unit("backend.service")

    with subtest("proxy registers with a token from netbird-server-admin"):
        out = server.succeed("netbird-server-admin token create --name test-proxy")
        token = next(l.split(":", 1)[1].strip() for l in out.splitlines() if l.startswith("Token:"))
        server.succeed(f"umask 077 && printf %s '{token}' > /run/netbird-proxy-token")
        server.systemctl("start netbird-proxy.service")
        server.wait_until_succeeds("curl -sf http://127.0.0.1:8081/healthz/ready", timeout=120)
        server.succeed("curl -sf -o /tmp/metrics http://127.0.0.1:8081/metrics && grep -q '^# TYPE' /tmp/metrics")

    with subtest("a service through the proxy reaches the client's backend over the mesh"):
        peers = api(client, "GET", "/api/peers")
        peer = next(p for p in peers if p["hostname"] == "client")
        api(client, "POST", "/api/reverse-proxies/services", {
            "name": "app", "domain": "app.proxy.test", "enabled": True, "mode": "http",
            "targets": [{
                "target_type": "peer", "target_id": peer["id"], "protocol": "http",
                "port": 8080, "path": "/", "enabled": True,
            }],
            "auth": {"header_auths": [{"enabled": True, "header": "${headerName}", "value": "${headerValue}"}]},
        })
        curl = "curl -s --max-time 10 https://app.proxy.test/"
        client.wait_until_succeeds(
            f"{curl} -H '${headerName}: ${headerValue}' | grep -q ${backendMarker}", timeout=180
        )
        client.succeed(f"test $({curl} -o /dev/null -w '%{{http_code}}') = 401")
        client.succeed(f"test $({curl} -o /dev/null -w '%{{http_code}}' -H '${headerName}: wrong') = 401")

    with subtest("server restart keeps the account"):
        server.systemctl("restart netbird-server.service")
        server.wait_until_succeeds("curl -sf http://127.0.0.1:8080/api/instance", timeout=120)
        assert any(p["hostname"] == "client" for p in api(client, "GET", "/api/peers"))
  '';
}
