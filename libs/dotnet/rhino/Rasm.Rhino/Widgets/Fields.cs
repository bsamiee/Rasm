using System.Globalization;
using Rasm.Rhino.Display;
using Rasm.Rhino.UI;
using Rasm.Rhino.UI.Numeric;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fields {

    // --- [PLACES]

    private static readonly Plane Screen = Plane.WorldXY;

    private const double Inset = 8d;

    private static Place Middle(CellSize cell, Scalar from, Scalar to) => new((from + to) * 0.5d, cell.Height * 0.5d, 0d);

    private static Part Grip(CellSize cell, Drag drag) => Handles.Grip(drag) with { Primitives = [new Primitive.Path(new Place(0d, cell.Height * 0.5d, 0d))] };

    private static Scalar Fraction(Parameter value) =>
        (value.Measure.Components[0].Visible, value.Measure.Components[0].Range.Scale) switch {
            var (visible, scale) => (scale == NumberScale.Logarithmic ? (value[0] / visible.T0).Logarithm(visible.T1 / visible.T0) : (value[0] - visible.T0) / visible.Length).Least(1d).Most(0d),
        };

    // --- [NUMBERS]

    public static PanelField Bar(Parameter value) =>
        Gauge(value, cell => new PartInput.Hold(new Motion.Translate(value, Screen, Axes.X) { Spans = [(0d, cell.Width)] }));

    public static PanelField Meter(Parameter value) => Gauge(value, static _ => new PartInput.Passive());

    public static PanelField Stepper<T>(WidgetState<T> state, string caption, Measure<double> measure, Func<T, double> get, Func<T, double, Fin<T>> set) =>
        (Value: state.Parameter(caption, measure, get, set), Range: measure.Components[0].Range) switch {
            var (value, range) => new PanelField.Drawn(cell =>
                Step(cell, 0d, "−", state.Press(held => set(held, range.Stepped(get(held), -1d))))
                + new Part(cell.Outline(cell.Height, cell.Width - cell.Height)) {
                    Role = WidgetRole.Track, Step = Some<Parameter>(value),
                    Input = new PartInput.Hold(new Motion.Translate(value, Screen, Axes.X) { Spans = [(cell.Height, cell.Width - cell.Height)] }),
                }
                + new Part(new Primitive.Label(value, Middle(cell, cell.Height, cell.Width - cell.Height))) { Role = WidgetRole.Caption }
                + Step(cell, cell.Width - cell.Height, "+", state.Press(held => set(held, range.Stepped(get(held), 1d))))),
        };

    public static Seq<PanelRow> Components(Parameter value, int columns) =>
        toSeq(Enumerable.Range(0, value.Measure.Components.Count).Chunk(columns)).Map(row => new PanelRow(toSeq(row).Map(at => Bar(value.Slice(at, 1)))));

    private static PanelField.Drawn Gauge(Parameter value, Func<CellSize, PartInput> input) =>
        new PanelField.Drawn(cell =>
            new Part(cell.Outline(0d, cell.Width)) { Role = WidgetRole.Track, Input = input(cell) }
            + new Part(cell.Outline(0d, cell.Width * Fraction(value))) { Role = WidgetRole.Span }
            + new Part(new Primitive.Label(value, Middle(cell, 0d, cell.Width))) { Role = WidgetRole.Caption });

    private static Part Step(CellSize cell, Scalar at, Reading caption, StateEdit run) =>
        new(cell.Outline(at, at + cell.Height), new Primitive.Label(caption, Middle(cell, at, at + cell.Height))) { Role = WidgetRole.Button, Input = new PartInput.Press(run) };

    // --- [ANGLES]

    public static PanelField Knob(Parameter angle) =>
        new PanelField.Drawn(cell => (Center: new Place(cell.Width * 0.5d, cell.Height * 0.5d, 0d), Outer: cell.Width.Least(cell.Height) * 0.45d, Sweep: angle.Measure.Components[0].Visible) switch {
            var (center, outer, sweep) => new Motion.Turn(angle, Screen) { Origin = Some(center) } switch {
                var turn =>
                    new Part(new Primitive.Sector(Screen, outer * 0.7d, outer, sweep.T0, sweep.T1) { Origin = Some(center) }) { Role = WidgetRole.Track, Input = new PartInput.Hold(turn) }
                    + new Part(new Primitive.Sector(Screen, outer * 0.7d, outer, sweep.T0, angle[0]) { Origin = Some(center) }) { Role = WidgetRole.Span }
                    + new Part(new Primitive.Path(new Place(center.X + (outer * 0.85d), center.Y, 0d))) { Role = WidgetRole.Handle, Motions = [turn], Input = new PartInput.Hold(turn) }
                    + new Part(new Primitive.Label(angle, center)) { Role = WidgetRole.Caption },
            },
        });

    // --- [CHOICES]

    public static PanelField Segments(Parameter choice) =>
        new PanelField.Drawn(cell => Choices(choice) switch {
            var items => (cell.Width / items.Count) switch {
                var width => Grouped(items.Map((item, index) =>
                    new Part(cell.Outline(width * index, width * (index + 1)), new Primitive.Label(item.Label, Middle(cell, width * index, width * (index + 1)))) {
                        Role = WidgetRole.Segment, Input = new PartInput.Choose(choice, item.Value),
                    })),
            },
        });

    public static PanelField Check(Parameter flag) =>
        new PanelField.Drawn(cell => Choices(flag) switch {
            var states => Grouped(states.Map((state, index) =>
                new Part(Box(cell, index, states.Count)) {
                    Role = index is 0 ? WidgetRole.Field : WidgetRole.Span,
                    Input = new PartInput.Choose(flag, states[(index + 1) % states.Count].Value),
                    Shown = Some(flag[0].Is(state.Value)),
                })),
        });

    public static PanelField Radio(Parameter choice) =>
        new PanelField.Drawn(cell => Choices(choice) switch {
            var items => (cell.Width / items.Count) switch {
                var width => Grouped(items.Map((item, index) => Seq(
                    new Part(new Primitive.Path(new Place((width * index) + (cell.Height * 0.5d), cell.Height * 0.5d, 0d))) {
                        Role = WidgetRole.Handle, Look = Handles.Dot, Input = new PartInput.Choose(choice, item.Value),
                    },
                    new Part(new Primitive.Label(item.Label, new Place((width * index) + cell.Height, cell.Height * 0.5d, 0d)) { Horizontal = TextHorizontalAlignment.Left }) {
                        Role = WidgetRole.Caption, Input = new PartInput.Choose(choice, item.Value),
                    })).Bind(static parts => parts)),
            },
        });

    public static Widget Radial(Parameter choice, Place at, Scalar radius, Scalar shown) =>
        (Items: Choices(choice), Inner: radius * 0.37d) switch {
            var (items, inner) => (Math.Tau / items.Count) switch {
                var sweep => Grouped(items.Map((item, index) =>
                    new Part(
                        new Primitive.Sector(Screen, inner, radius, (index - 0.5d) * sweep, (index + 0.5d) * sweep),
                        new Primitive.Label(item.Label, Place.Polar(Screen, (inner + radius) * 0.5d, index * sweep))) {
                        Role = WidgetRole.Segment, Frame = new PartFrame.Facing(at), Input = new PartInput.Choose(choice, item.Value), Shown = Some(shown),
                    })),
            },
        };

    public static PanelRow Search<T, A>(WidgetState<T> state, string caption, Seq<A> items, Func<A, string> label, Func<T, string> filter, Func<T, string, Fin<T>> filtered, Func<T, A> get, Func<T, A, Fin<T>> set)
        where A : notnull =>
        (Query: filter(state.Value), Chosen: get(state.Value)) switch {
            var (query, chosen) => new(
                new PanelField.Entry(query, state.Entry(filtered)) { Placeholder = Some(caption) },
                new PanelField.List(state.Parameter(caption, Measures.Choice(items.Filter(item => item.Equals(chosen) || label(item).Contains(query, StringComparison.OrdinalIgnoreCase)), label), get, set))),
        };

    private static Seq<(double Value, Reading Label)> Choices(Parameter choice) =>
        choice.Measure.Components[0] switch {
            { Format: ValueFormat.Item { Labels: var labels } } => labels.Map(static (label, index) => ((double)index, (Reading)label)),
            var component => component.Range.Step.ToSeq()
                .Bind(step => component.Range.Origin.IfNone(component.Range.Low) switch {
                    var origin => (origin + (Math.Ceiling((component.Range.Low - origin) / step) * step)) switch {
                        var first => toSeq(Enumerable.Range(0, (int)Math.Floor((component.Range.High - first) / step) + 1)).Map(count => first + (count * step)),
                    },
                })
                .Map(value => (value, new Reading(new ReadingRun.Value(value, component.Format)))),
        };

    private static Widget Grouped(Seq<Part> parts) =>
        parts.Head.Match(Some: first => parts.Tail.Fold((Widget)first, (held, part) => held + (part with { Group = Some(first) })), None: static () => Widget.Empty);

    private static Seq<Primitive> Box(CellSize cell, int state, int count) =>
        cell.Outline(0d, cell.Height).Cons(
            state is 0 ? Seq<Primitive>()
            : state == count - 1 ? Seq<Primitive>(new Primitive.Path(new Place(cell.Height * 0.25d, cell.Height * 0.5d, 0d), new Place(cell.Height * 0.45d, cell.Height * 0.7d, 0d), new Place(cell.Height * 0.75d, cell.Height * 0.3d, 0d)))
            : Seq<Primitive>(new Primitive.Path(new Place(cell.Height * 0.25d, cell.Height * 0.5d, 0d), new Place(cell.Height * 0.75d, cell.Height * 0.5d, 0d))));

    // --- [DATES]

    public static PanelRow Date<T>(WidgetState<T> state, string caption, CultureInfo culture, Func<T, DateOnly> get, Func<T, DateOnly, Fin<T>> set) =>
        new(
            new PanelField.List(state.Parameter($"{caption} day", Measures.Choice(toSeq(Enumerable.Range(1, 31)), day => day.ToString(culture)),
                held => get(held).Day, (held, day) => set(held, Dated(get(held).Year, get(held).Month, day)))),
            new PanelField.List(state.Parameter($"{caption} month", Measures.Choice(toSeq(Enumerable.Range(1, 12)), culture.DateTimeFormat.GetAbbreviatedMonthName),
                held => get(held).Month, (held, month) => set(held, Dated(get(held).Year, month, get(held).Day)))),
            Stepper(state, $"{caption} year", Measures.Number(new NumberRange(1d, 9999d) { Step = 1d, Decimals = 0 }, new ValueFormat.Number()),
                held => get(held).Year, (held, year) => set(held, Dated((int)year, get(held).Month, get(held).Day))));

    private static DateOnly Dated(int year, int month, int day) => new(year, month, int.Min(day, DateTime.DaysInMonth(year, month)));

    // --- [GROUPS]

    public static Seq<PanelRow> Accordion(Parameter open, Reading caption, Seq<PanelRow> body) =>
        new PanelRow(new PanelField.Drawn(cell => Choices(open) switch {
            var states => Grouped(states.Map((state, index) =>
                new Part(cell.Outline(0d, cell.Width), Chevron(cell, index), new Primitive.Label(caption, new Place(cell.Height, cell.Height * 0.5d, 0d)) { Horizontal = TextHorizontalAlignment.Left }) {
                    Role = WidgetRole.Button, Input = new PartInput.Choose(open, states[(index + 1) % states.Count].Value), Shown = Some(open[0].Is(state.Value)),
                })),
        })).Cons(
                body.Map(row => row with { Shown = Some(row.Shown.Map(shown => shown * open[0].Is(1d)).IfNone(open[0].Is(1d))) }));

    public static Seq<PanelRow> Table<T, R>(
        WidgetState<T> state, Seq<(string Caption, Func<R, IComparable> Key, Func<WidgetState<R>, PanelField> Cell)> columns,
        Func<T, Seq<R>> get, Func<T, Seq<R>, Fin<T>> set, Func<T, int> sorted, Func<T, int, Fin<T>> sort) =>
        new PanelRow(Segments(state.Parameter("Sort", Measures.Choice(toSeq(Enumerable.Range(0, columns.Count)), index => columns[index].Caption), sorted, sort))).Cons(
            toSeq(state.Items(get, set).Zip(get(state.Value)).OrderBy(row => columns[sorted(state.Value)].Key(row.Second)))
                .Map(row => new PanelRow(columns.Map(column => column.Cell(row.First)))));

    private static Primitive.Path Chevron(CellSize cell, int open) =>
        open is 0
            ? new(new Place(cell.Height * 0.35d, cell.Height * 0.25d, 0d), new Place(cell.Height * 0.6d, cell.Height * 0.5d, 0d), new Place(cell.Height * 0.35d, cell.Height * 0.75d, 0d))
            : new(new Place(cell.Height * 0.25d, cell.Height * 0.35d, 0d), new Place(cell.Height * 0.5d, cell.Height * 0.6d, 0d), new Place(cell.Height * 0.75d, cell.Height * 0.35d, 0d));

    // --- [ACTIONS]

    public static PanelField Action(Reading caption, PartInput input) =>
        new PanelField.Drawn(cell => new Part(cell.Outline(0d, cell.Width), new Primitive.Label(caption, Middle(cell, 0d, cell.Width))) { Role = WidgetRole.Button, Input = input });

    public static PanelField Icon(DisplayImage image, PartInput input) =>
        new PanelField.Drawn(cell => (cell.Height * 0.7d) switch {
            var side => new Part(cell.Outline(0d, cell.Width), new Primitive.Image(image, Middle(cell, 0d, cell.Width), side, side)) { Role = WidgetRole.Button, Input = input },
        });

    // --- [TEXT]

    public static PanelField Note<T>(WidgetState<T> state, LocalizeStringPair caption, Func<T, string> get, Func<T, string, Fin<T>> set) =>
        state.Run(value => HostDialogs.ShowEditBox(caption, caption, get(value), multiline: true).Bind(text => IO.lift(set(value, text)))) switch {
            var edit => new PanelField.Drawn(cell =>
                new Part(cell.Outline(0d, cell.Width), new Primitive.Label(get(state.Value), new Place(Inset, Inset, 0d)) { Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Top }) {
                    Role = WidgetRole.Field, Input = new PartInput.Press(edit),
                }),
        };

    // --- [COLORS]

    public static PanelField Swatch(Parameter<Unicolour> color) =>
        new PanelField.Drawn(cell => new Motion.Translate(color.Slice(0, 1), Screen, Axes.X) { Spans = [(cell.Height, cell.Width)] } switch {
            var hue =>
                new Part(cell.Outline(0d, cell.Height)) { Role = WidgetRole.Field, Look = new WidgetLook { Fill = Some(WidgetPaint.Of(color)) } }
                + new Part(cell.Outline(cell.Height, cell.Width) with {
                    Fill = new Gradient(new Place(cell.Height, 0d, 0d), new Place(cell.Width, 0d, 0d), GradientType.Linear,
                        toSeq(Enumerable.Range(0, 7)).Map(sixth => new GradientStop(sixth / 6d, new WidgetPaint.Hsv(sixth * Math.Tau / 6d, color[1], color[2], 1d)))),
                }) { Role = WidgetRole.Track, Input = new PartInput.Hold(hue) }
                + Grip(cell, hue),
        });

    public static PanelField Gradient(Seq<GradientStop> stops) =>
        new PanelField.Drawn(cell =>
            new Part(cell.Outline(0d, cell.Width) with { Fill = new Gradient(new Place(0d, 0d, 0d), new Place(cell.Width, 0d, 0d), GradientType.Linear, stops) }) { Role = WidgetRole.Track }
            + stops.Choose(stop => stop.Position is Scalar.Read { Kind: RasmRhinoOperationKind.Component, Of: var parameter, At: var at }
                    ? Some(Grip(cell, new Motion.Translate(parameter.Slice(at, 1), Screen, Axes.X) { Spans = [(0d, cell.Width)] }) with {
                        Look = new WidgetLook { Fill = Some(stop.Color.Match(Left: static binding => (WidgetPaint)binding, Right: static hsv => hsv)) },
                        Secondary = stop.Removed,
                    })
                    : None)
                .Fold(Widget.Empty, static (held, next) => held + next));

    private const int Hues = 24;

    public static PanelField Wheel(Parameter<Unicolour> color) =>
        new PanelField.Drawn(cell => (Center: new Place(cell.Height * 0.5d, cell.Height * 0.5d, 0d), Outer: cell.Height * 0.5d, Left: cell.Height + Inset) switch {
            var (center, outer, left) => (Hue: new Motion.Turn(color.Slice(0, 1), Screen) { Origin = Some(center) },
                                          Field: new Motion.Translate(color.Slice(1, 2), Screen, Axes.XY) { Spans = [(left, cell.Width), (cell.Height, 0d)] }) switch {
                                              var (hue, field) =>
                                                  toSeq(Enumerable.Range(0, Hues)).Map(at => (Widget)new Part(new Primitive.Sector(Screen, outer * 0.75d, outer, at * Math.Tau / Hues, (at + 1) * Math.Tau / Hues) { Origin = Some(center) }) {
                                                      Role = WidgetRole.Track, Look = new WidgetLook { Fill = Some<WidgetPaint>(new WidgetPaint.Hsv((at + 0.5d) * Math.Tau / Hues, 1d, 1d, 1d)) }, Input = new PartInput.Hold(hue),
                                                  }).Fold(Widget.Empty, static (held, next) => held + next)
                                                  + new Part(new Primitive.Path(new Place(center.X + (outer * 0.875d), center.Y, 0d))) { Role = WidgetRole.Handle, Motions = [hue], Input = new PartInput.Hold(hue) }
                                                  + new Part(cell.Outline(left, cell.Width) with {
                                                      Fill = new Gradient(new Place(left, 0d, 0d), new Place(cell.Width, 0d, 0d), GradientType.Linear,
                                                          Seq(new GradientStop(0d, new WidgetPaint.Hsv(color[0], 0d, 1d, 1d)), new GradientStop(1d, new WidgetPaint.Hsv(color[0], 1d, 1d, 1d)))),
                                                  }) { Role = WidgetRole.Track, Input = new PartInput.Hold(field) }
                                                  + new Part(cell.Outline(left, cell.Width) with {
                                                      Fill = new Gradient(new Place(left, cell.Height, 0d), new Place(left, 0d, 0d), GradientType.Linear,
                                                          Seq(new GradientStop(0d, new WidgetPaint.Hsv(0d, 0d, 0d, 1d)), new GradientStop(1d, new WidgetPaint.Hsv(0d, 0d, 0d, 0d)))),
                                                  }) { Role = WidgetRole.Span }
                                                  + Handles.Grip(field),
                                          },
        });

    // --- [PLOTS]

    private static readonly WidgetSheet Compact = new(HashMap(((WidgetRole.TickLabel, Option<uint>.None), new WidgetLook { FontSize = Some<Scalar>(9d) })));

    public static PanelField Curve(Seq<Parameter> points) =>
        new PanelField.Drawn(cell => (Area(cell) switch {
            var (low, wide, high) => points.Map((point, index) =>
                    Handles.Grip(new Motion.Translate(point, Screen, Axes.XY) { Spans = [(low.X, wide.X), (low.Y, high.Y)] }) with {
                        Look = index is 0 || index == points.Count - 1 ? Handles.Square with { Fill = Some<WidgetPaint>(WidgetSheet.Ink) } : Handles.Dot,
                    }) switch {
                        var grips => points.Head.Match(
                            Some: first =>
                                (Widget)new Part(new Primitive.Path(low, new Place(wide.X, high.Y, 0d))) { Role = WidgetRole.Trace, Look = new WidgetLook { Opacity = Some<Scalar>(0.15d) } }
                                + Edge(new Primitive.Path(low, wide), first.Measure.Components[0], RulerSide.Left)
                                + Edge(new Primitive.Path(low, high), first.Measure.Components[1], RulerSide.Right)
                                + (points.Count > 2 ? new Part(new Primitive.Path(grips.Map(Place.Of))) { Role = WidgetRole.Guide } : Widget.Empty)
                                + new Part(new Primitive.Path(grips.Map(Place.Of)) { Degree = int.Min(3, points.Count - 1) }) { Role = WidgetRole.Line }
                                + grips.Fold(Widget.Empty, static (held, next) => held + next),
                            None: static () => Widget.Empty),
                    },
        }).Styled(Compact));

    public static PanelField Histogram(Seq<double> counts) =>
        new PanelField.Drawn(cell => (Width: cell.Width / int.Max(counts.Count, 1), Peak: counts.Fold(double.Epsilon, static (most, count) => Math.Max(most, count))) switch {
            var (width, peak) => counts.Map((count, index) => (Widget)new Part(new Primitive.Path(
                    new Place(width * index, cell.Height, 0d), new Place(width * (index + 1), cell.Height, 0d),
                    new Place(width * (index + 1), cell.Height * (1d - (count / peak)), 0d), new Place(width * index, cell.Height * (1d - (count / peak)), 0d)) { Closed = true }) { Role = WidgetRole.Span })
                .Fold(Widget.Empty, static (held, next) => held + next),
        });

    public static PanelField Plot(Seq<double> values, MeasureComponent across, MeasureComponent along) =>
        new PanelField.Drawn(cell => (Area(cell) switch {
            var (low, wide, high) =>
                (Widget)new Part(new Primitive.Samples(values, (low.X, wide.X), (low.Y, high.Y))) { Role = WidgetRole.Line }
                + Edge(new Primitive.Path(low, wide), across, RulerSide.Left)
                + Edge(new Primitive.Path(low, high), along, RulerSide.Right),
        }).Styled(Compact));

    public static PanelField Spark(Seq<double> values) =>
        new PanelField.Drawn(cell => new Part(new Primitive.Samples(values, (0d, cell.Width), (cell.Height, 0d))) { Role = WidgetRole.Line });

    private static (Place Low, Place Wide, Place High) Area(CellSize cell) =>
        (new Place(Inset, cell.Height - Inset, 0d), new Place(cell.Width - Inset, cell.Height - Inset, 0d), new Place(Inset, Inset, 0d));


    private static Part Edge(Primitive.Path along, MeasureComponent component, RulerSide side) =>
        new(new Primitive.Ruler(new Rail(along, component.Visible.T0, component.Visible.T1) { Scale = component.Range.Scale }, component.Format is ValueFormat.Angle { Display: var display }
            ? Graduations.Angular(display)
            : Graduations.Number(
                component.Range.Decimals.IfNone(() => int.Max(0, (int)Math.Ceiling(-Math.Log10(component.Range.Stepped(component.Range.Low, 1d) - component.Range.Low)))),
                component.Visible.Length,
                component.Format)) { Spacing = 40f, Major = 5f, Medium = 4f, Minor = 3f, Side = side }) { Role = WidgetRole.Tick };
}
