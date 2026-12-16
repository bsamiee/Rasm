using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PreferencesTests {
    [Fact]
    public Task AFailedPreferenceChangeUnwindsRepeatedWritesInReverseAndStopsBeforeTheNextOne()
        => Gen.Int[1, 20].Array[2, 12].SampleAsync(static async increments => {
            Seq<int> levels = toSeq(increments).Scan(0, static (prior, step) => prior + step);
            Atom<Seq<int>> writes = Atom(Seq(levels[0]));
            Preference<int> gain = Preference.Of(writes.ValueIO.Map(static values => values[^1]), value => writes.SwapIO(values => values.Add(value)).Map(unit));
            Preference<int> locked = Preference.Of(IO.pure(8), static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "iso")));
            Seq<IO<IO<Unit>>> attempts = levels.Tail.Bind(level => Seq(gain.Swap(level), gain.Swap(level)));
            await Expect.FailReasonAsync(Preference.Swap(attempts.Add(locked.Swap(9)).Add(gain.Swap(-1))), RhinoReason.Unwritable);
            Assert.Equal(levels.Concat(levels.Reverse().Skip(1)), writes.Value);
        });

    [Fact]
    public async Task AFailedWriteThatAlreadyChangedTheValueIsReversedEvenWhenItsRestorationAlsoFails() {
        Atom<int> first = Atom(1);
        Atom<int> last = Atom(2);
        Preference<int> gain = Preference.Of(first.ValueIO, value => writeIO(first, value).Map(unit));
        Error rejected = Fault.Of(RhinoReason.Declined, last);
        Error rollback = Fault.Of(RhinoReason.Unwritable, last);
        Preference<int> iso = Preference.Of(last.ValueIO, value => writeIO(last, value).Map(unit) >> IO.fail<Unit>(value == 2 ? rollback : rejected));

        Error failure = await Preference.Swap(gain.Swap(5), iso.Swap(7)).RequireFailureAsync();

        Assert.Equal((1, 2), (first.Value, last.Value));
        Assert.Equal(Seq(rejected, rollback), Assert.IsType<ManyErrors>(failure).Errors);
    }
}
