using Eto.Forms;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Rows;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostTheme {

    // --- [CHANGES]

    private static readonly Listeners<Unit> s_listeners = new();
    private static readonly Ref<Option<Owned<Unit>>> s_source = Ref(Option<Owned<Unit>>.None);

    public static HostEvent<Unit> Changed { get; } = new(nameof(HostTheme), static (_, deliver) => Sourced >> s_listeners.Listen(value => IO.lift(() => deliver(value))));

    private static IO<Unit> Sourced
        => ViewOps.Toggled(s_source, shown: true,
            from forgotten in Products.Released(static () => ignore(atomic(static () => s_source.Value = None)))
            from attached in Subscriptions.Merged(RhinoTheme.s_themeChanged, Preference.AppSettingsChanged, IHostPlatform.Current.Changed)
                .Coalesced(static _ => unit, static _ => unit)
                .Attach(static _ => s_listeners.Raise(unit))
            select unit).Scoped();

    // --- [APPLICATION]

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply) {
        IO<Unit> themed = apply >> Changed.Attach(_ => apply);
        return owner.Match(
            Some: control => ViewOps.Loaded(control,
                from held in themed
                from window in IO.lift(() => Optional(control.ParentWindow))
                from scaled in window.Traverse(parent => Subscriptions.On<EventArgs>(h => parent.LogicalPixelSizeChanged += h, h => parent.LogicalPixelSizeChanged -= h).Attach(_ => apply)).As()
                select unit),
            None: () => themed);
    }
}
