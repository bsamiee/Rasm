using System.Diagnostics.Tracing;
using BenchmarkDotNet.Engines;

namespace Rasm.Benchmarking;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class EngineListener : EventListener {
    private volatile EventSource? _engine;

    private protected Option<EventSource> Engine => Optional(_engine);

    private protected Unit Listen() => Engine.Iter(engine => EnableEvents(engine, EventLevel.Informational));

    private protected Unit Mute() => Engine.Iter(DisableEvents);

    protected override void OnEventSourceCreated(EventSource eventSource) =>
        _engine = eventSource.Name is EngineEventSource.SourceName ? eventSource : _engine;
}
