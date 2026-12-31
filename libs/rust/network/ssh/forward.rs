use core::fmt;
use core::net::{AddrParseError, IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use core::num::{NonZero, ParseIntError};
use core::str::FromStr;
use std::io;
use std::net::TcpListener;

use backon::{BackoffBuilder, BlockingRetryable as _};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MODEL]

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde_with::SerializeDisplay, derive_more::Display)]
pub enum Bind {
    #[display("localhost")]
    Loopbacks,
    #[display("localhost")]
    Ipv4Loopback,
    #[display("localhost")]
    Localhost,
    #[display("*")]
    Any,
    Address(IpAddr),
}

impl Bind {
    const fn primary(self) -> IpAddr {
        match self {
            Self::Loopbacks | Self::Ipv4Loopback | Self::Localhost => IpAddr::V4(Ipv4Addr::LOCALHOST),
            Self::Any => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
            Self::Address(address) => address,
        }
    }

    fn secondary(self) -> Option<IpAddr> { (self == Self::Loopbacks).then_some(IpAddr::V6(Ipv6Addr::LOCALHOST)) }

    fn endpoint(self, port: u16) -> impl fmt::Display {
        fmt::from_fn(move |formatter| match self {
            Self::Address(address) => write!(formatter, "{}", SocketAddr::new(address, port)),
            Self::Localhost | Self::Any | Self::Loopbacks | Self::Ipv4Loopback => write!(formatter, "{self}:{port}"),
        })
    }
}

impl FromStr for Bind {
    type Err = ParseError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let bare = s.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(s);
        match bare {
            "localhost" => Ok(Self::Localhost),
            "*" => Ok(Self::Any),
            address => address.parse().map(Self::Address).map_err(|source| ParseError::Bind { value: s.to_owned(), source }),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Direction {
    #[display("-L")]
    Local,
    #[display("-R")]
    Reverse,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Forward {
    #[serde(skip)]
    pub direction: Direction,
    pub bind: Bind,
    pub listen: u16,
    pub target: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    destination: Option<String>,
}

impl Forward {
    #[must_use]
    pub const fn new(direction: Direction, bind: Bind, listen: u16, target: u16) -> Self { Self { direction, bind, listen, target, destination: None } }

    pub fn parse(direction: Direction, value: &str) -> Result<Self, ParseError> {
        let wrong = |source| ParseError::Forward { direction, value: value.to_owned(), source: Box::new(source) };
        let (front, target) = value.rsplit_once(':').ok_or_else(|| wrong(ParseError::OnePort))?;
        let (bind, listen) = front.rsplit_once(':').map_or((None, front), |(bind, listen)| (Some(bind), listen));
        let bind = match (bind, direction) {
            (Some(address), _) => address.parse().map_err(wrong)?,
            (None, Direction::Local) => Bind::Loopbacks,
            (None, Direction::Reverse) => Bind::Address(Ipv4Addr::LOCALHOST.into()),
        };
        let listen = match (direction, listen) {
            (Direction::Local, "auto") => 0,
            (Direction::Local | Direction::Reverse, port) => parse_port(port).map_err(wrong)?,
        };
        Ok(Self::new(direction, bind, listen, parse_port(target).map_err(wrong)?))
    }

    #[must_use]
    pub fn with_destination(self, host: String) -> Self { Self { destination: Some(host), ..self } }

    #[must_use]
    pub const fn is_loopback(&self) -> bool { self.bind.primary().is_loopback() }

    #[must_use]
    pub fn listen_address(&self) -> impl fmt::Display {
        match self.bind {
            Bind::Any | Bind::Address(IpAddr::V4(Ipv4Addr::UNSPECIFIED)) => Bind::Address(Ipv4Addr::LOCALHOST.into()),
            Bind::Address(IpAddr::V6(Ipv6Addr::UNSPECIFIED)) => Bind::Address(Ipv6Addr::LOCALHOST.into()),
            bind @ (Bind::Loopbacks | Bind::Ipv4Loopback | Bind::Localhost | Bind::Address(_)) => bind,
        }
        .endpoint(self.listen)
    }

    pub fn ssh_args(&self) -> impl Iterator<Item = String> {
        let Self { direction, bind, listen, target, destination } = self;
        let first = match bind {
            Bind::Loopbacks | Bind::Ipv4Loopback => Bind::Address(bind.primary()),
            Bind::Localhost | Bind::Any | Bind::Address(_) => *bind,
        };
        let ipv6 = destination.as_deref().map(str::parse::<Ipv6Addr>);
        let remote = fmt::from_fn(move |formatter| match ipv6 {
            Some(Ok(ip)) => write!(formatter, "[{ip}]:{target}"),
            Some(Err(AddrParseError { .. })) | None => write!(formatter, "{}:{target}", destination.as_deref().unwrap_or("localhost")),
        });
        core::iter::chain([first], bind.secondary().map(Bind::Address)).flat_map(move |address| [direction.to_string(), format!("{}:{remote}", address.endpoint(*listen))])
    }

    pub fn reserve_local(&mut self, retries: impl BackoffBuilder) -> Result<Vec<TcpListener>, PortInUse> {
        let ipv6_unavailable = |error: &io::Error| {
            matches!(error.kind(), io::ErrorKind::AddrNotAvailable | io::ErrorKind::Unsupported)
                || cfg_select! {
                    unix => matches!(rustix::io::Errno::from_io_error(error), Some(rustix::io::Errno::AFNOSUPPORT | rustix::io::Errno::PROTONOSUPPORT)),
                    _ => false,
                }
        };
        let listening = |family, port| {
            let address = SocketAddr::new(family, port);
            TcpListener::bind(address).and_then(|listener| Ok((listener.local_addr()?.port(), listener))).map_err(|source| PortInUse { address, source })
        };
        let (bind, port, listeners) = (|| {
            let (port, first) = listening(self.bind.primary(), self.listen)?;
            match self.bind.secondary().map(|address| listening(address, port)) {
                None => Ok((self.bind, port, vec![first])),
                Some(Ok((_, second))) => Ok((self.bind, port, vec![first, second])),
                Some(Err(error)) if ipv6_unavailable(&error.source) => Ok((Bind::Ipv4Loopback, port, vec![first])),
                Some(Err(refused)) => Err(refused),
            }
        })
        .retry(retries)
        .when(|refused| refused.source.kind() == io::ErrorKind::AddrInUse)
        .call()?;
        (self.bind, self.listen) = (bind, port);
        Ok(listeners)
    }
}

// --- [ERRORS]

#[derive(Debug, thiserror::Error)]
pub enum ParseError {
    #[error("{value:?} is not a bind address (an IP address, localhost or *)")]
    Bind { value: String, source: AddrParseError },
    #[error("{value:?} is not a port (1 to {})", u16::MAX)]
    Port { value: String, source: ParseIntError },
    #[error("one port alone")]
    OnePort,
    #[error("expected [BIND:]{}, got {value:?}", match direction {
        Direction::Local => "LOCAL:REMOTE",
        Direction::Reverse => "REMOTE:LOCAL",
    })]
    Forward { direction: Direction, value: String, source: Box<Self> },
}

#[derive(Debug, thiserror::Error)]
#[error("cannot listen on {address}")]
pub struct PortInUse {
    pub address: SocketAddr,
    pub source: io::Error,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn parse_port(value: &str) -> Result<u16, ParseError> { value.parse().map(NonZero::get).map_err(|source| ParseError::Port { value: value.to_owned(), source }) }
