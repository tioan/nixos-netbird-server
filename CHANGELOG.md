# Changelog

## v0.1.0 – 2026-12-01

First release.

- `services.netbirdCombined`: NetBird's combined server (management API and gRPC, signal, relay, STUN and the embedded identity provider in one process), configured in Nix with secrets from files, SQLite or a local PostgreSQL, an admin command, and an optional Traefik part.
- `services.netbirdProxy`: `netbird-proxy`, which publishes services defined in NetBird under their own names and reaches the targets through embedded NetBird peers.
- `services.netbirdUpload`: a debug bundle upload server that keeps client bundles on your own host, with a root-only tool (`packages.<system>.netbird-debug-bundle`) to list them.
- `services.netbirdCombined.geoliteMetrics`: metrics comparing the server's GeoLite files with what upstream offers.
