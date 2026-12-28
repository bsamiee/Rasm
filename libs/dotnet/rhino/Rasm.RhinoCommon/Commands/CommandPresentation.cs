using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class HostPlatforms {
    public static readonly HostPlatforms All = new(nameof(All), "", "", static () => true);
    public static readonly HostPlatforms Mac = new(nameof(Mac), "macos", "_mac", OperatingSystem.IsMacOS);
    public static readonly HostPlatforms Windows = new("Win", "windows", "_win", OperatingSystem.IsWindows);

    public string PlatformName { get; }
    public string ResourceSuffix { get; }

    public bool IsCurrent => Current();

    [UseDelegateFromConstructor]
    private partial bool Current();

    public Option<HostPlatforms> Within(HostPlatforms outer) => this == All ? outer : Conversions.Present(outer == All || outer == this, this);
}

[SmartEnum<string>]
public sealed partial class ButtonDisplay {
    public static readonly ButtonDisplay Icon = new("control_only");
    public static readonly ButtonDisplay Text = new("text_only");
    public static readonly ButtonDisplay IconAndText = new("control_and_text");
}

public sealed record CommandPresentation(string Name) {
    public string Caption {
        get => field ?? Name;
        init;
    }

    public Option<string> Help { get; init; }

    [Description("Further sentences of the tooltip. Each is translated on its own")]
    public Seq<string> Notes { get; init; }

    public Option<IconResource> Icon { get; init; }
    public Option<ButtonDisplay> Display { get; init; }
    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public Option<ButtonDisplay> Shown => Icon.IsSome ? Display : ButtonDisplay.Text;

    public Option<IconResource> Drawn => Icon.Filter(_ => Shown != ButtonDisplay.Text);

    internal IO<Option<System.Drawing.Bitmap>> Raster(System.Drawing.Size pixels) => Drawn.Traverse(icon => Icons.Raster(icon, pixels)).As();

    public string Text => LocalText.Of(Caption).Local;

    [Description("Help and notes on one line, each sentence put into another language by the caller")]
    public Option<string> Tooltip(Func<string, string> translated)
        => (Help.ToSeq() + Notes) switch {
            { IsEmpty: false } sentences => Some(string.Join(" · ", sentences.Map(translated))),
            _ => None,
        };

    public static implicit operator CommandPresentation(string name) => new(name);
}

public sealed record Condition<TSubject>(Func<TSubject, IO<bool>> Holds) {
    public Func<TSubject, HostEvent<Unit>> Changed { get; init; } = static _ => HostEvent.Empty<Unit>();
    public bool Menus { get; init; }

    public static Condition<TSubject> operator &(Condition<TSubject> left, Condition<TSubject> right)
        => new(subject => left.Holds(subject).Bind(held => held ? right.Holds(subject) : IO.pure(value: false))) {
            Changed = subject => left.Changed(subject) + right.Changed(subject),
            Menus = left.Menus && right.Menus,
        };

    public static Condition<TSubject> operator |(Condition<TSubject> left, Condition<TSubject> right) => !(!left & !right);

    public static Condition<TSubject> operator !(Condition<TSubject> condition) => condition with { Holds = subject => condition.Holds(subject).Map(static held => !held) };
}

[Description("One thing a person can run from a toolbar, a menu, a header or the desktop. It runs its action, opens its groups as a flyout or submenu, or both")]
public sealed record CommandItem<TAction>(CommandPresentation Presentation) where TAction : notnull {
    public CommandItem(CommandPresentation presentation, TAction action) : this(presentation) => Action = Some(action);

    public Option<TAction> Action { get; init; }

    [Description("Item the right click of its button runs. A menu lists it below its own")]
    public Option<CommandItem<TAction>> Alternate { get; init; }

    public Seq<Seq<CommandItem<TAction>>> Groups { get; init; }

    [Description("One of its items holds at a time. Menus mark them as radio items, and a button without an action of its own runs the first")]
    public bool Exclusive { get; init; }

    [Description("Toolbar of another file its button opens")]
    public Option<(Guid File, Guid Toolbar)> Link { get; init; }

    public FlyoutStyle Flyout {
        get => field ?? (Exclusive ? FlyoutStyle.LastUsed : FlyoutStyle.Normal);
        init;
    }

    public Option<Condition<Option<RhinoDoc>>> Enabled { get; init; }
    public Option<Condition<Option<RhinoDoc>>> Marked { get; init; }

    public IO<(bool Enabled, Option<bool> Marked)> Read(Option<RhinoDoc> document)
        => from enabled in Condition.Applies(Enabled, document)
           from marked in Marked.Traverse(rule => rule.Holds(document)).As()
           select (enabled, marked);

    [Description("The same item over another kind of action, as a node of Rhino's Object Manager runs one on the nodes selected")]
    public CommandItem<TOut> Map<TOut>(Func<TAction, TOut> change) where TOut : notnull
        => new(Presentation) {
            Action = Action.Map(change), Alternate = Alternate.Map(press => press.Map(change)), Groups = Groups.Map(group => group.Map(item => item.Map(change)).Strict()).Strict(),
            Exclusive = Exclusive, Link = Link, Flyout = Flyout, Enabled = Enabled, Marked = Marked,
        };

    [Description("What a left and a right click run where a platform is reached")]
    public (Option<CommandItem<TAction>> Left, Option<CommandItem<TAction>> Right) Clicks(Func<HostPlatforms, bool> reached) {
        bool Runs(CommandItem<TAction> press) => reached(Presentation.Platforms) && reached(press.Presentation.Platforms) && press.Action.IsSome;
        Option<CommandItem<TAction>> left = Seq(this).Concat(Exclusive ? Groups.Flatten() : []).Find(Runs);
        return (left, Alternate.Filter(Runs) || left.Bind(static press => press.Alternate).Filter(Runs));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Condition {
    public static Condition<TSubject> Over<TSubject, T>(Func<TSubject, Preference<T>> store, Func<T, bool> holds) where T : notnull
        => new(subject => store(subject).Read.Map(holds)) { Changed = subject => store(subject).Signal };

    internal static IO<bool> Applies<TSubject>(Option<Condition<TSubject>> condition, TSubject subject) => condition.Map(held => held.Holds(subject)).IfNone(IO.pure(value: true));

    internal static Option<Condition<TSubject>> Within<TSubject>(Option<Condition<TSubject>> inner, Option<Condition<TSubject>> outer)
        => (from gate in outer from own in inner select gate & own) | outer | inner;
}
