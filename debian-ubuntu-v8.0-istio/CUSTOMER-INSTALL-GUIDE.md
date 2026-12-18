# Capacity Air-Gapped Installation — Registry-Server Topology (Debian 12 / Ubuntu 24.04, v8.0 + Istio)

This guide covers installing **Capacity Private Cloud 8.0** on **Debian 12
(bookworm) or Ubuntu 24.04 LTS** when your staging server has **no internet access** but
runs a **Docker registry** and accepts file transfers. Three machines are
involved:

| Role | Description | Requirements |
|---|---|---|
| **Server A — download host** | Internet-connected machine that stages all assets and builds the transfer bundle. Operated by your Capacity contact or by you. | Debian 12 or Ubuntu 24.04 (same distro as Servers B and C), internet access, ~150 GB free disk |
| **Server B — registry server** | Your staging server. No internet. Runs a Docker registry (port 5000 by default) and accepts file copies. | Debian 12 or Ubuntu 24.04, Docker registry (or install the bundled one — Part 2 step 2), ~120 GB free disk, SSH/rsync access to Server C |
| **Server C — air-gapped server** | The platform host. No internet. Can reach Server B over the LAN. | Debian 12 or Ubuntu 24.04, 8+ CPU cores, 16+ GB RAM, 250+ GB disk |

The 8.0 platform runs on Kubernetes 1.35 with the **Istio** service mesh and the
**Istio Gateway** (Kubernetes Gateway API) for ingress. This replaces the
Linkerd + ingress-nginx stack of the 7.1 installer.

```
[Server A: internet] --01 + 01b--> transfer bundle (single .tar + checksum)
        |  file transfer (managed transfer, USB, ...)
        v
[Server B: registry] --02b--> all images pushed into your registry
        |  rsync over LAN
        v
[Server C: air-gapped] --00, 03, 04--> platform installed
```

**Match the distro.** The bundle contains `.deb` packages downloaded on
Server A for Server A's own distro. Servers A and C must run the **same distro
and release** (both Debian 12, or both Ubuntu 24.04). Check with
`cat /etc/os-release`.

**Debian 12 only — manual prerequisites.** A minimal Debian install lacks
`sudo`, `openssh-server` and `rsync`, and the scripts need them before they can
run. Install them as root on every server before starting:
`apt-get update && apt-get install -y sudo openssh-server rsync`, then
`usermod -aG sudo <user>` and log out and back in. On Server C (no internet)
install them from the Debian installation media.

**Base directory.** All scripts default to `/lumenvox`. Use the same path on
every server. It lives outside `/home` because the assets and bundle together
need well over 100 GB — check free space with `df -h /` first.

---

## Part 1 — Server A: download and build the bundle (internet required)

> Your user needs `sudo` rights (member of the `sudo` group). As root:
> `usermod -aG sudo <user>`, then log out and back in.

1. Confirm the versions (`LV_VERSION`, `K8S_PATCH_VERSION`, `ISTIO_VERSION`) in
   the CONFIG section at the top of `01_online_download.sh`. The base directory defaults to
   `/lumenvox` and can be overridden via the environment — no need to edit
   the script.

2. Run the downloads (long — roughly 70 GB total). Server A does not need
   `00_system_prereqs.sh`; that script is for Server C.

   ```bash
   ./01_online_download.sh
   ```

   `01` installs Docker from Docker's apt repository, adds the Kubernetes
   apt repository, and stages everything (including `istioctl`, the Istio
   images and the Gateway API CRDs) under the base directory (creating
   it with `sudo` if needed). It ends with an asset inventory and refuses to
   report success if anything is missing — re-run it after fixing any errors
   (already-downloaded files are skipped).

   If it stops with a Docker permission error right after installing Docker,
   log out and back in (so the `docker` group applies) and re-run.

3. Edit `<base-dir>/values.yaml`. **This step is mandatory** — it ships with
   `<placeholder>` values and script 04 refuses to run until they are replaced.
   The image repository, the `:8.0` tag and the Istio settings are already
   filled in; under `global:` set:

   ```yaml
   global:
     licensing:
       clusterGuid: "<provided by LumenVox licensing>"
     hostnameSuffix: ".yourdomain.com"        # note the leading dot
     rabbitmq:
       connection:
         url: "<Server C IP>"
     redis:
       connection:
         url: "<Server C IP>"
     mongodb:
       connection:
         url: "<Server C IP>"
     postgresql:
       connection:
         url: "<Server C IP>"
   ```

   Leave these as they are:

   ```yaml
   global:
     serviceMesh:
       type: istio
     lumenvox:
       ingress:
         className: istio
       gateway:
         namespace: istio-ingress
     image:
       repository: "my-docker-registry.com:5000"
       pullPolicy: IfNotPresent
       tag: ":8.0"
   ```

   `my-docker-registry.com` is a hostname alias — the install scripts map it to
   Server B's IP in `/etc/hosts` automatically. Do not replace it with a real
   IP. The external services (Mongo, Postgres, RabbitMQ, Redis) run on Server C
   itself, hence its IP for the connection URLs. Set languages/voices as needed.

4. Build the bundle:

   ```bash
   ./01b_prepare_transfer_bundle.sh
   ```

   This validates every container image tarball (repairing any that Docker
   saved incompletely), verifies the model files are present, and produces
   `lumenvox-transfer-bundle-8.0.tar` plus a `.sha256` checksum (default location:
   `/`, next to `/lumenvox`). Deliver **both files** to Server B.

---

## Part 2 — Server B: push images into your registry (no internet)

1. Create the base directory, then verify and extract the bundle:

   ```bash
   sudo mkdir -p /lumenvox && sudo chown "$USER": /lumenvox
   sha256sum -c lumenvox-transfer-bundle-8.0.tar.sha256
   tar xf lumenvox-transfer-bundle-8.0.tar -C /
   ```

2. **Only if Server B does not already run a Docker registry:** install one
   from the bundle:

   ```bash
   /lumenvox/scripts/02a_install_registry.sh
   ```

   Prompts: base dir (`/lumenvox`), registry port (`5000`), and where to store
   the registry's images (`/var/lib/registry`; allow at least the size of
   the bundle's `lv_images-offline/` folder). The script
   installs Docker from the bundled packages, starts the registry so it
   restarts automatically on boot, opens the port in UFW (if UFW is active), and checks
   the registry answers. Skip this step if you already have a registry —
   the script also exits harmlessly if it finds one on the chosen port.

3. Push all images into your registry:

   ```bash
   /lumenvox/scripts/02b_push_existing_registry.sh
   ```

   Prompts: base dir (`/lumenvox`), registry host (`localhost` if the registry
   runs on this machine), port, TLS yes/no, optional credentials. Requires no
   internet and no Docker — it installs the `crane` tool from the bundle and
   pushes every image tarball directly. It finishes by printing the registry
   catalog (~45 repositories, including `pilot` and `proxyv2` for Istio) and flags any extra steps your setup needs
   (non-5000 port, TLS).

4. Sync the assets to Server C. First create the destination on Server C:

   ```bash
   # on Server C
   sudo mkdir -p /lumenvox && sudo chown "$USER": /lumenvox
   ```

   Then from Server B:

   ```bash
   rsync -avzP /lumenvox/ <user>@<server-c-ip>:/lumenvox/
   ```

   `rsync` must be installed on **both** servers. If it is missing on Server C,
   install it from the distro installation media (the server has no repository
   access), or use `scp -r` instead.

---

## Part 3 — Server C: install the platform (air-gapped)

1. System prerequisites:

   ```bash
   /lumenvox/scripts/00_system_prereqs.sh
   sudo reboot
   ```

   This disables swap, loads kernel modules, applies sysctl settings, and
   disables **UFW** and **AppArmor**. The reboot is recommended so all of these
   take effect cleanly.

2. Infrastructure — Docker, containerd, Kubernetes 1.35, Calico, **Istio**, Helm:

   ```bash
   /lumenvox/scripts/03_offline_install_infra.sh
   ```

   Prompts: base dir, **Server B's IP** as "Online server IP" (that's where the
   registry lives), this server's IP and hostname.

   Packages are installed from the bundled `.deb` files with `dpkg`, so nothing
   tries to reach the internet; packages already present are skipped. The script also handles hosts **without a default
   route** (common on air-gapped machines): it pins the kubelet node IP in
   `/etc/default/kubelet` and adds the two routes Kubernetes and Calico
   need. Istio is installed from the registry (it pulls `pilot` and `proxyv2`
   from Server B, so run 02b first). It is safe to re-run after a failure —
   completed steps are skipped.

3. Platform:

   ```bash
   /lumenvox/scripts/04_offline_install_platform.sh
   ```

   Prompts: base dir, hostname suffix (must match `values.yaml`, without the
   leading dot — e.g. `yourdomain.com` for `.yourdomain.com`), database
   passwords. It starts the external services, installs the LumenVox chart
   (which creates the Istio Gateway and routes), loads the model files, and
   exposes the gateway on this server's IP on port 443. Also safe to re-run.
   It stops immediately if Istio is missing or
   `values.yaml` still contains placeholders (see Troubleshooting).

4. Verify:

   ```bash
   kubectl get po -n lumenvox         # all pods Running, READY 2/2 (app + Istio sidecar)
   kubectl get po -n istio-system     # istiod and istio-ingressgateway Running
   kubectl get gateway,svc -n istio-ingress   # gateway Programmed; Service has EXTERNAL-IP = Server C's IP
   docker ps                          # mongo, postgres, rabbitmq, redis containers up
   ```

5. Client access — no DNS records exist for the platform endpoints, so every
   client machine needs hosts-file entries mapping the service hostnames to
   Server C's IP. Script 04 prints a ready-to-paste block at the end of its run.
   Then open `https://management-api.<suffix>` first, followed by
   `https://admin-portal.<suffix>`.

---

## Environment notes for air-gapped servers

- **UFW / AppArmor:** the platform requires UFW and AppArmor disabled — script
  00 does both. If your security policy requires them, contact Capacity support
  before installing.
- **IPv6:** if your LAN sends IPv6 router advertisements, the "air-gapped"
  server silently acquires an IPv6 address and possibly a route out. Disable
  IPv6 on the interface to keep the air gap honest — it also prevents
  Kubernetes from picking an IPv6 node address:
  set `net.ipv6.conf.<iface>.disable_ipv6 = 1` in `/etc/sysctl.d/` and run `sudo sysctl --system`
- **DNS:** `/etc/resolv.conf` should point at your internal DNS server.
  External lookups failing is normal and harmless.
- **No default route:** fully supported — script 03 detects and compensates
  automatically.
- **cgroup v2:** Kubernetes 1.35 requires it. Debian 12 and Ubuntu 24.04 use it by default; scripts
  00 and 03 stop with instructions if it has been switched off.

## Upgrading to a newer release (for example 8.0 → 8.1)

Every image is pushed under its own version tag (`asr:8.0`, `asr:8.1`, …), so a
new release can be loaded next to the installed one and the old tags stay
available for a rollback. The platform is then upgraded in place with
`06_offline_upgrade.sh`.

1. **Server A:** build the new bundle as in Part 1 (Capacity does this and sends
   you the bundle and checksum).
2. **Server B (registry) and Server C (platform):** remove the old staged
   content, then extract the new bundle — on a single VM do this once:

   ```bash
   sha256sum -c <new-bundle>.tar.sha256
   sudo rm -rf /lumenvox/lv_images-offline /lumenvox/lv_models-offline /lumenvox/helm-offline /lumenvox/istio-offline
   tar xf <new-bundle>.tar -C /
   ```

   Do **not** use `-C /lumenvox`. The bundle's `values.yaml` is the generic one and
   replaces yours — that is fine, the upgrade does not use it (step 4).
3. **Server B:** push the new images (old ones stay in the registry):

   ```bash
   /lumenvox/scripts/02b_push_existing_registry.sh
   ```

   Then sync to Server C as in Part 2 step 4 (skip on a single VM).
4. **Server C:** as the user that installed the platform:

   ```bash
   /lumenvox/scripts/06_offline_upgrade.sh
   ```

   The script saves the values the running release uses (your `clusterGuid`, IPs,
   languages, voices) to `~/lumenvox-values-before-upgrade-<time>.yaml` and upgrades
   with those, changing only the image tag. Before touching anything it renders the
   new chart and checks that every image it needs is in the registry. It then copies
   the new model files, runs `helm upgrade`, restores the Istio injection label,
   restarts the deployments, bumps the MRCP-API version, and checks the gateway.
   If the new release needs a new required setting, the render check says so and
   stops with nothing changed.

   * **External services** (mongo, postgres, rabbitmq, redis) are not part of the
     Helm release. If the new bundle uses different tags, the script lists them
     and asks before applying. A PostgreSQL *major* version change cannot be
     applied in place — dump and restore the data instead.
   * **Istio** is not upgraded by this script.
5. **Roll back** if needed (the revision is printed in step 2 of the script):

   ```bash
   helm rollback lumenvox <previous-revision> -n lumenvox
   kubectl rollout restart deployment -n lumenvox
   ```

   The databases are not rolled back; read the release notes for schema changes
   before going back.

---

## Uninstalling

`scripts/05_offline_uninstall.sh` (run on Server C) removes the
installation at two levels: `platform` undoes script 04 only — the Kubernetes
cluster keeps running and script 04 can be re-run directly; `full` also undoes
script 03 (destroys the cluster, removes Kubernetes/Istio/Helm, and
optionally Docker). Staged assets in the base directory are never touched, so
reinstalling never requires a new transfer. The script prompts for every
destructive choice and requires a typed `YES` before acting. The settings from
script 00 (UFW and AppArmor disabled) are left in place.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `mkdir: cannot create directory '/lumenvox': Permission denied` | Create it first: `sudo mkdir -p /lumenvox && sudo chown "$USER": /lumenvox`. |
| Script 03: `dpkg` reports a missing dependency (e.g. `iptables`) on Debian | The prerequisite packages were not staged. Re-run `01_online_download.sh` on a Debian Server A (it adds them to `deb-deps-offline/`), then rebuild and re-deliver the bundle — or copy just `deb-deps-offline/` across. |
| Script 03: no `docker-ce` `.deb` matching this distro | Server A runs a different distro than Server C. Re-stage on a Server A with the same distro and release. |
| Every pod `ImagePullBackOff`, events show `docker.io/...` | `values.yaml` image block not set — see Part 1 step 3. Fix it, then `helm uninstall lumenvox -n lumenvox` and re-run script 04. |
| `crane push`: `file blobs/sha256/... not found in tar` | Incomplete image tarball. Re-run `01b` on Server A (it validates and repairs), re-deliver the affected `.tar` files, re-run `02b` (safe to repeat). |
| Script 04 step 10: `lv_models-offline not found` | Model files missing from the sync — confirm the directory exists on Server B and re-run the rsync, then re-run script 04. |
| Pods `Pending`, node `NotReady`, calico/coredns crash-looping | Check UFW is inactive (`sudo ufw status`); on hosts with no default route, re-run script 03 (step 5b adds the needed routes). |
| `ImagePullBackOff` with registry hostname in the error | From Server C: `curl http://my-docker-registry.com:5000/v2/_catalog` — check `/etc/hosts` maps the alias to Server B's IP and the registry is running. |
| Registry not on port 5000 / uses TLS | 02b prints the extra steps. Also change `REGISTRY_PORT` in the CONFIG section of scripts 03 and 04. |
| Script 03: `does not have pilot:1.32.1` | The Istio images are not in the registry yet — run `02b_push_existing_registry.sh` on Server B, then re-run 03. |
| Script 04: `values.yaml still contains <placeholder> values` | Replace `clusterGuid` and the four service IPs (Part 1 step 3), then re-run. |
| Pods show `1/2` Ready or no sidecar | The `lumenvox` namespace must carry `istio-injection=enabled` (`kubectl get ns lumenvox --show-labels`). Relabel, then `kubectl rollout restart deployment -n lumenvox`. |
| `helm install` hangs on a hook job; `kubectl get po -n lumenvox` shows `ImagePullBackOff` for `kubectl` | The registry lacks `kubectl:latest` (bundled from `bitnami/kubectl`). Re-run 02b, then `helm uninstall lumenvox -n lumenvox` and re-run 04. |
| Portals unreachable on 443 | `kubectl get svc -n istio-ingress` must show Server C's IP under EXTERNAL-IP. If empty: `kubectl patch svc <name> -n istio-ingress -p '{"spec":{"externalIPs":["<server-c-ip>"]}}'`. Check the hosts-file entries on the client too. |
| Script 06: `MISSING <image>:<tag>` | The new images are not in the registry. Run `02b_push_existing_registry.sh` for the new bundle on the registry server, then re-run 06. Nothing was changed. |
| Script 06: `the new chart does not render with your current values` | The new release needs a value your saved values lack. Nothing was changed — see the release notes, edit the saved values file it names, and re-run. |
| Script fails partway | All install scripts are re-runnable — fix the reported problem and run the same script again. (For a failed 06, check `helm history lumenvox -n lumenvox` first.) |
