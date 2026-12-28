using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ItemViews<T>(CollectionView<T> Collection, CollectionRows<T> Rows, OutlineRow<CollectionItem<T>> Row, CultureInfo Culture) where T : notnull {
    internal Item<T> Face => Row.Item.Face;

    internal Snapshot<T> Held { get; } = Collection.SnapshotOf([(Row.Item.Item, Row.Path)]);

    internal Key Label { get; } = Row.Key.Caption();

    internal Option<View> Picture => Face.Picture.Map(picture => LivePicture.Pictured(picture));

    internal Option<View> Toggle => Face.On.Map(on => Form.Control(on, Held).LabelledBy(Label));

    internal Option<View> Value => Face.Value.Map(value => Form.Control(value, Held).LabelledBy(Label));

    internal Option<View> Reading => Caption(Face.Reading, TypeRole.Value);

    internal Option<View> Note
        => Row.Item.Match.Bind(match => match.Explained(Collection.Asked, Culture, fact => Collection.Followed.Filter(_ => fact.Place.IsSome).Map(follow => follow(Row.Item.Item, fact))))
            || Caption(Face.Note, TypeRole.Note);

    internal Option<string> Help => Row.Item.Match.Map(match => match.Said(Culture)) || Face.Note;

    internal Option<View> Work => Face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Track = ValueTrack.Ring });

    internal Option<View> Body
        => Face.Body.IsEmpty ? None : Some<View>(new Form<T>(Held, Face.Body));

    internal Option<View> Removal
        => Collection.Removing(Row).Map(remove => Buttons.Dismiss(new Key.Named(nameof(Removal)).Under(Row.Key), Readout.Words.Write(Culture, "Item.Remove", ("item", Face.Name)), remove));

    internal Seq<Command<Unit>> Menu => Face.Actions.IsEmpty ? [] : Toolbar<T>.Listed(Face.Actions, Collection.Targets(Rows, Row));

    internal View Name(int lines = 1) {
        View written = new View.Text(Collection.Asked.Marked(Face.Name, Culture)) { Key = Label, Role = TypeRole.Label, MaxLines = lines };
        return Collection.Renamed.Map(rename => TextField.Inline(written, new Bound<string>(Row.Key, Face.Name, Some(Face.Name), edit => rename(Row.Item.Item, edit)) {
            Settable = true,
            Format = Collection.Items.Format,
        })).IfNone(written);
    }

    internal Option<View> Actions(bool primary = false)
        => Face.Actions.Filter(action => !primary || action.Emphasis == Emphasis.Primary).Strict() switch {
            { IsEmpty: true } => None,
            var actions => Some<View>(new View.Layers(Toolbar<T>.Horizontal(actions, Held)) { Style = StyleRole.Actions }),
        };

    internal HashSet<StyleState> Marks
        => (Face.Omitted, Face.Progress.Exists(static progress => progress is Progress.Failed)) switch {
            (true, true) => [StyleState.Muted, StyleState.Refused],
            (true, false) => [StyleState.Muted],
            (false, true) => [StyleState.Refused],
            (false, false) => [],
        };

    private static Option<View> Caption(Option<string> text, TypeRole role)
        => text.Map<View>(value => new View.Text(value) { Role = role, MaxLines = 1, Style = StyleRole.Caption });
}
