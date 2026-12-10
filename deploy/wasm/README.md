# Wasm middleware modules

Put `.wasm` files here (proxy-wasm plugins, e.g. built with the Rust
`proxy-wasm` crate for `wasm32-unknown-unknown`). Envoy and the control plane
both see this directory read-only at `/etc/envex/wasm`; middleware refer to a
module by file name:

```yaml
middlewares:
  greet:
    wasm: add_header.wasm
    config: { header: x-greeting, value: hello }
```

`examples/wasm/add-header` is a small example (source and a built module).
`*.wasm` files here are gitignored and `just deploy` leaves them alone.
