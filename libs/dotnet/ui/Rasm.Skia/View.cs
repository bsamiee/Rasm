using System.ComponentModel;
using System.Numerics;
using System.Reflection;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;
using UnitsNet;

namespace Rasm.Skia;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record View {
    public sealed record Flex(PhysicalAxis Axis, params Seq<View> Views) : View {
        public StyleLength Gap { get; init; } = Styling.Gap.Cell;
        public UnitPoint Align { get; init; }
        public bool Wraps { get; init; }
        public Option<Baseline> Baseline { get; init; }
    }

    public sealed record Grid(Tracks Columns, params Seq<Seq<View>> Rows) : View {
        public UnitPoint Align { get; init; }
    }

    public sealed record List(PhysicalAxis Axis, Seq<Key> Keys, Func<Key, View> Element) : View {
        public Option<StyleLength> Extent { get; init; }
        public Option<Tracks> Across { get; init; }
        public UnitPoint Align { get; init; }
        public StyleRole Rows { get; init; } = StyleRole.ListRow;
        public Option<Func<Key, float>> Estimate { get; init; }
        public Option<Func<Key, float>> ExactExtent { get; init; }
        public bool VariableExtent { get; init; }
        public Option<Key> Anchor { get; init; }

        internal bool UsesVariableExtent => VariableExtent || Estimate.IsSome || ExactExtent.IsSome;
    }

    public sealed record Scroll(PhysicalAxis Axis, View Content) : View {
        public Option<UnitPoint> Snap { get; init; }
        public Option<Seq<Key>> Follows { get; init; }
        public bool KeepsEnd { get; init; }
    }

    public sealed record Layers(params Seq<View> Views) : View {
        public UnitPoint Align { get; init; }
    }

    [Description("Placed by a rule of the caller")]
    public sealed record Arranged(LayoutRule Rule, params Seq<View> Views) : View;

    public sealed record Fitted(View First, params Seq<View> Others) : View {
        public Option<PhysicalAxis> Along { get; init; }
    }

    public sealed record Overflowing(PhysicalAxis Axis, Seq<View> Views, Func<Seq<Key>, View> Rest) : View {
        [Description("Views give way from where reading starts. Without it the last ones go first")]
        public bool FromStart { get; init; }
        public UnitPoint Align { get; init; }
        public HashSet<Key> Kept { get; init; }
    }

    public sealed record Opening(View Owner, Lazy<View> Opened) : View {
        public Trigger Trigger { get; init; } = new Trigger.Press();
        public Tier Tier { get; init; } = Tier.Menu;
        public UnitPoint Side { get; init; } = UnitPoint.Bottom;
        public StyleLength Gap { get; init; } = Styling.Gap.Row;
        public bool Flips { get; init; } = true;
        public Option<IO<Unit>> Dismissed { get; init; }
        public Option<Func<string, Option<View>>> Matching { get; init; }

        public Opening(View owner, Func<View> opened) : this(owner, new Lazy<View>(opened)) { }
    }

    public sealed record Plotted(PlotPlane Plane, params Seq<Positioned> Views) : View {
        public Seq<AxisGuide> Guides { get; init; }
        public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
        public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
        public Option<Func<Nearest, View>> Crosshair { get; init; }
    }

    public sealed record Mark(Figure Figure) : View {
        public bool Inspect { get; init; } = true;
    }

    public sealed record Text(params Seq<Span> Spans) : View {
        public Option<TypeRole> Role { get; init; }
        public Option<int> MaxLines { get; init; }
        public Option<float> MaxHeight { get; init; }
        public Fraction Truncation { get; init; } = Fraction.MaxValue;
        public TextAlignment Alignment { get; init; } = TextAlignment.Auto;

        [Description("Share of the added width that lengthens joined letters on a justified line, the rest widening spaces. None widens spaces by half before a letter is lengthened")]
        public Option<Fraction> KashidaShare { get; init; }
        public Fraction VerticalAlignment { get; init; }
        public Option<string> Placeholder { get; init; }

        public string Content => string.Concat(Spans.Map(static span => span.Text));
    }

    public sealed record Glyph(Icon Icon) : View;

    public sealed record Image(ImageSource Source) : View {
        public ImageRules Rules { get; init; } = ImageRules.Default;
    }

    public sealed record Native(Key Control) : View;

    [Description("Drawn by the caller, clipped to its box, and again only when it no longer equals what was drawn. A drawing states what it reads as its own members")]
    public abstract record Canvas : View {
        public abstract void Draw(SKCanvas canvas, SKSize size);

        internal Canvas Drawing => this with {
            Key = None,
            BoxSizing = BoxSizing.Content,
            Style = ElementStyle.None,
            Behavior = Behavior.None,
            Entrance = s_fade,
            StaysWhileHeld = false,
            Accessibility = AccessibilityProperties.Empty,
        };
    }

    public abstract record Component : View {
        public abstract View Build(BuildContext context);
    }

    public sealed record Adaptive(Func<BuildContext, View> Draw) : Component {
        public override View Build(BuildContext context) => Draw(context);
    }

    private static readonly Entrance s_fade = new Entrance.Fade();

    public static View Empty { get; } = new Layers();
    public static Key Handle { get; } = new Key.Slot(nameof(Handle));

    public Option<Key> Key { get; init; }
    public BoxSizing BoxSizing { get; init; } = BoxSizing.Content;
    public Sizing Width { get => BoxSizing.Width; init => BoxSizing = BoxSizing with { Width = value }; }
    public Sizing Height { get => BoxSizing.Height; init => BoxSizing = BoxSizing with { Height = value }; }
    public ElementStyle Style { get; init; } = ElementStyle.None;
    public Behavior Behavior { get; init; } = Behavior.None;
    public Entrance Entrance { get; init; } = s_fade;
    public bool StaysWhileHeld { get; init; }
    public AccessibilityProperties Accessibility { get; init; } = AccessibilityProperties.Empty;

    // --- [STYLING]

    public static View Divider(PhysicalAxis container)
        => new Layers {
            Style = StyleRole.Divider,
            Accessibility = new() { Role = AccessibilityRole.Separator, Orientation = container.Cross },
        }.Stretched(container.Cross);

    public View WithState(StyleState state) => this with { Style = Style.WithState(state) };

    public View Styled(ElementStyle style) => this with { Style = Style.Combine(style) };

    public View Styled<T>(T style) where T : Monoid<T> => this with { Style = Style with { Rules = Style.Rules.With(style) } };

    public View LabelledBy(Key label) => this with { Accessibility = Accessibility with { LabelledBy = label } };

    public View Resized(PhysicalAxis along, Sizing extent)
        => along == PhysicalAxis.Horizontal ? this with { Width = extent } : this with { Height = extent };

    public View Stretched(PhysicalAxis along) {
        Sizing held = along.Map(horizontal: Width, vertical: Height);
        return held.Stretches ? this : Resized(along, Sizing.Fill with { Min = held.Min, Max = held.Max });
    }

    public View Grown() => Stretched(PhysicalAxis.Horizontal).Stretched(PhysicalAxis.Vertical);

    // --- [VALUES]

    public View Showing(Bound value)
        => this with {
            Key = Key || Some(value.Key),
            Style = Style with { States = Style.States.Union(value.States) },
            Behavior = Behavior with {
                Menu = (Behavior.Menu + value.Commands.Filter(offered => !Behavior.Menu.Exists(held => held.Key == offered.Key))).Strict(),
                Help = value.Refused.Map<View>(static error => new Text(error.Message) { Role = TypeRole.Note }) || Behavior.Help,
            },
            Accessibility = Accessibility.Describing(value),
        };

    // --- [RENDERING]

    [Description("Lays the view out without a window. A side that is infinite takes its length from the content")]
    public Fin<ViewRenderer> Renderer(SolvedTheme theme, SKSize offered, Option<Tier> tier = default) => ViewRenderer.Of(this, theme, offered, tier.IfNone(Tier.Body));

    // --- [PROJECTIONS]

    internal Option<TCase> Case<TCase>() where TCase : View => this is TCase matched ? Some(matched) : None;

    internal bool AcceptsBackground => this is not (Mark or Image);

    internal bool Covers => this is Mark or Text or Glyph or Image or Native or Canvas;

    internal bool Shrinks => this is Grid or List or Scroll or Plotted or Image;

    internal bool InheritsStates => Style.Role.IsNone || this is Text or Glyph;

    internal bool Hovers => Behavior.Help.IsSome || this is Mark { Key.IsSome: true }
        or Plotted { Hovered.IsSome: true } or Plotted { Pointed.IsSome: true } or Plotted { Crosshair.IsSome: true };

    internal Option<Text> Written
        => this switch {
            Mark { Figure: Figure.Label { Spans: var spans } } => new Text(spans),
            Text text => text,
            Flex or Grid or List or Scroll or Layers or Arranged or Fitted or Overflowing or Opening or Plotted or Mark or Glyph or Image or Native or Canvas or Component => None,
        };

    internal Option<PhysicalAxis> MainAxis
        => this switch {
            Flex { Axis: var axis } => axis,
            List { Axis: var axis } => axis,
            Scroll { Axis: var axis } => axis,
            Overflowing { Axis: var axis } => axis,
            Fitted { Along: var along } => along,
            Grid or Layers or Arranged or Opening or Plotted or Mark or Text or Glyph or Image or Native or Canvas or Component => None,
        };

    internal Option<Figure> Traced => this is Mark { Figure: var figure } ? Some(figure) : None;

    internal Option<Figure> Inspectable => this is Mark { Inspect: true, Figure: var figure } ? Some(figure) : None;

    internal bool Clips(View child) => this is Scroll || (this is Plotted && child is Mark);
}

public sealed record Positioned(Vector2 At, View View) {
    public Option<Vector2> Span { get; init; }
    public UnitPoint Align { get; init; }
    public bool Covers { get; init; }

    public static implicit operator Positioned(View view) => new(Vector2.Zero, view) { Covers = true };
}

public sealed record BuildContext(SolvedTheme Theme, ViewPhase Phase, Tier Tier, QuantityFormat Format, float Width) {
    [Description("What the components at one place made, by the function that made it: all of the newest build, and of the build before it until the newest asks again")]
    internal sealed class BuildMemory {
        private sealed record Kept<TInputs, TValue>(TInputs Inputs, Lazy<TValue> Built);

        private readonly Atom<HashMap<MethodInfo, (object Build, Seq<object> Held, Seq<object> Prior)>> _slots
            = Atom(HashMap<MethodInfo, (object Build, Seq<object> Held, Seq<object> Prior)>());

        internal TValue Recalled<TInputs, TValue>(object current, TInputs inputs, Func<TInputs, TValue> build) where TInputs : notnull where TValue : notnull {
            Kept<TInputs, TValue> fresh = new(inputs, new(() => build(inputs)));
            return _slots.Swap(slots => {
                (Seq<object> held, Seq<object> prior) = slots.Find(build.Method).Match(
                    Some: slot => ReferenceEquals(slot.Build, current) ? (slot.Held, slot.Prior) : (Seq<object>(), slot.Held),
                    None: static () => (Seq<object>(), Seq<object>()));
                return Found(held).IsSome ? slots : slots.AddOrUpdate(build.Method, (current, held.Add(Found(prior).IfNone(fresh)), prior));
            }).Find(build.Method).Bind(slot => Found(slot.Held)).IfNone(fresh).Built.Value;

            Option<Kept<TInputs, TValue>> Found(Seq<object> values)
                => values.Choose(static value => value is Kept<TInputs, TValue> kept ? Some(kept) : None).Find(kept => EqDefault<TInputs>.Equals(kept.Inputs, inputs));
        }
    }

    internal sealed class Measurement(LayoutPass pass, Seq<Key> path, BuildMemory memory) {
        private readonly object _build = new();
        private readonly Atom<HashSet<PhysicalAxis>> _read = Atom(HashSet<PhysicalAxis>());
        private readonly Atom<bool> _readsLayout = Atom(value: false);

        internal LayoutPass Pass { get; private set; } = pass;
        internal Seq<Key> Path { get; } = path;
        internal BuildMemory Memory => memory;
        internal bool ReadsLayout => _readsLayout.Value;

        internal View Drawn(View.Component component, BuildContext context) {
            try {
                return component.Build(context with { Scope = Some(this) });
            } finally {
                Pass = Pass with { Prior = [] };
            }
        }

        internal float Offered(PhysicalAxis along, float extent) {
            _ = _read.Swap(held => held.TryAdd(along));
            return extent;
        }

        internal Option<Bound<SessionLayout>> Read(Option<Bound<SessionLayout>> layout) {
            _ = _readsLayout.Swap(static _ => true);
            return layout;
        }

        internal bool Adapts(SKSize room)
            => _read.Value.Exists(along => along.Of(room).CompareTo(along.Of(new SKSize(Pass.Width, Pass.Height))) is not 0);

        internal TValue Recalled<TInputs, TValue>(TInputs inputs, Func<TInputs, TValue> build) where TInputs : notnull where TValue : notnull
            => memory.Recalled(_build, inputs, build);
    }

    internal StyleSheet Sheet => Enclosing.Map(static cascade => cascade.Sheet).IfNone(Theme.Sheet);
    internal Option<Cascade> Enclosing { get; init; }
    internal Option<Measurement> Scope { get; init; }
    public Option<Seq<Key>> Hovered { get; init; }
    public float Width { get => Scope.Fold(field, static (width, scope) => scope.Offered(PhysicalAxis.Horizontal, width)); init; } = Width;
    public float Height { get => Scope.Fold(field, static (height, scope) => scope.Offered(PhysicalAxis.Vertical, height)); init; } = float.PositiveInfinity;

    [Description("What a person folded, pinned, sized and typed in this pane, kept by the session showing it")]
    public Option<Bound<SessionLayout>> Layout { get => Scope.Fold(field, static (layout, scope) => scope.Read(layout)); init; }

    public bool RightToLeft => Scope.Map(static held => held.Pass.Mirrors).IfNone(() => Format.Culture.TextInfo.IsRightToLeft);

    public bool IsHovered(Key key)
        => Hovered.Exists(path => new Key.Path([key]).Segments is { IsEmpty: false } run
            && new Key.Path(path).Segments.AsSpan().IndexOf(run.AsSpan()) >= 0);

    private Cascade Cascade => Enclosing.IfNone(() => Cascade.Root(Theme, Theme.Over(Tier, None), Tier));

    public T Style<T>() where T : Monoid<T> => Cascade.Sheet.Of<T>();

    internal float Length(StyleRole role, LengthProperty length) => Cascade.Resolve(role, [])[length];

    [Description("Keeps what a static function made of equal inputs, for as long as the component stays at its place and asks again in each build. One build can ask a function for several inputs")]
    public TValue Remembered<TInputs, TValue>(TInputs inputs, Func<TInputs, TValue> build) where TInputs : notnull where TValue : notnull
        => Scope.Map(scope => scope.Recalled(inputs, build)).IfNone(() => build(inputs));

    [Description("Height a text of this type will take in the width offered, told from its length before it is laid out. An equal width gives the same function")]
    public Func<string, float> Heights(TypeRole role, float reserved = 0f)
        => Remembered((Theme.Host.Fonts, Type: Theme.Typed(role), Sample: role == TypeRole.Code ? "0" : "0n", Format.Culture, Width, Reserved: reserved), static given => {
            SKSize advance = given.Fonts.Layout([given.Sample], given.Type.TextStyle, given.Culture).Size;
            float columns = float.IsFinite(given.Width) && given.Width > 0f && advance.Width > 0f
                ? float.Max(1f, (given.Width - given.Reserved) * given.Sample.Length / advance.Width) : float.PositiveInfinity;
            float height = float.Max(1f, advance.Height);
            return new Func<string, float>(text => text.Split('\n').Sum(line => float.Max(1f, float.Ceiling(line.Length / columns)) * height));
        });

    public SKSize Measure(View view, Option<SKSize> offered = default) {
        SKSize asked = offered.IfNone(() => new SKSize(Width, Height));
        SKSize room = new(float.MaxNumber(0f, asked.Width), float.MaxNumber(0f, asked.Height));
        LayoutPass pass = Scope.Map(static held => held.Pass).IfNone(() => new LayoutPass([], [], Theme.Host.Fonts, Format, Tier, Width) { Hovered = Hovered, Layout = Layout })
            with { Width = float.MinNumber(room.Width, Width), Height = room.Height };
        Seq<Key> path = Scope.Map(static held => held.Path).IfNone([]).Add(view.Key.IfNone(static () => new Key.Position(0)));
        return Layouts.Preferred(pass, Layouts.Built(pass, Cascade, path, view, pass.Prior.Find(path), Some(room)), room);
    }
}

public sealed record ElementStyle(Option<StyleRole> Role) {
    public static ElementStyle None { get; } = new(Option<StyleRole>.None);

    public HashSet<StyleState> States { get; init; }
    public Option<Angle> Tint { get; init; }
    public Option<DataSeries> Series { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public Option<SKMatrix> Transform { get; init; }
    public Option<MotionLevel> Motion { get; init; }
    public StyleSheet Rules { get; init; } = StyleSheet.Empty;

    public static implicit operator ElementStyle(StyleRole role) => new(Some(role));

    public static ElementStyle Styled(StyleRole role, ViewStyle style) => new(Some(role)) { Rules = new([(role, style)]) };

    public ElementStyle WithState(StyleState state) => this with { States = States.TryAdd(state) };

    public ElementStyle Combine(ElementStyle rhs)
        => new(rhs.Role | Role) {
            States = States + rhs.States,
            Tint = rhs.Tint | Tint,
            Series = rhs.Series | Series,
            Opacity = Fraction.Clamped((float)Opacity * (float)rhs.Opacity),
            Transform = Transform.Bind(first => rhs.Transform.Map(first.PostConcat)) || rhs.Transform || Transform,
            Motion = rhs.Motion | Motion,
            Rules = Rules.Combine(rhs.Rules),
        };
}

public sealed record Behavior : Monoid<Behavior> {
    public static Behavior None { get; } = new();

    public Option<Interaction> Interaction { get; init; }
    public Seq<Command<Unit>> Menu { get; init; }
    public Option<View> Help { get; init; }
    public Option<Uri> Link { get; init; }
    public Option<Lift> Lift { get; init; }
    public Option<Drop> Drop { get; init; }
    public Option<Expiry> Expires { get; init; }

    static Behavior Monoid<Behavior>.Empty => None;

    public Behavior Combine(Behavior rhs)
        => ReferenceEquals(this, None) ? rhs
            : ReferenceEquals(rhs, None) ? this
            : new() {
                Interaction = rhs.Interaction | Interaction,
                Menu = Menu + rhs.Menu,
                Help = rhs.Help | Help,
                Link = rhs.Link | Link,
                Lift = rhs.Lift | Lift,
                Drop = rhs.Drop | Drop,
                Expires = rhs.Expires | Expires,
            };
}

public sealed record Expiry(NodaTime.Duration Lifetime, IO<Unit> Elapsed) {
    public static Fin<Expiry> Validated(NodaTime.Duration lifetime, IO<Unit> elapsed)
        => Fault.Unless(lifetime > NodaTime.Duration.Zero, SkiaReason.Range, lifetime).Map(_ => new Expiry(lifetime, elapsed));
}

public closed record Trigger {
    public sealed record Hover(NodaTime.Duration Delay) : Trigger;

    public sealed record Press : Trigger {
        public Option<NodaTime.Duration> Delay { get; init; }
    }

    public sealed record Secondary : Trigger;

    public sealed record Typed : Trigger {
        public Option<Key> Scope { get; init; }
    }

    public sealed record Held : Trigger;

    internal Seq<InputAction> Acts
        => this switch {
            Press or Typed => [InputAction.Press, InputAction.Confirm],
            Secondary or Held => [InputAction.ShowMenu],
            Hover => [],
        };

    internal bool AtPointer => this is Secondary;

    internal Option<AccessibilityRole> AnchorRole => this is Press ? Some(AccessibilityRole.PopUpButton) : None;

    internal Option<NodaTime.Duration> Hovered
        => this switch {
            Hover { Delay: var delay } => delay,
            Press { Delay: var delay } => delay,
            Secondary or Typed or Held => None,
        };
}
