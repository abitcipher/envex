//! HTTPS: certificates → SDS secrets, and a TLS listener with one filter
//! chain per certificate, chosen by SNI.
//!
//! Secrets reference PEM files on a volume shared with the local Envoy;
//! remote servers' Envoys (no such volume) get the contents instead, over
//! their mutual-TLS link (`Certificate.pem`, remote views only). A renewed certificate is written to
//! a new path, which changes the secret, so Envoy reloads it without
//! touching the listener (no dropped connections).

use envoy_types::pb::envoy::config::core::v3::{
    DataSource, TransportSocket, data_source, transport_socket,
};
use envoy_types::pb::envoy::config::listener::v3::{FilterChain, FilterChainMatch, Listener};
use envoy_types::pb::envoy::extensions::transport_sockets::tls::v3::{
    CommonTlsContext, DownstreamTlsContext, SdsSecretConfig, Secret, TlsCertificate, secret,
};
use envoy_types::util::pack_any;

use super::ads_source;
use super::listener::{bind_address, hcm_filter};
use super::tcp;
use crate::ir;

pub fn secret(c: &ir::Certificate) -> Secret {
    // A remote server's view carries the contents (it has no files).
    if let Some(pem) = &c.pem {
        return msg!(Secret {
            name: c.name.clone(),
            r#type: Some(secret::Type::TlsCertificate(msg!(TlsCertificate {
                certificate_chain: Some(inline(&pem.cert_chain)),
                private_key: Some(inline(&pem.private_key)),
            }))),
        });
    }
    let (chain, key) = match &c.source {
        Some(ir::certificate::Source::Files(f)) => {
            (f.cert_chain_path.clone(), f.private_key_path.clone())
        }
        None => unreachable!("validated: every certificate has a source"),
    };
    msg!(Secret {
        name: c.name.clone(),
        r#type: Some(secret::Type::TlsCertificate(msg!(TlsCertificate {
            certificate_chain: Some(file(chain)),
            private_key: Some(file(key)),
        }))),
    })
}

fn file(path: String) -> DataSource {
    msg!(DataSource {
        specifier: Some(data_source::Specifier::Filename(path))
    })
}

/// The HTTPS listener: a filter chain per certificate (TLS ends here), and
/// one per TLS passthrough route on this port (bytes go on encrypted).
pub fn https_listener(
    ep: &ir::Entrypoint,
    certs: &[ir::Certificate],
    passthrough: &[&ir::TcpRoute],
) -> Listener {
    let mut chains: Vec<FilterChain> = certs.iter().map(|c| filter_chain(ep, c)).collect();
    let mut pass: Vec<FilterChain> = passthrough.iter().map(|t| tcp::filter_chain(t)).collect();
    pass.sort_by(|a, b| a.name.cmp(&b.name));
    chains.extend(pass);
    msg!(Listener {
        name: ep.name.clone(),
        address: Some(bind_address(ep)),
        // Reads the SNI from the ClientHello so a filter chain can be chosen.
        listener_filters: vec![tcp::tls_inspector()],
        filter_chains: chains,
    })
}

fn inline(text: &str) -> DataSource {
    msg!(DataSource {
        specifier: Some(data_source::Specifier::InlineBytes(
            text.as_bytes().to_vec()
        )),
    })
}

fn filter_chain(ep: &ir::Entrypoint, c: &ir::Certificate) -> FilterChain {
    let tls = msg!(DownstreamTlsContext {
        common_tls_context: Some(msg!(CommonTlsContext {
            tls_certificate_sds_secret_configs: vec![msg!(SdsSecretConfig {
                name: c.name.clone(),
                sds_config: Some(ads_source()),
            })],
            alpn_protocols: vec!["h2".into(), "http/1.1".into()],
        })),
    });
    msg!(FilterChain {
        name: format!("tls:{}", c.name),
        filter_chain_match: Some(msg!(FilterChainMatch {
            server_names: c.sni_hosts.clone(),
        })),
        filters: vec![hcm_filter(ep)],
        transport_socket: Some(msg!(TransportSocket {
            name: "envoy.transport_sockets.tls".into(),
            config_type: Some(transport_socket::ConfigType::TypedConfig(pack_any(tls))),
        })),
    })
}
