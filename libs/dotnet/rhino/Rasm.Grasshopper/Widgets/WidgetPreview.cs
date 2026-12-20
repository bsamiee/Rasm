using Rasm.RhinoCommon.Widgets.Drawing;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.Eto.Styling;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WidgetPreview(
    Guises Guises, DisplayRules Rules, bool Wires, bool Meshes, bool Visible, bool Selected, bool Highlighted, ObjectDisplayStyle Style) {

    private static readonly WidgetPaint s_clear = new ColorBinding.Set(EtoAppearance.Tone(Colors.Transparent));
    private static readonly PartInput s_passive = new PartInput.Passive();
    private static readonly ConditionalWeakTable<DocumentDisplay, DisplayWatch> s_watches = [];

    internal static HostEvent<Unit> Changed(DocumentDisplay display)
        => new(nameof(WidgetPreview), s_watches.GetValue(display, static settings => new DisplayWatch(settings)).Subscribe);

    internal static WidgetPreview Of(IDocumentObject owner, DocumentDisplay display, DisplayRules rules) {
        bool meshes = display.DrawMeshes && owner.DisplayStyle is not (ObjectDisplayStyle.Wireframe or ObjectDisplayStyle.BoundingBox or ObjectDisplayStyle.BoundingBoxCorners);
        return new(display.Guises ?? Defaults.UserDefault, rules, display.DrawWires, meshes,
            owner.Document?.State is DocumentState.Active && display.Enabled && (display.DrawWires || meshes) && IsDrawn(owner, display),
            owner.Selected, owner.Selected && !display.OnlySelected, owner.DisplayStyle);
    }

    internal static bool IsDrawn(IDocumentObject owner, DocumentDisplay display)
        => owner.Activity is ObjectActivity.Enabled && (display.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);

    // --- [MARKS]

    internal WidgetMarks Marks(MetaData meta, Option<Color> parameter) {
        Guise standard = Guises.Standard;
        Guise selected = Guises.Selected;
        GuiseCurve curve = standard.Curves;
        GuiseCurve active = selected.Curves;
        GuisePoint point = standard.Points;
        GuisePoint mark = selected.Points;
        Option<Color> tint = Conversions.Present(Rules.DoesTint(meta, out Color ruled), ruled);
        Option<Color> colour = tint || Conversions.Present(meta.Get(StandardNames.Display.Colour, StandardNames.Display.Color, out Color item), item)
            || parameter;
        Option<Color> diffuse = tint.Map(Defaults.AutoDiffuseColour)
            || Conversions.Present(meta.Get(StandardNames.Display.Diffuse, out Color shaded), shaded)
            || colour.Map(Defaults.AutoDiffuseColour);
        Option<double> width = Conversions.Present<double>(Rules.DoesWide(meta, out float wide), wide)
            || Number(meta, StandardNames.Display.Stroke)
            || Conversions.Present<double>(Highlighted && active.HasStroke, active.Stroke)
            || Conversions.Present<double>(curve.HasStroke, curve.Stroke);
        Option<Dash8> dashes = Conversions.Present(Rules.DoesDash(meta, out Dash8 pattern), pattern)
            || Conversions.Present(StandardNames.Display.ParseDashPattern(meta[StandardNames.Display.Dashes].InternalData, out Dash8 dash), dash)
            || Optional(Highlighted && active.HasDashes ? active.Dashes : curve.Dashes);
        Option<double> extent = Conversions.Present<double>(Rules.DoesSize(meta, out float size), size)
            || Number(meta, StandardNames.Display.Size)
            || Conversions.Present<double>(Highlighted && mark.HasSize, mark.Size)
            || Conversions.Present<double>(point.HasSize, point.Size);
        DisplayPointAttributes pointBase = (Highlighted && mark.HasSymbol ? mark : point).Attributes;
        Option<(PointStyle Style, float Angle)> symbol = Conversions.Present(Rules.DoesIcon(meta, out PointStyle icon, out float rotation), (icon, rotation))
            || Conversions.Present(StandardNames.Display.ParsePointSymbolMetaValue(meta[StandardNames.Display.Symbol].InternalData, out PointStyle style,
                out double angle), (style, (float)angle))
            || Optional(pointBase.PointStyle).Map(shape => (shape, pointBase.RotationRadians ?? 0f));
        float emphasis = StandardNames.Display.ParsePointAngleMetaValue(meta[StandardNames.Display.SymbolAngle].InternalData, out double radians)
            && double.IsFinite(radians) ? (float)radians : 0f;
        WidgetPaint line = Painted(Highlighted && active.HasColour ? active.Colour : colour.IfNone(curve.Colour));
        WidgetPaint pin = Painted(Highlighted && mark.HasColour ? mark.Colour : colour.IfNone(point.Colour));
        WidgetPaint curved = Painted(Highlighted && selected.CurvedNatural.HasColour ? selected.CurvedNatural.Colour : diffuse.IfNone(standard.CurvedNatural.Colour));
        WidgetPaint planar = Painted(Highlighted && selected.PlanarNatural.HasColour ? selected.PlanarNatural.Colour : diffuse.IfNone(standard.PlanarNatural.Colour));
        return new(Rules.DoesHide(meta),
            new WidgetStyle {
                Stroke = Some(line),
                Width = ScalarOf(width),
                Dash = dashes.Map(static dash => dash.IsSolid ? DashPattern.Solid
                    : DashPattern.Validated(toSeq(Enumerable.Range(0, dash.Count)).Map(index => (double)dash[index])).ThrowIfFail()),
            },
            new WidgetStyle {
                Stroke = Some(pin),
                Fill = Conversions.Present(meta.Get(StandardNames.Display.SymbolInterior, out Color inside), inside).Map(Painted),
                Extent = ScalarOf(extent),
                Inner = ScalarOf(Number(meta, StandardNames.Display.AltSize).Map(static size => size * 2d)),
                Point = symbol.Map(static shown => shown.Style),
                PointRotation = symbol.Map(shown => shown.Angle + emphasis) || Conversions.Present(emphasis != 0f, emphasis),
            },
            new WidgetStyle { Stroke = Some(line), Fill = Some(curved) },
            new WidgetStyle { Stroke = Some(line), Fill = Some(planar) });
    }

    private static Option<double> Number(MetaData meta, MetaName key)
        => Conversions.Present(meta.Get(key, out double value), value) || Conversions.Present<double>(meta.Get(key, out int whole), whole);

    private static Option<Scalar> ScalarOf(Option<double> number)
        => number.Filter(static size => size is >= 0d and < double.PositiveInfinity).Map(static size => (Scalar)size);

    private static WidgetPaint Painted(Color colour) => new ColorBinding.Set(EtoAppearance.Tone(colour));

    // --- [PROJECTION]

    internal Widget Project(Widget widget, Func<WidgetPart, WidgetMarks> marks)
        => widget with { Parts = widget.Parts.Choose(part => Projected(part, marks(part))).Strict() };

    private Option<WidgetPart> Projected(WidgetPart part, WidgetMarks marks) {
        Seq<Primitive> primitives = part.Primitives.Filter(primitive => Wires || Meshes && IsFace(primitive))
            .Map(primitive => (Meshes, primitive) switch {
                (false, Primitive.Path path) => path with { Fill = None },
                (false, Primitive.Sector sector) => sector with { Fill = None },
                (false, Primitive.Geometry geometry) => geometry with { Fill = None, Texture = None },
                _ => primitive,
            }).Strict();
        bool face = part.Primitives.Exists(IsFace);
        WidgetStyle role = (part.Role == WidgetRole.Handle || primitives.Exists(IsPoint), face, part.Primitives.Exists(IsCurved)) switch {
            (true, _, _) => marks.Point,
            (false, true, true) => marks.Face,
            (false, true, false) => marks.Planar,
            (false, false, _) => marks.Wire,
        };
        WidgetStyle masked = (face, Wires, Meshes) switch {
            (true, false, true) => new WidgetStyle { Stroke = Some(s_clear), Halo = Some(s_clear) },
            (true, true, false) => new WidgetStyle { Fill = Some(s_clear) },
            _ => WidgetStyle.Empty,
        };
        WidgetPart inert = Wires ? part : part with {
            Group = None,
            Input = s_passive,
            Click = None,
            Secondary = None,
            Scroll = None,
            Step = None,
            Tooltip = None,
            Readout = None,
        };
        return Conversions.Present(!marks.Hidden && (part.Primitives.IsEmpty ? Wires : !primitives.IsEmpty),
            inert with { Primitives = primitives, Style = role.Combine(part.Style).Combine(masked) });
    }

    private static bool IsPoint(Primitive primitive)
        => primitive is Primitive.Grip or Primitive.Path { Through: [_] }
            or Primitive.Geometry { Value: Rhino.Geometry.Point or Rhino.Geometry.PointCloud };

    private static bool IsCurved(Primitive primitive) => primitive is Primitive.Geometry { Value: Mesh or Brep or Extrusion or Surface or SubD };

    private static bool IsFace(Primitive primitive)
        => IsCurved(primitive) || primitive is Primitive.Path { Fill.IsSome: true } or Primitive.Sector { Fill.IsSome: true } or Primitive.Field;

    // --- [WATCH]

    private sealed class DisplayWatch(DocumentDisplay display) {
        private readonly Ref<HashMap<object, Action<Unit>>> _listeners = Ref(HashMap<object, Action<Unit>>());
        private readonly Ref<Option<(Guises Guises, DisplayRules Rules, bool Enabled, bool OnlySelected, bool Wires, bool Meshes)>> _seen =
            Ref(Option<(Guises, DisplayRules, bool, bool, bool, bool)>.None);

        internal IO<Unit> Subscribe(Action<Unit> deliver)
            => Scopes.Acquired(
                (from token in IO.lift(static () => new object())
                 from prior in _listeners.Exchange(held => held.Add(token, deliver))
                 from attached in when(prior.IsEmpty, IO.lift(() => RhinoApp.Idle += Observed)).As()
                 select token).OnMainThread,
                token => (from prior in _listeners.Exchange(held => held.Remove(token))
                          from detached in when(prior.Count == 1 && prior.ContainsKey(token), IO.lift(() => RhinoApp.Idle -= Observed) >> _seen.Exchange(static _ => None).Map(unit)).As()
                          select unit).OnMainThread).Map(unit);

        private void Observed(object? sender, EventArgs args)
            => ignore(Session.Run(
                from current in IO.lift(() => Some((display.Guises ?? Defaults.UserDefault, display.CurrentRuleSet,
                    display.Enabled, display.OnlySelected, display.DrawWires, display.DrawMeshes)))
                from prior in _seen.Exchange(_ => current)
                from notified in when(prior != current, IO.lift(() => toSeq(_listeners.Value.Values).Iter(listener => listener(unit)))).As()
                select unit, nameof(WidgetPreview)));
    }
}

internal sealed record WidgetMarks(bool Hidden, WidgetStyle Wire, WidgetStyle Point, WidgetStyle Face, WidgetStyle Planar);
