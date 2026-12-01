# The upload server the way a NetBird client uses it: ask /upload-url for a
# signed URL, PUT the bundle there. Then the bundle tool (list, the DNS
# lines without key material, url), the metrics job, and the retention
# cleanup deleting a bundle that is too old.
{ pkgs, modules }:
let
  # A bundle with one DNS line, one key line and a private key file.
  bundle = pkgs.runCommand "test-bundle.zip" { nativeBuildInputs = [ pkgs.zip ]; } ''
    mkdir b && cd b
    printf 'level=info msg="dns upstream 192.0.2.53 answered"\nlevel=info msg="dns private key loaded"\n' > client.log
    printf 'PrivateKey=c2VjcmV0LWtleS1mb3ItdGhlLXRlc3Q=\n' > config.txt
    zip -q $out client.log config.txt
  '';
  id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
in
pkgs.testers.runNixOSTest {
  name = "netbird-server-upload";

  nodes.machine = {
    imports = modules;
    environment.systemPackages = [ pkgs.jq ];
    services.textfileMetrics.enable = true;
    services.netbirdUpload = {
      enable = true;
      serverUrl = "http://127.0.0.1:8082";
      retention = "1h";
      metrics = {
        enable = true;
        metricPrefix = "test_";
      };
      bundleTool.dnsPattern = "upstream";
    };
  };

  testScript = ''
    import json

    machine.wait_for_unit("netbird-upload.service")
    machine.wait_for_open_port(8082)

    with subtest("no client header, no URL"):
        machine.fail("curl -sf 'http://127.0.0.1:8082/upload-url?id=${id}'")

    with subtest("signed URL, upload"):
        got = json.loads(machine.succeed(
            "curl -sf -H 'x-nb-client: netbird' 'http://127.0.0.1:8082/upload-url?id=${id}'"
        ))
        key = got["Key"]
        assert key.startswith("${id}/"), got
        machine.succeed(f"curl -sf -X PUT --data-binary @${bundle} '{got['URL']}'")
        machine.succeed(f"test -f /run/netbird-upload/{key}")
        # A second PUT to the same URL is refused.
        machine.fail(f"curl -sf -X PUT --data-binary @${bundle} '{got['URL']}'")

    with subtest("bundle tool"):
        assert key in machine.succeed("netbird-debug-bundle list")
        dns = machine.succeed(f"netbird-debug-bundle dns {key}")
        print(dns)
        assert "answered" in dns, dns
        assert "private key" not in dns, dns
        assert "c2VjcmV0" not in dns, dns
        assert machine.succeed("netbird-debug-bundle url").strip() == "http://127.0.0.1:8082/upload-url"
        machine.fail("netbird-debug-bundle dns ../../etc/passwd")

    with subtest("metrics"):
        machine.systemctl("start state-metrics-netbird-upload.service")
        prom = machine.succeed("cat /var/lib/prometheus-node-exporter-text-files/writers/*/state-netbird-upload.prom")
        print(prom)
        assert "test_netbird_debug_bundles 1" in prom, prom

    with subtest("retention: an old bundle is deleted"):
        machine.succeed(f"touch -d '-2 hours' /run/netbird-upload/{key} /run/netbird-upload/${id}")
        machine.systemctl("start netbird-upload-clean.service")
        machine.fail(f"test -e /run/netbird-upload/{key}")
        machine.succeed("test -d /run/netbird-upload")
  '';
}
