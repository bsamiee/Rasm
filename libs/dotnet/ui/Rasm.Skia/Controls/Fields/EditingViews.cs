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
using Rasm.Unicode;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldFrame(Bound Value, params Seq<View> Content) {
    internal Option<Key> Key { get; init; }
    internal bool Wraps { get; init; }
    internal Option<IO<Unit>> Cleared { get; init; }
    internal Seq<View> Actions { get; init; }
    internal Option<Func<View, View.Opening>> Opens { get; init; }
    internal StyleRole Role { get; init; } = StyleRole.Field;
    internal HashSet<StyleState> States { get; init; }
    internal StyleSheet Rules { get; init; } = StyleSheet.Empty;
    internal Behavior Behavior { get; init; } = Behavior.None;
    internal AccessibilityProperties Accessibility { get; init; } = AccessibilityProperties.Empty;

    internal View Drawn(CultureInfo culture) {
        Option<Func<View, View.Opening>> opens = Opens.Filter(_ => Value.Settable);
        View face = new View.Flex(PhysicalAxis.Horizontal,
            Content
            + Cleared.Filter(_ => Value.Settable).Map<View>(clear => Buttons.Dismiss(new Key.Named(nameof(Cleared)).Under(Value.Key),
                Readout.Words.Write(culture, "Value.Clear", ("field", Value.Name)), clear)).ToSeq()
            + Actions
            + opens.Map(static _ => CommandAppearance.Chevron(UnitPoint.Bottom, [StyleState.Changed])).ToSeq()) {
            Wraps = Wraps,
            Width = Sizing.Fill,
            Gap = Wraps ? Gap.Row : Gap.Cell,
            Align = UnitPoint.Center,
            Style = new(Role) { States = States.Union(Value.States).Union(Value.Settable ? [] : [StyleState.Borderless]), Rules = Rules },
        };
        View field = opens.Map<View>(open => open(face)).IfNone(face);
        return (field with {
            Key = Key,
            Width = Sizing.Fill,
            Behavior = Behavior with { Help = Behavior.Help || CommandAppearance.HelpTip(Value.Help) },
            Accessibility = Accessibility,
        }).Showing(Value);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditingViews {
    private static readonly StyleSheet s_hidden = new([(StyleRole.Handle, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Extent, new StyleLength())] })]);

    extension<T>(Content<T> content) where T : notnull {
        public HashSet<StyleState> States
            => content switch {
                Content<T>.Pending => [StyleState.Busy],
                Content<T>.Ready or Content<T>.Empty => [],
                Content<T>.Failed => [StyleState.Refused],
            };

        internal Option<string> Reason => content is Content<T>.Failed failed ? Some(failed.Error.Message) : content.Message;

        public View Drawn(Func<T, View> ready)
            => content switch {
                Content<T>.Pending pending => pending.Prior.Map(value => ready(value).WithState(StyleState.Busy))
                    .IfNone(() => new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))),
                Content<T>.Ready held => ready(held.Value),
                Content<T>.Empty or Content<T>.Failed => content.Reason.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).IfNone(static () => new View.Layers()) with {
                    Style = ElementStyle.None with { States = content.States },
                    Accessibility = new() { Role = AccessibilityRole.Status },
                },
            };
    }

    extension(Search search) {
        public Seq<Span> Marked(string text, CultureInfo culture) => search.Marked(text, [text], [], culture);

        public Seq<Span> Marked(string text, Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> under, CultureInfo culture) {
            Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> ranges = under
                + search.Ranges(text, culture).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()));
            Seq<int> characters = ranges.IsEmpty ? [] : TextBoundaries.Graphemes(text);
            Seq<(int Start, int End, Option<StyleRole> Role, HashSet<StyleState> States)> marks = ranges.Map(mark => {
                System.Range at = TextBoundaries.Covering(characters, mark.At);
                return (Start: at.Start.Value, End: at.End.Value, mark.Role, mark.States);
            }).Filter(static mark => mark.Start < mark.End).Strict();
            return marks.IsEmpty ? runs.Filter(static run => run.Text.Length > 0)
                : Span.Pieces(runs, marks.Bind(static mark => Seq(mark.Start, mark.End)))
                    .Map(piece => marks.Filter(mark => mark.Start <= piece.Start && mark.End >= piece.Start + piece.Span.Text.Length)
                        .Fold(piece.Span, static (held, mark) => held with {
                            Role = mark.Role.Map(role => held.Role.Map(role.Over).IfNone(role)) | held.Role,
                            States = held.States.Union(mark.States),
                        }));
        }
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
                Confirm = Some(measured.Confirmed),
            }) {
                Key = new Key.Named("Edit").Under(measured.Value.Key),
                Trigger = new Trigger.Typed { Scope = measured.Value.Key },
                Side = UnitPoint.Center,
                Accessibility = new AccessibilityProperties {
                    Role = AccessibilityRole.Button,
                    Label = Readout.Words.Write(measured.Format.Culture, "Value.Edit", ("field", measured.Value.Name)),
                    Value = measured.Text,
                }.Describing(measured.Value),
            } : measured.Reading;

        internal Seq<(Fraction Share, StyleRole Role)> Marked
            => (measured.Scale.Detents.Map(static mark => (mark.At, Role: StyleRole.Grid)) + measured.Neutral.Map(static at => (At: at, Role: StyleRole.Needle)).ToSeq())
                .Filter(mark => measured.Shows(mark.At)).Map(mark => (Share: measured.Scale.Share(mark.At), mark.Role)).Distinct().Strict();

        public Interaction.Drag<T> Drag(Func<double, Vector2> project, Func<Vector2, StepSize, double> place, params Seq<int> indices) {
            return new(measured.Value, Grips.Of<T>(Placed, (value, grip, modifiers) => Grips.Index(grip.Key).Bind(index => measured.Adjusted(value, index, (_, _) => place(grip.At, modifiers.StepSize)))) with {
                Adjusted = Some((T value, Key key, Adjustment change) => Grips.Index(key).Bind(index => change switch {
                    Adjustment.Step step => measured.Stepped(value, index, step.Count, step.StepSize),
                    Adjustment.End end => measured.Ended(value, index, end.Sign),
                    double number => measured.Assigned(value, index, number),
                })),
            }) {
                Detents = measured.Stops.Map(project).Distinct().Strict(),
                Face = (key, _) => new View.Layers { Accessibility = Grips.Index(key).Bind(index => measured.Spoken(index)).IfNone(AccessibilityProperties.Empty) },
            };

            Seq<Grip> Placed(T value) {
                Seq<double> numbers = measured.Numbers.Read(value).Strict();
                return (indices.IsEmpty ? toSeq(Range(0, numbers.Count)) : indices)
                    .Choose(index => numbers.At(index).Map(number => new Grip(Grips.Keyed(index), project(number)))).Strict();
            }
        }

        private Option<AccessibilityProperties> Spoken(int index)
            => from numbers in measured.Values
               from number in numbers.At(index)
               let limits = measured.Limits(numbers, index)
               select new AccessibilityProperties {
                   Role = AccessibilityRole.Slider,
                   Label = Numbered(measured.Value, measured.Format.Culture, index, numbers.Count),
                   Value = measured.Written(number),
                   Range = new AccessibilityRange(number, limits.Low, limits.High) {
                       SmallStep = measured.Reach(number, StepSize.Normal),
                       LargeStep = measured.Reach(number, StepSize.Coarse),
                   },
               }.Describing(measured.Value);
    }

    extension(Bound value) {
        internal View Unset(Option<string> placeholder) => value.Mixed ? Bound.Blank : new View.Text { Role = TypeRole.Body, MaxLines = 1, Placeholder = placeholder };
    }

    extension<T>(Bound<T> value) where T : notnull {
        internal View Tracked(View track, Seq<View> tools)
            => new View.Flex(PhysicalAxis.Horizontal, track.Grown().Cons(tools)) {
                Gap = Gap.Row,
                Style = StyleRole.Field,
                Width = Sizing.Fill,
                Accessibility = new() { Role = AccessibilityRole.Group },
            }.Showing(value);

        internal View Stopped<TStop>(Key key, View marker, Func<T, int, Option<TStop>> read, Func<T, int, TStop, T> write, Func<Bound<TStop>, View> editor) where TStop : notnull {
            View stop = marker with { Style = StyleRole.Stop };
            return Grips.Index(key).Filter(_ => value.Settable).Map<View>(index => new View.Opening(stop, () => editor(value.Focused(held => read(held, index), (held, next) => write(held, index, next)) with {
                Key = key.Under(value.Key),
            })) { Trigger = new Trigger.Secondary() }).IfNone(stop);
        }
    }

    extension<T>(Bound<Response<T>> response) where T : notnull {
        internal ChoiceField<ResponseBlend> Blending(Seq<ResponseBlend> offered, CultureInfo culture)
            => new(response.Focused(static held => Some(held.Blend), static (held, blend) => held with { Blend = blend }, new Domain<ResponseBlend>.Offered(offered)) with {
                Key = new Key.Named(nameof(Response<>.Blend)).Under(response.Key),
                Name = Readout.Words.Write(culture, "Curve.Blend"),
            });
    }

    extension<T>(Interaction.Drag<T> drag) where T : notnull {
        internal View.Grid Scrubbed(View caption, View entry, Option<View> help = default, Option<Key> shared = default)
            => new(new Tracks(Sizing.Content, Sizing.Fill) { Shared = shared }, Seq(
                new View.Layers(
                    caption is View.Text text ? text with { VerticalAlignment = Fraction.Half } : caption,
                    (drag with { Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)) }).Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal)).Grown()) {
                    Style = ElementStyle.None with { States = drag.Value.States.Union(drag.Value.Settable ? [] : [StyleState.Disabled]), Rules = s_hidden },
                    Behavior = Behavior.None with { Help = help },
                }, entry));

        internal Interaction.Drag<T> Speaking(Func<Key, Option<string>> value)
            => drag with {
                Face = (key, at) => {
                    View face = drag.Face(key, at);
                    return face with { Accessibility = new AccessibilityProperties { Value = value(key) }.Describing(drag.Value).Combine(face.Accessibility) };
                },
            };
    }

    internal static string Numbered(Bound bound, CultureInfo culture, int index, int count)
        => count <= 1 ? bound.Name : Readout.Words.Write(culture, "Value.Component", ("field", bound.Name), ("index", index + 1));
}
