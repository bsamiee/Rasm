using System.Globalization;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Tests.Rendering;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DateFieldTests(RasterFixture ui) {
    [Fact]
    public void OpeningADateCalendarTitlesItWithTheCultureYearMonthPattern() {
        Context context = ui.Context;
        CultureInfo culture = context.Format.Culture;
        DateOnly day = new(2024, 3, 15);
        DateField<LocalDate> field = new(new Bound<LocalDate>(new Key.Named("date"), "Date", Some(LocalDate.FromDateOnly(day)), static _ => unitIO) { Settable = true });
        View.Opening calendar = Assert.Single(Flattened(field, context).OfType<View.Opening>());

        Assert.Contains(day.ToString(culture.DateTimeFormat.YearMonthPattern, culture), Texts(Flattened(calendar.Opened.Value, context)), StringComparer.Ordinal);
    }
}
