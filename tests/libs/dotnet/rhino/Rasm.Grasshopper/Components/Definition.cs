using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

internal static class Definition {
    internal static IO<(Document Document, ModularComponent Component)> With<T>(params Seq<ITree> inputs) where T : IDefined<ObjectDefinition>
        => from document in GrasshopperHost.Inert
           from component in IO.lift(() => {
               ModularComponent stage = Assert.IsType<ModularComponent>(Activator.CreateInstance(GrasshopperIO.IO.ResolveType(T.Definition.Id)), exactMatch: false);
               Assert.True(document.Objects.Add(stage));
               _ = inputs.AsIterable().Iter((tree, index) => stage.Parameters.Input(index).PersistentDataWeak = tree);
               return stage;
           }).OnMainThread
           select (document, component);

    internal static Tree<T> Output<T>(Component component, int index = 0) where T : notnull {
        ITree tree = component.Parameters.Output(index).State.Data.Tree();
        Assert.All(tree.NonNullItems, static item => Assert.IsType<T>(item));
        return Assert.IsType<Tree<T>>(tree.TryConvert<T>(TestContext.Current.CancellationToken), exactMatch: false);
    }

    internal static bool Wired(IParameter source, IParameter target) => source.Outputs.IndexOf(target.InstanceId) >= 0 && target.Inputs.IndexOf(source.InstanceId) >= 0;
}
