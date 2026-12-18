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
    internal bool Shared { get; init; }

    internal Seq<Guid> Pins
        => Placement switch {
            Placement.Pinned { Pin: var pin } => [pin],
            Placement.Panel => [],
            Placement.Wired or Placement.Optional or Placement.Repeated or Placement.Viewport => Wire.Pins,
        };

    internal abstract Option<object> Fallback { get; }

    internal Name Origin { get; init; } = Name.Empty;

    internal abstract Fin<object?> Read(Solving at);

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

    internal override Fin<object?> Read(Solving at)
        => (Placement switch {
            Placement.Panel => Default.ToFin(Fault.Of(RhinoReason.Missing, Key))
                .Bind(fallback => ObjectValue.Of(at.Owner, Key, fallback, Nomen).Read.RunSafe(at.Environment))
                .Map(static object? (value) => Garden.Pear(value)),
            Placement.Pinned { Pin: var pin } => (at.Pinned<T>(pin) || Default)
                .ToFin(Fault.Of(RhinoReason.Missing, (Key, pin))).Map(static object? (value) => Garden.Pear(value)),
            Placement.Repeated => Repeated(at),
            Placement.Wired or Placement.Optional or Placement.Viewport => at.Located(this, Side.Input).Bind(index => Wire.Read(at, index, this)),
        }).Map(value => Checked(at, value ?? Default.Map(static object (item) => Garden.Pear(item)).ValueUnsafe())).Bind(value => (Placement, value) switch {
            (Placement.Viewport, Pear<T> pear) => at.Widgets.Find(Key.ToString()).ToFin(Fault.Of(RhinoReason.Missing, Key))
                .Bind(instances => Conversions.Cast<WidgetInstances<T>>(instances, Key))
                .Bind(instances => instances.Read(at.Access, pear))
                .Map(object? (held) => pear.WithItem(held)),
            (Placement.Wired or Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport, _) => Fin.Succ(value),
        });

    private Fin<object?> Repeated(Solving at) {
        Port<T> item = this with { Access = Access.Item };
        return at.Repeated(Key)
            .Traverse(index => Wire.Read(at, index, item).Bind(held => Conversions.Cast<Pear<T>>(held, Key)))
            .As().Map(static object? (pears) => Garden.TwigFromPears(pears));
    }

    private object? Checked(Solving at, object? value) {
        T Apply(T item) => Rules.Fold(item, (held, rule) => rule.Applied(at.Access, held, Nomen.Name));
        return Rules.IsEmpty ? value : value switch {
            Pear<T> pear => pear.WithItem(Apply(pear.Item)),
            Twig<T> twig => Garden.TwigFromPears(twig.Pears.Select(pear => pear?.WithItem(Apply(pear.Item)))),
            Tree<T> tree => tree.ConvertItems(Apply, token: at.Token),
            _ => value,
        };
    }

    internal override Option<BarItem> Row(IDocumentObject owner)
        => Placement is Placement.Panel
            ? Default.Bind(fallback => Session.Run(ObjectValue.Of(owner, Key, fallback, Nomen).Read).ToOption()).Bind(current => Faced(owner, current))
            : None;

    private Option<BarItem> Faced(IDocumentObject owner, T current) {
        Guid gesture = Guid.NewGuid();
        void Write(T value) => ignore(Session.Run(ObjectValue.Written(owner, Key, value, ("Set", Nomen.Name), gesture)));
        return current switch {
            bool state => Some<BarItem>(new RadioToggle(icon: null, Nomen, state, value => Write((T)(object)value))),
            _ when Wire is Wire<T> { Presets.IsEmpty: false } typed => Some<BarItem>(Chosen(Write, current, typed.Presets)),
            _ => Typed(Write, current),
        };
    }

    private DropDown<T> Chosen(Action<T> write, T current, Seq<Preset<T>> presets) {
        DropDown<T> choice = new(Nomen, write);
        presets.Iter(preset => choice.AddOption(preset.Value, new Nomen(Conversions.Present(preset.Info).IfNone(preset.Name), Nomen.Info)));
        choice.SetValue(current);
        return choice;
    }

    private Option<BarItem> Typed(Action<T> write, T current) {
        TypeAssistantServer.FindOrMake(out ITypeAssistant<T> editor);
        return Optional(editor).Filter(static assistant => assistant.ZupportsRoundTripping).Map(assistant => {
            TextField field = new(icon: null, Nomen, assistant.Format(current));
            Pear<T> prior = Garden.Pear(current);
            field.TextChanged += (_, text) => {
                Result<T> parsed = assistant.Parse(constructor: null, text, prior);
                _ = parsed switch {
                    { Success: true, Value: var value } => fun(() => {
                        field.ClearSquiggle();
                        write(value);
                    })(),
                    _ => fun(() => field.SetSquiggle(MessageLevel.Warning, Nomen.Name, parsed.Error))(),
                };
            };
            return (BarItem)field;
        });
    }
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
