using System.Globalization;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.UI;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaskTool {
    internal static WorkspaceView Open(Workspace workspace, Effect effect)
        => Overlays.OpenTool(workspace, new PictureTool.Part(effect.Id, toSeq(PartBy.Items)
            .Filter(mode => Available(workspace, mode))
            .Find(mode => effect.Where.Layers.Exists(layer => mode.Matches(layer.Source)))
            .IfNone(() => toSeq(PartBy.Items).Find(mode => Available(workspace, mode)).IfNone(PartBy.Light))));

    internal static bool Available(Workspace workspace, PartBy mode) => workspace.Picture.Frame.Exists(mode.Available);

    // --- [COVERAGE]

    private static Seq<(CoverageLayer Layer, int Index)> Matches(Coverage coverage, PartBy mode)
        => coverage.Layers.Map((layer, index) => (Layer: layer, Index: index)).Filter(held => mode.Matches(held.Layer.Source));

    private static Option<(CoverageLayer Layer, int Index)> Occurrence(Coverage coverage, PictureTool.Part tool)
        => Matches(coverage, tool.By).At(tool.Occurrence);

    private static Coverage Edited(Coverage coverage, PictureTool.Part tool, Func<Option<CoverageLayer>, Option<CoverageLayer>> change)
        => coverage.Edited(layer => tool.By.Matches(layer.Source), change, tool.Occurrence);

    private static Seq<Guid> OwnerIds(CoverageSource source)
        => source switch {
            CoverageSource.Materials materials => materials.Ids,
            CoverageSource.Objects objects => objects.Ids,
            CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light
                or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Sky or CoverageSource.Distance or CoverageSource.Elevation or CoverageSource.Facing
                or CoverageSource.Subject => [],
        };

    private static Option<CoverageLayer> Layer(Workspace workspace, Coverage where, PictureTool.Part tool)
        => Occurrence(where, tool).Map(static held => held.Layer) || tool.By.Map<Option<CoverageSource>>(
            material: None, @object: None, hue: None, light: CoverageSource.Light.Default, gradient: CoverageControls.DefaultRamp,
            distance: workspace.Picture.Frame.Bind(static frame => frame.DepthRange).Map(static range => (range.Near + range.Far) / 2d)
                .Map<CoverageSource>(static middle => new CoverageSource.Distance(middle, middle)))
            .Map(static source => new CoverageLayer(source));

    private static Fin<Workspace> Relayered(Workspace workspace, PictureTool.Part tool, Func<CoverageLayer, CoverageLayer> change)
        => workspace.Edited(tool.Effect, held => held with {
            Where = Layer(workspace, held.Where, tool).Fold(held.Where, (where, layer) => Edited(where, tool, _ => Some(change(layer)))),
        });

    // --- [HANDLES]

    internal static (Widget Handles, Option<PictureKind> Picture) Drawn(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        Rectangle3d sheet = frame.Camera.Sheet;
        return !Available(workspace.Value, tool.By) ? Shown(static _ => Widget.Empty) : tool.By.Switch(
            material: () => Picking(workspace, frame, tool, effect),
            @object: () => Picking(workspace, frame, tool, effect),
            hue: () => Coloring(workspace, frame, tool, effect),
            light: () => Shown(layer => CoverageControls.Lights(layer, sheet, (Wording.Write(format.Culture, "Pill.Light"), Wording.Write(format.Culture, "Pill.Light")))),
            distance: () => Shown(layer => CoverageControls.Distances(layer, frame, (at, _) => Wording.Write(format.Culture,
                layer.Value.Inverted ? "Part.WithinDistance" : "Part.BeyondDistance", ("distance", Distance(workspace.Value, at))), joined: true), dim: false),
            gradient: () => Shown(layer => CoverageControls.Gradient(layer, sheet, Wording.Write(format.Culture, "Part.Gradient"),
                (float)layer.Value.At(Fraction.MinValue) > (float)layer.Value.At(Fraction.MaxValue),
                place => Covered(place.From, layer.Value.At(Fraction.MinValue)) + Covered(place.To, layer.Value.At(Fraction.MaxValue)))));

        (Widget, Option<PictureKind>) Shown(Func<WidgetState<CoverageLayer>, Widget> handles, bool dim = true)
            => (workspace.Under(PartKey(tool), state => state.Stack.Find(tool.Effect).Bind(held => Layer(state, held.Where, tool)),
                    (state, next) => Relayered(state, tool, _ => next)).Map(handles).IfNone(Widget.Empty),
                Preview(workspace.Value, frame, effect.Id, effect.Where, dim));

        Widget Covered(UnitPoint at, Fraction share)
            => new WidgetPart(new Primitive.Label(format.Write(Scale.Percent.Notation, (float)share), sheet.PointAt(at)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
    }

    private static (Widget Handles, Option<PictureKind> Picture) Picking(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        PartBy mode = tool.By;
        Workspace state = workspace.Value;
        CultureInfo culture = RhinoQuantities.Of(workspace.Document).Culture;
        string edit = Wording.Write(culture, "Part.Title", ("effect", effect.Kind.Name));
        return Sampled(workspace, frame, effect, tool, edit,
            (current, sample) => Id(mode, sample).Map(_ => Toggled(current, tool, sample)),
            (sample, _) => sample.Bind(reading => Id(mode, reading).Match(
                Some: id => Some(Caption(id, reading)),
                None: () => (mode == PartBy.Material ? reading.SharedMaterialId : reading.SharedObjectId)
                    ? Some((Wording.Write(culture, "Part.SharedId"), "")) : None)));

        (string Action, string Detail) Caption(Guid id, FrameSample sample) {
            Option<CoverageLayer> layer = Occurrence(effect.Where, tool).Map(static held => held.Layer);
            bool selected = layer.Exists(held => OwnerIds(held.Source).Exists(owner => owner == id));
            bool inverted = layer.Exists(static held => held.Inverted);
            string action = Wording.Write(culture, (selected, inverted) switch {
                (false, false) => "Part.AddOwner",
                (true, false) => "Part.RemoveOwner",
                (false, true) => "Part.ExcludeOwner",
                (true, true) => "Part.IncludeOwner",
            }, ("name", state.OwnerName(id)));
            Option<Guid> other = mode == PartBy.Material ? sample.Object : sample.Material;
            return (action, string.Join(culture.TextInfo.ListSeparator + " ",
                other.Map(state.OwnerName).ToSeq() + sample.Distance.Map(length => Distance(state, length)).ToSeq()));
        }
    }

    private static Option<Guid> Id(PartBy mode, FrameSample sample)
        => mode.Map(material: sample.Material, @object: sample.Object, light: None, distance: None, hue: None, gradient: None);

    private static Coverage Toggled(Coverage current, PictureTool.Part tool, FrameSample sample)
        => Id(tool.By, sample).Fold(current, (held, id) => Edited(held, tool, prior => prior.Match(
            Some: layer => {
                Seq<Guid> ids = OwnerIds(layer.Source);
                Seq<Guid> changed = ids.Exists(owner => owner == id) ? ids.Filter(owner => owner != id).Strict() : ids.Add(id);
                return Some(changed).Filter(static owners => !owners.IsEmpty).Map(owners => layer with { Source = OwnerSource(tool.By, owners) });
            },
            None: () => Some(new CoverageLayer(OwnerSource(tool.By, [id]))))));

    private static CoverageSource OwnerSource(PartBy mode, Seq<Guid> ids)
        => mode == PartBy.Material ? new CoverageSource.Materials(ids) : new CoverageSource.Objects(ids);

    private static (Widget Handles, Option<PictureKind> Picture) Coloring(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        CultureInfo culture = RhinoQuantities.Of(workspace.Document).Culture;
        string action = Wording.Write(culture, "Part.SampleHue");
        return Sampled(workspace, frame, effect, tool, action,
            (current, sample) => sample.SceneRgb.Filter(HueRange.HasHue).Bind(rgb => WithHue(current, tool, rgb)),
            (_, changed) => Some((changed ? action : Wording.Write(culture, "Part.NoHue"), "")));
    }

    private static Option<Coverage> WithHue(Coverage coverage, PictureTool.Part tool, System.Numerics.Vector3 rgb)
        => Occurrence(coverage, tool).Map(static held => held.Layer)
            .Bind(static layer => layer.Source is CoverageSource.Color color ? Some(color.Range) : None).Match(
                Some: range => range.Around(rgb).Map(static next => new CoverageSource.Color(next)),
                None: () => CoverageSource.Color.Hue(rgb, width: 1f / 8f, feather: 1f / 24f)).ToOption()
            .Map(color => Edited(coverage, tool, prior =>
                Some(prior.IfNone(() => new CoverageLayer(color)) with { Source = color with { FromSource = true } })));

    private static (Widget Handles, Option<PictureKind> Picture) Sampled(WidgetState<Workspace> workspace, GradedFrame frame, Effect effect, PictureTool.Part tool,
        string action, Func<Coverage, FrameSample, Option<Coverage>> change, Func<Option<FrameSample>, bool, Option<(string Title, string Detail)>> caption) {
        Widget press = ViewportHandles.PickSurface(workspace, frame, PartKey(tool), action, (state, at) =>
            frame.At(at).Fold<Fin<Workspace>>(state, (current, sample) =>
                state.Edited(effect.Id, held => held with { Where = change(held.Where, sample).IfNone(held.Where) })));
        return (from session in workspace.Session
                from at in session.Spot.Bind(workspace.Value.Picture.Projected)
                let sample = frame.At(at)
                let after = sample.Bind(held => change(effect.Where, held))
                let captioned = caption(sample, after.IsSome).Map(words => PickCaption(words.Title, words.Detail, frame.Camera.Sheet.PointAt(at)))
                select (press + captioned.IfNone(Widget.Empty), Preview(workspace.Value, frame, effect.Id, after.IfNone(effect.Where))))
            .IfNone((press, Preview(workspace.Value, frame, effect.Id, effect.Where)));
    }

    internal static Widget PickCaption(string action, string detail, Point3d at) {
        Readout heading = ((Readout)action).Weighted(Rhino.DocObjects.Font.FontWeight.Semibold);
        Readout plate = detail.Length is 0 ? heading : heading + (Readout)$"\n{detail}";
        return new WidgetPart(new Primitive.Grip(at) { Marker = Some(GripUserInterfaceObjectShape.Circle) }) { Role = WidgetRole.Handle }
            + new WidgetPart(new Primitive.Label(plate, at) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
    }

    private static Option<PictureKind> Preview(Workspace workspace, GradedFrame frame, Guid effect, Coverage coverage, bool dim = true)
        => Some<PictureKind>(coverage switch {
            { Layers.IsEmpty: true } => new PictureKind.Graded(workspace.EffectiveStack),
            var supported when supported.Needs.Guides.ForAll(guide => frame.Source.Roles.Exists(held => held == guide))
                => new PictureKind.Isolated(workspace.EffectiveStack, supported, DimOutside: dim, CoverageControls.Outline) { Effect = Some(effect) },
            _ => new PictureKind.Graded(workspace.EffectiveStack),
        });

    private static Key PartKey(PictureTool.Part tool) => new Key.Ordinal((uint)tool.Occurrence).Under(new Key.Named(tool.By.Caption))
        .Under(new Key.Named(nameof(PictureTool.Part))).Under(PanelInterface.KeyOf(tool.Effect));

    // --- [ROWS]

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Part tool, Effect effect) {
        Coverage mask = effect.Where;
        CultureInfo culture = RhinoQuantities.Of(workspace.Document).Culture;
        IO<Unit> Select(Workspace state, PartBy mode, int occurrence)
            => Workspace.Write(state.Document, view => view.Held<PictureTool.Part>().Exists(active => active.Effect == tool.Effect)
                ? view with { Preview = None, Tool = Some<PictureTool>(tool with { By = mode, Occurrence = occurrence }) } : view);
        Seq<Row<Workspace>> modes = toSeq(PartBy.Items).Filter(mode => Available(workspace, mode))
            .Map(Row<Workspace> (mode) => Row.Run<Workspace>(Wording.Write(culture, mode.Caption), state => Select(state, mode, mode == tool.By ? tool.Occurrence : 0)) with {
                Emphasis = mode == tool.By ? Emphasis.Primary : Emphasis.Standard,
            });
        Seq<(CoverageLayer Layer, int Index)> matching = Matches(mask, tool.By).Strict();
        Seq<Row<Workspace>> sources = matching.Count > 1 ? matching.Map<Row<Workspace>>((held, at) =>
            Row.Run<Workspace>(string.Join(" · ", (at + 1).ToString(culture), Title(workspace, new Coverage(held.Layer), brief: true)),
                state => Select(state, tool.By, at)) with { Emphasis = at == tool.Occurrence ? Emphasis.Primary : Emphasis.Standard }) : [];
        Option<CoverageLayer> present = Occurrence(mask, tool).Map(static held => held.Layer);
        Row<Workspace> Changed(string key, bool chosen, Func<CoverageLayer, CoverageLayer> change)
            => Row.Change<Workspace>(Wording.Write(culture, key), state => Relayered(state, tool, change)) with { Emphasis = chosen ? Emphasis.Primary : Emphasis.Standard };
        Seq<Row<Workspace>> changes = Layer(workspace, mask, tool).Filter(_ => Available(workspace, tool.By)).ToSeq().Bind(picked => Seq(
            picked.Source is CoverageSource.Light light ? Some(Changed("Part.LightBand", IsBand(light.Levels), static layer => layer.Source is CoverageSource.Light held
                ? layer with { Source = held with { Levels = Band(held.Levels) } } : layer)) : None,
            Some(Changed("Part.Invert", picked.Inverted, static layer => layer with { Inverted = !layer.Inverted }))).Somes());
        return [
            CoverageControls.Title(nameof(PictureTool.Part), tool.By == PartBy.Distance && mask.Layers.Exists(static layer => layer.Source is CoverageSource.Distance)
                    ? effect.Kind.Name : Wording.Write(culture, "Part.Title", ("effect", effect.Kind.Name)),
                Some(mask.Layers switch {
                    [] => Wording.Write(culture, tool.By == PartBy.Hue ? "Part.SampleHue" : "Part.Prompt"),
                    [{ Inverted: false, Source: CoverageSource.Materials { Ids.Count: > 2 and var count } }]
                        => Wording.Write(culture, "Part.Materials", ("count", count)),
                    [{ Inverted: false, Source: CoverageSource.Objects { Ids.Count: > 2 and var count } }]
                        => Wording.Write(culture, "Part.Objects", ("count", count)),
                    _ => Title(workspace, mask),
                })),
            .. modes,
            .. sources,
            .. present.Bind(static layer => layer.Source is CoverageSource.Materials { Ids.IsEmpty: false } materials ? Some(materials.Ids) : None)
                .Map<Row<Workspace>>(ids => Row.Run<Workspace>(Wording.Write(culture, "Part.InspectMaterials"), state =>
                    PanelInterface.InspectMaterials(state.Document, ids, culture))).ToSeq(),
            .. !matching.IsEmpty && tool.Occurrence < matching.Count ? Seq<Row<Workspace>>(
                Row.Run<Workspace>(Wording.Write(culture, "Part.AddOwner", ("name", Wording.Write(culture, tool.By.Caption))),
                    state => Select(state, tool.By, state.Stack.Find(effect.Id).Map(current => Matches(current.Where, tool.By).Count).IfNone(matching.Count)))) : [],
            .. changes,
            .. Occurrence(mask, tool).Filter(static held => held.Index > 0).Map<Row<Workspace>>(_ =>
                Row.Choose<Workspace, MaskOperation>(Wording.Write(culture, "Part.Combine"), static _ => toSeq(MaskOperation.Items),
                    (state, operation) => Relayered(state, tool, layer => layer with { Operation = operation })) with {
                    Face = (_, operation) => new Item<MaskOperation>(operation.Map(add: Wording.Write(culture, "Part.Union"),
                        subtract: Wording.Write(culture, "Part.Subtract"), multiply: Wording.Write(culture, "Part.Intersect"))),
                }).ToSeq(),
            .. present.Map<Row<Workspace>>(_ => Row.Change<Workspace>(Wording.Write(culture, "Part.ClearSource"),
                state => state.Edited(effect.Id, current => current with {
                    Where = Edited(current.Where, tool, static _ => None),
                }))).ToSeq(),
            Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Part.Whole"), state => CoverageControls.Leaving(state,
                effect.Id, static current => current with { Where = Coverage.Whole })),
            CoverageControls.Done,
        ];
    }

    private static bool IsBand(LevelRange range) => float.IsFinite(range.Low) && float.IsFinite(range.High);

    private static LevelRange Band(LevelRange range)
        => (float.IsFinite(range.Low), float.IsFinite(range.High)) switch {
            (true, true) => new LevelRange(range.Low, float.PositiveInfinity),
            (false, true) => new LevelRange(Metering.Light(double.Max(CoverageControls.LightStops.Low.At, CoverageControls.StopsAt(range.High) - 2d)), range.High),
            (true, false) => new LevelRange(range.Low, Metering.Light(double.Min(CoverageControls.LightStops.High.At, CoverageControls.StopsAt(range.Low) + 2d))),
            (false, false) => new LevelRange(Metering.Light(-2d), Metering.Light(2d)),
        };

    // --- [TEXT]

    internal static string Title(Workspace workspace, Coverage coverage, bool brief = false)
        => Wording.Where(coverage, id => Some(workspace.OwnerName(id)), RhinoQuantities.Of(workspace.Document), brief);

    internal static string Distance(Workspace workspace, UnitsNet.Length at) => RhinoQuantities.Of(workspace.Document).Write(CoverageControls.DistanceScale.Notation, at.Meters.ToDouble());
}
