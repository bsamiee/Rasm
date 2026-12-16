use core::iter;
use core::time::Duration;
use std::collections::{BTreeMap, BTreeSet};
#[cfg(unix)]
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
use opentelemetry::metrics::MeterProvider;
#[cfg(unix)]
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use opentelemetry_semantic_conventions::attribute::{CPU_MODE, DISK_IO_DIRECTION, PROCESS_CONTEXT_SWITCH_TYPE, PROCESS_PID, SYSTEM_PAGING_FAULT_TYPE};
#[cfg(unix)]
use opentelemetry_semantic_conventions::metric::PROCESS_UNIX_FILE_DESCRIPTOR_COUNT;
use opentelemetry_semantic_conventions::metric::{
    PROCESS_CONTEXT_SWITCHES, PROCESS_CPU_TIME, PROCESS_DISK_IO, PROCESS_MEMORY_USAGE, PROCESS_MEMORY_VIRTUAL, PROCESS_PAGING_FAULTS, PROCESS_THREAD_COUNT, PROCESS_UPTIME,
};
use sysinfo::{MINIMUM_CPU_UPDATE_INTERVAL, Pid, Process, ProcessRefreshKind, ProcessesToUpdate, System};
use tokio::time::Instant;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Usage {
    cpu: Result<[Duration; 2], Duration>,
    switches: Option<[u64; 2]> = None,
    faults: Option<[u64; 2]> = None,
    threads: Option<i64> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn process<I>(provider: &dyn MeterProvider, pids: impl Fn() -> I + Send + Sync + 'static) -> Result<impl Fn() -> BTreeMap<u32, u64> + Send + Sync + 'static, sysinfo::Error>
where I: IntoIterator<Item = u32> {
    fn measured<I, T>((listed, held): &(impl Fn() -> I, Mutex<(System, Vec<(Pid, Usage)>, Option<Instant>)>), measure: impl Fn(&Process, Usage) -> Option<T>) -> Vec<(KeyValue, T)>
    where I: IntoIterator<Item = u32> {
        let read_usage = |observed: &Process| {
            let total = Duration::from_millis(observed.accumulated_cpu_time());
            #[cfg(unix)]
            let own = (observed.pid().as_u32() == process::id())
                .then(|| getrusage(UsageWho::RUSAGE_SELF))
                .and_then(|usage| usage.inspect_err(|source| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(source), "resource usage unreadable")).ok());
            #[cfg(target_os = "macos")]
            let task = i32::try_from(observed.pid().as_u32())
                .ok()
                .and_then(|pid| pidinfo::<TaskInfo>(pid, 0).inspect_err(|source| tracing::debug!({ EXCEPTION_MESSAGE } = source.as_str(), { PROCESS_PID } = pid, "task information unreadable")).ok());
            #[cfg(target_os = "macos")]
            let split = || {
                let task = task?;
                let user = u128::from(task.pti_total_user);
                let ticks = user + u128::from(task.pti_total_system);
                let user = Duration::from_nanos_u128(total.as_nanos().checked_mul(user)?.checked_div(ticks)?);
                Some([user, total.checked_sub(user)?])
            };
            #[cfg(unix)]
            let modes = own.and_then(|usage| [usage.user_time(), usage.system_time()].try_map(|spent| u64::try_from(spent.num_microseconds()).ok().map(Duration::from_micros)));
            Usage {
                cpu: cfg_select! {
                    target_os = "macos" => modes.or_else(split).ok_or(total),
                    unix => modes.ok_or(total),
                    _ => Err(total),
                },
                #[cfg(unix)]
                switches: own.and_then(|usage| [usage.voluntary_context_switches(), usage.involuntary_context_switches()].try_map(|count| u64::try_from(count).ok())),
                #[cfg(unix)]
                faults: own.and_then(|usage| [usage.major_page_faults(), usage.minor_page_faults()].try_map(|count| u64::try_from(count).ok())),
                #[cfg(target_os = "macos")]
                threads: task.map(|task| i64::from(task.pti_threadnum)),
                ..
            }
        };
        held.with_mut(|(system, pids, refreshed)| {
            refreshed.is_none_or(|at| at.elapsed() >= MINIMUM_CPU_UPDATE_INTERVAL).then(|| {
                let named = Vec::from_iter(BTreeSet::from_iter(listed().into_iter().map(Pid::from_u32)));
                system.refresh_processes_specifics(ProcessesToUpdate::Some(&named), true, ProcessRefreshKind::nothing().with_memory().with_cpu().with_disk_usage().with_tasks());
                *pids = named.into_iter().filter_map(|pid| system.process(pid)).map(|process| (process.pid(), read_usage(process))).collect();
                *refreshed = Some(Instant::now());
            });
            pids.iter().filter_map(|&(pid, usage)| Some((KeyValue::new(PROCESS_PID, i64::from(pid.as_u32())), measure(system.process(pid)?, usage)?))).collect()
        })
    }
    const BYTES: &str = "By";
    const SECONDS: &str = "s";
    let pids = Arc::new((pids, Mutex::new((System::new()?, Vec::new(), None))));
    let meter = provider.meter_with_scope(crate::scope(env!("CARGO_PKG_NAME")));
    let levels: &[(&str, &str, fn(&Process, Usage) -> Option<i64>)] = &[
        (PROCESS_MEMORY_USAGE, BYTES, |process, _| Some(process.memory().saturating_cast())),
        (PROCESS_MEMORY_VIRTUAL, BYTES, |process, _| Some(process.virtual_memory().saturating_cast())),
        (PROCESS_THREAD_COUNT, "{thread}", |process, usage| usage.threads.or_else(|| process.tasks().map(|tasks| tasks.len().saturating_add(1).saturating_cast()))),
        #[cfg(unix)]
        (PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, "{file_descriptor}", |process, _| process.open_files().map(usize::saturating_cast)),
    ];
    levels.iter().for_each(|&(name, unit, measure)| {
        let pids = pids.clone();
        meter.i64_observable_up_down_counter(name).with_unit(unit).with_callback(move |observer| measured(&pids, measure).into_iter().for_each(|(pid, count)| observer.observe(count, &[pid]))).build();
    });
    let kinds: [(&str, &str, &str, [&str; 2], fn(&Process, Usage) -> Option<[u64; 2]>); _] = [
        (PROCESS_CONTEXT_SWITCHES, "{context_switch}", PROCESS_CONTEXT_SWITCH_TYPE, ["voluntary", "involuntary"], |_, usage| usage.switches),
        (PROCESS_PAGING_FAULTS, "{fault}", SYSTEM_PAGING_FAULT_TYPE, ["major", "minor"], |_, usage| usage.faults),
        (PROCESS_DISK_IO, BYTES, DISK_IO_DIRECTION, ["read", "write"], |process, _| {
            let moved = process.disk_usage();
            Some([moved.total_read_bytes, moved.total_written_bytes])
        }),
    ];
    kinds.into_iter().for_each(|(name, unit, key, labels, measure)| {
        let pids = pids.clone();
        meter
            .u64_observable_counter(name)
            .with_unit(unit)
            .with_callback(move |observer| {
                measured(&pids, measure)
                    .into_iter()
                    .flat_map(|(pid, counts)| iter::zip(iter::repeat(pid), iter::zip(labels, counts)))
                    .for_each(|(pid, (kind, count))| observer.observe(count, &[pid, KeyValue::new(key, kind)]));
            })
            .build();
    });
    let (lived, read) = (pids.clone(), pids.clone());
    meter
        .f64_observable_counter(PROCESS_CPU_TIME)
        .with_unit(SECONDS)
        .with_callback(move |observer| {
            let spent = measured(&pids, |_, usage| Some(usage.cpu));
            spent
                .iter()
                .filter_map(|(pid, cpu)| Some((pid, cpu.ok()?)))
                .flat_map(|(pid, modes)| iter::zip(iter::repeat(pid), iter::zip(["user", "system"], modes)))
                .for_each(|(pid, (mode, spent))| observer.observe(spent.as_secs_f64(), &[pid.clone(), KeyValue::new(CPU_MODE, mode)]));
            spent.iter().filter_map(|(pid, cpu)| Some((pid, cpu.err()?))).for_each(|(pid, total)| observer.observe(total.as_secs_f64(), slice::from_ref(pid)));
        })
        .build();
    meter
        .f64_observable_gauge(PROCESS_UPTIME)
        .with_unit(SECONDS)
        .with_callback(move |observer| {
            measured(&lived, |process, _| Some(Duration::from_secs(process.run_time()).as_secs_f64())).into_iter().for_each(|(pid, seconds)| observer.observe(seconds, &[pid]))
        })
        .build();
    Ok(move || measured(&read, |process, _| Some((process.pid().as_u32(), process.memory()))).into_iter().map(|(_, reading)| reading).collect())
}
