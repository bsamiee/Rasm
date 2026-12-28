using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RendererDefinition : PlugInDefinition {
    public required RenderEngine Engine { get; init; }
    public Seq<RenderPlugIn.RenderFeature> Features { get; init; } = [RenderPlugIn.RenderFeature.RenderWindow, RenderPlugIn.RenderFeature.RenderInWindow];

    [Description("Files a render is saved as, each written from its window, with its alpha where a person asks for it")]
    public Seq<(IterableNE<FileExtension> Extensions, string Description, Func<RenderWindow, FilePath, bool, IO<Unit>> Write)> SaveTypes { get; init; }
    public Func<Seq<Guid>, Seq<Guid>> ContentTypes { get; init; } = identity;
    public Func<Seq<Guid>, Seq<Guid>> RenderSections { get; init; } = identity;

    [Description("Tabs and panes of the render window")]
    public Seq<RenderWindowView> WindowViews { get; init; }
    public Seq<HostView.Section> SettingsSections { get; init; }
    public Seq<HostView.Section> SunSections { get; init; }
    public Option<HostView.Page> RenderPage { get; init; }
    public Option<PreviewProvider> Preview { get; init; }
    public Seq<ContentSerializer> Serializers { get; init; }
    public Option<(Seq<NamedValue> Defaults, Func<Seq<NamedValue>, IO<Seq<NamedValue>>> Edit)> Decals { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> AssignMaterial { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> EditMaterial { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> CreateMaterial { get; init; }
    public IO<Unit> Entered { get; init; } = IO.pure(unit);
    public IO<Unit> Left { get; init; } = IO.pure(unit);
    public Func<Seq<FileType>, Seq<FileType>> OutputTypes { get; init; } = identity;
    public Func<RenderContent, bool> Choosable { get; init; } = static _ => true;
    public bool PreferBasicContent { get; init; }
}

public sealed class RenderBody {
    private readonly RendererDefinition _definition;
    private readonly HostSession _owner;
    private readonly FrozenDictionary<Guid, string> _channels;
    private readonly FrozenSet<RenderPlugIn.RenderFeature> _features;

    internal RenderBody(RendererDefinition definition, HostSession owner) {
        (_definition, _owner) = (definition, owner);
        _channels = definition.Engine.RenderChannels.OfType<RenderChannel.Custom>().ToFrozenDictionary(static channel => channel.Id, static channel => channel.Name);
        _features = definition.Features.ToFrozenSet();
    }

    // --- [RENDERING]

    public OptionsDialogPage? RenderOptionsDialogPage(RhinoDoc doc)
        => _definition.RenderPage.Match(
            Some: page => _owner.Run(page.Built(Some(doc)))
                .IfFail(Option<OptionsDialogPage>.None)
                .ValueUnsafe(),
            None: static () => null);

    public Result Render(RhinoDoc doc, RunMode mode, bool fastPreview) => Rendered(doc, mode, fastPreview, IO.pure(Option<RenderCrop>.None));

    public Result RenderWindow(RhinoDoc doc, RunMode modes, bool fastPreview, RhinoView view, Rectangle rect, bool inWindow, bool blowup)
        => Rendered(doc, modes, fastPreview, RenderSettingsSource.Read(doc, settings => RenderCrop.Of(doc, ViewportTarget.Of(view), new RenderRegion.Pixels(rect), (blowup, inWindow) switch {
            (true, _) => RegionOutput.Enlarged,
            (false, true) => RegionOutput.Viewport,
            (false, false) => RegionOutput.Window,
        }, settings)).Map(Some));

    private Result Rendered(RhinoDoc doc, RunMode mode, bool preview, IO<Option<RenderCrop>> region)
        => _owner.Run(region.Bind(crop => EnginePipeline.Start(doc, _definition.Engine, crop, mode, preview)).Map(unit).ToResult(), $"{nameof(RenderPlugIn)}.{nameof(Render)}")
            .IfFail(Result.Failure);

    public bool SupportsFeature(RenderPlugIn.RenderFeature feature) => _features.Contains(feature);

    public void OnSetCurrent(bool current) => ignore(_owner.Run(current ? _definition.Entered : _definition.Left));

    public Func<IEnumerable<FileType>, List<FileType>> SupportedOutputTypes => inherited => [.. _definition.OutputTypes(toSeq(inherited))];

    // --- [CHANNELS]

    public Guid[] SupportedChannels() => [.. _definition.Engine.SupportedChannels];

    public Guid? InitialChannelToDisplay => _definition.Engine.InitialChannel.Map(static channel => channel.Id).ToNullable();

    public string CustomChannelName(Guid id) => _channels.TryGetValue(id, out string? name) ? LocalText.Of(name).Local : "";

    // --- [CONTENT]

    public IEnumerable<RenderContentSerializer> RenderContentSerializers() => _definition.Serializers.Map(static serializer => serializer.Serializer);

    public bool AllowChooseContent(RenderContent content) => _definition.Choosable(content);

    public Func<IEnumerable<Guid>, List<Guid>> UiContentTypes => inherited => {
        IO<Seq<Guid>> available =
            from product in IO.lift(_owner.Product)
            from types in Scopes.Acquired(Calls.Many(RenderContentType.GetAllAvailableTypes, minimum: 0))
            select types.Filter(type => type.PlugInId == product).Map(static type => type.Id).Strict();
        return [.. _definition.ContentTypes(toSeq(inherited.Union(_owner.Run(available.Bracket()).IfFail([]))))];
    };

    public Func<IEnumerable<Guid>, List<Guid>> RenderSettingsSections => inherited => [.. _definition.RenderSections(toSeq(inherited))];

    // --- [DECALS]

    public bool SupportsEditProperties => _definition.Decals.IsSome;

    public (bool Shown, List<NamedValue> Properties) ShowDecalProperties(IEnumerable<NamedValue> properties) {
        Seq<NamedValue> original = toSeq(properties).Strict();
        return _owner.Run(_definition.Decals.Traverse(decals => decals.Edit(original)).As())
            .IfFail(Option<Seq<NamedValue>>.None)
            .Match<(bool, List<NamedValue>)>(Some: static edited => (true, [.. edited]), None: () => (false, [.. original]));
    }

    public void InitializeDecalProperties(ICollection<NamedValue> properties) => ignore(_definition.Decals.Iter(decals => decals.Defaults.Iter(properties.Add)));

    // --- [MATERIALS]

    public bool EnableAssignMaterialButton => _definition.AssignMaterial.IsSome;

    public (bool Pressed, Material Material) OnAssignMaterial(RhinoDoc doc, Material material) => Pressed(_definition.AssignMaterial, doc, material);

    public bool EnableEditMaterialButton(RhinoDoc _, Material _1) => _definition.EditMaterial.IsSome;

    public (bool Pressed, Material Material) OnEditMaterial(RhinoDoc doc, Material material) => Pressed(_definition.EditMaterial, doc, material);

    public bool EnableCreateMaterialButton => _definition.CreateMaterial.IsSome;

    public (bool Pressed, Material Material) OnCreateMaterial(RhinoDoc doc, Material material) => Pressed(_definition.CreateMaterial, doc, material);

    private (bool Pressed, Material Material) Pressed(Option<Func<RhinoDoc, Material, IO<Material>>> button, RhinoDoc doc, Material material)
        => _owner.Run(button.Traverse(press => press(doc, material)).As())
            .IfFail(Option<Material>.None)
            .Match(Some: static held => (true, held), None: () => (false, material));

    // --- [REGISTRATION]

    public void RegisterRenderPanels(RenderPanels panels) => ignore(_owner.Run(RenderWindowView.Register(panels, _definition.WindowViews)));

    public void RegisterRenderTabs(RenderTabs tabs) => ignore(_owner.Run(RenderWindowView.Register(tabs, _definition.WindowViews)));

    public void RenderSettingsCustomSections(ICollection<ICollapsibleSection> sections) => ignore(_owner.Run(SectionModels.Mount(_definition.SettingsSections, sections)));

    public void SunCustomSections(ICollection<ICollapsibleSection> sections) => ignore(_owner.Run(SectionModels.Mount(_definition.SunSections, sections)));

    public void RegisterCustomRenderSaveFileTypes(CustomRenderSaveFileTypes types)
        => ignore(_owner.Run(_definition.SaveTypes.IterM(type => IO.lift(() => types.RegisterFileType(
            type.Extensions.Map(static extension => extension.Name),
            LocalText.Of(type.Description).Local,
            (fileName, includeAlpha, window) => _owner.Run(IO.lift(FilePath.From(fileName))
                .Bind(path => type.Write(window, path, includeAlpha))
                .Map(static _ => true)).IfFail(alternative: false))))));

    // --- [PREVIEWS]

    public RenderPlugIn.PreviewRenderTypes? PreviewRenderType => _definition.Preview.Map(static provider => provider.Type).ToNullable();

    public void CreatePreview(CreatePreviewEventArgs args) => Preview(provider => provider.Content(args), bitmap => args.PreviewImage = bitmap);

    public void CreateTexture2dPreview(CreateTexture2dPreviewEventArgs args) => Preview(provider => provider.Texture(args), bitmap => args.PreviewImage = bitmap);

    private void Preview(Func<PreviewProvider, IO<Option<Bitmap>>> render, Action<Bitmap> publish)
        => ignore(_owner.Run(_definition.Preview.Traverse(provider => render(provider).Bind(image => IO.lift(() => image.Iter(publish)))).As()));
}

file sealed class DefinedEngine<TDefinition> : IDefined<RenderEngine> where TDefinition : IDefined<RendererDefinition> {
    public static RenderEngine Definition => TDefinition.Definition.Engine;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderRegistrations {
    private static readonly ConditionalWeakTable<HostSession, Type> s_following = [];

    public static Registration DefinedEffect<T>() where T : PostEffect, IEffectRegistration => Registration.Effect<T>(T.Prepare() >> Following);

    public static Registration Viewport<T>() where T : IDefined<RenderEngine>
        => Registration.Of(static plugIn => IO.lift(static () => T.Definition.Viewport.ToFin(Fault.Of(RhinoReason.Missing, typeof(ViewportMode))))
            .Bind(mode => mode.DrawsObjects && Native.Available
                ? new NativeViewportMode<T>().Register
                : Registration.Register(plugIn, Registration.DisplayMode<ViewportRendererInfo<T>>())).Scoped().Map(unit));

    private static IO<Unit> Following
        => IO.lift(static () => Session.Current).Bind(static session => when(s_following.TryAdd(session, typeof(EffectList)), EffectList.Following).As());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class RendererShell {
    public static (PlugInBody PlugIn, RenderBody Render) Render<TDefinition>(RenderPlugIn host, Seq<Registration> registered)
        where TDefinition : IDefined<RendererDefinition> {
        RendererDefinition definition = TDefinition.Definition;
        host.PerferBasicContent = definition.PreferBasicContent;
        PlugInBody plugIn = new(host, typeof(TDefinition).Assembly, definition,
            registered + definition.Engine.Viewport.Map(static _ => RenderRegistrations.Viewport<DefinedEngine<TDefinition>>()).ToSeq());
        return (plugIn, new RenderBody(definition, Session.For(typeof(TDefinition).Assembly).ThrowIfFail()));
    }
}
