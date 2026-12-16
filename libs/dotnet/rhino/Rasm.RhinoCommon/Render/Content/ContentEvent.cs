using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ContentText {
    Name = (int)rasm_rhino_content_text.name,
    Notes = (int)rasm_rhino_content_text.notes,
    Tags = (int)rasm_rhino_content_text.tags,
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
        static change => (change switch {
            TextChanged { Document: var document } => document,
            AutoDeletion { Document: var document } => Some(document),
            AddedByUser { Document: var document } => Some(document),
            FilterChanged { Document: var document } => Some(document),
            BlossomBegan { Document: var document } => document,
            BlossomEnded { Document: var document } => document,
            GroupChanged { Document: var document } => document,
            Added { Document: var document } => document,
            Removing { Document: var document } => document,
            Removed { Document: var document } => document,
            Renamed { Document: var document } => document,
            Replacing { Document: var document } => document,
            Replaced { Document: var document } => document,
            Changed { Document: var document } => document,
            EnvironmentChosen { Document: var document } => Some(document),
            Selected or FactoryAdded or FactoriesAdded or FactoryDeleting or FactoryDeleted or DisplayUpdateBegan or DisplayUpdateEnded => Option<RhinoDoc>.None,
        }).Map(static document => document.RuntimeSerialNumber),
        EventRow.Of<ContentEvent, TextChanged>(rasm_rhino_event_kind.content_text_changed,
            static raised => Some(new TextChanged(raised.Id, raised.Document, (ContentText)raised.Value, raised.Texts.First, raised.Texts.Second))),
        EventRow.Of<ContentEvent, Selected>(rasm_rhino_event_kind.content_selection,
            static raised => Some(new Selected(raised.Ids.Take(raised.Split), raised.Ids.Skip(raised.Split), raised.Id))),
        EventRow.Of<ContentEvent, AutoDeletion>(rasm_rhino_event_kind.content_auto_deletion,
            static raised => from document in raised.Document select new AutoDeletion(raised.Id, document, raised.Flag)),
        EventRow.Of<ContentEvent, AddedByUser>(rasm_rhino_event_kind.content_added_by_user,
            static raised => from document in raised.Document select new AddedByUser(raised.Ids, document, raised.Flag)),
        EventRow.Of<ContentEvent, FilterChanged>(rasm_rhino_event_kind.content_filter_changed,
            static raised => from document in raised.Document select new FilterChanged(document, raised.Ids)),
        EventRow.Of<ContentEvent, BlossomBegan>(rasm_rhino_event_kind.content_blossom_begin, static raised => Some(new BlossomBegan(raised.Id, raised.Document))),
        EventRow.Of<ContentEvent, BlossomEnded>(rasm_rhino_event_kind.content_blossom_end,
            static raised => Some(new BlossomEnded(Conversions.Present(raised.Id), raised.Document))),
        EventRow.Of<ContentEvent, GroupChanged>(rasm_rhino_event_kind.content_group_id_changed,
            static raised => raised.Ids switch {
                [var grouped, var previous] => Some(new GroupChanged(raised.Id, raised.Document, grouped, previous)),
                _ => Option<GroupChanged>.None,
            }),
        EventRow.Of<ContentEvent, FactoryAdded>(rasm_rhino_event_kind.factory_added, static raised => Some(new FactoryAdded(raised.Id, (RenderContentKind)raised.Value))),
        EventRow.Of<ContentEvent, FactoriesAdded>(rasm_rhino_event_kind.all_factories_added, static _ => Some(new FactoriesAdded())),
        EventRow.Of<ContentEvent, FactoryDeleting>(rasm_rhino_event_kind.factory_deleting, static raised => Some(new FactoryDeleting(raised.Id, (RenderContentKind)raised.Value))),
        EventRow.Of<ContentEvent, FactoryDeleted>(rasm_rhino_event_kind.factory_deleted, static raised => Some(new FactoryDeleted((RenderContentKind)raised.Value))),
        EventRow.Of<ContentEvent, DisplayUpdateBegan>(rasm_rhino_event_kind.display_update_begin, static _ => Some(new DisplayUpdateBegan())),
        EventRow.Of<ContentEvent, DisplayUpdateEnded>(rasm_rhino_event_kind.display_update_ended, static _ => Some(new DisplayUpdateEnded())),
        EventRow.Of<ContentEvent, Added>(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentAdded += h, static h => RenderContent.ContentAdded -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Added(content, Optional(args.Document), args.Reason)))),
        EventRow.Of<ContentEvent, Removing>(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentDeleting += h, static h => RenderContent.ContentDeleting -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Removing(content, Optional(args.Document), args.Reason)))),
        EventRow.Of<ContentEvent, Removed>(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentDeleted += h, static h => RenderContent.ContentDeleted -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Removed(content.Id, Optional(args.Document), args.Reason)))),
        EventRow.Of<ContentEvent, Renamed>(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentRenamed += h, static h => RenderContent.ContentRenamed -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Renamed(content, Optional(args.Document))))),
        EventRow.Of<ContentEvent, Replacing>(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentReplacing += h, static h => RenderContent.ContentReplacing -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Replacing(content, Optional(args.Document))))),
        EventRow.Of<ContentEvent, Replaced>(HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentReplaced += h, static h => RenderContent.ContentReplaced -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Replaced(content, Optional(args.Document))))),
        EventRow.Of<ContentEvent, Changed>(HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
            .Choose(static args => Optional(args.Content).Map(content => new Changed(content, Optional(args.Document), args.ChangeContext, Optional(args.OldContent), None)))
            + HostEvent.Of<RenderContentFieldChangedEventArgs>(static h => RenderContent.ContentFieldChanged += h, static h => RenderContent.ContentFieldChanged -= h)
                .Choose(static args => Optional(args.Content)
                    .Map(content => new Changed(content, Optional(args.Document), args.ChangeContext, Optional(args.OldContent), Some(args.FieldName))))),
        EventRow.Of<ContentEvent, EnvironmentChosen>(
            HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
                .Choose(static args => Optional(args.Document)
                    .Map(document => new EnvironmentChosen(args.EnvironmentUsageEx, Optional(args.Content).Map(static content => content.Id), document)))));
}
