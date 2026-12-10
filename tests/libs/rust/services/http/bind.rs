use core::assert_matches;
use core::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::collections::BTreeSet;
use std::io::ErrorKind;
use std::net::ToSocketAddrs as _;

use http::uri::Authority;
use rasm_http::{HttpError, bind};
use rstest::rstest;
use sysexits::ExitCode;
use tokio::net::TcpListener;
use tracing_test::traced_test;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::ipv4("127.0.0.1", IpAddr::V4(Ipv4Addr::LOCALHOST))]
#[case::ipv6("[::1]", IpAddr::V6(Ipv6Addr::LOCALHOST))]
#[tokio::test]
async fn numeric_authority_binds_the_requested_ip_with_actual_endpoint(#[case] authority: &str, #[case] expected: IpAddr) -> Result<(), Failure> {
    let listeners = bind(authority.parse()?, 0).await?;
    assert_eq!(listeners.len().get(), 1, "a numeric address names exactly one listener");
    let (address, listener) = listeners.first();
    assert_eq!((address.ip(), listener.local_addr()?), (expected, *address));
    assert_ne!(address.port(), 0, "the OS assigns a usable port");
    Ok(())
}

#[tokio::test]
async fn embedded_zero_port_overrides_occupied_default_port() -> Result<(), Failure> {
    let occupied = TcpListener::bind("127.0.0.1:0").await?;
    let fallback = occupied.local_addr()?;
    let bound = bind("127.0.0.1:0".parse()?, fallback.port()).await?;
    assert_ne!(bound.first().0.port(), fallback.port(), "explicit zero selects a free ephemeral port instead of the occupied fallback");
    assert_eq!(bound.first().0, bound.first().1.local_addr()?);
    Ok(())
}

#[tokio::test]
async fn localhost_binds_every_resolved_address_on_one_port() -> Result<(), Failure> {
    let expected = ("localhost", 0).to_socket_addrs()?.map(|address| address.ip()).collect::<BTreeSet<_>>();
    let bound = bind("localhost".parse()?, 0).await?;
    let actual = bound.iter().map(|(address, _)| address.ip()).collect::<BTreeSet<_>>();
    assert_eq!(actual, expected);
    assert_eq!(bound.len().get(), expected.len(), "every resolved address has exactly one listener");
    let ports = bound.iter().map(|(address, _)| address.port()).collect::<BTreeSet<_>>();
    assert_eq!(ports, BTreeSet::from([bound.first().0.port()]));
    assert_ne!(bound.first().0.port(), 0);
    Ok(())
}

#[rstest]
#[case::fallback(|address: SocketAddr| ("127.0.0.1".to_owned(), address.port()))]
#[case::embedded(|address: SocketAddr| (address.to_string(), 0))]
#[tokio::test]
async fn occupied_port_is_refused_with_address_in_use(#[case] destination: fn(SocketAddr) -> (String, u16)) -> Result<(), Failure> {
    let occupied = TcpListener::bind("127.0.0.1:0").await?;
    let address = occupied.local_addr()?;
    let (authority, fallback) = destination(address);
    let result = bind(authority.parse()?, fallback).await;
    assert_matches!(&result, Err(HttpError::Listen { address: refused, source }) if *refused == address && source.kind() == ErrorKind::AddrInUse);
    assert_matches!(result.map_err(ExitCode::from), Err(ExitCode::Unavailable));
    Ok(())
}

#[tokio::test]
async fn reserved_invalid_domain_is_a_resolution_failure() -> Result<(), Failure> {
    let authority: Authority = "no-such-name.invalid".parse()?;
    let result = bind(authority.clone(), 0).await;
    assert_matches!(&result, Err(HttpError::Resolve { authority: refused, source: _ }) if *refused == authority);
    assert_matches!(result.map_err(ExitCode::from), Err(ExitCode::NoHost));
    Ok(())
}

#[tokio::test]
#[traced_test]
async fn successful_bind_announces_the_actual_listening_endpoint() -> Result<(), Failure> {
    let bound = bind("127.0.0.1:0".parse()?, 9).await?;
    let address = bound.first().1.local_addr()?;
    logs_assert(|lines| {
        let host = format!("server.address={}", address.ip());
        let port = format!("server.port={}", address.port());
        let count = lines
            .iter()
            .filter(|line| {
                let fields = line.split_whitespace().collect::<BTreeSet<_>>();
                ["listening", host.as_str(), port.as_str()].into_iter().all(|field| fields.contains(field))
            })
            .count();
        assert_eq!(count, 1, "one listening event for {address}");
        Ok(())
    });
    Ok(())
}
