using System.Globalization;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.Telemetry;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fields {

    // --- [PLACES]

    private static readonly Plane s_screen = Plane.WorldXY;

    private const double Inset = 8d;

    private static Place Middle(CellSize cell, Scalar from, Scalar to) => new((from + to) * 0.5d, cell.Height * 0.5d, 0d);

    private static Motion.Translate Slide(Property by, params Seq<(Scalar From, Scalar To)> spans) => new(by, s_screen, spans.Count is 1 ? Axes.X : Axes.XY) { Spans = spans };

    private static Part Grip(CellSize cell, Drag drag) => Handles.Grip(drag) with { Primitives = [new Primitive.Path(new Place(0d, cell.Height * 0.5d, 0d))] };

    private static Primitive.Path Mark(CellSize cell, params Seq<(double X, double Y)> through)
        => new(through.Map(at => new Place(cell.Height * at.X, cell.Height * at.Y, 0d)).Strict());

    private static Scalar Fraction(Property value) {
        MeasureComponent component = value.Measure.Components[0];
        Interval visible = component.Visible;
        return (component.Range.Scale == NumberScale.Logarithmic ? (value[0] / visible.T0).Logarithm(visible.T1 / visible.T0) : (value[0] - visible.T0) / visible.Length).Min(1d).Max(0d);
    }

    // --- [NUMBERS]

    public static PanelField Bar(Property value) => new PanelField.Drawn(cell => Gauge(value, cell, 0d, cell.Width, new PartInput.Hold(Slide(value, (0d, cell.Width)))));

    public static PanelField Meter(Property value) => new PanelField.Drawn(cell => Gauge(value, cell, 0d, cell.Width, new PartInput.Passive()));

    public static PanelField Stepper<T>(WidgetState<T> state, Property value, Func<T, int, Fin<T>> step) {
        (StateEdit less, StateEdit more) = (state.Press(held => step(held, -1)), state.Press(held => step(held, 1)));
        return new PanelField.Drawn(cell => {
            (Scalar from, Scalar to) = (cell.Height, cell.Width - cell.Height);
            return Step(cell, 0d, "−", less) + Gauge(value, cell, from, to, new PartInput.Hold(Slide(value, (from, to)))) + Step(cell, to, "+", more);
        });
    }

    public static PanelField Range(Property span) {
        (Property low, Property high) = (span.Slice(0, 1), span.Slice(1, 1));
        return new PanelField.Drawn(cell => new([
            new Part(cell.Outline(0d, cell.Width)) { Role = WidgetRole.Track },
            new Part(cell.Outline(cell.Width * Fraction(low), cell.Width * Fraction(high))) { Role = WidgetRole.Indicator },
            Grip(cell, new Drag(Slide(low, (0d, cell.Width))) { Limits = [(low.Measure.Components[0].Range.Low, span[1])] }),
            Grip(cell, new Drag(Slide(high, (0d, cell.Width))) { Limits = [(span[0], high.Measure.Components[0].Range.High)] }),
        ]));
    }

    public static PanelField Pad(Property at)
        => new PanelField.Drawn(cell => {
            Motion.Translate moved = Slide(at, (0d, cell.Width), (cell.Height, 0d));
            return new Part(cell.Outline(0d, cell.Width)) { Role = WidgetRole.Track, Input = new PartInput.Hold(moved) } + Handles.Grip(moved);
        });

    public static Seq<PanelRow> Components(Property value, int columns)
        => toSeq(value.Measure.Components.Map((_, at) => Bar(value.Slice(at, 1))).Chunk(columns)).Map(static row => new PanelRow(toSeq(row)));

    private static Widget Gauge(Property value, CellSize cell, Scalar from, Scalar to, PartInput input)
        => new([
            new Part(cell.Outline(from, to)) { Role = WidgetRole.Track, Input = input },
            new Part(cell.Outline(from, from + ((to - from) * Fraction(value)))) { Role = WidgetRole.Indicator },
            new Part(new Primitive.Label(value, Middle(cell, from, to))) { Role = WidgetRole.Caption, Style = s_inked },
        ]);

    private static readonly WidgetStyle s_inked = new() { Ink = Some<WidgetPaint>(WidgetStyleSheet.Ink) };

    private static Part Step(CellSize cell, Scalar at, Readout caption, StateEdit run)
        => new(cell.Outline(at, at + cell.Height), new Primitive.Label(caption, Middle(cell, at, at + cell.Height))) { Role = WidgetRole.Button, Input = new PartInput.Press(run) };

    // --- [ANGLES]

    public static PanelField Knob(Property angle)
        => new PanelField.Drawn(cell => {
            Place center = Middle(cell, 0d, cell.Width);
            Scalar outer = cell.Width.Min(cell.Height) * 0.45d;
            Interval sweep = angle.Measure.Components[0].Visible;
            Motion.Rotate rotation = new(angle, s_screen) { Origin = Some(center) };
            return new([
                new Part(new Primitive.Sector(s_screen, outer * 0.7d, outer, sweep.T0, sweep.T1) { Origin = Some(center) }) { Role = WidgetRole.Track, Input = new PartInput.Hold(rotation) },
                new Part(new Primitive.Sector(s_screen, outer * 0.7d, outer, sweep.T0, angle[0]) { Origin = Some(center) }) { Role = WidgetRole.Indicator },
                Turner(rotation, center, outer * 0.85d),
                new Part(new Primitive.Label(angle, center)) { Role = WidgetRole.Caption },
            ]);
        });

    private static Part Turner(Motion.Rotate rotation, Place center, Scalar reach)
        => new(new Primitive.Path(center with { X = center.X + reach })) { Role = WidgetRole.Handle, Motions = [rotation], Input = new PartInput.Hold(rotation) };

    // --- [CHOICES]

    public static PanelField Segments(Property choice) {
        Seq<(double Value, Readout Label)> items = Choices(choice);
        return new PanelField.Drawn(cell => {
            Scalar width = cell.Width / items.Count;
            return new(items.Map((item, index) => new Part(
                cell.Outline(width * index, width * (index + 1)),
                new Primitive.Label(item.Label, Middle(cell, width * index, width * (index + 1)))) { Role = WidgetRole.Segment, Input = new PartInput.Choose(choice, item.Value) }));
        });
    }

    public static PanelField Check(Property flag)
        => Cycled(flag, static (cell, index, count) => Box(cell, index, count), static index => index is 0 ? WidgetRole.Field : WidgetRole.Span);

    private static PanelField.Drawn Cycled(Property choice, Func<CellSize, int, int, Seq<Primitive>> drawn, Func<int, WidgetRole> role) {
        Seq<(double Value, Readout Label)> states = Choices(choice);
        return new PanelField.Drawn(cell => {
            Seq<Part> parts = states.Map((state, index) => new Part(drawn(cell, index, states.Count)) {
                Role = role(index), Input = new PartInput.Choose(choice, states[(index + 1) % states.Count].Value), Shown = Some(choice[0].Is(state.Value)),
            }).Strict();
            return new(parts.Head.ToSeq() + parts.Tail.Map(part => part with { Group = parts.Head }));
        });
    }

    public static PanelField Radio(Property choice) {
        Seq<(double Value, Readout Label)> items = Choices(choice);
        return new PanelField.Drawn(cell => {
            Scalar width = cell.Width / items.Count;
            return new(items.Map((item, index) => (Input: new PartInput.Choose(choice, item.Value), item.Label, At: new Place((width * index) + (cell.Height * 0.5d), cell.Height * 0.5d, 0d))).Bind(item => {
                Part dot = new(new Primitive.Path(item.At)) { Role = WidgetRole.Handle, Style = Handles.Dot, Input = item.Input };
                return Seq(dot, new Part(new Primitive.Label(item.Label, item.At with { X = item.At.X + (cell.Height * 0.5d) }) { Horizontal = TextHorizontalAlignment.Left }) {
                    Role = WidgetRole.Caption, Input = item.Input, Group = Some(dot),
                });
            }));
        });
    }

    public static Widget Radial(Property choice, Place at, Scalar radius, Scalar shown) {
        Seq<(double Value, Readout Label)> items = Choices(choice);
        (Scalar inner, double sweep) = (radius * 0.37d, Math.Tau / items.Count);
        return new(items.Map((item, index) => new Part(
            new Primitive.Sector(s_screen, inner, radius, (index - 0.5d) * sweep, (index + 0.5d) * sweep),
            new Primitive.Label(item.Label, Place.Polar(s_screen, (inner + radius) * 0.5d, index * sweep))) {
            Role = WidgetRole.Segment, Frame = new PartFrame.Facing(at), Input = new PartInput.Choose(choice, item.Value), Shown = Some(shown),
        }));
    }

    public static PanelRow Search<T>(WidgetState<string> query, WidgetState<T> chosen, string caption, Seq<T> items, Func<T, string> label) where T : notnull
        => new(
            new PanelField.Entry(query.Value, query.Entry(static (_, text) => text)) { Placeholder = Some(caption) },
            new PanelField.List(chosen.Property(
                caption,
                Measure.Choice(items.Filter(item => item.Equals(chosen.Value) || label(item).Contains(query.Value, StringComparison.OrdinalIgnoreCase)), label),
                static held => held,
                static (_, held) => held)));

    private static Seq<(double Value, Readout Label)> Choices(Property choice) {
        MeasureComponent component = choice.Measure.Components[0];
        return component.Format is ValueFormat.Item { Labels: var labels }
            ? labels.Map(static (label, index) => ((double)index, (Readout)label)).Strict()
            : component.Range.Step.Map(step => Stepped(component.Range, step)).IfNone([])
                .Map(value => (value, new Readout(new ReadoutRun.Value(value, component.Format)))).Strict();
    }

    private static Seq<double> Stepped(NumberRange range, double step) {
        double origin = range.Origin.IfNone(range.Low);
        double first = origin + (Math.Ceiling((range.Low - origin) / step) * step);
        return toSeq(Enumerable.Range(0, (int)Math.Floor((range.High - first) / step) + 1).Select(count => first + (count * step)).ToArray());
    }

    private static Seq<Primitive> Box(CellSize cell, int state, int count)
        => cell.Outline(0d, cell.Height).Cons(
            state is 0 ? Seq<Primitive>()
            : state == count - 1 ? Seq<Primitive>(Mark(cell, (0.25d, 0.5d), (0.45d, 0.7d), (0.75d, 0.3d)))
            : Seq<Primitive>(Mark(cell, (0.25d, 0.5d), (0.75d, 0.5d))));

    // --- [DATES]

    public static PanelRow Date(WidgetState<DateOnly> date, string caption, CultureInfo culture) {
        Property<DateOnly> declared = date.Property(
            caption,
            Measure.Choice(toSeq(Enumerable.Range(1, DateTime.DaysInMonth(date.Value.Year, date.Value.Month))), day => day.ToString(culture))
                .Zip(Measure.Choice(toSeq(Enumerable.Range(1, 12)), culture.DateTimeFormat.GetAbbreviatedMonthName))
                .Zip(Measure.Count(new NumberRange(DateOnly.MinValue.Year, DateOnly.MaxValue.Year)))
                .Map(static held => Dated(held.Second, held.First.Second, held.First.First), static day => ((day.Day, day.Month), day.Year)),
            static held => held,
            static (_, held) => held);
        return new(
            new PanelField.List(declared.Slice(0, 1)),
            new PanelField.List(declared.Slice(1, 1)),
            Stepper(date, declared.Slice(2, 1), static (held, by) => Dated(held.Year + by, held.Month, held.Day)));
    }

    private static DateOnly Dated(int year, int month, int day) {
        int held = int.Clamp(year, DateOnly.MinValue.Year, DateOnly.MaxValue.Year);
        return new(held, month, int.Min(day, DateTime.DaysInMonth(held, month)));
    }

    // --- [GROUPS]

    public static Seq<PanelRow> Accordion(Property<bool> open, Readout caption, Seq<PanelRow> body) {
        Scalar opened = open.Is(true);
        return new PanelRow(Cycled(
            open,
            (cell, index, _) => Seq<Primitive>(
                cell.Outline(0d, cell.Width),
                index is 0 ? Mark(cell, (0.35d, 0.25d), (0.6d, 0.5d), (0.35d, 0.75d)) : Mark(cell, (0.25d, 0.35d), (0.5d, 0.6d), (0.75d, 0.35d)),
                new Primitive.Label(caption, new Place(cell.Height, cell.Height * 0.5d, 0d)) { Horizontal = TextHorizontalAlignment.Left }),
            static _ => WidgetRole.Button)).Cons(body.Map(row => row with { Shown = Some(row.Shown.Map(shown => shown * opened).IfNone(opened)) }));
    }

    public static Seq<PanelRow> Table<TRow>(
        WidgetState<Seq<TRow>> rows, WidgetState<int> sorted, string caption, Seq<(string Caption, Func<TRow, IComparable> Key, Func<WidgetState<TRow>, PanelField> Cell)> columns) {
        Seq<(WidgetState<TRow> State, TRow Row)> paired = rows.Items(static held => held, static (_, held) => held).Zip(rows.Value, static (state, row) => (State: state, Row: row));
        return new PanelRow(Segments(sorted.Property(caption, Measure.Choice(columns.Map(static (_, index) => index), index => columns[index].Caption), static held => held, static (_, held) => held)))
            .Cons(columns.At(sorted.Value).Map(column => toSeq(paired.OrderBy(row => column.Key(row.Row)).ToArray())).IfNone(paired)
                .Map(row => new PanelRow(columns.Map(column => column.Cell(row.State)))));
    }

    // --- [ACTIONS]

    public static PanelField Action(Readout caption, PartInput input)
        => new PanelField.Drawn(cell => new Part(cell.Outline(0d, cell.Width), new Primitive.Label(caption, Middle(cell, 0d, cell.Width))) { Role = WidgetRole.Button, Input = input });

    public static PanelField Icon(DisplayImage image, PartInput input)
        => new PanelField.Drawn(cell => {
            Scalar side = cell.Height * 0.7d;
            return new Part(cell.Outline(0d, cell.Width), new Primitive.Image(image, Middle(cell, 0d, cell.Width), side, side)) { Role = WidgetRole.Button, Input = input };
        });

    // --- [TEXT]

    public static PanelField Note(WidgetState<string> text, LocalizeStringPair caption) {
        PartInput edit = new PartInput.Press(text.Run(held => Uncanceled(HostDialogs.ShowEditBox(caption, caption, held, multiline: true), held)));
        return new PanelField.Drawn(cell =>
            new Part(cell.Outline(0d, cell.Width), new Primitive.Label(text.Value, new Place(Inset, Inset, 0d)) { Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Top }) {
                Role = WidgetRole.Field, Input = edit,
            });
    }

    public static PanelRow File(WidgetState<string> path, LocalizeStringPair title, FileBrowse browse, Seq<FileTypeRow> types, Option<RhinoDoc> document)
        => new(
            new PanelField.Entry(path.Value, path.Entry(static (_, text) => text)) { Placeholder = Some(title.Local) },
            Action("…", new PartInput.Press(path.Run(held => Uncanceled(browse.Asked(title, held, types, document), held)))));

    private static IO<string> Uncanceled(IO<string> asked, string held) => asked | @catch(static error => error.IsCancellation, IO.pure(held));

    // --- [COLORS]

    private static Part Blend(CellSize cell, Scalar from, Place start, Place end, params Seq<GradientStop> stops)
        => new(cell.Outline(from, cell.Width) with { Fill = new Gradient(start, end, GradientType.Linear, stops) }) { Role = WidgetRole.Track };

    public static PanelField Swatch(Property<Unicolour> color)
        => new PanelField.Drawn(cell => {
            Motion.Translate hue = Slide(color.Slice(0, 1), (cell.Height, cell.Width));
            return new([
                new Part(cell.Outline(0d, cell.Height)) { Role = WidgetRole.Field, Style = new WidgetStyle { Fill = Some(WidgetPaint.Of(color)) } },
                Blend(cell, cell.Height, new Place(cell.Height, 0d, 0d), new Place(cell.Width, 0d, 0d),
                    toSeq(Enumerable.Range(0, 7).Select(sixth => new GradientStop(sixth / 6d, new WidgetPaint.Hsv(sixth * Math.Tau / 6d, color[1], color[2], 1d))).ToArray())) with { Input = new PartInput.Hold(hue) },
                Grip(cell, hue),
            ]);
        });

    public static PanelField Gradient(Seq<GradientStop> stops)
        => new PanelField.Drawn(cell => new(Blend(cell, 0d, Place.Origin, new Place(cell.Width, 0d, 0d), stops).Cons(
            stops.Choose(stop => stop.Position is Scalar.Read { Kind: rasm_rhino_operation_kind.component, Of: var property, At: var at }
                ? Some(Grip(cell, Slide(property.Slice(at, 1), (0d, cell.Width))) with {
                    Style = new WidgetStyle { Fill = Some(stop.Color.Match(Left: static binding => (WidgetPaint)binding, Right: static hsv => hsv)) },
                    Secondary = stop.Removed,
                })
                : None))));

    private const int Hues = 24;

    public static PanelField Wheel(Property<Unicolour> color)
        => new PanelField.Drawn(cell => {
            Scalar outer = cell.Height * 0.5d;
            Place center = new(outer, outer, 0d);
            Scalar left = cell.Height + Inset;
            Motion.Rotate hue = new(color.Slice(0, 1), s_screen) { Origin = Some(center) };
            Motion.Translate field = Slide(color.Slice(1, 2), (left, cell.Width), (cell.Height, 0d));
            return new([
                .. Enumerable.Range(0, Hues).Select(at => new Part(new Primitive.Sector(s_screen, outer * 0.75d, outer, at * Math.Tau / Hues, (at + 1) * Math.Tau / Hues) { Origin = Some(center) }) {
                    Role = WidgetRole.Track, Style = s_hues[at], Input = new PartInput.Hold(hue),
                }),
                Turner(hue, center, outer * 0.875d),
                Blend(cell, left, new Place(left, 0d, 0d), new Place(cell.Width, 0d, 0d),
                    new GradientStop(0d, new WidgetPaint.Hsv(color[0], 0d, 1d, 1d)), new GradientStop(1d, new WidgetPaint.Hsv(color[0], 1d, 1d, 1d))) with { Input = new PartInput.Hold(field) },
                Blend(cell, left, new Place(left, cell.Height, 0d), new Place(left, 0d, 0d), s_shade),
                Handles.Grip(field),
            ]);
        });

    private static readonly Seq<WidgetStyle> s_hues = toSeq(Enumerable.Range(0, Hues)
        .Select(static at => new WidgetStyle { Fill = Some<WidgetPaint>(new WidgetPaint.Hsv((at + 0.5d) * Math.Tau / Hues, 1d, 1d, 1d)) }).ToArray());

    private static readonly Seq<GradientStop> s_shade = [new GradientStop(0d, new WidgetPaint.Hsv(0d, 0d, 0d, 1d)), new GradientStop(1d, new WidgetPaint.Hsv(0d, 0d, 0d, 0d))];

    // --- [PLOTS]

    private static readonly WidgetStyleSheet s_compact = new(HashMap(((WidgetRole.TickLabel, Option<uint>.None), new WidgetStyle { FontSize = Some<Scalar>(9d) })));

    private static readonly WidgetStyle s_faint = new() { Opacity = Some<Scalar>(0.15d) };

    private static readonly WidgetStyle s_anchored = Handles.Square with { Fill = Some<WidgetPaint>(WidgetStyleSheet.Ink) };

    public static PanelField Curve(Seq<Property> points)
        => new PanelField.Drawn(cell => points.Head.Match(
            Some: first => {
                (Place low, Place wide, Place high) = Area(cell);
                Seq<Part> grips = points.Map((point, index) =>
                    Handles.Grip(Slide(point, (low.X, wide.X), (low.Y, high.Y))) with { Style = index is 0 || index == points.Count - 1 ? s_anchored : Handles.Dot }).Strict();
                Seq<Place> through = grips.Map(Place.Of).Strict();
                return new Widget([
                    new Part(new Primitive.Path(low, wide with { Y = high.Y })) { Role = WidgetRole.Trace, Style = s_faint },
                    Edge(new Primitive.Path(low, wide), first.Measure.Components[0], RulerSide.Left),
                    Edge(new Primitive.Path(low, high), first.Measure.Components[1], RulerSide.Right),
                    .. Conversions.Present(points.Count > 2, new Part(new Primitive.Path(through)) { Role = WidgetRole.Guide }).ToSeq(),
                    new Part(new Primitive.Path(through) { Degree = int.Min(3, points.Count - 1) }) { Role = WidgetRole.Line },
                    .. grips,
                ]).Styled(s_compact);
            },
            None: static () => Widget.Empty));

    public static PanelField Histogram(Seq<double> counts) {
        double peak = counts.Max(0d);
        Seq<double> tops = counts.Map(count => peak is 0d ? 1d : 1d - (count / peak)).Strict();
        return new PanelField.Drawn(cell => {
            Scalar width = cell.Width / counts.Count;
            return counts.IsEmpty ? Widget.Empty : new Part(tops.Map<Primitive>((share, index) => {
                Scalar top = cell.Height * share;
                return new Primitive.Path(
                    new Place(width * index, cell.Height, 0d), new Place(width * (index + 1), cell.Height, 0d), new Place(width * (index + 1), top, 0d), new Place(width * index, top, 0d)) { Closed = true };
            })) { Role = WidgetRole.Indicator };
        });
    }

    public static PanelField Plot(Seq<double> values, MeasureComponent across, MeasureComponent along) {
        NumberRange shown = Shown(along);
        Seq<double> fractions = values.Map(value => shown.Scale.Fraction(shown, value)).Strict();
        return new PanelField.Drawn(cell => {
            (Place low, Place wide, Place high) = Area(cell);
            return new Widget([
                new Part(new Primitive.Samples(fractions, (low.X, wide.X), (low.Y, high.Y))) { Role = WidgetRole.Line },
                Edge(new Primitive.Path(low, wide), across, RulerSide.Left),
                Edge(new Primitive.Path(low, high), along, RulerSide.Right),
            ]).Styled(s_compact);
        });
    }

    public static PanelField Spark(Seq<double> values)
        => new PanelField.Drawn(cell => new Part(new Primitive.Samples(values, (0d, cell.Width), (cell.Height, 0d))) { Role = WidgetRole.Line });

    private static (Place Low, Place Wide, Place High) Area(CellSize cell) {
        Scalar floor = cell.Height - Inset;
        return (new Place(Inset, floor, 0d), new Place(cell.Width - Inset, floor, 0d), new Place(Inset, Inset, 0d));
    }

    private static NumberRange Shown(MeasureComponent component) => component.Range with { Low = component.Visible.T0, High = component.Visible.T1 };

    private static Part Edge(Primitive.Path along, MeasureComponent component, RulerSide side) {
        NumberRange shown = Shown(component);
        return new(new Primitive.Ruler(new Rail(along, shown.Low, shown.High) { Scale = shown.Scale }, component.Format is ValueFormat.Angle { Display: var display }
            ? Graduation.Angular(display)
            : Graduation.Number(
                shown.Decimals.IfNone(() => int.Max(0, (int)Math.Ceiling(-Math.Log10(shown.Stepped(shown.Low, 1d) - shown.Low)))),
                shown.High - shown.Low,
                component.Format)) { Spacing = 40d, Major = 5d, Medium = 4d, Minor = 3d, Side = side }) { Role = WidgetRole.Tick };
    }
}
