using System.Drawing;
using System.Globalization;
using Microsoft.VisualStudio.Threading;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

public enum DisplayModeBasis {
    Factory,
    Registered,
}

public sealed record ViewportLight(Vector3d Direction, Color Diffuse, Color Specular) {

    public double Intensity { get; init; } = 1d;

    internal static Fin<Seq<ViewportLight>> Profile(Seq<ViewportLight> lights)
        => Fault.Unless(!lights.IsEmpty, RhinoReason.OutOfRange, lights.Count)
            .Bind(_ => lights.Traverse(static light => light.Prepared).As());

    private Fin<ViewportLight> Prepared {
        get {
            Vector3d direction = Direction;
            return from unitized in Fault.Unless(direction.IsValid && direction.Unitize(), RhinoReason.Invalid, Direction)
                   from colors in Fault.Unless(Diffuse is { IsEmpty: false, A: byte.MaxValue } && Specular is { IsEmpty: false, A: byte.MaxValue }
                       && Intensity is >= 0d and <= 1d, RhinoReason.OutOfRange, this)
                   select new ViewportLight(direction, WithIntensity(Diffuse), WithIntensity(Specular));
        }
    }

    internal rhino_mode_light NativeLight => new() { direction = Direction, diffuse = Native.Argb(Diffuse), specular = Native.Argb(Specular) };

    private Color WithIntensity(Color color) => Color.FromArgb(Channel(color.R), Channel(color.G), Channel(color.B));

    private int Channel(byte value) => (int)double.Round(value * Intensity, MidpointRounding.ToEven);
}

public sealed record DisplayModeInfo(Guid Id, string Name, string EnglishName) {
    public bool InMenu { get; init; }
    public bool IsTechnical { get; init; }
    public bool AllowObjectAssignment { get; init; }
    public bool SupportsShading { get; init; }
    public bool SupportsViewportCapture { get; init; }
}

public sealed record DisplayModeAppearance(Seq<Step<DisplayModeDescription>> Steps, HashMap<ModeKey, ModeValue> Keys) {
    public static DisplayModeAppearance operator +(DisplayModeAppearance earlier, DisplayModeAppearance later)
        => new(earlier.Steps + later.Steps, earlier.Keys.AddOrUpdateRange(later.Keys.AsIterable()));
}

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Option<DisplayModeBasis> Basis { get; init; }
    public bool InMenu { get; init; } = true;
    public DisplayModeAppearance Appearance { get; init; } = new([], []);
    public Option<PipelineDefinition> Pipeline { get; init; }

    public DisplayModeDefinition Styled(DisplayModeAppearance appearance) => this with { Appearance = Appearance + appearance };

    internal HashMap<ModeKey, ModeValue> Overrides
        => Appearance.Keys.Filter(static (key, _) => !key.IsRegistration)
            .AddOrUpdateRange(Pipeline.Map(static pipeline => (ModeKey.PipelineId, (ModeValue)new ModeValue.Id(pipeline.Id))).ToSeq());

    internal HashMap<ModeKey, ModeValue> Registration
        => HashMap<ModeKey, ModeValue>((ModeKey.Name, new ModeValue.Text(Name)), (ModeKey.AddToMenu, new ModeValue.Flag(InMenu)));
}

public sealed record DisplayModeSpec(IO<Seq<DisplayModeDefinition>> Modes) {
    public HashMap<string, DisplayModeDefinition> Successors { get; init; }
    public Seq<HostEvent<Unit>> Refreshed { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode) => Uuid.NewNameBased(owner, mode.Name);

    public static IO<Guid> Concept => ModeStore.Concept;

    public static IO<Seq<DisplayModeInfo>> Catalog
        => (from modes in Scopes.Acquired(Calls.Many<DisplayModeDescription>(DisplayModeDescription.GetDisplayModes))
            from raytraced in IO.lift(static () => DisplayModeDescription.RaytracedId)
            select modes.Map(mode => {
                Guid id = mode.Id;
                return new DisplayModeInfo(id, mode.LocalName, mode.EnglishName) {
                    InMenu = mode.InMenu,
                    IsTechnical = mode.IsTechnical,
                    AllowObjectAssignment = mode.AllowObjectAssignment,
                    SupportsShading = mode.SupportsShading,
                    SupportsViewportCapture = id != raytraced && mode.DisplayAttributes.RealtimeDisplayId == Guid.Empty,
                };
            }).Strict()).Bracket().OnMainThread;

    public static IO<Seq<(Guid Id, string Name)>> Available
        => Catalog.Map(static modes => modes.Filter(static mode => mode.InMenu).Map(static mode => (mode.Id, mode.Name)).Strict());

    public static IO<Unit> Select(RhinoViewport viewport, Guid id)
        => With(id, mode => IO.lift(() => {
            viewport.DisplayMode = mode;
            return Fault.Unless(Shown(viewport) == Some(id), RhinoReason.Declined, (viewport.Id, Mode: id));
        }));

    // --- [REGISTRATION]

    private static readonly AsyncSemaphore s_registry = new(1);

    internal static IO<T> Serialized<T>(IO<T> body)
        => use(IO.liftAsync(environment => s_registry.EnterAsync(environment.Token))).Bind(_ => body.OnMainThread).Bracket();

    public static IO<Unit> Declared(DisplayModeSpec spec) => ModeRegistry.Current.Bind(registry => registry.Declare(spec)).OnMainThread;

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec)
        => Serialized(ModeRegistry.Current.Bind(registry => spec.Modes.Bind(modes => registry.Reconcile(spec, modes))));

    public static IO<Guid> Ensure(Guid owner, DisplayModeDefinition mode) => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Ensure(mode)));

    // --- [EDITS]

    public static IO<Unit> Edit(Seq<Guid> modes, DisplayModeAppearance appearance)
        => Serialized(from patch in IO.lift(() => ModePatch.Of(appearance.Keys))
                      let edits = modes.Distinct().Map(id =>
                          from before in Keys(id)
                          from after in ModeStore.Edit(id, before, appearance.Steps, patch)
                          select Conversions.Present(after != before, id))
                      from saved in Commit(edits, notifyImported: !appearance.Keys.IsEmpty)
                      select unit);

    public static IO<Unit> Restore(Guid mode) => Serialized(ModeStore.Restore(mode) >> Published([mode]));

    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body) => use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(mode))).Bind(body).Bracket().OnMainThread;

    public static IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body, Option<ModeTable> basis = default)
        => ModeStore.Preview(mode.Base, mode, basis, body);

    public static IO<T> Preview<T>(Guid owner, DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body)
        => ModeRegistry.For(owner).Bind(registry => registry.Preview(mode, body)).OnMainThread;

    public static IO<T> Temporary<T>(DisplayModeDefinition mode, Func<Guid, IO<T>> body)
        => (from patch in IO.lift(() => ModePatch.Of(mode.Overrides.AddOrUpdateRange((mode with { InMenu = false }).Registration.AsIterable())))
            from registered in mode.Pipeline.Traverse(static pipeline => pipeline.Register()).As()
            from added in Scopes.Acquired(ModeStore.Temporary(mode, patch), ModeStore.Delete)
            from used in body(added)
            select used).Bracket();

    public static Step<DisplayModeDescription> Attributes(Action<DisplayPipelineAttributes> edit)
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => edit(mode.DisplayAttributes)));

    public static Step<DisplayModeDescription> Lighting(params Seq<(Vector3d Direction, Color Color)> lights)
        => Lighting(lights.Map(static light => new ViewportLight(light.Direction, light.Color, Color.White)));

    public static Step<DisplayModeDescription> Lighting(Seq<ViewportLight> lights) {
        Fin<rhino_mode_light[]> rig = ViewportLight.Profile(lights).Map<rhino_mode_light[]>(static held => [.. held.Map(static light => light.NativeLight)]);
        return Step.Write<DisplayModeDescription>(draft => IO.lift(rig).Bind(entries => ModeStore.Lighting(draft, entries)));
    }

    public static DisplayModeAppearance CustomLighting(Seq<ViewportLight> lights) {
        const string Section = "Lighting";
        return ViewportLight.Profile(lights).Match(
            Succ: static held => new DisplayModeAppearance(
                [ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.CustomLighting, lightColors: Some(value: true))],
                HashMap<ModeKey, ModeValue>((new(Section, "LightCount"), new ModeValue.Whole(held.Count))).AddOrUpdateRange(held.Map(static (light, index) => {
                    string name = string.Create(CultureInfo.InvariantCulture, $"Light{index + 1}");
                    Guid id = Uuid.NewNameBased(Guid.Empty, string.Create(CultureInfo.InvariantCulture, $"{name}/{light.Direction.X}/{light.Direction.Y}/{light.Direction.Z}"));
                    return Seq<(ModeKey, ModeValue)>((new(Section, $"{name}Direction"), new ModeValue.Vector(light.Direction)),
                        (new(Section, $"{name}Color"), new ModeValue.Colour(light.Diffuse)),
                        (new(Section, $"{name}Specular"), new ModeValue.Colour(light.Specular)),
                        (new(Section, $"{name}ID"), new ModeValue.Id(id)));
                }).Flatten())),
            Fail: static error => new DisplayModeAppearance([Step.Write<DisplayModeDescription>(_ => IO.fail<Unit>(error))], HashMap<ModeKey, ModeValue>()));
    }

    public static Step<DisplayModeDescription> Faces(Option<Material> front, Option<Material> back)
        => Step.Write<DisplayModeDescription>(mode => Calls.Each(Seq(
            front.Traverse(material => Copied(mode.DisplayAttributes.FrontMaterial, material)).As().Map(unit),
            back.Traverse(material => Copied(mode.DisplayAttributes.BackMaterial, material)).As().Map(unit))).Map(unit));

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => Calls.Accepted(() => DisplayModeDescription.ExportToFile(description, file.To())));

    public static IO<ModeTable> Keys(Guid mode) => ModeStore.Keys(mode);

    public static IO<ModeTable> Keys(DisplayModeDefinition definition) => ModeStore.Basis(definition.Base, definition.Basis);

    internal static Option<Guid> Shown(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return Optional(mode).Map(static held => held.Id);
    }

    internal static IO<Seq<Guid>> Commit(Seq<IO<Option<Guid>>> edits, Option<IO<Seq<Guid>>> retire = default, bool notifyImported = true)
        => from outcomes in edits.MapM(static edit => edit.Try().runFin.As())
           let changed = outcomes.Choose(static result => result.IfFail(Option<Guid>.None)).Strict()
           from completed in IO.lift(outcomes.Traverse(identity).As())
               .Bind(_ => retire.IfNone(IO.pure(Seq<Guid>())))
               .Ensuring(removed => Published(changed, removed.IfFail(Seq<Guid>()), notifyImported))
           select changed;

    internal static IO<Unit> Published(Seq<Guid> imported, Seq<Guid> retired = default, bool notifyImported = true)
        => when(!imported.IsEmpty || !retired.IsEmpty, IO.lift(() => {
            DisplayModeDescription.SaveDisplayModes();
            Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw());
            Raise(!Native.Available && notifyImported ? imported + retired : retired);
        })).As().OnMainThread;

    // --- [SIGNALS]

    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    private static HostEvent<DisplayModeChangedEventArgs> ModeChanged
        => HostEvent.Of<DisplayModeChangedEventArgs>(
            static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler);

    public static HostEvent<Guid> Changed { get; } = HostEvent.Of(s_raised).Choose(identity)
        + ModeChanged.Choose(static args => Conversions.Present(!Switched(args), args.ChangedDisplayModeId));

    public static DocumentEvent<DisplayModeChangedEventArgs> Switches { get; } =
        ModeChanged.Choose(static args => Conversions.Present(Switched(args), args)).Documented(static args => Conversions.Serial(args.RhinoDoc));

    private static bool Switched(DisplayModeChangedEventArgs args)
        => Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Shown(viewport) == Some(args.ChangedDisplayModeId));

    private static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [MATERIALS]

    private static IO<Unit> Copied(DisplayAttributeMaterial slot, Material material)
        => (from textures in Scopes.Acquired(Calls.Many<Texture>(material.GetTextures, minimum: 0))
            from unique in IO.lift(Conversions.Unique(textures, static texture => texture.TextureType))
            let source = toHashMap(unique.Map(static texture => (texture.TextureType, texture)))
            from existing in Scopes.Acquired(Calls.Many<Texture>(slot.GetTextures, minimum: 0))
            let removed = existing.Map(static texture => texture.TextureType).Distinct().Filter(type => !source.ContainsKey(type)).Strict()
            from colored in IO.lift(() =>
                (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
                (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting))
            from cleared in IO.lift(() => Calls.Each(removed, (type, index) => Fault.Unless(slot.RemoveTexture(type), RhinoReason.Declined, type, index)))
            from assigned in IO.lift(() => Calls.Each(unique, (texture, index) => Fault.Unless(
                slot.SetTexture(texture, texture.TextureType), RhinoReason.Declined, texture.TextureType, index)))
            select unit).Bracket();
}
