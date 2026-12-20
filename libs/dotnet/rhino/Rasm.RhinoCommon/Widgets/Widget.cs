using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets;

public sealed record Widget(params Seq<WidgetPart> Parts) : Monoid<Widget> {
    public Option<Bound<Plane>> Frame { get; init; }
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;
    public bool Output { get; init; }
    internal Seq<(Guid View, System.Drawing.RectangleF Bounds, StateEdit Close)> Menus { get; init; }
    internal Seq<Sample> Samples { get; init; }
    internal bool AwaitingSamples { get; init; }

    internal sealed record Sample((Type Type, object Identity) Key, IO<object> Work, Option<object> Ready, Func<Option<object>, Widget> Project);

    public static Widget Empty { get; } = new();

    public static Widget Deferred(object identity, IO<Widget> draw) => Deferred(identity, draw, static widget => widget);

    public static Widget Deferred<T>(object identity, IO<T> work, Func<T, Widget> draw, Option<T> ready = default,
        Func<Widget>? waiting = null) where T : notnull
        => new() {
            Samples = [new((typeof(T), identity), work.Map(static value => (object)value), ready.Map(static value => (object)value),
                value => value.Map(held => draw((T)held)).IfNone(waiting ?? (static () => Empty)))],
        };

    public static implicit operator Widget(WidgetPart part) => new(part);

    public static Widget operator +(Widget left, Widget right) => left.Combine(right);

    public Widget Combine(Widget other)
        => (ReferenceEquals(this, Empty), ReferenceEquals(other, Empty)) switch {
            (true, _) => other,
            (_, true) => this,
            _ => new(Parts + other.Parts) {
                Menus = Menus + other.Menus, AwaitingSamples = AwaitingSamples || other.AwaitingSamples,
                Samples = Samples + other.Samples, Frame = Frame | other.Frame, StyleSheet = StyleSheet.Combine(other.StyleSheet), Output = Output || other.Output,
            },
        };

    public Widget Styled(WidgetStyleSheet sheet) => this with { StyleSheet = StyleSheet.Combine(sheet) };

    public Widget Styled(WidgetStyle style) => Decorated(part => part with { Style = style.Combine(part.Style) });

    public Widget While(Scalar shown) => Decorated(part => part.While(shown));

    public Widget In(PartFrame frame) => Decorated(part => part with { Frame = frame });

    public Widget In(RhinoViewport viewport) {
        Guid id = viewport.Id;
        return Decorated(part => part with { Viewport = Some(id) });
    }

    public Widget Under(params Seq<Motion> motions) => Decorated(part => part with { Motions = motions + part.Motions });

    private Widget Decorated(Func<WidgetPart, WidgetPart> draw) => this with {
        Parts = Parts.Map(draw).Strict(),
        Samples = Samples.Map(sample => sample with { Project = widget => sample.Project(widget).Decorated(draw) }).Strict(),
    };

    internal Seq<WidgetStyle> Styles(WidgetStyleSheet presence) => Parts.Map(WidgetStyleSheet.Base.Combine(StyleSheet).Combine(presence).For);

    internal Seq<CameraPicture> Pictures => Parts.Bind(static part => toSeq(part.Primitives.OfType<CameraPicture>().Select(picture => picture.In(part.Viewport))));

    internal HashMap<Key, Point3d> Targets(ScalarScope scope) => toHashMap(Parts.Choose(part => part.Keyed.Map(key => (key, part.Anchor(scope)))));
}
