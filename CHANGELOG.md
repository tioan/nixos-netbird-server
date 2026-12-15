# Changelog

## v0.2.0 – 2026-12-15

- Traefik part: new router `<name>-oauth2-meta` for the IdP's discovery document and signing keys (`/oauth2/.well-known/`, `/oauth2/keys`, priority 75), with its own middleware group `traefik.middlewares.discovery` (empty by default). netbird-server fetches the discovery document itself through the public name on every authentication-URL request of the reverse proxy, so a rate limit in `login` answered it with 429 and the proxy's login failed. Keep rate limits off `discovery`.

## v0.1.0 – 2026-12-01

First release.

- `services.netbirdCombined`: NetBird's combined server (management API and gRPC, signal, relay, STUN and the embedded identity provider in one process), configured in Nix with secrets from files, SQLite or a local PostgreSQL, an admin command, and an optional Traefik part.
- `services.netbirdProxy`: `netbird-proxy`, which publishes services defined in NetBird under their own names and reaches the targets through embedded NetBird peers.
- `services.netbirdUpload`: a debug bundle upload server that keeps client bundles on your own host, with a root-only tool (`packages.<system>.netbird-debug-bundle`) to list them.
- `services.netbirdCombined.geoliteMetrics`: metrics comparing the server's GeoLite files with what upstream offers.
