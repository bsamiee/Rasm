using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public record RendererSetting<T>(Func<IO<SettingsNode>> Owner, [CallerMemberName] string Key = "") where T : notnull {
    internal Option<IO<T>> Stated { get; init; }

    public IO<Option<T>> Default
        => Stated.Match(
            Some: static stated => stated.Map(static value => Some(value)),
            None: () => Owner().Bind(node => node.Default<T>(new Rasm.UI.Editing.Key.Named(Key))));

    public IO<Option<T>> Applied
        => Owner()
            .Bind(node => Preference.Stored<T>(node, new Rasm.UI.Editing.Key.Named(Key)).Read)
            .Bind(stored => stored.Map(static held => IO.pure(Some(held))).IfNone(() => Default));

    public IO<Preference<T>> Application(T fallback) => Owner().Map(node => Preference.Of(node, new Rasm.UI.Editing.Key.Named(Key), fallback));
}

public sealed record RendererDocumentSetting<T>(Func<IO<SettingsNode>> Owner, [CallerMemberName] string Key = "") : RendererSetting<T>(Owner, Key) where T : notnull {
    public IO<Option<T>> Effective(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, scope => IO.lift(() => scope.Settings.AttachedDictionary.Find<T>(Key)))
            .Bind(stored => stored.Map(static held => IO.pure(Some(held))).IfNone(() => Applied));

    public Preference<T> Stored(RenderSettingsSource source, T fallback)
        => Preference.Of(new PreferenceSource.Dictionary(RenderSettingsSource.Dictionary(source)), new Rasm.UI.Editing.Key.Named(Key), fallback);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CyclesSettings {

    // --- [NODES]

    public static IO<Guid> PlugInId => Installed("Rhino Render");

    public static IO<SettingsNode> Node => Installed("RhinoCycles").Map(static id => new SettingsNode(new SettingsRoot.PlugInNode(id)));

    private static IO<Guid> Installed(string name) => IO.lift(() => Conversions.Required(Conversions.Present(PlugIn.IdFromName(name)), subject: name));

    // --- [DOCUMENTS]

    public static readonly RendererDocumentSetting<int> RenderPreset = new(static () => Node);
    public static readonly RendererDocumentSetting<int> Seed = new(static () => Node);
    public static readonly RendererDocumentSetting<int> Samples = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> UseDocumentSamples = new(static () => Node);
    public static readonly RendererDocumentSetting<int> AaSamples = new(static () => Node);
    public static readonly RendererDocumentSetting<int> VolumeSamples = new(static () => Node);
    public static readonly RendererDocumentSetting<int> MaxBounce = new(static () => Node);
    public static readonly RendererDocumentSetting<int> MaxDiffuseBounce = new(static () => Node);
    public static readonly RendererDocumentSetting<int> MaxGlossyBounce = new(static () => Node);
    public static readonly RendererDocumentSetting<int> MaxTransmissionBounce = new(static () => Node);
    public static readonly RendererDocumentSetting<int> MaxVolumeBounce = new(static () => Node);
    public static readonly RendererDocumentSetting<int> TransparentMaxBounce = new(static () => Node);
    public static readonly RendererDocumentSetting<int> TextureBakeQuality = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> UseAdaptiveSampling = new(static () => Node);
    public static readonly RendererDocumentSetting<double> AdaptiveThreshold = new(static () => Node);
    public static readonly RendererDocumentSetting<int> AdaptiveMinSamples = new(static () => Node);
    public static readonly RendererDocumentSetting<int> AoBounces = new(static () => Node);
    public static readonly RendererDocumentSetting<double> SampleClampDirect = new(static () => Node);
    public static readonly RendererDocumentSetting<double> SampleClampIndirect = new(static () => Node);
    public static readonly RendererDocumentSetting<double> LightSamplingThreshold = new(static () => Node);
    public static readonly RendererDocumentSetting<double> FilterGlossy = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> NoCaustics = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> CausticsReflective = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> CausticsRefractive = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> UseDirectLight = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> UseIndirectLight = new(static () => Node);
    public static readonly RendererDocumentSetting<bool> MaxPasses = new(static () => Node);
    public static readonly RendererDocumentSetting<int> Threads = new(static () => Node);
    public static readonly RendererDocumentSetting<double> SunLightFactor = new(static () => Node);
    public static readonly RendererDocumentSetting<double> AreaLightFactor = new(static () => Node);
    public static readonly RendererDocumentSetting<double> LinearLightFactor = new(static () => Node);
    public static readonly RendererDocumentSetting<double> PointLightFactor = new(static () => Node);
    public static readonly RendererDocumentSetting<double> SpotLightFactor = new(static () => Node);
    public static readonly RendererDocumentSetting<string> IntermediateSelectedDeviceStr = new(static () => Node);

    // --- [APPLICATION]

    public static readonly RendererSetting<int> ThrottleMs = new(static () => Node);
    public static readonly RendererSetting<string> SelectedDeviceStr = new(static () => Node);
    public static readonly RendererSetting<bool> StartGpuKernelCompiler = new(static () => Node);
    public static readonly RendererSetting<bool> UseLightTree = new(static () => Node);
    public static readonly RendererSetting<int> PixelSize = new(static () => Node) { Stated = IO.lift(static () => DefaultPixelSize(owner: null)) };

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_PixelSize")]
    private static extern int DefaultPixelSize([UnsafeAccessorType("RhinoCyclesCore.Settings.DefaultEngineSettings, RhinoCyclesCore")] object? owner);
}
