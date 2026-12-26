use core::iter;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
#[cfg(unix)]
use std::process;
use std::slice;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

#[cfg(target_os = "macos")]
use libproc::proc_pid::pidinfo;
#[cfg(target_os = "macos")]
use libproc::task_info::TaskInfo;
#[cfg(unix)]
use nix::sys::resource::{UsageWho, getrusage};
#[cfg(unix)]
use nix::sys::time::TimeValLike as _;
use opentelemetry::KeyValue;
use opentelemetry::metrics::{AsyncInstrument, Meter, MeterProvider};
use opentelemetry_semantic_conventions::attribute::{CPU_MODE, DISK_IO_DIRECTION, EXCEPTION_MESSAGE, PROCESS_PID};
#[cfg(unix)]
use opentelemetry_semantic_conventions::attribute::{PROCESS_CONTEXT_SWITCH_TYPE, SYSTEM_PAGING_FAULT_TYPE};
#[cfg(unix)]
use opentelemetry_semantic_conventions::metric::{PROCESS_CONTEXT_SWITCHES, PROCESS_PAGING_FAULTS, PROCESS_UNIX_FILE_DESCRIPTOR_COUNT};
use opentelemetry_semantic_conventions::metric::{PROCESS_CPU_TIME, PROCESS_DISK_IO, PROCESS_MEMORY_USAGE, PROCESS_MEMORY_VIRTUAL, PROCESS_THREAD_COUNT, PROCESS_UPTIME};
use sysinfo::{MINIMUM_CPU_UPDATE_INTERVAL, Pid, Process, ProcessRefreshKind, ProcessesToUpdate, System};
use tokio::time::Instant;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ProcessDetail {
    #[default]
    Basic,
    Detailed,
}

struct Detailed {
    virtual_memory: u64,
    uptime: Duration,
    disk_io: [u64; 2],
    #[cfg(unix)]
    switches: Option<[u64; 2]>,
    #[cfg(unix)]
    faults: Option<[u64; 2]>,
    threads: Option<i64>,
    #[cfg(unix)]
    descriptors: Option<i64>,
}

impl Detailed {
    fn register<F>(meter: &Meter, sample: &Arc<F>)
    where F: Fn() -> Arc<Vec<Usage>> + Send + Sync + 'static {
        const BYTES: &str = "By";
        const SECONDS: &str = "s";

        let levels: [(&str, &str, fn(&Self) -> Option<i64>); _] = [
            (PROCESS_MEMORY_VIRTUAL, BYTES, |detailed| Some(detailed.virtual_memory.saturating_cast())),
            (PROCESS_THREAD_COUNT, "{thread}", |detailed| detailed.threads),
            #[cfg(unix)]
            (PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, "{file_descriptor}", |detailed| detailed.descriptors),
        ];
        levels.into_iter().for_each(|(name, unit, measure)| {
            let sample = sample.clone();
            meter
                .i64_observable_up_down_counter(name)
                .with_unit(unit)
                .with_callback(move |observer| {
                    sample().iter().filter_map(|usage| Some((usage, measure(usage.detailed.as_ref()?)?))).for_each(|(usage, count)| observer.observe(count, &[usage.attribute()]));
                })
                .build();
        });

        let kinds: [(&str, &str, &str, [&str; 2], fn(&Self) -> Option<[u64; 2]>); _] = [
            #[cfg(unix)]
            (PROCESS_CONTEXT_SWITCHES, "{context_switch}", PROCESS_CONTEXT_SWITCH_TYPE, ["voluntary", "involuntary"], |detailed| detailed.switches),
            #[cfg(unix)]
            (PROCESS_PAGING_FAULTS, "{fault}", SYSTEM_PAGING_FAULT_TYPE, ["major", "minor"], |detailed| detailed.faults),
            (PROCESS_DISK_IO, BYTES, DISK_IO_DIRECTION, ["read", "write"], |detailed| Some(detailed.disk_io)),
        ];
        kinds.into_iter().for_each(|(name, unit, key, labels, measure)| {
            let (sample, labels) = (sample.clone(), labels.map(|kind| KeyValue::new(key, kind)));
            meter
                .u64_observable_counter(name)
                .with_unit(unit)
                .with_callback(move |observer| {
                    sample().iter().filter_map(|usage| Some((usage, measure(usage.detailed.as_ref()?)?))).for_each(|(usage, counts)| usage.observe(observer, counts, &labels));
                })
                .build();
        });

        let uptime = sample.clone();
        meter
            .f64_observable_gauge(PROCESS_UPTIME)
            .with_unit(SECONDS)
            .with_callback(move |observer| {
                uptime().iter().filter_map(|usage| Some((usage, usage.detailed.as_ref()?))).for_each(|(usage, detailed)| observer.observe(detailed.uptime.as_secs_f64(), &[usage.attribute()]));
            })
            .build();
    }
}

struct Usage {
    pid: u32,
    memory: u64,
    cpu: Result<[Duration; 2], Duration>,
    detailed: Option<Detailed>,
}

impl Usage {
    fn sample(value: &Process, detail: ProcessDetail) -> Self {
        let (pid, total) = (value.pid().as_u32(), Duration::from_millis(value.accumulated_cpu_time()));
        #[cfg(unix)]
        let own = (pid == process::id())
            .then(|| getrusage(UsageWho::RUSAGE_SELF))
            .and_then(|usage| usage.inspect_err(|source| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(source), "resource usage unreadable")).ok());
        #[cfg(unix)]
        let modes = own.and_then(|usage| [usage.user_time(), usage.system_time()].try_map(|spent| u64::try_from(spent.num_microseconds()).ok().map(Duration::from_micros)));
        #[cfg(target_os = "macos")]
        let task = (detail == ProcessDetail::Detailed || modes.is_none())
            .then(|| i32::try_from(pid).ok())
            .flatten()
            .and_then(|pid| pidinfo::<TaskInfo>(pid, 0).inspect_err(|source| tracing::debug!({ EXCEPTION_MESSAGE } = source.as_str(), { PROCESS_PID } = pid, "task information unreadable")).ok());
        #[cfg(target_os = "macos")]
        let split = || {
            let task = task?;
            let user = u128::from(task.pti_total_user);
            let ticks = user + u128::from(task.pti_total_system);
            let user = Duration::from_nanos_u128(total.as_nanos().checked_mul(user)?.checked_div(ticks)?);
            Some([user, total.checked_sub(user)?])
        };
        let detailed = (detail == ProcessDetail::Detailed).then(|| {
            let disk = value.disk_usage();
            let threads = value.tasks().map(|tasks| tasks.len().saturating_add(1).saturating_cast());
            Detailed {
                virtual_memory: value.virtual_memory(),
                uptime: Duration::from_secs(value.run_time()),
                disk_io: [disk.total_read_bytes, disk.total_written_bytes],
                #[cfg(unix)]
                switches: own.and_then(|usage| [usage.voluntary_context_switches(), usage.involuntary_context_switches()].try_map(|count| u64::try_from(count).ok())),
                #[cfg(unix)]
                faults: own.and_then(|usage| [usage.major_page_faults(), usage.minor_page_faults()].try_map(|count| u64::try_from(count).ok())),
                threads: cfg_select! {
                    target_os = "macos" => task.map(|task| i64::from(task.pti_threadnum)).or(threads),
                    _ => threads,
                },
                #[cfg(unix)]
                descriptors: value.open_files().map(usize::saturating_cast),
            }
        });
        Self {
            pid,
            memory: value.memory(),
            cpu: cfg_select! {
                target_os = "macos" => modes.or_else(split).ok_or(total),
                unix => modes.ok_or(total),
                _ => Err(total),
            },
            detailed,
        }
    }

    fn attribute(&self) -> KeyValue { KeyValue::new(PROCESS_PID, i64::from(self.pid)) }

    fn observe<T>(&self, instrument: &dyn AsyncInstrument<T>, values: [T; 2], labels: &[KeyValue; 2]) {
        let pid = self.attribute();
        iter::zip(values, labels).for_each(|(value, label)| instrument.observe(value, &[pid.clone(), label.clone()]));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn process<I>(
    provider: &dyn MeterProvider,
    detail: ProcessDetail,
    pids: impl Fn() -> I + Send + Sync + 'static,
) -> Result<impl Fn() -> BTreeMap<u32, u64> + Send + Sync + 'static, sysinfo::Error>
where
    I: IntoIterator<Item = u32>,
{
    const BYTES: &str = "By";
    const SECONDS: &str = "s";

    let refresh = match detail {
        ProcessDetail::Basic => ProcessRefreshKind::nothing().with_memory().with_cpu(),
        ProcessDetail::Detailed => ProcessRefreshKind::nothing().with_memory().with_cpu().with_disk_usage().with_tasks(),
    };
    let system = Mutex::new((System::new()?, Vec::new(), Arc::new(Vec::new()), None));
    let sample = Arc::new(move || {
        let mut held = system.lock();
        let (host, named, observations, refreshed) = &mut *held;
        refreshed.is_none_or(|at: Instant| at.elapsed() >= MINIMUM_CPU_UPDATE_INTERVAL).then(|| {
            named.clear();
            named.extend(pids().into_iter().map(Pid::from_u32));
            named.sort_unstable();
            named.dedup();
            host.processes()
                .keys()
                .any(|pid| named.binary_search(pid).is_err())
                .then(System::new)
                .transpose()
                .inspect_err(|source| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(source), "process cache could not be refreshed"))
                .into_iter()
                .flatten()
                .for_each(|fresh| *host = fresh);
            host.refresh_processes_specifics(ProcessesToUpdate::Some(named), true, refresh);
            let current = named.iter().filter_map(|&pid| host.process(pid)).map(|entry| Usage::sample(entry, detail));
            match Arc::get_mut(observations) {
                Some(samples) => {
                    samples.clear();
                    samples.extend(current);
                }
                None => *observations = Arc::new(current.collect()),
            }
            *refreshed = Some(Instant::now());
        });
        observations.clone()
    });

    let meter = provider.meter_with_scope(crate::spans::scope(env!("CARGO_PKG_NAME")));
    let memory = sample.clone();
    meter
        .i64_observable_up_down_counter(PROCESS_MEMORY_USAGE)
        .with_unit(BYTES)
        .with_callback(move |observer| {
            memory().iter().for_each(|usage| observer.observe(usage.memory.saturating_cast(), &[usage.attribute()]));
        })
        .build();

    let cpu = sample.clone();
    let modes = ["user", "system"].map(|mode| KeyValue::new(CPU_MODE, mode));
    meter
        .f64_observable_counter(PROCESS_CPU_TIME)
        .with_unit(SECONDS)
        .with_callback(move |observer| {
            cpu().iter().for_each(|usage| match usage.cpu {
                Ok(times) => usage.observe(observer, times.each_ref().map(Duration::as_secs_f64), &modes),
                Err(total) => observer.observe(total.as_secs_f64(), slice::from_ref(&usage.attribute())),
            });
        })
        .build();

    (detail == ProcessDetail::Detailed).then(|| Detailed::register(&meter, &sample));

    Ok(move || sample().iter().map(|usage| (usage.pid, usage.memory)).collect())
}
