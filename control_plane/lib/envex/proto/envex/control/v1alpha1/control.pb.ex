defmodule Envex.Control.V1alpha1.EntrypointProtocol do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "envex.control.v1alpha1.EntrypointProtocol",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:ENTRYPOINT_PROTOCOL_UNSPECIFIED, 0)
  field(:ENTRYPOINT_PROTOCOL_HTTP, 1)
  field(:ENTRYPOINT_PROTOCOL_HTTPS, 2)
end

defmodule Envex.Control.V1alpha1.UpstreamProtocol do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "envex.control.v1alpha1.UpstreamProtocol",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:UPSTREAM_PROTOCOL_UNSPECIFIED, 0)
  field(:UPSTREAM_PROTOCOL_HTTP1, 1)
  field(:UPSTREAM_PROTOCOL_H2C, 2)
  field(:UPSTREAM_PROTOCOL_GRPC, 3)
end

defmodule Envex.Control.V1alpha1.LbPolicy do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "envex.control.v1alpha1.LbPolicy",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:LB_POLICY_UNSPECIFIED, 0)
  field(:LB_POLICY_ROUND_ROBIN, 1)
  field(:LB_POLICY_LEAST_REQUEST, 2)
  field(:LB_POLICY_RANDOM, 3)
end

defmodule Envex.Control.V1alpha1.EndpointHealth do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "envex.control.v1alpha1.EndpointHealth",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:ENDPOINT_HEALTH_UNSPECIFIED, 0)
  field(:ENDPOINT_HEALTH_HEALTHY, 1)
  field(:ENDPOINT_HEALTH_UNHEALTHY, 2)
  field(:ENDPOINT_HEALTH_DRAINING, 3)
end

defmodule Envex.Control.V1alpha1.Snapshot do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Snapshot",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:generation, 1, type: :uint64)
  field(:entrypoints, 2, repeated: true, type: Envex.Control.V1alpha1.Entrypoint)
  field(:services, 3, repeated: true, type: Envex.Control.V1alpha1.Service)
  field(:routes, 4, repeated: true, type: Envex.Control.V1alpha1.Route)
  field(:certificates, 5, repeated: true, type: Envex.Control.V1alpha1.Certificate)
  field(:challenges, 6, repeated: true, type: Envex.Control.V1alpha1.HttpChallenge)

  field(:tcp_routes, 7,
    repeated: true,
    type: Envex.Control.V1alpha1.TcpRoute,
    json_name: "tcpRoutes"
  )

  field(:remote, 8, type: Envex.Control.V1alpha1.RemoteAccess)
  field(:local_server, 9, type: :string, json_name: "localServer")
  field(:tunnel, 10, type: Envex.Control.V1alpha1.Tunnel)
  field(:tunnel_view, 11, type: Envex.Control.V1alpha1.TunnelView, json_name: "tunnelView")

  field(:udp_routes, 12,
    repeated: true,
    type: Envex.Control.V1alpha1.UdpRoute,
    json_name: "udpRoutes"
  )
end

defmodule Envex.Control.V1alpha1.Tunnel do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Tunnel",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:port, 1, type: :uint32)
  field(:servers, 2, repeated: true, type: Envex.Control.V1alpha1.TunnelPeer)
end

defmodule Envex.Control.V1alpha1.TunnelPeer do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.TunnelPeer",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:server, 1, type: :string)
  field(:address, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.TunnelView do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.TunnelView",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:port, 1, type: :uint32)
  field(:sources, 2, repeated: true, type: :string)
  field(:targets, 3, repeated: true, type: Envex.Control.V1alpha1.TunnelTarget)
end

defmodule Envex.Control.V1alpha1.TunnelTarget do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.TunnelTarget",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:service, 1, type: :string)
  field(:cluster, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.RemoteAccess do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RemoteAccess",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:ca_pem, 1, type: :string, json_name: "caPem")
  field(:server_cert_pem, 2, type: :string, json_name: "serverCertPem")
  field(:server_key_pem, 3, type: :string, json_name: "serverKeyPem")
  field(:servers, 4, repeated: true, type: Envex.Control.V1alpha1.RemoteServer)
end

defmodule Envex.Control.V1alpha1.RemoteServer do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RemoteServer",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:cert_sha256, 2, type: :string, json_name: "certSha256")
end

defmodule Envex.Control.V1alpha1.TcpRoute do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.TcpRoute",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:port, 2, type: :uint32)
  field(:service, 3, type: :string)
  field(:ip_allow, 4, repeated: true, type: :string, json_name: "ipAllow")
  field(:public, 5, type: :bool)
  field(:origin, 6, type: Envex.Control.V1alpha1.Origin)
  field(:servers, 7, repeated: true, type: :string)
  field(:sni_hosts, 8, repeated: true, type: :string, json_name: "sniHosts")
end

defmodule Envex.Control.V1alpha1.UdpRoute do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.UdpRoute",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:port, 2, type: :uint32)
  field(:service, 3, type: :string)
  field(:ip_allow, 4, repeated: true, type: :string, json_name: "ipAllow")
  field(:public, 5, type: :bool)
  field(:origin, 6, type: Envex.Control.V1alpha1.Origin)
  field(:servers, 7, repeated: true, type: :string)
  field(:idle_timeout_ms, 8, type: :uint32, json_name: "idleTimeoutMs")
end

defmodule Envex.Control.V1alpha1.Entrypoint do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Entrypoint",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:address, 2, type: :string)
  field(:port, 3, type: :uint32)
  field(:protocol, 4, type: Envex.Control.V1alpha1.EntrypointProtocol, enum: true)
end

defmodule Envex.Control.V1alpha1.Service do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Service",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:protocol, 2, type: Envex.Control.V1alpha1.UpstreamProtocol, enum: true)
  field(:lb_policy, 3, type: Envex.Control.V1alpha1.LbPolicy, json_name: "lbPolicy", enum: true)
  field(:connect_timeout_ms, 4, type: :uint32, json_name: "connectTimeoutMs")
  field(:health_check, 5, type: Envex.Control.V1alpha1.HealthCheck, json_name: "healthCheck")
  field(:endpoints, 6, repeated: true, type: Envex.Control.V1alpha1.Endpoint)
  field(:origin, 7, type: Envex.Control.V1alpha1.Origin)
  field(:upstream_tls, 8, type: Envex.Control.V1alpha1.UpstreamTls, json_name: "upstreamTls")
end

defmodule Envex.Control.V1alpha1.UpstreamTls do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.UpstreamTls",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:sni, 1, type: :string)
  field(:insecure, 2, type: :bool)
end

defmodule Envex.Control.V1alpha1.HealthCheck do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.HealthCheck",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:http_path, 1, type: :string, json_name: "httpPath")
  field(:interval_ms, 2, type: :uint32, json_name: "intervalMs")
  field(:timeout_ms, 3, type: :uint32, json_name: "timeoutMs")
  field(:unhealthy_threshold, 4, type: :uint32, json_name: "unhealthyThreshold")
  field(:healthy_threshold, 5, type: :uint32, json_name: "healthyThreshold")
end

defmodule Envex.Control.V1alpha1.Endpoint do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Endpoint",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:address, 1, type: :string)
  field(:port, 2, type: :uint32)
  field(:health, 3, type: Envex.Control.V1alpha1.EndpointHealth, enum: true)
  field(:weight, 4, type: :uint32)
  field(:origin, 5, type: Envex.Control.V1alpha1.Origin)
  field(:server, 6, type: :string)
  field(:priority, 7, type: :uint32)
  field(:tunnel, 8, type: :bool)
end

defmodule Envex.Control.V1alpha1.PathMatch do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.PathMatch",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof(:kind, 0)

  field(:prefix, 1, type: :string, oneof: 0)
  field(:exact, 2, type: :string, oneof: 0)
  field(:regex, 3, type: :string, oneof: 0)
end

defmodule Envex.Control.V1alpha1.Route do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Route",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:hosts, 2, repeated: true, type: :string)
  field(:path, 3, type: Envex.Control.V1alpha1.PathMatch)
  field(:service, 4, type: :string)
  field(:entrypoints, 5, repeated: true, type: :string)
  field(:priority, 6, type: :int32)
  field(:strip_prefix, 7, type: :bool, json_name: "stripPrefix")
  field(:timeout_ms, 8, type: :uint32, json_name: "timeoutMs")
  field(:https_redirect, 9, type: :bool, json_name: "httpsRedirect")
  field(:certificate, 10, type: :string)
  field(:origin, 11, type: Envex.Control.V1alpha1.Origin)
  field(:policy, 12, type: Envex.Control.V1alpha1.RoutePolicy)
  field(:host_rewrite, 13, type: :string, json_name: "hostRewrite")
  field(:path_rewrite, 14, type: :string, json_name: "pathRewrite")
  field(:redirect, 15, type: Envex.Control.V1alpha1.Redirect)
  field(:lua_script, 16, type: :string, json_name: "luaScript")
  field(:middlewares, 17, repeated: true, type: :string)
  field(:wasm, 18, repeated: true, type: Envex.Control.V1alpha1.WasmCall)
  field(:servers, 19, repeated: true, type: :string)
  field(:headers, 20, repeated: true, type: Envex.Control.V1alpha1.ValueMatch)
  field(:query, 21, repeated: true, type: Envex.Control.V1alpha1.ValueMatch)
  field(:method, 22, type: :string)
  field(:mirrors, 23, repeated: true, type: Envex.Control.V1alpha1.RouteMirror)
end

defmodule Envex.Control.V1alpha1.RouteMirror do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RouteMirror",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:service, 1, type: :string)
  field(:percent, 2, type: :uint32)
end

defmodule Envex.Control.V1alpha1.ValueMatch do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ValueMatch",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:value, 2, type: :string)
  field(:regex, 3, type: :bool)
end

defmodule Envex.Control.V1alpha1.WasmCall do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.WasmCall",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:module, 2, type: :string)
  field(:config, 3, type: :string)
  field(:fail_open, 4, type: :bool, json_name: "failOpen")
end

defmodule Envex.Control.V1alpha1.Redirect do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Redirect",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:scheme, 1, type: :string)
  field(:host, 2, type: :string)
  field(:port, 3, type: :uint32)
  field(:path, 4, type: :string)
  field(:code, 5, type: :uint32)
  field(:prefix, 6, type: :string)
end

defmodule Envex.Control.V1alpha1.RoutePolicy do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RoutePolicy",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:request_headers_set, 1,
    repeated: true,
    type: Envex.Control.V1alpha1.HeaderValue,
    json_name: "requestHeadersSet"
  )

  field(:request_headers_remove, 2,
    repeated: true,
    type: :string,
    json_name: "requestHeadersRemove"
  )

  field(:response_headers_set, 3,
    repeated: true,
    type: Envex.Control.V1alpha1.HeaderValue,
    json_name: "responseHeadersSet"
  )

  field(:response_headers_remove, 4,
    repeated: true,
    type: :string,
    json_name: "responseHeadersRemove"
  )

  field(:ip_allow, 5, type: Envex.Control.V1alpha1.IpAllow, json_name: "ipAllow")
  field(:cors, 6, type: Envex.Control.V1alpha1.Cors)
  field(:rate_limit, 7, type: Envex.Control.V1alpha1.RateLimit, json_name: "rateLimit")
  field(:compress, 8, type: :bool)
  field(:retries, 9, type: :uint32)
  field(:basic_auth, 10, type: Envex.Control.V1alpha1.BasicAuth, json_name: "basicAuth")
  field(:forward_auth, 11, type: Envex.Control.V1alpha1.ForwardAuth, json_name: "forwardAuth")

  field(:query_set, 12,
    repeated: true,
    type: Envex.Control.V1alpha1.HeaderValue,
    json_name: "querySet"
  )

  field(:query_remove, 13, repeated: true, type: :string, json_name: "queryRemove")
end

defmodule Envex.Control.V1alpha1.ForwardAuth do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ForwardAuth",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:url, 1, type: :string)
  field(:response_headers, 2, repeated: true, type: :string, json_name: "responseHeaders")
  field(:timeout_ms, 3, type: :uint32, json_name: "timeoutMs")
end

defmodule Envex.Control.V1alpha1.BasicAuth do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.BasicAuth",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:realm, 1, type: :string)
  field(:users, 2, repeated: true, type: Envex.Control.V1alpha1.BasicAuthUser)
end

defmodule Envex.Control.V1alpha1.BasicAuthUser do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.BasicAuthUser",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:hash, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.HeaderValue do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.HeaderValue",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:value, 2, type: :string)
  field(:append, 3, type: :bool)
end

defmodule Envex.Control.V1alpha1.IpAllow do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.IpAllow",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:cidrs, 1, repeated: true, type: :string)
end

defmodule Envex.Control.V1alpha1.Cors do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Cors",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:origins, 1, repeated: true, type: :string)
  field(:methods, 2, repeated: true, type: :string)
  field(:headers, 3, repeated: true, type: :string)
  field(:expose_headers, 4, repeated: true, type: :string, json_name: "exposeHeaders")
  field(:credentials, 5, type: :bool)
  field(:max_age_s, 6, type: :uint32, json_name: "maxAgeS")
end

defmodule Envex.Control.V1alpha1.RateLimit do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RateLimit",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:requests, 1, type: :uint32)
  field(:per_seconds, 2, type: :uint32, json_name: "perSeconds")
  field(:burst, 3, type: :uint32)
end

defmodule Envex.Control.V1alpha1.Certificate do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Certificate",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof(:source, 0)

  field(:name, 1, type: :string)
  field(:sni_hosts, 2, repeated: true, type: :string, json_name: "sniHosts")
  field(:files, 3, type: Envex.Control.V1alpha1.FileCertificate, oneof: 0)
  field(:pem, 4, type: Envex.Control.V1alpha1.CertificatePem)
end

defmodule Envex.Control.V1alpha1.CertificatePem do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.CertificatePem",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:cert_chain, 1, type: :string, json_name: "certChain")
  field(:private_key, 2, type: :string, json_name: "privateKey")
end

defmodule Envex.Control.V1alpha1.FileCertificate do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.FileCertificate",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:cert_chain_path, 1, type: :string, json_name: "certChainPath")
  field(:private_key_path, 2, type: :string, json_name: "privateKeyPath")
end

defmodule Envex.Control.V1alpha1.HttpChallenge do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.HttpChallenge",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:host, 1, type: :string)
  field(:token, 2, type: :string)
  field(:key_authorization, 3, type: :string, json_name: "keyAuthorization")
end

defmodule Envex.Control.V1alpha1.Origin.AttributesEntry do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Origin.AttributesEntry",
    map: true,
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:key, 1, type: :string)
  field(:value, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.Origin do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Origin",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:provider, 1, type: :string)
  field(:ref, 2, type: :string)

  field(:attributes, 3,
    repeated: true,
    type: Envex.Control.V1alpha1.Origin.AttributesEntry,
    map: true
  )
end

defmodule Envex.Control.V1alpha1.ApplySnapshotResponse.VersionsEntry do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ApplySnapshotResponse.VersionsEntry",
    map: true,
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:key, 1, type: :string)
  field(:value, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.ApplySnapshotResponse do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ApplySnapshotResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:accepted, 1, type: :bool)
  field(:errors, 2, repeated: true, type: Envex.Control.V1alpha1.ValidationError)

  field(:versions, 3,
    repeated: true,
    type: Envex.Control.V1alpha1.ApplySnapshotResponse.VersionsEntry,
    map: true
  )

  field(:changed_types, 4, repeated: true, type: :string, json_name: "changedTypes")
end

defmodule Envex.Control.V1alpha1.ValidationError do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ValidationError",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:path, 1, type: :string)
  field(:message, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.WatchDataPlaneRequest do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.WatchDataPlaneRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Envex.Control.V1alpha1.DataPlaneEvent do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.DataPlaneEvent",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  oneof(:event, 0)

  field(:at_unix_ms, 1, type: :int64, json_name: "atUnixMs")
  field(:hello, 2, type: Envex.Control.V1alpha1.ServerHello, oneof: 0)

  field(:node_connected, 3,
    type: Envex.Control.V1alpha1.NodeConnected,
    json_name: "nodeConnected",
    oneof: 0
  )

  field(:node_disconnected, 4,
    type: Envex.Control.V1alpha1.NodeDisconnected,
    json_name: "nodeDisconnected",
    oneof: 0
  )

  field(:pushed, 5, type: Envex.Control.V1alpha1.ResourcesPushed, oneof: 0)
  field(:acked, 6, type: Envex.Control.V1alpha1.Acked, oneof: 0)
  field(:nacked, 7, type: Envex.Control.V1alpha1.Nacked, oneof: 0)
  field(:traffic, 8, type: Envex.Control.V1alpha1.TrafficTick, oneof: 0)

  field(:envoy_stats, 9,
    type: Envex.Control.V1alpha1.EnvoyStats,
    json_name: "envoyStats",
    oneof: 0
  )

  field(:agent_report, 10,
    type: Envex.Control.V1alpha1.AgentReport,
    json_name: "agentReport",
    oneof: 0
  )
end

defmodule Envex.Control.V1alpha1.ServerHello do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ServerHello",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:instance_id, 1, type: :string, json_name: "instanceId")
  field(:applied_generation, 2, type: :uint64, json_name: "appliedGeneration")
  field(:server_version, 3, type: :string, json_name: "serverVersion")
end

defmodule Envex.Control.V1alpha1.Node do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Node",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:id, 1, type: :string)
  field(:cluster, 2, type: :string)
  field(:envoy_version, 3, type: :string, json_name: "envoyVersion")
  field(:peer_address, 4, type: :string, json_name: "peerAddress")
  field(:stream_id, 5, type: :string, json_name: "streamId")
end

defmodule Envex.Control.V1alpha1.NodeConnected do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.NodeConnected",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node, 1, type: Envex.Control.V1alpha1.Node)
end

defmodule Envex.Control.V1alpha1.NodeDisconnected do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.NodeDisconnected",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node, 1, type: Envex.Control.V1alpha1.Node)
  field(:reason, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.ResourcesPushed do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ResourcesPushed",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node_id, 1, type: :string, json_name: "nodeId")
  field(:type_url, 2, type: :string, json_name: "typeUrl")
  field(:version, 3, type: :string)
  field(:nonce, 4, type: :string)
  field(:resource_count, 5, type: :uint32, json_name: "resourceCount")
  field(:generation, 6, type: :uint64)
end

defmodule Envex.Control.V1alpha1.Acked do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Acked",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node_id, 1, type: :string, json_name: "nodeId")
  field(:type_url, 2, type: :string, json_name: "typeUrl")
  field(:version, 3, type: :string)
end

defmodule Envex.Control.V1alpha1.Nacked do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.Nacked",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node_id, 1, type: :string, json_name: "nodeId")
  field(:type_url, 2, type: :string, json_name: "typeUrl")
  field(:rejected_version, 3, type: :string, json_name: "rejectedVersion")
  field(:current_version, 4, type: :string, json_name: "currentVersion")
  field(:error_code, 5, type: :int32, json_name: "errorCode")
  field(:error_message, 6, type: :string, json_name: "errorMessage")
end

defmodule Envex.Control.V1alpha1.TrafficTick do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.TrafficTick",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:window_start_unix_ms, 1, type: :int64, json_name: "windowStartUnixMs")
  field(:window_ms, 2, type: :uint32, json_name: "windowMs")
  field(:latency_bounds_ms, 3, repeated: true, type: :uint32, json_name: "latencyBoundsMs")
  field(:routes, 4, repeated: true, type: Envex.Control.V1alpha1.RouteTraffic)
  field(:samples, 5, repeated: true, type: Envex.Control.V1alpha1.RequestSample)
  field(:samples_dropped, 6, type: :uint32, json_name: "samplesDropped")
end

defmodule Envex.Control.V1alpha1.RouteTraffic do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RouteTraffic",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node_id, 1, type: :string, json_name: "nodeId")
  field(:route, 2, type: :string)
  field(:service, 3, type: :string)
  field(:requests, 4, type: :uint32)
  field(:status_classes, 5, repeated: true, type: :uint32, json_name: "statusClasses")
  field(:latency_buckets, 6, repeated: true, type: :uint32, json_name: "latencyBuckets")
  field(:latency_sum_ms, 7, type: :uint64, json_name: "latencySumMs")
  field(:bytes_received, 8, type: :uint64, json_name: "bytesReceived")
  field(:bytes_sent, 9, type: :uint64, json_name: "bytesSent")
end

defmodule Envex.Control.V1alpha1.RequestSample do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RequestSample",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:at_unix_ms, 1, type: :int64, json_name: "atUnixMs")
  field(:node_id, 2, type: :string, json_name: "nodeId")
  field(:route, 3, type: :string)
  field(:service, 4, type: :string)
  field(:method, 5, type: :string)
  field(:authority, 6, type: :string)
  field(:path, 7, type: :string)
  field(:status, 8, type: :uint32)
  field(:duration_ms, 9, type: :uint32, json_name: "durationMs")
  field(:client, 10, type: :string)
  field(:upstream, 11, type: :string)
  field(:flags, 12, type: :string)
  field(:protocol, 13, type: :string)
end

defmodule Envex.Control.V1alpha1.EnvoyStats do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.EnvoyStats",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node_id, 1, type: :string, json_name: "nodeId")
  field(:live, 2, type: :bool)
  field(:uptime_s, 3, type: :uint64, json_name: "uptimeS")
  field(:memory_allocated_bytes, 4, type: :uint64, json_name: "memoryAllocatedBytes")
  field(:downstream_cx_active, 5, type: :uint64, json_name: "downstreamCxActive")
  field(:clusters, 6, repeated: true, type: Envex.Control.V1alpha1.ClusterStats)
end

defmodule Envex.Control.V1alpha1.ClusterStats do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ClusterStats",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:healthy, 2, type: :uint32)
  field(:degraded, 3, type: :uint32)
  field(:total, 4, type: :uint32)
  field(:changes, 5, type: :uint64)
end

defmodule Envex.Control.V1alpha1.ListNodesRequest do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ListNodesRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Envex.Control.V1alpha1.NodeTypeState do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.NodeTypeState",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:type_url, 1, type: :string, json_name: "typeUrl")
  field(:acked_version, 2, type: :string, json_name: "ackedVersion")
  field(:pending_version, 3, type: :string, json_name: "pendingVersion")
  field(:nacked_version, 4, type: :string, json_name: "nackedVersion")
  field(:last_error, 5, type: :string, json_name: "lastError")
end

defmodule Envex.Control.V1alpha1.NodeStatus do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.NodeStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:node, 1, type: Envex.Control.V1alpha1.Node)
  field(:connected_at_unix_ms, 2, type: :int64, json_name: "connectedAtUnixMs")
  field(:types, 3, repeated: true, type: Envex.Control.V1alpha1.NodeTypeState)
end

defmodule Envex.Control.V1alpha1.ListNodesResponse do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ListNodesResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:nodes, 1, repeated: true, type: Envex.Control.V1alpha1.NodeStatus)
  field(:applied_generation, 2, type: :uint64, json_name: "appliedGeneration")
end

defmodule Envex.Control.V1alpha1.RenderResourcesRequest do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RenderResourcesRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:type_urls, 1, repeated: true, type: :string, json_name: "typeUrls")
end

defmodule Envex.Control.V1alpha1.RenderedResource do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RenderedResource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:type_url, 1, type: :string, json_name: "typeUrl")
  field(:name, 2, type: :string)
  field(:json, 3, type: :string)
end

defmodule Envex.Control.V1alpha1.RenderResourcesResponse.VersionsEntry do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RenderResourcesResponse.VersionsEntry",
    map: true,
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:key, 1, type: :string)
  field(:value, 2, type: :string)
end

defmodule Envex.Control.V1alpha1.RenderResourcesResponse do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.RenderResourcesResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:generation, 1, type: :uint64)

  field(:versions, 2,
    repeated: true,
    type: Envex.Control.V1alpha1.RenderResourcesResponse.VersionsEntry,
    map: true
  )

  field(:resources, 3, repeated: true, type: Envex.Control.V1alpha1.RenderedResource)
end

defmodule Envex.Control.V1alpha1.AgentReport do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.AgentReport",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:server, 1, type: :string)
  field(:containers, 2, repeated: true, type: :string)
  field(:agent_version, 3, type: :string, json_name: "agentVersion")
  field(:received_unix_ms, 4, type: :int64, json_name: "receivedUnixMs")
  field(:wasm_modules, 5, repeated: true, type: :string, json_name: "wasmModules")
end

defmodule Envex.Control.V1alpha1.AgentReportAck do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.AgentReportAck",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Envex.Control.V1alpha1.ListAgentReportsRequest do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ListAgentReportsRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Envex.Control.V1alpha1.ListAgentReportsResponse do
  @moduledoc false

  use Protobuf,
    full_name: "envex.control.v1alpha1.ListAgentReportsResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field(:reports, 1, repeated: true, type: Envex.Control.V1alpha1.AgentReport)
end

defmodule Envex.Control.V1alpha1.ControlPlane.Service do
  @moduledoc false

  use GRPC.Service,
    name: "envex.control.v1alpha1.ControlPlane",
    protoc_gen_elixir_version: "0.17.1"

  rpc(
    :ApplySnapshot,
    Envex.Control.V1alpha1.Snapshot,
    Envex.Control.V1alpha1.ApplySnapshotResponse
  )

  rpc(
    :WatchDataPlane,
    Envex.Control.V1alpha1.WatchDataPlaneRequest,
    stream(Envex.Control.V1alpha1.DataPlaneEvent)
  )

  rpc(
    :ListNodes,
    Envex.Control.V1alpha1.ListNodesRequest,
    Envex.Control.V1alpha1.ListNodesResponse
  )

  rpc(
    :ListAgentReports,
    Envex.Control.V1alpha1.ListAgentReportsRequest,
    Envex.Control.V1alpha1.ListAgentReportsResponse
  )

  rpc(
    :RenderResources,
    Envex.Control.V1alpha1.RenderResourcesRequest,
    Envex.Control.V1alpha1.RenderResourcesResponse
  )
end

defmodule Envex.Control.V1alpha1.ControlPlane.Stub do
  @moduledoc false

  use GRPC.Stub, service: Envex.Control.V1alpha1.ControlPlane.Service
end

defmodule Envex.Control.V1alpha1.Agent.Service do
  @moduledoc false

  use GRPC.Service, name: "envex.control.v1alpha1.Agent", protoc_gen_elixir_version: "0.17.1"

  rpc(:Report, Envex.Control.V1alpha1.AgentReport, Envex.Control.V1alpha1.AgentReportAck)
end

defmodule Envex.Control.V1alpha1.Agent.Stub do
  @moduledoc false

  use GRPC.Stub, service: Envex.Control.V1alpha1.Agent.Service
end
