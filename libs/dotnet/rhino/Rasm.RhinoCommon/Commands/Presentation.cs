using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class HostPlatforms {
    public static readonly HostPlatforms All = new(nameof(All), "", "");
    public static readonly HostPlatforms Mac = new(nameof(Mac), "macos", "_mac");
    public static readonly HostPlatforms Windows = new("Win", "windows", "_win");

    public string PlatformName { get; }
    public string ResourceSuffix { get; }

    public bool IsCurrent => this == All || OperatingSystem.IsOSPlatform(PlatformName);

    public Option<HostPlatforms> Within(HostPlatforms outer)
        => (this == All, outer == All || outer == this) switch {
            (true, _) => outer,
            (false, true) => this,
            (false, false) => None,
        };
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ButtonDisplay {
    public static readonly ButtonDisplay Icon = new("control_only");
    public static readonly ButtonDisplay Text = new("text_only");
    public static readonly ButtonDisplay IconAndText = new("control_and_text");
}

public sealed record Presentation(string Name) {
    public string Caption { get; init; } = Name;
    public Option<string> Help { get; init; }
    public Option<IconResource> Icon { get; init; }
    public Option<ButtonDisplay> Display { get; init; }
    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public Option<ButtonDisplay> Shown => Icon.Map(_ => Display).IfNone(Some(ButtonDisplay.Text));

    public Option<IconResource> Drawn => Icon.Filter(_ => !Shown.Exists(static display => display == ButtonDisplay.Text));

    public bool Labeled => Shown.Exists(static display => display != ButtonDisplay.Icon);

    public string Text => LocalText.Of(Caption).Local;

    public static implicit operator Presentation(string name) => new(name);
}

public sealed record ItemRule(Func<Option<RhinoDoc>, IO<bool>> Holds) {
    public bool Menus { get; init; }

    public static ItemRule operator &(ItemRule left, ItemRule right)
        => new(document => left.Holds(document).Bind(held => iff(held, right.Holds(document), IO.pure(false)).As())) { Menus = left.Menus || right.Menus };
}

public closed record CommandItem<TAction>(Presentation Presentation) where TAction : notnull {
    public Option<ItemRule> Enabled { get; init; }

    public Seq<Run> Runs
        => this switch {
            Run run => [run],
            Choice { Members: var members, Enabled: var gate } => members.Map(member => member.Within(gate)),
            Menu { Primary: var primary, Groups: var groups, Enabled: var gate } => (primary.ToSeq() + groups.Flatten().Bind(static item => item.Runs)).Map(run => run.Within(gate)),
            Link { Primary: var primary, Enabled: var gate } => primary.ToSeq().Map(run => run.Within(gate)),
        };

    public sealed record Run(Presentation Presentation, TAction Action) : CommandItem<TAction>(Presentation) {
        public Option<ItemRule> Marked { get; init; }
        public Option<Run> Alternate { get; init; }

        public Run Within(Option<ItemRule> outer) => this with { Enabled = (from gate in outer from own in Enabled select gate & own) | outer | Enabled };
    }

    public sealed record Choice(Presentation Presentation, Seq<Run> Members) : CommandItem<TAction>(Presentation);

    public sealed record Menu(Presentation Presentation, Seq<Seq<CommandItem<TAction>>> Groups) : CommandItem<TAction>(Presentation) {
        public Option<Run> Primary { get; init; }
        public FlyoutStyle Flyout { get; init; } = FlyoutStyle.Normal;
    }

    public sealed record Link(Presentation Presentation, Guid File, Guid Toolbar) : CommandItem<TAction>(Presentation) {
        public Option<Run> Primary { get; init; }
        public FlyoutStyle Flyout { get; init; } = FlyoutStyle.Normal;
    }
}
