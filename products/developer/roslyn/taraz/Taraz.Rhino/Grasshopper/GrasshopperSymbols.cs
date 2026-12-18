using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GrasshopperSymbols(CompilationStart host) {
    private static readonly ImmutableArray<(string Access, string Read, ImmutableArray<string> Reads, string Write, ImmutableArray<string> Writes)> s_accesses = [
        ("F:Grasshopper2.Parameters.Access.Item",
            "M:Grasshopper2.Components.IDataAccess.GetItem``1(System.Int32,``0@)", [
                "O:Grasshopper2.Components.IDataAccess.GetItemWithTypeAssistant", "O:Grasshopper2.Components.IDataAccess.GetItemWithCurveAssistant",
                "O:Grasshopper2.Components.IDataAccess.GetItemWithSurfaceAssistant", "O:Grasshopper2.Components.IDataAccess.GetCurve",
                "O:Grasshopper2.Components.IDataAccess.GetTransform", "O:Grasshopper2.Components.IDataAccess.GetQuaternion",
                "O:Grasshopper2.Components.IDataAccess.GetNull", "O:Grasshopper2.Components.IDataAccess.GetMeta",
                "O:Grasshopper2.Components.IDataAccess.GetPear", "O:Grasshopper2.Components.IDataAccess.GetIPear",
                "O:Grasshopper2.Components.IDataAccess.GetIPearWithTypeAssistant", "O:Grasshopper2.Components.IDataAccess.GetIPearWithCurveAssistant",
                "O:Grasshopper2.Components.IDataAccess.GetIPearWithSurfaceAssistant", "O:Grasshopper2.Components.IDataAccess.GetIndex",
                "O:Grasshopper2.Components.IDataAccess.GetIPears", "O:Grasshopper2.Components.IDataAccess.GetPears",
            ],
            "M:Grasshopper2.Components.IDataAccess.SetItem(System.Int32,System.Object)", [
                "M:Grasshopper2.Components.IDataAccess.SetItem(System.Int32,System.Object,Grasshopper2.Data.Meta.MetaData)",
                "O:Grasshopper2.Components.IDataAccess.SetPear",
            ]),
        ("F:Grasshopper2.Parameters.Access.Twig",
            "M:Grasshopper2.Components.IDataAccess.GetTwig``1(System.Int32,Grasshopper2.Data.Twig{``0}@)", [
                "O:Grasshopper2.Components.IDataAccess.GetItemArray", "O:Grasshopper2.Components.IDataAccess.GetNullArray",
                "O:Grasshopper2.Components.IDataAccess.GetMetaArray", "O:Grasshopper2.Components.IDataAccess.GetITwig",
                "O:Grasshopper2.Components.IDataAccess.GetIndices", "O:Grasshopper2.Components.IDataAccess.GetIPears", "O:Grasshopper2.Components.IDataAccess.GetPears",
            ],
            "M:Grasshopper2.Components.IDataAccess.SetTwig(System.Int32,Grasshopper2.Data.ITwig)", [
                "M:Grasshopper2.Components.IDataAccess.SetTwig``1(System.Int32,``0[],Grasshopper2.Data.Meta.MetaData[],System.Boolean[])",
            ]),
        ("F:Grasshopper2.Parameters.Access.Tree",
            "M:Grasshopper2.Components.IDataAccess.GetTree``1(System.Int32,Grasshopper2.Data.Tree{``0}@)", [
                "O:Grasshopper2.Components.IDataAccess.GetITree", "O:Grasshopper2.Components.IDataAccess.GetSingularTreeValue",
            ],
            "M:Grasshopper2.Components.IDataAccess.SetTree(System.Int32,Grasshopper2.Data.ITree)", []),
    ];

    private static readonly ImmutableArray<(string Variability, ImmutableArray<string> Accesses)> s_variabilities = [
        ("F:Grasshopper2.Parameters.AccessVariability.None", []),
        ("F:Grasshopper2.Parameters.AccessVariability.ItemsAndTwigs", ["F:Grasshopper2.Parameters.Access.Item", "F:Grasshopper2.Parameters.Access.Twig"]),
        ("F:Grasshopper2.Parameters.AccessVariability.ItemsAndTrees", ["F:Grasshopper2.Parameters.Access.Item", "F:Grasshopper2.Parameters.Access.Tree"]),
        ("F:Grasshopper2.Parameters.AccessVariability.TwigsAndTrees", ["F:Grasshopper2.Parameters.Access.Twig", "F:Grasshopper2.Parameters.Access.Tree"]),
        ("F:Grasshopper2.Parameters.AccessVariability.ItemsAndTwigsAndTrees",
            ["F:Grasshopper2.Parameters.Access.Item", "F:Grasshopper2.Parameters.Access.Twig", "F:Grasshopper2.Parameters.Access.Tree"]),
    ];

    internal INamedTypeSymbol? Component { get; } = host.Type("T:Grasshopper2.Components.Component");

    internal INamedTypeSymbol? DataAccess { get; } = host.Type("T:Grasshopper2.Components.IDataAccess");

    internal INamedTypeSymbol? DocumentObject { get; } = host.Type("T:Grasshopper2.Doc.IDocumentObject");

    internal INamedTypeSymbol? Reader { get; } = host.Type("T:GrasshopperIO.IReader");

    internal ImmutableArray<ISymbol> Stores { get; } = host.Members("M:Grasshopper2.Doc.DocumentObject.Store(GrasshopperIO.IWriter)");

    internal ImmutableArray<ISymbol> TypeRegistrations { get; } = host.Members("O:GrasshopperIO.IO.RegisterRestorableType");

    internal ImmutableArray<ISymbol> GenericConstructions { get; } = host.Members($"O:{typeof(Type).FullName}.{nameof(Type.MakeGenericType)}");

    private readonly ImmutableArray<ISymbol> _genericDefinitions = host.Members($"M:{typeof(Type).FullName}.{nameof(Type.GetGenericTypeDefinition)}");

    internal bool IsOpenType(IOperation value)
        => value is ITypeOfOperation { TypeOperand: INamedTypeSymbol { IsUnboundGenericType: true } }
            || (value is IInvocationOperation call && IsOneOf(call.TargetMethod, _genericDefinitions));

    // --- [THREADS]

    internal ImmutableArray<ISymbol> Processes { get; } = host.Members("O:Grasshopper2.Components.Component.Process");

    internal ImmutableArray<ISymbol> Hooks { get; } = host.Members("O:Grasshopper2.Components.Component.BeforeProcess", "O:Grasshopper2.Components.Component.PreProcess");

    internal ImmutableArray<ISymbol> Threading { get; } = host.Members("P:Grasshopper2.Components.Component.Threading");

    internal IFieldSymbol? InterfaceThread { get; } = host.Members("F:Grasshopper2.Components.ThreadingState.UiSingleThreaded").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> AnimationProgress { get; } = host.Members("E:Grasshopper2.Animation.AnimationServer.Progress");

    internal ImmutableArray<ISymbol> Waits { get; } = host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait");

    internal ImmutableArray<ISymbol> Parallels { get; } = host.Members(
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.For)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.ForEach)}",
        $"O:{typeof(Parallel).FullName}.{nameof(Parallel.Invoke)}",
        "O:System.Threading.Tasks.Parallel.ForAsync",
        "O:System.Threading.Tasks.Parallel.ForEachAsync",
        $"O:{typeof(ParallelEnumerable).FullName}.{nameof(ParallelEnumerable.AsParallel)}");

    internal ImmutableArray<ISymbol> Tokens { get; } = host.Members("P:Grasshopper2.Doc.Solution.Token");

    // --- [DECLARATIONS]

    internal INamedTypeSymbol? Merit { get; } = host.Type("T:Grasshopper2.Types.Conversion.MeritAttribute");

    internal ImmutableArray<IFieldSymbol> Zilch { get; } = [.. host.Members("F:Grasshopper2.Types.Conversion.Merit.Zilch").OfType<IFieldSymbol>()];

    internal ImmutableArray<ISymbol> Registrations { get; } = host.Members(
        "M:Grasshopper2.Types.Conversion.ConversionServer.TryAddConversion(System.Reflection.MethodInfo)", "O:Grasshopper2.Types.Assistant.TypeAssistantServer.Register");

    internal ImmutableArray<ISymbol> CustomErrors { get; } = host.Members("O:Grasshopper2.Types.Conversion.ConversionRepository.CustomError");

    internal INamedTypeSymbol? Setting { get; } = host.Type("T:Grasshopper2.Settings.Setting`1");

    internal ImmutableArray<ITypeSymbol> SettingTypes { get; } = [
        .. new[] { SpecialType.System_String, SpecialType.System_Boolean, SpecialType.System_Int32,
            SpecialType.System_Single, SpecialType.System_Double, SpecialType.System_DateTime }
            .Select(host.Compilation.GetSpecialType),
        .. host.Members("T:System.Guid", "T:System.TimeSpan", "T:Eto.Drawing.Color",
            "T:Eto.Drawing.SizeF", "T:Eto.Drawing.PointF", "T:Eto.Drawing.RectangleF").OfType<ITypeSymbol>(),
    ];

    private readonly INamedTypeSymbol? _storable = host.Type("T:GrasshopperIO.IStorable");

    internal bool IsStorable(ITypeSymbol type) => type.AllInterfaces.Prepend(type).Any(contract => IsSame(contract, _storable));

    internal ImmutableArray<ISymbol> SandBoxEvents { get; } = host.Members("F:Grasshopper2.Settings.SandBoxChanged");

    internal ImmutableArray<ISymbol> ParameterAdders { get; } = host.Members(
        "O:Grasshopper2.Components.InputAdder.Add", "O:Grasshopper2.Components.OutputAdder.Add", "O:Grasshopper2.Components.ModularInputAdder.Add",
        "O:Grasshopper2.Components.ModularInputAdder.AddHidden", "O:Grasshopper2.Components.ModularOutputAdder.Add", "O:Grasshopper2.Components.ComponentParameters.AddInput",
        "O:Grasshopper2.Components.ComponentParameters.AddOutput");

    internal INamedTypeSymbol? Parameter { get; } = host.Type("T:Grasshopper2.Parameters.IParameter");

    // --- [DATA]

    internal ImmutableArray<ISymbol> InputDeclarations { get; } = host.Members("O:Grasshopper2.Components.Component.AddInputs");

    internal ImmutableArray<ISymbol> OutputDeclarations { get; } = host.Members("O:Grasshopper2.Components.Component.AddOutputs");

    internal ImmutableArray<ISymbol> UnitScales { get; } = host.Members("O:Grasshopper2.Components.IDataAccess.GetUnitScaling");

    internal ImmutableArray<(ISymbol Access, ISymbol Preferred, ImmutableArray<ISymbol> Members)> Reads { get; } = [
        .. from row in s_accesses
           from access in host.Members(row.Access)
           from read in host.Members(row.Read)
           select (access, read, host.Members([row.Read, .. row.Reads])),
    ];

    internal ImmutableArray<(ISymbol Access, ISymbol Preferred, ImmutableArray<ISymbol> Members)> Writes { get; } = [
        .. from row in s_accesses
           from access in host.Members(row.Access)
           from write in host.Members(row.Write)
           select (access, write, host.Members([row.Write, .. row.Writes])),
    ];

    internal ImmutableArray<ISymbol> AccessVariability { get; } = host.Members(
        "P:Grasshopper2.Parameters.IParameter.AccessVariability", "P:Grasshopper2.Parameters.AbstractParameter.AccessVariability");

    internal ImmutableArray<(object Value, ImmutableArray<ISymbol> Accesses)> VariabilityAccesses { get; } = [
        .. from row in s_variabilities
           from value in host.Members(row.Variability).OfType<IFieldSymbol>().Select(static variability => variability.ConstantValue).OfType<object>()
           select (value, host.Members(row.Accesses)),
    ];

    private readonly ImmutableArray<ISymbol> _trees = host.Members(
        "T:Grasshopper2.Data.Tree`1", "T:Grasshopper2.Data.ITree", "T:Grasshopper2.Data.Twig`1", "T:Grasshopper2.Data.ITwig",
        "T:Grasshopper2.Data.Path", "T:Grasshopper2.Data.Paths", "T:Grasshopper2.Data.Modifiers", "T:Grasshopper2.Data.Meta.MetaData");

    internal ImmutableArray<ISymbol> TreeEdits
        => field.IsDefault
            ? field = [
                .. from owner in _trees.OfType<INamedTypeSymbol>()
                   from method in owner.GetMembers().OfType<IMethodSymbol>()
                   where method is { MethodKind: MethodKind.Ordinary, IsStatic: false }
                       && (IsSame(owner, method.ReturnType) || (IsOneOf(method.ReturnType, _trees) && owner.AllInterfaces.Any(contract => IsSame(contract, method.ReturnType))))
                   select method,
            ]
            : field;
}
