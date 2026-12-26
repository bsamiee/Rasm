use core::cell::Cell;
use core::time::Duration;
use core::{fmt, mem};
use std::sync::{Arc, OnceLock};
use std::time::Instant;

use futures::stream::{self, StreamExt as _};
use itertools::Itertools as _;
use rasm_boat::{ErrorKind, HostedPort, Provider, SandboxState};
use rasm_ssh::forward::{Bind, Forward};
use tokio::task::spawn_blocking;
use tokio::time;
use tokio_util::task::AbortOnDropHandle;

use super::CommandError;
use crate::cli::{Invocation, RunArgs, ServeArgs};
use crate::errors::AppError;
use crate::output::{self, Named, Seconds};
use crate::pool::{Pool, lease};
use crate::project::Workspace;
use crate::signals::Interrupts;
use crate::state::{ForwardKind, Member, Service, ServiceForward, Store};
use crate::stream::Stream;
use crate::sync::{Caller, CancelProbe, CancelState};
use crate::transport::{TransferError, forward_url, forwarding};
use crate::{Context, provider, system};

// --- [TYPES] ---------------------------------------------------------------------------

impl ServeArgs {
    pub(super) fn exposed(&self, ctx: &Context, member: &Member) -> Result<Vec<HostedPort>, AppError> {
        match self.expose.as_slice() {
            [] => Ok(Vec::new()),
            ports => {
                let provider = provider::connect()?;
                let id = member.id.as_deref().unwrap_or_default();
                let bind = match self.localhost {
                    true => "localhost",
                    false => "0.0.0.0",
                };
                ports
                    .iter()
                    .map(|&port| {
                        let hosted = provider.host_port(id, port, self.localhost)?;
                        output::note(format_args!("exposed port {} of {}, which must listen on {bind}; the URL carries an access token: share it like a password", hosted.port, Named::from(member)));
                        Ok(hosted)
                    })
                    .collect()
            }
        }
    }

    fn ports(&self) -> Vec<u16> {
        let forwarded = self.forwards.iter().map(|forward| forward.target).chain(self.reverses.iter().map(|forward| forward.listen));
        forwarded.chain(self.ready_port).sorted_unstable().dedup().collect()
    }

    pub(super) fn service(&self) -> Service {
        let forwards = self.forwards.iter().map(|forward| ServiceForward { kind: ForwardKind::Serve, remote_port: forward.target, url: forward_url(forward) });
        Service { ports: self.ports(), forwards: forwards.collect(), started: false }
    }

    fn bindings(&self) -> impl Iterator<Item = &Forward> { self.forwards.iter().chain(&self.reverses) }

    pub(super) fn ssh_options(&self) -> impl Iterator<Item = String> { self.bindings().flat_map(Forward::ssh_args) }

    pub(super) fn describe_bindings(&self, stream: &mut Stream) {
        self.bindings().filter(|forward| !forward.is_loopback()).for_each(|forward| stream.note(format_args!("{}: listens on {}, which other machines may reach", forwarding(forward), forward.bind)));
    }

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
        let cap = serve.map(|serve| serve.max_minutes).filter(|minutes| *minutes > 0.0).map(|minutes| (Instant::now() + Duration::from_mins(1).mul_f64(minutes), minutes));
        Self { polling: OnceLock::new(), stopped: Arc::default(), interrupts, cap, fired: Cell::new(false) }
    }

    pub(super) const fn fired(&self) -> bool { self.fired.get() }

    pub(super) fn arm(&self, id: &str, provider: &Provider, store: &Store, ttl_seconds: Option<u64>) {
        self.polling.get_or_init(|| {
            let (stopped, id, provider, store) = (Arc::clone(&self.stopped), id.to_owned(), provider.clone(), store.clone());
            let interval = ttl_seconds.map_or(Duration::from_secs(60), |ttl| Duration::from_secs((ttl / 2).max(1)));
            AbortOnDropHandle::new(tokio::spawn(async move {
                stream::repeat((id.clone(), provider, store))
                    .filter_map(async |(asked, provider, store)| {
                        time::sleep(interval).await;
                        spawn_blocking(move || heartbeat(&asked, &provider, &store, ttl_seconds)).await.ok().flatten()
                    })
                    .take(1)
                    .for_each(async |state| drop(stopped.set((id.clone(), state))))
                    .await;
            }))
        });
    }
}

impl CancelProbe for CapProbe<'_> {
    fn failure(&self) -> Option<AppError> { self.stopped.get().map(|(id, state)| CommandError::SandboxStopped { id: id.clone(), state: *state }.into()) }

    fn state(&self) -> CancelState {
        match (self.interrupts.state(), self.cap) {
            _ if self.stopped.get().is_some() => CancelState::Hard,
            (CancelState::None, Some((deadline, minutes))) if Instant::now() >= deadline => {
                (!self.fired.replace(true)).then(|| output::note(format_args!("stopping the server after {minutes} minutes (--max-minutes; 0 disables the cap)")));
                CancelState::Soft
            }
            (state, _) => state,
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
    serve.reserved = fixed.into_iter().chain(free).map(Forward::reserve_local).flatten_ok().collect::<Result<_, _>>().map_err(TransferError::from)?;
    serve.forwards.iter().any(|forward| forward.bind == Bind::Ipv4Loopback).then(|| output::note("IPv6 loopback is unavailable; forwarding localhost on 127.0.0.1 only"));
    let line = mem::take(&mut serve.line);
    match line.invocation() {
        Invocation::Sync => super::forward::hold(ctx, Pool::of(ctx, workspace, project)?, serve),
        Invocation::Shell(_) | Invocation::Arguments(_) | Invocation::Routed { .. } =>
            Ok(super::run::execute(ctx, &RunArgs { commit: None, line }, Some(serve), Caller::default(), Some((workspace, project))).0),
    }
}

fn heartbeat(id: &str, provider: &Provider, store: &Store, ttl_seconds: Option<u64>) -> Option<SandboxState> {
    let now = system::now_ms();
    let no_start = store.load().is_ok_and(|pool| pool.has_no_start(now));
    match (ttl_seconds, no_start) {
        (Some(ttl), false) => match lease::set_ttl(provider, store, id, Some(ttl)) {
            Ok(sandbox) => stopped(sandbox.state),
            Err(error) if matches!(error.kind(), ErrorKind::NotFound | ErrorKind::NotRunning) => Some(SandboxState::Stopped),
            Err(_) => None,
        },
        _ => stopped(provider.get(id).ok()?.state),
    }
}

pub(super) fn stopped_state(id: &str) -> Option<SandboxState> { stopped(provider::connect().ok()?.get(id).ok()?.state) }

fn stopped(state: SandboxState) -> Option<SandboxState> { matches!(state, SandboxState::Stopping | SandboxState::Stopped).then_some(state) }
