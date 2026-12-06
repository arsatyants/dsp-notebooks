//! Handshake with a TLS server using rustls' default configuration and report
//! which key-exchange group was negotiated.
//!
//! Usage: rustls_check <host> [port] [ca.pem]
//!   Without ca.pem the Mozilla root store (webpki-roots) is used.

use std::io::{BufReader, Write};
use std::net::TcpStream;
use std::sync::Arc;

use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, Stream};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: {} <host> [port] [ca.pem]", args[0]);
        std::process::exit(2);
    }
    let host = &args[1];
    let port: u16 = args.get(2).map(|p| p.parse().expect("bad port")).unwrap_or(443);

    let mut roots = RootCertStore::empty();
    match args.get(3) {
        Some(path) => {
            let mut rd = BufReader::new(std::fs::File::open(path).expect("cannot open CA file"));
            for cert in rustls_pemfile::certs(&mut rd) {
                roots.add(cert.expect("bad PEM")).expect("bad CA certificate");
            }
        }
        None => roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned()),
    }

    let provider = rustls::crypto::aws_lc_rs::default_provider();
    let offered: Vec<String> = provider.kx_groups.iter().map(|g| format!("{:?}", g.name())).collect();
    println!("rustls offers groups (in order): {}", offered.join(", "));

    let config = ClientConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .expect("protocol versions")
        .with_root_certificates(roots)
        .with_no_client_auth();

    let name = ServerName::try_from(host.clone()).expect("bad server name");
    let mut conn = ClientConnection::new(Arc::new(config), name).expect("client connection");
    let mut sock = TcpStream::connect((host.as_str(), port)).unwrap_or_else(|e| {
        eprintln!("connect {host}:{port}: {e}");
        std::process::exit(1);
    });
    let mut tls = Stream::new(&mut conn, &mut sock);
    if let Err(e) = tls.flush().and_then(|_| tls.conn.complete_io(tls.sock).map(|_| ())) {
        eprintln!("handshake failed: {e}");
        std::process::exit(1);
    }

    let group = conn.negotiated_key_exchange_group().map(|g| format!("{:?}", g.name()));
    println!("protocol: {:?}", conn.protocol_version());
    println!("cipher suite: {:?}", conn.negotiated_cipher_suite().map(|s| s.suite()));
    println!("key exchange group: {}", group.as_deref().unwrap_or("none"));
    std::process::exit(if group.as_deref() == Some("X25519MLKEM768") { 0 } else { 3 });
}
