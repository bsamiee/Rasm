use core::fmt;
use core::net::{AddrParseError, IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use core::num::{NonZero, ParseIntError};
use core::str::FromStr;
use core::time::Duration;
use std::io;
use std::net::TcpListener;

use backon::{BlockingRetryable as _, ConstantBuilder};

// --- [TYPES] ---------------------------------------------------------------------------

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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Local,
    Reverse,
}

impl Direction {
    const fn syntax(self) -> &'static str {
        match self {
            Self::Local => "[BIND:]LOCAL:REMOTE",
            Self::Reverse => "[BIND:]REMOTE:LOCAL",
        }
    }

    const fn bind(self) -> Bind {
        match self {
            Self::Local => Bind::Loopbacks,
            Self::Reverse => Bind::Address(IpAddr::V4(Ipv4Addr::LOCALHOST)),
        }
    }

    const fn flag(self) -> &'static str {
        match self {
            Self::Local => "-L",
            Self::Reverse => "-R",
        }
    }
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

    #[must_use]
    pub fn with_destination(self, host: String) -> Self { Self { destination: Some(host), ..self } }

    pub fn parse(direction: Direction, value: &str) -> Result<Self, ParseError> {
        let wrong = |source| ParseError::Forward { direction, value: value.to_owned(), source: Box::new(source) };
        let (front, target) = value.rsplit_once(':').ok_or_else(|| wrong(ParseError::OnePort))?;
        let (bind, listen) = front.rsplit_once(':').map_or((None, front), |(bind, listen)| (Some(bind), listen));
        let listen = match (direction, listen) {
            (Direction::Local, "auto") => Ok(0),
            (Direction::Local | Direction::Reverse, port) => parse_port(port),
        };
        Ok(Self::new(direction, bind.map_or(Ok(direction.bind()), str::parse).map_err(wrong)?, listen.map_err(wrong)?, parse_port(target).map_err(wrong)?))
    }

    pub fn ssh_args(&self) -> impl Iterator<Item = String> {
        let Self { direction, bind, listen, target, destination } = self;
        let first = match bind {
            Bind::Localhost | Bind::Any => format!("{bind}:{listen}"),
            Bind::Loopbacks | Bind::Ipv4Loopback | Bind::Address(_) => SocketAddr::new(bind.primary(), *listen).to_string(),
        };
        let second = (*bind == Bind::Loopbacks).then(|| SocketAddr::new(Ipv6Addr::LOCALHOST.into(), *listen).to_string());
        let address = destination.as_deref().map(str::parse::<Ipv6Addr>);
        let formatted = fmt::from_fn(move |formatter| match address {
            Some(Ok(address)) => write!(formatter, "[{address}]:{target}"),
            Some(Err(AddrParseError { .. })) | None => write!(formatter, "{}:{target}", destination.as_deref().unwrap_or("localhost")),
        });
        [Some(first), second].into_iter().flatten().flat_map(move |endpoint| [direction.flag().to_owned(), format!("{endpoint}:{formatted}")])
    }

    #[must_use]
    pub const fn is_loopback(&self) -> bool { self.bind.primary().is_loopback() }

    pub fn reserve_local(&mut self) -> Result<Vec<TcpListener>, PortInUse> {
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
            match (self.bind == Bind::Loopbacks).then(|| listening(Ipv6Addr::LOCALHOST.into(), port)) {
                None => Ok((self.bind, port, vec![first])),
                Some(Ok((_, second))) => Ok((self.bind, port, vec![first, second])),
                Some(Err(error)) if ipv6_unavailable(&error.source) => Ok((Bind::Ipv4Loopback, port, vec![first])),
                Some(Err(refused)) => Err(refused),
            }
        })
        .retry(ConstantBuilder::default().with_delay(Duration::from_millis(10)).with_max_times(50))
        .when(|refused| refused.source.kind() == io::ErrorKind::AddrInUse)
        .call()?;
        (self.bind, self.listen) = (bind, port);
        Ok(listeners)
    }

    #[must_use]
    pub fn listen_address(&self) -> impl fmt::Display {
        fmt::from_fn(move |formatter| match self.bind {
            Bind::Loopbacks | Bind::Ipv4Loopback | Bind::Localhost => write!(formatter, "{}:{}", self.bind, self.listen),
            Bind::Any | Bind::Address(_) => {
                let reached = match self.bind.primary() {
                    IpAddr::V4(Ipv4Addr::UNSPECIFIED) => Ipv4Addr::LOCALHOST.into(),
                    IpAddr::V6(Ipv6Addr::UNSPECIFIED) => Ipv6Addr::LOCALHOST.into(),
                    address => address,
                };
                write!(formatter, "{}", SocketAddr::new(reached, self.listen))
            }
        })
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ParseError {
    #[error("{value:?} is not a bind address (an IP address, localhost or *)")]
    Bind { value: String, source: AddrParseError },
    #[error("{value:?} is not a port (1 to 65535)")]
    Port { value: String, source: ParseIntError },
    #[error("one port alone")]
    OnePort,
    #[error("expected {}, got {value:?}", direction.syntax())]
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

