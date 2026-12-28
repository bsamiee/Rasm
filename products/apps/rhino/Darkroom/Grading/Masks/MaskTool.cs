using System.Globalization;
using System.Numerics;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets.Styling;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaskTool {
    internal static Workspace Open(Workspace workspace, Effect effect) {
        Seq<(string Caption, CoverageSource Source)> sources = Sources(workspace);
        return workspace.Toggled(new PictureTool.Part(effect.Id,
            (sources.Find(offered => !effect.Where.Alike(offered.Source).IsEmpty) || sources.Head).Map(static offered => offered.Source).IfNone(CoverageSource.Light.Default)));
    }

    private static Seq<(string Caption, CoverageSource Source)> Sources(Workspace workspace)
        => workspace.Picture.Frame.ToSeq().Bind(static frame => Seq<(string Caption, CoverageSource Source)>(
                ("Part.Material", new CoverageSource.Materials()),
                ("Part.Object", new CoverageSource.Objects()),
                ("Pill.Light", CoverageSource.Light.Default),
                ("Pill.Distance", frame.DepthRange.Map(static range => (range.Near + range.Far) / 2d)
                    .Map(static middle => new CoverageSource.Distance(middle, middle)).IfNone(CoverageSource.Distance.Default)),
                ("Part.Hue", CoverageSource.Color.Default),
                ("Part.Gradient", CoverageControls.DefaultRamp))
            .Filter(offered => offered.Source.Needs.Guides.ForAll(guide => guide == PlaneRole.Depth ? frame.DepthRange.IsSome : frame.CanIdentify(guide))));

    // --- [LAYERS]

    private static Option<CoverageLayer> Held(Coverage where, PictureTool.Part tool) => where.Alike(tool.By).At(tool.Occurrence);

    private static Option<CoverageLayer> Placed(Option<CoverageLayer> held, PictureTool.Part tool)
        => held || (tool.By is CoverageSource.Materials or CoverageSource.Objects or CoverageSource.Color ? None : Some(new CoverageLayer(tool.By)));

    private static Fin<Workspace> Edited(Workspace workspace, PictureTool.Part tool, Func<Option<CoverageLayer>, Option<CoverageLayer>> change)
        => workspace.Edited(tool.Effect, held => held with { Where = held.Where.Edited(tool.By, change, tool.Occurrence) });

    private static Coverage Toggled(Coverage where, PictureTool.Part tool, Guid id)
        => where.Edited(tool.By, prior => {
            Seq<Guid> held = prior.Map(static layer => layer.Source.Needs.Owners).IfNone([]);
            Seq<Guid> owners = held.Exists(owner => owner == id) ? held.Filter(owner => owner != id).Strict() : held.Add(id);
            CoverageSource source = tool.By is CoverageSource.Materials ? new CoverageSource.Materials(owners) : new CoverageSource.Objects(owners);
            return owners.IsEmpty ? None : Some(prior.Map(layer => layer with { Source = source }).IfNone(source));
        }, tool.Occurrence);

    private static Option<Coverage> Colored(Coverage where, PictureTool.Part tool, Vector3 rgb)
        => Held(where, tool).Bind(static layer => layer.Source is CoverageSource.Color color ? Some(color) : None).Match(
                Some: color => color.Range.Around(rgb).Map(range => color with { Range = range }),
                None: () => CoverageSource.Color.Hue(rgb, width: 1f / 8f, feather: 1f / 24f)).ToOption()
            .Map(color => where.Edited(tool.By, prior => prior.IfNone(color) with { Source = color with { FromSource = true } }, tool.Occurrence));

    // --- [PICTURE]

    internal static PictureKind Shown(Workspace workspace, EffectChain stack, PictureTool.Part tool, Coverage where)
        => !where.Layers.IsEmpty && workspace.Picture.Frame.ForAll(frame => where.Needs.Guides.ForAll(guide => frame.Source.Roles.Exists(held => held == guide)))
            ? new PictureKind.Isolated(stack, where, DimOutside: tool.By is not CoverageSource.Distance, CoverageControls.Outline) { Effect = Some(tool.Effect) }
            : new PictureKind.Graded(stack);

    internal static (Widget Handles, Option<PictureKind> Picture) Drawn(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        CultureInfo culture = format.Culture;
        Key key = new Key.Ordinal((uint)tool.Occurrence).Under(new Key.Named(tool.By.GetType().Name)).Under(new Key.Named(nameof(PictureTool.Part))).Under(Item.KeyOf(tool.Effect));
        return tool.By switch {
            CoverageSource.Materials or CoverageSource.Objects => Picked(Wording.Write(culture, "Part.Title", ("effect", effect.Kind.Name)),
                (where, sample) => Owner(sample).Id.Map(id => Toggled(where, tool, id)), sample => Owner(sample) switch {
                    var (id, other, shared) => id.Map(owner => Caption(owner, other.Map(workspace.Value.OwnerName).ToSeq() + sample.Distance.Map(at => workspace.Units.Format(at)).ToSeq()))
                        || (shared ? Some((Action: Wording.Write(culture, "Part.SharedId"), Detail: Option<string>.None)) : None),
                }),
            CoverageSource.Color => Picked(Wording.Write(culture, "Part.SampleHue"),
                (where, sample) => sample.SceneRgb.Filter(HueRange.HasHue).Bind(rgb => Colored(where, tool, rgb)),
                sample => (Wording.Write(culture, sample.SceneRgb.Exists(HueRange.HasHue) ? "Part.SampleHue" : "Part.NoHue"), Option<string>.None)),
            CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Soil or CoverageSource.Image or CoverageSource.Light
                or CoverageSource.Peaks or CoverageSource.Dust or CoverageSource.Sky or CoverageSource.Distance or CoverageSource.Elevation or CoverageSource.Facing
                or CoverageSource.Subject or CoverageSource.Regions => (workspace.Under(key, state => state.Stack.Find(tool.Effect).Bind(held => Placed(Held(held.Where, tool), tool)), (state, next) => Edited(state, tool, _ => next))
                .Map(layer => CoverageControls.In(culture).Drawn(layer, frame,
                    (at, _) => layer.Value.Source is CoverageSource.Distance ? Wording.Write(culture, layer.Value.Inverted ? "Part.WithinDistance" : "Part.BeyondDistance", ("distance", at)) : at,
                    (at, first) => new WidgetPart(new Primitive.Label(format.Write(Scale.Percent.Notation, (float)layer.Value.At(first ? Fraction.MinValue : Fraction.MaxValue)),
                        frame.Camera.Sheet.PointAt(at)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label })).IfNone(Widget.Empty), None),
        };

        (Option<Guid> Id, Option<Guid> Other, bool Shared) Owner(FrameSample sample)
            => tool.By is CoverageSource.Materials ? (sample.Material, sample.Object, sample.SharedMaterialId) : (sample.Object, sample.Material, sample.SharedObjectId);

        (string Action, Option<string> Detail) Caption(Guid id, Seq<string> beside) {
            Option<CoverageLayer> held = Held(effect.Where, tool);
            return (Wording.Write(culture, (held.Exists(layer => layer.Source.Needs.Owners.Exists(owner => owner == id)), held.Exists(static layer => layer.Inverted)) switch {
                (false, false) => "Part.AddOwner",
                (true, false) => "Part.RemoveOwner",
                (false, true) => "Part.ExcludeOwner",
                (true, true) => "Part.IncludeOwner",
            }, ("name", workspace.Value.OwnerName(id))), Conversions.Present(!beside.IsEmpty, format.Listed(beside)));
        }

        (Widget Handles, Option<PictureKind> Picture) Picked(string name, Func<Coverage, FrameSample, Option<Coverage>> change, Func<FrameSample, Option<(string Action, Option<string> Detail)>> caption)
            => (ViewportHandles.PickSurface(workspace, frame, key, name,
                    (state, at) => frame.At(at).Map(sample => state.Edited(effect.Id, held => held with { Where = change(held.Where, sample).IfNone(held.Where) })).IfNone(state),
                    at => frame.At(at).Bind(caption)),
                from session in workspace.Session
                from at in session.Spot.Bind(workspace.Value.Picture.Projected)
                from sample in frame.At(at)
                from after in change(effect.Where, sample)
                select Shown(workspace.Value, workspace.Value.EffectiveStack, tool, after));
    }

    // --- [ROWS]

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Part tool, Effect effect) {
        CultureInfo culture = RhinoQuantities.Of(workspace.Document).Culture;
        Coverage where = effect.Where;
        Seq<(string Caption, CoverageSource Source)> sources = Sources(workspace);
        Option<string> caption = sources.Find(offered => offered.Source.Alike(tool.By)).Map(offered => Wording.Write(culture, offered.Caption));
        Seq<CoverageLayer> alike = where.Alike(tool.By);
        Option<CoverageLayer> held = Held(where, tool);
        Option<CoverageLayer> placed = caption.IsSome ? Placed(held, tool) : held;
        return [
            Overlays.Said(tool.By is CoverageSource.Distance && !alike.IsEmpty ? effect.Kind.Name : Wording.Write(culture, "Part.Title", ("effect", effect.Kind.Name)), where.Layers switch {
                [] => Wording.Write(culture, tool.By is CoverageSource.Color ? "Part.SampleHue" : "Part.Prompt"),
                [{ Inverted: false, Source: CoverageSource.Materials { Ids.Count: > 2 and var count } }] => Wording.Write(culture, "Part.Materials", ("count", count)),
                [{ Inverted: false, Source: CoverageSource.Objects { Ids.Count: > 2 and var count } }] => Wording.Write(culture, "Part.Objects", ("count", count)),
                _ => Title(workspace, where),
            }),
            .. sources.Map(offered => offered.Source.Alike(tool.By) ? Selecting(Wording.Write(culture, offered.Caption), tool, chosen: true)
                : Selecting(Wording.Write(culture, offered.Caption), tool with { By = offered.Source, Occurrence = 0 }, chosen: false)),
            .. alike.Count > 1 ? alike.Map((layer, at) => Selecting($"{culture.Figure(at + 1)} · {Title(workspace, new Coverage(layer), brief: true)}",
                tool with { Occurrence = at }, chosen: at == tool.Occurrence)) : [],
            .. held.Bind(static layer => layer.Source is CoverageSource.Materials { Ids: { IsEmpty: false } ids } ? Some(ids) : None).Map(ids =>
                Row.Run<Workspace>(Wording.Write(culture, "Part.InspectMaterials"), state => PanelInterface.InspectMaterials(state.Document, ids, culture))).ToSeq(),
            .. held.Bind(_ => caption).Map(name => Selecting(Wording.Write(culture, "Part.AddOwner", ("name", name)), tool with { Occurrence = alike.Count }, chosen: false)).ToSeq(),
            .. placed.Bind(static layer => layer.Source is CoverageSource.Light light ? Some(light) : None).Map(light =>
                Changing("Part.LightBand", static layer => layer.Source is CoverageSource.Light lit ? layer with { Source = lit with { Levels = Banded(lit.Levels) } } : layer)
                    .Chosen(float.IsFinite(light.Levels.Low) && float.IsFinite(light.Levels.High))).ToSeq(),
            .. placed.Map(layer => Changing("Part.Invert", static changed => changed with { Inverted = !changed.Inverted }).Chosen(layer.Inverted)).ToSeq(),
            .. held.Filter(_ => tool.Occurrence > 0 || !where.Layers[0].Source.Alike(tool.By)).Map(_ =>
                Row.Choose<Workspace, MaskOperation>(Wording.Write(culture, "Part.Combine"), static _ => toSeq(MaskOperation.Items),
                    (state, operation) => Edited(state, tool, prior => prior.Map(layer => layer with { Operation = operation }))) with {
                    Face = (_, operation) => new Item<MaskOperation>(Wording.Write(culture, operation.Map(add: "Part.Union", subtract: "Part.Subtract", multiply: "Part.Intersect"))),
                }).ToSeq(),
            .. held.Map(_ => Row.Change<Workspace>(Wording.Write(culture, "Part.ClearSource"), state => Edited(state, tool, static _ => None))).ToSeq(),
            Row.Change<Workspace>(Wording.Write(culture, "Part.Whole"), state =>
                state.Edited(effect.Id, static current => current with { Where = Coverage.Whole }).Map(static next => next.Tooled(None))),
            Overlays.Done(culture),
        ];

        Row<Workspace> Selecting(string name, PictureTool.Part next, bool chosen)
            => Row.Change<Workspace>(name, state => state.Tooled(Some<PictureTool>(next))).Chosen(chosen);

        Command<Workspace>.Change Changing(string key, Func<CoverageLayer, CoverageLayer> change)
            => Row.Change<Workspace>(Wording.Write(culture, key), state => Edited(state, tool, prior => Placed(prior, tool).Map(change)));
    }

    private static LevelRange Banded(LevelRange range)
        => (float.IsFinite(range.Low), float.IsFinite(range.High)) switch {
            (true, true) => range with { High = float.PositiveInfinity },
            (false, true) => range with { Low = Metering.Light(CoverageHandles.StopsAt(CoverageControls.LightStops, range.High, by: -2d)) },
            (true, false) => range with { High = Metering.Light(CoverageHandles.StopsAt(CoverageControls.LightStops, range.Low, by: 2d)) },
            (false, false) => new LevelRange(Metering.Light(-2d), Metering.Light(2d)),
        };

    internal static string Title(Workspace workspace, Coverage coverage, bool brief = false)
        => Wording.Where(coverage, id => Some(workspace.OwnerName(id)), RhinoQuantities.Of(workspace.Document), brief);
}
