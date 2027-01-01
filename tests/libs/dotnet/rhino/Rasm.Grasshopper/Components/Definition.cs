using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Definition {
    internal static TObject Create<T, TObject>() where T : IDefined<ObjectDefinition> where TObject : IDocumentObject
        => Hosting.Create<T, TObject>().ThrowIfFail();

    internal static IO<(Document Document, Component Component)> With<T>(params Seq<ITree> inputs) where T : IDefined<ObjectDefinition>
        => from document in GrasshopperHost.Inert
           from component in IO.lift(() => {
               Component stage = Create<T, Component>();
               Assert.True(document.Objects.Add(stage));
               _ = inputs.AsIterable().Iter((tree, index) => stage.Parameters.Input(index).PersistentDataWeak = tree);
               return stage;
           }).OnMainThread
           select (document, component);

    internal static IO<Seq<T>> Solved<T>((Document Document, Component Component) graph) where T : notnull
        => from report in graph.Document.Solve(SolutionMode.Headless)
           from values in IO.lift(() => report.Valid().Map(_ => toSeq(Output<T>(graph.Component).AllItems).Strict())).OnMainThread
           select values;

    internal static IO<(Seq<T> Edited, Seq<T> Original, Seq<T> Replayed)> Replayed<T>((Document Document, Component Component) graph) where T : notnull
        => from edited in Solved<T>(graph)
           from undone in graph.Document.Undo()
           from original in Solved<T>(graph)
           from redone in graph.Document.Redo()
           from replayed in Solved<T>(graph)
           from moved in IO.lift(() => Assert.Equal((true, true), (undone, redone)))
           select (edited, original, replayed);

    internal static Tree<T> Output<T>(Component component, int index = 0) where T : notnull
        => component.Parameters.Output(index).Solved<T>(TestContext.Current.CancellationToken).ThrowIfFail();

    internal static Seq<Message> Messages(SolutionReport report, MessageLevel level)
        => report.Messages.Filter(row => row.Message.Level == level).Map(static row => row.Message).Strict();

    internal static bool Wired(IParameter source, IParameter target) => Assert.Single(Seq(source.Outputs.IndexOf(target.InstanceId) >= 0, target.Inputs.IndexOf(source.InstanceId) >= 0).Distinct());
}

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Subtraction : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6e32c3f3, 0x7f19, 0x578a, 0xbf, 0x3f, 0x12, 0xff, 0xb0, 0xed, 0x9c, 0x0b),
        static Fin<double> (double minuend, double subtrahend) => Fault.Unless(minuend >= subtrahend, RhinoReason.Invalid, subtrahend).Map(_ => minuend - subtrahend));
}
