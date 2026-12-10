//! Sample envex Wasm middleware. Configuration (JSON, set per route in
//! envex): `{"header": "x-wasm", "value": "hello"}`; adds that request
//! header. With `"deny": true` it answers 403 instead.

use proxy_wasm::traits::{Context, HttpContext, RootContext};
use proxy_wasm::types::{Action, ContextType, LogLevel};
use serde::Deserialize;

#[derive(Clone, Default, Deserialize)]
struct Config {
    #[serde(default = "default_header")]
    header: String,
    #[serde(default)]
    value: String,
    #[serde(default)]
    deny: bool,
}

fn default_header() -> String {
    "x-wasm".into()
}

proxy_wasm::main! {{
    proxy_wasm::set_log_level(LogLevel::Info);
    proxy_wasm::set_root_context(|_| -> Box<dyn RootContext> { Box::new(Root::default()) });
}}

#[derive(Default)]
struct Root {
    config: Config,
}

impl Context for Root {}

impl RootContext for Root {
    fn on_configure(&mut self, _size: usize) -> bool {
        match self.get_plugin_configuration() {
            Some(bytes) => match serde_json::from_slice(&bytes) {
                Ok(c) => {
                    self.config = c;
                    true
                }
                Err(_) => false, // a bad configuration fails the plugin (fail-closed)
            },
            None => true,
        }
    }

    fn create_http_context(&self, _id: u32) -> Option<Box<dyn HttpContext>> {
        Some(Box::new(Request { config: self.config.clone() }))
    }

    fn get_type(&self) -> Option<ContextType> {
        Some(ContextType::HttpContext)
    }
}

struct Request {
    config: Config,
}

impl Context for Request {}

impl HttpContext for Request {
    fn on_http_request_headers(&mut self, _n: usize, _eos: bool) -> Action {
        if self.config.deny {
            self.send_http_response(403, vec![("content-type", "text/plain")], Some(b"denied by wasm\n"));
            return Action::Pause;
        }
        self.set_http_request_header(&self.config.header, Some(&self.config.value));
        Action::Continue
    }
}
