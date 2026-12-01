# Root's tool for the debug bundles the upload server stores
# (services.netbirdUpload): list them, show their DNS-related lines,
# delete one, print the upload URL for a remote bundle job. The zip never
# leaves the host: it holds the peer's WireGuard private key (config.txt,
# state.json), and nothing here prints those files. `dns` selects lines by
# pattern (an allow list) from the logs and the status, and drops any that
# still mention key material.
{
  lib,
  writeShellApplication,
  unzip,
  gzip,
  gnugrep,
  findutils,
  coreutils,
  # Where the upload server stores bundles (its STORE_DIR).
  storeDir ? "/run/netbird-upload",
  # Shown in the "expired?" hint.
  retention ? "24h",
  # Shell command printing the upload URL for `url`.
  urlCommand ? "echo 'no upload URL configured' >&2; exit 1",
  # Extra extended regex for `dns`, e.g. the peers' DNS domain.
  dnsPattern ? "",
}:
writeShellApplication {
  name = "netbird-debug-bundle";
  runtimeInputs = [
    unzip
    gzip
    gnugrep
    findutils
    coreutils
  ];
  text = ''
    store=${lib.escapeShellArg storeDir}
    usage() { echo "usage: netbird-debug-bundle url | list | dns <key> | rm <key>" >&2; exit 2; }
    # Upload keys are <sha256 of the management URL>/<uuid>; anything else
    # never names a file in the store.
    bundle() {
      [[ "$1" =~ ^[0-9a-f]{64}/[0-9a-f-]{36}$ ]] || { echo "not an upload key: $1" >&2; exit 2; }
      [ -f "$store/$1" ] || { echo "no bundle $1 (expired after ${retention}?)" >&2; exit 1; }
      echo "$store/$1"
    }
    keyish='private.?key|preshared|secret|token|password'
    dnsLines='dns|resolv|nameserver|upstream|nxdomain|servfail|match.?domain|search.?domain${
      lib.optionalString (dnsPattern != "") "|${dnsPattern}"
    }'

    case "''${1:-}" in
      url)
        ${urlCommand}
        ;;
      list)
        [ -d "$store" ] || exit 0
        find "$store" -type f -printf '%P\t%s bytes\t%TY-%Tm-%Td %TH:%TM\n'
        ;;
      dns)
        [ $# -eq 2 ] || usage
        f=$(bundle "$2")
        entries=$(unzip -Z1 "$f")
        echo "== entries"
        echo "$entries"
        echo "== resolved_domains.txt"
        unzip -p "$f" resolved_domains.txt 2>/dev/null | grep -viE "$keyish" || true
        echo "== status.txt (DNS lines)"
        unzip -p "$f" status.txt 2>/dev/null | grep -iE 'dns|nameserver|domain' | grep -viE "$keyish" || true
        # client.log plus its rotations, and the iOS app's swift-log.log.
        while read -r e; do
          echo "== $e (DNS lines)"
          if [[ "$e" == *.gz ]]; then unzip -p "$f" "$e" | gzip -dc; else unzip -p "$f" "$e"; fi \
            | grep -iE "$dnsLines" \
            | grep -viE "$keyish" || true
        done < <(grep -E '\.log(\.gz)?$|\.log\.[0-9]+(\.gz)?$' <<< "$entries" || true)
        ;;
      rm)
        [ $# -eq 2 ] || usage
        f=$(bundle "$2")
        rm -- "$f"
        rmdir --ignore-fail-on-non-empty -- "$(dirname -- "$f")"
        echo "deleted $2"
        ;;
      *) usage ;;
    esac
  '';
}
