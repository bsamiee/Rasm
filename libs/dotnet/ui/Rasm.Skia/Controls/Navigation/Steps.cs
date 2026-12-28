using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Step(Key Key, string Title, View Content) {
    public Fin<Unit> Valid { get; init; } = unit;
    public Option<string> Summary { get; init; }
}

public sealed record Steps(Seq<Step> Pages, Bound<Key> Current, IO<Unit> Finished) : View.Component {
    public Option<IO<Unit>> Cancelled { get; init; }

    public override View Drawn(Context context) {
        Seq<Step> sequence = toSeq(Pages.DistinctBy(static page => page.Key)).Strict();
        HashMap<Key, (Step Page, int Index)> pages = Keyed.Index(sequence.Map(static (page, index) => (page.Key, (page, index))));
        int reach = sequence.TakeWhile(static page => page.Valid.IsSucc).Count;
        return Current.Value.Bind(pages.Find).Match<View>(
            Some: held => new Flex(PhysicalAxis.Vertical,
                new Tabs(sequence.Map(static page => page.Key), key => Marked(pages[key], held.Index), Current) {
                    Enabled = key => pages[key].Index <= reach,
                    Ordered = false,
                    Removable = false,
                    Content = Some<Func<Key, View>>(key => pages[key].Page.Content),
                },
                Footer(held.Index)) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            None: () => new Text(Fault.Of(SkiaReason.Missing, Current.Value.Map(static key => key.Identifier).IfNone(nameof(Step))).Message) {
                Role = TypeRole.Note,
                Style = ElementStyle.None with { States = [StyleState.Refused] },
            });

        Item<Key> Marked((Step Page, int Index) held, int at)
            => held.Index < at && held.Page.Valid.IsSucc
                ? new Item<Key>(held.Page.Title) { Note = held.Page.Summary, Progress = new Progress.Done() }
                : new Item<Key>(held.Page.Title) { Section = (held.Index + 1).ToString(context.Format.Culture) };

        Flex Footer(int at) {
            Option<Step> next = sequence.At(at + 1);
            Fin<Unit> valid = sequence.Take(at + 1).Traverse(static step => step.Valid).As().Map(static _ => unit);
            return new(PhysicalAxis.Horizontal, [
                .. Cancelled.Map(cancel => Button("Cancel", cancel)).ToSeq(),
                .. at > 0 ? sequence.At(at - 1).Map(prior => Button("Back", Current.Write(EditPhase.Commit, prior.Key))).ToSeq() : [],
                Button(next.IsSome ? "Next" : "Done", next.Map(step => Current.Write(EditPhase.Commit, step.Key)).IfNone(Finished),
                    [StyleState.Primary], valid.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))),
            ]) {
                Align = UnitPoint.Trailing,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }

        Layers Button(string word, IO<Unit> run, HashSet<StyleState> states = default, Option<Error> refusal = default)
            => Form.Pressable([new Text(Reading.Words.Write(context.Format.Culture, word)) { VerticalAlignment = Fraction.Half }],
                refusal.IsSome ? None : Some<Part>(new Part.Press(_ => run)), Reading.Refused(refusal), states) with { Key = new Key.Named(word).Under(Current.Key) };
    }
}
