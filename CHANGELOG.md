# Changelog

## [1.18.4-js-autocreate-r2.6] - 2026-12-14

### Changed

- Rebuild daprd image after mass-update.


## [1.18.4-js-autocreate-r2.5] - 2026-12-13

### Changed

- Bump shared MaksIT library dependencies.


## [1.18.4-js-autocreate-r2.4] - 2026-12-09

### Changed

- Single version carrier layout; strip secondary Version stamps and keep Chart/.env placeholders.


## [1.18.4-js-autocreate-r2.3] - 2026-12-09

### Changed

- Single version carrier layout; strip secondary Version stamps and keep Chart/.env placeholders.


## [1.18.4-js-autocreate-r2.2] - 2026-12-08

### Changed

- Sync RepoUtils 2.0 catalog schema (secretProviders, registry catalogs, BGP subnet+hostOctet).


## [1.18.4-js-autocreate-r2.1] - 2026-12-08

### Changed

- Sync RepoUtils 2.0 catalog schema (secretProviders, registry catalogs, BGP subnet+hostOctet, pull-harbor).


All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/), and this project follows [Semantic Versioning](https://semver.org/).

## [1.18.4-js-autocreate-r2] - 2026-12-05

### Added

- Standalone product repo for custom daprd JetStream create-if-absent image (`cr.maks-it.com/library/daprd`).
- RepoUtils release path (`FileReleaseVersion`, Docker/Podman image push to Harbor `library/daprd`).
- JetStream KV revision as Dapr ETag, cross-sidecar conditional ops, and TTL expiry (r2).






