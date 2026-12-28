using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Events;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderSetting {
    None = 0,
    Dithering = (int)rhino_rendering_info.dithering,
    CustomReflectiveEnvironment = (int)rhino_rendering_info.custom_reflective_environment,
    RhinoSettings = (int)rhino_rendering_info.rhino_settings,
    RenderChannels = (int)rhino_rendering_info.render_channels,
    SafeFrame = (int)rhino_rendering_info.safe_frame,
    GroundPlane = (int)rhino_rendering_info.ground_plane,
    Skylight = (int)rhino_rendering_info.skylight,
    Sun = (int)rhino_rendering_info.sun,
    BackgroundEnvironment = (int)rhino_rendering_info.background_environment,
    CustomSkylightEnvironment = (int)rhino_rendering_info.custom_skylight_environment,
    GammaLinearWorkflow = (int)rhino_rendering_info.gamma_linear_workflow,
    PostEffects = (int)rhino_rendering_info.post_effects,
}

public enum ContentText {
    Name = (int)rhino_content_text.name,
    Notes = (int)rhino_content_text.notes,
    Tags = (int)rhino_content_text.tags,
}

public enum RenderWindowChange { Channels, State, PostEffectProgress, Histogram, PostEffects }

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("What Rhino raises about rendering, a render window and the contents a render is made with. Off a Mac only `SettingsChanged`, `EnvironmentChosen`, `WindowCloned` and `ImageFilesChanged` are heard, and listening to another one fails")]
public static unsafe class RenderEvents {

    // --- [SETTINGS]

    [Description("Off a Mac the changes of dithering, environments, gamma and post effects are not heard")]
    public static DocumentEvent<(RhinoDoc Document, RenderSetting Setting)> SettingsChanged { get; } = NativeEvents.Of(rhino_event_flags.rendering_settings_changed,
            static raised => NativeEvents.Opened(raised->document).Map(document => (Document: document, Setting: (RenderSetting)raised->data.document.setting)),
            static change => Conversions.Serial(change.Document))
        | Monoid.combine(Seq(
                Changed(RenderSetting.RenderChannels, static h => RenderChannels.Changed += h, static h => RenderChannels.Changed -= h),
                Changed(RenderSetting.SafeFrame, static h => SafeFrame.Changed += h, static h => SafeFrame.Changed -= h),
                Changed(RenderSetting.GroundPlane, static h => GroundPlane.Changed += h, static h => GroundPlane.Changed -= h),
                Changed(RenderSetting.Skylight, static h => Skylight.Changed += h, static h => Skylight.Changed -= h),
                Changed(RenderSetting.Sun, static h => Sun.Changed += h, static h => Sun.Changed -= h)))
            .Documented(static change => Conversions.Serial(change.Document));

    public static DocumentEvent<RhinoDoc> RhinoSettingsChanged { get; } = Documented(rhino_event_flags.rhino_settings_changed);

    public static DocumentEvent<RhinoDoc> PostEffectSettingsChanged { get; } = Documented(rhino_event_flags.post_effect_settings_changed);

    public static HostEvent<Unit> PostEffectParameterChanged { get; } = NativeEvents.Of(rhino_event_flags.post_effect_param_changed, static _ => Some(unit));

    // --- [RENDERS]

    public static DocumentEvent<(Option<RhinoDoc> Document, Guid Session, bool Succeeded)> Finished { get; } = NativeEvents.Of(rhino_event_flags.rendering_finished,
        static raised => Some((Document: NativeEvents.Opened(raised->document), Session: raised->data.render.session, Succeeded: raised->data.render.succeeded)),
        static ended => Serial(ended.Document));

    [Description("True while a render engine works")]
    public static HostEvent<bool> EngineBusy { get; } = NativeEvents.Of(rhino_event_flags.render_engine_state_changed, static raised => Some(raised->data.render.busy));

    public static HostEvent<Unit> BakingCompleted { get; } = NativeEvents.Of(rhino_event_flags.asynchronous_baking_completed, static _ => Some(unit));

    public static HostEvent<ImageFileEventArgs> ImageFilesChanged { get; } =
        HostEvent.Of<ImageFileEventArgs>(static h => ImageFile.Saved += h, static h => ImageFile.Saved -= h)
        + HostEvent.Of<ImageFileEventArgs>(static h => ImageFile.Loaded += h, static h => ImageFile.Loaded -= h)
        + HostEvent.Of<ImageFileEventArgs>(static h => ImageFile.Deleted += h, static h => ImageFile.Deleted -= h);

    // --- [WINDOWS]

    public static HostEvent<RenderWindowClonedEventArgs> WindowCloned { get; } =
        HostEvent.Of<RenderWindowClonedEventArgs>(static h => RenderWindow.Cloned += h, static h => RenderWindow.Cloned -= h);

    [Description("Hears one kind of change in the window of a render session, whatever document it renders")]
    public static HostEvent<Unit> WindowChanged(Guid session, RenderWindowChange change)
        => NativeEvents.Of(change switch {
            RenderWindowChange.Channels => rhino_event_flags.render_window_channel,
            RenderWindowChange.State => rhino_event_flags.render_window_session_state,
            RenderWindowChange.PostEffectProgress => rhino_event_flags.render_window_post_effect_progress,
            RenderWindowChange.Histogram => rhino_event_flags.render_window_histogram,
            RenderWindowChange.PostEffects => rhino_event_flags.render_window_post_effect_on_off,
        }, static _ => Some(unit), subject: Some(session)).WithHeadless();

    // --- [CONTENTS]

    public static DocumentEvent<(Option<RhinoDoc> Document, Guid Content, ContentText Text, string Before, string After)> ContentTextChanged { get; } = NativeEvents.Of(
        rhino_event_flags.content_text_changed,
        static raised => Some((Document: NativeEvents.Opened(raised->document), Content: raised->data.content.content, Text: (ContentText)raised->data.content.text,
            Before: Native.Text(raised->data.content.before), After: Native.Text(raised->data.content.after))),
        static change => Serial(change.Document));

    [Description("Selection in a content editor, with those of the selected contents it can edit")]
    public static DocumentEvent<(Option<RhinoDoc> Document, Guid Editor, Seq<Guid> Contents, Seq<Guid> Editable)> ContentsSelected { get; } = NativeEvents.Of(
        rhino_event_flags.content_selection,
        static raised => Some((Document: NativeEvents.Opened(raised->document), Editor: raised->data.contents.editor,
            Contents: NativeEvents.Rows(raised->data.contents.contents, raised->data.contents.content_count),
            Editable: NativeEvents.Rows(raised->data.contents.editable, raised->data.contents.editable_count))),
        static change => Serial(change.Document));

    public static DocumentEvent<(Option<RhinoDoc> Document, Seq<Guid> Contents, bool NameLoaded)> ContentsAddedByUser { get; } = NativeEvents.Of(
        rhino_event_flags.content_added_by_user,
        static raised => Some((Document: NativeEvents.Opened(raised->document),
            Contents: NativeEvents.Rows(raised->data.contents.contents, raised->data.contents.content_count), NameLoaded: raised->data.contents.name_loaded)),
        static change => Serial(change.Document));

    [Description("A content Rhino deletes by itself lost its last use, or left that state with a first one. Content editors hide it in between")]
    public static DocumentEvent<(Option<RhinoDoc> Document, Guid Content, bool Entered)> ContentAutoDeletion { get; } = NativeEvents.Of(
        rhino_event_flags.content_auto_deletion,
        static raised => Some((Document: NativeEvents.Opened(raised->document), Content: raised->data.content.content, Entered: raised->data.content.entering)),
        static change => Serial(change.Document));

    public static DocumentEvent<(Option<RhinoDoc> Document, Seq<Guid> ExcludedEngines)> ContentFilterChanged { get; } = NativeEvents.Of(
        rhino_event_flags.content_filter_changed,
        static raised => Some((Document: NativeEvents.Opened(raised->document),
            ExcludedEngines: NativeEvents.Rows(raised->data.contents.excluded_engines, raised->data.contents.excluded_engine_count))),
        static change => Serial(change.Document));

    public static DocumentEvent<(Option<RhinoDoc> Document, Guid Content, Guid Group, Guid Previous)> ContentGroupChanged { get; } = NativeEvents.Of(
        rhino_event_flags.content_group_id_changed,
        static raised => Some((Document: NativeEvents.Opened(raised->document), Content: raised->data.content.content, Group: raised->data.content.group, Previous: raised->data.content.previous_group)),
        static change => Serial(change.Document));

    [Description("A material saved by Rhino 4 becomes a render material. `Began` is true before, with the old one. Afterwards the content is the new one, or none where it failed")]
    public static DocumentEvent<(Option<RhinoDoc> Document, Option<Guid> Content, bool Began)> MaterialBlossoming { get; } = NativeEvents.Of(
        rhino_event_flags.content_blossom_begin | rhino_event_flags.content_blossom_end,
        static raised => Some((Document: NativeEvents.Opened(raised->document), Content: Conversions.Present(raised->data.content.content), Began: raised->kind is rhino_event_flags.content_blossom_begin)),
        static change => Serial(change.Document));

    [Description("Raised for each document that shows the environment, where Rhino names none")]
    public static DocumentEvent<(RhinoDoc Document, RenderSettings.EnvironmentUsage Usage, Option<Guid> Content)> EnvironmentChosen { get; } =
        HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
            .Choose(static args => Optional(args.Document).Match(
                Some: static document => Seq(document),
                None: () => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true)).Filter(document => {
                    using RenderSettings settings = document.RenderSettings;
                    return settings.RenderEnvironmentId(args.EnvironmentUsageEx, RenderSettings.EnvironmentPurpose.Standard) == Guid.Empty;
                })).Map(document => (Document: document, Usage: args.EnvironmentUsageEx, Content: Optional(args.Content).Map(static content => content.Id))))
            .Documented(static change => Conversions.Serial(change.Document));

    public static DocumentEvent<(RhinoDoc Document, Guid Mapping)> TextureMappingsChanged { get; } = NativeEvents.Of(rhino_event_flags.texture_mapping_table_changed,
        static raised => NativeEvents.Opened(raised->document).Map(document => (Document: document, Mapping: raised->data.id)),
        static change => Conversions.Serial(change.Document));

    [Description("True as the display starts to follow changed contents, false once it has")]
    public static HostEvent<bool> DisplayUpdating { get; } = NativeEvents.Of(rhino_event_flags.display_update_begin | rhino_event_flags.display_update_ended,
        static raised => Some(raised->kind is rhino_event_flags.display_update_begin));

    // --- [FACTORIES]

    public static HostEvent<(Guid ContentType, RenderContentKind Kind)> FactoryAdded { get; } = NativeEvents.Of(rhino_event_flags.factory_added,
        static raised => Some((ContentType: raised->data.content.content_type, Kind: (RenderContentKind)raised->data.content.kind)));

    public static HostEvent<Unit> FactoriesAdded { get; } = NativeEvents.Of(rhino_event_flags.all_factories_added, static _ => Some(unit));

    public static HostEvent<(Guid ContentType, RenderContentKind Kind)> FactoryDeleting { get; } = NativeEvents.Of(rhino_event_flags.factory_deleting,
        static raised => Some((ContentType: raised->data.content.content_type, Kind: (RenderContentKind)raised->data.content.kind)));

    public static HostEvent<RenderContentKind> FactoryDeleted { get; } = NativeEvents.Of(rhino_event_flags.factory_deleted, static raised => Some((RenderContentKind)raised->data.content.kind));

    // --- [SOURCES]

    private static DocumentEvent<RhinoDoc> Documented(rhino_event_flags kind, [CallerMemberName] string label = "")
        => NativeEvents.Of(kind, static raised => NativeEvents.Opened(raised->document), static document => Conversions.Serial(document), label: label);

    private static Option<uint> Serial(Option<RhinoDoc> document) => document.Bind(static held => Conversions.Serial(held));

    private static HostEvent<(RhinoDoc Document, RenderSetting Setting)> Changed(
        RenderSetting setting, Action<EventHandler<RenderPropertyChangedEvent>> add, Action<EventHandler<RenderPropertyChangedEvent>> remove)
        => HostEvent.Of(add, remove, setting.ToString()).Choose(args => Optional(args.Document).Map(document => (Document: document, Setting: setting)));
}
