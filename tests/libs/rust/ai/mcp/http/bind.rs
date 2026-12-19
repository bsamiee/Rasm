use core::assert_matches;
use core::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::collections::BTreeSet;
use std::io::ErrorKind;

use http::uri::Authority;
use rasm_mcp::http::{ServeError, Stage, bind};
use rstest::rstest;
use sysexits::ExitCode;
use tokio::net::{TcpListener, lookup_host};
use tracing_test::traced_test;

use crate::errors::Failure;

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
    let occupied = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let fallback = occupied.local_addr()?;
    let bound = bind("127.0.0.1:0".parse()?, fallback.port()).await?;
    assert_ne!(bound.first().0.port(), fallback.port(), "explicit zero selects a free ephemeral port instead of the occupied fallback");
    assert_eq!(bound.first().0, bound.first().1.local_addr()?);
    Ok(())
}

#[tokio::test]
async fn localhost_binds_every_resolved_address_on_one_port() -> Result<(), Failure> {
    let expected = lookup_host(("localhost", 0)).await?.map(|address| address.ip()).collect::<BTreeSet<_>>();
    let bound = bind("localhost".parse()?, 0).await?;
    let port = bound.first().0.port();
    assert_eq!(bound.len().get(), expected.len(), "every resolved address has exactly one listener");
    assert_eq!(bound.iter().map(|(address, _)| (address.ip(), address.port())).collect::<(BTreeSet<_>, BTreeSet<_>)>(), (expected, BTreeSet::from([port])));
    assert_ne!(port, 0);
    Ok(())
}

#[rstest]
#[case::fallback(|address: SocketAddr| ("127.0.0.1".to_owned(), address.port()))]
#[case::embedded(|address: SocketAddr| (address.to_string(), 0))]
#[tokio::test]
async fn occupied_port_is_refused_with_address_in_use(#[case] destination: fn(SocketAddr) -> (String, u16)) -> Result<(), Failure> {
    let occupied = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = occupied.local_addr()?;
    let (authority, fallback) = destination(address);
    let result = bind(authority.parse()?, fallback).await;
    assert_matches!(&result, Err(ServeError::Endpoint { stage: Stage::Listen, address: refused, source }) if *refused == address && source.kind() == ErrorKind::AddrInUse);
    assert_matches!(result.map_err(ExitCode::from), Err(ExitCode::Unavailable));
    Ok(())
}

#[tokio::test]
async fn reserved_invalid_domain_is_a_resolution_failure() -> Result<(), Failure> {
    let authority: Authority = "no-such-name.invalid".parse()?;
    let result = bind(authority.clone(), 0).await;
    assert_matches!(&result, Err(ServeError::Resolve { authority: refused, .. }) if *refused == authority);
    assert_matches!(result.map_err(ExitCode::from), Err(ExitCode::NoHost));
    Ok(())
}

#[tokio::test]
#[traced_test]
async fn successful_bind_announces_the_actual_listening_endpoint() -> Result<(), Failure> {
    let bound = bind("127.0.0.1:0".parse()?, 9).await?;
    let address = bound.first().1.local_addr()?;
    let (host, port) = (format!("server.address={}", address.ip()), format!("server.port={}", address.port()));
    let announced = ["listening", host.as_str(), port.as_str()];
    let listening = |line: &str| announced.into_iter().all(|field| line.split_whitespace().any(|word| word == field));
    logs_assert(|lines| match lines.iter().filter(|line| listening(line)).count() {
        1 => Ok(()),
        count => Err(format!("{count} listening events for {address}, expected one")),
    });
    Ok(())
}
