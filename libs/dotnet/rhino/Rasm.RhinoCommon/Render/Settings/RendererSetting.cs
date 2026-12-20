using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rhino.PlugIns;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public record RendererSetting<T>(IO<SettingsNode> Owner, [CallerMemberName] string Name = "") where T : notnull {
    public Option<string> ApplicationName { get; init; }
    public Key Key => new Key.Named(ApplicationName.IfNone(Name));

    public IO<Option<T>> Default => Owner.Bind(node => node.Default<T>(Key));

    public IO<Option<T>> Applied
        => Owner.Bind(node => Preference.Stored<T>(node, Key).Read.Bind(stored => stored.IsSome ? IO.pure(stored) : node.Default<T>(Key)));

    public IO<Preference<T>> Application(T fallback) => Owner.Map(node => Preference.Of(node, Key, fallback));
}

public sealed record RendererDocumentSetting<T>(IO<SettingsNode> Owner, [CallerMemberName] string Name = "") : RendererDocumentSetting<T, T>(Owner, identity, Name) where T : notnull;

public record RendererDocumentSetting<TStored, T>(IO<SettingsNode> Owner, Func<TStored, T> Decode, [CallerMemberName] string Name = "")
    : RendererSetting<T>(Owner, Name) where TStored : notnull where T : notnull {
    public IO<Option<T>> Effective(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, settings => IO.lift(() => settings.AttachedDictionary.Find<TStored>(Name).Map(stored => stored.Map(Decode))))
            .Bind(stored => stored.IsSome ? IO.pure(stored) : Applied);

    public Preference<TStored> Stored(RenderSettingsSource source, TStored fallback)
        => Preference.Of(new PreferenceSource.Attached(RenderSettingsSource.Dictionary(source)), new Key.Named(Name), fallback);

    public Step<RenderSettings> Chosen(Option<TStored> value)
        => Step.Write<RenderSettings>(settings => IO.lift(() => value.Match(
            Some: held => settings.UserDictionary.Put(Name, held),
            None: () => ignore(settings.UserDictionary.Remove(Name)))));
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
    public static readonly RendererDocumentSetting<int> DiffuseSamples = new(Node);
    public static readonly RendererDocumentSetting<int> GlossySamples = new(Node);
    public static readonly RendererDocumentSetting<int> TransmissionSamples = new(Node);
    public static readonly RendererDocumentSetting<int> MeshLightSamples = new(Node);
    public static readonly RendererDocumentSetting<int> SubsurfaceSamples = new(Node);
    public static readonly RendererDocumentSetting<int> VolumeSamples = new(Node);
    public static readonly RendererDocumentSetting<int> PreviewSamples = new(Node);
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
    public static readonly RendererDocumentSetting<float, double> AoFactor = new(Node, static value => value);
    public static readonly RendererDocumentSetting<float, double> AoDistance = new(Node, static value => value);
    public static readonly RendererDocumentSetting<float, double> AoAdditiveFactor = new(Node, static value => value);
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
    public static readonly RendererDocumentSetting<int> TileX = new(Node);
    public static readonly RendererDocumentSetting<int> TileY = new(Node);
    public static readonly RendererDocumentSetting<bool> NoShadows = new(Node);
    public static readonly RendererDocumentSetting<double> SunLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> AreaLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> LinearLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> PointLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> SpotLightFactor = new(Node);
    public static readonly RendererDocumentSetting<double> PolishFactor = new(Node);
    public static readonly RendererDocumentSetting<double> NormalStrengthFactor = new(Node);
    public static readonly RendererDocumentSetting<double> BumpStrengthFactor = new(Node);
    public static readonly RendererDocumentSetting<double> BumpDistance = new(Node);
    public static readonly RendererDocumentSetting<int> SssMethod = new(Node);
    public static readonly RendererDocumentSetting<int> Blades = new(Node);
    public static readonly RendererDocumentSetting<double> BladesRotation = new(Node);
    public static readonly RendererDocumentSetting<double> ApertureRatio = new(Node);
    public static readonly RendererDocumentSetting<double> ApertureFactor = new(Node);
    public static readonly RendererDocumentSetting<double> SensorWidth = new(Node);
    public static readonly RendererDocumentSetting<double> SensorHeight = new(Node);
    public static readonly RendererDocumentSetting<string> IntermediateSelectedDeviceStr = new(Node) { ApplicationName = nameof(SelectedDeviceStr) };
    public static readonly RendererDocumentSetting<bool> ExperimentalCpuInMulti = new(Node);
    public static readonly RendererDocumentSetting<bool> CPUSplitKernel = new(Node);
    public static readonly RendererDocumentSetting<int> OpenClDeviceType = new(Node) { ApplicationName = "OpenCLDeviceType" };
    public static readonly RendererDocumentSetting<int> OpenClKernelType = new(Node) { ApplicationName = "OpenCLKernelType" };
    public static readonly RendererDocumentSetting<bool> OpenClSingleProgram = new(Node) { ApplicationName = "OpenCLSingleProgram" };

    // --- [APPLICATION]

    public static readonly RendererSetting<int> ThrottleMs = new(Node);
    public static readonly RendererSetting<string> SelectedDeviceStr = new(Node);
    public static readonly RendererSetting<bool> AllowSelectedDeviceOverride = new(Node);
    public static readonly RendererSetting<bool> UseStartResolution = new(Node);
    public static readonly RendererSetting<int> StartResolution = new(Node);
    public static readonly RendererSetting<int> TriggerPostEffectsSample = new(Node);
    public static readonly RendererSetting<bool> StartGpuKernelCompiler = new(Node);
    public static readonly RendererSetting<bool> UseLightTree = new(Node);
    public static readonly RendererSetting<int> PixelSize = new(Node);
    public static readonly RendererSetting<double> JiggleFactor = new(Node);
    public static readonly RendererSetting<double> GpJiggleDistance = new(Node);
    public static readonly RendererSetting<bool> SkipPreview = new(Node);
}
