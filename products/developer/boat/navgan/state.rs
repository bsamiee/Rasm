use std::collections::{BTreeMap, BTreeSet};
use std::io;

use rasm_boat::EnvironmentPin;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use uuid::Uuid;

use crate::base::BaseRecord;
use crate::pool::OVERLOADED_PERCENT;
use crate::pool::starts::LimitsCache;
use crate::provider::environment_warning;
use crate::sync::MirrorState;
use crate::system;

// --- [MODULES] -------------------------------------------------------------------------

mod store;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct ProjectState {
    pub(crate) members: Vec<Member>,
    pub(crate) environment_versions: BTreeMap<String, u64>,
    pub(crate) waiting: BTreeMap<u32, u64>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) waiting_workspaces: BTreeMap<u32, String>,
    pub(crate) refusal: Option<Refusal>,
    pub(crate) starts_free_at: Option<u64>,
    pub(crate) base: Option<BaseRecord>,
    pub(crate) base_chosen: Option<String>,
    pub(crate) refresh: Option<Refresh>,
    pub(crate) limits_cache: Option<LimitsCache>,
    #[serde(flatten)]
    pub(crate) rest: Map<String, Value>,
}

impl ProjectState {
    pub(crate) fn working_member(&self, workspace: &str, selected: Option<&str>) -> Option<&Member> {
        self.pool().find(|member| selected.map_or(member.affinity.as_deref() == Some(workspace), |key| member.is(key)))
    }

    pub(crate) fn pool(&self) -> impl Iterator<Item = &Member> { self.members.iter().filter(|member| member.role == Role::Pool) }

    pub(crate) fn waiting(&self, environment: Option<&str>, now: u64) -> usize { self.demand_after(environment, now, None) }

    pub(crate) fn requesting(&self, environment: Option<&str>, now: u64) -> usize { self.demand_after(environment, now, self.refusal.as_ref().map(|refusal| refusal.at)) }

    fn demand_after(&self, environment: Option<&str>, now: u64, refused_at: Option<u64>) -> usize {
        let mut runs_since = system::liveness();
        let requests = self.waiting.iter().filter(|&(&pid, &since)| Some(since) > refused_at && runs_since(pid, since)).map(|(pid, _)| self.waiting_workspaces.get(pid)).collect::<Vec<_>>();
        let owners = requests.iter().flatten().collect::<BTreeSet<_>>();
        let covered = owners.into_iter().filter_map(|workspace| self.working_member(workspace, None)).filter(|member| member.is_usable(now) && !member.is_occupied() && member.serves(environment));
        requests.len() - covered.count()
    }

    pub(crate) fn has_no_start(&self, now: u64) -> bool { self.starts_free_at.is_some_and(|at| at > now) }

    pub(crate) fn builder(&self) -> Option<&Member> { self.members.iter().find(|member| member.role == Role::Builder) }

    pub(crate) fn find(&self, key: &str) -> Option<&Member> { self.members.iter().find(|member| member.is(key)) }

    pub(crate) fn find_mut(&mut self, id: &str) -> Option<&mut Member> { self.members.iter_mut().find(|member| member.id.as_deref() == Some(id)) }

    pub(crate) fn claim_mut(&mut self, key: &Creation) -> Option<&mut Member> { self.members.iter_mut().find(|member| member.create_key == *key) }

    pub(crate) fn remove(&mut self, member: &Member) -> Option<Member> {
        self.members
            .extract_if(.., |held| match &member.id {
                Some(id) => held.id.as_ref() == Some(id),
                None => held.create_key == member.create_key,
            })
            .next()
    }

    pub(crate) fn drop_leases_of(&mut self, pid: u32) { self.members.iter_mut().for_each(|member| member.leases.retain(|lease| lease.pid != pid)); }

    pub(crate) fn add(&mut self, name: String, role: Role, now: u64) -> &mut Member { self.members.push_mut(Member { name, role, created_at: now, ..Member::default() }) }

    pub(crate) fn vacancies(&self, project: &str, count: usize) -> Vec<String> {
        let prefix = format!("bp-{project}-");
        let used: BTreeSet<_> = self.members.iter().map(|member| member.name.as_str()).collect();
        (1_usize..).map(|index| format!("{prefix}{index}")).filter(|name| !used.contains(name.as_str())).take(count).collect()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub(crate) enum Creation {
    Request(Uuid),
    Existing(String),
}

impl Default for Creation {
    fn default() -> Self { Self::Request(Uuid::new_v4()) }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, strum::IntoStaticStr)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase", const_into_str)]
pub(crate) enum Role {
    #[default]
    Pool,
    Builder,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct Member {
    pub(crate) environment: Option<EnvironmentPin>,
    pub(crate) id: Option<String>,
    pub(crate) create_key: Creation,
    pub(crate) name: String,
    pub(crate) role: Role,
    pub(crate) affinity: Option<String>,
    pub(crate) last_workspace: Option<String>,
    pub(crate) thread_mib_per_second: Option<u32>,
    pub(crate) cpu_steal_percent: Option<u8>,
    pub(crate) leases: Vec<Lease>,
    pub(crate) bringing_up: Option<BringingUp>,
    pub(crate) sync: MirrorState,
    pub(crate) created_at: u64,
    pub(crate) last_used_at: u64,
    pub(crate) commands: usize,
    pub(crate) orphaned_runs: Vec<String>,
    pub(crate) broken: Option<Broken>,
    pub(crate) recovery: Recovery,
    pub(crate) auto_stop: Option<AutoStop>,
    pub(crate) steps: Option<BTreeSet<String>>,
    pub(crate) start: Option<Start>,
    pub(crate) service_spec: Option<ServiceSpec>,
    pub(crate) services: Vec<ServiceState>,
    #[serde(flatten)]
    pub(crate) rest: Map<String, Value>,
}

impl Member {
    pub(crate) fn is(&self, key: &str) -> bool { self.name == key || self.id.as_deref() == Some(key) }

    pub(crate) fn live_leases(&self) -> impl Iterator<Item = &Lease> {
        let mut runs_since = system::liveness();
        self.leases.iter().filter(move |lease| runs_since(lease.pid, lease.started_at))
    }

    pub(crate) fn claimed(&self) -> Option<&BringingUp> { self.bringing_up.as_ref().filter(|claim| system::liveness()(claim.pid, claim.started_at)) }

    pub(crate) fn holders(&self) -> Vec<String> {
        let leases = self.live_leases().map(|lease| format!("pid {} ({})", lease.pid, lease.label));
        leases.chain(self.claimed().map(|claim| format!("pid {} (starting it)", claim.pid))).collect()
    }

    pub(crate) fn is_unowned(&self) -> bool {
        self.affinity.as_ref().is_none_or(|workspace| match fs_err::metadata(workspace) {
            Ok(info) => !info.is_dir(),
            Err(error) => error.kind() == io::ErrorKind::NotFound,
        })
    }

    pub(crate) fn deleting(&self) -> bool { self.bringing_up.as_ref().is_some_and(|claim| claim.step == Step::Deleting) }

    pub(crate) fn busy(&self) -> bool { self.live_leases().next().is_some() || self.claimed().is_some() }

    pub(crate) fn is_occupied(&self) -> bool { self.live_leases().any(|lease| !lease.shared && lease.pid != std::process::id()) }

    pub(crate) fn is_usable(&self, now: u64) -> bool {
        self.id.is_some() && self.broken.is_none() && !self.deleting() && self.claimed().is_none() && (self.auto_stop.is_none_or(|stop| stop.at_ms > now) || self.live_leases().next().is_some())
    }

    pub(crate) fn running(&self, now: u64) -> bool { self.id.is_some() && self.auto_stop.is_none_or(|stop| stop.at_ms > now) }

    pub(crate) fn is_overloaded(&self) -> bool { self.cpu_steal_percent.is_some_and(|percent| percent >= OVERLOADED_PERCENT) }

    pub(crate) fn is_idle(&self, now: u64) -> bool { self.running(now) && self.broken.is_none() && !self.deleting() && !self.busy() }

    pub(crate) fn is_ready_spare(&self, now: u64) -> bool { self.is_unowned() && self.is_idle(now) }

    pub(crate) fn serves(&self, environment: Option<&str>) -> bool { self.environment.as_ref().is_none_or(|pin| environment_warning(pin, environment, None).is_none()) }

    pub(crate) fn drop_dead_leases(&mut self) {
        let mut runs_since = system::liveness();
        let dead = self.leases.extract_if(.., |lease| !runs_since(lease.pid, lease.started_at));
        self.orphaned_runs.extend(dead.filter_map(|lease| lease.run));
    }

    pub(crate) fn hold(&mut self, lease: &Lease, workspace: Option<&str>, started_at: u64) {
        self.drop_dead_leases();
        self.leases.retain(|held| held.pid != lease.pid);
        self.leases.push(Lease { started_at, workspace: workspace.map(str::to_owned), ..lease.clone() });
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct AutoStop {
    pub(crate) at_ms: u64,
    pub(crate) ttl_seconds: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct Recovery {
    pub(crate) base_pin: Option<BasePin>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum BasePin {
    Blank,
    Named(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Refresh {
    Running { pid: u32, at: u64 },
    Failed { code: String, message: String, at: u64 },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Refusal {
    pub(crate) at: u64,
    pub(crate) message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Broken {
    pub(crate) reason: String,
    pub(crate) at: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, strum::IntoStaticStr)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase", const_into_str)]
pub(crate) enum LeaseKind {
    Run,
    Serve,
    Session,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Lease {
    pub(crate) pid: u32,
    pub(crate) kind: LeaseKind,
    #[serde(default)]
    pub(crate) label: String,
    #[serde(default)]
    pub(crate) started_at: u64,
    #[serde(default)]
    pub(crate) shared: bool,
    pub(crate) workspace: Option<String>,
    pub(crate) service: Option<Service>,
    pub(crate) run: Option<String>,
}

impl Lease {
    pub(crate) fn new(kind: LeaseKind, label: &str) -> Self {
        Self { pid: std::process::id(), kind, label: label.chars().take(120).collect(), started_at: 0, shared: false, workspace: None, service: None, run: None }
    }

    pub(crate) fn beside_others(self) -> Self { Self { shared: true, ..self } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Service {
    pub(crate) ports: Vec<u16>,
    pub(crate) forwards: Vec<ServiceForward>,
    pub(crate) started: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ServiceForward {
    pub(crate) kind: ForwardKind,
    pub(crate) remote_port: u16,
    pub(crate) url: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ForwardKind {
    Serve,
    Forward,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ServiceState {
    pub(crate) name: String,
    pub(crate) running: bool,
    pub(crate) ready: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ServiceSpec {
    pub(crate) hash: String,
    pub(crate) checkout: String,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Step {
    Admitting,
    Starting,
    Connecting,
    Preparing,
    Deleting,
    #[default]
    #[serde(other)]
    Checking,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct BringingUp {
    pub(crate) pid: u32,
    pub(crate) started_at: u64,
    pub(crate) step: Step,
    pub(crate) since: u64,
}

impl BringingUp {
    pub(crate) fn new(step: Step, now: u64) -> Self { Self { pid: std::process::id(), started_at: now, step, since: now } }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct Start {
    pub(crate) at: u64,
    pub(crate) paid: bool,
    pub(crate) starting_ms: u64,
    pub(crate) connecting_ms: u64,
    pub(crate) preparing_ms: u64,
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use store::{StateError, Store};
