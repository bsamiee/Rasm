use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet};
use std::io;

use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_boat::MachineSize;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use uuid::Uuid;

use crate::base::BaseRecord;
use crate::config::NAME_PREFIX;
use crate::pool::OVERLOADED_PERCENT;
use crate::pool::starts::LimitsCache;
use crate::project::Definition;
use crate::provider::ObservedEnvironment;
use crate::runs::Removal;
use crate::sync::MirrorState;
use crate::system;

// --- [MODULES] -------------------------------------------------------------------------

mod store;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PROJECT]

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct ProjectState {
    pub(crate) members: Vec<Member>,
    pub(crate) environment_versions: BTreeMap<String, u64>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) requests: BTreeMap<u32, Request>,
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
    pub(crate) fn working_member(&self, workspace: &str) -> Option<&Member> { self.pool().find(|member| member.owner() == Some(workspace)) }

    pub(crate) fn pool(&self) -> impl Iterator<Item = &Member> { self.members.iter().filter(|member| member.role == Role::Pool) }

    pub(crate) fn live_requests(&self) -> impl Iterator<Item = &Request> {
        let mut live = system::liveness();
        self.requests.iter().filter_map(move |(&pid, request)| live(pid, request.at).then_some(request))
    }

    pub(crate) fn requesting(&self, requirements: &Requirements, now: u64) -> usize {
        let refused_at = self.refusal_for(requirements).map(|refusal| refusal.at);
        self.uncovered(requirements, now, self.live_requests().filter(|request| Some(request.at) > refused_at))
    }

    pub(crate) fn uncovered<'request>(&self, requirements: &Requirements, now: u64, requests: impl Iterator<Item = &'request Request>) -> usize {
        let covered = |workspace: &str| self.working_member(workspace).is_some_and(|member| member.is_usable(now) && !member.is_occupied(workspace, false) && member.serves(requirements));
        requests
            .filter(|request| &request.requirements == requirements)
            .counts_by(|request| request.workspace.as_deref())
            .into_iter()
            .map(|(workspace, count)| count - usize::from(workspace.is_some_and(covered)))
            .sum()
    }

    pub(crate) fn refusal_for(&self, requirements: &Requirements) -> Option<&Refusal> {
        self.refusal.as_ref().filter(|refusal| refusal.requirements.as_ref().is_none_or(|failed| failed == requirements))
    }

    pub(crate) fn has_no_start(&self, now: u64) -> bool { self.starts_free_at.is_some_and(|at| at > now) }

    pub(crate) fn builder(&self) -> Option<&Member> { self.members.iter().find(|member| member.role == Role::Builder) }

    pub(crate) fn find(&self, key: &str) -> Option<&Member> { self.members.iter().find(|member| member.is(key)) }

    pub(crate) fn find_mut(&mut self, id: &str) -> Option<&mut Member> { self.members.iter_mut().find(|member| member.id.as_deref() == Some(id)) }

    pub(crate) fn claim_mut(&mut self, original: &Member) -> Option<&mut Member> { self.members.iter_mut().find(|held| held.same_claim(original)) }

    pub(crate) fn vacancies(&self, project: &str, count: usize) -> Vec<String> {
        let prefix = format!("{NAME_PREFIX}{project}-");
        let used: BTreeSet<_> = self.members.iter().map(|member| member.name.as_str()).collect();
        (1_usize..).map(|index| format!("{prefix}{index}")).filter(|name| !used.contains(name.as_str())).take(count).collect()
    }

    pub(crate) fn release(&mut self, workspace: &str) -> Vec<Member> {
        let clear = |member: &mut Member| {
            member.affinity = Affinity::Released;
            member.drop_dead_leases();
            member.clone()
        };
        self.members.iter_mut().filter(|member| member.role == Role::Pool && member.assigned(workspace)).map(clear).collect()
    }

    pub(crate) fn can_prune(&self, now: u64) -> bool { !self.has_no_start(now) && self.live_requests().next().is_none() }

    pub(crate) fn retire(&mut self, ids: impl IntoIterator<Item = String>, now: u64) -> impl Iterator<Item = (Member, Removal)> {
        ids.into_iter().filter_map(move |id| {
            let member = self.find_mut(&id)?;
            member.begin_deletion(now);
            Some((member.clone(), Removal::Unneeded))
        })
    }

    pub(crate) fn drop_own_leases(&mut self) {
        let pid = std::process::id();
        self.members.iter_mut().for_each(|member| member.leases.retain(|lease| lease.pid != pid));
    }

    pub(crate) fn add(&mut self, name: String, role: Role, now: u64) -> &mut Member { self.members.push_mut(Member { name, role, created_at: now, ..Member::default() }) }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Requirements {
    size: MachineSize,
    environment: Option<String>,
}

impl From<&Definition> for Requirements {
    fn from(value: &Definition) -> Self { Self { size: value.settings.machine, environment: value.config.sandbox.environment.clone() } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Request {
    pub(crate) at: u64,
    pub(crate) workspace: Option<String>,
    pub(crate) requirements: Requirements,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Refusal {
    pub(crate) at: u64,
    pub(crate) message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) requirements: Option<Requirements>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Refresh {
    Running { pid: u32, at: u64 },
    Failed { code: String, message: String, at: u64 },
}

// --- [MEMBERS]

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

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, strum::EnumTryAs)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Affinity {
    Spare(String),
    Released,
    #[serde(untagged)]
    Primary(String),
    #[default]
    #[serde(untagged)]
    Free,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct Member {
    pub(crate) environment: Option<ObservedEnvironment>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) size: Option<MachineSize>,
    pub(crate) id: Option<String>,
    pub(crate) create_key: Creation,
    pub(crate) name: String,
    pub(crate) role: Role,
    pub(crate) affinity: Affinity,
    pub(crate) last_workspace: Option<String>,
    pub(crate) thread_mib_per_second: Option<u32>,
    pub(crate) cpu_steal_percent: Option<u8>,
    pub(crate) out_of_memory: bool,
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

    pub(crate) fn owner(&self) -> Option<&str> { self.affinity.try_as_primary_ref().map(String::as_str) }

    fn assigned(&self, workspace: &str) -> bool {
        match &self.affinity {
            Affinity::Primary(key) | Affinity::Spare(key) => key == workspace,
            Affinity::Free | Affinity::Released => false,
        }
    }

    pub(crate) fn same_claim(&self, original: &Self) -> bool {
        let generation = |member: &Self| member.bringing_up.as_ref().map(|claim| (claim.pid, claim.started_at));
        self.create_key == original.create_key && generation(self) == generation(original)
    }

    pub(crate) fn claimed(&self) -> Option<&BringingUp> { self.bringing_up.as_ref().filter(|claim| claim.pid.is_some_and(|pid| system::liveness()(pid.get(), claim.started_at))) }

    pub(crate) fn holders(&self) -> Vec<String> {
        let leases = self.live_leases().map(|lease| format!("pid {} ({})", lease.pid, lease.label));
        leases.chain(self.claimed().and_then(|claim| claim.pid).map(|pid| format!("pid {pid} (starting it)"))).collect()
    }

    pub(crate) fn is_unowned(&self) -> bool {
        self.owner().is_none_or(|workspace| match fs_err::metadata(workspace) {
            Ok(info) => !info.is_dir(),
            Err(error) => error.kind() == io::ErrorKind::NotFound,
        })
    }

    pub(crate) fn deleting(&self) -> bool { self.bringing_up.as_ref().is_some_and(|claim| claim.step == Step::Deleting) }

    pub(crate) fn deletion(&self) -> Option<&PendingDeletion> { self.bringing_up.as_ref().and_then(|claim| claim.deletion.as_ref()) }

    pub(crate) fn busy(&self) -> bool { self.live_leases().next().is_some() || self.claimed().is_some() }

    pub(crate) fn is_occupied(&self, workspace: &str, shared: bool) -> bool {
        let pid = std::process::id();
        self.live_leases().any(|lease| lease.workspace.as_deref().or(self.owner()) != Some(workspace) || (!shared && !lease.shared && lease.pid != pid))
    }

    pub(crate) fn is_usable(&self, now: u64) -> bool {
        self.id.is_some() && self.broken.is_none() && !self.deleting() && self.claimed().is_none() && (self.auto_stop.is_none_or(|stop| stop.at_ms > now) || self.live_leases().next().is_some())
    }

    pub(crate) fn running(&self, now: u64) -> bool { self.id.is_some() && self.auto_stop.is_none_or(|stop| stop.at_ms > now) }

    pub(crate) fn is_overloaded(&self) -> bool { self.cpu_steal_percent.is_some_and(|percent| percent >= OVERLOADED_PERCENT) }

    pub(crate) fn prunable(&self) -> bool { self.affinity == Affinity::Released && !self.busy() && !self.deleting() }

    pub(crate) fn is_idle(&self, now: u64) -> bool { self.running(now) && self.broken.is_none() && !self.deleting() && !self.busy() }

    pub(crate) fn serves(&self, requirements: &Requirements) -> bool {
        let pending = self.bringing_up.as_ref().and_then(|claim| claim.requirements.as_ref());
        self.size.or_else(|| pending.map(|required| required.size)).is_none_or(|size| size == requirements.size)
            && self
                .environment
                .as_ref()
                .map_or_else(|| pending.is_none_or(|required| required.environment == requirements.environment), |actual| actual.matches(requirements.environment.as_deref(), None))
    }

    pub(crate) fn drop_dead_leases(&mut self) {
        let mut runs_since = system::liveness();
        let dead = self.leases.extract_if(.., |lease| !runs_since(lease.pid, lease.started_at));
        self.orphaned_runs.extend(dead.filter_map(|lease| lease.run));
    }

    pub(crate) fn hold(&mut self, lease: &Lease, workspace: Option<&str>, started_at: u64) {
        self.drop_dead_leases();
        self.leases.push(Lease { started_at, workspace: workspace.map(str::to_owned), ..lease.clone() });
    }

    pub(crate) fn begin_deletion(&mut self, now: u64) {
        let deletion = self.bringing_up.take().and_then(|claim| claim.deletion);
        self.bringing_up = Some(BringingUp { deletion, ..BringingUp::new(Step::Deleting, now) });
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct AutoStop {
    pub(crate) at_ms: u64,
}

impl AutoStop {
    pub(crate) fn observed(deadline: Timestamp) -> Self { Self { at_ms: system::milliseconds(deadline) } }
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
pub(crate) struct Broken {
    pub(crate) reason: String,
    pub(crate) at: u64,
}

// --- [LEASES]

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

    pub(crate) fn same_holder(&self, held: &Self) -> bool { (self.pid, self.started_at) == (held.pid, held.started_at) }
}

// --- [SERVICES]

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

// --- [PROVISIONING]

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Step {
    Starting,
    Connecting,
    Deleting,
    #[default]
    #[serde(other)]
    Checking,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct BringingUp {
    pub(crate) pid: Option<NonZero<u32>>,
    pub(crate) started_at: u64,
    pub(crate) step: Step,
    pub(crate) since: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) requirements: Option<Requirements>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) deletion: Option<PendingDeletion>,
}

impl BringingUp {
    pub(crate) fn new(step: Step, now: u64) -> Self { Self { pid: NonZero::new(std::process::id()), started_at: now, step, since: now, requirements: None, deletion: None } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct PendingDeletion {
    pub(crate) operation: String,
    pub(crate) reason: Removal,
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

impl Start {
    pub(crate) const fn connected_at(&self) -> u64 { self.at.saturating_add(self.starting_ms).saturating_add(self.connecting_ms) }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use store::{StateError, Store};
