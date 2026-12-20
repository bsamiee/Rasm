using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing.Values;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderOwnerId(RenderWindow.StandardChannels Channel, ushort Id, Seq<Guid> Owners) {
    internal static IO<HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>> Capture(Option<RhinoDoc> document, Seq<GuideRole> guides) {
        Seq<RenderWindow.StandardChannels> channels = guides.Filter(static role => role == GuideRole.ObjectId || role == GuideRole.MaterialId).Map(static role => role.Channel.Channel).Strict();
        return document.Filter(_ => !channels.IsEmpty).Match(Some: doc => IO.lift(() => {
            Seq<RhinoObject> objects = FrameLayers.Objects(doc);
            return toHashMap(channels.Bind(channel => FrameLayers.Owners(doc, objects, channel).Map(owner => (Key: (channel, owner.Id), Owner: owner.Owner.Id)))
                .GroupBy(static row => row.Key, static row => row.Owner)
                .Select(static matches => (matches.Key, toSeq(matches.Distinct()).Strict())));
        }).OnMainThread, None: static () => IO.pure(HashMap<(RenderWindow.StandardChannels, ushort), Seq<Guid>>()));
    }
}

public sealed record FrameSample(Unicolour Color, float Stops, Option<UnitsNet.Length> Distance, Option<Guid> Object, Option<Guid> Material) {
    public Seq<Guid> ObjectCandidates { get; init; }
    public Seq<Guid> MaterialCandidates { get; init; }
    public bool SharedObjectId => ObjectCandidates.Count > 1;
    public bool SharedMaterialId => MaterialCandidates.Count > 1;

    public Option<Vector3> SceneRgb {
        get {
            (double r, double g, double b) = Color.RgbLinear.Tuple;
            Vector3 rgb = new((float)r, (float)g, (float)b);
            return Conversions.Present(Color.Alpha.A > 0d && float.IsFinite(rgb.X) && float.IsFinite(rgb.Y) && float.IsFinite(rgb.Z), rgb);
        }
    }

    // --- [SAMPLES]

    internal static FrameSample Read(FrameSource source, System.Drawing.Point pixel, Gamut working, Option<UnitsNet.Length> distance) {
        Vector4 light = source.Light.View.Span[pixel.Y, pixel.X];
        Vector3 color = light.W > 0f && source.Light.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated
            ? light.AsVector3() / light.W : light.AsVector3();
        float luminance = Vector3.Dot(working.Luminance, color);
        Seq<Guid> objects = Candidates(GuideRole.ObjectId);
        Seq<Guid> materials = Candidates(GuideRole.MaterialId);
        return new FrameSample(new Unicolour(working.Configuration, ColourSpace.RgbLinear, color.X, color.Y, color.Z, light.W),
            luminance > 0f ? float.Log2(luminance / Metering.MiddleGray) : float.NegativeInfinity,
            distance, objects.Count is 1 ? objects.Head : None, materials.Count is 1 ? materials.Head : None) {
            ObjectCandidates = objects, MaterialCandidates = materials,
        };

        Seq<Guid> Candidates(GuideRole role)
            => source.Planes.Find(role).Map(plane => plane.View.Span[pixel.Y, pixel.X].X)
                .Bind(id => id is >= 0f and <= ushort.MaxValue && float.IsInteger(id) ? source.Owners.Find((role.Channel.Channel, (ushort)id)) : None).IfNone([]);
    }

    // --- [PICKING]

    internal IO<FrameSample> Resolved(Option<RhinoDoc> document, CameraView camera, UnitPoint point)
        => document.Filter(_ => SharedObjectId || SharedMaterialId).Match(
            Some: doc => Viewports.With(doc, new ViewportTarget.Active(), row =>
                from tolerances in Tolerances.Read(doc, Some(Viewports.SpaceIn(Some(row.Viewport))))
                from info in use(() => new ViewportInfo(row.Viewport))
                from pose in IO.lift(CameraPose.Of(info))
                let view = camera.In(Viewports.Units(doc, Some(row.Viewport)))
                let size = row.Viewport.Size
                let client = from matched in Conversions.Present(view.Pose.Matches(pose, tolerances), view)
                             let at = row.Viewport.WorldToClient(matched.Sheet.PointAt((float)point.X, 1d - (float)point.Y))
                             where at.IsValid && at.X >= 0d && at.X < size.Width && at.Y >= 0d && at.Y < size.Height
                             select new System.Drawing.Point((int)at.X, (int)at.Y)
                from hits in client.Match(
                    Some: at => Picks.Find(doc, new PickRequest(new PickRegion.At(at)) {
                        PickMode = Some(Rhino.Input.Custom.PickMode.Shaded), SubObjectSelectionEnabled = Some(value: true),
                    }),
                    None: static () => IO.pure(Seq<PickCapture>()))
                let picked = hits.Filter(hit => ObjectCandidates.IsEmpty || ObjectCandidates.Contains(hit.ObjectId))
                    .AsEnumerable().MinBy(hit => hit.SelectionPoint.Map(location => location.DistanceTo(view.Pose.Frame.Origin)).IfNone(double.PositiveInfinity))
                select (from hit in Optional(picked)
                        from found in Optional(doc.Objects.FindId(hit.ObjectId))
                        select this with {
                            Object = Object || Conversions.Present(SharedObjectId, found.Id),
                            Material = Material || (hit.GeometryComponentIndex.Bind(index => Optional(found.GetRenderMaterial(index))).ToSeq() + FrameLayers.Materials(found))
                                .Map(static paint => paint.Id).Find(id => SharedMaterialId && MaterialCandidates.Contains(id)),
                        }).IfNone(this)).OnMainThread,
            None: () => IO.pure(this));
}
