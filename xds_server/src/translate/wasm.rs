//! Wasm middleware (`ir::WasmCall`): proxy-wasm plugins run per route.
//!
//! Envoy's Wasm filter has no per-route configuration, so each slot in the
//! chain is a composite filter behind a matcher (ExtensionWithMatcher); a
//! route sets a slot's matcher to "run this plugin with this
//! configuration" (ExtensionWithMatcherPerRoute). Routes that don't set a
//! slot pass through it untouched. Up to SLOTS plugins per route, in order.

use envoy_types::pb::envoy::config::core::v3::{
    AsyncDataSource, DataSource, TypedExtensionConfig, async_data_source, data_source,
};
use envoy_types::pb::envoy::extensions::common::matching::v3::{
    ExtensionWithMatcher, ExtensionWithMatcherPerRoute,
};
use envoy_types::pb::envoy::extensions::filters::http::composite::v3::{
    Composite, ExecuteFilterAction,
};
use envoy_types::pb::envoy::extensions::filters::http::wasm::v3::Wasm;
use envoy_types::pb::envoy::extensions::wasm::v3::{
    FailurePolicy, PluginConfig, VmConfig, plugin_config,
};
use envoy_types::pb::google::protobuf::{Any, StringValue};
use envoy_types::pb::xds::core::v3::TypedExtensionConfig as XdsTypedExtensionConfig;
use envoy_types::pb::xds::r#type::matcher::v3::{
    Matcher,
    matcher::{OnMatch, on_match},
};
use envoy_types::util::pack_any;

use crate::ir;

/// Wasm plugins a route may run.
pub const SLOTS: usize = 4;
/// Where the modules are, inside Envoy's container (deploy/wasm).
pub const MODULE_DIR: &str = "/etc/envex/wasm";

pub fn slot_name(i: usize) -> String {
    format!("envex.wasm.{}", i + 1)
}

/// An empty slot for the chain: does nothing until a route fills it.
pub fn slot() -> ExtensionWithMatcher {
    msg!(ExtensionWithMatcher {
        extension_config: Some(msg!(TypedExtensionConfig {
            name: "composite".into(),
            typed_config: Some(pack_any(Composite::default())),
        })),
    })
}

/// A route's per-route config for one slot: run this plugin.
pub fn per_route(call: &ir::WasmCall) -> Any {
    let plugin = msg!(PluginConfig {
        name: call.name.clone(),
        vm: Some(plugin_config::Vm::VmConfig(msg!(VmConfig {
            // Same module, same VM: plugins share it.
            vm_id: call.module.clone(),
            runtime: "envoy.wasm.runtime.v8".into(),
            code: Some(msg!(AsyncDataSource {
                specifier: Some(async_data_source::Specifier::Local(msg!(DataSource {
                    specifier: Some(data_source::Specifier::Filename(format!(
                        "{MODULE_DIR}/{}",
                        call.module
                    ))),
                }))),
            })),
        }))),
        configuration: (!call.config.is_empty()).then(|| {
            pack_any(msg!(StringValue {
                value: call.config.clone()
            }))
        }),
        failure_policy: if call.fail_open {
            FailurePolicy::FailOpen
        } else {
            FailurePolicy::FailClosed
        } as i32,
    });
    let run = msg!(ExecuteFilterAction {
        typed_config: Some(msg!(TypedExtensionConfig {
            name: call.name.clone(),
            typed_config: Some(pack_any(msg!(Wasm {
                config: Some(plugin)
            }))),
        })),
    });
    pack_any(msg!(ExtensionWithMatcherPerRoute {
        xds_matcher: Some(msg!(Matcher {
            on_no_match: Some(Box::new(msg!(OnMatch {
                on_match: Some(on_match::OnMatch::Action(msg!(XdsTypedExtensionConfig {
                    name: "run".into(),
                    typed_config: Some(pack_any(run)),
                }))),
            }))),
        })),
    }))
}
