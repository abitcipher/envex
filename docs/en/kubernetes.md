# Kubernetes

envex is also an ingress controller for Kubernetes: it serves Ingress
resources and the Gateway API with the same Envoy, options and console as
on Docker. This page is a short introduction; the
[Kubernetes guide](../KUBERNETES.md) covers everything.

## Install

```sh
helm install envex deploy/helm/envex -n envex --create-namespace \
  --set domain=example.com
```

The chart (in the source code, `deploy/helm/envex`) uses envex's release
images. Open the console with:

```sh
kubectl -n envex port-forward deployment/envex 4000
```

## Ingress

Give an Ingress the class `envex`. Route options are the same `edge.*`
names as Docker labels, as annotations:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: shop
  annotations:
    edge.ratelimit: "100/s"
    edge.policies: "office"
spec:
  ingressClassName: envex
  rules:
    - host: shop.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend: {service: {name: shop, port: {number: 80}}}
```

## Gateway API

With the Gateway API's CRDs installed (also after envex has started), envex
serves **HTTPRoute**, **GRPCRoute**, **TLSRoute**, **TCPRoute** and
**UDPRoute** attached to Gateways of the GatewayClass `envex`, with
matches, weights, filters and ReferenceGrants, and writes their status:
`kubectl describe httproute shop` tells you why a route isn't served.

## What envex may do in the cluster

envex reads the cluster and writes only status. Two options need more
access: serving certificates from TLS Secrets (`tls.secrets`), and writing
the Ingress status (`ingressAddress`). See the
[Kubernetes guide](../KUBERNETES.md) for every value of the chart.

Next: [operations](operations.md).
