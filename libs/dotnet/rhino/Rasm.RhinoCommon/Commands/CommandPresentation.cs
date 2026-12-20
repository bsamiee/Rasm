using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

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
        => new(subject => left.Holds(subject).Bind(held => held switch {
            true => right.Holds(subject),
            false => IO.pure(value: false),
        })) {
            Changed = subject => left.Changed(subject) + right.Changed(subject),
            Menus = left.Menus && right.Menus,
        };

    public static Condition<TSubject> operator |(Condition<TSubject> left, Condition<TSubject> right) => !(!left & !right);

    public static Condition<TSubject> operator !(Condition<TSubject> condition) => condition with { Holds = subject => condition.Holds(subject).Map(static held => !held) };
}

public closed record CommandItem<TAction>(CommandPresentation Presentation) where TAction : notnull {
    public Option<Condition<Option<RhinoDoc>>> Enabled { get; init; }

    public Seq<Run> Runs
        => this switch {
            Run run => [run],
            Choice choice => choice.Members.Choose(Inherit),
            Menu menu => (CommandItem.Leading(menu.Primary, menu.Alternate, Presentation.Platforms) + menu.Groups.Flatten().Bind(static item => item.Runs)).Choose(Inherit),
            Link link => CommandItem.Leading(link.Primary, link.Alternate, Presentation.Platforms).Choose(Inherit),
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

    public Option<Run> Inherit(Run run)
        => run.Presentation.Platforms.Within(Presentation.Platforms)
            .Map(platforms => run.Within(Enabled).Within(platforms));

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

        public Run Within(HostPlatforms platforms)
            => this with {
                Presentation = Presentation with { Platforms = platforms },
                Alternate = Alternate.Bind(press => press.Presentation.Platforms.Within(platforms).Map(press.Within)),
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CommandItem {
    internal static Seq<CommandItem<TAction>.Run> Leading<TAction>(Option<CommandItem<TAction>.Run> primary, Option<CommandItem<TAction>.Run> alternate, HostPlatforms scope)
        where TAction : notnull {
        Option<CommandItem<TAction>.Run> left = primary.Bind(run => run.Presentation.Platforms.Within(scope).Map(run.Within));
        Option<CommandItem<TAction>.Run> right = alternate.Bind(run => run.Presentation.Platforms.Within(scope).Map(run.Within));
        return right.Match(
            Some: press => left.Map(run => run with {
                Alternate = run.Alternate.Bind(fallback => fallback.Presentation.Platforms.Without(press.Presentation.Platforms).Map(fallback.Within)),
            }).ToSeq().Add(left.Map(run => run.NamedAlternate(press)).IfNone(press) with { Alternate = None }),
            None: () => left.ToSeq());
    }
}

public static class Condition {
    public static Condition<TSubject> Over<TSubject, T>(Func<TSubject, Preference<T>> store, Func<T, bool> holds) where T : notnull
        => new(subject => store(subject).Read.Map(holds)) { Changed = subject => HostEvent.Of(store(subject).State.Changed) };

    internal static IO<bool> Applies<TSubject>(Option<Condition<TSubject>> condition, TSubject subject) => condition.Map(held => held.Holds(subject)).IfNone(IO.pure(value: true));

    internal static Option<Condition<TSubject>> Within<TSubject>(Option<Condition<TSubject>> inner, Option<Condition<TSubject>> outer)
        => (from gate in outer from own in inner select gate & own) | outer | inner;
}
