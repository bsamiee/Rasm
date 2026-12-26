use core::cell::Cell;
use core::time::Duration;
use core::{fmt, mem};
use std::sync::{Arc, OnceLock};

use futures::stream::{self, StreamExt as _};
use itertools::Itertools as _;
use rasm_boat::{ErrorKind, HostedPort, Provider, SandboxState};
use rasm_ssh::forward::{Bind, Forward};
use tokio::task::spawn_blocking;
use tokio::time;
use tokio::time::Instant;
use tokio_util::task::AbortOnDropHandle;

use super::CommandError;
use super::session::Connection;
use crate::cli::{Invocation, ServeArgs};
use crate::errors::AppError;
use crate::output::{self, Named, Seconds};
use crate::pool::{Pool, lease};
use crate::project::Workspace;
use crate::signals::Interrupts;
use crate::state::{ForwardKind, Service, ServiceForward, Store};
use crate::sync::{Caller, CancelProbe, CancelState};
use crate::transport::{TransferError, forward_url};
use crate::{Context, system};

// --- [TYPES] ---------------------------------------------------------------------------

impl ServeArgs {
    pub(super) fn exposed(&self, held: &Connection<'_>) -> Result<Vec<HostedPort>, AppError> {
        let bind = match self {
            Self { localhost: true, .. } => "localhost",
            Self { localhost: false, .. } => "0.0.0.0",
        };
        self.expose
            .iter()
            .map(|&port| {
                let hosted = held.pool.provider.host_port(held.taken.target.alias(), port, self.localhost)?;
                output::note(format_args!(
                    "exposed port {} of {}, which must listen on {bind}; the URL carries an access token: share it like a password",
                    hosted.port,
                    Named::from(&held.taken.member)
                ));
                Ok(hosted)
            })
            .collect()
    }

    fn ports(&self) -> Vec<u16> {
        let forwarded = self.forwards.iter().map(|forward| forward.target).chain(self.reverses.iter().map(|forward| forward.listen));
        forwarded.chain(self.ready_port).sorted_unstable().dedup().collect()
    }

    pub(super) fn service(&self) -> Service {
        let forwards = self.forwards.iter().map(|forward| ServiceForward { kind: ForwardKind::Serve, remote_port: forward.target, url: forward_url(forward) });
        Service { ports: self.ports(), forwards: forwards.collect(), started: false }
    }

    pub(super) fn bindings(&self) -> impl Iterator<Item = &Forward> { core::iter::chain(&self.forwards, &self.reverses) }

    pub(super) fn ready_message(&self, after: Seconds) -> impl fmt::Display {
        fmt::from_fn(move |out| match self.ready_port {
            None => write!(out, "first desktop window appeared ({after} after the server started)"),
            Some(port) => {
                write!(out, "port {port} is listening on the sandbox ({after} after the server started)")?;
                let mut local = self.forwards.iter().filter(|forward| forward.target == port).map(forward_url).peekable();
                local.peek().is_some().then(|| write!(out, "; here at {}", local.format(", "))).transpose().map(drop)
            }
        })
    }

    pub(super) fn urls(&self) -> Vec<String> { self.forwards.iter().map(forward_url).collect() }

    pub(super) fn environment(&self) -> impl Iterator<Item = (String, String)> {
        let named = self.forwards.iter().map(|forward| (format!("BOATPARTY_FORWARD_{}_URL", forward.target), forward_url(forward))).collect_vec();
        let all = named.first().map(|(_, first)| [("BOATPARTY_FORWARD_URL".to_owned(), first.clone()), ("BOATPARTY_FORWARD_URLS".to_owned(), named.iter().map(|(_, url)| url).join(" "))]);
        all.into_iter().flatten().chain(named)
    }
}

pub(super) struct CapProbe<'run> {
    polling: OnceLock<AbortOnDropHandle<()>>,
    stopped: Arc<OnceLock<(String, SandboxState)>>,
    interrupts: &'run Interrupts,
    cap: Option<(Instant, f64)>,
    fired: Cell<bool>,
}

impl<'run> CapProbe<'run> {
    pub(super) fn new(interrupts: &'run Interrupts, serve: Option<&ServeArgs>) -> Self {
        let cap = serve.map(|serve| serve.max_minutes).filter(|&minutes| minutes > 0.0).map(|minutes| (Instant::now(), minutes));
        Self { polling: OnceLock::new(), stopped: Arc::default(), interrupts, cap, fired: Cell::new(false) }
    }

    pub(super) const fn fired(&self) -> bool { self.fired.get() }

    pub(super) fn arm(&self, connection: &Connection<'_>) {
        self.polling.get_or_init(|| {
            let Pool { provider, store, project, .. } = connection.pool;
            let ttl = project.settings.idle_seconds();
            let interval = ttl.map_or(Duration::from_mins(1), |seconds| Duration::from_secs((seconds / 2).max(1)));
            let id = connection.taken.target.alias().to_owned();
            let stopped = self.stopped.clone();
            let polling = stream::repeat((id.clone(), provider.clone(), store.clone(), ttl, interval)).filter_map(async |(asked, client, state, renewal, delay)| {
                time::sleep(delay).await;
                match spawn_blocking(move || heartbeat(&asked, &client, &state, renewal)).await {
                    Ok(result) => result,
                    Err(error) => {
                        tracing::warn!(error = %std::error::Report::new(&error), "sandbox heartbeat interrupted");
                        None
                    }
                }
            });
            let publish = move |state| {
                _ = stopped.get_or_init(|| (id.clone(), state));
            };
            AbortOnDropHandle::new(tokio::spawn(async move {
                polling.boxed().next().await.into_iter().for_each(publish);
            }))
        });
    }
}

impl CancelProbe for CapProbe<'_> {
    fn failure(&self) -> Option<AppError> { self.stopped.get().map(|(id, state)| CommandError::SandboxStopped { id: id.clone(), state: *state }.into()) }

    fn state(&self) -> CancelState {
        match (self.interrupts.state(), self.cap) {
            _ if self.stopped.get().is_some() => CancelState::Hard,
            (CancelState::None, Some((began, minutes))) if began.elapsed().as_secs_f64() >= minutes * Duration::from_mins(1).as_secs_f64() => {
                (!self.fired.replace(true)).then(|| output::note(format_args!("stopping the server after {minutes} minutes (--max-minutes; 0 disables the cap)")));
                CancelState::Soft
            }
            (state @ (CancelState::Soft | CancelState::Hard | CancelState::None), _) => state,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, mut serve: ServeArgs) -> Result<u8, AppError> {
    serve.ready_port = serve.ready_port.or_else(|| serve.forwards.iter().find(|forward| forward.listen == 0).map(|forward| forward.target));
    let workspace = Workspace::current()?;
    let project = workspace.load_project(&ctx.paths)?;
    Store::new(&ctx.paths, &project.name).load()?.working_member(&workspace.key(), None).map(|member| lease::check_ports(member, &serve.ports())).transpose()?;
    let (fixed, free): (Vec<_>, Vec<_>) = serve.forwards.iter_mut().partition(|forward| forward.listen != 0);
    serve.reserved = core::iter::chain(fixed, free).map(Forward::reserve_local).flatten_ok().collect::<Result<_, _>>().map_err(TransferError::from)?;
    serve.forwards.iter().any(|forward| forward.bind == Bind::Ipv4Loopback).then(|| output::note("IPv6 loopback is unavailable; forwarding localhost on 127.0.0.1 only"));
    let line = mem::take(&mut serve.line);
    match line.invocation() {
        Invocation::Sync => super::forward::hold(ctx, &Pool::of(ctx, workspace, project)?, serve),
        invocation @ (Invocation::Shell(_) | Invocation::Arguments(_) | Invocation::Routed(_)) =>
            Ok(super::run::execute(ctx, &invocation, Some(serve), Caller::default(), Ok((workspace, project, None))).0),
    }
}

fn heartbeat(id: &str, provider: &Provider, store: &Store, ttl_seconds: Option<u64>) -> Option<SandboxState> {
    let renew = match store.load() {
        Ok(state) => ttl_seconds.filter(|_| !state.has_no_start(system::now_ms())),
        Err(error) => {
            tracing::warn!(error = %std::error::Report::new(&error), "could not read start availability");
            ttl_seconds
        }
    };
    observed(match renew {
        Some(ttl) => lease::set_ttl(provider, store, id, Some(ttl)),
        None => provider.get(id),
    })
}

pub(super) fn stopped_state(connection: &Connection<'_>) -> Option<SandboxState> { observed(connection.pool.provider.get(connection.taken.target.alias())) }

fn observed(reply: Result<rasm_boat::Sandbox, rasm_boat::ProviderError>) -> Option<SandboxState> {
    match reply {
        Ok(sandbox) => match sandbox.state {
            state @ (SandboxState::Stopping | SandboxState::Stopped) => Some(state),
            SandboxState::Gone | SandboxState::Error | SandboxState::Running | SandboxState::Starting => None,
        },
        Err(error) if [ErrorKind::NotFound, ErrorKind::NotRunning].contains(error.kind()) => Some(SandboxState::Stopped),
        Err(error) => {
            tracing::debug!(error = %std::error::Report::new(&error), "could not observe sandbox state");
            None
        }
    }
}
