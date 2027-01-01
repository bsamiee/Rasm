using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Steps(Seq<Destination> Destinations, Bound<Key> Current, IO<Unit> Finished) : View.Component {
    public Func<Key, Fin<Unit>> Valid { get; init; } = static _ => unit;
    public Option<IO<Unit>> Cancelled { get; init; }
    public Messages Messages { get; init => field = value | Readout.Words; } = Readout.Words;

    public override View Build(BuildContext context) {
        Seq<Destination> sequence = Destinations.Distinct(static step => step.Key).Strict();
        Seq<Fin<Unit>> valid = sequence.Map(step => Valid(step.Key)).Strict();
        int reach = valid.TakeWhile(static outcome => outcome.IsSucc).Count;
        return Current.Value.Bind(key => sequence.Map(static step => step.Key).Position(key)).Match<View>(
            Some: at => new Flex(PhysicalAxis.Vertical,
                new Tabs(sequence.Map((step, index) => step with {
                    Enabled = step.Enabled && index <= reach,
                    Face = index < at && valid[index].IsSucc ? step.Face with { Progress = new Progress.Done() }
                        : step.Face with { Note = None, Section = context.Format.Culture.Figure(index + 1) },
                }), Current) {
                    Ordered = false,
                    Removable = false,
                },
                Footer(at)) { Width = Sizing.Fill },
            None: () => new Text(Fault.Of(SkiaReason.Missing, Current.Value.Map(static key => key.Identifier).IfNone(nameof(Steps))).Message) {
                Role = TypeRole.Note,
                Style = ElementStyle.None with { States = [StyleState.Refused] },
            });

        Flex Footer(int at) {
            Option<Destination> next = sequence.At(at + 1);
            Fin<IO<Unit>> Move(Destination step) => Current.Settable && Current.Refused.IsNone && step.Enabled
                ? Current.Write(EditPhase.Commit, step.Key) : Current.Refused.IfNone(() => Fault.Of(EditingReason.ReadOnly, step.Key));
            Fin<Seq<Unit>> passed = valid.Take(at + 1).Traverse(identity).As();
            return new(PhysicalAxis.Horizontal, [
                .. Cancelled.Map(cancel => Offered("Cancel", cancel, Emphasis.Standard)).ToSeq(),
                .. at > 0 ? sequence.At(at - 1).Map(prior => Offered("Back", Move(prior), Emphasis.Standard)).ToSeq() : [],
                Offered(next.IsSome ? "Next" : "Done", passed.Bind(_ => next.Map(Move).IfNone(Finished)), Emphasis.Primary),
            ]) {
                Align = UnitPoint.Trailing,
                Width = Sizing.Fill,
            };
        }

        View Offered(string word, Fin<IO<Unit>> run, Emphasis emphasis)
            => (Row.Run<Unit>(Messages.Write(context.Format.Culture, word), _ => run) with { Key = new Key.Named(word).Under(Current.Key), Emphasis = emphasis }).Button();
    }
}
