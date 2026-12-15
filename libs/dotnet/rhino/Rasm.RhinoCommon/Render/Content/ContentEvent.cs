using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ContentText : uint {
    Name = (uint)rasm_rhino_content_text.name,
    Notes = (uint)rasm_rhino_content_text.notes,
    Tags = (uint)rasm_rhino_content_text.tags,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record ContentEvent {

    // --- [NATIVE]

    public sealed record TextChanged(Guid Content, Option<RhinoDoc> Document, ContentText Field, string Before, string After) : ContentEvent;

    public sealed record Selected(Seq<Guid> Contents, Seq<Guid> Editable, Guid Editor) : ContentEvent;

    public sealed record AutoDeletion(Guid Content, RhinoDoc Document, bool Entered) : ContentEvent;

    public sealed record AddedByUser(Seq<Guid> Contents, RhinoDoc Document, bool NameLoaded) : ContentEvent;

    public sealed record FilterChanged(RhinoDoc Document, Seq<Guid> ExcludedEngines) : ContentEvent;

    public sealed record BlossomBegan(Guid Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record BlossomEnded(Option<Guid> Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record GroupChanged(Guid Content, Option<RhinoDoc> Document, Guid Group, Guid Previous) : ContentEvent;

    public sealed record FactoryAdded(Guid ContentType, RenderContentKind Kind) : ContentEvent;

    public sealed record FactoriesAdded : ContentEvent;

    public sealed record FactoryDeleting(Guid ContentType, RenderContentKind Kind) : ContentEvent;

    public sealed record FactoryDeleted(RenderContentKind Kind) : ContentEvent;

    public sealed record DisplayUpdateBegan : ContentEvent;

    public sealed record DisplayUpdateEnded : ContentEvent;

    // --- [MANAGED]

    public sealed record Added(RenderContent Content, Option<RhinoDoc> Document, RenderContentChangeReason Reason) : ContentEvent;

    public sealed record Removing(RenderContent Content, Option<RhinoDoc> Document, RenderContentChangeReason Reason) : ContentEvent;

    public sealed record Removed(Guid Content, Option<RhinoDoc> Document, RenderContentChangeReason Reason) : ContentEvent;

    public sealed record Renamed(RenderContent Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record Replacing(RenderContent Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record Replaced(RenderContent Content, Option<RhinoDoc> Document) : ContentEvent;

    public sealed record Changed(
        RenderContent Content, Option<RhinoDoc> Document, RenderContent.ChangeContexts Context, Option<RenderContent> Before, Option<string> Field) : ContentEvent;

    public sealed record EnvironmentChosen(RenderSettings.EnvironmentUsage Usage, Option<Guid> Content, RhinoDoc Document) : ContentEvent;

    // --- [FAMILY]

    public static EventFamily<ContentEvent> Family { get; } = new(nameof(ContentEvent),
        static change => change switch {
            TextChanged { Document: var document } => Serial(document),
            AutoDeletion { Document: var document } => Some(document.RuntimeSerialNumber),
            AddedByUser { Document: var document } => Some(document.RuntimeSerialNumber),
            FilterChanged { Document: var document } => Some(document.RuntimeSerialNumber),
            BlossomBegan { Document: var document } => Serial(document),
            BlossomEnded { Document: var document } => Serial(document),
            GroupChanged { Document: var document } => Serial(document),
            Added { Document: var document } => Serial(document),
            Removing { Document: var document } => Serial(document),
            Removed { Document: var document } => Serial(document),
            Renamed { Document: var document } => Serial(document),
            Replacing { Document: var document } => Serial(document),
            Replaced { Document: var document } => Serial(document),
            Changed { Document: var document } => Serial(document),
            EnvironmentChosen { Document: var document } => Some(document.RuntimeSerialNumber),
            Selected or FactoryAdded or FactoriesAdded or FactoryDeleting or FactoryDeleted or DisplayUpdateBegan or DisplayUpdateEnded => Option<uint>.None,
        },
        EventRow<ContentEvent>.Of<TextChanged>(rasm_rhino_event_kind.content_text_changed,
            static raised => Some(new TextChanged(raised.Id, raised.Document, (ContentText)raised.Value, raised.Texts.First, raised.Texts.Second))),
        EventRow<ContentEvent>.Of<Selected>(rasm_rhino_event_kind.content_selection,
            static raised => Some(new Selected(raised.Ids.Take(raised.Split), raised.Ids.Skip(raised.Split), raised.Id))),
        EventRow<ContentEvent>.Of<AutoDeletion>(rasm_rhino_event_kind.content_auto_deletion,
            static raised => from document in raised.Document select new AutoDeletion(raised.Id, document, raised.Flag)),
        EventRow<ContentEvent>.Of<AddedByUser>(rasm_rhino_event_kind.content_added_by_user,
            static raised => from document in raised.Document select new AddedByUser(raised.Ids, document, raised.Flag)),
        EventRow<ContentEvent>.Of<FilterChanged>(rasm_rhino_event_kind.content_filter_changed,
            static raised => from document in raised.Document select new FilterChanged(document, raised.Ids)),
        EventRow<ContentEvent>.Of<BlossomBegan>(rasm_rhino_event_kind.content_blossom_begin, static raised => Some(new BlossomBegan(raised.Id, raised.Document))),
        EventRow<ContentEvent>.Of<BlossomEnded>(rasm_rhino_event_kind.content_blossom_end, static raised => Some(new BlossomEnded(Conversions.Present(raised.Id), raised.Document))),
        EventRow<ContentEvent>.Of<GroupChanged>(rasm_rhino_event_kind.content_group_id_changed,
            static raised => raised.Ids is [var grouped, var previous] ? Some(new GroupChanged(raised.Id, raised.Document, grouped, previous)) : None),
        EventRow<ContentEvent>.Of<FactoryAdded>(rasm_rhino_event_kind.factory_added, static raised => Some(new FactoryAdded(raised.Id, (RenderContentKind)raised.Value))),
        EventRow<ContentEvent>.Of<FactoriesAdded>(rasm_rhino_event_kind.all_factories_added, static _ => Some(new FactoriesAdded())),
        EventRow<ContentEvent>.Of<FactoryDeleting>(rasm_rhino_event_kind.factory_deleting, static raised => Some(new FactoryDeleting(raised.Id, (RenderContentKind)raised.Value))),
        EventRow<ContentEvent>.Of<FactoryDeleted>(rasm_rhino_event_kind.factory_deleted, static raised => Some(new FactoryDeleted((RenderContentKind)raised.Value))),
        EventRow<ContentEvent>.Of<DisplayUpdateBegan>(rasm_rhino_event_kind.display_update_begin, static _ => Some(new DisplayUpdateBegan())),
        EventRow<ContentEvent>.Of<DisplayUpdateEnded>(rasm_rhino_event_kind.display_update_ended, static _ => Some(new DisplayUpdateEnded())),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentAdded += h, static h => RenderContent.ContentAdded -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Added(content, Optional(args.Document), args.Reason)))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentDeleting += h, static h => RenderContent.ContentDeleting -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Removing(content, Optional(args.Document), args.Reason)))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentDeleted += h, static h => RenderContent.ContentDeleted -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Removed(content.Id, Optional(args.Document), args.Reason)))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentRenamed += h, static h => RenderContent.ContentRenamed -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Renamed(content, Optional(args.Document))))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentReplacing += h, static h => RenderContent.ContentReplacing -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Replacing(content, Optional(args.Document))))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentReplaced += h, static h => RenderContent.ContentReplaced -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Replaced(content, Optional(args.Document))))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Changed(content, Optional(args.Document), args.ChangeContext, Optional(args.OldContent), None)))
            + HostEvent.Of<RenderContentFieldChangedEventArgs>(static h => RenderContent.ContentFieldChanged += h, static h => RenderContent.ContentFieldChanged -= h)
                .Choose(static args => Optional(args.Content).Map(content => new Changed(content, Optional(args.Document), args.ChangeContext, Optional(args.OldContent), Some(args.FieldName))))),
        EventRow<ContentEvent>.Of(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
            .Choose(static args => Optional(args.Document).Map(document => new EnvironmentChosen(args.EnvironmentUsageEx, Optional(args.Content).Map(static content => content.Id), document)))));

    private static Option<uint> Serial(Option<RhinoDoc> document) => document.Map(static held => held.RuntimeSerialNumber);
}
