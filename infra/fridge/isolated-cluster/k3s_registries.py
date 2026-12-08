"""
The k3s registry configuration for pulling through Harbor.

Kept free of Pulumi so it can also be used outside a deployment, for example by
infra/fridge/access-cluster/tests/check_k3s_pull.sh to test the files on a
throwaway k3s container.
"""

from __future__ import annotations

import base64
import json

# Upstream registries mirrored by Harbor, and the Harbor proxy-cache project for each
HARBOR_MIRRORS = {
    "docker.io": "proxy-docker.io",
    "quay.io": "proxy-quay.io",
    "ghcr.io": "proxy-ghcr.io",
    "registry.k8s.io": "proxy-k8s.io",
}

# Where the DaemonSet installs the Harbor CA bundle on each k3s node
K3S_HARBOR_CA_PATH = "/etc/rancher/k3s/harbor-ca.pem"


def k3s_registry_files(
    harbor_fqdn: str,
    ca_bundle: str | None,
    robot_username: str | None = None,
    robot_secret: str | None = None,
) -> dict[str, str]:
    """
    Build the k3s registry configuration for pulling through Harbor.

    Returns registries.yaml (read by k3s on startup), the equivalent containerd
    hosts.toml for each registry (read by containerd on every pull, so changes
    apply without restarting k3s) and, if Harbor's certificate is not signed by
    a publicly trusted CA, the CA bundle needed to verify it.

    If the robot account's credentials are given, the nodes log in to Harbor
    with them. hosts.toml has no setting for credentials, and k3s puts the ones
    in registries.yaml into containerd's own configuration, which is only read
    when k3s starts. So each hosts.toml also sends them as a Basic Authorization
    header, which Harbor accepts on registry requests, so new credentials apply
    on the next pull without restarting k3s. registries.yaml keeps them too, for
    when k3s restarts and regenerates hosts.toml from it.
    """
    files: dict[str, str] = {}

    registries_yaml = ["mirrors:"]
    for registry, project in HARBOR_MIRRORS.items():
        registries_yaml += [
            f"  {registry}:",
            "    endpoint:",
            f"      - https://{harbor_fqdn}/v2/{project}",
        ]
    use_auth = bool(robot_username and robot_secret)
    if ca_bundle or use_auth:
        registries_yaml += ["configs:", f'  "{harbor_fqdn}":']
    if use_auth:
        # JSON strings are valid YAML, and quoting them protects the `$` in the
        # robot's user name
        registries_yaml += [
            "    auth:",
            f"      username: {json.dumps(robot_username)}",
            f"      password: {json.dumps(robot_secret)}",
        ]
    if ca_bundle:
        registries_yaml += [
            "    tls:",
            f"      ca_file: {K3S_HARBOR_CA_PATH}",
        ]
    files["registries.yaml"] = "\n".join(registries_yaml) + "\n"

    ca_line = f'  ca = "{K3S_HARBOR_CA_PATH}"\n' if ca_bundle else ""

    def auth_header(host: str) -> str:
        if not use_auth:
            return ""
        credentials = base64.b64encode(
            f"{robot_username}:{robot_secret}".encode()
        ).decode()
        return f'  [host."{host}".header]\n    Authorization = "Basic {credentials}"\n'

    for registry, project in HARBOR_MIRRORS.items():
        host = f"https://{harbor_fqdn}/v2/{project}"
        files[f"{registry}.hosts.toml"] = (
            f'[host."{host}"]\n'
            '  capabilities = ["pull", "resolve"]\n'
            "  override_path = true\n" + ca_line + auth_header(host)
        )
    if ca_bundle or use_auth:
        # Images referenced directly by the Harbor FQDN, such as researchers' own
        host = f"https://{harbor_fqdn}"
        files[f"{harbor_fqdn}.hosts.toml"] = (
            f'server = "{host}"\n\n'
            f'[host."{host}"]\n'
            '  capabilities = ["pull", "resolve"]\n' + ca_line + auth_header(host)
        )
    if ca_bundle:
        files["harbor-ca.pem"] = ca_bundle

    return files
