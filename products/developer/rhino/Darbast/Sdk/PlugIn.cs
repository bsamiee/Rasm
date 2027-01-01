#if RHINO_SHELL
using System;
#endif
using System.Collections.Generic;
using Rhino;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.UI;
#if RHINO_RENDER
using System.Drawing;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Controls;
#endif
#if !RHINO_SHELL
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.PlugIns;
#if RHINO_RENDER
using Rasm.RhinoCommon.Render;
#endif
#endif

namespace RhinoEntry;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#if RHINO_SHELL
public sealed class Extension :
#if RHINO_IMPORT
    FileImportPlugIn
#elif RHINO_EXPORT
    FileExportPlugIn
#elif RHINO_DIGITIZER
    DigitizerPlugIn
#elif RHINO_RENDER
    RenderPlugIn
#else
    PlugIn
#endif
{
    private readonly Body<PlugIn> _body = new();

    protected override string LocalPlugInName => _body.Get(this, Entry.Attach).Name() ?? base.LocalPlugInName;
    public override PlugInLoadTime LoadTime => _body.Get(this, Entry.Attach).LoadTime();
    public override bool AddToHelpMenu => _body.Get(this, Entry.Attach).HasHelp();

    public override object GetPlugInObject() => _body.Get(this, Entry.Attach).Published() ?? base.GetPlugInObject();
    public override bool IsTextureSupported(RenderTexture texture) => _body.Get(this, Entry.Attach).Supported(texture);
    public override bool DisplayHelp(nint windowHandle) => _body.Get(this, Entry.Attach).Help(windowHandle);
    protected override void ResetMessageBoxes() => _body.Get(this, Entry.Attach).Reset();

    protected override void OptionsDialogPages(List<OptionsDialogPage> pages) => _body.Get(this, Entry.Attach).Options(pages);
    protected override void DocumentPropertiesDialogPages(RhinoDoc doc, List<OptionsDialogPage> pages) => _body.Get(this, Entry.Attach).Properties(doc, pages);
    protected override void ObjectPropertiesPages(ObjectPropertiesPageCollection collection) => _body.Get(this, Entry.Attach).Objects(collection);

    protected override bool ShouldCallWriteDocument(FileWriteOptions options) => _body.Get(this, Entry.Attach).ShouldWrite(options);
    protected override void WriteDocument(RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options) => _body.Get(this, Entry.Attach).Write(doc, archive, options);
    protected override void ReadDocument(RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options) => _body.Get(this, Entry.Attach).Read(doc, archive, options);

    protected override void CreateCommands() { }

    protected override LoadReturnCode OnLoad(ref string errorMessage) {
        (LoadReturnCode result, errorMessage) = _body.Get(this, Entry.Attach).Load();
        return result;
    }

    protected override void OnShutdown() => _body.Get(this, Entry.Attach).Shutdown();

#if RHINO_IMPORT
    protected override FileTypeList AddFileTypes(FileReadOptions options) => _body.Get(this, Entry.Attach).Types(options);
    protected override bool ReadFile(string filename, int index, RhinoDoc doc, FileReadOptions options) => _body.Get(this, Entry.Attach).ReadFile(filename, index, doc, options);
#elif RHINO_EXPORT
    protected override bool ShouldDisplayOptionsDialog => _body.Get(this, Entry.Attach).HasDialog;

    protected override FileTypeList AddFileTypes(FileWriteOptions options) => _body.Get(this, Entry.Attach).Types(options);

    protected override WriteFileResult WriteFile(string filename, int index, RhinoDoc doc, FileWriteOptions options)
        => _body.Get(this, Entry.Attach).WriteFile(filename, index, doc, options);
#elif RHINO_DIGITIZER
    protected override UnitSystem DigitizerUnitSystem => _body.Get(this, Entry.Attach).Units;
    protected override double PointTolerance => _body.Get(this, Entry.Attach).Tolerance;

    protected override bool EnableDigitizer(bool enable) => _body.Get(this, Entry.Attach).Enable(enable);
#elif RHINO_RENDER
    protected override Guid[] SupportedChannels => _body.Get(this, Entry.Attach).Channels();
    protected override Guid InitialChannelToDisplay => _body.Get(this, Entry.Attach).Initial() ?? base.InitialChannelToDisplay;
    protected override bool SupportsEditProperties => _body.Get(this, Entry.Attach).CanEdit();

    protected override Result Render(RhinoDoc doc, RunMode mode, bool fastPreview) => _body.Get(this, Entry.Attach).Render(doc, mode, fastPreview);

    protected override Result RenderWindow(RhinoDoc doc, RunMode mode, bool fastPreview, RhinoView view, Rectangle rect, bool inWindow, bool blowup)
        => _body.Get(this, Entry.Attach).Window(doc, mode, fastPreview, view, rect, inWindow, blowup);

    protected override OptionsDialogPage RenderOptionsDialogPage(RhinoDoc doc) => _body.Get(this, Entry.Attach).Page(doc) ?? base.RenderOptionsDialogPage(doc);
    protected override bool SupportsFeature(RenderFeature feature) => _body.Get(this, Entry.Attach).Feature(feature);
    protected override void OnSetCurrent(bool current) => _body.Get(this, Entry.Attach).Current(current);
    protected override List<Rhino.FileIO.FileType> SupportedOutputTypes() => _body.Get(this, Entry.Attach).Output(base.SupportedOutputTypes());
    protected override string CustomChannelName(Guid id) => _body.Get(this, Entry.Attach).ChannelName(id);
    protected override IEnumerable<RenderContentSerializer> RenderContentSerializers() => _body.Get(this, Entry.Attach).Serializers();
    protected override bool AllowChooseContent(RenderContent content) => _body.Get(this, Entry.Attach).Choose(content);
    protected override List<Guid> UiContentTypes() => _body.Get(this, Entry.Attach).Content(base.UiContentTypes());
    protected override List<Guid> RenderSettingsSections() => _body.Get(this, Entry.Attach).Sections(base.RenderSettingsSections());

    protected override bool ShowDecalProperties(ref List<NamedValue> properties) {
        (bool shown, properties) = _body.Get(this, Entry.Attach).Decal(properties);
        return shown;
    }

    protected override void InitializeDecalProperties(ref List<NamedValue> properties) => properties = _body.Get(this, Entry.Attach).Initialize(properties);

    public override bool EnableAssignMaterialButton() => _body.Get(this, Entry.Attach).CanAssign();
    public override bool EnableEditMaterialButton(RhinoDoc doc, Material material) => _body.Get(this, Entry.Attach).CanChange(doc, material);
    public override bool EnableCreateMaterialButton() => _body.Get(this, Entry.Attach).CanCreate();
    public override bool OnAssignMaterial(nint parent, RhinoDoc doc, ref Material material) => Apply(_body.Get(this, Entry.Attach).Assign(parent, doc, material), ref material);
    public override bool OnEditMaterial(nint parent, RhinoDoc doc, ref Material material) => Apply(_body.Get(this, Entry.Attach).Edit(parent, doc, material), ref material);
    public override bool OnCreateMaterial(nint parent, RhinoDoc doc, ref Material material) => Apply(_body.Get(this, Entry.Attach).Create(parent, doc, material), ref material);

    public override void SunCustomSections(List<ICollapsibleSection> sections) => _body.Get(this, Entry.Attach).Sun(sections);
    public override void RenderSettingsCustomSections(List<ICollapsibleSection> sections) => _body.Get(this, Entry.Attach).Settings(sections);

    protected override void RegisterRenderPanels(RenderPanels panels) => _body.Get(this, Entry.Attach).Panels(panels);
    protected override void RegisterRenderTabs(RenderTabs tabs) => _body.Get(this, Entry.Attach).Tabs(tabs);
    protected override void RegisterCustomRenderSaveFileTypes(CustomRenderSaveFileTypes types) => _body.Get(this, Entry.Attach).Save(types);

    protected override PreviewRenderTypes PreviewRenderType() => _body.Get(this, Entry.Attach).PreviewType() ?? base.PreviewRenderType();
    protected override void CreatePreview(CreatePreviewEventArgs args) => _body.Get(this, Entry.Attach).Preview(args);
    protected override void CreateTexture2dPreview(CreateTexture2dPreviewEventArgs args) => _body.Get(this, Entry.Attach).TexturePreview(args);

    private static bool Apply((bool Pressed, Material Material) change, ref Material material) {
        material = change.Material;
        return change.Pressed;
    }
#endif

#if RHINO_IMPORT || RHINO_EXPORT
    protected override void DisplayOptionsDialog(nint parent, string description, string extension) => _body.Get(this, Entry.Attach).OptionsDialog(parent, description, extension);
#endif
}
#else
internal static class Declaration<TDefinition>
#if RHINO_IMPORT
    where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
    internal static (PlugInBody, Func<FileReadOptions, FileTypeList>, Action<nint, string, string>, Func<string, int, RhinoDoc, FileReadOptions, bool>) OpenBody(PlugIn host)
        => PlugInBody.Import<TDefinition>((FileImportPlugIn)host);
#elif RHINO_EXPORT
    where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
    internal static (PlugInBody, Func<FileWriteOptions, FileTypeList>, Action<nint, string, string>, bool, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult>) OpenBody(PlugIn host)
        => PlugInBody.Export<TDefinition>((FileExportPlugIn)host);
#elif RHINO_DIGITIZER
    where TDefinition : IDefined<DigitizerDefinition> {
    internal static (PlugInBody, UnitSystem, double, Func<bool, bool>) OpenBody(PlugIn host) => PlugInBody.Digitizer<TDefinition>((DigitizerPlugIn)host);
#elif RHINO_RENDER
    where TDefinition : IDefined<RendererDefinition> {
    internal static (PlugInBody, RenderBody) OpenBody(PlugIn host) => RendererShell.Render<TDefinition>((RenderPlugIn)host);
#else
    where TDefinition : IDefined<PlugInDefinition> {
    internal static PlugInBody OpenBody(PlugIn host) => PlugInBody.Of<TDefinition>(host);
#endif
}
#endif

public static class Entry {
    public static (
#if RHINO_IMPORT
        Func<FileReadOptions, FileTypeList> Types, Action<nint, string, string> OptionsDialog, Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile,
#elif RHINO_EXPORT
        Func<FileWriteOptions, FileTypeList> Types, Action<nint, string, string> OptionsDialog, bool HasDialog, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile,
#elif RHINO_DIGITIZER
        UnitSystem Units, double Tolerance, Func<bool, bool> Enable,
#elif RHINO_RENDER
        Func<RhinoDoc, RunMode, bool, Result> Render, Func<RhinoDoc, RunMode, bool, RhinoView, Rectangle, bool, bool, Result> Window,
        Func<RhinoDoc, OptionsDialogPage?> Page, Func<RenderPlugIn.RenderFeature, bool> Feature, Action<bool> Current,
        Func<IEnumerable<Rhino.FileIO.FileType>, List<Rhino.FileIO.FileType>> Output, Func<Guid[]> Channels, Func<Guid?> Initial, Func<Guid, string> ChannelName,
        Func<IEnumerable<RenderContentSerializer>> Serializers, Func<RenderContent, bool> Choose, Func<IEnumerable<Guid>, List<Guid>> Content,
        Func<IEnumerable<Guid>, List<Guid>> Sections, Func<bool> CanEdit, Func<IEnumerable<NamedValue>, (bool, List<NamedValue>)> Decal, Func<IEnumerable<NamedValue>?, List<NamedValue>> Initialize,
        Func<bool> CanAssign, Func<RhinoDoc, Material, bool> CanChange, Func<bool> CanCreate, Func<nint, RhinoDoc, Material, (bool, Material)> Assign,
        Func<nint, RhinoDoc, Material, (bool, Material)> Edit, Func<nint, RhinoDoc, Material, (bool, Material)> Create, Action<ICollection<ICollapsibleSection>> Sun,
        Action<ICollection<ICollapsibleSection>> Settings, Action<RenderPanels> Panels, Action<RenderTabs> Tabs, Action<CustomRenderSaveFileTypes> Save,
        Func<RenderPlugIn.PreviewRenderTypes?> PreviewType, Action<CreatePreviewEventArgs> Preview, Action<CreateTexture2dPreviewEventArgs> TexturePreview,
#endif
        Func<string?> Name, Func<object?> Published, Func<PlugInLoadTime> LoadTime, Func<RenderTexture, bool> Supported,
        Func<bool> HasHelp, Func<nint, bool> Help, Action Reset, Action<ICollection<OptionsDialogPage>> Options,
        Action<RhinoDoc, ICollection<OptionsDialogPage>> Properties, Action<ObjectPropertiesPageCollection> Objects,
        Func<FileWriteOptions, bool> ShouldWrite, Action<RhinoDoc, BinaryArchiveWriter, FileWriteOptions> Write,
        Action<RhinoDoc, BinaryArchiveReader, FileReadOptions> Read, Func<(LoadReturnCode, string)> Load, Action Shutdown) Attach(PlugIn host) {
#if RHINO_SHELL
        return Body.Invoke(host, Attach);
#else
#if RHINO_IMPORT
        var (body, types, dialog, read) = OpenBody(host);
        return (types, dialog, read,
#elif RHINO_EXPORT
        var (body, types, dialog, available, write) = OpenBody(host);
        return (types, dialog, available, write,
#elif RHINO_DIGITIZER
        var (body, units, tolerance, enable) = OpenBody(host);
        return (units, tolerance, enable,
#elif RHINO_RENDER
        var (body, renderer) = OpenBody(host);
        return (renderer.Render, renderer.RenderWindow, renderer.RenderOptionsDialogPage, renderer.SupportsFeature, renderer.OnSetCurrent,
            renderer.SupportedOutputTypes, renderer.SupportedChannels, () => renderer.InitialChannelToDisplay, renderer.CustomChannelName,
            renderer.RenderContentSerializers, renderer.AllowChooseContent, renderer.UiContentTypes, renderer.RenderSettingsSections, () => renderer.SupportsEditProperties,
            renderer.ShowDecalProperties, renderer.InitializeDecalProperties, () => renderer.EnableAssignMaterialButton, renderer.EnableEditMaterialButton,
            () => renderer.EnableCreateMaterialButton, renderer.OnAssignMaterial, renderer.OnEditMaterial, renderer.OnCreateMaterial, renderer.SunCustomSections,
            renderer.RenderSettingsCustomSections, renderer.RegisterRenderPanels, renderer.RegisterRenderTabs, renderer.RegisterCustomRenderSaveFileTypes,
            () => renderer.PreviewRenderType, renderer.CreatePreview, renderer.CreateTexture2dPreview,
#else
        PlugInBody body = OpenBody(host);
        return (
#endif
            () => body.LocalPlugInName, body.GetPlugInObject, () => body.LoadTime, body.IsTextureSupported, () => body.AddToHelpMenu,
            body.DisplayHelp, body.ResetMessageBoxes, body.OptionsDialogPages, body.DocumentPropertiesDialogPages, body.ObjectPropertiesPages,
            body.ShouldCallWriteDocument, body.WriteDocument, body.ReadDocument, body.OnLoad, body.OnShutdown);
#endif
    }
}
