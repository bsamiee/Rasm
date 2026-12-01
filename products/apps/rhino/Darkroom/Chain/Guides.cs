using Rasm.Imaging.Pixels;
using Rasm.Rhino.Render.Settings;
using Rhino;
using Rhino.Render;

namespace Darkroom.Chain;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct UnitNormals;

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
