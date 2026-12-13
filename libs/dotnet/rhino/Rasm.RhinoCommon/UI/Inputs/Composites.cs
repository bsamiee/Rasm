using Eto.Forms;
using NodaTime;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PointRow(Option<Point3d> Value, Func<Edit<Point3d>, IO<Unit>> Edited) : IRow<PointRow> {
    public Space Space { get; init; } = Space.Model;

    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<PointRow>.Realize(IO<PointRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from doc in scope.DocumentIO
           from fields in Seq(0, 1, 2).TraverseM(_ =>
               from field in use(static () => Values.Fielded(new NumericUpDownWithUnitParsing()))
               from measured in NumberFields.Measured(field, doc, first.Space)
               from digits in Values.Digits(field)
               select field).As()
           let axes = fields.Map(static field => Values.Numeric(field)).Strict()
           from shows in fields.Map(static (field, axis) => (Field: field, Axis: axis)).TraverseM(held =>
               Values.Bound(held.Field, axes[held.Axis], Values.Stepping, None, first.Value.Map(point => point[held.Axis]), edit =>
                   from row in latest
                   from sent in axes.Traverse(static axis => axis.DataValue).As()
                       .Traverse(at => row.Edited(edit.Mapped(_ => new Point3d(at[0], at[1], at[2])))).As()
                   select unit)).As()
           from line in RowTable.Lined(fields.Map(static field => new TableCell(field, scaleWidth: true)))
           select new RowCells(line, latest.Bind(row => shows.Map((show, axis) => show(row.Value.Map(point => point[axis]))).TraverseM(static shown => shown).As()).Map(unit));
}

public sealed record DateSpanRow(Option<DateInterval> Value, DateInterval Limits, Func<Edit<DateInterval>, IO<Unit>> Edited) : IRow<DateSpanRow> {
    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<DateSpanRow>.Realize(IO<DateSpanRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from start in use(static () => new DateTimePicker { Mode = DateTimePickerMode.Date })
           from end in use(static () => new DateTimePicker { Mode = DateTimePickerMode.Date })
           from showStart in Values.Bound(start, Dated(start), static _ => false, None, first.Value.Map(static span => span.Start), edit =>
               latest.Bind(row => row.Edited(edit.Mapped(day => new DateInterval(day, LocalDate.FromDateTime(end.Value ?? row.Limits.End.ToDateTimeUnspecified()))))))
           from showEnd in Values.Bound(end, Dated(end), static _ => false, None, first.Value.Map(static span => span.End), edit =>
               latest.Bind(row => row.Edited(edit.Mapped(day => new DateInterval(LocalDate.FromDateTime(start.Value ?? row.Limits.Start.ToDateTimeUnspecified()), day)))))
           from line in RowTable.Lined([new TableCell(start, scaleWidth: true), new TableCell(end, scaleWidth: true)])
           select new RowCells(line,
               from row in latest
               from bounded in IO.lift(() => {
                   (start.MinDate, end.MaxDate) = (row.Limits.Start.ToDateTimeUnspecified(), row.Limits.End.ToDateTimeUnspecified());
                   (start.MaxDate, end.MinDate) = (row.Value.Map(static span => span.End).IfNone(row.Limits.End).ToDateTimeUnspecified(), row.Value.Map(static span => span.Start).IfNone(row.Limits.Start).ToDateTimeUnspecified());
               })
               from startShown in showStart(row.Value.Map(static span => span.Start))
               from endShown in showEnd(row.Value.Map(static span => span.End))
               select unit);

    private static BindableBinding<DateTimePicker, Option<LocalDate>> Dated(DateTimePicker picker)
        => picker.ValueBinding.Convert(static held => Optional(held).Map(LocalDate.FromDateTime), static held => held.Map(static day => day.ToDateTimeUnspecified()).ToNullable());
}
