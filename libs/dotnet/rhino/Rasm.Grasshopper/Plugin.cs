using System.Reflection;
using System.Runtime.CompilerServices;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.Grasshopper;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PluginShell {

    public static (Action OnLoaded, IIcon Icon) Plugin<TDefinition>(Plugin host) where TDefinition : IDefined<PlugInDefinition>
        => Hosted(host, typeof(TDefinition).Assembly, TDefinition.Definition);

    public static (Action OnLoaded, IIcon Icon) Import<TDefinition>(Plugin host) where TDefinition : IDefined<FileDefinition<FileReadOptions>>
        => Hosted(host, typeof(TDefinition).Assembly, TDefinition.Definition.PlugIn);

    public static (Action OnLoaded, IIcon Icon) Export<TDefinition>(Plugin host) where TDefinition : IDefined<FileDefinition<FileWriteOptions>>
        => Hosted(host, typeof(TDefinition).Assembly, TDefinition.Definition.PlugIn);

    public static (Action OnLoaded, IIcon Icon) Render<TDefinition>(Plugin host) where TDefinition : IDefined<RendererDefinition>
        => Hosted(host, typeof(TDefinition).Assembly, TDefinition.Definition.PlugIn);

    private static (Action OnLoaded, IIcon Icon) Hosted(Plugin host, Assembly assembly, PlugInDefinition definition)
        => (() => PlugInRegistry.Identity(assembly)
                .Bind(static id => InputPath.Of(PlugIn.PathFromId(id)))
                .Bind(static path => PlugInRegistry.LoadPlugIn(path).RunSafe())
                .Bind(_ => Session.RunSafe(
                    Products.Each(IO.lift(() => {
                        (Seq<Type> owned, Seq<Type> declined) = PlugInRegistry.Types(assembly)
                            .Filter(static type => type is { IsAbstract: false, IsVisible: false, ContainsGenericParameters: false }
                                && type.IsAssignableTo(typeof(IDocumentObject)) && type.GetConstructor(Type.EmptyTypes) is not null)
                            .Partition(type => Registered(type, host));
                        Objects(host) = [.. Objects(host) ?? [], .. owned];
                        return Fault.Unless(declined.IsEmpty, RhinoReason.Declined, declined);
                    }).Cons(definition.Grasshopper))
                        .Map(unit).BracketFail().Scoped(),
                    CancellationToken.None))
                .ThrowIfFail(),
            Optional(AbstractIcon.FromResource(IconResource.Mark, assembly)).IfNone(() => StandardIcons.LetterDisc(host.Name)));

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_objects")]
    private static extern ref Type[]? Objects(Plugin host);

    private static bool Registered(Type type, Plugin host)
        => GrasshopperIO.IO.ValidateIStorable(type, out _)
        && GrasshopperIO.IO.TryGetIoId(type, out Guid id)
        && (GrasshopperIO.IO.RegisterRestorableType(type, id) || GrasshopperIO.IO.ResolveType(id) == type)
        && ObjectProxies.RegisterObject(type, host);
}
