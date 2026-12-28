using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AliasChange {
    Added = (int)rhino_alias_change.added,
    Deleted = (int)rhino_alias_change.deleted,
    Undeleted = (int)rhino_alias_change.undeleted,
    Modified = (int)rhino_alias_change.modified,
    Sorted = (int)rhino_alias_change.sorted,
    Current = (int)rhino_alias_change.current,
}

public closed record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(Option<RhinoDoc> Current, uint PreviousSerial, Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(Option<RhinoDoc> Current, uint PreviousSerial, Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;

    public static EventFamily<ApplicationEvent> Events { get; } = new(nameof(ApplicationEvent),
        static change => change switch {
            ModelessDocumentChanged { Current: var current } => current.Bind(static document => Conversions.Serial(document)),
            TargetDocumentChanged { Current: var current } => current.Bind(static document => Conversions.Serial(document)),
            LazyTimer or AliasesChanged => None,
        },
        EventRow.Of<ApplicationEvent, LazyTimer>(rhino_event_flags.lazy_timer, static _ => Some(new LazyTimer())),
        EventRow.Of<ApplicationEvent, RaisedEvent.OfDocument, ModelessDocumentChanged>(rhino_event_flags.modeless_user_interface_doc_changed,
            static raised => Some(new ModelessDocumentChanged(raised.Document, raised.PreviousSerial, raised.Previous))),
        EventRow.Of<ApplicationEvent, RaisedEvent.OfDocument, TargetDocumentChanged>(rhino_event_flags.target_doc_changed,
            static raised => Some(new TargetDocumentChanged(raised.Document, raised.PreviousSerial, raised.Previous))),
        EventRow.Of<ApplicationEvent, RaisedEvent.OfAlias, AliasesChanged>(rhino_event_flags.alias_table,
            static raised => Some(new AliasesChanged((AliasChange)raised.Change, raised.Index, raised.Previous))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ApplicationEvents {
    public static HostEvent<Unit> Initialized { get; } = Notified(static h => RhinoApp.Initialized += h, static h => RhinoApp.Initialized -= h);

    public static HostEvent<Unit> Closing { get; } = Notified(static h => RhinoApp.Closing += h, static h => RhinoApp.Closing -= h);

    public static HostEvent<Unit> EscapeKeyPressed { get; } = Notified(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h);

    public static HostEvent<Unit> MainLoop { get; } = Notified(static h => RhinoApp.MainLoop += h, static h => RhinoApp.MainLoop -= h);

    public static HostEvent<Unit> RendererChanged { get; } = Notified(static h => RhinoApp.RendererChanged += h, static h => RhinoApp.RendererChanged -= h);

    public static HostEvent<LicenseStateChangedEventArgs> LicenseStateChanged { get; } =
        HostEvent.Of<LicenseStateChangedEventArgs>(static h => RhinoApp.LicenseStateChanged += h, static h => RhinoApp.LicenseStateChanged -= h);

    private static HostEvent<Unit> Notified(Action<EventHandler> add, Action<EventHandler> remove, [CallerMemberName] string label = "")
        => HostEvent.Of<EventHandler, EventArgs>(add, remove, static deliver => (_, args) => deliver(args), label).Signal();
}
