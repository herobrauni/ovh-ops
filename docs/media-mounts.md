# Media mounts: should we pilot CSI?

**Proposal, not a rollout.** Keep the current sidecars. If a maintained driver meets the criteria below, test one isolated read-only claim before deciding whether to migrate. Do not start with the backend itself.

## What must keep working

The [media guide](agents/media.md) describes the current mount lifecycle. The relevant unit is a consumer, not a node: restarting one mount should not interrupt other consumers. Keep the application path `/aio/remote/infinidysk`, UID/GID mapping, `--links` semantics and the separate `symlinks` claim. Existing absolute links must still resolve. The host-side path is not part of this contract.

| Consumer profile | VFS cache | Enabled consumers                                              |
| ---------------- | --------- | -------------------------------------------------------------- |
| Writable         | Full      | Bazarr, Radarr and Sonarr (both variants of each), media-debug |
| Read-only        | Full      | Jellyfin, Silo, InfiniDysk (self-mount)                        |
| Read-only        | Off       | Shelfmark, infinidysk-sync-helper                              |

Plex is parked: its [resource list](../kubernetes/apps/media/plex/app/kustomization.yaml) omits the HelmRelease. Keep the rehearsal and parked workloads out of a pilot. Recheck the rendered Deployments before sizing it.

**The self-mount is a separate decision.** [InfiniDysk](../kubernetes/apps/media/infinidysk/app/helmrelease.yaml) mounts its own WebDAV listener over loopback. A node plugin's loopback isn't the application pod's. A CSI publish step that needs a ready backend before starting that same backend creates a cold-start cycle. Keep this mount local until link checking no longer depends on it or a cold-start test proves an independent solution. Do not run link cleanup against an unavailable mount.

## Options

- **Keep per-pod sidecars:** known lifecycle and isolation. Sharing the YAML would reduce maintenance but would not change the mount or recovery model.
- **One DaemonSet mount per node:** reject for now. It couples consumers on the node, mixes cache and access requirements, and still needs a host path in each consuming pod. [Kubernetes mount propagation](https://kubernetes.io/docs/concepts/storage/volumes/#mount-propagation) and [Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/) explain why this does not meet the application isolation goal.
- **CSI with separate claims:** preferred experiment, not yet a replacement. A node plugin still runs on the host. A PVC alone does not guarantee independent processes, cache separation, readiness or read-only enforcement. A plugin restart may affect several consumers on a node.

## Driver selection and acceptance tests

[Wunder's CSI rclone driver](https://github.com/wunderio/csi-rclone/tree/97b418fd901c817aaa15efeb3aaa46ae767f5a03) is a reference implementation, not a selection. Its [node publish code](https://github.com/wunderio/csi-rclone/blob/97b418fd901c817aaa15efeb3aaa46ae767f5a03/pkg/rclone/nodeserver.go#L105-L119) reads a default Secret and merges volume attributes. Its [example node plugin](https://github.com/wunderio/csi-rclone/blob/97b418fd901c817aaa15efeb3aaa46ae767f5a03/deploy/kubernetes/1.20/csi-nodeplugin-rclone.yaml) uses host networking. Do not apply those examples as-is.

1. **Before installation:** require a maintained release, reproducible image pins, Talos support, scoped Secret references, credential rotation and a documented cache lifecycle. Reject plaintext credentials in PV attributes or a manual credential conversion step. Verify the plugin's actual traffic identity against the [backend policy](../kubernetes/apps/media/infinidysk/app/ciliumnetworkpolicy.yaml); do not broaden access to all nodes.
2. **Canary:** use a disposable remote prefix and a separate, statically bound claim with reclaim policy `Retain`. Mount read-only in a temporary consumer with no host paths. Verify listing, a known symlink target, random reads and a refused write. Check mount health from the consumer, not just the plugin. A missing mount must not look like a healthy empty directory.
3. **Isolation and recovery:** test a second claim with caching off, then a writable fixture with independent cache storage. Verify write, rename, flush and readback after remount. Preserve the full-cache `5G` target and `6Gi` storage budget per mount. Measure startup time, memory, node disk use and read latency against sidecars. In a test environment, recycle the consumer and plugin, interrupt the backend and reschedule across nodes. Require recovery without manual cleanup or lost writes; record effects on the other claim.
4. **Decision:** stop if any test fails or the shared failure domain is unacceptable. Otherwise propose one read-only consumer in its own PR, then evaluate writers separately. Keep the backend exception explicit. Revisit namespace policy only after every remaining and parked workload has been checked.

**Rollback:** stop writes, wait for the cache to flush, and verify remote contents before reverting a consumer to its original sidecar. Never run two writers against the same cache. Keep the claim and remote data until readback and readiness pass. Remove the test plugin only after its last volume is unpublished.
