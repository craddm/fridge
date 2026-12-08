import hashlib
import json

import pulumi
from pulumi import ComponentResource, Output, ResourceOptions
from string import Template
from enums import K8sEnvironment
from k3s_registries import k3s_registry_files
from pulumi_kubernetes.core.v1 import Namespace, Secret
from pulumi_kubernetes.meta.v1 import ObjectMetaArgs
from pulumi_kubernetes.yaml import ConfigGroup


class ContainerRuntimeConfigArgs:
    def __init__(
        self,
        config: pulumi.config.Config,
        config_ns: Namespace,
        harbor_fqdn: Output[str],
        harbor_ca_bundle: Output[str | None],
        k8s_environment: K8sEnvironment,
        harbor_robot_username: Output[str | None] | None = None,
        harbor_robot_secret: Output[str | None] | None = None,
    ) -> None:
        self.config = config
        self.config_ns = config_ns
        self.harbor_ca_bundle = harbor_ca_bundle
        self.harbor_robot_username = harbor_robot_username
        self.harbor_robot_secret = harbor_robot_secret
        self.harbor_fqdn = harbor_fqdn
        self.k8s_environment = k8s_environment


class ContainerRuntimeConfig(ComponentResource):
    def __init__(
        self,
        name: str,
        args: ContainerRuntimeConfigArgs,
        opts: ResourceOptions | None = None,
    ):
        super().__init__("fridge:ContainerRuntimeConfig", name, {}, opts)
        child_opts = ResourceOptions.merge(opts, ResourceOptions(parent=self))

        match args.k8s_environment:
            case K8sEnvironment.AKS:
                with open("k8s/containerd/registry_mirrors.yaml", "r") as file:
                    yaml_template = file.read()

                registry_mirror_config = Output.all(
                    namespace=args.config_ns.metadata.name,
                    harbor_fqdn=args.harbor_fqdn,
                ).apply(
                    lambda values: Template(yaml_template).substitute(
                        namespace=values["namespace"],
                        harbor_fqdn=values["harbor_fqdn"],
                    )
                )

            case K8sEnvironment.DAWN | K8sEnvironment.ZENITH:
                with open("k8s/containerd/dawn_registries.yaml", "r") as file:
                    yaml_template = file.read()

                k3s_data_dir = args.config.get("k3s_data_dir") or "/var/lib/rancher/k3s"
                registry_files = Output.all(
                    args.harbor_fqdn,
                    args.harbor_ca_bundle,
                    args.harbor_robot_username,
                    args.harbor_robot_secret,
                ).apply(lambda values: k3s_registry_files(*values))

                # A Secret rather than a ConfigMap, as registries.yaml may hold the
                # robot account's credentials
                self.registry_config = Secret(
                    "k3s-registry-config",
                    metadata=ObjectMetaArgs(
                        namespace=args.config_ns.metadata.name,
                        name="k3s-registry-config",
                    ),
                    string_data=registry_files,
                    opts=ResourceOptions.merge(
                        child_opts,
                        ResourceOptions(depends_on=[args.config_ns]),
                    ),
                )

                registry_mirror_config = Output.all(
                    namespace=args.config_ns.metadata.name,
                    secret_name=self.registry_config.metadata.name,
                    files=registry_files,
                ).apply(
                    lambda values: Template(yaml_template).substitute(
                        namespace=values["namespace"],
                        secret_name=values["secret_name"],
                        config_hash=hashlib.sha256(
                            json.dumps(values["files"], sort_keys=True).encode()
                        ).hexdigest()[:16],
                        k3s_containerd_dir=f"{k3s_data_dir}/agent/etc/containerd",
                    )
                )

        self.configure_runtime = registry_mirror_config.apply(
            lambda yaml_content: ConfigGroup(
                "configure-container-runtime",
                yaml=[yaml_content],
                opts=ResourceOptions.merge(
                    child_opts,
                    ResourceOptions(
                        depends_on=[args.config_ns],
                    ),
                ),
            )
        )
