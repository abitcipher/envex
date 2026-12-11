# Kubernetes

envex також є ingress-контролером для Kubernetes: він обслуговує ресурси
Ingress і Gateway API тим самим Envoy, з тими самими параметрами й
консоллю, що й у Docker. Ця сторінка — короткий вступ;
[посібник з Kubernetes](../KUBERNETES.md) (англійською) описує все.

## Встановлення

```sh
helm install envex deploy/helm/envex -n envex --create-namespace \
  --set domain=example.com
```

Чарт (у вихідному коді, `deploy/helm/envex`) використовує випускні образи
envex. Відкрийте консоль так:

```sh
kubectl -n envex port-forward deployment/envex 4000
```

## Ingress

Дайте Ingress клас `envex`. Параметри маршрутів — ті самі назви `edge.*`,
що й мітки Docker, у вигляді анотацій:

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

Коли встановлено CRD для Gateway API (навіть після запуску envex), envex
обслуговує **HTTPRoute**, **GRPCRoute**, **TLSRoute**, **TCPRoute** і
**UDPRoute**, приєднані до шлюзів (Gateway) класу GatewayClass `envex`, зі
зіставленнями, вагами, фільтрами та ReferenceGrant, і записує їхній стан:
`kubectl describe httproute shop` скаже, чому маршрут не обслуговується.

## Що envex може робити в кластері

envex читає кластер і записує лише стан. Два параметри потребують ширшого
доступу: сертифікати з TLS Secret (`tls.secrets`) і запис стану Ingress
(`ingressAddress`). Усі значення чарта — в
[посібнику з Kubernetes](../KUBERNETES.md).

Далі: [експлуатація](operations.md).
