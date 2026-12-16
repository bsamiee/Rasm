using System.Diagnostics.Tracing;
using BenchmarkDotNet.Engines;

namespace Rasm.Benchmarking;

public abstract class EngineListener : EventListener {
    private volatile EngineEventSource? _engine;

    private protected Option<EngineEventSource> Engine => Optional(_engine);

    private protected Unit Listen() => Engine.Iter(engine => EnableEvents(engine, EventLevel.Informational));

    private protected Unit Mute() => Engine.Iter(DisableEvents);

    protected override void OnEventSourceCreated(EventSource eventSource) => _engine = eventSource as EngineEventSource ?? _engine;
}
