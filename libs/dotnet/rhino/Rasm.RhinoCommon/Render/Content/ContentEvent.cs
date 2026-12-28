using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ContentText {
    Name = (int)rhino_content_text.name,
    Notes = (int)rhino_content_text.notes,
    Tags = (int)rhino_content_text.tags,
}

public closed record ContentEvent(Option<RhinoDoc> Document) {
    public sealed record TextChanged(Guid Content, Option<RhinoDoc> Document, ContentText Field, string Before, string After) : ContentEvent(Document);
    public sealed record Selected(Seq<Guid> Contents, Seq<Guid> Editable, Guid Editor, Option<RhinoDoc> Document) : ContentEvent(Document);
    public sealed record AutoDeletion(Guid Content, Option<RhinoDoc> Document, bool Entered) : ContentEvent(Document);
    public sealed record AddedByUser(Seq<Guid> Contents, Option<RhinoDoc> Document, bool NameLoaded) : ContentEvent(Document);
    public sealed record FilterChanged(Option<RhinoDoc> Document, Seq<Guid> ExcludedEngines) : ContentEvent(Document);
    public sealed record BlossomBegan(Guid Content, Option<RhinoDoc> Document) : ContentEvent(Document);
    public sealed record BlossomEnded(Option<Guid> Content, Option<RhinoDoc> Document) : ContentEvent(Document);
    public sealed record GroupChanged(Guid Content, Option<RhinoDoc> Document, Guid Group, Guid Previous) : ContentEvent(Document);
    public sealed record EnvironmentChosen(RenderSettings.EnvironmentUsage Usage, Option<Guid> Content, Option<RhinoDoc> Document) : ContentEvent(Document);
    public sealed record FactoryAdded(Guid ContentType, RenderContentKind Kind) : ContentEvent(Option<RhinoDoc>.None);
    public sealed record FactoriesAdded() : ContentEvent(Option<RhinoDoc>.None);
    public sealed record FactoryDeleting(Guid ContentType, RenderContentKind Kind) : ContentEvent(Option<RhinoDoc>.None);
    public sealed record FactoryDeleted(RenderContentKind Kind) : ContentEvent(Option<RhinoDoc>.None);
    public sealed record DisplayUpdateBegan() : ContentEvent(Option<RhinoDoc>.None);
    public sealed record DisplayUpdateEnded() : ContentEvent(Option<RhinoDoc>.None);

    // --- [REGISTRATION]

    public static EventFamily<ContentEvent> Family { get; } = new(nameof(ContentEvent),
        static change => change.Document.Map(static document => document.RuntimeSerialNumber),
        EventRow.Of<ContentEvent, TextChanged>(rhino_event_kind.content_text_changed, static raised => {
            (string before, string after) = raised.Texts;
            return Some(new TextChanged(raised.Id, raised.Document, (ContentText)raised.Value, before, after));
        }),
        EventRow.Of<ContentEvent, Selected>(rhino_event_kind.content_selection,
            static raised => Some(new Selected(raised.Ids.Take(raised.Split), raised.Ids.Skip(raised.Split), raised.Id, raised.Document))),
        EventRow.Of<ContentEvent, AutoDeletion>(rhino_event_kind.content_auto_deletion, static raised => Some(new AutoDeletion(raised.Id, raised.Document, raised.Flag))),
        EventRow.Of<ContentEvent, AddedByUser>(rhino_event_kind.content_added_by_user, static raised => Some(new AddedByUser(raised.Ids, raised.Document, raised.Flag))),
        EventRow.Of<ContentEvent, FilterChanged>(rhino_event_kind.content_filter_changed, static raised => Some(new FilterChanged(raised.Document, raised.Ids))),
        EventRow.Of<ContentEvent, BlossomBegan>(rhino_event_kind.content_blossom_begin, static raised => Some(new BlossomBegan(raised.Id, raised.Document))),
        EventRow.Of<ContentEvent, BlossomEnded>(rhino_event_kind.content_blossom_end,
            static raised => Some(new BlossomEnded(Conversions.Present(raised.Id), raised.Document))),
        EventRow.Of<ContentEvent, GroupChanged>(rhino_event_kind.content_group_id_changed,
            static raised => raised.Ids switch {
                [var grouped, var previous] => Some(new GroupChanged(raised.Id, raised.Document, grouped, previous)),
                _ => Option<GroupChanged>.None,
            }),
        EventRow.Of<ContentEvent, FactoryAdded>(rhino_event_kind.factory_added, static raised => Some(new FactoryAdded(raised.Id, (RenderContentKind)raised.Value))),
        EventRow.Of<ContentEvent, FactoriesAdded>(rhino_event_kind.all_factories_added, static _ => Some(new FactoriesAdded())),
        EventRow.Of<ContentEvent, FactoryDeleting>(rhino_event_kind.factory_deleting, static raised => Some(new FactoryDeleting(raised.Id, (RenderContentKind)raised.Value))),
        EventRow.Of<ContentEvent, FactoryDeleted>(rhino_event_kind.factory_deleted, static raised => Some(new FactoryDeleted((RenderContentKind)raised.Value))),
        EventRow.Of<ContentEvent, DisplayUpdateBegan>(rhino_event_kind.display_update_begin, static _ => Some(new DisplayUpdateBegan())),
        EventRow.Of<ContentEvent, DisplayUpdateEnded>(rhino_event_kind.display_update_ended, static _ => Some(new DisplayUpdateEnded())),
        EventRow.Of<ContentEvent, EnvironmentChosen>(
            HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
                .Choose(static args => Optional(args.Document).Match(
                    Some: static document => Seq(document),
                    None: () => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true)).Filter(document => {
                        using RenderSettings settings = document.RenderSettings;
                        return settings.RenderEnvironmentId(args.EnvironmentUsageEx, RenderSettings.EnvironmentPurpose.Standard) == Guid.Empty;
                    })).Map(document => new EnvironmentChosen(args.EnvironmentUsageEx, Optional(args.Content).Map(static content => content.Id), Some(document))))));
}
