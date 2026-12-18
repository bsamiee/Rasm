using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

internal static class Definition {
    internal static TObject Create<T, TObject>() where T : IDefined<ObjectDefinition> where TObject : IDocumentObject
        => Assert.IsType<TObject>(Activator.CreateInstance(GrasshopperIO.IO.ResolveType(T.Definition.Id)), exactMatch: false);

    internal static IO<(Document Document, Component Component)> With<T>(params Seq<ITree> inputs) where T : IDefined<ObjectDefinition>
        => from document in GrasshopperHost.Inert
           from component in IO.lift(() => {
               Component stage = Create<T, Component>();
               Assert.True(document.Objects.Add(stage));
               _ = inputs.AsIterable().Iter((tree, index) => stage.Parameters.Input(index).PersistentDataWeak = tree);
               return stage;
           }).OnMainThread
           select (document, component);

    internal static Tree<T> Output<T>(Component component, int index = 0) where T : notnull
        => GrasshopperHost.Output<T>(component.Parameters.Output(index), TestContext.Current.CancellationToken).ThrowIfFail();

    internal static bool Wired(IParameter source, IParameter target) => Assert.Single(Seq(source.Outputs.IndexOf(target.InstanceId) >= 0, target.Inputs.IndexOf(source.InstanceId) >= 0).Distinct());
}
