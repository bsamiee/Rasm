use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use rasm_boat::EnvironmentPin;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use uuid::Uuid;

use crate::base::BaseRecord;
use crate::pool::OVERLOADED_PERCENT;
use crate::pool::starts::LimitsCache;
use crate::provider::environment_warning;
use crate::sync::Held;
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

    pub(crate) fn waiting(&self, environment: Option<&str>, now: u64) -> usize {
        let refused_at = self.refusal.as_ref().map_or(0, |refusal| refusal.at);
        let mut covered = BTreeSet::new();
        let mut runs_since = system::liveness();
        self.waiting
            .iter()
            .filter(|&(&pid, &since)| {
                since > refused_at
                    && runs_since(pid, since)
                    && !self.waiting_workspaces.get(&pid).is_some_and(|workspace| {
                        self.working_member(workspace, None).is_some_and(|member| member.is_usable(now) && !member.is_occupied() && member.serves(environment) && covered.insert(workspace))
                    })
            })
            .count()
    }

    pub(crate) fn has_no_start(&self, now: u64) -> bool { self.starts_free_at.is_some_and(|at| at > now) }

    pub(crate) fn builder(&self) -> Option<&Member> { self.members.iter().find(|member| member.role == Role::Builder) }

    pub(crate) fn find(&self, key: &str) -> Option<&Member> { self.members.iter().find(|member| member.is(key)) }

    pub(crate) fn find_mut(&mut self, key: &str) -> Option<&mut Member> { self.members.iter_mut().find(|member| member.is(key)) }

    pub(crate) fn remove(&mut self, key: &str) -> Option<Member> { self.members.extract_if(.., |member| member.is(key)).next() }

    pub(crate) fn drop_leases_of(&mut self, pid: u32) { self.members.iter_mut().for_each(|member| member.leases.retain(|lease| lease.pid != pid)); }

    pub(crate) fn add(&mut self, name: String, role: Role, now: u64) -> &mut Member {
        self.members.push_mut(Member { create_key: Uuid::new_v4().to_string(), name, role, created_at: now, ..Member::default() })
    }

    pub(crate) fn vacancies(&self, project: &str, count: usize) -> Vec<String> {
        let prefix = format!("bp-{project}-");
        let used: BTreeSet<_> = self.members.iter().filter_map(|member| member.name.strip_prefix(&prefix)?.parse::<usize>().ok()).collect();
        (1..).filter(|index| !used.contains(index)).take(count).map(|index| format!("{prefix}{index}")).collect()
    }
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
    pub(crate) create_key: String,
    pub(crate) name: String,
    pub(crate) role: Role,
    pub(crate) affinity: Option<String>,
    pub(crate) last_workspace: Option<String>,
    pub(crate) thread_mib_per_second: Option<u32>,
    pub(crate) cpu_steal_percent: Option<u8>,
    pub(crate) leases: Vec<Lease>,
    pub(crate) bringing_up: Option<BringingUp>,
    pub(crate) sync: Held,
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
    pub(crate) services: Vec<Value>,
    #[serde(flatten)]
    pub(crate) rest: Map<String, Value>,
}

impl Member {
    pub(crate) fn is(&self, key: &str) -> bool { self.name == key || self.create_key == key || self.id.as_deref() == Some(key) }

    pub(crate) fn live_leases(&self) -> impl Iterator<Item = &Lease> {
        let mut runs_since = system::liveness();
        self.leases.iter().filter(move |lease| runs_since(lease.pid, lease.started_at))
    }

    pub(crate) fn claimed(&self) -> Option<&BringingUp> { self.bringing_up.as_ref().filter(|claim| system::liveness()(claim.pid, claim.started_at)) }

    pub(crate) fn holders(&self) -> Vec<String> {
        let leases = self.live_leases().map(|lease| format!("pid {} ({})", lease.pid, lease.label));
        leases.chain(self.claimed().map(|claim| format!("pid {} (starting it)", claim.pid))).collect()
    }

    pub(crate) fn is_unowned(&self) -> bool { self.affinity.as_ref().is_none_or(|workspace| !Path::new(workspace).is_dir()) }

    pub(crate) fn busy(&self) -> bool { self.live_leases().next().is_some() || self.claimed().is_some() }

    pub(crate) fn is_occupied(&self) -> bool { self.live_leases().any(|lease| !lease.shared && lease.pid != std::process::id()) }

    pub(crate) fn is_usable(&self, now: u64) -> bool {
        self.id.is_some() && self.broken.is_none() && self.claimed().is_none() && (self.auto_stop.is_none_or(|stop| stop.at_ms > now) || self.live_leases().next().is_some())
    }

    pub(crate) fn running(&self, now: u64) -> bool { self.id.is_some() && self.auto_stop.is_none_or(|stop| stop.at_ms > now) }

    pub(crate) fn is_overloaded(&self) -> bool { self.cpu_steal_percent.is_some_and(|percent| percent >= OVERLOADED_PERCENT) }

    pub(crate) fn is_idle(&self, now: u64) -> bool { self.running(now) && self.broken.is_none() && !self.busy() }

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
