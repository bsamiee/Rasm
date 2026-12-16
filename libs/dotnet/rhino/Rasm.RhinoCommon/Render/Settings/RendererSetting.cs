using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public record RendererSetting<T>(IO<SettingsNode> Owner, [CallerMemberName] string Name = "") where T : notnull {
    internal Option<IO<T>> Stated { get; init; }

    public Key Key => new Key.Named(Name);

    public IO<Option<T>> Default => Fallback(Owner);

    public IO<Option<T>> Applied
        => from node in Owner
           from stored in Preference.Stored<T>(node, Key).Read
           from value in stored.IsSome ? IO.pure(stored) : Fallback(IO.pure(node))
           select value;

    private IO<Option<T>> Fallback(IO<SettingsNode> owner)
        => Stated.Map(static stated => stated.Map(static value => Some(value))).IfNone(() => owner.Bind(node => node.Default<T>(Key)));

    public IO<Preference<T>> Application(T fallback) => Owner.Map(node => Preference.Of(node, Key, fallback));
}

public sealed record RendererDocumentSetting<T>(IO<SettingsNode> Owner, [CallerMemberName] string Name = "") : RendererSetting<T>(Owner, Name) where T : notnull {
    public IO<Option<T>> Effective(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, scope => IO.lift(() => scope.Settings.UserDictionary.Find<T>(Name)))
            .Bind(stored => stored.Map(static held => IO.pure(Some(held))).IfNone(() => Applied));

    public Preference<T> Stored(RenderSettingsSource source, T fallback) => Preference.Of(new PreferenceSource.Dictionary(RenderSettingsSource.Dictionary(source)), Key, fallback);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CyclesSettings {

    // --- [NODES]

    public static IO<Guid> PlugInId => Installed("Rhino Render");

    public static IO<SettingsNode> Node => Installed("RhinoCycles").Map(static id => new SettingsNode(new SettingsRoot.PlugInNode(id)));

    private static IO<Guid> Installed(string name) => IO.lift(() => Conversions.Required(Conversions.Present(PlugIn.IdFromName(name)), subject: name));

    // --- [DOCUMENTS]

    public static readonly RendererDocumentSetting<int> RenderPreset = new(Node);
    public static readonly RendererDocumentSetting<int> Seed = new(Node);
    public static readonly RendererDocumentSetting<int> Samples = new(Node);
    public static readonly RendererDocumentSetting<bool> UseDocumentSamples = new(Node);
    public static readonly RendererDocumentSetting<int> AaSamples = new(Node);
    public static readonly RendererDocumentSetting<int> VolumeSamples = new(Node);
    public static readonly RendererDocumentSetting<int> MaxBounce = new(Node);
    public static readonly RendererDocumentSetting<int> MaxDiffuseBounce = new(Node);
    public static readonly RendererDocumentSetting<int> MaxGlossyBounce = new(Node);
    public static readonly RendererDocumentSetting<int> MaxTransmissionBounce = new(Node);
    public static readonly RendererDocumentSetting<int> MaxVolumeBounce = new(Node);
    public static readonly RendererDocumentSetting<int> TransparentMaxBounce = new(Node);
    public static readonly RendererDocumentSetting<int> TextureBakeQuality = new(Node);
    public static readonly RendererDocumentSetting<bool> UseAdaptiveSampling = new(Node);
    public static readonly RendererDocumentSetting<double> AdaptiveThreshold = new(Node);
    public static readonly RendererDocumentSetting<int> AdaptiveMinSamples = new(Node);
    public static readonly RendererDocumentSetting<int> AoBounces = new(Node);
    public static readonly RendererDocumentSetting<double> SampleClampDirect = new(Node);
    public static readonly RendererDocumentSetting<double> SampleClampIndirect = new(Node);
    public static readonly RendererDocumentSetting<double> LightSamplingThreshold = new(Node);
    public static readonly RendererDocumentSetting<double> FilterGlossy = new(Node);
    public static readonly RendererDocumentSetting<bool> NoCaustics = new(Node);
    public static readonly RendererDocumentSetting<bool> CausticsReflective = new(Node);
    public static readonly RendererDocumentSetting<bool> CausticsRefractive = new(Node);
    public static readonly RendererDocumentSetting<bool> UseDirectLight = new(Node);
    public static readonly RendererDocumentSetting<bool> UseIndirectLight = new(Node);
    public static readonly RendererDocumentSetting<bool> MaxPasses = new(Node);
    public static readonly RendererDocumentSetting<int> Threads = new(Node);
    public static readonly RendererDocumentSetting<double> SunLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> AreaLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> LinearLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> PointLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> SpotLightFactor = new(Node);
    public static readonly RendererDocumentSetting<string> IntermediateSelectedDeviceStr = new(Node);

    // --- [APPLICATION]

    public static readonly RendererSetting<int> ThrottleMs = new(Node);
    public static readonly RendererSetting<string> SelectedDeviceStr = new(Node);
    public static readonly RendererSetting<bool> StartGpuKernelCompiler = new(Node);
    public static readonly RendererSetting<bool> UseLightTree = new(Node);
    public static readonly RendererSetting<int> PixelSize = new(Node) { Stated = IO.lift(static () => DefaultPixelSize(owner: null)) };

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_PixelSize")]
    private static extern int DefaultPixelSize([UnsafeAccessorType("RhinoCyclesCore.Settings.DefaultEngineSettings, RhinoCyclesCore")] object? owner);
}
