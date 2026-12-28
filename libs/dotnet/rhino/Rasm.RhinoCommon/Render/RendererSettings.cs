using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.PlugIns;
using Rhino.Render;
using UnitsNet.Units;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Settings of a renderer, each kept under the name of its property. A model can state its own, and the person's are read for the rest")]
public sealed record RendererSettings<T>(IO<SettingsNode> Node, T Standard) where T : notnull {
    [Description("The properties a model can state")]
    public Seq<Property<T>> Fields { get; init; } = Property.Derived<T>();

    [Description("What the person chose for every model that states nothing itself")]
    public IO<Preference<T>> Preferred => Node.Map(node => Preference.Of(node, Fields, Standard));

    [Description("What a render reads: the settings of the model, then the person's, then the standard ones")]
    public IO<T> Read(RenderSettingsSource source)
        => from preferred in Preferred.Bind(static held => held.Read) | @catch(static error => error.Only(RhinoReason.Missing), _ => IO.pure(Standard))
           from stated in RenderSettingsSource.Dictionary(source).Read
           from read in Preference.Of(new DictionaryOwner(IO.pure(stated), static _ => unitIO), Fields, preferred).Read
           select read;

    [Description("Lets a model, or one render, state the settings of these names. All of them without a name")]
    public Step<RenderSettings> Stated(T settings, params Seq<Key> names) => Step.Write<RenderSettings>(render => Each(names, field => field.Open(new Entry(field, settings, render.UserDictionary))));

    [Description("Takes the settings of these names out of a model, so that it follows the person again. All of them without a name")]
    public Step<RenderSettings> Unstated(params Seq<Key> names) => Step.Write<RenderSettings>(render => Each(names, field => render.UserDictionary.Erase(field.Key.Identifier)));

    private IO<Unit> Each(Seq<Key> names, Func<Property<T>, Fin<Unit>> write)
        => IO.lift(() => Calls.Each(names.IsEmpty ? Fields : Fields.Filter(field => names.Exists(name => name == field.Key)).Strict(), (field, _) => write(field)).Map(static _ => unit));

    private sealed record Entry(Property<T> Field, T Settings, ArchivableDictionary Dictionary) : IShapeReader<Fin<Unit>> {
        public Fin<Unit> Read<TValue>() where TValue : notnull
            => Conversions.Cast<Property<T, TValue>>(Field, Field.Key)
                .Bind(typed => typed.Read(Settings).Traverse(value => Dictionary.Put(Field.Key.Identifier, value)).As()).Map(static _ => unit);
    }
}

[Description("How long Rhino's renderer draws a picture")]
public sealed record RenderQuality(
    AntialiasLevel Preset = AntialiasLevel.Good,
    [property: Display(Name = "Override Preset")] bool UseDocumentSamples = false,
    [property: Range(1, int.MaxValue)] int Samples = 1000,
    [property: Range(0, int.MaxValue)] int Seed = 128) {
    private static readonly RendererSettings<RenderQuality> s_counts = new(CyclesSettings.Node, new()) {
        Fields = [
            Property.Of(static (RenderQuality quality) => quality.UseDocumentSamples),
            Property.Of(static (RenderQuality quality) => quality.Samples),
            Property.Of(static (RenderQuality quality) => quality.Seed),
        ],
    };

    public static IO<RenderQuality> Of(RenderSettingsSource source)
        => from preset in RenderSettingsSource.Read(source, static settings => IO.lift(() => settings.AntialiasLevel))
           from counts in s_counts.Read(source)
           select counts with { Preset = preset };

    public Seq<Step<RenderSettings>> Chosen => [Step.Set(static (RenderSettings settings) => settings.AntialiasLevel, Preset), s_counts.Stated(this)];
}

[Description("What Rhino's renderer computes for a model, beside its RenderQuality")]
public sealed record CyclesSettings {
    public static RendererSettings<CyclesSettings> Store { get; } = new(Node, new());

    public static IO<Guid> PlugInId => Installed("Rhino Render");

    public static IO<SettingsNode> Node => Installed("RhinoCycles").Map(static id => SettingsNode.Of(id));

    private static IO<Guid> Installed(string name) => IO.lift(() => Conversions.Required(Conversions.Present(PlugIn.IdFromName(name)), subject: name));

    [Description("0 for architecture, 1 for a product, whose light arrives through glass and metal")]
    [Range(0, 1)] public int RenderPreset { get; init; }

    // --- [SAMPLES]

    [Range(1, int.MaxValue), Display(Name = "Antialiasing samples")] public int AaSamples { get; init; } = 32;
    [Range(1, int.MaxValue)] public int VolumeSamples { get; init; } = 32;

    [Description("Stops where the picture has little noise left")]
    public bool UseAdaptiveSampling { get; init; } = true;

    [Description("Noise at which a pixel is done")]
    [Range(0d, 1d)] public double AdaptiveThreshold { get; init; } = 0.01d;
    [Range(0, int.MaxValue)] public int AdaptiveMinSamples { get; init; } = 16;

    [Description("Picture size a procedural texture is baked at, from 0 for the smallest to 4")]
    [Range(0, 4)] public int TextureBakeQuality { get; init; }

    // --- [BOUNCES]

    [Range(0, int.MaxValue)] public int MaxBounce { get; init; } = 32;
    [Range(0, int.MaxValue)] public int MaxDiffuseBounce { get; init; } = 4;
    [Range(0, int.MaxValue)] public int MaxGlossyBounce { get; init; } = 16;
    [Range(0, int.MaxValue)] public int MaxTransmissionBounce { get; init; } = 32;
    [Range(0, int.MaxValue)] public int MaxVolumeBounce { get; init; } = 32;
    [Range(0, int.MaxValue)] public int TransparentMaxBounce { get; init; } = 32;

    // --- [LIGHT]

    public bool UseDirectLight { get; init; } = true;
    public bool UseIndirectLight { get; init; } = true;
    public bool NoCaustics { get; init; }
    [Display(Name = "Caustics from reflection")] public bool CausticsReflective { get; init; } = true;
    [Display(Name = "Caustics through refraction")] public bool CausticsRefractive { get; init; } = true;

    [Description("Brightest a sample of direct light can be, which removes single bright pixels. 0 sets no limit")]
    [Range(0d, double.MaxValue)] public double SampleClampDirect { get; init; } = 3d;

    [Description("Brightest a sample of indirect light can be, which removes single bright pixels. 0 sets no limit")]
    [Range(0d, double.MaxValue)] public double SampleClampIndirect { get; init; } = 3d;

    [Description("Light below this strength is left to chance")]
    [Range(0d, 1d)] public double LightSamplingThreshold { get; init; } = 0.05d;

    [Description("Blurs reflections seen after a diffuse bounce, which removes noise")]
    [Range(0d, double.MaxValue)] public double FilterGlossy { get; init; } = 0.5d;

    // --- [AMBIENT_OCCLUSION]

    [Description("Bounces after which ambient occlusion stands in for light. 0 leaves it out")]
    [Range(0, int.MaxValue)] public int AoBounces { get; init; }
    [Range(0f, float.MaxValue)] public float AoFactor { get; init; }

    [Description("In units of the model")]
    [Range(0f, float.MaxValue)] public float AoDistance { get; init; } = float.MaxValue;
    [Range(0f, float.MaxValue)] public float AoAdditiveFactor { get; init; }

    // --- [PROCESS]

    [Description("Whether a viewport says how many passes it draws")]
    [Display(Name = "Show passes")] public bool MaxPasses { get; init; } = true;

    [Description("Threads of the processor, where that renders")]
    [Range(1, int.MaxValue)] public int Threads { get; init; } = int.Max(1, Environment.ProcessorCount - 2);
}

[Description("What Rhino's renderer reads from the person alone, whatever a model states")]
public sealed record CyclesPreferences {
    public static IO<Preference<CyclesPreferences>> Stored { get; } = new RendererSettings<CyclesPreferences>(CyclesSettings.Node, new()).Preferred;

    // --- [DEVICE]

    [Description("-1 for the best one")]
    [Display(Name = "Device")] public string SelectedDeviceStr { get; init; } = "-1";
    public bool AllowSelectedDeviceOverride { get; init; }

    [Description("Pause between two passes in a viewport")]
    [Range(0, int.MaxValue), Unit(DurationUnit.Millisecond), Display(Name = "Throttle")] public int ThrottleMs { get; init; } = 100;
    public bool StartGpuKernelCompiler { get; init; } = true;

    [Description("Side of the part of a picture drawn at once")]
    [Range(1, int.MaxValue), Display(Name = "Tile size")] public int TileX { get; init; } = 128;

    // --- [VIEWPORTS]

    [Description("Pixels of the screen drawn as one")]
    [Range(1, int.MaxValue)] public int PixelSize { get; init; } = 1;

    [Description("Pass from which post effects run")]
    [Range(0, int.MaxValue)] public int TriggerPostEffectsSample { get; init; } = 5;
    [Range(1, int.MaxValue)] public int PreviewSamples { get; init; } = 150;
    public bool SkipPreview { get; init; }

    // --- [LIGHT]

    public bool UseLightTree { get; init; } = true;
    [Range(0d, double.MaxValue)] public double SunLightFactor { get; init; } = 3.2d;
    [Range(0d, double.MaxValue)] public double AreaLightFactor { get; init; } = 17.2d;
    [Range(0d, double.MaxValue)] public double LinearLightFactor { get; init; } = 10d;
    [Range(0d, double.MaxValue)] public double PointLightFactor { get; init; } = 40d;
    [Range(0d, double.MaxValue)] public double SpotLightFactor { get; init; } = 40d;

    // --- [SURFACES]

    [Range(0d, double.MaxValue)] public double NormalStrengthFactor { get; init; } = 1d;
    [Range(0d, double.MaxValue)] public double BumpStrengthFactor { get; init; } = 1d;
    [Range(0d, double.MaxValue)] public double BumpDistance { get; init; } = 1d;

    [Description("Moves surfaces that lie in one another apart, in units of the model")]
    [Range(0d, 1d)] public double JiggleFactor { get; init; } = 0.0001d;

    [Description("Lowers the ground plane under what stands on it, in units of the model")]
    [Range(0d, 1d), Display(Name = "Ground plane distance")] public double GpJiggleDistance { get; init; } = 0.0001d;

    // --- [LENS]

    [Description("Blades of the aperture. Below 3 it is round")]
    [Range(0, int.MaxValue)] public int Blades { get; init; }
    [Range(-360d, 360d), Unit(AngleUnit.Degree)] public double BladesRotation { get; init; }

    [Description("Width of a blurred highlight over its height, as an anamorphic lens gives it")]
    [Range(0d, double.MaxValue, MinimumIsExclusive = true)] public double ApertureRatio { get; init; } = 1d;
    [Range(0d, double.MaxValue)] public double ApertureFactor { get; init; } = 0.1d;
    [Range(0d, double.MaxValue, MinimumIsExclusive = true), Unit(UnitsNet.Units.LengthUnit.Millimeter)] public double SensorWidth { get; init; } = 32d;
    [Range(0d, double.MaxValue, MinimumIsExclusive = true), Unit(UnitsNet.Units.LengthUnit.Millimeter)] public double SensorHeight { get; init; } = 18d;
}
