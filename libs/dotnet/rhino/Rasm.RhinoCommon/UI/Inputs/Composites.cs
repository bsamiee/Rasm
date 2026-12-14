using Eto.Forms;
using NodaTime;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.Traversals;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PointRow(RowValue<Point3d> Value) : IRow<PointRow> {
    public Space Space { get; init; } = Space.Model;

    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<PointRow>.Realize(IO<PointRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from doc in scope.DocumentIO
           from editor in RowEditor<Point3d>.Open(latest.Map(static row => row.Value))
           from fields in Seq(0, 1, 2).MapM(axis =>
               from field in use(static () => Values.Fielded(new NumericUpDownWithUnitParsing()))
               from digits in Values.Digits(field)
               select (Axis: axis, Field: field, Binding: Values.Numeric(field)))
           from measured in NumberFields.Measured(doc, first.Space, fields.Map(static held => held.Field))
           from shows in fields.MapM(held => Values.Bound(held.Field, held.Binding, Values.Stepping, None, edit =>
               from entered in IO.lift(() => fields.Traverse(static axis => axis.Binding.DataValue).As().Map(static at => new Point3d(at[0], at[1], at[2])))
               from sent in editor.Changed(edit.Mapped<Func<Option<Point3d>, Fin<Option<Point3d>>>>(value => prior => (prior | entered).Map(point => Moved(point, held.Axis, value))))
               select unit))
           from line in Containers.Grid(new TableRow(fields.Map(static held => new TableCell(held.Field, scaleWidth: true))))
           let shown = shows.Map((show, axis) => editor.At(point => point[axis], (point, value) => Moved(point, axis, value)).Shown.Bind(show)).MapM(static step => step).Map(unit)
           from following in editor.Following(shown)
           select new RowCells(line, shown >> following);

    private static Point3d Moved(Point3d point, int axis, double value) => new(axis is 0 ? value : point.X, axis is 1 ? value : point.Y, axis is 2 ? value : point.Z);
}

public sealed record DateSpanRow(RowValue<DateInterval> Value, DateInterval Limits) : IRow<DateSpanRow> {
    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<DateSpanRow>.Realize(IO<DateSpanRow> latest, LocalizeStringPair label, RowScope scope)
        => from editor in RowEditor<DateInterval>.Open(latest.Map(static row => row.Value))
           from start in use(static () => new DateTimePicker { Mode = DateTimePickerMode.Date })
           from end in use(static () => new DateTimePicker { Mode = DateTimePickerMode.Date })
           from showStart in Dated(start, editor, latest, static (span, day) => new DateInterval(day, LocalDate.Max(day, span.End)))
           from showEnd in Dated(end, editor, latest, static (span, day) => new DateInterval(LocalDate.Min(day, span.Start), day))
           from line in Containers.Grid(new TableRow(new TableCell(start, scaleWidth: true), new TableCell(end, scaleWidth: true)))
           let shown =
               from row in latest
               from span in editor.Shown
               let held = span.IfNone(row.Limits)
               from bounded in IO.lift(() => {
                   (start.MinDate, end.MaxDate) = (row.Limits.Start.ToDateTimeUnspecified(), row.Limits.End.ToDateTimeUnspecified());
                   (start.MaxDate, end.MinDate) = (held.End.ToDateTimeUnspecified(), held.Start.ToDateTimeUnspecified());
               })
               from startShown in showStart(span.Map(static dates => dates.Start))
               from endShown in showEnd(span.Map(static dates => dates.End))
               select unit
           from following in editor.Following(shown)
           select new RowCells(line, shown >> following);

    private static IO<Func<Option<LocalDate>, IO<Unit>>> Dated(
        DateTimePicker picker, RowEditor<DateInterval> editor, IO<DateSpanRow> latest, Func<DateInterval, LocalDate, DateInterval> placed)
        => Values.Bound(
            picker,
            picker.ValueBinding.Convert(static held => Optional(held).Map(LocalDate.FromDateTime), static held => held.Map(static day => day.ToDateTimeUnspecified()).ToNullable()),
            static _ => false,
            None,
            edit => latest.Bind(row => editor.Changed(edit.Mapped(day => fun((Option<DateInterval> held) => (Fin<Option<DateInterval>>)Some(placed(held.IfNone(row.Limits), day)))))));
}
