using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WidgetPreview(
    Guises Guises, DisplayRules Rules, bool Wires, bool Meshes, bool Visible, bool Selected, bool Highlighted, ObjectDisplayStyle Style) {

    private static readonly WidgetPaint s_clear = new ColorBinding.Set(EtoAppearance.Tone(Colors.Transparent));
    private static readonly PartInput s_passive = new PartInput.Passive();
    private static readonly ConditionalWeakTable<DocumentDisplay, DisplayChanges> s_watchers = [];

    internal static HostEvent<Unit> Changed(DocumentDisplay display)
        => new(nameof(WidgetPreview), s_watchers.GetValue(display, static settings => new DisplayChanges(settings)).Subscribe);

    internal static WidgetPreview Of(IDocumentObject owner, DocumentDisplay display, DisplayRules rules)
        => new(display.Guises ?? Defaults.UserDefault, rules, display.DrawWires, display.DrawMeshes,
            owner.Document?.State is DocumentState.Active && display.Enabled
                && (display.DrawWires || display.DrawMeshes) && IsDrawn(owner, display),
            owner.Selected, owner.Selected && !display.OnlySelected, owner.DisplayStyle);

    internal static bool IsDrawn(IDocumentObject owner, DocumentDisplay display)
        => owner.Activity is ObjectActivity.Enabled && (display.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);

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
        Color wire = Highlighted && active.HasColour ? active.Colour : colour.IfNone(curve.Colour);
        Color dot = Highlighted && mark.HasColour ? mark.Colour : colour.IfNone(point.Colour);
        Color face = Highlighted && selected.CurvedNatural.HasColour ? selected.CurvedNatural.Colour
            : (tint.Map(Defaults.AutoDiffuseColour)
                || Conversions.Present(meta.Get(StandardNames.Display.Diffuse, out Color diffuse), diffuse)
                || colour.Map(Defaults.AutoDiffuseColour)).IfNone(standard.CurvedNatural.Colour);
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
        WidgetPaint line = Painted(wire);
        WidgetPaint fill = Painted(face);
        WidgetPaint pin = Painted(dot);
        return new(Rules.DoesHide(meta),
            new WidgetStyle {
                Stroke = Some(line),
                Width = ScalarOf(width),
                Dash = dashes.Bind(static dash => dash.Count == 2 ? Some(((double)dash[0], (double)dash[1]))
                    : dash.IsSolid ? Some((0d, 0d)) : None),
            },
            new WidgetStyle {
                Stroke = Some(pin),
                Fill = Conversions.Present(meta.Get(StandardNames.Display.SymbolInterior, out Color inside), inside).Map(Painted),
                Extent = ScalarOf(extent),
                Inner = ScalarOf(Number(meta, StandardNames.Display.AltSize).Map(static size => size * 2d)),
                Point = symbol.Map(static shown => shown.Style),
                PointRotation = symbol.Map(shown => shown.Angle + emphasis) || Conversions.Present(emphasis != 0f, emphasis),
            },
            new WidgetStyle { Stroke = Some(line), Fill = Some(fill) });
    }

    private static Option<double> Number(MetaData meta, MetaName key)
        => Conversions.Present(meta.Get(key, out double value), value) || Conversions.Present<double>(meta.Get(key, out int whole), whole);

    private static Option<Scalar> ScalarOf(Option<double> number)
        => number.Filter(static size => size is >= 0d and < double.PositiveInfinity).Map(static size => (Scalar)size);

    private static WidgetPaint Painted(Color colour) => new ColorBinding.Set(EtoAppearance.Tone(colour));

    internal Widget Project(Widget widget, Func<WidgetPart, WidgetMarks> marks)
        => widget with {
            Parts = widget.Parts.Choose(part => {
                WidgetMarks style = marks(part);
                bool face = part.Primitives.Exists(IsFace);
                Seq<Primitive> primitives = part.Primitives.Filter(primitive => Wires || Meshes && IsFace(primitive))
                    .Map(primitive => Meshes ? primitive : primitive switch {
                        Primitive.Path path => path with { Fill = None },
                        Primitive.Sector sector => sector with { Fill = None },
                        Primitive.Geometry geometry => geometry with { Fill = None, Texture = None },
                        _ => primitive,
                    }).Strict();
                WidgetPart projection = part with {
                    Primitives = primitives,
                    Group = Wires ? part.Group : None,
                    Input = Wires ? part.Input : s_passive,
                    Click = Wires ? part.Click : None,
                    Secondary = Wires ? part.Secondary : None,
                    Scroll = Wires ? part.Scroll : None,
                    Step = Wires ? part.Step : None,
                    Tooltip = Wires ? part.Tooltip : None,
                    Readout = Wires ? part.Readout : None,
                    Style = (part.Role == WidgetRole.Handle || primitives.Exists(IsPoint) ? style.Point
                        : face ? style.Face : style.Wire).Combine(part.Style)
                        .Combine((face, Wires, Meshes) switch {
                            (true, false, true) => new WidgetStyle { Stroke = Some(s_clear), Halo = Some(s_clear) },
                            (true, true, false) => new WidgetStyle { Fill = Some(s_clear) },
                            _ => WidgetStyle.Empty,
                        }),
                };
                return Conversions.Present(!style.Hidden && (part.Primitives.IsEmpty ? Wires : !primitives.IsEmpty), projection);
            }).Strict(),
        };

    private static bool IsPoint(Primitive primitive)
        => primitive is Primitive.Grip or Primitive.Path { Through: [_] }
            or Primitive.Geometry { Value: Rhino.Geometry.Point or Rhino.Geometry.PointCloud };

    private static bool IsFace(Primitive primitive)
        => primitive is Primitive.Geometry { Value: Mesh or Brep or Extrusion or Surface or SubD }
            or Primitive.Path { Fill.IsSome: true } or Primitive.Sector { Fill.IsSome: true } or Primitive.Field;

    private sealed class DisplayChanges(DocumentDisplay display) {
        private (Guises Guises, DisplayRules Rules, bool Enabled, bool OnlySelected, bool Wires, bool Meshes)? _prior;
        private event Action<Unit>? Changed;

        internal IO<Unit> Subscribe(Action<Unit> subscriber)
            => Scopes.Acquired(IO.lift(() => {
                if (Changed is null)
                    RhinoApp.Idle += Observed;
                Changed += subscriber;
                return subscriber;
            }).OnMainThread, held => IO.lift(() => {
                Changed -= held;
                if (Changed is null) {
                    RhinoApp.Idle -= Observed;
                    _prior = null;
                }
            }).OnMainThread).Map(unit);

        private void Observed(object? sender, EventArgs args) {
            var current = (display.Guises ?? Defaults.UserDefault, display.CurrentRuleSet,
                display.Enabled, display.OnlySelected, display.DrawWires, display.DrawMeshes);
            if (_prior != current) {
                _prior = current;
                Changed?.Invoke(unit);
            }
        }
    }
}

internal sealed record WidgetMarks(bool Hidden, WidgetStyle Wire, WidgetStyle Point, WidgetStyle Face);
