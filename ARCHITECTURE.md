# Architecture

The cluster is reconciled by Argo CD from this repository; the layout and the
validation checks are in the [README](README.md). This file explains the
design choices that the manifests alone do not.

## Configuration of the nodes

The nodes run Talos, which one document per node configures entirely. Argo CD has no part
in it: `scripts/talos.sh` generates that document, and someone applies it.

```mermaid
flowchart LR
  patches["patches in talos/"]
  bundle["secrets bundle in Scaleway"]
  script["scripts/talos.sh"]
  node["Talos node"]
  patches --> script
  bundle --> script
  script -->|"compares, applies"| node
```

- **The repository holds patches, never a whole configuration**, which contains the
  private keys of Talos, Kubernetes and etcd. The patches hold no secret, and only what
  differs from the defaults of Talos.
- **Those keys are one entry of Scaleway Secret Manager**, the bundle that
  `talosctl gen secrets` makes. Like the [other entries](#secrets), any namespace of the
  cluster can read it. Whoever has it controls the nodes and the cluster.
- **The defaults are those of a fixed version of Talos**, in `talos/cluster.env`.
  Following the version of the nodes would change settings that no patch mentions.
- **`talosctl` has the version of the nodes**, as Talos recommends. The validation fails
  when `mise.toml` and the installation image disagree, and Renovate leaves both alone.
- **`talosctl` alone, rather than a tool on top or OpenTofu**: it generates, compares and
  applies already, and the state of OpenTofu would be one more copy of the keys.
- **Nothing watches for drift.** A setting changed on a node directly only shows in
  `task talos:diff`.

The commands are in [docs/talos.md](docs/talos.md).

## Public ingress

Two `Gateway`s share the `envoy` `GatewayClass`, each with its own Envoy
Deployment and its own address: `homelab` serves `*.newgamer.lan` to the LAN,
`public` serves `*.basget.io` to the Internet.

```mermaid
flowchart LR
  internet["Internet client"]
  lan["LAN client"]
  subgraph cluster["cluster"]
    public["Gateway public"]
    homelab["Gateway homelab"]
    apps["application Services"]
    cm["cert-manager"]
    webhook["cert-manager-webhook-ovh"]
  end
  hosts["applications outside the cluster"]
  le["Let's Encrypt"]
  ovh["OVH DNS API"]

  internet -->|"HTTPS, *.basget.io"| public
  lan -->|"HTTPS, *.newgamer.lan"| homelab
  public -->|"HTTPRoute, allowed namespaces"| apps
  public -->|"HTTPRoute to a Backend"| hosts
  homelab -->|"HTTPRoute, any namespace"| apps
  cm -->|"ACME order"| le
  cm -->|"DNS-01 challenge"| webhook
  webhook -->|"TXT record, HTTPS"| ovh
```

- **An application is public only if its `HTTPRoute` names the `public`
  Gateway.** Envoy routes on the `Host` header, which the client chooses: on a
  shared Gateway, a request from the Internet carrying a `newgamer.lan` name
  would reach the internal application behind it. The namespaces allowed to
  attach are listed on the listener, in
  [public-gateway.yaml](manifests/envoy-gateway/envoy-gateway/public-gateway.yaml).
- **The `public` Gateway refuses a route that has no `SecurityPolicy` of its
  own.** Its default policy answers 403, and the most specific policy replaces it:
  a login, or, for the routes labelled `basget.io/login: none`, the policy of their
  namespace that allows everyone. They are in
  [public-access.yaml](manifests/envoy-gateway/envoy-gateway/public-access.yaml),
  where the default is synced last: alone, it would close every open route,
  `auth.basget.io` included. A route has a single policy, because with two Envoy
  Gateway keeps the oldest, or the one of a single rule, which may have no login.
- **Port 80 only redirects to HTTPS**, on both Gateways. Its listener accepts
  routes from the `envoy-gateway` namespace alone, so an application route cannot
  attach to it and be served in clear text.
- **The client address is preserved** by `externalTrafficPolicy: Local`. Access
  logs and any per-client rule depend on it.
- **A client cannot state its own address.** Envoy appends to the
  `X-Forwarded-For` header it receives, and some applications read its first
  entry. A `ClientTrafficPolicy` on each Gateway drops the incoming header, so the
  only address an application sees is the one Envoy observed. A proxy in front of a
  Gateway would hide the address of its clients.
- **The gateways record a trace of every request**, as there are few. They drop the
  trace headers a client sends (`traceparent`, `tracestate`, `baggage`, and those of
  B3, which authentik reads): it could otherwise mix its requests into one trace, or
  ask not to be recorded. The application gets a `traceparent` header from the
  gateway, to add its own spans to the same trace.
- **Browsers only use HTTPS for a public host they have visited**, because the
  `public` Gateway sends `Strict-Transport-Security`. It covers that host alone, not
  its subdomains.
- **An application outside the cluster is published through a `Backend`**, the
  Envoy Gateway resource that names an address instead of a Service. It sees
  connections coming from the nodes, so it has to trust their
  `X-Forwarded-For` to know the client.
- **The certificate is a wildcard issued over DNS-01.** It needs no inbound
  connection, and the certificate transparency logs show `*.basget.io` rather
  than one name per application. cert-manager has no built-in OVH solver, hence
  the webhook.
- **The `letsencrypt` `ClusterIssuer` belongs to the webhook's chart**, not to
  `manifests/`: the chart derives from its own issuers the only Secrets the
  webhook may read.

The record of this choice is
[ADR 0001](docs/adr/0001-serve-public-hostnames-from-a-dedicated-gateway.md).

## Attack detection

CrowdSec reads the access logs of the `public` Gateway and decides which
addresses behave like attackers. Nothing enforces its decisions: it is not on
the path of the requests, so it can neither block nor slow one down.

```mermaid
flowchart LR
  public["Gateway public"]
  logs["container logs of the node"]
  agent["crowdsec-agent"]
  lapi["crowdsec-lapi"]
  hub["CrowdSec hub"]

  public -->|"access log, JSON"| logs
  logs -->|"hostPath, read-only"| agent
  agent -->|"alerts, HTTP"| lapi
  hub -->|"parsers and scenarios, HTTPS"| agent
```

- **Only the `public` Gateway is watched.** The LAN one is out of scope, and
  CrowdSec ignores private addresses anyway.
- **It sees what an access log holds**: address, path, status, user agent. An
  attack carried by a request body or a header is invisible to it.
- **The parsers and scenarios come from the CrowdSec hub** when an agent starts,
  so their version is not pinned here. The one that reads Envoy's logs,
  `yanis-kouidri/envoy`, is a community contribution.
- **The central API is off.** It would share the addresses reported here with
  CrowdSec, in exchange for its community blocklist.
- **An alert compares the requests whose path CrowdSec extracts with those Envoy
  counts**, since a log the agent does not find, or whose format changes, blinds the
  detection silently. It does not see the loss of the client address alone. The attacks
  CrowdSec detects raise no alert.
- **The namespace is `privileged`** for Pod Security, because the agent mounts
  the node's `/var/log`. The agent runs as root, the only user
  that can read the logs, but without any capability.
- **The `crowdsec-lapi` Secret** (`csLapiSecret`, `registrationToken`) comes from
  [Scaleway](#secrets).

The record of this choice is
[ADR 0003](docs/adr/0003-detect-attacks-with-crowdsec.md).

## Internal DNS

Blocky is the DNS server of the LAN. It blocks advertising and malicious sites, asks
CoreDNS for `newgamer.lan`, and Unbound for the rest.

```mermaid
flowchart LR
  lan["LAN client"]
  nodes["Talos nodes and pods"]
  subgraph cluster["cluster"]
    blocky["Blocky"]
    unbound["Unbound"]
    coredns["CoreDNS"]
    etcd["etcd"]
    externaldns["external-dns"]
  end
  router["router"]
  public["public resolvers"]
  authoritative["servers of each domain"]

  lan --> blocky
  lan -->|"second choice"| router
  router -->|"newgamer.lan"| coredns
  blocky -->|"newgamer.lan"| coredns
  blocky -->|"everything else"| unbound
  unbound --> authoritative
  blocky -->|"when Unbound fails, HTTPS"| public
  coredns --> etcd
  externaldns -->|"writes the records"| etcd
  nodes --> router
  nodes -->|"when the router is silent"| public
```

- **The nodes never use a DNS server of the cluster.** They need one to pull the
  images that the cluster starts from.
- **The router is the second DNS server of the LAN**, so the Internet and the name of
  the Kubernetes API still resolve when the cluster is down. A client may ask it at any
  time: it forwards `newgamer.lan` to CoreDNS, but it blocks nothing and does not know
  the names in `homelab.lan`. Its settings are not in this repository.
- **The nodes know the address of the Kubernetes API by themselves**, from the static
  hosts of [common.yaml](talos/patches/common.yaml), because its name is in
  `newgamer.lan`. Blocky and the router hold the same three addresses for the LAN.
- **Blocky keeps nothing.** Its replicas are identical, its whole configuration is in
  [its values](values/blocky/blocky/base/values.yaml), and it needs neither Ceph nor
  the DNS of the cluster to start. It answers before its lists are downloaded, so
  advertising goes through for a moment.
- **Unbound asks the servers of each domain itself**, from the root down, so no public
  resolver sees the queries of the house. They leave in clear text: the Internet
  provider can read them.
- **Cloudflare, then Quad9, answer what Unbound does not**, over HTTPS. The metric
  `blocky_response_total` tells who answered, and an alert fires when they do most of
  the work, which nobody would notice otherwise.
- **Unbound runs in the pod of Blocky**, and listens to it alone. Each pod answers by
  itself, without one more address to keep, but has a cache of its own.
- **CoreDNS needs etcd, hence Ceph.** Until they run, the names of the applications do
  not resolve, and the Internet does.
- **One member of etcd stops at a time**, when a node is drained as when etcd is
  updated: its two others keep the quorum. A member counts as back once it reads through
  the quorum again.
- **CoreDNS sends the names it does not serve to Blocky**, so a client that uses it
  directly gets the same answers, except for the name of the Kubernetes API, which it
  does not have.
- **Two lists from [HaGeZi](https://github.com/hagezi/dns-blocklists) do the blocking**,
  one for advertising and tracking, one for threats. They block whole domains, where
  a hosts file misses every subdomain it does not name. The next stricter level blocks
  error trackers such as Sentry for little more advertising.
- **The queries are not logged**, and the metrics do not name the clients.

external-dns writes the `newgamer.lan` records into a three-node etcd, which only
accepts clients that hold a certificate from its own CA, `etcd-ca`. cert-manager
issues it in the `external-dns` namespace.

- **`etcd-ca` keeps its private key when it is renewed.** cert-manager does not
  reissue the certificates below a CA that changes, and etcd, CoreDNS and
  external-dns read the CA only when they start. With the same key, the old and
  the new CA accept each other's certificates, so nothing has to restart at the
  same moment.
- **Reloader restarts the three workloads when their certificate is renewed**,
  every 60 days. Without a restart, CoreDNS and external-dns would present an
  expired certificate.
- **A Secret holds the CA that was current when its certificate was issued.** To
  renew everything by hand, renew `etcd-ca` first, then `etcd-client` and
  `etcd-server`.

## Node and container metrics

Alloy scrapes each kubelet on port 10250, for both its own metrics and
cAdvisor's. The kubelet authorises those paths against `nodes/metrics`. The API
server's node proxy would need `nodes/proxy`, which also opens the rest of the
kubelet API.

The Talos kubelets serve self-signed certificates, so Alloy does not verify
them: whoever can intercept traffic between a pod and a node can capture
Alloy's service account token. That token reads the logs of every pod, but no
Secret, apart from the one a monitor of CDI needs.

Of cAdvisor's series, Mimir gets those of each container and of the node as a
whole (`id="/"`), but not those of the pods, which count the containers a second
time, nor those of the system services. Only the network series exist per pod. A
few metrics that nothing uses are dropped for all of them. Disk series are
limited to block devices, network series to the network cards of nodes, pods and
virtual machines. A pod on the host network reports the node's own cards.

The Alloy pod of each node also reads its processors, memory, load, disks and
pressure, with the node name as `instance`.

- **Alloy reads them itself, not a separate node_exporter.** It embeds the same
  collectors, and a container already sees these values of its host: it takes no
  privilege, no `hostPath` and no other DaemonSet.
- **It does not see the filesystems nor the network cards of its host.** Those
  come from cAdvisor, under `id="/"`.
- **They carry `job="node-exporter"`**, the name that the recording rules of
  kube-prometheus-stack expect. The rules on the network cards of the nodes stay
  empty.

## State of the Kubernetes objects

kube-state-metrics turns the objects of the API into metrics: restarts, ready
replicas, failed jobs, state of the nodes. It comes from the
`kube-prometheus-stack` chart, with Prometheus, its operator, Alertmanager,
Grafana and node_exporter turned off.

- **The chart also brings recording rules**, which Alloy loads into Mimir's ruler.
  Its alert rules are off, since that ruler notifies nobody.
- **kube-state-metrics cannot list Secrets nor ConfigMaps**, so its account does
  not read the Secrets of the whole cluster.

## Metrics of the control plane

Alloy scrapes the API servers, the schedulers, the controller-managers and etcd, through
monitors of the `kube-prometheus-stack` chart.

- **Alloy uses its own service account**, given by the `control-plane` scrape class in
  [config.alloy](manifests/monitoring/alloy/config.alloy). A monitor can only take a
  token from a Secret, which Alloy cannot read and whose token would never expire. A
  monitor that names this class receives that token, so only those of the control plane
  do.
- **Mimir gets about a hundredth of what an API server exposes**: over 100,000 series,
  most of them histograms. Reading them all costs Alloy up to 100 MB of memory per API
  server. The dashboard of the chart about the API server only shows its work queues
  and its resources, as the rest needs those histograms.
- **The schedulers and the controller-managers listen on every address of their node.**
  They only accept a token that Kubernetes allows to read metrics. Their certificate is
  self-signed, so Alloy does not verify it, as with the [kubelets](#node-and-container-metrics).
  They cannot listen on a single address: Talos checks their health on `localhost`.
- **Anyone who reaches the nodes can read the metrics of etcd**, which have no
  authentication: sizes, durations, number of requests, never the data. Each
  node therefore opens them on its own IPv4 address only, set in its patch in
  [talos/patches](talos/patches). `0.0.0.0` would also open them over IPv6.
- **The firewall of Talos does not filter them.** A single rule would make it drop, on
  every port, the packets that it cannot link to a connection, which is a risk with
  Cilium.
- **The logs complete the metrics.** A controller that fails in a loop keeps running and
  answering, so an alert counts the errors that the control plane logs.

## Metrics of the components

A component exposes its metrics to Alloy through a `ServiceMonitor` or a
`PodMonitor` that lives with its application, generated by its chart when it can.
Alloy finds them in every namespace.

- **Each monitor filters what it sends**, which halves the number of series.
  Envoy and Grafana expose thousands each that no dashboard reads. A missing
  metric is therefore often dropped here, by `metricRelabelings`.
- **Mimir refuses new series past a limit**, to protect its ingesters. It counts
  those still in memory: about as many as those being written, and several times more
  after the nodes restart.

## Downloads behind a VPN

The Deluge instances run in the `downloads` namespace, one pod each. The
`deluge` `ApplicationSet` generates one Application per instance from shared
values, so that they differ only by their name and the storage behind `/data`.

```mermaid
flowchart LR
  client["Internet client"]
  gw["Gateway public<br/>authentik login"]
  subgraph pod["Deluge pod, one network namespace"]
    vpn["vpn sidecar<br/>WireGuard, firewall"]
    app["Deluge"]
    sync["port-sync"]
  end
  pia["PIA"]
  peers["peers, trackers"]

  client --> gw -->|"web UI"| app
  app -->|"wg0"| vpn
  vpn -->|"WireGuard"| pia --> peers
  vpn -->|"forwarded port, file"| sync
  sync -->|"listen port"| app
```

- **WireGuard comes from an image dedicated to PIA.** PIA hands out WireGuard
  keys through its own API, for one server at a time, which generic VPN
  containers do not support.
- **Traffic outside the tunnel is blocked twice**: by the firewall the `vpn`
  container sets in the pod's network namespace, and by a
  `CiliumNetworkPolicy` that only lets the pod reach what opens the tunnel: two
  PIA host names, for DNS queries as well as HTTPS, and port 1337.
  Deluge is also bound to `wg0`.
- **Deluge starts after the tunnel is up.** `vpn` is a sidecar init container
  whose startup probe sends traffic through `wg0`.
- **The namespace is `privileged`** for Pod Security, because `NET_ADMIN` is
  above `baseline`. It holds nothing else for that reason. Only `vpn` gets the
  capability.
- **PIA picks the incoming port.** `port-sync` copies it into Deluge whenever it
  changes. When PIA stops renewing it, `vpn` restarts to get another one: as long
  as that fails, the tunnel is cut for a few seconds at each attempt.
- **`polohouse` is used by other people**, so it does not share the login of the
  other instances. The `SecurityPolicy` for the `polohouse-users` group is in its
  own values. It runs with the UID that owns their files.
- **Deluge drops a torrent whose `.torrent` file is over 10 MB when it restarts**,
  although it accepts to add one. The files stay, and the torrent has to be added
  again.
- **The `pia-credentials` Secret** (`username`, `password`) comes from
  [Scaleway](#secrets). It has its own Application, since every instance reads it.

## Hardware sensors

The Alloy pod of each node reads the temperatures the kernel publishes under
`/sys/class/hwmon`, along with the other metrics of the node. They cover the CPU
packages and cores, and the drives whose temperature the kernel can read.

- **Only the temperatures, the fan speeds and the names of the sensors are
  kept**, which is about a hundred series per node.
- **The fan speeds of the blades are not collected.** Dell servers give them to
  their management controller, not to the kernel. Reading them there takes
  either an account on it or access to `/dev/ipmi0`, which gives control over the
  server's power and configuration.

## Log storage

- **Loki keeps three copies of recent logs**, one per ingester. A write needs two
  of them, so losing one ingester stops nothing. With two copies, it would need
  both.
- **Alloy keeps its position in each log on the disk of the node**, in
  `/var/lib/alloy`. A new pod goes on from there, rather than reading every log
  again from the start.
- **Each ingester has a volume** for the logs not in the object store yet, so
  they survive a power cut.
- **The compactor keeps its list of expired chunks in the object store**, for the
  two hours before it deletes them. It has no volume, and chunks missing from the
  list would stay in the bucket forever.
- **Loki runs no ruler**, because Grafana evaluates the alert rules.
- **Alloy masks the credentials found in URLs**, in the logs of the pods and in
  the traces: some clients, such as Plex, put their token there. It knows them by
  the name of the parameter, so another name needs adding to
  [config.alloy](manifests/monitoring/alloy/config.alloy). The log files of the
  nodes keep the URL as received, since CrowdSec reads them.

## Traces

The gateways and the applications send their traces to Alloy, which passes them to
Tempo. Grafana goes from one signal to the other:

- **From a log line to its trace**, when the line holds `trace_id=`. The access logs
  of the gateways hold no trace ID, so Grafana searches the trace by the ID of the
  request.
- **From a span to the logs, the processor and the memory of its pod**, when the span
  names it with `k8s.namespace.name` and `k8s.pod.name`. A span of a gateway finds no
  log, for lack of a trace ID there.

**authentik's own spans pass through a filter of Alloy.** authentik writes in them the
user name, the profile a Google or GitHub login brings, the address of the client and
the OAuth parameters. Alloy keeps a short list of attributes and drops all others, so
one that an upgrade adds does not reach Tempo. Two more settings keep the traces in the
cluster:

- **authentik has no Sentry address.** Its tracing and its error reports are one
  setting, and the reports go to its authors by default, from the servers and from the
  browsers. Its [configuration file](manifests/authentik/authentik/configmap-authentik-config.yaml)
  holds both the setting and the missing address, so authentik cannot get one without
  the other.
- **Its outgoing calls are not traced**, as they would hand the ID of the trace to
  Google and GitHub.

The logs of authentik hold no trace ID. The `request_id` of a line is in the
`authentik.request_id` attribute of the span.

## Access to the monitoring data

Mimir, Loki and Tempo have no authentication: the `X-Scope-OrgID` header only
names a tenant. A `CiliumNetworkPolicy` therefore closes the `monitoring`
namespace to the rest of the cluster, except for:

- the gateways, to Grafana
- every application, to send traces to Alloy
- KEDA, to the gateway of Mimir
- the CloudNativePG operator, to the databases of the namespace
- the nodes, to the webhooks of Mimir's rollout operator, which the API servers
  call

A process in the network of a node, such as a kubelet, also reaches the pods of
that same node.

An application that needs another access needs a rule in
[networkpolicies.yaml](manifests/monitoring/grafana/networkpolicies.yaml).

## Dashboards

Dashboards are ConfigMaps labelled `grafana_dashboard` in the `monitoring`
namespace, which a sidecar of Grafana loads. The Grafana interface can edit them
but not save them.

- **The home page is `Homelab overview`**, in
  [dashboard-overview.yaml](manifests/monitoring/grafana/dashboard-overview.yaml).
  Its tiles take a color when something needs attention, or when their data is
  missing.
- **Four more pages go into detail**: the traffic from the Internet and the attacks,
  the capacity and the backups, the hardware, and any one application. The home page
  links to every dashboard tagged `homelab`.
- **The Kubernetes dashboards come from the `kube-prometheus-stack` chart**, with
  the recording rules they read. The one about Prometheus stays empty, and those
  about Grafana, the control plane and the network have gaps, as Alloy does not
  collect all the metrics they expect.
- **The dashboard of a component comes from its own project**: from its chart when
  the chart offers one, otherwise as an unchanged copy next to the home page,
  whose header gives the source and the licence. A panel about a feature the
  cluster does not use stays empty, and so do the latency panels of Loki and Mimir
  that read recording rules, as those rules are not loaded.
- **The service graph comes from the traces.** It is in the Explore page, under Tempo.
  Tempo derives it from the spans and stores it in Mimir as metrics. It shows the
  gateways, the applications that send traces, and the databases those name.
- **The series of Ceph's manager carry neither its address nor its name**. Only
  one manager answers at a time, and each failover would otherwise duplicate
  them for a few minutes, enough to break the panels that join them.

## Alerting

Grafana evaluates the alert rules against Mimir and Loki, and posts them to a Discord
channel. The rules, the contact point and the notification policy are
ConfigMaps labelled `grafana_alert`, in
[manifests/monitoring/grafana](manifests/monitoring/grafana), so the Grafana
interface cannot edit them.

- **Grafana evaluates them, not Mimir's ruler.** The ruler needs an Alertmanager
  to send anything, while Grafana embeds one.
- **The two Grafana replicas share their notification state** over port 9094.
  Both evaluate every rule, so each alert would otherwise arrive twice.
- **Rules that apply to every application read kube-state-metrics or the
  kubelet**, so a new application is watched without adding anything. The pods of
  PostgreSQL and Kafka and the virtual machines are the exception: they belong to
  no Deployment nor StatefulSet, so a missing one raises no alert by itself.
- **The network is watched from the Cilium agents**: their BGP sessions with the
  router, and whether they reach the other nodes and their pods. The second alert
  stays quiet while a node is not ready.
- **Both NAS are watched through their NFS port**, to which Alloy opens a connection
  every minute. Pods mount the shares directly, so the kubelet reports nothing of
  them. Their free space is left to the alerts of the NAS themselves.
- **The errors of the applications come from the access logs of the gateways**, per
  route. The metrics that Envoy keeps per route leave out the first error, and what
  it answers before it reaches the application.
- **A rule that cannot be evaluated keeps its last state**, so that a short outage
  of Mimir or Loki does not raise every alert at once. A rule of its own reports the
  failures that last.
- **An alert depends on the cluster it watches**, so an outside service watches the
  alerts. The `heartbeat` rule always fires while Mimir gets metrics, and Grafana
  calls healthchecks.io every two minutes for it. After ten minutes without a call,
  healthchecks.io warns on Discord and by mail. It stays silent when only Loki is
  down: the rule on the weekly check of Bookjar's backup fires then. The record of this
  choice is [ADR 0008](docs/adr/0008-watch-the-alerts-from-healthchecks-io.md).
- **When Discord refuses the alerts, the calls to healthchecks.io stop too**, so
  that its mail tells it.
- **The login is checked from the outside in.** Alloy asks authentik a question
  through its public name every minute, which crosses the router, the gateway, the
  certificate, authentik and its database. A check that stops counts as an outage.
- **authentik posts its own events to the same channel**: failed logins,
  configuration errors, available updates, and changes to users and groups. Its
  message never holds what a visitor typed, which may be a password. The events
  that a visitor can repeat are sent once an hour.
- **Most alerts on Bookjar read its logs**, since the application exposes no metric. They
  look for whole fields of a line, as part of the log is an address that any visitor
  chooses. What each one means is in [docs/bookjar-alerts.md](docs/bookjar-alerts.md).
- **The general rules leave out what those already announce**: Bookjar down, and the
  failed check of its backup. Only a pod that restarts in a loop can send two messages:
  it may answer long enough each time for Bookjar not to count as down.
- **The `grafana-discord` Secret** (`webhook-url`) comes from
  [Scaleway](#secrets). New Grafana pods do not start without it.

## Secrets

The operators of the cluster generate most credentials. For the others, such as a
webhook, an `ExternalSecret` names an entry of Scaleway Secret Manager, from which
External Secrets Operator creates the Kubernetes Secret. The secrets that this
file describes as created by hand are not in Scaleway.

```mermaid
flowchart LR
  scaleway["Scaleway Secret Manager"]
  subgraph cluster["cluster"]
    eso["External Secrets Operator"]
    es["ExternalSecret"]
    secret["Secret"]
    app["application"]
  end
  es -->|"names the entry"| eso
  eso -->|"reads, every hour"| scaleway
  eso -->|"creates, updates"| secret
  app -->|"reads"| secret
```

- **An entry holds a whole Secret**: a JSON object with its keys, under the path
  `/<namespace>/<name>`. Scaleway bills each stored version, so one entry per key
  would cost more.
- **A Secret that several namespaces need is one entry**, under the path of one of
  them. Each namespace has its own `ExternalSecret`.
- **The API key only reads**, and only the secrets of one Scaleway project. The
  values are written from outside the cluster.
- **The `scaleway-credentials` Secret** (`access-key`, `secret-key`) is created by
  hand in the `external-secrets` namespace. It holds that API key, without which
  the operator updates nothing.
- **When Scaleway or the operator is down, the Secrets stay as they are.**
  Applications keep running and restarting.
- **Alerts report a store or an `ExternalSecret` that is not ready.** While the
  store is not, one alert stands for all the secrets.
- **Deleting an `ExternalSecret` deletes its Secret**, but not the entry in
  Scaleway.
- **Any namespace can read any entry**, since the `scaleway` `ClusterSecretStore`
  is open to all of them. Creating an `ExternalSecret` is enough.

The commands are in [docs/external-secrets.md](docs/external-secrets.md), and the
record of this choice is
[ADR 0007](docs/adr/0007-keep-secrets-in-scaleway-secret-manager.md).

## Single sign-on

authentik is the OIDC identity provider. It runs in the `authentik` namespace,
with its state in a CloudNativePG `Cluster`, and answers on two names.

```mermaid
flowchart LR
  internet["Internet client"]
  lan["LAN client"]
  subgraph cluster["cluster"]
    public["Gateway public"]
    homelab["Gateway homelab"]
    server["authentik-server"]
    worker["authentik-worker"]
    pg["authentik-pg"]
  end
  social["Google, GitHub"]

  internet -->|"auth.basget.io, login paths only"| public
  lan -->|"auth.newgamer.lan, everything"| homelab
  public -->|"HTTP"| server
  homelab -->|"HTTP"| server
  server -->|"OAuth, HTTPS"| social
  server -->|"SQL, TLS"| pg
  worker -->|"SQL, TLS"| pg
```

- **The public route is an allowlist.** It carries the OIDC endpoints, the
  login flows and their static files. An API token skips the login flow and its
  second factor, so the API is not reachable from the Internet, nor are the
  admin and user interfaces that depend on it. The flows are listed one by one:
  those that change a password or add a second factor only ask for an open
  session. The bare address, where authentik sends a user who has nowhere else to
  go, redirects to `home.basget.io`.
- **Users log in with Google or GitHub**, so there is no password to hand out
  or to reset. An account of these providers is linked to the authentik user
  that has its email address. The address stays a key after that: whoever
  controls the mailbox can open the account with another Google or GitHub
  account. There is no enrolment: an administrator creates each user, and anyone
  else is refused. The `no-account` enrolment flow only shows that refusal.
  Only an address that the provider has verified counts, and from GitHub, only the
  primary one. Each of these logins copies the display name from the provider, and
  nothing else: the username is the identity of the account in SFTPGo.
- **A password login needs a second factor**, and is what the administrator
  uses. A user without one enrols it during the login. A passkey that verifies its
  user, by a fingerprint or a code, replaces both the password and the second
  factor. A Google or GitHub login relies on the second factor of that provider
  instead.
- **Grafana, Argo CD and `files.basget.io` ask for a second factor of authentik**,
  whatever the login was: their clients use the authorization flow
  `second-factor-authorization`, and the others one that asks nothing. The first two
  control the cluster, and the third can delete any file of both NAS. authentik
  checks the group first, so anyone else is refused without being asked. A member of
  the group who has no second factor adds one there.
- **A browser is asked for a second factor once every 14 days**, on each of
  authentik's two names. The password login
  and `second-factor-authorization` share one stage, whose cookie remembers it: the
  code typed in one counts for the other. The cookie outlives a logout, so for that
  time the password alone is enough to log in again from the same browser. It is
  tied to the user's own device, and does nothing for another account.
- **Five failed logins from one address block password and passkey logins from it**
  for up to an hour. Google and GitHub stay available. Usernames do not count, or
  anyone could lock an account by failing its logins. The address is checked
  before the password and again after it: a login page opened before the block
  gives no way around it. These rules are a blueprint, in
  [blueprints.yaml](manifests/authentik/authentik/blueprints.yaml). authentik
  applies it when the file or a Secret it reads changes, and tries again every
  hour after a failure: a change made to those settings in the interface is neither
  reported nor reverted. Removing an entry from the file deletes nothing, which
  takes `state: absent`.
- **The login page is styled by the brand's custom CSS**, in the same blueprints
  file. It targets authentik's own markup, so an update can break the look, not
  the login: without the CSS, the page is the default one.
- **The admin account exists from the first start**, with a password hash taken
  from a Secret. Without it, authentik serves a setup page that gives the
  account to its first visitor.
- **No outpost.** Applications speak OIDC, which needs none. authentik
  therefore has no Kubernetes credentials.
- **The gateway logs users in for the applications that cannot.** A
  `SecurityPolicy` on the application's public route makes Envoy its OIDC
  client; the application receives only requests that passed. It uses the
  policy's OIDC support rather than its external authorization, of which there
  is a single slot.
- **An application is open to one authentik group**, set by its OIDC client. The
  clients and the groups are in the same blueprints file. Who belongs to a group
  is set in the admin interface, because this repository is public. Only
  `home.basget.io` is open to every user.
- **The applications of the `media-admins` group share one client and one
  policy.** Their routes carry the label `basget.io/login: media-admins`, which
  the `SecurityPolicy` of their namespace selects. The label is what puts them
  behind the login: without it, the Gateway refuses the route. The CI refuses
  a public route that has neither a login nor the label `basget.io/login: none`,
  which states that it is open on purpose. The address of
  each one is also listed in the client's redirect URIs, which the CI checks too.
- **Grafana learns who the user is from the gateway**, which forwards the ID token
  it got from authentik. Grafana checks its signature and that it was issued for
  Grafana, and makes the members of `infra-admins` administrators. There is no
  second login, and nothing of Grafana answers before the first. Its local
  `admin` account remains, for its sidecars and for when authentik is down.
- **The password of that account comes from [Scaleway](#secrets)**, in the
  `grafana-admin` Secret (`admin-user`, `admin-password`), so that it still matches
  a database restored on a new cluster. Grafana only reads it on an empty database:
  a new password has to be set in Grafana too.
- **Argo CD is a client of authentik by itself, and stays on the LAN.** It speaks
  OIDC, so the gateway does not log users in for it; `infra-admins` are its
  administrators. Its local `admin` account remains: Argo CD deploys authentik,
  and has to be usable when authentik is down.
- **`home.basget.io` links to the applications each user has access to.** It is
  one HTML page, its icons and the list of links,
  [apps.json](manifests/media-management/home/apps.json), served by nginx. The
  list gives the authentik groups that see each application, or `everyone` for all
  the accounts, and the CI refuses one that gives none or an unknown one. The page
  calls no application, so nothing depends on it.
- **The home page hides links for comfort, not for security**: each application
  checks its own access, and the whole list is in the source of the page. The
  groups come from the ID token that the gateway forwards. nginx writes its claims
  in the page, without the signature. A change of group shows at the next login.
- **These applications have no LAN address, and Radarr, Sonarr, Lidarr and
  Prowlarr no login of their own.** They speak no OIDC, but can leave the login
  to what stands in front of them. A second route, on the LAN, would be a way
  around it. Inside the cluster, any pod can open their interface.
- **Access is checked again every 12 hours**, when the gateway's session ends
  and the browser goes back to authentik, without a prompt while the user is
  still logged in there, which lasts 14 days. The session is not renewed by a
  refresh token: authentik does not check the group on a refresh, so a removed
  user would stay in.
- **Only a page load is sent to the login.** Without a session, a request made by a
  script (`Sec-Fetch-Dest: empty`) gets a 401: it could not follow the login, and each
  redirect sets cookies, until the browser drops those of the other applications.
  A tab left open past its session has to be reloaded.
- **`/logout` on an application behind the gateway also logs out of authentik.** The
  others keep their session at the gateway until it ends.
- **A page of another host cannot act on an application with its user's session.**
  The gateway rejects a `POST`, `PUT`, `PATCH` or `DELETE` whose `Origin` is not the
  application itself, since several of them have no protection of their own.
  `SameSite` alone would not cover the other `basget.io` hosts.
- **Envoy fetches the tokens from the authentik Service**, not from
  `auth.basget.io`, so its login does not depend on how the cluster resolves or
  reaches its own public address.
- **Grafana, Argo CD and SFTPGo do depend on it**: they read authentik's keys at
  `auth.basget.io`, whose traffic leaves the cluster and comes back through the
  router. Grafana only accepts an HTTPS address for them, and the other two the
  address written in the tokens.
- **A client secret is one Secret in the `authentik` namespace**, read by the
  worker for the blueprint and by Envoy Gateway through a `ReferenceGrant`. It comes
  from [Scaleway](#secrets). An application that is its own OIDC client has a Secret
  in its namespace that reads the same entry.
- **Bookjar is its own OIDC client**, so its public route has no login at the
  gateway. That login needs a page load, which an installed web application does
  not do in the background, and its session lasts 12 hours. Bookjar works offline.
- **Bookjar checks the group too**, in the token. An authentik application that
  loses its group binding is open to every user, without any warning.
- **Bookjar gives each authentik user a library**, and recognises them by the `sub` of
  the token. authentik derives it from the user and from its own installation, so a
  user created again, or an authentik installed without its database, is someone
  else to Bookjar. The runbook
  [gives a library to another account](docs/restore-bookjar.md#give-a-library-to-an-account).
- **WodTrack is its own OIDC client too**, and checks the group in the token. It
  recognises an account by its email address at the first login, then by the `sub`.
  It has no password login.
- **Bookjar and WodTrack ask authentik every hour of use whether a session may go
  on**, with a refresh token. authentik refuses for a disabled user, and otherwise
  gives the groups of the moment, which the application checks itself. A session goes
  on while authentik does not answer. A refresh token is replaced each time, and lasts
  as long as the clients of
  [blueprints.yaml](manifests/authentik/authentik/blueprints.yaml) say: after that
  time without use, one logs in again.
- **Bookjar and WodTrack reach authentik by `auth.basget.io`**, whose traffic leaves
  the cluster and comes back through the router: the address in the tokens has to be
  the one they asked. When that path fails, nobody can log in to them, and open
  sessions go on.
- **PostgreSQL also holds the cache, the sessions and the task queue**, so
  authentik is down when its database is, and there is no other store to run.

### Limitations of the login

- A passkey is bound to the host name it was created on: one enrolled on
  `auth.basget.io` is not usable on `auth.newgamer.lan`. A TOTP code works on
  both.
- The second factor is not remembered when it has just been added, nor after a
  passkey login: the next of Grafana, Argo CD, `files.basget.io` or a password login
  asks for it once.
- Several Grafana tabs that go back to authentik at the same moment, such as when a
  browser restores them, share one authorization: some end on the page of another
  tab, or on `home.basget.io`.
- Users manage their account from the LAN only.
- Google and GitHub logins only work on `auth.basget.io`, the one address these
  providers send the browser back to.
- authentik cannot tell whether a Google or GitHub account has a second factor.
- The gateway's login covers the public route alone. On the LAN, an application
  is only as protected as it is by itself.
- Taking someone's access away does not close every session at once.
  [docs/access.md](docs/access.md#take-access-away) says how long each one lasts.
- A client that is not a browser, such as a mobile application calling an API,
  cannot pass the gateway's login.
- Files cannot be uploaded to authentik, which has no volume. Icons are given
  by URL.
- An authentik upgrade that changes the default login flow brings its default
  title back, until the blueprints change.

[docs/access.md](docs/access.md) says how to give and take away access. The
procedures for when authentik is down or lost are in
[docs/restore-authentik.md](docs/restore-authentik.md). The record of this choice is
[ADR 0002](docs/adr/0002-authenticate-users-with-authentik.md), and of the Google
and GitHub logins
[ADR 0004](docs/adr/0004-log-users-in-with-google-and-github.md).

## SQLite backups

Bookjar keeps everything in one SQLite file on a block volume. Litestream runs in
the same pod and replicates each write to a bucket of the Ceph object store.

```mermaid
flowchart LR
  internet["Internet client"]
  public["Gateway public"]
  subgraph pod["Bookjar pod"]
    restore["restore<br/>init container"]
    app["Bookjar"]
    backup["backup sidecar<br/>Litestream"]
  end
  pvc["block volume<br/>SQLite file"]
  rgw["Ceph RGW<br/>bookjar-backups"]

  internet -->|"HTTPS, bookjar.basget.io"| public
  public -->|"HTTP"| app
  app -->|"reads, writes"| pvc
  backup -->|"reads the WAL"| pvc
  backup -->|"S3, continuous"| rgw
  rgw -->|"S3, empty volume only"| restore
  restore --> pvc
```

- **One pod, stopped before the next one starts**, because SQLite takes a single
  writer. The volume is `ReadWriteOncePod`, so a second pod cannot mount it. When
  a node is lost, its pod has to be removed by hand first.
- **An empty volume is filled from the bucket before the application starts.** If
  the bucket does not answer, the pod waits: an empty library would look like a
  data loss. A bucket that answers without a backup starts a new library, as on
  the first deployment. With a database already on the volume, the bucket is not
  needed to start.
- **`backup` is a sidecar init container**, so it stops after the application and
  ships its last writes.
- **Any point of the last 30 days can be restored**, from daily snapshots and the
  changes in between. The procedures are in
  [docs/restore-bookjar.md](docs/restore-bookjar.md).
- **A `CronJob` restores the bucket every week, without the volume**, and counts the
  books, ratings and reviews. A replication that stops without an error, a backup that
  cannot be read and an expired `ghcr-pull` token all end in a check that does not pass,
  which raises an alert.
- **A restore on the volume is a job started by hand**, with the application scaled to
  zero. As an argument of the Deployment, it would run again at each restart of the pod.
  The job first restores beside the database: Litestream deletes the one in place before
  it knows whether the bucket can replace it.
- **The bucket's claim outlives the Application** (`Delete=false`). The bucket
  comes from `rook-ceph-bucket-main-retain` and survives its claim, but Rook names
  the bucket's owner after the UID of the claim and refuses to give the bucket to
  a new one: with its claim gone, the application could not start again.
- **The application trusts `X-Forwarded-For` from the whole pod CIDR**, because the
  gateway's pods have no fixed address. That is safe only with its
  `NetworkPolicy`, which lets no pod but those of the `public` Gateway in: any
  other one could state the address a login is logged with.
- **Three Secrets come from [Scaleway](#secrets)**: `oidc-bookjar` (`client-secret`,
  the same entry as in `authentik`), `ghcr-pull`, which pulls the private image, and
  `google-books` (`api-key`), the only one the application can start without: it is
  used to look for missing summaries.

### Limitations of the SQLite backups

- The bucket and the volume live in the same Ceph cluster. The backup covers a
  lost volume, a bad migration or a mistake. The loss of Ceph or of the site is
  covered by the [off-site backups](#off-site-backups), which are up to a day old.
- Deleting the namespace deletes the volume and the bucket's claim. The objects
  stay in Ceph, out of the application's reach.
- In both cases, the way back is the off-site backup, or a file exported from the
  application and kept elsewhere.

## File access

SFTPGo gives read and write access to files of the NAS, from a browser or an SFTP
client. There is one instance per audience:

| | `sftpgo` | `sftpgo-files` |
| --- | --- | --- |
| Files | the directory of polohouse | every NFS share of both NAS |
| authentik group | `polohouse-users` | `files-users` |
| Web client | `polodrive.basget.io` | `files.basget.io` |
| Administration | `sftpgo.newgamer.lan` | `sftpgo-files.newgamer.lan` |
| SFTP | from the Internet | from the LAN |

```mermaid
flowchart LR
  browser["Browser"]
  client["SFTP client"]
  admin["Administrator, on the LAN"]
  subgraph cluster["cluster"]
    public["Gateway public"]
    homelab["Gateway homelab"]
    sftpgo["SFTPGo"]
    authentik["authentik"]
  end
  nas["NAS"]

  browser -->|"HTTPS"| public -->|"web client, port 8080"| sftpgo
  client -->|"SFTP, own address"| sftpgo
  admin -->|"HTTP"| homelab -->|"administration, port 8081"| sftpgo
  sftpgo -->|"OIDC, HTTPS"| authentik
  sftpgo -->|"NFS"| nas
```

- **An instance mounts only the files of its audience.** A flaw or a mistake in the
  one of polohouse cannot reach the rest of the NAS. They share their settings, in
  [base/values.yaml](values/media-management/sftpgo/base/values.yaml), and the rule
  that creates accounts, a ConfigMap of the `sftpgo` application. Accounts,
  Secrets and state are separate.
- **SFTPGo is its own OIDC client**, so its public route has no login at the
  gateway. The gateway's login would come on top of SFTPGo's own, which
  it needs to know whose files to show.
- **The public port carries the web client alone.** Its only login is authentik.
  The administration listens on another port, which only the LAN route reaches,
  and the REST API is off.
- **SFTP does not go through authentik**, which a file transfer client cannot
  use. It takes the password or the SSH key of the SFTPGo account. An address
  that keeps failing is banned for 30 minutes, which relies on the Service
  preserving the client address.
- **An SFTPGo account is not a system account.** It has no shell and no port
  forwarding, and sees nothing outside its home directory.
- **An account is created by the first web login**, with the username of its
  authentik user and the shared directory as its home. An event rule of SFTPGo
  does it, loaded at each start from
  [init.json](manifests/media-management/sftpgo/init.json). It never changes an
  account that exists.
- **A new account has no password.** Its user adds an SSH key to it from the web
  client. An administrator can set a password instead.
- **The process runs with the UID that owns the files on the NAS**, 1001 for
  polohouse and 1000 for the rest.
- **The state is one file on a volume**, next to the SSH host keys, so there is a
  single replica.
- **Two Secrets per instance** come from [Scaleway](#secrets):
  `<instance>-admin` (`password`) and `oidc-<instance>` (`client-secret`). The
  password is only read when the database is empty.

### Limitations of the file access

- SFTPGo reads authentik's configuration when it starts, and stops if it cannot:
  started while authentik is down, it serves nothing, SFTP included. Once
  started, SFTP does not depend on authentik.
- An instance starts only if all its shares can be mounted: with one NAS down,
  `sftpgo-files` does not restart.
- Removing someone from the authentik group closes the web access only. SFTP is
  closed by disabling the SFTPGo account. Deleting it is not enough while the user
  is still in the group: the next web login creates it again.

The record of this choice is
[ADR 0005](docs/adr/0005-share-files-with-sftpgo.md).

## Plex

`plex-polohouse` serves the films and series of polohouse, from the same directory
of the NAS as its Deluge and its SFTPGo.

```mermaid
flowchart LR
  client["Plex application"]
  plextv["plex.tv"]
  subgraph cluster["cluster"]
    public["Gateway public"]
    plex["Plex"]
  end
  nas["NAS"]

  plex -->|"publishes its address"| plextv
  client -->|"account, address of the server"| plextv
  client -->|"HTTPS, poloplex.basget.io"| public -->|"port 32400"| plex
  plex -->|"NFS"| nas
```

- **Its login is the Plex account**, not authentik: the applications of
  televisions and phones cannot go through the gateway's login page. Plex reads the
  client address from `X-Forwarded-For`, so it treats nobody coming through the
  gateway as a local client.
- **It is reached through the `public` Gateway**, whose address Plex gives to its
  applications as a custom server access URL. Plex's own remote access is off: it
  asks the router for a port over UPnP, which does not work from a pod.
- **The share is mounted on `/home/bigphii/data`**, the path the library knows its
  files by. Elsewhere, Plex would add them again without their history.
- **The volume holds the identity of the server**, next to the library and the
  watch history. Started on an empty one, Plex is another server, which no account
  owns.
- **Video is converted on the CPU**: the nodes have no GPU.
- **New files show up at the next periodic scan.** NFS does not notify Plex of what
  another client writes.

## PostgreSQL backups

Every PostgreSQL database runs as a CloudNativePG `Cluster`. Each one ships its
WAL continuously and a daily base backup to its own bucket in the Ceph object
store, which gives point-in-time recovery over the retention window.

```mermaid
flowchart LR
  subgraph ns["application namespace"]
    pg["Cluster<br/>(postgres + barman-cloud sidecar)"]
    sb["ScheduledBackup"]
    os["ObjectStore"]
    obc["ObjectBucketClaim"]
    sec["Secret + ConfigMap<br/>(generated by Rook)"]
  end
  plugin["plugin-barman-cloud<br/>(cnpg-system)"]
  rgw["Ceph RGW<br/>rook-ceph-rgw-main"]

  sb -->|triggers| pg
  plugin -->|injects sidecar, reads| os
  os -->|credentials by reference| sec
  obc -->|provisions| sec
  obc -->|bucket| rgw
  pg -->|WAL + base backups| rgw
```

### Components

- **`plugin-barman-cloud`** ([applications/cnpg-system/plugin-barman-cloud.yaml](applications/cnpg-system/plugin-barman-cloud.yaml))
  runs beside the operator in `cnpg-system`. It owns the `ObjectStore` CRD
  and injects the `plugin-barman-cloud` sidecar into every instance pod of a
  `Cluster` that lists it in `spec.plugins`. The sidecar runs
  `barman-cloud-wal-archive`, `barman-cloud-backup` and the retention
  cleanup; the plugin Deployment itself moves no data.
- **One `ObjectBucketClaim` per database**, named `<cluster>-backups`, with a
  fixed `bucketName` of the same name. Rook creates the bucket, a dedicated RGW
  user, and a `Secret` and `ConfigMap` of that name in the claim's namespace.
- **One `ObjectStore` per database**, also `<cluster>-backups`, pointing at
  that bucket and reading the access keys from the Rook `Secret` by reference.
  It holds the retention policy, the compression settings and the sidecar's
  resources.
- **One `ScheduledBackup` per database**, `<cluster>-daily`.

All four live next to the `Cluster` in its application's `manifests/`
directory, so a database and its backups are synced, reviewed and removed
together. An application chart that brings its own `Cluster` has it disabled when
it cannot configure the plugin: wodtrack reads its connection URL from the
`wodtrack-pg-app` Secret that the operator generates.

### Design decisions

- **The Barman Cloud plugin, not `spec.backup.barmanObjectStore`.** The
  in-tree Barman Cloud support is deprecated since CloudNativePG 1.26 and
  removed in 1.32; the plugin is the supported path from 1.30 on, with the same
  `barman-cloud` tooling and the same object layout underneath.
- **A bucket and a credential per database, not a shared bucket.** Each RGW
  user can read and delete only its own database's backups, a restore points at
  one bucket with no prefix to get right, and removing one database's backups
  is deleting one bucket.
- **Buckets come from `rook-ceph-bucket-main-retain`.** The shared
  `rook-ceph-bucket-main` class deletes the bucket with its claim, so deleting
  an application or its namespace would take the database and every copy of it
  in one step. With `Retain`, the bucket and its objects survive the claim
  and are removed by hand.
- **Sync waves order the pieces inside one Application.** The claim and the
  `ObjectStore` are in wave `-1`: Argo CD waits for the claim to be `Bound`
  (its built-in health check) before it touches the `Cluster`, so the sidecar
  never starts without credentials. The `ScheduledBackup` is in wave `1`,
  after the `Cluster` is healthy again, and its `immediate: true` first backup
  then runs against a working WAL archive.
- **Retention is a 30-day recovery window**, enforced by the sidecar
  (`barman-cloud-backup-delete`): any point in the last 30 days is
  recoverable, and the newest base backup older than that is kept as its
  starting point.
- **`zstd` for the WAL, `gzip` for base backups.** CloudNativePG forces a WAL
  switch every 5 minutes (`archive_timeout`) when something was written, so a
  database that is barely used still ships up to 288 mostly-empty 16 MiB segments
  a day: they need a cheap codec, and `zstd` shrinks them to next to nothing. A
  base backup runs once a night, where `gzip`'s slower compression costs nothing
  and buys a better ratio and the fastest restore of the codecs Barman documents.
- **Schedules are staggered 15 minutes apart from 02:00 UTC**, so the base
  backups do not all hit RGW at once.

### Invariants

- The `ObjectStore`'s `destinationPath` and the claim's `bucketName` name the
  same bucket. The bucket name is fixed rather than generated because the
  `ObjectStore` cannot read it from the claim's `ConfigMap`.
- `serverName` is left unset: the backups of a `Cluster` sit under
  `s3://<cluster>-backups/<cluster>/`, which is what a recovery's
  `externalClusters` entry expects by default. Only a restored `Cluster` sets it,
  because it refuses to archive where backups already are.
- A backup is only readable by the PostgreSQL major that wrote it, so a major
  upgrade is never automatic.
- The plugin must be installed before any `ObjectStore` or `Cluster` that
  references it is synced: the CRD comes with it.

### Limitations

- A backup lives in the same Ceph cluster as the database it protects. It
  covers a lost volume, a bad migration or a dropped table. The loss of the Ceph
  cluster is covered by the [off-site backups](#off-site-backups), which are up to
  a day old.

## Off-site backups

Every night, VolSync sends the data to a bucket at Scaleway, in Paris, with restic.
It covers the loss of Ceph or of the site.

```mermaid
flowchart LR
  subgraph cluster["cluster"]
    pg["PostgreSQL<br/>Cluster"]
    dump["CronJob<br/>pg_dump"]
    dumpvol["dump volume"]
    appvol["volume of an application"]
    clone["clone of the volume"]
    mover["VolSync mover<br/>restic"]
  end
  bucket["Scaleway bucket"]

  pg --> dump --> dumpvol --> mover
  appvol -->|"Ceph clone"| clone --> mover
  mover -->|"S3, encrypted"| bucket
```

- **One `ReplicationSource` per volume**, next to the manifests of its application.
  It holds the schedule and the retention.
- **The volume of an application is cloned first**, so restic reads a state frozen
  at one instant while the application keeps writing. SQLite recovers from such a
  copy as it does from a power cut. Ceph clones a volume without a
  `VolumeSnapshotClass`.
- **A volume is sent whole**, with the posters and caches that its application could
  download again. VolSync only leaves out a directory that holds a `CACHEDIR.TAG` file,
  which would have to be written into the volume of each application.
- **The backup runs as the user that owns the files**, without any privilege. The
  `fsGroup` opens the rest of the clone to it, such as the files that the VPN of Deluge
  writes as root.
- **A PostgreSQL database is dumped, not copied from its volume.** Which volume
  belongs to the primary changes with each failover. A dump also depends neither on
  Barman nor on the PostgreSQL major. It is not compressed, so that restic only
  sends what changed.
- **Each backup is limited to two processors, to keep its memory low.** restic runs
  as many tasks at once as it sees processors. With the 56 of a node, it can go over its
  1 GiB of memory and be killed.
- **The backups in Ceph stay the first choice.** They are more recent, and go back
  to any point in time. The databases do not write to the remote bucket themselves:
  one that cannot archive its WAL keeps it until its volume is full.
- **The key of the cluster cannot destroy a backup.** The bucket keeps every version
  of an object, and the key may delete an object, which hides it, but not a
  version. A rule of the bucket removes hidden versions after 30 days, which is how
  long a wrong deletion can be undone.
- **Alerts cover what VolSync reports as a success.** When a dump fails, it sends the one
  of the night before again. When a repository has disappeared from the bucket, it
  creates an empty one. Both are read from the logs, and a late backup from the metrics
  of VolSync. The rule on dumps names each database, or one that never had a dump would
  go unnoticed.
- **One Secret per volume** is created by hand, `offsite-<name>`. It holds the
  address of the repository, the restic password and a key, limited to the prefix of
  its namespace in the bucket. The commands are in
  [docs/restore-offsite.md](docs/restore-offsite.md#set-up-the-bucket).

### Limitations of the off-site backups

- The restic password is in Scaleway Secret Manager, in the same account as the bucket.
  Without it, the backups cannot be read.
- The disks of the virtual machines, the key of the internal CA and the
  Secrets created by hand are not backed up. What their loss
  costs is in [docs/new-cluster.md](docs/new-cluster.md#what-does-not-come-back).
- The keys of a namespace all open the same prefix. In `media-management` and
  `downloads`, the key of one application can read and hide the backups of the others,
  and the restic password is the same for all.
- An alert on a late backup comes one to two days after the last good one: VolSync only
  counts a backup as late once the next one was due.
- VolSync also runs as soon as a `ReplicationSource` is created. On a rebuilt
  cluster, the latest backup can therefore be the one of an empty application.

The record of this choice is
[ADR 0006](docs/adr/0006-back-up-off-site-with-volsync.md).
