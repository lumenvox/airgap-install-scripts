# Capacity Private Cloud 8.0 — air-gapped install, Debian 12 / Ubuntu 24.04, Istio

Offline installer for **LumenVox / Capacity Private Cloud 8.0** on Debian 12
(bookworm) or Ubuntu 24.04 LTS, using the **Istio** service mesh and the
**Istio Gateway** (Kubernetes Gateway API). It is the Debian / Ubuntu version
of `rhel9-v8.0-istio/`: the same flow, versions and Istio setup, with `.deb`
packages instead of `.rpm`.

Customer procedure: [CUSTOMER-INSTALL-GUIDE.md](CUSTOMER-INSTALL-GUIDE.md).

## Flow

```
[Download host, internet]   01_online_download.sh -> 01b_prepare_transfer_bundle.sh
        |  lumenvox-transfer-bundle-8.0.tar + .sha256
        v
[Registry server, offline]  (02a_install_registry.sh if no registry) -> 02b_push_existing_registry.sh
        |  rsync (skip when registry + platform are one VM)
        v
[Platform server, offline]  00_system_prereqs.sh -> 03_offline_install_infra.sh -> 04_offline_install_platform.sh
```

`05_offline_uninstall.sh` undoes 04 (`platform`) or 04+03 (`full`).
`06_offline_upgrade.sh` upgrades an installed 8.x to a newer release from a new
bundle. All scripts are self-contained in this folder (`01b` bundles them from
here).

Run `01` on the same distro and release as the platform server: it stages the
`.deb` packages for its own distro.

## Versions

| Component | Version |
|---|---|
| Platform images / LumenVox chart | `:8.0` / 8.0.0 |
| Kubernetes | 1.35.10 (`.deb` revision `1.1`; needs cgroup v2, the default on both distros) |
| cri-tools | 1.35.0 |
| containerd / Docker | 1.7.25 / 27.5.1 |
| Calico | v3.30.7 |
| Istio / Gateway API CRDs | 1.32.1 / v1.7.0 |
| Helm | v3.19.2 |

## Differences from `rhel9-v8.0-istio/`

| Area | RHEL 9 | Debian / Ubuntu (this folder) |
|---|---|---|
| Packages | `.rpm`, installed with `dnf --disablerepo='*'` | `.deb`, installed with `dpkg -i`; packages already installed are skipped |
| Prerequisite packages | `rpm-deps-offline/` (container-selinux, iptables, …) | Debian only: `deb-deps-offline/` (openssl, iptables, …); Ubuntu has them by default |
| Kubernetes packages | pinned RPMs from `pkgs.k8s.io` | pinned `.deb`s from `pkgs.k8s.io` (`kubeadm=1.35.10-1.1`) |
| Host security (00) | firewalld off, SELinux permissive, NetworkManager ignores Calico | UFW and AppArmor off |
| kubelet node-IP pin (03) | `/etc/sysconfig/kubelet` | `/etc/default/kubelet` |
| Registry server firewall (02a) | opens the port in firewalld | opens the port in UFW, when active |

Everything else is shared with the RHEL 9 version: the Istio install (`03`), the
platform install and Istio Gateway exposure (`04`), the upgrade script (`06`),
the generated `values.yaml`, the model-file staging and the bundle layout. See
`rhel9-v8.0-istio/README.md` for the Istio and upgrade details.

## Not verified yet

Checked from a workstation: script syntax (`bash -n`), and that the Kubernetes
1.35.10 and cri-tools 1.35.0 `.deb` packages exist on `pkgs.k8s.io`.

**Not run on a Debian 12 or Ubuntu 24.04 host end to end.** Before release, run
a full offline install (`01` → `01b` → `02a`/`02b` → `00` → `03` → `04`) and an
uninstall (`05`) on both distros. The items listed as not verified in
`rhel9-v8.0-istio/README.md` apply here too.
