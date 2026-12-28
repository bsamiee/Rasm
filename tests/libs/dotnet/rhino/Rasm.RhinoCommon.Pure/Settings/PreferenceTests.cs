using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PreferenceTests {
    [Fact]
    public async Task AFailedChangeUnwindsRepeatedWritesInReverseAndStopsBeforeTheNextOne() {
        Atom<Seq<int>> writes = Atom(Seq(1));
        Preference<int> gain = Preference.Of(writes.ValueIO.Map(static values => values[^1]), value => writes.SwapIO(values => values.Add(value)).Map(unit));
        Preference<int> locked = Preference.Of(IO.pure(8), static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "iso")));

        await Expect.FailReasonAsync(Preference.Swap(gain.Swap(2), gain.Swap(2), gain.Swap(5), locked.Swap(9), gain.Swap(-1)), RhinoReason.Unwritable);

        Assert.Equal(Seq(1, 2, 5, 2, 1), writes.Value);
    }

    [Fact]
    public async Task AFailedWriteThatAlreadyChangedTheValueIsReversedEvenWhenItsRestorationAlsoFails() {
        Atom<int> first = Atom(1);
        Atom<int> last = Atom(2);
        Preference<int> gain = Preference.Of(first.ValueIO, value => writeIO(first, value).Map(unit));
        Error rejected = Fault.Of(RhinoReason.Declined, last);
        Error rollback = Fault.Of(RhinoReason.Unwritable, last);
        Preference<int> iso = Preference.Of(last.ValueIO, value => writeIO(last, value).Map(unit) >> IO.fail<Unit>(value is 2 ? rollback : rejected));

        Error failure = await Preference.Swap(gain.Swap(5), iso.Swap(7)).RequireFailureAsync();

        Assert.Equal((1, 2), (first.Value, last.Value));
        Assert.Equal(Seq(rejected, rollback), Assert.IsType<ManyErrors>(failure).Errors);
    }
}
