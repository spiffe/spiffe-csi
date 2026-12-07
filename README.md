# SPIFFE CSI Driver

[![Pre-Production Phase](https://github.com/spiffe/spiffe/blob/main/.img/maturity/pre-prod.svg)](https://github.com/spiffe/spiffe/blob/main/MATURITY.md#pre-production)

A [Container Storage
Interface](https://github.com/container-storage-interface/spec/blob/master/spec.md)
driver for Kubernetes that facilitates injection of the SPIFFE Workload API.

The SPIFFE Workload API is nominally served over a Unix domain socket. Some
SPIFFE implementations (e.g. [SPIRE](https://github.com/spiffe/spire)) rely on DaemonSets to run one Workload API
server instance per host. In these cases, it is necessary to inject the
Workload API socket into each pod. The primary motivation for using a CSI
driver for this purpose is to avoid the use of
[hostPath](https://kubernetes.io/docs/concepts/storage/volumes/#hostpath)
volumes in workload containers, which is commonly disallowed or limited by
policy due to inherent security concerns. Note that `hostPath` volumes are
still required for the CSI driver to interact with the
[Kubelet](https://kubernetes.io/docs/reference/command-line-tools-reference/kubelet/)
(see [Limitations](#limitations)).

This driver mounts a directory containing a SPIFFE Workload API socket provided
by a SPIFFE implementation (e.g. SPIRE) as an ephemeral inline volume into
workload pods.

## How it Works

This component is generally deployed in a DaemonSet of its own, next to the
DaemonSet that provides the Workload API implementation (e.g SPIRE agent), and
registered with the kubelet using the official CSI Node Driver Registrar image.
The SPIFFE CSI Driver and the Workload API implementation share the directory
hosting the Workload API Unix Domain Socket using an `hostPath` volume. An
`emptyDir` volume cannot be used since the backing directory would be removed if
the SPIFFE CSI Driver pod is restarted, invalidating the mount into workload
containers.

When pods declare an ephemeral inline mount using this driver, the driver is
invoked to mount the volume. The driver does a read-only bind mount of the
directory containing the Workload API Unix Domain Socket into the container
at the requested target path.

Similarly, when the pod is destroyed, the driver is invoked and removes the
bind mount.

## Recursive Bind

By default the driver publishes only the socket directory itself. A filesystem
mounted inside it is not carried along, and one mounted there later never
appears. The `-recursive-bind` flag publishes the directory together with
everything mounted beneath it, and keeps following those mounts as they are
replaced. This is for a socket directory that holds a filesystem which can be
remounted while workloads run, such as
[spiffefs](https://github.com/spiffe/spiffefs) after a restart.

It has some requirements:

* The socket directory must be a volume of its own, mounted with
  `mountPropagation: HostToContainer`. That is how mounts made on the host reach
  the driver. The driver refuses to start with one that receives no mounts,
  which is the case for `None`, because it would then only publish what was
  mounted when it started.
* At startup, the driver makes its own view of the socket directory a slave
  mount. A container runtime makes every mount shared when any volume of the pod
  is `Bidirectional`, and a CSI driver's kubelet pods directory always is. If the
  directory stayed shared, removing one workload's volume would also unmount
  what is beneath the socket directory for every other workload on the node.
* Workloads must mount the volume with `mountPropagation: HostToContainer` to
  pick up a filesystem that is remounted after they start.

### Read-only only covers the top of the volume

> **Warning:** with `-recursive-bind`, the read-only guarantee covers only the
> socket directory itself, not anything mounted beneath it.

The driver requires the volume to be read-only, but on Linux a read-only mount
applies only to its top. Everything mounted beneath the socket directory
reaches workloads with its own writability. It is also shared: every workload
on the node that uses the driver sees the same mounts. So a writable filesystem
there lets one workload change what another reads, or plant a socket that
another connects to.

Only mount filesystems beneath the socket directory that are read-only, or that
give each caller its own view, as spiffefs does. The driver cannot enforce this:
it can inspect mounts when it publishes a volume, but not ones that arrive later.
`recursiveReadOnly` on the workload's volume mount does not help either, because
Kubernetes only allows it with `mountPropagation: None`.

## Dependencies

CSI Ephemeral Inline Volumes require at least Kubernetes 1.15 (enabled via the
`CSIInlineVolume` feature gate) or 1.16 (enabled by default).

## Limitations

CSI drivers are registered as plugins and otherwise interact with the Kubelet,
which requires several `hostPath` volumes. As such, this driver cannot be used
in environments where `hostPath` volumes are forbidden.

## Installation

### Helm

The [SPIRE Helm chart](https://github.com/spiffe/helm-charts-hardened) deploys
the driver along with the SPIRE agent by default. The `spiffe-csi-driver.enabled`
value controls it.

### Manifests

[example/config/spiffe-csi-driver.yaml](./example/config/spiffe-csi-driver.yaml)
deploys the driver for a SPIRE agent that serves the Workload API from
`/run/spire/agent-sockets` on the node. To deploy it next to an existing SPIRE
agent:

1. Set the `path` of the `spire-agent-socket-dir` volume to the `hostPath` that
   the agent mounts its socket directory from. The agent of the
   [SPIRE Kubernetes quickstart](https://spiffe.io/docs/latest/try/getting-started-k8s/),
   for example, uses `/run/spire/sockets`. If the two differ, the driver hands
   workloads an empty directory.

1. Apply the manifest. It deploys the driver in the `spire` namespace, which
   must already exist:

    ```
    $ kubectl apply -f example/config/spiffe-csi-driver.yaml
    ```

Any deployment of the driver, like the one in the example, consists of:

* A `CSIDriver` object named after the plugin (`csi.spiffe.io` unless changed
  with `-plugin-name`). It must set:
  * `volumeLifecycleModes: [Ephemeral]`, since the driver only serves ephemeral
    inline volumes.
  * `podInfoOnMount: true`. The kubelet only tells the driver that a volume is
    ephemeral as part of the pod information, and the driver refuses to publish
    a volume that is not marked ephemeral.

  The example also sets `attachRequired: false`, since there is nothing to
  attach, and `fsGroupPolicy: None`, so the kubelet leaves the ownership of the
  socket alone.
* A DaemonSet that runs the driver next to the
  [CSI Node Driver Registrar](https://github.com/kubernetes-csi/node-driver-registrar),
  with these `hostPath` volumes:
  * The Workload API socket directory, shared with the Workload API
    implementation and passed to the driver with `-workload-api-socket-dir`. It
    has to be a `hostPath` volume (see
    [Broken Mount when the CSI Driver Pod is Restarted](#broken-mount-when-the-csi-driver-pod-is-restarted)).
  * The driver's directory in the kubelet plugins directory
    (`/var/lib/kubelet/plugins/csi.spiffe.io` for the default plugin name),
    where the driver serves the CSI socket set with `-csi-socket-path`. The
    registrar is given the socket's path on the node with
    `-kubelet-registration-path`.
  * The kubelet pods directory (`/var/lib/kubelet/pods`), mounted with
    `mountPropagation: Bidirectional` so the volumes that the driver mounts reach
    workload containers. Kubernetes only allows this in a privileged container.
  * The kubelet plugin registration directory
    (`/var/lib/kubelet/plugins_registry`), for the registrar.
* The node name, set from `spec.nodeName` in the `MY_NODE_NAME` environment
  variable of the driver (see `-node-id-env`).

The [example](./example) walks through deploying SPIRE, the driver and a
workload on a Kind cluster.

## Usage

Workloads declare an ephemeral inline volume that uses the driver and mount it
where they look for the Workload API socket. The `csi` volume source must set
`readOnly: true`, or the driver refuses to publish it:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: workload
spec:
  containers:
  - name: workload
    image: workload:latest
    volumeMounts:
    - name: spiffe-workload-api
      mountPath: /spiffe-workload-api
      readOnly: true
    env:
    - name: SPIFFE_ENDPOINT_SOCKET
      value: unix:///spiffe-workload-api/spire-agent.sock
  volumes:
  - name: spiffe-workload-api
    csi:
      driver: "csi.spiffe.io"
      readOnly: true
```

The socket name in `SPIFFE_ENDPOINT_SOCKET` depends on how the Workload API
implementation is configured.

## Configuration

### Flags

| Flag | Default | Description |
| --- | --- | --- |
| `-workload-api-socket-dir` | | Path to the Workload API socket directory in the driver container. Required. |
| `-csi-socket-path` | `/spiffe-csi/csi.sock` | Path to the CSI socket in the driver container, which the kubelet and the registrar connect to. |
| `-plugin-name` | `csi.spiffe.io` | Name the driver registers with. It must match the name of the `CSIDriver` object and the `driver` of the workload volumes. |
| `-node-id` | | Node ID reported to the kubelet. If unset, it is read from the environment variable named by `-node-id-env`. |
| `-node-id-env` | `MY_NODE_NAME` | Environment variable to read the node ID from when `-node-id` is unset. |
| `-log-format` | `text` | Log format, `text` or `json`. See [Logging](#logging). |
| `-recursive-bind` | `false` | Also publish anything mounted beneath the Workload API socket directory. See [Recursive Bind](#recursive-bind). |

To serve more than one Workload API socket directory on a node, such as for a
second SPIRE agent, run one instance of the driver for each. Every instance
needs its own `-plugin-name`, `CSIDriver` object and directory in the kubelet
plugins directory for its CSI socket. Workloads pick an instance with the
`driver` of their volume.

### Logging

By default, the driver emits human-readable log lines. Use `-log-format=json` for
JSON structured output suitable for log aggregation systems.

### SELinux

On SELinux nodes, the driver changes the type of the Workload API socket directory
and its entries from `container_var_run_t` to `container_file_t` at startup, so
workload containers can connect to the socket. Each entry keeps its user, role and
level. This needs a writable mount of the socket directory in the driver container.

The driver leaves any other type unchanged. To use your own type, label the
directory yourself; the driver then skips it.

## Troubleshooting

This component has a fairly simple design and function but some of the
following problems may manifest.

### Failure to Register with the Kubelet

This problem can be diagnosed by dumping the logs of the kubelet (if possible),
the driver registrar container, and the SPIFFE CSI driver container. Likely
suspects are a misconfiguratoin of the various volume mounts needed for
communication between the register, the SPIFFE CSI driver, and the kubelet.

### Failure to Mount the Socket Directory

This problem can be diagnosed by dumping the SPIFFE CSI driver logs.

### Failure to Terminate Pods when Driver is Unhealthy Or Removed

If the SPIFFE CSI Driver is removed (or is otherwise unhealthy), any pods that
contain a volume mounted by the driver will fail to fully terminate until
driver health is restored. The describe command (i.e. kubectl describe) will
show the failure to unmount the volume. Kubernetes will continue to retry to
unmount the volume via the CSI driver. Once the driver has been restored, the
unmounting will eventually succeed and the pod will be fully terminated.

### Broken Mount when the CSI Driver Pod is Restarted

Ensure that the Workload API socket directory is shared with the SPIFFE CSI
Driver via a `hostPath` volume. The directory backing `emptyDir` volumes are
tied to the pod instance and invalidated when the pod is restarted.

## Reporting a Vulnerability

Vulnerabilities can be reported by sending an email to security@spiffe.io. A
confirmation email will be sent to acknowledge the report within 72 hours. A
second acknowledgement will be sent within 7 days when the vulnerability has
been positively or negatively confirmed.
