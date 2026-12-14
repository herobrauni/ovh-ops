# Networking: external-dns, Envoy Gateway, tailnet — agent topic guide

Part of the `AGENTS.md` topic guides (`docs/agents/`). Read when touching DNS records,
Gateway/Envoy tuning, or tailnet-only exposure.

## external-dns — never go back to `--annotation-filter`

- external-dns v0.22.0 (chart 1.22.0) broke `--annotation-filter` on the CRD source: the filter is parsed via `metav1.ParseToLabelSelector` (`source/annotations/processors.go`) which rejects set-based selectors, the error is discarded in `NewSourceConfig`, and the resulting selector matches **nothing** in the informer transform — every DNSEndpoint is dropped from the cache. With `policy: sync` the very first sync after the upgrade mass-**deleted** every owned record in the Cloudflare zones `480p.com` (all records) and `brauni.dev` (all external-dns records); `riki.boo` survived only because its records were still owned under the older `k8s.cname-*` TXT prefix.
- The split-horizon scoping therefore uses `--label-filter=dns.scope in (...)` plus a `dns.scope` **label** on every DNSEndpoint (mirroring the annotation; `--label-filter` goes through the real `labels.Parse` and works — see `kubernetes/components/dnsendpoint`).
- Until upstream fixes annotation-filter parsing on the CRD source, do NOT switch these HelmReleases back to `--annotation-filter`, and treat any external-dns upgrade as potentially record-deleting: verify sources with a `--dry-run --once` one-off pod (`kubectl run` with the same args) before letting a new version reconcile.
- Leftover unowned `k8s.cname-*` TXT records plus their unowned CNAMEs still exist in `riki.boo` and are skipped by the `ovh-ops.`-prefixed instance (cosmetic; clean up by deleting them and letting external-dns recreate owned copies).

## Envoy Gateway tuning

- Timeout/keepalive tuning lives in `network/envoy-gateway/common/envoy.yaml` (ported from onedr0p's final state after his three 2026-09-14 iterations — do not resurrect the 30s/60s/120s intermediates): BackendTrafficPolicy `tcpKeepalive {idleTime 60s, interval 10s, probes 3}` + `connectionIdleTimeout 4s` + `streamIdleTimeout 1h` + `requestTimeout 0s` at Gateway scope; ClientTrafficPolicy same keepalive + `idleTimeout: 600s`.
- The downstream (CTP) idle timeout must stay well **above** the cloudflared keep-alive interval or tunnels reset mid-stream — that constraint is why the earlier 60s/120s values were wrong. His `connection.bufferLimit: 4Mi` was deliberately dropped again in the final tuning; do not re-add it blindly.
- Route-level BTPs override the 4s upstream idle close per app (see plex).
- Downstream TLS is TLS 1.3 only, with hybrid post-quantum key exchange first: `ecdhCurves: [X25519MLKEM768, X25519, P-384]` and no P-256 in the list. That holds for the `480p.com` and `riki.boo` gateways, whose listeners are only ever reached by the cloudflared tunnel, so a classical-only fallback would keep the harvest-now-decrypt-later exposure open. Leaf keys are ECDSA P-384 on the edge and mail Certificates (`privateKey.size: 384`).
- **`brauni.dev` is the exception, because the LAN resolves it straight to the gateway.** The in-network DNS servers answer `*.brauni.dev` with `public.brauni.dev` → the `envoy-brauni-dev-public` LoadBalancer address, so a device on the LAN never touches the Cloudflare edge and its TLS stack is the one that matters. `brauni-dev/clienttrafficpolicy.yaml` therefore carries a section-scoped twin of the gateway-wide policy for the `https` listener only: `minVersion: "1.2"` plus P-256 appended last. ClientTrafficPolicies do not merge across specificity levels — the section policy wins outright for its listener — so every other field of the gateway-wide policy is repeated there and the two files must be kept in step.
- Envoy already negotiates the hybrid group from its own defaults, so the explicit curve list exists to survive a future default change. `common/prometheusrule.yaml` alerts when the hybrid share drops below half, when a handshake lands below TLS 1.3 on a tunnel-only gateway, when P-256 appears there, and — on every gateway — when a handshake lands below TLS 1.2. The gateway is identified by pod name in those expressions, since all of them serve their listeners on the same internal address; the Grafana dashboard `Network / Envoy / TLS` shows the split by group and version.

## Cloudflare edge: 100 MiB per-request body cap

- Everything under `*.brauni.dev` / `*.480p.com` / `*.riki.boo` is proxied through the Cloudflare Tunnel, so the **plan-level request body cap applies to uploads**: on the Free plan it is exactly **100 MiB (104,857,600 bytes)** inclusive — measured 2026-11: `104857600` bytes reaches Envoy/Immich, `104857601` bytes gets Cloudflare's own `413 Payload Too Large` HTML page. A rejected request never reaches cloudflared/Envoy, so it leaves **no** trace in cluster logs (no Envoy 413, nothing in the app).
- The Immich web client uploads each asset as **one** multipart `POST /api/assets` (no chunking) and the server exposes no chunked-upload route, so files >100 MiB fail with the generic `unable_to_upload_file` toast while everything ≤100 MiB works — do not chase Immich/Envoy/CNPG settings for this. Above the cap you must bypass the edge (tailnet ingress, in-cluster CLI) or split the file.
- Cloudflare cache is never involved in uploads (POST ⇒ `cf-cache-status: DYNAMIC`); it only caches static assets (`HIT` on `/_app/*`).

## plex HTTPRoute / BackendTrafficPolicies

- The plex HTTPRoute (`media/plex`) uses named rules with `X-Plex-Http-Pipeline: infinite` set on **every** rule — PMS closes idle keep-alive connections after 20s otherwise, so Envoy must own the upstream pool — plus two route-level BackendTrafficPolicies: `plex` adds `requestBuffer 1Mi` + `connectionIdleTimeout 300s`, while `plex-events` (targetRef `sectionName: events`) re-sets the same timeout **without** requestBuffer because request buffering hangs WebSocket upgrades (`/:/eventsource`, `/:/websockets`).
- Rule order is most-specific-first (`subtitles` → `events` → `app` catch-all): Gateway API matching is first-match-wins and a rule with no matches matches everything, so a catch-all rule first would shadow the specific ones — keep the corrected order.

## Multi-domain routes

- Multi-domain auth (e.g. `echo` on `480p.com`/`brauni.dev`/`riki.boo`) uses separate `HTTPRoute` objects per hostname/domain with a matching `SecurityPolicy` per route (and one Authentik provider per hostname) — do not assume a single generated route can be targeted per-host with `sectionName`; follow `kubernetes/apps/network/echo/app/httproute.yaml` + `securitypolicy.yaml`. See `docs/agents/authentik.md`.

## Tailnet-only apps

- Tailnet-only apps intentionally skip the "App Exposure Rule" (`DNSEndpoint` + Homepage annotations): they get their name from MagicDNS and have no public route to annotate. Layer 3 uses `spec.type: LoadBalancer` + `spec.loadBalancerClass: tailscale` on the Service (app-template v5 templates all three fields); layer 7 uses a standalone Ingress with `ingressClassName: tailscale` and `spec.tls[].hosts`.
- `selfhosted/scanopy` (`app/ingress.yaml`) is the layer-7 reference: the `spec.tls[].hosts[0]` value becomes the MagicDNS name (`https://<host>.<tailnet>.ts.net`) and the operator provisions the Let's Encrypt cert itself — no HTTPRoute, DNSEndpoint or Homepage annotations involved. It needs MagicDNS + HTTPS certificates enabled in the tailnet admin console, otherwise the ingress proxy pod never gets an ADDRESS.
- The cluster pod network is IPv4-only (relevant for guests: `docs/agents/kubevirt-vms.md`).

## Cilium IP pool ownership

Restore pruning in a separate reconciliation before deleting any other objects. Combining the two can leave live resources outside Flux inventory. Check both inventory and live objects after cleanup.

`cilium-config` owns the cluster-scoped pool in `cilium/config/pool.yaml`. Bootstrap uses the same file. Keep the kube-api address (`10.10.8.10`) in range and the pool out of the `cilium` app inventory. Before moving a resource between Flux Kustomizations, disable pruning on the old owner and verify its inventory drops the resource before restoring pruning.
