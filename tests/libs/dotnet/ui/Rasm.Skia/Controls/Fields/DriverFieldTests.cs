using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DriverFieldTests {
    [Fact]
    public void ADrivenChoiceIsEditedByItsDriverAndNotReplacedByAPlainItem() {
        Key heat = new Key.Named("heat");
        Driven<Fraction> number = new(Fraction.Half);
        Domain<Driven<Fraction>> offered = new Domain<Fraction>.Offered([Fraction.Half, Fraction.MaxValue]).Driven(new Driver(heat, "Kiln heat"));

        Assert.IsType<DriverField<Fraction>>(Built(number, offered));
        Assert.IsType<DriverField<Fraction>>(Built(number.Follow(heat), offered));
    }

    private static View Built<T>(T value, Domain<T> domain) where T : notnull
        => new FieldControls().Build(new Bound<T>(new Key.Named("glaze"), "Glaze", Some(value), static _ => unitIO) { Domain = domain, Settable = true }, None, None).Control;
}
