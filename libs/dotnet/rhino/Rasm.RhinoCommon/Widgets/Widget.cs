using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Widget(params Seq<WidgetPart> Parts) : Monoid<Widget> {
    internal sealed record Sample((Type Type, object Identity) Key, IO<object> Work, Option<object> Ready,
        Func<Option<object>, Widget> Project, bool RequiredForPresentation);

    public Option<Bound<Plane>> Frame { get; init; }
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;
    public bool Output { get; init; }
    internal Seq<(Guid View, SKRect Bounds, SKRect Trigger, StateEdit Close)> Menus { get; init; }
    internal Seq<Sample> Samples { get; init; }
    internal bool AwaitingSamples { get; init; }

    public static Widget Empty { get; } = new();

    internal bool HasContent => !Parts.IsEmpty || !Samples.IsEmpty;
    internal bool ParticipatesInOutput => Output || Parts.Exists(static part => part.Output);

    // --- [SAMPLES]

    public static Widget Deferred(object identity, IO<Widget> draw, bool requiredForPresentation = true)
        => Deferred(identity, draw, static widget => widget, requiredForPresentation: requiredForPresentation);

    public static Widget Deferred<T>(object identity, IO<T> work, Func<T, Widget> draw, Option<T> ready = default,
        Func<Widget>? waiting = null, bool requiredForPresentation = true) where T : notnull
        => new() {
            Samples = [new((typeof(T), identity), work.Map(static value => (object)value), ready.Map(static value => (object)value),
                value => value.Map(held => draw((T)held)).IfNone(waiting ?? (static () => Empty)), requiredForPresentation)],
        };

    // --- [COMPOSITION]

    public static implicit operator Widget(WidgetPart part) => new(part);

    public static Widget operator +(Widget left, Widget right) => left.Combine(right);

    public Widget Combine(Widget other) {
        return (ReferenceEquals(this, Empty), ReferenceEquals(other, Empty)) switch {
            (true, _) => other,
            (_, true) => this,
            _ => Combined(Scoped(), other.Scoped()),
        };

        static Widget Combined(Widget left, Widget right) => new(left.Parts + right.Parts) {
            Menus = left.Menus + right.Menus, Samples = left.Samples + right.Samples,
            AwaitingSamples = left.AwaitingSamples || right.AwaitingSamples,
            Frame = left.Frame | right.Frame,
        };
    }

    internal Widget Scoped() => StyleSheet.Styles.IsEmpty && !Output ? this
        : MapParts(part => part with { StyleScope = StyleSheet.Combine(part.StyleScope), Output = Output || part.Output }) with {
            StyleSheet = WidgetStyleSheet.Empty,
            Output = false,
        };

    public Widget MapParts(Func<WidgetPart, WidgetPart> project) => Project(widget => widget with { Parts = widget.Parts.Map(project).Strict() });

    internal Widget Project(Func<Widget, Widget> project) => project(this) with {
        Samples = Samples.Map(sample => sample with { Project = value => sample.Project(value).Scoped().Project(project) }).Strict(),
    };

    // --- [STYLES]

    public Widget Styled(WidgetStyleSheet sheet) => MapParts(part => part with { StyleScope = part.StyleScope.Combine(sheet) });

    public Widget Styled(WidgetStyle style) => MapParts(part => part with { Style = style.Combine(part.Style) });

    public WidgetStyle AuthoredStyle(WidgetPart part) => StyleSheet.Combine(part.StyleScope).For(part);

    internal WidgetStyleSheet SheetFor(WidgetPart part, WidgetStyleSheet presence)
        => WidgetStyleSheet.Base.Combine(StyleSheet).Combine(part.StyleScope).Combine(presence);

    internal Seq<WidgetStyle> Styles(WidgetStyleSheet presence) => Parts.Map(part => SheetFor(part, presence).For(part));

    public Widget While(Scalar shown) => MapParts(part => part.While(shown));

    public Widget Passive() {
        return ReferenceEquals(this, Empty) ? this : Scoped().Project(static widget => {
            bool shared = widget.Parts.GroupBy(static part => part.Identity).Any(static group => toSeq(group).Map(Occurrence).Distinct().Count > 1);
            return widget with {
                Frame = None,
                Menus = [],
                Parts = toSeq(widget.Parts.OrderBy(static part => part.Input is not PartInput.Passive)).Map(part => Inert(part, shared)).Strict(),
            };
        });

        static Option<Key> Occurrence(WidgetPart part) => part.HoverInstance || part.Group.Bind(Occurrence);
        static WidgetPart Inert(WidgetPart part, bool shared) {
            Option<WidgetPart> group = part.Group.Map(owner => Inert(owner, shared));
            bool enabled = Settable(part) && group.ForAll(static owner => owner.Enabled);
            bool selected = enabled && Selected(part);
            WidgetStyleSheet sheet = WidgetStyleSheet.Base.Combine(part.StyleScope);
            WidgetStyle readout = part.Input is PartInput.Hold ? Handles.Engaged.Combine(part.ReadoutStyle) : part.ReadoutStyle;
            return part with {
                Primitives = part.Primitives.Map(Drawn).Strict(),
                Readout = part.Readout.Map(Written),
                ReadoutStyle = selected && part.Readout.IsSome ? Baked(sheet[WidgetRole.Readout, part.Series].Combine(readout), readout) : readout,
                Style = selected ? Baked(sheet.For(part), part.Style) : part.Style,
                HoverInstance = shared ? part.HoverInstance : None,
                Group = group,
                Enabled = enabled,
                Input = new PartInput.Passive(),
                Secondary = None,
                Click = None,
                Step = None,
                Scroll = None,
                Tooltip = None,
                FocusKey = None,
                IsMenu = false,
            };
        }

        static WidgetStyle Baked(WidgetStyle resolved, WidgetStyle own)
            => resolved.States.Find(WidgetStyleState.Selected).Map(delta => own.Combine(delta with {
                Stroke = Resolved(delta.Stroke, resolved.Stroke),
                Fill = Resolved(delta.Fill, resolved.Fill),
                Ink = Resolved(delta.Ink, resolved.Ink),
                Halo = Resolved(delta.Halo, resolved.Halo),
                Preview = Resolved(delta.Preview, resolved.Preview),
                States = default,
            })).IfNone(own);
        static Option<WidgetPaint> Resolved(Option<WidgetPaint> paint, Option<WidgetPaint> prior)
            => paint.Bind(held => held is WidgetPaint.Shifted { By: var by }
                ? prior.Bind(under => by.FoldM(under, static (current, modifier) => current.Modified(modifier)).As().ToOption()) : Some(held));
        static bool Settable(WidgetPart part) => part.Enabled && part.Input switch {
            PartInput.Choose { Of: var bound } => bound.Settable,
            PartInput.Hold { Drag.Motions: var motions } => motions.ForAll(static motion => motion.By.Settable),
            PartInput.Enclose { Members: var members } => members.ForAll(static member => member.Flag.Settable),
            PartInput.Passive or PartInput.Press or PartInput.Carry => true,
        };
        static bool Selected(WidgetPart part)
            => (part.Input is PartInput.Choose { Of: var bound, Value: var value } && bound.Number().Is(value).Value(ScalarScope.Still) > 0d) || part.Group.Exists(Selected);
        static Readout Written(Readout readout) => new(readout.Runs.Map(static run => run switch {
            ReadoutRun.Field { Of: var bound } field => new ReadoutRun.Value(bound.Number(), field.Format) {
                When = field.When, Size = field.Size, Accent = field.Accent, Weight = field.Weight, Refused = bound.Refused.IsSome ? 1d : field.Refused,
            },
            ReadoutRun.Text or ReadoutRun.Value or ReadoutRun.Displacement => run,
        }).Strict());
        static Primitive Drawn(Primitive primitive) => primitive switch {
            Primitive.Label label => label with { Readout = Written(label.Readout) },
            Primitive.Ruler ruler => ruler with { SnapTo = None },
            Primitive.Painting painting => painting with { Interactive = false },
            Primitive.Built built => built with { Project = value => built.Project(value).Map(Drawn) },
            Primitive.Geometry or Primitive.Sector or Primitive.Path or Primitive.Samples or Primitive.Shape or Primitive.Field or Primitive.Burst
                or Primitive.Inset or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => primitive,
        };
    }

    // --- [PLACEMENT]

    public Widget In(PartFrame frame) => MapParts(part => part with { Frame = frame });

    public Widget In(Key occurrence) => MapParts(part => part.In(occurrence));

    public Widget In(RhinoViewport viewport) => In(viewport.Id);

    public Widget In(Guid viewport) => Project(widget => widget with {
        Parts = widget.Parts.Filter(part => part.Viewport.ForAll(viewport.Equals)).Map(part => part with { Viewport = Some(viewport) }).Strict(),
        Menus = widget.Menus.Filter(menu => menu.View == viewport).Strict(),
    });

    public Widget Under(params Seq<Motion> motions) => MapParts(part => part with { Motions = motions + part.Motions });

    public Seq<SKRect> OccupiedIn(Guid viewport) => Menus.Filter(menu => menu.View == viewport).Map(static menu => menu.Bounds).Strict();

    internal HashMap<Key, Point3d> Targets(ScalarScope scope) => toHashMap(toSeq(Parts.Choose(part => part.Keyed
        .Bind(_ => part.StableTarget).Map(key => (Key: key, Part: part)))
        .GroupBy(static row => row.Key)).Choose(group => toSeq(group.Take(2)) is [var target] ? Some((target.Key, target.Part.Anchor(scope))) : None));
}
