using System.Globalization;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.UI;
using Rasm.Rhino.UI.Numeric;
using Rasm.Telemetry;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fields {

    // --- [PLACES]

    private static readonly Plane s_screen = Plane.WorldXY;

    private const double Inset = 8d;

    private static Place Middle(CellSize cell, Scalar from, Scalar to) => new((from + to) * 0.5d, cell.Height * 0.5d, 0d);

    private static Motion.Translate Slide(Property by, params Seq<(Scalar From, Scalar To)> spans) => new(by, s_screen, spans.Count is 1 ? Axes.X : Axes.XY) { Spans = spans };

    private static Part Grip(CellSize cell, Drag drag) => Handles.Grip(drag) with { Primitives = [new Primitive.Path(new Place(0d, cell.Height * 0.5d, 0d))] };

    private static Scalar Fraction(Property value) =>
        (value.Measure.Components[0].Visible, value.Measure.Components[0].Range.Scale) switch {
            var (visible, scale) => (scale == NumberScale.Logarithmic ? (value[0] / visible.T0).Logarithm(visible.T1 / visible.T0) : (value[0] - visible.T0) / visible.Length).Min(1d).Max(0d),
        };

    // --- [NUMBERS]

    public static PanelField Bar(Property value) => new PanelField.Drawn(cell => Gauge(value, cell, 0d, cell.Width, held: true));

    public static PanelField Meter(Property value) => new PanelField.Drawn(cell => Gauge(value, cell, 0d, cell.Width, held: false));

    public static PanelField Stepper<T>(WidgetState<T> state, Property value, Func<T, int, Fin<T>> step) =>
        (Less: state.Press(held => step(held, -1)), More: state.Press(held => step(held, 1))) switch {
            var (less, more) => new PanelField.Drawn(cell =>
                Step(cell, 0d, "−", less) + Gauge(value, cell, cell.Height, cell.Width - cell.Height, held: true) + Step(cell, cell.Width - cell.Height, "+", more)),
        };

    public static PanelField Range(Property span) =>
        new PanelField.Drawn(cell => (Low: span.Slice(0, 1), High: span.Slice(1, 1)) switch {
            var (low, high) =>
                new Part(cell.Outline(0d, cell.Width)) { Role = WidgetRole.Track }
                + new Part(cell.Outline(cell.Width * Fraction(low), cell.Width * Fraction(high))) { Role = WidgetRole.Indicator }
                + Grip(cell, new Drag(Slide(low, (0d, cell.Width))) { Limits = [(low.Measure.Components[0].Range.Low, span[1])] })
                + Grip(cell, new Drag(Slide(high, (0d, cell.Width))) { Limits = [(span[0], high.Measure.Components[0].Range.High)] }),
        });

    public static PanelField Pad(Property at) =>
        new PanelField.Drawn(cell => Slide(at, (0d, cell.Width), (cell.Height, 0d)) switch {
            var moved => new Part(cell.Outline(0d, cell.Width)) { Role = WidgetRole.Track, Input = new PartInput.Hold(moved) } + Handles.Grip(moved),
        });

    public static Seq<PanelRow> Components(Property value, int columns) =>
        toSeq(value.Measure.Components.Map((_, at) => Bar(value.Slice(at, 1))).Chunk(columns)).Map(static row => new PanelRow(toSeq(row)));

    private static Widget Gauge(Property value, CellSize cell, Scalar from, Scalar to, bool held) =>
        new Part(cell.Outline(from, to)) { Role = WidgetRole.Track, Input = held ? new PartInput.Hold(Slide(value, (from, to))) : new PartInput.Passive() }
        + new Part(cell.Outline(from, from + ((to - from) * Fraction(value)))) { Role = WidgetRole.Indicator }
        + new Part(new Primitive.Label(value, Middle(cell, from, to))) { Role = WidgetRole.Caption, Style = new WidgetStyle { Ink = Some<WidgetPaint>(WidgetStyleSheet.Ink) } };

    private static Part Step(CellSize cell, Scalar at, Readout caption, StateEdit run) =>
        new(cell.Outline(at, at + cell.Height), new Primitive.Label(caption, Middle(cell, at, at + cell.Height))) { Role = WidgetRole.Button, Input = new PartInput.Press(run) };

    // --- [ANGLES]

    public static PanelField Knob(Property angle) =>
        new PanelField.Drawn(cell => (Center: new Place(cell.Width * 0.5d, cell.Height * 0.5d, 0d), Outer: cell.Width.Min(cell.Height) * 0.45d, Sweep: angle.Measure.Components[0].Visible) switch {
            var (center, outer, sweep) => new Motion.Rotate(angle, s_screen) { Origin = Some(center) } switch {
                var rotation =>
                    new Part(new Primitive.Sector(s_screen, outer * 0.7d, outer, sweep.T0, sweep.T1) { Origin = Some(center) }) { Role = WidgetRole.Track, Input = new PartInput.Hold(rotation) }
                    + new Part(new Primitive.Sector(s_screen, outer * 0.7d, outer, sweep.T0, angle[0]) { Origin = Some(center) }) { Role = WidgetRole.Indicator }
                    + new Part(new Primitive.Path(new Place(center.X + (outer * 0.85d), center.Y, 0d))) { Role = WidgetRole.Handle, Motions = [rotation], Input = new PartInput.Hold(rotation) }
                    + new Part(new Primitive.Label(angle, center)) { Role = WidgetRole.Caption },
            },
        });

    // --- [CHOICES]

    public static PanelField Segments(Property choice) =>
        new PanelField.Drawn(cell => Choices(choice) switch {
            var items => (cell.Width / items.Count) switch {
                var width => new Widget(items.Map((item, index) =>
                    new Part(cell.Outline(width * index, width * (index + 1)), new Primitive.Label(item.Label, Middle(cell, width * index, width * (index + 1)))) {
                        Role = WidgetRole.Segment, Input = new PartInput.Choose(choice, item.Value),
                    })),
            },
        });

    public static PanelField Check(Property flag) =>
        new PanelField.Drawn(cell => Choices(flag) switch {
            var states => Grouped(states.Map((state, index) =>
                new Part(Box(cell, index, states.Count)) {
                    Role = index is 0 ? WidgetRole.Field : WidgetRole.Span,
                    Input = new PartInput.Choose(flag, states[(index + 1) % states.Count].Value),
                    Shown = Some(flag[0].Is(state.Value)),
                })),
        });

    public static PanelField Radio(Property choice) =>
        new PanelField.Drawn(cell => Choices(choice) switch {
            var items => (cell.Width / items.Count) switch {
                var width => new Widget(items.Map((item, index) =>
                    new Part(new Primitive.Path(new Place((width * index) + (cell.Height * 0.5d), cell.Height * 0.5d, 0d))) {
                        Role = WidgetRole.Handle, Style = Handles.Dot, Input = new PartInput.Choose(choice, item.Value),
                    } switch {
                        var dot => Seq(dot, new Part(new Primitive.Label(item.Label, new Place((width * index) + cell.Height, cell.Height * 0.5d, 0d)) { Horizontal = TextHorizontalAlignment.Left }) {
                            Role = WidgetRole.Caption, Input = new PartInput.Choose(choice, item.Value), Group = Some(dot),
                        }),
                    }).Bind(static parts => parts)),
            },
        });

    public static Widget Radial(Property choice, Place at, Scalar radius, Scalar shown) =>
        (Items: Choices(choice), Inner: radius * 0.37d) switch {
            var (items, inner) => (Math.Tau / items.Count) switch {
                var sweep => new Widget(items.Map((item, index) =>
                    new Part(
                        new Primitive.Sector(s_screen, inner, radius, (index - 0.5d) * sweep, (index + 0.5d) * sweep),
                        new Primitive.Label(item.Label, Place.Polar(s_screen, (inner + radius) * 0.5d, index * sweep))) {
                        Role = WidgetRole.Segment, Frame = new PartFrame.Facing(at), Input = new PartInput.Choose(choice, item.Value), Shown = Some(shown),
                    })),
            },
        };

    public static PanelRow Search<T>(WidgetState<string> query, WidgetState<T> chosen, string caption, Seq<T> items, Func<T, string> label) where T : notnull =>
        new(
            new PanelField.Entry(query.Value, query.Entry(static (_, text) => text)) { Placeholder = Some(caption) },
            new PanelField.List(chosen.Property(
                caption,
                Measures.Choice(items.Filter(item => item.Equals(chosen.Value) || label(item).Contains(query.Value, StringComparison.OrdinalIgnoreCase)), label),
                static held => held,
                static (_, held) => held)));

    private static Seq<(double Value, Readout Label)> Choices(Property choice) =>
        choice.Measure.Components[0] switch {
            { Format: ValueFormat.Item { Labels: var labels } } => labels.Map(static (label, index) => ((double)index, (Readout)label)),
            var component => component.Range.Step.ToSeq()
                .Bind(step => component.Range.Origin.IfNone(component.Range.Low) switch {
                    var origin => (origin + (Math.Ceiling((component.Range.Low - origin) / step) * step)) switch {
                        var first => toSeq(Enumerable.Range(0, (int)Math.Floor((component.Range.High - first) / step) + 1)).Map(count => first + (count * step)),
                    },
                })
                .Map(value => (value, new Readout(new ReadoutRun.Value(value, component.Format)))),
        };

    private static Widget Grouped(Seq<Part> parts) =>
        parts.Head.Match(Some: first => parts.Tail.Fold((Widget)first, (held, part) => held + (part with { Group = Some(first) })), None: static () => Widget.Empty);

    private static Seq<Primitive> Box(CellSize cell, int state, int count) =>
        cell.Outline(0d, cell.Height).Cons(
            state is 0 ? Seq<Primitive>()
            : state == count - 1 ? Seq<Primitive>(new Primitive.Path(new Place(cell.Height * 0.25d, cell.Height * 0.5d, 0d), new Place(cell.Height * 0.45d, cell.Height * 0.7d, 0d), new Place(cell.Height * 0.75d, cell.Height * 0.3d, 0d)))
            : Seq<Primitive>(new Primitive.Path(new Place(cell.Height * 0.25d, cell.Height * 0.5d, 0d), new Place(cell.Height * 0.75d, cell.Height * 0.5d, 0d))));

    // --- [DATES]

    public static PanelRow Date(WidgetState<DateOnly> date, string caption, CultureInfo culture) =>
        date.Property(
            caption,
            Measures.Choice(toSeq(Enumerable.Range(1, DateTime.DaysInMonth(date.Value.Year, date.Value.Month))), day => day.ToString(culture))
                .Zip(Measures.Choice(toSeq(Enumerable.Range(1, 12)), culture.DateTimeFormat.GetAbbreviatedMonthName))
                .Zip(Measures.Count(new NumberRange(DateOnly.MinValue.Year, DateOnly.MaxValue.Year)))
                .Map(static held => Dated(held.Second, held.First.Second, held.First.First), static day => ((day.Day, day.Month), day.Year)),
            static held => held,
            static (_, held) => held) switch {
                var declared => new(
                    new PanelField.List(declared.Slice(0, 1)),
                    new PanelField.List(declared.Slice(1, 1)),
                    Stepper(date, declared.Slice(2, 1), static (held, by) => Dated(held.Year + by, held.Month, held.Day))),
            };

    private static DateOnly Dated(int year, int month, int day) =>
        int.Clamp(year, DateOnly.MinValue.Year, DateOnly.MaxValue.Year) switch {
            var held => new(held, month, int.Min(day, DateTime.DaysInMonth(held, month))),
        };

    // --- [GROUPS]

    public static Seq<PanelRow> Accordion(Property<bool> open, Readout caption, Seq<PanelRow> body) =>
        open.Is(true) switch {
            var opened => new PanelRow(new PanelField.Drawn(cell => Choices(open) switch {
                var states => Grouped(states.Map((state, index) =>
                    new Part(cell.Outline(0d, cell.Width), Chevron(cell, index), new Primitive.Label(caption, new Place(cell.Height, cell.Height * 0.5d, 0d)) { Horizontal = TextHorizontalAlignment.Left }) {
                        Role = WidgetRole.Button, Input = new PartInput.Choose(open, states[(index + 1) % states.Count].Value), Shown = Some(open[0].Is(state.Value)),
                    })),
            })).Cons(body.Map(row => row with { Shown = Some(row.Shown.Map(shown => shown * opened).IfNone(opened)) })),
        };

    public static Seq<PanelRow> Table<TRow>(
        WidgetState<Seq<TRow>> rows, WidgetState<int> sorted, string caption, Seq<(string Caption, Func<TRow, IComparable> Key, Func<WidgetState<TRow>, PanelField> Cell)> columns) =>
        rows.Items(static held => held, static (_, held) => held).Zip(rows.Value) switch {
            var paired => new PanelRow(Segments(sorted.Property(caption, Measures.Choice(columns.Map(static (_, index) => index), index => columns[index].Caption), static held => held, static (_, held) => held)))
                .Cons(columns.At(sorted.Value).Match(Some: column => toSeq(paired.OrderBy(row => column.Key(row.Second))), None: () => paired)
                    .Map(row => new PanelRow(columns.Map(column => column.Cell(row.First))))),
        };

    private static Primitive.Path Chevron(CellSize cell, int open) =>
        open is 0
            ? new(new Place(cell.Height * 0.35d, cell.Height * 0.25d, 0d), new Place(cell.Height * 0.6d, cell.Height * 0.5d, 0d), new Place(cell.Height * 0.35d, cell.Height * 0.75d, 0d))
            : new(new Place(cell.Height * 0.25d, cell.Height * 0.35d, 0d), new Place(cell.Height * 0.5d, cell.Height * 0.6d, 0d), new Place(cell.Height * 0.75d, cell.Height * 0.35d, 0d));

    // --- [ACTIONS]

    public static PanelField Action(Readout caption, PartInput input) =>
        new PanelField.Drawn(cell => new Part(cell.Outline(0d, cell.Width), new Primitive.Label(caption, Middle(cell, 0d, cell.Width))) { Role = WidgetRole.Button, Input = input });

    public static PanelField Icon(DisplayImage image, PartInput input) =>
        new PanelField.Drawn(cell => (cell.Height * 0.7d) switch {
            var side => new Part(cell.Outline(0d, cell.Width), new Primitive.Image(image, Middle(cell, 0d, cell.Width), side, side)) { Role = WidgetRole.Button, Input = input },
        });

    // --- [TEXT]

    public static PanelField Note(WidgetState<string> text, LocalizeStringPair caption) =>
        text.Run(held => HostDialogs.ShowEditBox(caption, caption, held, multiline: true) | @catch(static error => error.IsCancellation, IO.pure(held))) switch {
            var edit => new PanelField.Drawn(cell =>
                new Part(cell.Outline(0d, cell.Width), new Primitive.Label(text.Value, new Place(Inset, Inset, 0d)) { Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Top }) {
                    Role = WidgetRole.Field, Input = new PartInput.Press(edit),
                }),
        };

    public static PanelRow File(WidgetState<string> path, LocalizeStringPair title, FileBrowse browse, Seq<FileTypeRow> types, Option<RhinoDoc> document) =>
        path.Run(held => browse.Asked(title, held, types, document).Map(chosen => chosen.IfNone(held)) | @catch(static error => error.IsCancellation, IO.pure(held))) switch {
            var browsed => new(new PanelField.Entry(path.Value, path.Entry(static (_, text) => text)) { Placeholder = Some(title.Local) }, Action("…", new PartInput.Press(browsed))),
        };

    // --- [COLORS]

    public static PanelField Swatch(Property<Unicolour> color) =>
        new PanelField.Drawn(cell => Slide(color.Slice(0, 1), (cell.Height, cell.Width)) switch {
            var hue =>
                new Part(cell.Outline(0d, cell.Height)) { Role = WidgetRole.Field, Style = new WidgetStyle { Fill = Some(WidgetPaint.Of(color)) } }
                + new Part(cell.Outline(cell.Height, cell.Width) with {
                    Fill = new Gradient(new Place(cell.Height, 0d, 0d), new Place(cell.Width, 0d, 0d), GradientType.Linear,
                        toSeq(Enumerable.Range(0, 7)).Map(sixth => new GradientStop(sixth / 6d, new WidgetPaint.Hsv(sixth * Math.Tau / 6d, color[1], color[2], 1d)))),
                }) { Role = WidgetRole.Track, Input = new PartInput.Hold(hue) }
                + Grip(cell, hue),
        });

    public static PanelField Gradient(Seq<GradientStop> stops) =>
        new PanelField.Drawn(cell =>
            new Part(cell.Outline(0d, cell.Width) with { Fill = new Gradient(new Place(0d, 0d, 0d), new Place(cell.Width, 0d, 0d), GradientType.Linear, stops) }) { Role = WidgetRole.Track }
            + stops.Choose(stop => stop.Position is Scalar.Read { Kind: rasm_rhino_operation_kind.component, Of: var property, At: var at }
                    ? Some(Grip(cell, Slide(property.Slice(at, 1), (0d, cell.Width))) with {
                        Style = new WidgetStyle { Fill = Some(stop.Color.Match(Left: static binding => (WidgetPaint)binding, Right: static hsv => hsv)) },
                        Secondary = stop.Removed,
                    })
                    : None)
                .Fold(Widget.Empty, static (held, next) => held + next));

    private const int Hues = 24;

    public static PanelField Wheel(Property<Unicolour> color) =>
        new PanelField.Drawn(cell => (Center: new Place(cell.Height * 0.5d, cell.Height * 0.5d, 0d), Outer: cell.Height * 0.5d, Left: cell.Height + Inset) switch {
            var (center, outer, left) => (Hue: new Motion.Rotate(color.Slice(0, 1), s_screen) { Origin = Some(center) }, Field: Slide(color.Slice(1, 2), (left, cell.Width), (cell.Height, 0d))) switch {
                var (hue, field) =>
                    toSeq(Enumerable.Range(0, Hues)).Map(at => (Widget)new Part(new Primitive.Sector(s_screen, outer * 0.75d, outer, at * Math.Tau / Hues, (at + 1) * Math.Tau / Hues) { Origin = Some(center) }) {
                        Role = WidgetRole.Track, Style = new WidgetStyle { Fill = Some<WidgetPaint>(new WidgetPaint.Hsv((at + 0.5d) * Math.Tau / Hues, 1d, 1d, 1d)) }, Input = new PartInput.Hold(hue),
                    }).Fold(Widget.Empty, static (held, next) => held + next)
                    + new Part(new Primitive.Path(new Place(center.X + (outer * 0.875d), center.Y, 0d))) { Role = WidgetRole.Handle, Motions = [hue], Input = new PartInput.Hold(hue) }
                    + new Part(cell.Outline(left, cell.Width) with {
                        Fill = new Gradient(new Place(left, 0d, 0d), new Place(cell.Width, 0d, 0d), GradientType.Linear,
                            Seq(new GradientStop(0d, new WidgetPaint.Hsv(color[0], 0d, 1d, 1d)), new GradientStop(1d, new WidgetPaint.Hsv(color[0], 1d, 1d, 1d)))),
                    }) { Role = WidgetRole.Track, Input = new PartInput.Hold(field) }
                    + new Part(cell.Outline(left, cell.Width) with {
                        Fill = new Gradient(new Place(left, cell.Height, 0d), new Place(left, 0d, 0d), GradientType.Linear,
                            Seq(new GradientStop(0d, new WidgetPaint.Hsv(0d, 0d, 0d, 1d)), new GradientStop(1d, new WidgetPaint.Hsv(0d, 0d, 0d, 0d)))),
                    }) { Role = WidgetRole.Track }
                    + Handles.Grip(field),
            },
        });

    // --- [PLOTS]

    private static readonly WidgetStyleSheet s_compact = new(HashMap(((WidgetRole.TickLabel, Option<uint>.None), new WidgetStyle { FontSize = Some<Scalar>(9d) })));

    public static PanelField Curve(Seq<Property> points) =>
        new PanelField.Drawn(cell => (Area(cell) switch {
            var (low, wide, high) => points.Map((point, index) =>
                    Handles.Grip(Slide(point, (low.X, wide.X), (low.Y, high.Y))) with {
                        Style = index is 0 || index == points.Count - 1 ? Handles.Square with { Fill = Some<WidgetPaint>(WidgetStyleSheet.Ink) } : Handles.Dot,
                    }) switch {
                        var grips => points.Head.Match(
                            Some: first =>
                                (Widget)new Part(new Primitive.Path(low, new Place(wide.X, high.Y, 0d))) { Role = WidgetRole.Trace, Style = new WidgetStyle { Opacity = Some<Scalar>(0.15d) } }
                                + Edge(new Primitive.Path(low, wide), first.Measure.Components[0], RulerSide.Left)
                                + Edge(new Primitive.Path(low, high), first.Measure.Components[1], RulerSide.Right)
                                + (points.Count > 2 ? new Part(new Primitive.Path(grips.Map(Place.Of))) { Role = WidgetRole.Guide } : Widget.Empty)
                                + new Part(new Primitive.Path(grips.Map(Place.Of)) { Degree = int.Min(3, points.Count - 1) }) { Role = WidgetRole.Line }
                                + grips.Fold(Widget.Empty, static (held, next) => held + next),
                            None: static () => Widget.Empty),
                    },
        }).Styled(s_compact));

    public static PanelField Histogram(Seq<double> counts) =>
        new PanelField.Drawn(cell => (Width: cell.Width / int.Max(counts.Count, 1), Peak: counts.Max(double.Epsilon)) switch {
            var (width, peak) => counts.Map((count, index) => (cell.Height * (1d - (count / peak))) switch {
                var top => (Widget)new Part(new Primitive.Path(
                    new Place(width * index, cell.Height, 0d), new Place(width * (index + 1), cell.Height, 0d), new Place(width * (index + 1), top, 0d), new Place(width * index, top, 0d)) { Closed = true }) {
                    Role = WidgetRole.Indicator,
                },
            }).Fold(Widget.Empty, static (held, next) => held + next),
        });

    public static PanelField Plot(Seq<double> values, MeasureComponent across, MeasureComponent along) =>
        new PanelField.Drawn(cell => (Area: Area(cell), Shown: along.Range with { Low = along.Visible.T0, High = along.Visible.T1 }) switch {
            var ((low, wide, high), shown) =>
                (new Part(new Primitive.Samples(values.Map(value => shown.Scale.Fraction(shown, value)), (low.X, wide.X), (low.Y, high.Y))) { Role = WidgetRole.Line }
                 + Edge(new Primitive.Path(low, wide), across, RulerSide.Left)
                 + Edge(new Primitive.Path(low, high), along, RulerSide.Right)).Styled(s_compact),
        });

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
                component.Format)) { Spacing = 40d, Major = 5d, Medium = 4d, Minor = 3d, Side = side }) { Role = WidgetRole.Tick };
}
