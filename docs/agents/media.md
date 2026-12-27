# Media stack — agent topic guide

Part of the `AGENTS.md` topic guides (`docs/agents/`). Read when working on anything in
`kubernetes/apps/media/`. Background plans/phase logs: `docs/infinidysk-migration.md`,
`docs/jellyfin-v12-upgrade.md`.

## Storage architecture

See the [CSI pilot assessment](../media-mounts.md) for alternatives and acceptance tests. It does not change the current sidecar design.

- InfiniDysk is the media download backend (Usenet/NZB via a SABnzbd-compatible API); import strategy is `symlinks`, and the consumer farm lives on the `symlinks` PVC mounted at `/aio/symlinks` (plex_hd, plex_4k, other, …). Media servers read the farm; subtitle sidecars write next to the farm symlink.
- Remote mounts use **rclone sidecar containers co-located in each app pod** (not a CSI driver): the sidecar runs `rclone mount` with `Bidirectional` mount propagation on a host `/tmp` path; the app container picks the mount up via `HostToContainer` propagation. Mount lifecycle ties to the app pod and mount failures surface as sidecar probe failures that block the pod. Canonical pattern: `kubernetes/apps/media/sonarr/app/helmrelease.yaml` / `media/media-debug/app/helmrelease.yaml`.
- rclone's password obfuscation is **not deterministic**, so sidecars take the raw WebDAV password and run `rclone obscure` in their entrypoint instead of keeping a second stored copy. The credentials come from `media/infinidysk-secret` (`INFINIDYSK__WEBDAV__USER` / `INFINIDYSK__WEBDAV__PASSWORD`).
- s6-overlay images (`linuxserver/*`, `syncthing/syncthing`, …) must NOT get `runAsNonRoot`/`runAsUser` — see `docs/agents/app-notes.md`.

## InfiniDysk (`media/infinidysk`)

Runs **InfiniDysk 2.x** (`ghcr.io/infinidysk/infinidysk-next`, Rust, PostgreSQL store `infinidysk`; v1 was retired on 2026-12-08 and `infinidysk-v2` was renamed to `infinidysk` — historical cutover log: `docs/infinidysk-v2-cutover.md`). Serves UI, SABnzbd API, WebDAV, and `/metrics` on single port **3000**. Facts not obvious from the manifests:

1. **Per-pod rclone sidecars stay and the built-in FUSE mount stays off** (`INFINIDYSK__MOUNT__FUSE=false`): a FUSE mount lives in one pod's host namespace, so consumer pods would need node pinning and share one mount provider as a failure domain.
2. **Settings surface is `INFINIDYSK__*` (env > database > defaults) with snake_case JSON**, and `INFINIDYSK_DATABASE_URL` has **one** underscore (startup variable, not `INFINIDYSK__*`). `NZBDAV_CONFIG__*` was only read during the 1.x->2.x import and is no longer used.
3. **`INFINIDYSK__MOUNT__DIR` (`/aio/remote/infinidysk`) must be identical** in the pod and every consumer (completed releases are symlinks with absolute targets `-> /aio/remote/infinidysk/.ids/…`) — hence no remote path mappings. InfiniDysk also resolves library symlinks for health/repair via a **loopback self-mount** (`http://127.0.0.1:3000/`, same pod netns) at `/aio/remote/infinidysk`. Any consumer that _copies_ a finished release must dereference (`cp -L`) and tolerate symlinked entries.
4. **Every consumer sidecar needs `--links`** (turns `*.rclonelink` into real symlinks into `.ids`) and **must be added to `media/infinidysk/app/ciliumnetworkpolicy.yaml` in the same commit**, or its FUSE mount serves an empty tree and stalls the rollout.
5. **PostgreSQL store**: `INFINIDYSK_DATABASE_URL` points at database `infinidysk` on `postgres18`, kept locally in `media/infinidysk/app/externalsecret.yaml` rather than `components/cnpg` because app-template renders `env` in sorted key order (breaking `$(VAR)` composition) and the app takes a single connection URL. 2.x keeps the NZB blobs inside PostgreSQL (~3.6 GB; see `pgdumpall.yaml` `20Gi` deep-verify capacity). `/config` (`metrics.sqlite`, logs) is backed up by `components/kopiur`.
6. **`INFINIDYSK__ARR_INSTANCES` hosts must use port 80**: all four *arr Services expose 80 (the Radarrs map `80 -> 7878` via `targetPort`), so `radarr:7878` from another pod times out instead of failing fast. Fixed UUID `id`s on both providers and *arr instances preserve stats and quota usage across restarts.
7. **There is no Plex/Jellyfin push-scan integration** in InfiniDysk — both servers use periodic library scans (and `infinidysk-sync-helper` triggers scans for manual `other`-category NZBs).
8. **Probes & canary**: `/healthz` serves unauthenticated probes; `media/media-debug` is the canonical consumer (busybox + `rclone-infinidysk` sidecar + `symlinks` PVC at `/aio/symlinks`).
9. **Sign-in is native OIDC** against authentik at `https://infinidysk.480p.com` (`blueprints/infinidysk-oidc.yaml`, client `infinidysk`, bound to group **`Platform`** — 2.x dropped `OIDC_ADMIN_CLAIM` and makes every SSO user an admin, so `Media` must not be bound; `INFINIDYSK__AUTH__LOCAL_LOGIN=true` stays on as break-glass). The HTTPRoute carries no `components/authentik` SecurityPolicy and is absent from `outpost-routes.yaml`, so the SABnzbd API on `:3000` is internet-reachable up to API-key auth. `INFINIDYSK__AUTH__OIDC__ISSUER` needs the trailing slash (`…/application/o/infinidysk/`), and `INFINIDYSK__AUTH__OIDC__REDIRECT_URI` is pinned strictly to `https://infinidysk.480p.com/auth/oidc/callback`.
10. **`/metrics` sits behind the admin API key** (`INFINIDYSK__AUTH__API_KEY` from `/infinidysk/ADMIN_API_KEY`, separate from `/infinidysk/API_KEY` used for SABnzbd); `ServiceMonitor/infinidysk` sends it as Bearer auth.
11. **2.x behavioural notes**: no PAR2 gap repair (`auto_repair` = recheck + Arr replacement), hardcoded `QueueRules`, `other` is a manual category (`sab.manual_category`), and archived payloads are decompressed only when members are **stored** (`-m0`, so compressed RAR/7z payloads are rejected on import).

## `media/infinidysk-sync-helper` (manual NZBs)

A busybox poller with a **read-only** `rclone-infinidysk` sidecar (`--links`, `--read-only`, VFS cache off) and the `symlinks` PVC: for every SAB history slot with `status: Completed` (category `other`) it recreates the release's symlinks under `/aio/symlinks/other/` and clears the job with `del_files=0`. Replaces `zurg-sync-helper` + `altmount-sync-helper`. Traps:

1. Clearing the history entry also removes `completed-symlinks/<category>/<release>`, so the farm copy is created and every link verified to resolve **before** the clear — the farm link is what keeps the release library-linked for health/repair and out of Remove Orphaned Files. A farm copy that is short or has a non-resolving link is removed and retried while its job stays.
2. `mode=history` ignores `limit` (because `api.ignore-history-limit` is on), so every slot must be processed — polling only the newest one stalls behind a Downloading item.
3. Slots arrive as one compact `},{`-joined line, and a `read` loop over a split without a terminating newline silently drops the last (newest) slot — 33 slots parsed as 32 once. Keep the trailing-newline handling.
4. `DRY_RUN=1` / `CLEAR_JOBS=0` place links without touching history (first run against an untrusted backend).
5. Its ingress (port 3000) lives in `media/infinidysk/app/ciliumnetworkpolicy.yaml` like every other consumer, and it is allowlisted in both `util/check_security_invariants.sh` lists.
6. After a pass that placed something it refreshes Jellyfin's `Other` library (`POST /Items/<id>/Refresh?Recursive=true`, library id resolved by name from `/Library/MediaFolders` at runtime). `POST /Library/Media/Updated` is a 204 no-op for that library (`EnableRealtimeMonitor` off in its `options.xml`), and Jellyfin 12 accepts only `Authorization: MediaBrowser Token="<key>"` (`X-Emby-Token` and `?api_key=` are 401). The token is `/jellyfin/API_KEY` in Infisical (admin-scoped); a failed refresh is a WARN that never blocks placement.

## *arr apps

- `sonarr4k`, `radarr4k` and `bazarr4k` use their HD counterpart's `app/` path. Set instance-specific values in each `ks.yaml` under `postBuild.substitute`. Check both renders when editing a shared manifest.
- When moving a Flux child to a shared path, keep the old directory and defaults for the previous substitutions until the children reconcile. A child can see the new Git revision before `cluster-apps` updates its spec.
- The builds here ship Servarr's `AllowedHostsCheck` health warning when `AllowedHosts` is empty and `AuthenticationRequired` is not `Enabled`. Fix: `RADARR__SERVER__ALLOWEDHOSTS` / `SONARR__SERVER__ALLOWEDHOSTS` / `PROWLARR__SERVER__ALLOWEDHOSTS` = `<public-host>,<app>.media.svc.cluster.local`, and then **every** `httpGet` probe needs `httpHeaders: [{name: Host, value: <app>.media.svc.cluster.local}]` — kubelet sends `Host: <podIP>:<port>` and the filter 400s it, so probes without the override restart-loop the pod. Verified against the live image: allowed names → 200/302, pod IP/unknown hosts → 400, `Host: localhost` still allowed. Flipping `AUTH__REQUIRED: Enabled` only _silences_ the health check while `AUTH__METHOD: External` is in play — cosmetic, not a fix.
- Radarr runs `ghcr.io/home-operations/radarr` **7.1.2** (moved off the `realzombee/radarr` 6.5.1 fork on 2026-12-27). The old 6.5.1 image's Emby/Jellyfin notification only sent `X-MediaBrowser-Token`; Jellyfin 12 answers that with 401 (it requires `Authorization: MediaBrowser Token="<key>"`), so Radarr imports never triggered a Jellyfin library refresh and newly downloaded movies stayed in Seerr `processing` until the 12 h Jellyfin scan. Radarr ≥7 sends the Authorization header. Like Sonarr it runs as 1000:1000 with a read-only root FS.
- Sonarr uses native Postgres env configuration with the `home-operations/sonarr` image: `SONARR__POSTGRES__*` from `sonarr-pguser-secret` plus `SONARR__LOG__DBENABLED: "False"` so logs stay on disk/Loki.
- Shared Servarr API key: only apps that pass the key straight to an env var consume the shared `media/servarr-secret` (`servarr` ExternalSecret, key `API_KEY`); apps that template config files from it (bazarr, bazarr4k, warrden) keep their own ExternalSecret because ESO templates cannot read another Secret.

## Bazarr + Bazarr4K (subtitle grabbers)

English-only profiles writing `.en.srt` sidecars into the farm via their own privileged rclone sidecars. Hard requirements:

0. `bazarr4k` used to pull `ghcr.io/home-operations/bazarr4k`, a repository that upstream **retired** (`NAME_UNKNOWN` on `/tags/list`, 404 by digest as of 2026-11-27) — the pods only kept running from cached containerd layers, so a reschedule onto a fresh node was an `ImagePullBackOff`. It now runs `ghcr.io/home-operations/bazarr` like the HD instance; the 4K split lives in the seeded `config.yaml` (sonarr4k/radarr4k endpoints), never in the image. Do not reintroduce a `bazarr4k` image reference.

1. The rclone sidecar needs **both** the persistence scaffolding AND its container definition — a missing container silently yields an empty `/aio/remote/infinidysk` (hostPath `DirectoryOrCreate`): `system/health` "root directory not accessible" + wanted-search jobs dying on unhashable files.
2. The backend CNP gates ingress per app label — a pod not on the allowlist gets FUSE mounts that serve an empty tree and block every lookup (the `version.txt` sidecar probe hangs), stalling the rollout past the helm-controller 5m timeout → rollback.
3. A rollback AFTER the app already ran DB migrations breaks the older image with alembic `Can't locate revision '<new>'` — always roll forward (`flux reconcile helmrelease --force`).
4. Stale FUSE mounts under `/tmp/rclone-bazarr*-infinidysk` ("transport endpoint is not connected") block the _app_ container's CreateContainer before the sidecar (whose `umount -l` would heal it) can start — clear with a privileged busybox pod mounting hostPath `/tmp` with `mountPropagation: Bidirectional` and `umount -l`.
5. New pods must be added to `util/check_security_invariants.sh`'s `privileged_allowlist` (the FUSE one already covers them).
6. Provider creds: `opensubtitlescom` (username/password from Infisical `/opensubtitles/{USERNAME,PASSWORD}`) is seeded in both `externalsecret.yaml` config seeds; `subf2m` requires a browser-like `user_agent` or it config-errors into a 12h throttle; `titlovi` has no creds and just stays throttled (harmless). Apply live via `POST /api/system/settings` (form keys `settings-<section>-<field>`) + `POST /api/providers?action=reset`.
7. **The default language profile must be stored as the profile _id_, not its name.** Bazarr 1.6.x dropped the Sonarr-side guard, so `serie_default_profile: English` makes every **new** series insert `profileId='English'` and die with `sqlite3.IntegrityError: FOREIGN KEY constraint failed`; the Radarr path kept its guard and silently inserts movies with `profileId=NULL` (never searched). Store `1`. Fixing an existing install: `POST /api/system/settings` with `settings-general-serie_default_profile=1&settings-general-movie_default_profile=1`; assign the profile to every row that missed it (`POST /api/series?seriesid=…&profileid=1`, `POST /api/movies?radarrid=…&profileid=1`, plain repeated params — NO `[]` suffix, bracketed params are silently ignored by flask reqparse and still return 204 — batches of 40); then force the missing-subtitle recompute by re-posting the existing profile JSON as `languages-profiles=…` to `POST /api/system/settings`, otherwise episodes keep `missing_subtitles=NULL` and nothing is ever searched.
8. Wanted searches are `PATCH /api/{series,movies}?action=search-wanted` (global) or per-item `action=search-missing`; `use_embedded_subs: true` means first searches also ffprobe each file through the mount (slow backlog; knowit/mediainfo TypeErrors on exotic remuxes are non-fatal).
9. The global re-index tasks `series_full_scan_subtitles` / `movies_full_scan_subtitles` (daily 04:00, trigger via `POST /api/system/tasks?taskid=…`) must run after any backend/source change so embedded tracks are re-detected.
10. Both Bazarrs need the `symlinks` PVC mounted at `/aio/symlinks` **read-write**: paths in the DB are the farm (`/aio/symlinks/plex_*`), `series_download_subtitles()` opens with `os.path.exists(...)` and raises a bare `OSError` (logged as `Exception raised while running function:` with no message) for every series without it, and the `.srt` belongs beside the farm symlink. Transient `sqlite3.OperationalError: database is locked` during the first big series sync self-heals.

## Jellyfin (`media/jellyfin`)

Runs **official upstream `docker.io/jellyfin/jellyfin:12.4`** with PostgreSQL backend via the pluggable provider architecture (switched from `jpvenson/jellyfin.pgsql` wrapper image on 2026-11-24). Runbook: `docs/jellyfin-v12-upgrade.md`. Durable facts:

1. **Pluggable DB provider**: Upstream Jellyfin 12.0+ core supports `DatabaseType: PLUGIN_PROVIDER` and `CustomProviderOptions` loading `Jellyfin.Plugin.Pgsql.dll` via `Assembly.LoadFrom` in `/config/plugins/PostgreSQL/`. No wrapper image needed.
2. **The `pg_dump` requirement**: On upgrade, `JellyfinMigrationService` calls `_jellyfinDatabaseProvider.MigrationBackupFast()`, which invokes `pg_dump`. Official Jellyfin images lack `postgresql-client`. Provided via `02-pg-tools` initContainer (from `docker.io/library/postgres:18`) copying `pg_dump`, `psql`, `libpq.so*`, and `libreadline.so*` to an `emptyDir` mounted at `/pg-tools`, added to `PATH` and `LD_LIBRARY_PATH`.
3. Two code migrations are PostgreSQL-incompatible and get skipped via pre-inserted `__EFMigrationsHistory` rows: `20260910120000_MigrateRatingLevels` (iterates a deferred `IQueryable` while `ExecuteUpdate`-ing on the same connection — Npgsql rejects it; the `release-12.z` rename `20260915120000_MigrateRatingLevels` has the SAME bug, so every future bump that adds a new RatingLevels copy needs its history row inserted/re-checked) and `20260911120000_StripEmbeddedLinkedChildren` (uses SQLite `json_valid()` in raw SQL). If a boot loops with `Attempt to rollback JellyfinDb` → `PostgreSQL restore from PgsqlBackups/...`, a migration failed and the provider restored its own pre-migration dump — skip the routine; the restored DB is not lost data.
4. Migration passes can take 20–45 min (path-based cleanup stats every item over the mount), so the startup probe needs a huge budget while on a new major (`failureThreshold: 600`; revert after the post-upgrade scans). Probe kills keep committed removal batches; failure→restore cycles discard them.
5. Jellyfin 12 serves a styled 503 startup page (`server: Kestrel`) on web routes while `/System/Info/Public` already answers 200 — don't debug the gateway when the server is just mid-startup.
6. 12.1 rejects `<EncoderPreset xsi:nil="true" />` in `encoding.xml` (XML parse error per boot); set a concrete value (`veryfast`).
7. Library locations are the farm (`/aio/symlinks/{plex_hd,plex_4k,other}`); only the `rclone-infinidysk` sidecar is active.

## Silo (`media/silo`)

Silo media server (`ghcr.io/silo-server/silo-server`, Go + Postgres + Redis, pre-1.0), wired next to jellyfin/plex: `components/cnpg` (shared `postgres18`, DB/role `silo`), `components/dragonfly` (`REDIS_URL=redis://silo-dragonfly.media.svc.cluster.local:6379`; optional in `integrated` mode, required once a transcode/proxy node is added) and `components/kopiur` for `/var/lib/silo`. Facts that bite:

1. Migrations open with `CREATE EXTENSION IF NOT EXISTS vector` and **pgvector is not a trusted extension**, so the app's own role gets `permission denied to create extension "vector"`. `postgres-init` only runs `/initdb/<dbname>.sql` as the CNPG superuser **when it creates the database** (that's what the `silo-initdb` ConfigMap is for) — if the DB is ever created by hand, run the statement before Silo starts. `pg_trgm`/`citext` are trusted and need no help.
2. `POSTGRES_TUNE` must stay `off`: Silo applies pgtune through `ALTER SYSTEM`, which a shared-cluster app role cannot do.
3. Ports are fixed in-container (`PORT` 8080 web/native API, `JF_PORT` 8096 Jellyfin/Emby compat, 13378 Audiobookshelf beta, not exposed); the compat listener gets its own hostname (`silo-jf.480p.com`) because JF ecosystem clients take a per-service address. Probes: `/api/v1/health` (no dependency checks) and `/api/v1/ready` (gates on Postgres only) — both anonymous.
4. It runs as 1000:1000 but **without** `readOnlyRootFilesystem`: the runtime Jellyfin Web installer shells out to `npm ci && npm run build:production`, which needs a writable `HOME` (`/tmp`).
5. Like every InfiniDysk consumer it needs its label in `media/infinidysk/app/ciliumnetworkpolicy.yaml` and both `util/check_security_invariants.sh` allowlists in the same commit.
6. It is a Go binary, so **the runtime ignores the cgroup memory limit** unless `GOMEMLIMIT` is set: the heap grows until the cap and the kernel kills the container mid-scan (OOMKilled at 3.92GiB of a 4Gi limit). Silo reads the detected limit only to size its image-cache worker pool. Keep `GOMEMLIMIT` ~2GiB under the limit — plugin subprocesses (`silo.tvdb`, `silo.tmdb`, `silo.auth.oidc`), transient `ffprobe` per episode and page cache all share the cgroup but not the Go heap.
7. Its OIDC provider lives in `blueprints/silo-oidc.yaml` — see `docs/agents/authentik.md` for the OAuth2 blueprint traps.

## Streamystats (`media/streamystats`)

Watch statistics for Jellyfin (`ghcr.io/fredrikburmester/streamystats-nextjs` +
`-job-server`, both pinned by digest). It reads Jellyfin's REST API only — **no Playback Reporting plugin**. Two containers in one pod: `app` (Next.js UI + BFF, 3000) and `job-server` (session poller + sync jobs, 3005, reached over localhost — no second Service). `components/cnpg` gives it `streamystats` on `postgres18`; there is **no PVC**, the DB is the whole state and rides the cluster's CNPG backups.

1. The first Drizzle migration runs `CREATE EXTENSION IF NOT EXISTS vector`, and pgvector is not trusted — same trap as Silo. `streamystats-initdb` (mounted at `/initdb` on the `postgres-init` initContainer) creates `vector` + `pg_trgm` as the CNPG superuser at DB creation. If the DB is ever created by hand, run that SQL before the job-server starts or it exits during migrations.
2. **Server provisioning cannot go through `POST /api/servers`.** That route validates the key with Jellyfin `/Users/Me`, which answers **400** on Jellyfin 12 for a server API key (the key has no user context), so the setup wizard refuses it. The unvalidated path is the job-server: `kubectl -n media port-forward deploy/streamystats 13006:3005` then `POST /api/jobs/create-server` with `name`, `url` (`https://jellyfin.480p.com`, used for browser links), `internalUrl` (`http://jellyfin.media.svc.cluster.local:8096`, used for every server-side call/session poll) and the admin API key (`/jellyfin/API_KEY`). It validates against `/System/Info`, inserts the row and queues the full sync. Logins then happen with the _users'_ Jellyfin credentials (server action → `/Users/AuthenticateByName` over the internal URL, so no CORS/DNS dependency on the browser side).
3. **Historical watch time needs a separate backfill**: `sessions` only fills from live playback (the poller tracks `/Sessions` every 5 s) plus `infer-watchtime-from-userdata`, which turns each item's `Played`/`LastPlayedDate` into an `is_inferred` session at 100 % runtime. Trigger it after the first sync: `POST /api/jobs/infer-watchtime/trigger` with `{"serverId":1,"triggeredBy":"<name>","isAdmin":true}` — one call took ~2 min for 4 users and produced 126 sessions / 96 h.
4. Full sync on this library (~7.3k items across the 5 libraries incl. 4k trees) takes **~2.5 min** and logs per-library pages at `[items-sync]`; `sync_status`/`sync_progress` on the `servers` row are the cheap progress check (`servers` columns are snake_case, not the camelCase DTO fields).
5. **A server created after boot has no recurring schedules until the job-server restarts.** The scheduler builds pg-boss schedules from the `servers` table only at startup (`[scheduler] syncing schedules for N servers` → one `scheduled job=…` line per job), and `create-server` does not call the per-server schedule sync. `rollout restart deploy/streamystats` after provisioning and confirm the eight `scheduled job=` lines for the server (`activity-sync`/`user-sync`/`recent-items-sync` `*/5`, `people`/`geolocation`/`embeddings` `*/15`, `full-sync` `0 2 * * *`, `fingerprint-sync` `0 4 * * *`); without them only the live session poller runs, so new library items and users never sync.
6. Both containers run as 1000:1000 with `readOnlyRootFilesystem`; the only writable paths are the two emptyDirs (`/tmp` and `/app/apps/nextjs-app/.next/cache`). The job-server's startup probe carries a 10-minute budget because it runs `./migrate-bin && exec ./server`.
7. Image bumps are one-way: migrations are not reversible, so a rollback means restoring the postgres18 backup, not pinning the old tag.
8. No Authentik `SecurityPolicy` — the app brings its own login (any Jellyfin user can sign in; admins get the full view). Revisit if the per-user stats ever need to be hidden from non-admins.

## Messer Swipe / Swiparr (`media/swiparr`)

Swipe-to-match "what should we watch" UI for the household
(`ghcr.io/jakobbjelver/messer-swipe`, Next.js 16 standalone, digest-pinned). Users sign in with
their **Jellyfin** account — the app has no user store of its own — and matches can be written back
to the Jellyfin favorites/watchlist.

1. State is a single SQLite file, `/app/data/swiparr.db`, on the `swiparr` claim
   (kopiur `SnapshotPolicy`/`SnapshotSchedule`, 6-hourly). There is **no secret in Infisical**:
   `AUTH_SECRET` (session-cookie signing) is generated on first boot and stored _in that DB_, so a
   kopiur restore brings sessions back with the data. Losing the volume only costs the secret.
2. `ALLOW_PRIVATE_PROVIDER_URLS=true` is required even though `PROVIDER_LOCK` stays on. That guard
   is documented as a BYOP-only switch, but library queries go to
   `http://jellyfin.media.svc.cluster.local:8096` — an RFC1918 address — so leaving it off makes the
   provider look unreachable. `JELLYFIN_PUBLIC_URL` (`https://jellyfin.480p.com`) is what the browser
   gets for deep links/images.
3. No `ADMIN_USERNAME` is set on purpose: upstream makes the **first user of the provider that logs
   in** the admin. Adding the variable would put a personal username in a public repo, so the first
   real login claims the role instead.
4. First boot runs `node src/db/migrate.js` before the server listens (startup probe budget 30 × 10 s).
   The entrypoint only repairs volume ownership when it runs as root; here it does not, so the claim
   relies on `fsGroup: 1000` for the `swiparr.db` write. The image's own user is 1001 — the pod's
   1000 works because everything shipped in the image is world-readable.
5. `readOnlyRootFilesystem` with emptyDirs at `/tmp` and `/app/.next/cache` (Next image optimizer).
   No Authentik `SecurityPolicy`: the app's login _is_ the Jellyfin login, same reasoning as
   Streamystats. Route is auto-probed by the gatus sidecar; `/` answers 307 → `/login`, which gatus
   follows.

## WatchSync (HD↔4K watch-state mirroring)

`WatchSync` keeps watched state, resume position, play count and last-played date in sync between the HD and
4K copies of a title, matched by identity (TMDB/IMDb, series TVDB/IMDb + season/episode), never by path.
Runs **official upstream 2.0.1** (`Atilil/watchsync`) directly (the custom `herobrauni/watchsync` fork was retired
when Jellyfin upgraded to 12.4).

1. **Upstream compatibility**: Upstream `Atilil/watchsync` 2.0.1 compiles against `Jellyfin.Controller 12.4`.
   With Jellyfin on 12.4, official binaries load cleanly without assembly version mismatch.
2. **Plugin repository** (`POST /Repositories` / `/config/config/system.xml`, server-side state):
   `Jellyfin Stable` + `Atilili Plugins` (`https://raw.githubusercontent.com/Atilil/jellyfin-plugins/main/manifest.json`).
   The old `herobrauni (WatchSync 12.1)` repo is retired.
3. **Same-version swaps: copy files, don't fight the installer.** After replacing the asset the installer still
   tracks the old checksum; unpacking the zip into `/config/plugins/WatchSync_<ver>/` (DLL + JSON `meta.json` +
   png) and restarting is deterministic. The startup scan reconciles the folders.
4. Verified on 12.4 (2.0.1.0): full sync `Completed` over paired items, toggling a copy's played state propagates
   to the twin in the other library in both directions, and the 2.0.x code scrobbles real playback only.
5. **Stale-read trap**: right after a sync writes the twin, `/Users/{id}/Items/{itemId}` can still answer the old
   `UserData`. Read `/Users/{id}/Items?Ids=<a>,<b>&Fields=UserData` (or the DB).
6. Native alternative, tested and rejected: `POST /Videos/MergeVersions?ids=a,b` links two items as versions
   (shared `PresentationUniqueKey` = one card, watched flag propagates, survives rescans) but needs one merge
   call per pair (~1891) and a re-run after every library change.

## jellyfin-staging (upgrade rehearsal)

A second Jellyfin in `media` on its **own** config volume (`jellyfin-staging`, 25Gi ceph-block) and its **own**
database (`jellyfin_staging`, role `jellyfin_staging`, secrets in Infisical
`/cloudnative-pg/jellyfin-staging_postgres_{username,password}`), same image digest as prod. It exists to run
the _next_ image (12.2/12.3/12.4 — whatever the PG fork ships) against a copy of the real data before prod
moves. Access is `kubectl port-forward svc/jellyfin-staging 8096` only: no route, no DNS, no Authentik.

**Status: torn down 2026-11-24** after the 12.4 cutover (the Kustomization is commented out in
`media/kustomization.yaml`; the manifests and the Infisical keys stay). To bring it back: uncomment the line,
let Flux apply it — `postgres-init` creates database and role — then run the refresh below to fill it with prod
data. Rehearse the next bump (12.5 plus a new `Jellyfin.Plugin.Pgsql` build) here before touching prod.

1. **Deliberately not a second prod**: no media mounts, no rclone sidecar, no `symlinks` claim, no kopiur
   snapshots. Nothing can be played, so nothing can be scanned, transcoded or scrobbled to Trakt — the copy
   carries prod's plugin config including the Trakt token, which is only harmless because there is no media.
2. **Refresh = three commands** (DB first, config second, restart last):
    ```sh
    POD=$(kubectl -n dbms get pods -l cnpg.io/cluster=postgres18,cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
    kubectl -n dbms exec $POD -c postgres -- psql -U postgres -q \
      -c "select pg_terminate_backend(pid) from pg_stat_activity where datname='jellyfin_staging';" \
      -c "drop database if exists jellyfin_staging;" -c "create database jellyfin_staging owner jellyfin_staging;"
    kubectl -n dbms exec -i $POD -c postgres -- sh -c 'pg_dump -U postgres jellyfin | psql -U postgres -q -d jellyfin_staging'
    kubectl -n media exec deploy/jellyfin -c app -- tar cf - -C /config --exclude=./metadata --exclude=./log . \
      | kubectl -n media exec -i deploy/jellyfin-staging -c app -- sh -c 'rm -rf /config/*; tar xf - -C /config --no-same-owner'
    kubectl -n media rollout restart deploy/jellyfin-staging
    ```
    234 MB DB restores in ~7 s; the config copy is only ~310 MB because `metadata/` is 11G of 11.3G and is
    re-fetchable (Jellyfin rebuilds images on demand). `log/` is excluded as well.
3. **Two tar traps.** Extraction as uid 1000 into `/config` ends with `tar: .: Cannot change mode to rwxr-sr-x`
   / `Cannot utime` (the volume root is root-owned, setgid) and **exit code 2** — the payload is complete, but
   `set -e` pipelines abort. `--no-overwrite-dir` does not help; either ignore the exit code or extract into
   `/config/.incoming` and move afterwards.
4. **Restore ownership explicitly.** `pg_dump | psql` runs as `postgres`, and Jellyfin's EF migrations later
   `ALTER` tables, so the app role must own them. `REASSIGN OWNED BY postgres` fails
   (_objects required by the database system_ — extension objects); loop instead:
    ```sql
    DO $$ DECLARE r record; BEGIN
      FOR r IN SELECT tablename FROM pg_tables WHERE schemaname='public' LOOP
        EXECUTE format('ALTER TABLE public.%I OWNER TO jellyfin_staging', r.tablename); END LOOP;
      FOR r IN SELECT sequencename FROM pg_sequences WHERE schemaname='public' LOOP
        EXECUTE format('ALTER SEQUENCE public.%I OWNER TO jellyfin_staging', r.sequencename); END LOOP;
    END $$;
    ```
5. **Same ServerId and API keys as prod** (it is a copy of `config.xml`) — fine while it stays unexposed, and
   it means prod's API key authenticates against staging, which is handy for scripted verification.
6. **Cost** (measured 2026-11-24): 305 MB on the config PVC (thin, ceph-block 3× replication), 154 MB database,
   `145Mi` RSS and `2m` CPU idle versus `567Mi` for prod (no rclone sidecar, no metadata cache). No backups, no
   route. Deleting the Kustomization from `media/kustomization.yaml` removes all of it.
7. **Verification after a refresh**: `/System/Info` → `jelly 12.1.0`, `/Users` → 5 users, `/Plugins` → the same
   10 plugins Active (incl. `PostgreSQL Database` and our `WatchSync 2.1.0.0`), and
   `BaseItems`/`Users`/`UserData` counts equal to prod (27,865 / 5 / 5,805 on 2026-11-24).

## Seerr (`media/seerr`)

Requests UI at `https://requests.480p.com` (`ghcr.io/seerr-team/seerr`; CNPG database `seerr` on `postgres18`; config on the kopiur-backed `seerr` PVC, **not in Git**).

- **Media server: Jellyfin** (switched from Plex on 2026-12-27). `main.mediaServerType: 2` (enum: Plex=1, Jellyfin=2, Emby=3, Not configured=4). Server-side URL is `http://jellyfin.media.svc.cluster.local:8096`, `externalHostname` (browser deep links/login) is `https://jellyfin.480p.com`, API key is Infisical `/jellyfin/API_KEY` (same value as `media/infinidysk-sync-helper-secret` `JELLYFIN_TOKEN`); server id `b490a9533c854dcdb27c5fcee0d12b5e` (`jelly`).
- Enabled libraries are the four `CollectionFolder` movie/tv libraries: Movies, Movies4k, Shows, Shows4k. `Other` is excluded as `homevideos` and `Playlists` is a `ManualPlaylistsFolder`, not `CollectionFolder`; `POST /api/v1/settings/jellyfin/library/sync` returns new libraries **disabled**, so enable each with `PUT /api/v1/settings/jellyfin/library/:id`.
- Primary admin `user.id=1` is linked to Jellyfin admin `brauni`; the Jellyfin scanner and availability sync read its `jellyfinUserId`/`jellyfinDeviceId`. Legacy Plex user rows remain but are unlinked — users sign in with Jellyfin (auto-provisioned with `defaultPermissions` while `newPlexLogin: true`) or link under profile settings.
- Switching media server needs a Seerr pod restart: `startJobs()` only runs at boot, so without it the Plex jobs stay registered and no `jellyfin-*-scan` job is scheduled. A full scan via `POST /api/v1/settings/jellyfin/sync` `{"start":true}` takes ~4 minutes over the four libraries.
- API-key requests (household MCP, scripts) run as user 1; `X-API-User` overrides the acting user. Plex login is automatically rejected once `mediaServerType` is not Plex.
- **Jellyfin `MetadataConfiguration.UseFileCreationTimeForDateAdded` must stay `false`** (`POST /System/Configuration/metadata` `{"UseFileCreationTimeForDateAdded":false}`). With `true` (the default), new movies/episodes indexed from the rclone symlink farm get `DateCreated=2000-01-01T00:00:00Z`; `/Items/Latest` then sorts them behind old items and Seerr's 5-minute Recently Added Scan never sees newly imported titles, so requests stay at `processing` until the daily full scan. Existing items are not rewritten — the 2026-12-27 `Don`/`Don 2` requests were fixed individually in `BaseItems.DateCreated`.

## Plex

- The plex HTTPRoute uses named rules with `X-Plex-Http-Pipeline: infinite` set on **every** rule plus two route-level BackendTrafficPolicies — see `docs/agents/networking.md` for the Envoy-side details.
- **Pending:** nothing re-asserts `autoEmptyTrash: 0` on the Plex server any more (the retired backend's `plex_settings_policy: guard` did), so when Plex's libraries move fully to the InfiniDysk farm, verify "Empty trash automatically after every scan" is off by hand.

## Retired backends (zurg/altmount)

- The zurg/altmount apps and their helpers were removed from the repo on 2026-10-23 (the migration that replaced them: `docs/infinidysk-migration.md`). Their operational notes were deliberately not kept — git history has them if ever needed.
