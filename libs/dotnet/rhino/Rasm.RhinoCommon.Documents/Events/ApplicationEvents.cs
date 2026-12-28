using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Events;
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

public enum RuiFileChange { Opened, Closed, MacroAdded, MacroDeleted, MacroModified }

[Description("Function another plug-in, or Rhino itself, calls by its name")]
public sealed record NamedCallback(string Name) {
    private const string HandledEntry = "handled";

    public IO<Unit> Register(Func<NamedParametersEventArgs, IO<Unit>> react)
        => Scopes.Acquired(IO.lift(() =>
                from valid in Fault.Unless(!string.IsNullOrEmpty(Name) && !Name.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, Name)
                from free in Fault.Unless(Registered(owner: null)?.ContainsKey(Name) is not true, RhinoReason.Taken, Name)
                let handler = new EventHandler<NamedParametersEventArgs>((_, args) => ignore(Session.Run(
                    (IO.lift(() => react(args)).Flatten() >> IO.lift(() => args.Set(HandledEntry, value: true))).OnMainThread, Name)))
                from registered in Try.lift(() => HostUtils.RegisterNamedCallback(Name, handler)).Run().MapFail(error => Remove(handler).Return(error))
                select handler).OnMainThread,
            handler => IO.lift(() => Remove(handler)).OnMainThread).Map(unit);

    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "_namedCallbacks")]
    private static extern ref Dictionary<string, EventHandler<NamedParametersEventArgs>>? Registered([UnsafeAccessorType("Rhino.Runtime.HostUtils, RhinoCommon")] object? owner);

    private Unit Remove(EventHandler<NamedParametersEventArgs> handler)
        => ReferenceEquals(Registered(owner: null)?.GetValueOrDefault(Name), handler) ? fun(() => HostUtils.RemoveNamedCallback(Name))() : unit;

    public static Option<Unit> Handled(NamedParametersEventArgs args) => Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);

    public IO<T> Call<T>(Action<NamedParametersEventArgs> arguments, Func<NamedParametersEventArgs, Option<T>> read)
        => (from args in use(static () => new NamedParametersEventArgs())
            from entered in IO.lift(() => arguments(args))
            from executed in IO.lift(() => Fault.Unless(HostUtils.ExecuteNamedCallback(Name, args), RhinoReason.Declined, Name))
            from value in IO.lift(Conversions.Required(read(args), subject: Name))
            select value).Bracket().OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class ApplicationEvents {
    public static HostEvent<Unit> Initialized { get; } = HostEvent.Of(static h => RhinoApp.Initialized += h, static h => RhinoApp.Initialized -= h);

    public static HostEvent<Unit> Closing { get; } = HostEvent.Of(static h => RhinoApp.Closing += h, static h => RhinoApp.Closing -= h);

    public static HostEvent<Unit> EscapeKeyPressed { get; } = HostEvent.Of(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h);

    public static HostEvent<Unit> MainLoop { get; } = HostEvent.Of(static h => RhinoApp.MainLoop += h, static h => RhinoApp.MainLoop -= h);

    [Description("Rhino has come to the front of the other apps. Silent where it has no windows")]
    public static HostEvent<Unit> Fronted { get; } =
        (HostEvent.Of<EventArgs>(static h => Application.Instance.IsActiveChanged += h, static h => Application.Instance.IsActiveChanged -= h) | HostEvent.Empty<EventArgs>())
            .Choose(static _ => Conversions.Present(Application.Instance.IsActive, unit));

    [Description("Raised about every 300 milliseconds")]
    public static HostEvent<Unit> LazyTimer { get; } = NativeEvents.Of(rhino_event_flags.lazy_timer, static _ => Some(unit));

    public static HostEvent<Unit> RendererChanged { get; } = HostEvent.Of(static h => RhinoApp.RendererChanged += h, static h => RhinoApp.RendererChanged -= h);

    public static HostEvent<LicenseStateChangedEventArgs> LicenseStateChanged { get; } =
        HostEvent.Of<LicenseStateChangedEventArgs>(static h => RhinoApp.LicenseStateChanged += h, static h => RhinoApp.LicenseStateChanged -= h);

    public static HostEvent<(AliasChange Change, int Index, Option<CommandAlias> Previous)> AliasesChanged { get; } = NativeEvents.Of(rhino_event_flags.alias_table,
        static raised => Some((Change: (AliasChange)raised->data.alias.change, Index: raised->data.alias.index, Previous: Conversions.Present(raised->data.alias.previous_alias.count is not 0,
            new CommandAlias(Native.Text(raised->data.alias.previous_alias), Native.Text(raised->data.alias.previous_macro), raised->data.alias.previous_instant)))));

    [Description("Gives the id of the display mode with changed settings")]
    public static HostEvent<Guid> DisplayModeSettingsChanged { get; } = NativeEvents.Of(rhino_event_flags.display_mode_written, static raised => Some(raised->data.id));

    public static HostEvent<(Guid File, RuiFileChange Change, Option<Guid> Macro)> ToolbarFilesChanged { get; } = NativeEvents.Of(
        rhino_event_flags.ui_file_open | rhino_event_flags.ui_file_closed | rhino_event_flags.ui_file_macro_new | rhino_event_flags.ui_file_macro_delete | rhino_event_flags.ui_file_macro_modified,
        static raised => Some((File: raised->data.toolbar.file, Change: raised->kind switch {
            rhino_event_flags.ui_file_open => RuiFileChange.Opened,
            rhino_event_flags.ui_file_closed => RuiFileChange.Closed,
            rhino_event_flags.ui_file_macro_new => RuiFileChange.MacroAdded,
            rhino_event_flags.ui_file_macro_delete => RuiFileChange.MacroDeleted,
            _ => RuiFileChange.MacroModified,
        }, Macro: Conversions.Present(raised->data.toolbar.macro))));
}
