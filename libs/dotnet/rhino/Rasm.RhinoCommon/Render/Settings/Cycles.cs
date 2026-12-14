using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Persistence;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public record CyclesSetting<T>([CallerMemberName] string Key = "") where T : notnull {
    internal Option<IO<T>> Stated { get; init; }

    public IO<Option<T>> Default => Stated.Match(Some: static stated => stated.Map(static value => Some(value)), None: () => Cycles.Node.Bind(node => node.Default<T>(Key)));

    public IO<Option<T>> Applied
        => from node in Cycles.Node
           from settings in node.Existing
           from value in settings.Bind(held => SettingOverloads<T>.Read(held, Key)).Match(Some: static held => IO.pure(Some(held)), None: () => Default)
           select value;

    public IO<Preference<T>> Application(T fallback) => Cycles.Node.Map(node => Preference.Setting(node, Key, fallback));
}

public sealed record CyclesDocumentSetting<T>([CallerMemberName] string Key = "") : CyclesSetting<T>(Key) where T : notnull {
    public IO<Option<T>> Effective(RenderSettingsSource source)
        => RenderSettingsSource.Read(source, scope => IO.lift(() => ArchivableDictionaries.Find<T>(scope.Settings.UserDictionary, Key)))
            .Bind(stored => stored.Match(Some: static held => IO.pure(Some(held)), None: () => Applied));

    public Preference<T> Stored(RenderSettingsSource source, T fallback) => Preference.Dictionary(RenderSettingsSource.Dictionary(source), Key, fallback);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Cycles {

    // --- [NODES]

    public static IO<Guid> PlugInId => Installed("Rhino Render");

    public static IO<SettingsNode> Node => Installed("RhinoCycles").Map(static id => new SettingsNode(new SettingsRoot.PlugInNode(id)));

    private static readonly AtomHashMap<string, Guid> s_installed = AtomHashMap<string, Guid>();

    private static IO<Guid> Installed(string name)
        => IO.lift(() => s_installed.Find(name).Match(
            Some: static Fin<Guid> (held) => held,
            None: () => Conversions.Required(Conversions.Present(PlugIn.IdFromName(name)), subject: name).Map(id => s_installed.FindOrAdd(name, id))));

    // --- [DOCUMENTS]

    public static readonly CyclesDocumentSetting<int> RenderPreset = new();
    public static readonly CyclesDocumentSetting<int> Seed = new();
    public static readonly CyclesDocumentSetting<int> Samples = new();
    public static readonly CyclesDocumentSetting<bool> UseDocumentSamples = new();
    public static readonly CyclesDocumentSetting<int> AaSamples = new();
    public static readonly CyclesDocumentSetting<int> VolumeSamples = new();
    public static readonly CyclesDocumentSetting<int> MaxBounce = new();
    public static readonly CyclesDocumentSetting<int> MaxDiffuseBounce = new();
    public static readonly CyclesDocumentSetting<int> MaxGlossyBounce = new();
    public static readonly CyclesDocumentSetting<int> MaxTransmissionBounce = new();
    public static readonly CyclesDocumentSetting<int> MaxVolumeBounce = new();
    public static readonly CyclesDocumentSetting<int> TransparentMaxBounce = new();
    public static readonly CyclesDocumentSetting<int> TextureBakeQuality = new();
    public static readonly CyclesDocumentSetting<bool> UseAdaptiveSampling = new();
    public static readonly CyclesDocumentSetting<double> AdaptiveThreshold = new();
    public static readonly CyclesDocumentSetting<int> AdaptiveMinSamples = new();
    public static readonly CyclesDocumentSetting<int> AoBounces = new();
    public static readonly CyclesDocumentSetting<double> SampleClampDirect = new();
    public static readonly CyclesDocumentSetting<double> SampleClampIndirect = new();
    public static readonly CyclesDocumentSetting<double> LightSamplingThreshold = new();
    public static readonly CyclesDocumentSetting<double> FilterGlossy = new();
    public static readonly CyclesDocumentSetting<bool> NoCaustics = new();
    public static readonly CyclesDocumentSetting<bool> CausticsReflective = new();
    public static readonly CyclesDocumentSetting<bool> CausticsRefractive = new();
    public static readonly CyclesDocumentSetting<bool> UseDirectLight = new();
    public static readonly CyclesDocumentSetting<bool> UseIndirectLight = new();
    public static readonly CyclesDocumentSetting<bool> MaxPasses = new();
    public static readonly CyclesDocumentSetting<int> Threads = new();
    public static readonly CyclesDocumentSetting<double> SunLightFactor = new();
    public static readonly CyclesDocumentSetting<double> AreaLightFactor = new();
    public static readonly CyclesDocumentSetting<double> LinearLightFactor = new();
    public static readonly CyclesDocumentSetting<double> PointLightFactor = new();
    public static readonly CyclesDocumentSetting<double> SpotLightFactor = new();
    public static readonly CyclesDocumentSetting<string> IntermediateSelectedDeviceStr = new();

    // --- [APPLICATION]

    public static readonly CyclesSetting<int> ThrottleMs = new();
    public static readonly CyclesSetting<string> SelectedDeviceStr = new();
    public static readonly CyclesSetting<bool> StartGpuKernelCompiler = new();
    public static readonly CyclesSetting<bool> UseLightTree = new();
    public static readonly CyclesSetting<int> PixelSize = new() { Stated = IO.lift(static () => DefaultPixelSize(owner: null)) };

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "get_PixelSize")]
    private static extern int DefaultPixelSize([UnsafeAccessorType("RhinoCyclesCore.Settings.DefaultEngineSettings, RhinoCyclesCore")] object? owner);
}
