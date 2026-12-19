use core::panic::Location;
use std::collections::{BTreeMap, BTreeSet};
use std::process;

use opentelemetry::KeyValue;
use opentelemetry_sdk::metrics::data::{AggregatedMetrics, Metric, MetricData, ResourceMetrics, ScopeMetrics};
use opentelemetry_sdk::metrics::{InMemoryMetricExporter, SdkMeterProvider};
use rasm_telemetry::metrics;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn measurements(resources: &[ResourceMetrics]) -> impl Iterator<Item = &Metric> { resources.iter().flat_map(ResourceMetrics::scope_metrics).flat_map(ScopeMetrics::metrics) }

#[test]
fn process_metrics_export_operating_system_observations_for_self_only() -> Result<(), Failure> {
    let exporter = InMemoryMetricExporter::default();
    let provider = SdkMeterProvider::builder().with_periodic_exporter(exporter.clone()).build();
    let pid = process::id();
    let rss = metrics::process(&provider, move || [pid, u32::MAX])?;
    let held = rss();
    provider.force_flush()?;
    let metrics = exporter.get_finished_metrics()?;
    let observed = measurements(&metrics).map(|metric| (metric.name(), metric)).collect::<BTreeMap<_, _>>();
    let expected = BTreeMap::from([
        ("process.memory.usage", "By"),
        ("process.memory.virtual", "By"),
        ("process.disk.io", "By"),
        ("process.cpu.time", "s"),
        ("process.uptime", "s"),
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        ("process.thread.count", "{thread}"),
        #[cfg(unix)]
        ("process.context_switches", "{context_switch}"),
        #[cfg(unix)]
        ("process.paging.faults", "{fault}"),
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        ("process.unix.file_descriptor.count", "{file_descriptor}"),
    ]);
    assert_eq!(observed.iter().map(|(&name, metric)| (name, metric.unit())).collect::<BTreeMap<_, _>>(), expected);
    let metric = |name| observed.get(name).map(|metric| metric.data());
    let signed_sum = |name| match metric(name) {
        Some(AggregatedMetrics::I64(MetricData::Sum(sum))) => Ok(sum),
        _ => Err(Location::caller()),
    };
    let rss_sum = signed_sum("process.memory.usage")?;
    let own_rss = *held.get(&pid).ok_or(Location::caller())?;
    assert_eq!(held.keys().copied().collect::<Vec<_>>(), [pid]);
    assert!(own_rss > 0, "self RSS must be positive");
    let process = KeyValue::new("process.pid", i64::from(pid));
    assert_eq!(rss_sum.data_points().map(|point| (point.attributes().collect::<Vec<_>>(), u64::try_from(point.value()))).collect::<Vec<_>>(), [(vec![&process], Ok(own_rss))]);

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    let thread_count = {
        let thread_sum = signed_sum("process.thread.count")?;
        assert_eq!(thread_sum.data_points().map(|point| point.attributes().collect::<Vec<_>>()).collect::<Vec<_>>(), [vec![&process]]);
        let thread_count = thread_sum.data_points().next().ok_or(Location::caller())?.value();
        #[cfg(target_os = "linux")]
        assert_eq!(usize::try_from(thread_count), Ok(fs_err::read_dir("/proc/self/task")?.try_fold(0, |count, entry| entry.map(|_| count + 1))?));
        thread_count
    };
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    assert!(thread_count >= 1, "live process must have at least one thread, observed {thread_count}");
    let disk_sum = match metric("process.disk.io") {
        Some(AggregatedMetrics::U64(MetricData::Sum(sum))) => Ok(sum),
        _ => Err(Location::caller()),
    }?;
    let labels = disk_sum.data_points().map(|point| point.attributes().map(|attr| (attr.key.as_str(), attr.value.as_str().into_owned())).collect::<BTreeMap<_, _>>()).collect::<BTreeSet<_>>();
    assert_eq!(
        labels,
        BTreeSet::from([
            BTreeMap::from([("process.pid", pid.to_string()), ("disk.io.direction", "read".to_owned())]),
            BTreeMap::from([("process.pid", pid.to_string()), ("disk.io.direction", "write".to_owned())]),
        ])
    );
    let cpu_sum = match metric("process.cpu.time") {
        Some(AggregatedMetrics::F64(MetricData::Sum(sum))) => Ok(sum),
        _ => Err(Location::caller()),
    }?;
    assert!(cpu_sum.data_points().all(|point| point.value().is_finite() && point.value() >= 0.0), "CPU time must be finite and nonnegative");
    #[cfg(unix)]
    assert_eq!(
        cpu_sum.data_points().map(|point| point.attributes().map(|attr| (attr.key.as_str(), attr.value.as_str().into_owned())).collect::<BTreeMap<_, _>>()).collect::<BTreeSet<_>>(),
        BTreeSet::from([BTreeMap::from([("process.pid", pid.to_string()), ("cpu.mode", "user".to_owned())]), BTreeMap::from([("process.pid", pid.to_string()), ("cpu.mode", "system".to_owned())]),])
    );
    let gauge = match metric("process.uptime") {
        Some(AggregatedMetrics::F64(MetricData::Gauge(gauge))) => Ok(gauge),
        _ => Err(Location::caller()),
    }?;
    assert_eq!(gauge.data_points().map(|point| point.attributes().collect::<Vec<_>>()).collect::<Vec<_>>(), [vec![&process]]);
    assert!(gauge.data_points().all(|point| point.value().is_finite() && point.value() >= 0.0), "uptime must be finite and nonnegative");
    provider.shutdown()?;
    Ok(())
}
