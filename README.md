# LumenVox Air-Gapped Installation Scripts

Installs the LumenVox / Capacity Private Cloud platform on servers with no
internet access. A download host stages all assets into a transfer bundle; the
customer's registry server and air-gapped platform server install from it.

## Versions

| Platform | OS | Mesh and ingress | Folder |
|---|---|---|---|
| **8.0** | RHEL 9 | Istio service mesh, Istio Gateway (Kubernetes Gateway API) | [`rhel9-v8.0-istio/`](rhel9-v8.0-istio/README.md) |
| **8.0** | Debian 12 / Ubuntu 24.04 | Istio service mesh, Istio Gateway (Kubernetes Gateway API) | [`debian-ubuntu-v8.0-istio/`](debian-ubuntu-v8.0-istio/README.md) |

Use the folder for your OS. Each folder is self-contained: its scripts, README
and customer install guide are bundled together by its
`01b_prepare_transfer_bundle` script.

> Installs made with the earlier 7.1 scripts run ingress-nginx, which is
> affected by CVE-2026-123007. Upgrade them to 8.0.
