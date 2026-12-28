using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AliasChange {
    Added = (int)rhino_alias_event.added,
    Deleted = (int)rhino_alias_event.deleted,
    Undeleted = (int)rhino_alias_event.undeleted,
    Modified = (int)rhino_alias_event.modified,
    Sorted = (int)rhino_alias_event.sorted,
    Current = (int)rhino_alias_event.current,
}

public closed record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(uint PreviousSerial, Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(uint PreviousSerial, Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;

    public static EventFamily<ApplicationEvent> Events { get; } = new(nameof(ApplicationEvent), static _ => Option<uint>.None,
        EventRow.Of<ApplicationEvent, LazyTimer>(rhino_event_kind.lazy_timer, static _ => Some(new LazyTimer())),
        EventRow.Of<ApplicationEvent, ModelessDocumentChanged>(rhino_event_kind.modeless_user_interface_doc_changed,
            static raised => Some(new ModelessDocumentChanged(raised.DocumentSerial, raised.Document))),
        EventRow.Of<ApplicationEvent, TargetDocumentChanged>(rhino_event_kind.target_doc_changed,
            static raised => Some(new TargetDocumentChanged(raised.DocumentSerial, raised.Document))),
        EventRow.Of<ApplicationEvent, AliasesChanged>(rhino_event_kind.alias_table, static raised => Some(new AliasesChanged(
            (AliasChange)raised.Value, raised.Index,
            Conversions.Present(raised.Previous is not 0, raised.Texts).Map(texts => new CommandAlias(texts.First, texts.Second, raised.Flag))))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ApplicationEvents {
    public static HostEvent<Unit> Closing { get; } = Notified(static h => RhinoApp.Closing += h, static h => RhinoApp.Closing -= h);

    public static HostEvent<Unit> EscapeKeyPressed { get; } = Notified(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h);

    public static HostEvent<Unit> MainLoop { get; } = Notified(static h => RhinoApp.MainLoop += h, static h => RhinoApp.MainLoop -= h);

    public static HostEvent<Unit> RendererChanged { get; } = Notified(static h => RhinoApp.RendererChanged += h, static h => RhinoApp.RendererChanged -= h);

    public static HostEvent<LicenseStateChangedEventArgs> LicenseStateChanged { get; } =
        HostEvent.Of<LicenseStateChangedEventArgs>(static h => RhinoApp.LicenseStateChanged += h, static h => RhinoApp.LicenseStateChanged -= h);

    private static HostEvent<Unit> Notified(Action<EventHandler> add, Action<EventHandler> remove, [CallerMemberName] string label = "")
        => HostEvent.Of<EventHandler, EventArgs>(add, remove, static deliver => (_, args) => deliver(args), label).Signal();
}
