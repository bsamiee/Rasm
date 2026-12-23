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

    internal Option<HostPlatforms> Without(HostPlatforms excluded)
        => excluded == All || this == excluded
            ? None
            : this == All ? toSeq(Items).Find(platform => platform != All && platform != excluded) : Some(this);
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
    public Option<IconResource> Icon { get; init; }
    public Option<ButtonDisplay> Display { get; init; }
    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public Option<ButtonDisplay> Shown => Icon.IsSome ? Display : ButtonDisplay.Text;

    public Option<IconResource> Drawn => Icon.Filter(_ => Shown != ButtonDisplay.Text);

    internal IO<Option<System.Drawing.Bitmap>> Raster(System.Drawing.Size pixels) => Drawn.Traverse(icon => Icons.Raster(icon, pixels)).As();

    public string Text => LocalText.Of(Caption).Local;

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

public closed record CommandItem<TAction>(CommandPresentation Presentation) where TAction : notnull {
    public sealed record Run(CommandPresentation Presentation, TAction Action) : CommandItem<TAction>(Presentation) {
        public Option<Condition<Option<RhinoDoc>>> Marked { get; init; }
        public Option<Run> Alternate { get; init; }

        public IO<(bool Enabled, Option<bool> Marked)> Read(Option<RhinoDoc> document)
            => from enabled in Condition.Applies(Enabled, document)
               from marked in Marked.Traverse(rule => rule.Holds(document)).As()
               select (enabled, marked);

        public Run Within(Option<Condition<Option<RhinoDoc>>> outer)
            => outer.IsNone ? this : this with {
                Enabled = Condition.Within(Enabled, outer),
                Alternate = Alternate.Map(press => press.Within(outer)),
            };

        public Run Within(HostPlatforms platforms) => Within(platforms, None);

        internal Option<Run> Scoped(HostPlatforms outer, Option<Condition<Option<RhinoDoc>>> enabled)
            => Presentation.Platforms.Within(outer).Map(platforms => Within(platforms, enabled));

        internal Run Within(HostPlatforms platforms, Option<Condition<Option<RhinoDoc>>> enabled)
            => this with {
                Presentation = Presentation with { Platforms = platforms },
                Enabled = Condition.Within(Enabled, enabled),
                Alternate = Alternate.Bind(press => press.Scoped(platforms, enabled)),
            };

        public Run NamedAlternate(Run alternate)
            => string.Equals(alternate.Presentation.Caption, Presentation.Caption, StringComparison.Ordinal)
                ? alternate with { Presentation = alternate.Presentation with { Caption = alternate.Presentation.Help.IfNone(alternate.Presentation.Caption) } }
                : alternate;
    }

    public sealed record Choice(CommandPresentation Presentation, Seq<Run> Members) : CommandItem<TAction>(Presentation) {
        public FlyoutStyle Flyout { get; init; } = FlyoutStyle.LastUsed;
    }

    public sealed record Menu(CommandPresentation Presentation, Seq<Seq<CommandItem<TAction>>> Groups) : CommandItem<TAction>(Presentation) {
        public Option<Run> Primary { get; init; }
        public Option<Run> Alternate { get; init; }
        public FlyoutStyle Flyout { get; init; } = FlyoutStyle.Normal;
    }

    public sealed record Link(CommandPresentation Presentation, Guid File, Guid Toolbar) : CommandItem<TAction>(Presentation) {
        public Option<Run> Primary { get; init; }
        public Option<Run> Alternate { get; init; }
        public FlyoutStyle Flyout { get; init; } = FlyoutStyle.Normal;
    }

    public Option<Condition<Option<RhinoDoc>>> Enabled { get; init; }

    public Seq<Run> Runs
        => this switch {
            Run run => [run],
            Choice choice => choice.Members.Choose(Inherit),
            Menu menu => menu.Leading(Presentation.Platforms, Enabled) + menu.Groups.Flatten().Bind(static item => item.Runs).Choose(Inherit),
            Link link => link.Leading(Presentation.Platforms, Enabled),
        };

    public (Option<Run> Primary, Option<Run> Alternate) DirectPresses(HostPlatforms platform)
        => Presentation.Platforms.Within(platform).Match(Some: scope => {
            bool Eligible(Run run) => run.Presentation.Platforms.Within(scope).IsSome;
            (Option<Run> first, Option<Run> alternate) = this switch {
                Run run => (Some(run), None),
                Choice choice => (choice.Members.Find(Eligible), None),
                Menu menu => (menu.Primary, menu.Alternate),
                Link link => (link.Primary, link.Alternate),
            };
            Option<Run> primary = first.Filter(Eligible);
            return (primary, alternate.Filter(Eligible) | primary.Bind(static run => run.Alternate).Filter(Eligible));
        }, None: static () => (Option<Run>.None, Option<Run>.None));

    public Option<Run> Inherit(Run run) => run.Scoped(Presentation.Platforms, Enabled);

    internal Seq<Run> Leading(HostPlatforms scope, Option<Condition<Option<RhinoDoc>>> enabled = default) {
        (Option<Run> primary, Option<Run> alternate) = this switch {
            Menu menu => (menu.Primary, menu.Alternate),
            Link link => (link.Primary, link.Alternate),
            Run or Choice => (None, None),
        };
        Option<Run> left = primary.Bind(run => run.Scoped(scope, enabled));
        return alternate.Bind(run => run.Scoped(scope, enabled)).Match(
            Some: press => left.Map(run => run with {
                Alternate = run.Alternate.Bind(fallback => fallback.Presentation.Platforms.Without(press.Presentation.Platforms).Map(fallback.Within)),
            }).ToSeq().Add(left.Map(run => run.NamedAlternate(press)).IfNone(press) with { Alternate = None }),
            None: () => left.ToSeq());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Condition {
    public static Condition<TSubject> Over<TSubject, T>(Func<TSubject, Preference<T>> store, Func<T, bool> holds) where T : notnull
        => new(subject => store(subject).Read.Map(holds)) { Changed = subject => store(subject).Signal };

    internal static Condition<Option<TSubject>> WhenAvailable<TSubject, T>(Func<TSubject, Preference<T>> store, Func<T, bool> holds) where T : notnull
        => new(subject => subject.Map(value => store(value).Read.Map(holds)).IfNone(IO.pure(value: false))) {
            Changed = subject => subject.Map(value => store(value).Signal).IfNone(HostEvent.Empty<Unit>()),
        };

    internal static IO<bool> Applies<TSubject>(Option<Condition<TSubject>> condition, TSubject subject) => condition.Map(held => held.Holds(subject)).IfNone(IO.pure(value: true));

    internal static Option<Condition<TSubject>> Within<TSubject>(Option<Condition<TSubject>> inner, Option<Condition<TSubject>> outer)
        => (from gate in outer from own in inner select gate & own) | outer | inner;
}
