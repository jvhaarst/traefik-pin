# traefik-pin

One file, one job: pin the Traefik version the home k3s cluster runs, somewhere Renovate
can actually see it.

## Why this exists

k3s decides the Traefik version for you, and it decides late. Measured on 2026-12-18:

| | chart | Traefik image |
|---|---|---|
| k3s v1.34.11 (what the cluster ran) | `traefik-40.1.4+up40.1.0` | **3.7.8**, built 2026-07-15 |
| k3s v1.34.13 (newest 1.34) | `traefik-40.1.7+up40.1.0` | 3.7.15 |
| `rancher/mirrored-library-traefik`, newest mirrored | — | 3.7.19 |
| upstream, newest | — | **3.7.23**, released 2026-12-17 |

The cluster sat on 3.7.8 for five months and fifteen patch releases — on the one
component that faces the internet, and whose entire security model is middlewares: a
vendored fail2ban plugin, `ipAllowList`, three `basicAuth` credentials and forwardAuth to
Authelia. The fixes it was missing included HTTP request smuggling, "failing open",
improper authentication, and a BasicAuth coalescing bug (CVE-2026-88010, fixed in
3.7.13) that lands squarely on those three basicAuth middlewares.

The fix was to stop taking k3s's choice: override `image.repository` to the official
`traefik` image and pin the tag. That is not a registry change —
`rancher/mirrored-library-traefik` is itself a Docker Hub repository — so it costs
nothing in pull limits, and it leaves the chart and the CRDs alone.

**But a pin is a ceiling, not a floor.** It is merged *over* k3s's own values, so a k3s
upgrade can no longer raise the Traefik version: when k3s moves its tag to 3.7.15, the
pin still wins. A visible five-month lag became an invisible freeze. Something has to
watch the pin, and that is this repository.

## Why it is a separate repository

The deployed value lives inside a YAML **string** — `HelmChartConfig/traefik`'s
`.spec.valuesContent` — in `upgrade_nodes`, which **has no git remote**. Renovate is a
forge-side bot: it can watch neither a repository that was never pushed nor a version
buried in a quoted string. So the tag is mirrored here, in a shape Renovate understands,
and `apply-to-cluster.sh` carries it back.

Two copies of one value is a real cost, accepted deliberately. The script prints all
three — pinned here, written in the file, running in the cluster — on every run, so
drift is visible the moment you look rather than at the next incident.

## Using it

Renovate opens a PR here when a new Traefik is released. CI checks it (below) and the
patch releases automerge. Nothing reaches the cluster on its own — no CI of this
repository can see the cluster — so afterwards:

```bash
git pull
./apply-to-cluster.sh            # show pinned vs in-file vs running
./apply-to-cluster.sh --apply    # edit the one line, apply, wait for the rollout
```

`--apply` rewrites exactly one line of a ~250-line file (the `tag:` under
`repository: traefik`), applies it, waits for helm-controller to re-render the chart,
and follows the rollout. The rollout is one replica at a time — `maxUnavailable: 1`,
`maxSurge: 0`, one pod per node — so it takes a few minutes on the Pis.

Set `HCC=<path>` if `upgrade_nodes` is not at `~/code/upgrade_nodes`.

## What CI checks, and why those things

`.github/workflows/verify.yaml` runs on every PR, and Renovate automerge gates on it:

1. **The tag exists on Docker Hub.** A typo otherwise reaches the ingress as
   `ImagePullBackOff`.
2. **It is built for `linux/amd64` *and* `linux/arm64v8`.** The cluster is four arm64
   Raspberry Pis and one amd64 mini PC. An amd64-only tag would roll out, crash-loop on
   four nodes of five, and take the ingress with it.
3. **It is still on the 3.7 line.** k3s ships Helm chart 40.1.x, which expects 3.7.x.
   Moving to 3.8 means upgrading the chart first, so `renovate.json` also refuses to
   automerge a minor — that one is a human decision, not a rubber stamp.

`apply-to-cluster.sh` repeats checks 1 and 2 before it applies, because a hand-edited
`traefik-image.yaml` never passes through CI.

## After a bump, check what a version jump breaks quietly

Pods going Ready is not evidence. 3.7.23 was verified by hand:

- **The vendored fail2ban plugin still compiles.** It is built by Yaegi at startup
  against whatever Traefik version is running, so a jump can break it:
  `kubectl -n kube-system logs deploy/traefik | grep -i 'Plugins loaded'`
- **The dashboard still demands basicAuth** — expect 401 from
  `https://traefik.vanhaarst.net/`.
- **MQTT still listens** on 1883 and 8883.

### Known noise since 3.7.23

```
WRN HTTP middleware already configured, skipping middlewareName=fail2ban origin=ip.yml
```

Not a fault. The file provider now recurses into the projected volume's timestamped
directory *as well as* following the top-level symlinks, so each dynamic file is parsed
twice; both parses are identical, the first wins, and the warning names the duplicate it
dropped. Expect a burst whenever the allowlist CronJob rewrites `ip.yml`.
