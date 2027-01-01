using System.Globalization;
using NodaTime;
using Rasm.Editing;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interactions;
using Rasm.Skia.Tests.Rendering;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DateFieldTests(RasterFixture ui) {
    private static readonly LocalDate s_day = new(2024, 3, 15);
    private readonly Atom<Seq<Edit<LocalDate>>> _edits = Atom(Seq<Edit<LocalDate>>());
    private Seq<View> Calendar => Flattened(new DateField<LocalDate>(RasterFixture.Recorded(new Key.Named("date"), "Date", Some(s_day), _edits)), ui.Context);

    [Fact]
    public void OpeningADateCalendarTitlesItWithTheCultureYearMonthPattern() {
        CultureInfo culture = ui.Context.Format.Culture;
        View.Opening calendar = Assert.Single(Calendar.OfType<View.Opening>());

        Assert.Contains(s_day.ToDateOnly().ToString(culture.DateTimeFormat.YearMonthPattern, culture), Texts(Flattened(calendar.Opened.Value, ui.Context)), StringComparer.Ordinal);
        Assert.Empty(_edits.Value);
    }

    [Fact]
    public void AHalfTypedDateIsNotRefusedUntilItIsConfirmed() {
        Interaction.Enter entry = Assert.Single(Calendar.Choose(static view => view.Behavior.Interaction).OfType<Interaction.Enter>());

        _ = entry.Text.Write(EditPhase.Preview, "2024-04-").Run();
        Assert.Empty(_edits.Value);
        Assert.True(entry.Validate("2024-04-").IsFail);

        _ = entry.Text.Write(EditPhase.Preview, "2024-04-02").Run();
        Assert.Equal(new LocalDate(2024, 4, 2), Assert.Single(_edits.Value).Change(s_day).ThrowIfFail());
    }
}
