using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Steps(Seq<Destination> Destinations, Bound<Key> Current, IO<Unit> Finished) : View.Component {
    public Func<Key, Fin<Unit>> Valid { get; init; } = static _ => unit;
    public Option<IO<Unit>> Cancelled { get; init; }

    public override View Build(BuildContext context) {
        Seq<Destination> sequence = toSeq(Destinations.DistinctBy(static step => step.Key)).Strict();
        Seq<Fin<Unit>> valid = sequence.Map(step => Valid(step.Key)).Strict();
        int reach = valid.TakeWhile(static outcome => outcome.IsSucc).Count;
        return Current.Value.Bind(key => sequence.Map(static step => step.Key).Position(key)).Match<View>(
            Some: at => new Flex(PhysicalAxis.Vertical,
                new Tabs(sequence.Map((step, index) => step with {
                    Enabled = step.Enabled && index <= reach,
                    Face = index < at && valid[index].IsSucc ? step.Face with { Progress = new Progress.Done() }
                        : step.Face with { Note = None, Section = (index + 1).ToString(context.Format.Culture) },
                }), Current) {
                    Ordered = false,
                    Removable = false,
                },
                Footer(at)) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            None: () => new Text(Fault.Of(SkiaReason.Missing, Current.Value.Map(static key => key.Identifier).IfNone(nameof(Steps))).Message) {
                Role = TypeRole.Note,
                Style = ElementStyle.None with { States = [StyleState.Refused] },
            });

        Flex Footer(int at) {
            Option<Destination> next = sequence.At(at + 1);
            Fin<Unit> passed = valid.Take(at + 1).Traverse(identity).As().Map(static _ => unit);
            return new(PhysicalAxis.Horizontal, [
                .. Cancelled.Map(cancel => Button("Cancel", cancel)).ToSeq(),
                .. at > 0 ? sequence.At(at - 1).Map(prior => Button("Back", Current.Write(EditPhase.Commit, prior.Key))).ToSeq() : [],
                Button(next.IsSome ? "Next" : "Done", next.Map(step => Current.Write(EditPhase.Commit, step.Key)).IfNone(Finished),
                    [StyleState.Primary], passed.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))),
            ]) {
                Align = UnitPoint.Trailing,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }

        Layers Button(string word, IO<Unit> run, HashSet<StyleState> states = default, Option<Error> refusal = default)
            => Buttons.Pressable([new Text(Readout.Words.Write(context.Format.Culture, word)) { VerticalAlignment = Fraction.Half }],
                refusal.IsSome ? None : Some<Interaction>(new Interaction.Press(_ => run)), Accessible.Refused(refusal), states) with { Key = new Key.Named(word).Under(Current.Key) };
    }
}
