using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Colour;
using Grasshopper2.UI;
using Grasshopper2.Doc;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI.Toolbar;
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;

namespace Rasm.Grasshopper.Ports;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate void HostCheck<T>(IDataAccess access, ref T value, string name);

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Port {
    public required Name Key { get; init; }
    public required Nomen Nomen { get; init; }
    public required string Code { get; init; }
    public required Access Access { get; init; }
    public required Requirement Requirement { get; init; }
    public required Wire Wire { get; init; }
    public AccessVariability Variability { get; init; } = AccessVariability.None;
    public Placement Placement { get; init; } = new Placement.Wired();
    public Modifiers Modifiers { get; init; } = Modifiers.Empty;
    public Option<string> Expression { get; init; }
    public Option<Colour> Colour { get; init; }
    public MetaData HardMeta { get; init; } = MetaData.Empty;
    public MetaData SoftMeta { get; init; } = MetaData.Empty;
    public Seq<Name> Formerly { get; init; }

    internal Seq<(Type Owner, string Member)> Path { get; init; }
    internal Seq<(Name Chooser, int Index)> Cases { get; init; }

    internal Seq<Guid> Pins
        => Placement switch {
            Placement.Pinned { Pin: var pin } => [pin],
            Placement.Panel => [],
            Placement.Wired or Placement.Optional or Placement.Repeated or Placement.Viewport => Wire.Pins,
        };

    internal abstract Option<object> Fallback { get; }

    internal abstract object Checked(IDataAccess access, object value);

    internal abstract Option<Fin<object>> Placed(Solving at);

    internal abstract Fin<object> Viewed(Solving at, object value);

    internal abstract Option<BarItem> Row(IDocumentObject owner);

    internal bool Reaches(Type owner, Seq<string> chain)
        => (Path.Count - chain.Count) is >= 0 and var start
            && !chain.IsEmpty
            && owner.IsAssignableFrom(Path[start].Owner)
            && Path.Skip(start).Map(static step => step.Member).SequenceEqual(chain, StringComparer.Ordinal);
}

public sealed record Port<T> : Port where T : notnull {
    public Option<T> Default { get; init; }
    public Seq<Rule<T>> Rules { get; init; }

    internal override Option<object> Fallback => Default.Map(static value => (object)value);

    internal override object Checked(IDataAccess access, object value)
        => (value, Rules.IsEmpty) switch {
            (_, true) => value,
            (Pear<T> pear, false) => Garden.Pear(Rules.Fold(pear.Item, (held, rule) => rule.Applied(access, held, Nomen.Name)), pear.Meta),
            (Twig<T> twig, false) => Garden.TwigFromPears(twig.Pears.Select(pear => pear is null ? null : (Pear<T>)Checked(access, pear))),
            (Tree<T> tree, false) => Garden.TreeFromTwigs(tree.Paths, tree.AllTwigs.Select(twig => (Twig<T>)Checked(access, twig))),
            _ => value,
        };

    internal override Option<Fin<object>> Placed(Solving at)
        => Placement switch {
            Placement.Panel => Some(Default.ToFin(Fault.Of(RhinoReason.Missing, Key))
                .Bind(fallback => ObjectValue.Of(at.Owner, Key, fallback, Nomen).Read.RunSafe())
                .Map(static object (value) => Garden.Pear(value))),
            Placement.Pinned { Pin: var pin } => Some((at.Pinned<T>(pin) || Default).ToFin(Fault.Of(RhinoReason.Missing, (Key, pin))).Map(static object (value) => Garden.Pear(value))),
            Placement.Repeated => Some(at.Repeated(Key)
                .Traverse(index => Wire.Read(at, index, this with { Access = Access.Item }).Bind(held => Conversions.Cast<Pear<T>>(held, Key)))
                .As()
                .Map(static object (pears) => Garden.TwigFromPears(pears))),
            Placement.Wired or Placement.Optional or Placement.Viewport => None,
        };

    internal override Fin<object> Viewed(Solving at, object value)
        => (Placement, value) switch {
            (Placement.Viewport, Pear<T> pear) => at.Widgets.Find(Key.ToString())
                .Bind(static instances => Optional(instances as WidgetInstances<T>))
                .Map(instances => instances.Read(at.Access, pear.Item).Map(static object (held) => Garden.Pear(held)))
                .IfNone(value),
            (Placement.Wired or Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport, _) => value,
        };

    internal override Option<BarItem> Row(IDocumentObject owner)
        => Placement is Placement.Panel
            ? Default.Map(fallback => ObjectValue.Of(owner, Key, fallback, Nomen)).Bind(preference => Session.Run(preference.Read).ToOption().Bind(current => current switch {
                bool state => Some<BarItem>(new RadioToggle(icon: null, Nomen, state, value => Written(preference, (T)(object)value))),
                _ when Wire is Wire<T> { Presets.IsEmpty: false } typed => Some<BarItem>(Chosen(preference, current, typed.Presets)),
                _ => Typed(preference, current),
            }))
            : None;

    private DropDown<T> Chosen(Preference<T> preference, T current, Seq<Preset<T>> presets) {
        DropDown<T> choice = new(Nomen, value => Written(preference, value));
        presets.Iter(preset => choice.AddOption(preset.Value, new Nomen(preset.Name, Nomen.Info)));
        choice.SetValue(current);
        return choice;
    }

    private Option<BarItem> Typed(Preference<T> preference, T current)
        => Optional(TypeAssistantServer.Find<T>()).Filter(static assistant => assistant.ZupportsRoundTripping).Map(assistant => {
            TextField field = new(icon: null, Nomen, assistant.Format(current));
            field.TextChanged += (_, text) => {
                Result<T> parsed = assistant.Parse(constructor: null, text, Garden.Pear(current));
                field.Validator = _ => parsed.Success;
                _ = Conversions.Present(parsed.Success, parsed.Value).Iter(value => Written(preference, value));
            };
            return (BarItem)field;
        });

    private static Unit Written(Preference<T> preference, T value) => ignore(Session.Run(preference.Write(value)));
}

public closed record Placement {
    public sealed record Wired : Placement;

    public sealed record Optional(string Category) : Placement {
        public Option<Eto.Drawing.Color> Colour { get; init; }
        public Option<string> Icon { get; init; }
        public bool Hidden { get; init; } = true;
    }

    public sealed record Panel(string Category) : Placement;

    public sealed record Pinned(Guid Pin) : Placement;

    public sealed record Repeated(int Minimum = 1, int Maximum = int.MaxValue) : Placement;

    public sealed record Viewport(ViewportWidget Widget) : Placement;
}

public closed record Rule<T> where T : notnull {
    public sealed record Verify(Func<T, bool> Holds, string Text, string Details = "") : Rule<T>;

    public sealed record Rectify(Func<T, bool> Holds, Func<T, T> Repair, string Text, string Details = "") : Rule<T>;

    public sealed record Host(HostCheck<T> Check) : Rule<T>;

    internal T Applied(IDataAccess access, T value, string name) {
        T held = value;
        return (this switch {
            Verify { Holds: var holds, Text: var text, Details: var details } => fun(() => access.Verify(held, holds, text, details))(),
            Rectify { Holds: var holds, Repair: var repair, Text: var text, Details: var details } => fun(() => access.Rectify(ref held, holds, repair, text, details))(),
            Host { Check: var check } => fun(() => check(access, ref held, name))(),
        }).Return(held);
    }
}
