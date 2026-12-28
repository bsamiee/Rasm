using CsCheck;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Conversion;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal closed record Wear {
    public sealed record Even(double Share) : Wear;

    public sealed record Edged(Brep Body) : Wear;
}

internal sealed class WearType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Wear>(new(0x5e0b7f52, 0x3c1d, 0x4a6e, 0x9d, 0x27, 0x61, 0xb8, 0x0f, 0xc4, 0x93, 0x1a));
}

internal sealed class Weathering : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x0c4e8d61, 0x7f25, 0x4b93, 0xa8, 0x1e, 0x35, 0xd2, 0x96, 0x7b, 0x40, 0xef),
        static (Wear wear) => wear switch { Wear.Even => nameof(Wear.Even), Wear.Edged => nameof(Wear.Edged) });
}

internal sealed class FormerWeathering : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xd17a35b8, 0x94c6, 0x4f02, 0x8b, 0x5d, 0xe9, 0x4c, 0x28, 0x71, 0xa6, 0x03),
        static (double wear) => wear);
}

internal sealed class SequenceType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<SequenceNumber>(new(0x127db764, 0xce60, 0x40a9, 0xb3, 0xb7, 0xb4, 0xc7, 0x01, 0x28, 0x26, 0xe3));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ConversionTests {
    [Fact]
    public Task AnIntegerKeyRoundsAtHalfStepsAndRejectsBothEndsOutsideItsDomain()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Gen.Int[0, int.MaxValue - 1].Sample(static lower => {
                Assert.True(ConversionServer.ConvertTQ(double.BitDecrement(lower + 0.5), out SequenceNumber below));
                Assert.True(ConversionServer.ConvertTQ(lower + 0.5, out SequenceNumber tie));
                Assert.Equal((lower, lower + 1), ((int)below, (int)tie));
            });
            Assert.All([-0.5, int.MaxValue + 0.5], static outside => Assert.False(ConversionServer.ConvertTQ<double, SequenceNumber>(outside, out _)));
        }));

    // --- [STORED_SOCKETS]

    [Fact]
    public Task ASocketThatWasANumberKeepsItsWireValueAndLabelWhenTheComponentReopens()
        => RhinoHost.RunAsync((
            from former in Definition.With<FormerWeathering>(Garden.TreeFromList([0.25]))
            from current in Definition.With<Weathering>()
            from observed in IO.lift(() => {
                IParameter number = former.Component.Parameters.Input(0);
                Guid source = Guid.NewGuid();
                number.UserName = "Rain";
                _ = number.Inputs.Mimic([source]);
                Node archive = Node.Create();
                former.Component.Store(archive);
                Component reopened = Assert.IsType<Component>(Activator.CreateInstance(current.Component.GetType(), archive), exactMatch: false);
                IParameter<Wear> socket = Assert.IsType<IParameter<Wear>>(reopened.Parameters.Input(0), exactMatch: false);
                Assert.Equal((number.InstanceId, "Rain"), (socket.InstanceId, socket.UserName));
                Assert.Equal([source], socket.Inputs.ToArray());
                Assert.Equal(new Wear.Even(0.25), Assert.Single(socket.PersistentData.NonNullItems));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task ValuesStoredUnderAnEarlierNameOfTheirTypeStillOpen()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Weathering>(Garden.TreeFromList([0.25]))
            from observed in IO.lift(() => {
                IParameter socket = graph.Component.Parameters.Input(0);
                Node archive = Node.Create();
                socket.Store(archive);
                Assert.IsType<Node>(archive.FindNode(nameof(IParameter<>.PersistentData))).ReplaceItem(new Item("τ", "Former.Rain, Former"));
                IParameter<Wear> reopened = Assert.IsType<IParameter<Wear>>(Activator.CreateInstance(socket.GetType(), archive), exactMatch: false);
                Assert.Equal(new Wear.Even(0.25), Assert.Single(reopened.PersistentData.NonNullItems));
            })
            select unit).Bracket().OnMainThread);
}
