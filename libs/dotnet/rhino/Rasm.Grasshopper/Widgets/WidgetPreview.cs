using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Types.Colour;
using Rasm.Eto.Styling;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WidgetPreview(
    Guises Guises, DisplayRules Rules, bool Wires, bool Meshes, bool Visible, bool Selected, bool Highlighted, ObjectDisplayStyle Style) {

    private static readonly WidgetStyle s_faceOnly = Masked(new() {
        Stroke = WidgetPaint.Transparent, Halo = WidgetPaint.Transparent, HaloWidth = 0d,
        Width = Some<Scalar>(0d), OccludedOpacity = 0d,
    });
    private static readonly WidgetStyle s_wireOnly = Masked(new() { Fill = WidgetPaint.Transparent, Preview = WidgetPaint.Transparent });
    private static readonly ConditionalWeakTable<DocumentDisplay, DisplayWatch> s_watches = [];

    internal Option<DisplayCache> Cache { get; init; }
    internal HashMap<Guid, Color> Overrides { get; init; }

    internal static HostEvent<Unit> Changed(DocumentDisplay display)
        => new(nameof(WidgetPreview), s_watches.GetValue(display, static settings => new DisplayWatch(settings)).Subscribe);

    internal static WidgetPreview Of(IDocumentObject owner, DocumentDisplay display, DisplayRules rules) {
        bool meshes = display.DrawMeshes && owner.DisplayStyle is not (ObjectDisplayStyle.Wireframe or ObjectDisplayStyle.BoundingBox or ObjectDisplayStyle.BoundingBoxCorners);
        return new(display.Guises ?? Defaults.UserDefault, rules, display.DrawWires, meshes,
            (display.DrawWires || meshes) && DocumentVisibility.IsDrawn(owner, display),
            owner.Selected, owner.Selected && !display.OnlySelected, owner.DisplayStyle) {
            Overrides = owner is Component component ? ColoursOf(component) : [],
        };
    }

    // --- [MARKS]

    internal static HashMap<Guid, Color> ColoursOf(Component component)
        => toHashMap(toSeq(component.Parameters).Choose(static parameter =>
            Optional(parameter.ColourOverride).Map(colour => (parameter.InstanceId, colour.ToEto()))));

    internal static Guise StandardOf(Guises guises, Option<Color> parameter)
        => parameter.Map(colour => guises.WithStandard(guises.StandardUnresolved.WithColour(colour)).Standard).IfNone(guises.Standard);

    internal WidgetMarks Marks(MetaData meta, Option<Color> parameter) {
        Guise standard = StandardOf(Guises, parameter);
        Guise selected = Guises.Selected;
        GuisePoint point = standard.Points;
        GuisePoint mark = selected.Points;
        Option<Color> tint = Conversions.Present(Rules.DoesTint(meta, out Color ruledColour), ruledColour);
        Option<Color> colour = tint || ColourOf(meta, StandardNames.Display.Colour) || ColourOf(meta, StandardNames.Display.Color);
        Option<Color> diffuse = tint || ColourOf(meta, StandardNames.Display.Diffuse) || colour.Map(static value => value.Lighten(0.2f));
        Option<double> width = Conversions.Present<double>(Rules.DoesWide(meta, out float wide), wide) || Number(meta, StandardNames.Display.Stroke);
        Option<DashPattern> dashes = (Conversions.Present(Rules.DoesDash(meta, out Dash8 pattern), pattern)
            || Conversions.Present(StandardNames.Display.ParseDashPattern(meta[StandardNames.Display.Dashes].InternalData, out Dash8 dash), dash))
            .Bind(static source => Pattern(source.ToArray(1f)));
        Option<double> extent = Conversions.Present<double>(Highlighted && mark.HasSize, mark.Size)
            || Conversions.Present<double>(Rules.DoesSize(meta, out float size), size)
            || Number(meta, StandardNames.Display.Size)
            || Conversions.Present<double>(point.HasSize, point.Size);
        Option<(PointStyle Style, float Angle)> ruled = Conversions.Present(Rules.DoesIcon(meta, out PointStyle icon, out float rotation), (icon, rotation));
        Option<(PointStyle Style, float Angle)> symbol = Conversions.Present(StandardNames.Display.ParsePointSymbolMetaValue(
            meta[StandardNames.Display.Symbol].InternalData, out PointStyle style, out double angle), (style, (float)angle));
        Option<float> angleOverride = Conversions.Present(
            StandardNames.Display.ParsePointAngleMetaValue(meta[StandardNames.Display.SymbolAngle].InternalData, out double radians)
            && radians is >= -float.MaxValue and <= float.MaxValue, (float)radians);
        Seq<float> angles = Seq(symbol.Map(static shown => shown.Angle).Filter(static value => value is not 0f),
            angleOverride, ruled.Map(static shown => shown.Angle)).Somes();
        Color pin = Highlighted && mark.HasColour ? mark.Colour : colour.IfNone(point.Colour);
        return new(Rules.DoesHide(meta),
            toHashMap(toSeq(Enum.GetValues<CurveKind>()).Map(kind => (kind, Wire(kind)))),
            toHashMap(toSeq(Enum.GetValues<FaceKind>()).Map(kind => (kind, Face(kind)))),
            new WidgetStyle {
                Stroke = Some(Painted(pin)),
                Fill = Some(Painted(ColourOf(meta, StandardNames.Display.SymbolInterior).IfNone(pin))),
                Extent = ScalarOf(extent),
                Inner = ScalarOf(Number(meta, StandardNames.Display.AltSize).Map(static size => size * 2d)),
                Point = (Highlighted ? Optional(mark.Attributes.PointStyle) : None)
                    || (ruled || symbol).Map(static shown => shown.Style) || Optional(point.Attributes.PointStyle),
                PointRotation = (Highlighted ? Optional(mark.Attributes.RotationRadians) : None)
                    || angles.Head.Map(_ => Enumerable.Sum(angles)) || Optional(point.Attributes.RotationRadians),
            });

        WidgetStyle Wire(CurveKind kind) {
            GuiseCurve curve = standard.FindAppropriateGuise(kind);
            GuiseCurve active = selected.FindAppropriateGuise(kind);
            return new() {
                Stroke = Some(Painted(Highlighted && active.HasColour ? active.Colour : colour.IfNone(curve.Colour))),
                Width = ScalarOf(Conversions.Present<double>(Highlighted && active.HasStroke, active.Stroke)
                    || width || Conversions.Present<double>(curve.HasStroke, curve.Stroke)),
                Dash = (Highlighted && active.HasDashes ? Pattern(active.Dashes.ToDashPattern(1f)) : None)
                    || dashes || (curve.HasDashes ? Pattern(curve.Dashes.ToDashPattern(1f)) : None),
            };
        }

        Color Face(FaceKind kind) {
            GuiseFacet active = selected.FindAppropriateGuise(kind);
            return Highlighted && active.HasColour ? active.Colour : diffuse.IfNone(standard.FindAppropriateGuise(kind).Colour);
        }
    }

    private static Option<Color> ColourOf(MetaData meta, MetaName key)
        => Conversions.Present(meta.Get(key, out Color value), value)
            || Conversions.Present(meta.Get(key, out Colour colour), colour).Map(static held => held.ToEto());

    private static Option<double> Number(MetaData meta, MetaName key)
        => Conversions.Present(meta.Get(key, out double value), value) || Conversions.Present<double>(meta.Get(key, out int whole), whole);

    private static Option<Scalar> ScalarOf(Option<double> number)
        => number.Filter(static size => size is >= 0d and < double.PositiveInfinity).Map(static size => (Scalar)size);

    private static Option<DashPattern> Pattern(float[]? lengths)
        => lengths is null ? Some(DashPattern.Solid) : DashPattern.Validated(toSeq(lengths).Map(static length => (double)length)).ToOption();

    private static WidgetPaint Painted(Color colour) => EtoAppearance.Tone(colour);

    // --- [PROJECTION]

    internal Widget Project(Widget widget, WidgetStyleSheet presence, Func<WidgetPart, WidgetMarks> marks) {
        WidgetStyleSheet theme = WidgetStyleSheet.Base;
        Widget projected = widget with { Parts = widget.Parts.Choose(part => marks(part) is { Hidden: false } ink ? Projected(part, ink) : None).Strict() };
        return Wires ? projected : projected.Passive().MapParts(static part => part with { Group = None, Readout = None });

        Option<WidgetPart> Projected(WidgetPart part, WidgetMarks ink) {
            WidgetStyle authored = widget.AuthoredStyle(part).Combine(presence.For(part));
            bool filled = (authored.Fill || theme.For(part).Fill).Exists(static paint => paint != WidgetPaint.Transparent);
            Seq<(Primitive Primitive, bool Face)> layers = part.Primitives.Bind(primitive => Layered(primitive, filled)).Strict();
            Option<Primitive> face = layers.Find(static layer => layer.Face).Map(static layer => layer.Primitive);
            Seq<Primitive> primitives = layers.Map(static layer => layer.Primitive).Strict();
            Option<CurveKind> edge = primitives.Choose(EdgeKind).Head;
            WidgetStyle wire = ink.Wires.Find(edge.IfNone(CurveKind.Curve)).IfNone(WidgetStyle.Empty);
            WidgetStyle style = (part.Role == WidgetRole.Handle || primitives.Exists(IsPoint), face.IsSome || edge.IsSome) switch {
                (false, _) => wire,
                (true, false) => ink.Point,
                (true, true) => wire.Combine(ink.Point with { Stroke = None }),
            };
            WidgetStyle paint = style.Combine(authored);
            WidgetStyle mask = !Wires ? s_faceOnly : !Meshes && face.IsSome ? s_wireOnly : WidgetStyle.Empty;
            WidgetPart drawn = part with {
                Primitives = primitives,
                Style = (paint with { Fill = authored.Fill || face.Bind(shape => Facet(shape, ink.Faces)).Map(Painted) || paint.Fill }).Combine(mask),
            };
            return Conversions.Present(part.Primitives.IsEmpty ? Wires : !layers.IsEmpty, drawn)
                .Map(visible => Wires && part.Group.Exists(Hidden)
                    ? new Widget(visible).Passive().Parts[0] with { Group = None, HoverInstance = None }
                    : visible);
        }

        bool Hidden(WidgetPart group) => marks(group).Hidden
            || (!Meshes && !group.Primitives.IsEmpty && group.Primitives.ForAll(primitive => Layered(primitive, filled: false).IsEmpty));
    }

    private static WidgetStyle Masked(WidgetStyle mask)
        => mask with { States = toHashMap(toSeq(WidgetStyleState.Items).Map(state => (state, mask))) };

    private Seq<(Primitive Primitive, bool Face)> Layered(Primitive primitive, bool filled) {
        return primitive switch {
            Primitive.Geometry geometry => GeometryLayers(geometry),
            Primitive.Field or CameraPicture or Primitive.Object => Meshes ? [(primitive, true)] : [],
            Primitive.Path path => Draw(Meshes ? path : path with { Fill = None, Hatch = None },
                path.Closed && path.Through.Count >= 3 && (filled || path.Fill.IsSome || path.Hatch.IsSome)),
            Primitive.Sector sector => Draw(Meshes ? sector : sector with { Fill = None, Hatch = None },
                sector.Inner != sector.Outer && (filled || sector.Fill.IsSome || sector.Hatch.IsSome)),
            Primitive.Shape => Draw(primitive, face: true),
            Primitive.Built or Primitive.Samples or Primitive.Ruler or Primitive.Label or Primitive.Burst or Primitive.Inset
                or Primitive.Painting or Primitive.Image or Primitive.Grip => Draw(primitive, face: false),
        };

        Seq<(Primitive Primitive, bool Face)> Draw(Primitive shape, bool face) => Wires || (Meshes && face) ? [(shape, face)] : [];
    }

    private Seq<(Primitive Primitive, bool Face)> GeometryLayers(Primitive.Geometry geometry) {
        Option<Primitive.Geometry> face = Meshes ? geometry.InLayers(wires: false, faces: true) : None;
        bool combined = Meshes && face.IsNone;
        return face.Map(static shape => (Primitive: (Primitive)shape, Face: true)).ToSeq()
            + (Wires ? geometry.InLayers(wires: true, faces: combined) : None)
                .Map(wire => (Primitive: (Primitive)(combined ? wire : wire with { Fill = None, Texture = None, Material = None, Pattern = None }), Face: false)).ToSeq();
    }

    private static bool IsPoint(Primitive primitive)
        => primitive is Primitive.Grip or Primitive.Path { Through: [_] } or Primitive.Samples { Values: [_] }
            or Primitive.Geometry { Value: Rhino.Geometry.Point or Rhino.Geometry.PointCloud };

    private static Option<CurveKind> EdgeKind(Primitive primitive) => primitive switch {
        Primitive.Geometry { Value: BrepEdge edge } => edge.Valence switch {
            EdgeAdjacency.Naked => Trimmed(edge) ? CurveKind.NakedTrim : CurveKind.NakedEdge,
            EdgeAdjacency.Interior => Trimmed(edge) ? CurveKind.InnerTrim : CurveKind.InnerEdge,
            _ => CurveKind.NonManifold,
        },
        Primitive.Shape { Form: WidgetShape.Box or WidgetShape.Cylinder or WidgetShape.Ellipsoid } => CurveKind.InnerEdge,
        Primitive.Path { Through.Count: > 1 } or Primitive.Samples { Values.Count: > 1 } or Primitive.Sector or Primitive.Shape
            or Primitive.Geometry { Value: not (Rhino.Geometry.Point or Rhino.Geometry.PointCloud) } => CurveKind.Curve,
        CameraPicture or Primitive.Geometry or Primitive.Built or Primitive.Path or Primitive.Samples or Primitive.Ruler or Primitive.Label
            or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip => None,
    };

    private static bool Trimmed(BrepEdge edge)
        => edge.TrimIndices().Any(index => edge.Brep.Trims[index].IsoStatus is not (IsoStatus.West or IsoStatus.East or IsoStatus.North or IsoStatus.South));

    private static Option<Color> Facet(Primitive primitive, HashMap<FaceKind, Color> faces) {
        Option<Color> flat = faces.Find(FaceKind.PlanarNatural);
        Option<Color> curved = faces.Find(FaceKind.CurvedNatural);
        return primitive switch {
            Primitive.Geometry { Value: Mesh mesh, Pattern: var pattern } => pattern.Match(
                Some: static value => Some(value.Diffuse.ToEto()),
                None: () => flat != curved && Plane.FitPlaneToPoints(mesh.Vertices.ToPoint3dArray(), out _, out double deviation) is not PlaneFitResult.Failure
                    && deviation <= 0.001d ? flat : curved),
            Primitive.Geometry { Value: Brep { Faces.Count: 1 } brep } => faces.Find(SurfaceKind(brep.Faces[0])),
            Primitive.Geometry { Value: Surface surface } => faces.Find(SurfaceKind(surface)),
            Primitive.Geometry or Primitive.Shape { Form: WidgetShape.Ellipsoid or WidgetShape.Cylinder } => curved,
            CameraPicture or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Samples or Primitive.Ruler or Primitive.Shape
                or Primitive.Label or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip => flat,
        };
    }

    private static FaceKind SurfaceKind(Surface surface) => (surface.IsPlanar(), surface is BrepFace { IsSurface: false }) switch {
        (true, true) => FaceKind.PlanarTrimmed,
        (true, false) => FaceKind.PlanarNatural,
        (false, true) => FaceKind.CurvedTrimmed,
        (false, false) => FaceKind.CurvedNatural,
    };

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
                          from detached in when(prior.Count is 1 && prior.ContainsKey(token), IO.lift(() => RhinoApp.Idle -= Observed) >> _seen.Exchange(static _ => None).Map(unit)).As()
                          select unit).OnMainThread).Map(unit);

        private void Observed(object? sender, EventArgs args)
            => ignore(Session.Run(
                from current in IO.lift(() => Some((Guises: display.Guises ?? Defaults.UserDefault, Rules: display.CurrentRuleSet,
                    display.Enabled, display.OnlySelected, Wires: display.DrawWires, Meshes: display.DrawMeshes)))
                from prior in _seen.Exchange(_ => current)
                from notified in when(prior != current, IO.lift(() => toSeq(_listeners.Value.Values).Iter(listener => listener(unit)))).As()
                select unit, nameof(WidgetPreview)));
    }
}

internal sealed record WidgetMarks(bool Hidden, HashMap<CurveKind, WidgetStyle> Wires, HashMap<FaceKind, Color> Faces, WidgetStyle Point);
