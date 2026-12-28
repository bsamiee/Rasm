using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldFrame(Bound Value, params Seq<View> Content) {
    internal Option<Key> Key { get; init; }
    internal bool Wraps { get; init; }
    internal Option<IO<Unit>> Cleared { get; init; }
    internal Seq<View> Actions { get; init; }
    internal Option<FieldList> Opens { get; init; }
    internal StyleRole Role { get; init; } = StyleRole.Field;
    internal HashSet<StyleState> States { get; init; }
    internal StyleSheet Rules { get; init; } = StyleSheet.Empty;
    internal Behavior Behavior { get; init; } = Behavior.None;
    internal Accessible Spoken { get; init; } = Accessible.Derived;

    internal View Drawn(CultureInfo culture) {
        Option<FieldList> opens = Opens.Filter(_ => Value.Settable);
        View face = new View.Flex(PhysicalAxis.Horizontal,
            Content
            + Cleared.Filter(_ => Value.Settable).Map<View>(clear => Buttons.Dismiss(new Key.Named(nameof(Cleared)).Under(Value.Key),
                Readout.Words.Write(culture, "Value.Clear", ("field", Value.Name)), clear)).ToSeq()
            + Actions
            + opens.Map<View>(static _ => new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }).ToSeq()) {
            Wraps = Wraps,
            Gap = Wraps ? Gap.Row : Gap.Cell,
            Align = UnitPoint.Center,
            Style = new(Role) { States = States.Union(Value.States).Union(Value.Settable ? [] : [StyleState.Borderless]), Rules = Rules },
        };
        View field = opens.Map<View>(list => new View.Opening(face with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }, list.All) { Matching = list.Matching }).IfNone(face);
        return (field with {
            Key = Key,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior with { Help = Behavior.Help || CommandAppearance.HelpTip(Value.Help) },
            Spoken = Spoken,
        }).Showing(Value);
    }
}

internal sealed record FieldList(Func<View> All) {
    internal Option<Func<string, Option<View>>> Matching { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditingViews {
    extension<T>(Content<T> content) where T : notnull {
        public HashSet<StyleState> States
            => content switch {
                Content<T>.Pending => [StyleState.Busy],
                Content<T>.Ready or Content<T>.Empty => [],
                Content<T>.Failed => [StyleState.Refused],
            };

        public View Drawn(Func<T, View> ready)
            => content switch {
                Content<T>.Pending pending => pending.Prior.Map(value => ready(value).WithState(StyleState.Busy))
                    .IfNone(() => new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))),
                Content<T>.Ready held => ready(held.Value),
                Content<T>.Empty or Content<T>.Failed => content.Message.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).IfNone(static () => new View.Layers()) with {
                    Style = ElementStyle.None with { States = content.States },
                    Spoken = Accessible.Derived with { Role = AccessRole.Status },
                },
            };
    }

    extension(Search search) {
        public Seq<Span> Marked(string text, CultureInfo culture) => search.Marked(text, [text], [], culture);

        internal Seq<Span> Marked(string text, Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> under, CultureInfo culture)
            => (under + search.Ranges(text, culture).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()))).Strict() switch {
                { IsEmpty: true } => runs.Filter(static run => run.Text.Length > 0),
                var marks => Span.Cut(runs, marks.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value)))
                    .Offsets(0, static (at, piece) => at + piece.Text.Length, (piece, at) => marks
                        .Filter(mark => mark.At.Start.Value <= at && mark.At.End.Value >= at + piece.Text.Length)
                        .Fold(piece, static (held, mark) => held with { Role = mark.Role | held.Role, States = held.States.Union(mark.States) })),
            };
    }

    extension<T>(Measurement<T> measured) where T : notnull {
        public View Reading
            => measured.Text.Map<View>(text => new View.Text(text) {
                Role = TypeRole.Value,
                MaxLines = 1,
                Style = measured.Value.Mixed ? new(StyleRole.Readout) { States = [StyleState.Mixed] } : ElementStyle.None,
            }).IfNone(Bound.Blank);

        public View Entry
            => measured.Value.Settable ? new View.Opening(measured.Reading, () => new TextField(measured.Typed) {
                Confirm = Some<Func<string, Option<string>, Fin<string>>>(measured.Confirmed),
            }) {
                Key = new Key.Named("Edit").Under(measured.Value.Key),
                Trigger = new Trigger.Typed { Scope = measured.Value.Key },
                Side = UnitPoint.Center,
                Spoken = (Accessible.Derived with {
                    Role = AccessRole.Button,
                    Label = Readout.Words.Write(measured.Format.Culture, "Value.Edit", ("field", measured.Value.Name)),
                    Value = measured.Text.Map<AccessValue>(static text => new AccessValue.Text(text)),
                }).Describing(measured.Value),
            } : measured.Reading;

        public Interaction.Drag<T> Drag(Func<double, Vector2> project, Func<Vector2, StepSize, double> place, params Seq<int> indices) {
            return new(measured.Value, Grips.Of<T>(Placed, (value, grip, modifiers) => Grips.Index(grip.Key).Bind(index => measured.Adjusted(value, index, (_, _) => place(grip.At, modifiers.StepSize)))) with {
                Adjusted = Some((T value, Key key, Adjustment change) => Grips.Index(key).Bind(index => change switch {
                    Adjustment.Step step => measured.Stepped(value, index, step.Count, step.StepSize),
                    Adjustment.End end => measured.Ended(value, index, end.Sign),
                    Adjustment.Number number => measured.Assigned(value, index, number.Value),
                })),
            }) {
                Fine = measured.Fine,
                Detents = measured.Stops.Map(project).Distinct().Strict(),
                Face = (key, _) => new View.Layers { Spoken = Grips.Index(key).Bind(index => measured.Spoken(index)).IfNone(Accessible.Derived) },
            };

            Seq<Grip> Placed(T value) {
                Seq<double> numbers = measured.Numbers.Read(value).Strict();
                return (indices.IsEmpty ? toSeq(Range(0, numbers.Count)) : indices)
                    .Choose(index => numbers.At(index).Map(number => new Grip(Grips.Keyed(index), project(number)))).Strict();
            }
        }

        internal Seq<(Fraction Share, StyleRole Role)> Marked
            => (measured.Scale.Landmarks.Map(static mark => (mark.At, Role: StyleRole.Grid)) + measured.Neutral.Map(static at => (At: at, Role: StyleRole.Needle)).ToSeq())
                .Filter(mark => measured.Shows(mark.At)).Map(mark => (Share: measured.Scale.Share(mark.At), mark.Role)).Distinct().Strict();

        private Option<Accessible> Spoken(int index)
            => from numbers in measured.Values
               from number in numbers.At(index)
               let limits = measured.Limits(numbers, index)
               select (Accessible.Derived with {
                   Role = AccessRole.Slider,
                   Label = Numbered(measured.Value, measured.Format.Culture, index, numbers.Count),
                   Value = Some<AccessValue>(new AccessValue.Ranged(number, limits.Low, limits.High) { Description = measured.Written(number) }),
                   Range = measured.Reach(number, StepSize.Normal).Map(step => new AccessRange(number, limits.Low, limits.High) {
                       SmallStep = step,
                       LargeStep = measured.Reach(number, StepSize.Coarse),
                   }),
               }).Describing(measured.Value);
    }

    internal static string Numbered(Bound bound, CultureInfo culture, int index, int count)
        => count <= 1 ? bound.Name : Readout.Words.Write(culture, "Value.Component", ("field", bound.Name), ("index", index + 1));
}

internal static class FieldGrips {
    private static readonly StyleSheet s_hidden = new([(StyleRole.Handle, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Extent, new StyleLength())] })]);

    internal static View Chevron(bool flipped)
        => new View.Layers { Style = new(StyleRole.Chevron) { Transform = flipped ? Some(SKMatrix.CreateScale(-1f, 1f)) : None } };

    internal static View.Grid Scrubbed<T>(Interaction.Drag<T> drag, View entry, Option<View> help = default, Option<Key> shared = default) where T : notnull
        => new(new Tracks(Sizing.Content, Sizing.Fill) { Shared = shared }, Seq(
            new View.Layers(
                new View.Text(drag.Value.Name) { Role = TypeRole.Label, MaxLines = 1, VerticalAlignment = Fraction.Half },
                (drag with { Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)) }).Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal)).Grown()) {
                Style = ElementStyle.None with { States = drag.Value.States.Union(drag.Value.Settable ? [] : [StyleState.Disabled]), Rules = s_hidden },
                Behavior = Behavior.None with { Help = help },
            }, entry));
}
