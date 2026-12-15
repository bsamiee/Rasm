use std::collections::{BTreeMap, BTreeSet};
use std::process;

use opentelemetry::KeyValue;
use opentelemetry_sdk::metrics::data::{AggregatedMetrics, MetricData, ResourceMetrics, ScopeMetrics};
use opentelemetry_sdk::metrics::{InMemoryMetricExporter, SdkMeterProvider};
use rasm_telemetry::metrics;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn process_metrics_export_operating_system_observations_for_self_only() -> Result<(), Failure> {
    let exporter = InMemoryMetricExporter::default();
    let provider = SdkMeterProvider::builder().with_periodic_exporter(exporter.clone()).build();
    let pid = process::id();
    let rss = metrics::process(&provider, move || [pid, u32::MAX])?;
    let held = rss();
    provider.force_flush()?;
    let metrics = exporter.get_finished_metrics()?;
    let observed = metrics.iter().flat_map(ResourceMetrics::scope_metrics).flat_map(ScopeMetrics::metrics).map(|metric| (metric.name(), metric)).collect::<BTreeMap<_, _>>();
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
    let rss_metric = observed.get("process.memory.usage").ok_or(Failure::Missing(Missing::RssMetric))?;
    let rss_sum = match rss_metric.data() {
        AggregatedMetrics::I64(MetricData::Sum(rss_sum)) => Ok(rss_sum),
        _ => Err(Failure::Missing(Missing::RssSum)),
    }?;
    let own_rss = *held.get(&pid).ok_or(Failure::Missing(Missing::SelfRss))?;
    assert_eq!(held.keys().copied().collect::<Vec<_>>(), vec![pid]);
    assert!(own_rss > 0, "self RSS must be positive");
    assert_eq!(rss_sum.data_points().map(|point| (point.attributes().cloned().collect::<Vec<_>>(), u64::try_from(point.value()))).collect::<Vec<_>>(), vec![(
        vec![KeyValue::new("process.pid", i64::from(pid))],
        Ok(own_rss)
    )]);

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    let thread_count = {
        let thread_metric = observed.get("process.thread.count").ok_or(Failure::Missing(Missing::ThreadMetric))?;
        let thread_sum = match thread_metric.data() {
            AggregatedMetrics::I64(MetricData::Sum(thread_sum)) => Ok(thread_sum),
            _ => Err(Failure::Missing(Missing::ThreadCountSum)),
        }?;
        let thread_points = thread_sum.data_points().collect::<Vec<_>>();
        assert_eq!(thread_points.iter().map(|point| point.attributes().cloned().collect::<Vec<_>>()).collect::<Vec<_>>(), vec![vec![KeyValue::new("process.pid", i64::from(pid))]]);
        #[cfg(target_os = "linux")]
        let threads = fs_err::read_dir("/proc/self/task")?.collect::<Result<Vec<_>, _>>()?;
        #[cfg(target_os = "linux")]
        assert_eq!(usize::try_from(thread_points[0].value()), Ok(threads.len()));
        thread_points[0].value()
    };
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    assert!(thread_count >= 1, "live process must have at least one thread, observed {thread_count}");
    let disk = observed.get("process.disk.io").ok_or(Failure::Missing(Missing::DiskIoMetric))?;
    let disk_sum = match disk.data() {
        AggregatedMetrics::U64(MetricData::Sum(disk_sum)) => Ok(disk_sum),
        _ => Err(Failure::Missing(Missing::DiskIoCounter)),
    }?;
    let labels = disk_sum.data_points().map(|point| point.attributes().map(|attr| (attr.key.as_str(), attr.value.as_str().into_owned())).collect::<BTreeMap<_, _>>()).collect::<BTreeSet<_>>();
    assert_eq!(
        labels,
        BTreeSet::from([
            BTreeMap::from([("process.pid", pid.to_string()), ("disk.io.direction", "read".to_owned())]),
            BTreeMap::from([("process.pid", pid.to_string()), ("disk.io.direction", "write".to_owned())]),
        ])
    );
    let cpu = observed.get("process.cpu.time").ok_or(Failure::Missing(Missing::CpuTimeMetric))?;
    let cpu_sum = match cpu.data() {
        AggregatedMetrics::F64(MetricData::Sum(cpu_sum)) => Ok(cpu_sum),
        _ => Err(Failure::Missing(Missing::CpuTimeCounter)),
    }?;
    let points = cpu_sum.data_points().collect::<Vec<_>>();
    assert!(points.iter().all(|point| point.value().is_finite() && point.value() >= 0.0), "CPU time must be finite and nonnegative");
    #[cfg(unix)]
    assert_eq!(
        points.iter().map(|point| point.attributes().map(|attr| (attr.key.as_str(), attr.value.as_str().into_owned())).collect::<BTreeMap<_, _>>()).collect::<BTreeSet<_>>(),
        BTreeSet::from([BTreeMap::from([("process.pid", pid.to_string()), ("cpu.mode", "user".to_owned())]), BTreeMap::from([("process.pid", pid.to_string()), ("cpu.mode", "system".to_owned())]),])
    );
    let uptime = observed.get("process.uptime").ok_or(Failure::Missing(Missing::ProcessUptime))?;
    let gauge = match uptime.data() {
        AggregatedMetrics::F64(MetricData::Gauge(gauge)) => Ok(gauge),
        _ => Err(Failure::Missing(Missing::UptimeGauge)),
    }?;
    assert_eq!(gauge.data_points().map(|point| point.attributes().cloned().collect::<Vec<_>>()).collect::<Vec<_>>(), vec![vec![KeyValue::new("process.pid", i64::from(pid))]]);
    assert!(gauge.data_points().all(|point| point.value().is_finite() && point.value() >= 0.0), "uptime must be finite and nonnegative");
    provider.shutdown()?;
    Ok(())
}
