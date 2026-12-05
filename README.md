# MaksIT daprd (JetStream create-if-absent)

Lab overlay on **Dapr / components-contrib v1.18.4** so `state.jetstream` and `pubsub.jetstream` **create missing** JetStream resources that Dapr actually uses. No manual `nats kv add` / `nats stream add`, no product bootstrap Jobs, no bucket lists on maksit-buoy or the control-plane chart.

Image: `cr.maks-it.com/library/daprd:<VERSION>` (see repo-root `VERSION`).

Dapr 1.18 NATS surface is only those two components (KV + stream/consumer). **NATS Object Store is not a Dapr building block** - this image does not create object buckets; provision them outside Dapr (CLI, Job, or app NATS client) if needed.

Stock Dapr (docs + `Init` -> `KeyValue` only) still does **not** auto-create through 1.18.4 - this overlay remains required until an upstream change lands.

**Build requirement:** `go build` must use **`-tags=allcomponents`** (same as official daprd). Without it the binary panics at startup (`zz_notag.go`).

**Sidecar pull policy:** Dapr 1.18 has **no** per-pod `dapr.io/sidecar-image-pull-policy` annotation. Injected daprd uses control-plane **`dapr_sidecar_injector.sidecarImagePullPolicy`** (lab HA/single: **`Always`**). Apps only set `dapr.io/sidecar-image` to this custom tag. After rebuild/push, new pods re-pull thanks to injector Always.

## JetStream state revisions and expiry

Revision r2 exposes the JetStream KV revision as the Dapr ETag. A conditional update or delete compares the revision at the broker, including across sidecars. TTL records carry their requested lifetime and expire relative to the broker commit timestamp. Reads enforce expiry immediately. A snapshot sweep at startup and every minute purges expired revisions on NATS 2.10. Renewing the key creates a new revision that survives a stale purge. Ordinary JSON records keep their existing encoding.

Upgrade all sidecars sharing a bucket before enabling TTL writers or conditional consumers. Earlier images do unconditional deletes and cannot interpret expiring records. Publish the new tag before deploying applications that pin it.

## Behavior

| Resource | When missing | When present | Metadata (create only) |
|----------|--------------|--------------|-------------------------|
| KV bucket (`state.jetstream`) | `CreateKeyValue` on Init | unchanged | `replicas` (default 1), `storage` (`file`\|`memory`) |
| Stream (`pubsub.jetstream`) | `AddStream` on Init if `streamName` set | unchanged | `streamSubjects` (required, comma-separated), `streamReplicas`, `streamStorage` |
| Durable consumer (`pubsub.jetstream`) | `AddConsumer` on Subscribe if `durableName` set | bind only; config not updated | existing consumer fields (`replicas`, `ackPolicy`, ...) apply only on create |
| Ephemeral consumer | `AddConsumer` each Subscribe (fresh inbox) | n/a | - |

Existing buckets/streams/durables are **not** resized or upserted. Concurrent sidecar creates race to create, then re-open the winner.

## Build / push

Prefer RepoUtils release (image push to `cr.maks-it.com`):

```bat
utils\Invoke-ReleasePackage.bat
```

Quick local build (optional):

```bat
Build-Image.bat
Build-Image-Push.bat
```

Same via PowerShell:

```powershell
.\Build-Image.ps1
.\Build-Image.ps1 -Push   # needs registry auth for cr.maks-it.com
```

Default tag follows root `VERSION` (currently `1.18.4-js-autocreate-r2`).

## Verify the state component

Run `Test-StateRevision.ps1 -FirstSidecar <http-url> -SecondSidecar <http-url> -Store <component-name>` against two running instances with the same Dapr app ID and KV bucket. It writes a unique test key and checks cross-sidecar ETags, conflict handling, expiry and rejection of an expired revision.

## Wire into the cluster

**Option A - injector default** (all sidecars):

```yaml
global:
  registry: cr.maks-it.com/library
  tag: 1.18.4-js-autocreate-r2
```

Exact keys depend on the upstream Dapr Helm chart; prefer pinning the **sidecar** image to the custom tag while leaving operator/placement on stock tags if needed.

**Option B - per app** annotation (image only; pull policy is injector-wide):

```yaml
dapr.io/sidecar-image: "cr.maks-it.com/library/daprd:1.18.4-js-autocreate-r2"
```

Compose: set `image: cr.maks-it.com/library/daprd:1.18.4-js-autocreate-r2` (or build locally and retag) on `*_sidecar` services; remove `nats_sidecar` KV/stream ensure scripts.

## Repository layout

- `VERSION` - image tag / release version (`FileReleaseVersion`)
- `src/Dockerfile` - daprd build with JetStream overlays
- `src/overlays/` - components-contrib patches
- `utils/` - RepoUtils engines and plugins (from maksit-repoutils)
- `Test-StateRevision.ps1` - cross-sidecar state revision smoke test

## Upstream

Prefer contributing the same create-if-absent + metadata to [dapr/components-contrib](https://github.com/dapr/components-contrib) and dropping this overlay once a stock daprd release includes it.

## License

MIT - see [LICENSE.md](LICENSE.md).
