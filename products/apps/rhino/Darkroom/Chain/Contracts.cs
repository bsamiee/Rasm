using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal.Encoding;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Render.Settings;
using Rhino;
using Rhino.Render;

namespace Darkroom.Chain;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IPixelStage<TSelf> where TSelf : IPixelStage<TSelf> {
    public static abstract TSelf Default { get; }

    public static abstract Fin<Option<PixelPass>> Pass(TSelf state, PixelPass input, PassContext context);

    public static virtual Seq<(string Name, Func<TSelf, TSelf> Look)> Looks => [];

    public static virtual Seq<GuideRole> Guides(TSelf state) => [];

    public static virtual PassContext Continued(TSelf state, float mix, PassContext context) => context;
}

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct UnitNormals;

internal sealed record SceneLights(Option<Vector3> Sun, HashMap<Guid, Vector3> Points, HashMap<Guid, Vector3> Directions);

internal sealed record PassContext(
    PixelExtent Extent, Gamut Working, DisplayDevice Display, Option<OutputDepth> Depth, Transfer Signal, double Exposure,
    Option<Camera> Camera, HashMap<GuideRole, PixelPass> Planes, Option<Duration> Time, Option<SceneLights> Lights, GaussLegendreRule Integration) {
    public bool Rendering { get; init; }
    public bool Formed => Signal is not Transfer.Linear;

    public Option<PixelPass> Guide(GuideRole role) => Planes.Find(role);
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class DarkroomReason : IFaultReason {
    public static readonly DarkroomReason Unlisted = new("not a listed effect kind");
    public static readonly DarkroomReason Lights = new("no scene lights");
    public static readonly DarkroomReason Empty = new("no entry");
    public static readonly DarkroomReason Unviewed = new("no such view in the document");
    public static readonly DarkroomReason Overscan = new("overscan needs the active viewport");
    public static readonly DarkroomReason Unrenderable = new("cannot render");
    public static readonly DarkroomReason Space = new("exceeds the free space");
    public static readonly DarkroomReason Reserve = new("under the free-space reserve");
    public static readonly DarkroomReason Unreadable = new("cannot be read");
    public static readonly DarkroomReason Missing = new("not found");
    public static readonly DarkroomReason Off = new("turned off");
    public static readonly DarkroomReason Running = new("already running");
    public static readonly DarkroomReason Edited = new("unsaved edits");
    public static readonly DarkroomReason Unattended = new("stops unattended renders");
    public static readonly DarkroomReason Stale = new("out of date");
    public static readonly DarkroomReason Cyclic = new("links each other");
    public static readonly DarkroomReason Units = new("mixed unit systems");
    public static readonly DarkroomReason Cpu = new("runs on CPU");
    public static readonly DarkroomReason Uncopied = new("outside the document copy");
    public static readonly DarkroomReason Invalid = new("fails validation");
    public static readonly DarkroomReason Beyond = new("past the entry's frames");
    public static readonly DarkroomReason Refused = new("refused by its server");
    public static readonly DarkroomReason Failed = new("did not succeed");
    public static readonly DarkroomReason Unsaved = new("ended without a saved rendering");

    public string Message { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GuideRoles {

    // --- [PLANES]

    extension(GuideRole role) {
        public RenderWindow.StandardChannels Channel =>
            role.Map(
                depth: RenderWindow.StandardChannels.DistanceFromCamera,
                normal: RenderWindow.StandardChannels.NormalXYZ,
                albedo: RenderWindow.StandardChannels.AlbedoRGB,
                objectId: RenderWindow.StandardChannels.ObjectIds,
                materialId: RenderWindow.StandardChannels.MaterialIds);

        public PixelPass Measured(PixelPass plane, PixelExtent extent, Option<float> meters) =>
            role.Switch(
                (Plane: plane, Extent: extent, Meters: meters),
                depth: static held => held.Meters.Map(PixelPass (scale) => new PixelPass.Kernel(new PixelKernel<DepthMeters>(new DepthMeters { Meters = scale }), [held.Plane], held.Extent)).IfNone(held.Plane),
                normal: static held => new PixelPass.Kernel(new PixelKernel<UnitNormals>(default), [held.Plane], held.Extent),
                albedo: static held => held.Plane,
                objectId: static held => held.Plane,
                materialId: static held => held.Plane);

        private bool OnRequest => role.Map(depth: false, normal: true, albedo: true, objectId: false, materialId: false);
    }

    // --- [REQUESTS]

    public static IO<Unit> Following =>
        Documents.PropertiesChanged.Attach(static args => ChainState.Read(args.Document).Bind(chain => Requested(args.Document, chain.Needs)));

    public static IO<Seq<GuideRole>> Filled(RhinoDoc doc, Seq<GuideRole> roles) =>
        Listed(doc).Map(listed => roles.Filter(role => !role.OnRequest || listed.Contains(RenderWindow.ChannelId(role.Channel))));

    public static IO<Unit> Requested(RhinoDoc doc, Seq<GuideRole> roles) =>
        from listed in Listed(doc)
        let wanted = roles.Map(static role => RenderWindow.ChannelId(role.Channel))
        from edited in when(
            roles.Exists(static role => role.OnRequest) && wanted.Exists(id => !listed.Contains(id)),
            RenderSettingsSources.Edit(new RenderSettingsSource.Live(doc), scope =>
                (from channels in use(() => scope.Settings.RenderChannels)
                 from written in IO.lift(() => {
                     channels.CustomList = [.. listed.TryAdd(RenderWindow.ChannelId(RenderWindow.StandardChannels.RGBA)).TryAddRange(wanted)];
                     channels.Mode = RenderChannels.Modes.Custom;
                 })
                 select written).Bracket())).As()
        select edited;

    private static IO<HashSet<Guid>> Listed(RhinoDoc doc) =>
        RenderSettingsSources.Read(new RenderSettingsSource.Live(doc), static scope =>
            (from channels in use(() => scope.Settings.RenderChannels)
             select channels.Mode is RenderChannels.Modes.Custom ? toHashSet(toSeq(channels.CustomList)) : []).Bracket());
}

internal static class PassReads {
    extension(PixelPass pass) {
        public IO<PixelFrame> Unassociated(PixelExtent extent) =>
            PassEncoder.Rendered(new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply()), extent, DarkroomPlugIn.Reported(None));
    }
}
