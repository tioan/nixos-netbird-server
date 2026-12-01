# A throwaway CA with two server certificates for the VM tests: mesh.test
# (the control plane behind Traefik) and *.proxy.test (static certificate
# of the reverse proxy, as tls.crt/tls.key in proxy/). Generated at build
# time; nothing here is a secret.
{ runCommand, openssl }:
runCommand "netbird-test-certs" { nativeBuildInputs = [ openssl ]; } ''
  mkdir -p $out/proxy
  cd $out
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -days 3650 -subj /CN=netbird-test-ca -keyout ca.key -out ca.crt \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
  leaf() {
    local out=$1 cn=$2 san=$3
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -subj "/CN=$cn" -keyout "$out.key" -out leaf.csr
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "$san" > leaf.ext
    openssl x509 -req -in leaf.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
      -days 3650 -extfile leaf.ext -out "$out.crt"
    rm leaf.csr leaf.ext
  }
  leaf mesh mesh.test DNS:mesh.test
  # Quoted: stdenv's nullglob would drop an unmatched glob.
  leaf proxy/tls proxy.test 'DNS:proxy.test,DNS:*.proxy.test'
  chmod 0444 *.key proxy/*.key
''
