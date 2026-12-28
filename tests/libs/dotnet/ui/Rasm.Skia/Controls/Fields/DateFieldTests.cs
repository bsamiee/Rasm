using System.Globalization;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interactions;
using Rasm.Skia.Tests.Rendering;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DateFieldTests(RasterFixture ui) {
    [Fact]
    public void OpeningADateCalendarTitlesItWithTheCultureYearMonthPattern() {
        CultureInfo culture = ui.Context.Format.Culture;
        LocalDate day = new(2024, 3, 15);
        DateField<LocalDate> field = new(new Bound<LocalDate>(new Key.Named("date"), "Date", Some(day), static _ => unitIO) { Settable = true });
        View.Opening calendar = Assert.Single(Flattened(field, ui.Context).OfType<View.Opening>());

        Assert.Contains(day.ToDateOnly().ToString(culture.DateTimeFormat.YearMonthPattern, culture), Texts(Flattened(calendar.Opened.Value, ui.Context)), StringComparer.Ordinal);
    }

    [Fact]
    public void AHalfTypedDateIsNotRefusedUntilItIsConfirmed() {
        Atom<Seq<Edit<LocalDate>>> edits = Atom(Seq<Edit<LocalDate>>());
        LocalDate held = new(2024, 3, 15);
        DateField<LocalDate> field = new(new Bound<LocalDate>(new Key.Named("date"), "Date", Some(held), Observe(edits)) { Settable = true });
        Interaction.Enter entry = Assert.Single(Flattened(field, ui.Context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Enter>());

        _ = entry.Text.Write(EditPhase.Preview, "2024-04-").Run();
        Assert.Empty(edits.Value);
        Assert.True(entry.Validate("2024-04-").IsFail);

        _ = entry.Text.Write(EditPhase.Preview, "2024-04-02").Run();
        Assert.Equal(new LocalDate(2024, 4, 2), Assert.Single(edits.Value).Change(held).ThrowIfFail());
    }
}
