using System.Globalization;
using CsCheck;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.UI;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Doc;
using Rasm.Rhino;
using Rhino;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Subtraction : Component<Subtraction>, IComponentDefinition<Subtraction> {

    // --- [CONSTRUCTION]

    public Subtraction() { }

    public Subtraction(GrasshopperIO.IReader reader) : base(reader) { }

    // --- [DEFINITION]

    public static Nomen DeclaredNomen => new("Subtraction", "First value less the second", "Maths", "Tests");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<Subtraction> ports) {
        Func<IDataAccess, Fin<double>> minuend = ports.Item(new NumberParameter("Minuend", "A", "Value to subtract from", Access.Item));
        Func<IDataAccess, Fin<double>> subtrahend = ports.Item(new NumberParameter("Subtrahend", "B", "Value to subtract", Access.Item));
        Func<IDataAccess, double, Unit> difference = ports.Output(new NumberParameter("Subtraction", "D", "First value less the second", Access.Item));
        return access =>
            from a in minuend(access)
            from b in subtrahend(access)
            from kept in Fault.Unless(a >= b, RhinoReason.Invalid, b)
            select difference(access, a - b);
    }

    // --- [INPUTS]

    public static IO<(Grasshopper2.Doc.Document Document, Subtraction Component)> Placed(Seq<double> minuends, Seq<double> subtrahends) =>
        from document in use(static () => Grasshopper2.Doc.Document.NewInertDocument(), static held => IO.lift(held.Close))
        from component in DocumentEdits.Add(document, new Subtraction())
        from fed in IO.lift(() => {
            component.Parameters.Input(0).PersistentDataWeak = Garden.ITreeFromList(minuends);
            component.Parameters.Input(1).PersistentDataWeak = Garden.ITreeFromList(subtrahends);
        })
        select (document, component);

    public static Seq<double> Solved(Subtraction component) => toSeq(component.Parameters.Output(0).State.Data.Tree().TryConvert<double>(CancellationToken.None).AllItems).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class ComponentTests {

    // --- [SOLUTIONS]

    [Fact]
    public Task ComponentWritesEachMinuendLessItsSubtrahendInInputOrder() =>
        s_pairs.SampleAsync(static async pairs => {
            (Seq<double> outputs, Seq<MessageLevel> messages) = await RhinoHost.RunAsync((
                from placed in Subtraction.Placed(pairs.Map(static pair => pair.Minuend), pairs.Map(static pair => pair.Subtrahend))
                from solved in Solutions.Run(placed.Document, SolutionMode.Headless)
                select (Subtraction.Solved(placed.Component), toSeq(placed.Component.IterateOverAllMessages()).Map(static message => message.Level).Strict())).Bracket());
            Assert.Equal(pairs.Map(static pair => pair.Margin), outputs, static (want, got) => Math.Abs(want - got) <= RhinoMath.SqrtEpsilon * Math.Max(1d, Math.Abs(want)));
            Assert.Empty(messages);
        });

    [Fact]
    public Task SubtrahendAboveItsMinuendFailsTheSolutionWithTheFullComponentMessage() =>
        Gen.Int[-1_000_000, 1_000_000].Select(Gen.Int[1, 1_000_000]).SampleAsync(static async (minuend, excess) => {
            double subtrahend = (minuend + excess) * ModelGrid.Model.Absolute;
            Fault<RhinoReason> fault = await Expect<Fault<RhinoReason>>.FailAsync(
                Subtraction.Placed([minuend * ModelGrid.Model.Absolute], [subtrahend]).Bind(static placed => Solutions.Run(placed.Document, SolutionMode.Headless)).Bracket());
            Assert.Equal(RhinoReason.Unfinished, fault.Reason);
            Assert.Equal(
                [string.Create(CultureInfo.InvariantCulture, $"({nameof(Subtraction)}, {subtrahend} {RhinoReason.Invalid.Message}) {RhinoReason.Unfinished.Message}")],
                fault.Inner.ToSeq().Bind(static inner => inner.AsIterable().ToSeq()).Map(static leaf => leaf.Message));
        });

    // --- [IDENTITY]

    [Fact]
    public async Task ComponentIdentityIsTheVersionFiveUuidOfItsTypeNameUnderItsAssemblyGuid() =>
        Assert.Equal(new Guid(0x63a3bbda, 0x5032, 0x52bf, 0x98, 0x05, 0x30, 0x98, 0x34, 0xc6, 0x9d, 0xf1), await RhinoHost.RunAsync(IO.lift(static () => new Subtraction().CustomIoId).OnUiThread()));

    [Fact]
    public async Task IdentityWithoutAnOwnerFailsAsMissing() =>
        Assert.Equal(RhinoReason.Missing, (await Expect<Fault<RhinoReason>>.FailAsync(IO.lift(static () => new ValueParameter<double>().CustomIoId).OnUiThread())).Reason);

    // --- [GENERATORS]

    private static readonly Gen<Seq<(double Minuend, double Subtrahend, double Margin)>> s_pairs =
        from count in Gen.Int[0, 12]
        from subtrahends in Gen.Int[-1_000_000, 1_000_000].Array[count]
        from margins in Gen.Int[0, 1_000_000].Array[count]
        select toSeq(subtrahends.Zip(margins, static (b, margin) => (Minuend: (b + margin) * ModelGrid.Model.Absolute, Subtrahend: b * ModelGrid.Model.Absolute, Margin: margin * ModelGrid.Model.Absolute))).Strict();
}
