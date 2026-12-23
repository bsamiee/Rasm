using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class GrasshopperSymbols(CompilationStart host) {
    private static readonly ImmutableArray<(string Level, ImmutableArray<string> Reads, ImmutableArray<string> Writes)> s_accesses = [
        ("Item", [
            "GetItemWithTypeAssistant", "GetItemWithCurveAssistant", "GetItemWithSurfaceAssistant", "GetCurve", "GetTransform", "GetQuaternion", "GetNull", "GetMeta", "GetPear",
            "GetIPear", "GetIPearWithTypeAssistant", "GetIPearWithCurveAssistant", "GetIPearWithSurfaceAssistant", "GetIndex", "GetIPears", "GetPears",
        ], ["SetPear"]),
        ("Twig", ["GetItemArray", "GetNullArray", "GetMetaArray", "GetITwig", "GetIndices", "GetIPears", "GetPears"], []),
        ("Tree", ["GetITree", "GetSingularTreeValue"], []),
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

    internal ImmutableArray<ISymbol> Processes { get; } = host.Members("M:Grasshopper2.Components.Component.Process(Grasshopper2.Components.IDataAccess)");

    internal IMethodSymbol? BatchProcess { get; } = host.Members(
        "M:Grasshopper2.Components.Component.Process(Grasshopper2.Components.IDataAccess[],System.Threading.CancellationToken)").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Compute { get; } = host.Members(
        "M:Grasshopper2.Components.Component.ComputeInternal(Grasshopper2.Doc.Solution,Grasshopper2.Doc.CallStack)");

    internal ImmutableArray<ISymbol> Iterations { get; } = host.Members("P:Grasshopper2.Components.IDataAccess.Iterations");

    internal ImmutableArray<ISymbol> Hooks { get; } = host.Members(
        "M:Grasshopper2.Components.Component.BeforeProcess(Grasshopper2.Doc.Solution)", "M:Grasshopper2.Components.Component.PreProcess(Grasshopper2.Doc.Solution)");

    internal ImmutableArray<ISymbol> OutputHooks { get; } = host.Members(
        "M:Grasshopper2.Components.Component.PostProcess(Grasshopper2.Doc.Solution,Grasshopper2.Doc.FleetingCustomData)",
        "M:Grasshopper2.Components.Component.PostProcessTree(Grasshopper2.Data.ITree,System.Int32,Grasshopper2.Doc.Solution)");

    internal ImmutableArray<ISymbol> Threading { get; } = host.Members("P:Grasshopper2.Components.Component.Threading");

    internal IFieldSymbol? InterfaceThread { get; } = host.Members("F:Grasshopper2.Components.ThreadingState.UiSingleThreaded").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> AnimationProgress { get; } = host.Members("E:Grasshopper2.Animation.AnimationServer.Progress");

    internal ImmutableArray<ISymbol> Waits { get; } = host.Members("O:Grasshopper2.Doc.SolutionServer.StartWait");

    internal ImmutableArray<ISymbol> Starts { get; } = host.Members("O:Grasshopper2.Doc.SolutionServer.Start");

    internal ImmutableArray<ISymbol> Tokens { get; } = host.Members("P:Grasshopper2.Doc.Solution.Token");

    // --- [DECLARATIONS]

    internal INamedTypeSymbol? Merit { get; } = host.Type("T:Grasshopper2.Types.Conversion.MeritAttribute");

    internal IFieldSymbol? Zilch { get; } = host.Members("F:Grasshopper2.Types.Conversion.Merit.Zilch").OfType<IFieldSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Registrations { get; } = host.Members(
        "M:Grasshopper2.Types.Conversion.ConversionServer.TryAddConversion(System.Reflection.MethodInfo)", "O:Grasshopper2.Types.Assistant.TypeAssistantServer.Register");

    internal ImmutableArray<ISymbol> CustomErrors { get; } = host.Members("O:Grasshopper2.Types.Conversion.ConversionRepository.CustomError");

    internal INamedTypeSymbol? Setting { get; } = host.Type("T:Grasshopper2.Settings.Setting`1");

    internal ImmutableArray<ISymbol> SettingTypes { get; } = host.Members(
        $"T:{typeof(string).FullName}", $"T:{typeof(bool).FullName}", $"T:{typeof(int).FullName}", $"T:{typeof(float).FullName}", $"T:{typeof(double).FullName}",
        $"T:{typeof(DateTime).FullName}", $"T:{typeof(Guid).FullName}", $"T:{typeof(TimeSpan).FullName}",
        "T:Eto.Drawing.Color", "T:Eto.Drawing.SizeF", "T:Eto.Drawing.PointF", "T:Eto.Drawing.RectangleF");

    private readonly INamedTypeSymbol? _storable = host.Type("T:GrasshopperIO.IStorable");

    internal bool IsStorable(ITypeSymbol type) => _storable is not null && type.AllInterfaces.Prepend(type).Any(contract => IsSame(contract, _storable));

    internal ImmutableArray<ISymbol> SandBoxEvents { get; } = host.Members("F:Grasshopper2.Settings.SandBoxChanged");

    internal ImmutableArray<ISymbol> ParameterAdders { get; } = host.Members([
        .. from direction in new[] { "Input", "Output" }
           from id in new[] { $"{direction}Adder.Add", $"Modular{direction}Adder.Add", $"Modular{direction}Adder.AddHidden", $"ComponentParameters.Add{direction}" }
           select $"O:Grasshopper2.Components.{id}",
    ]);

    internal INamedTypeSymbol? Parameter { get; } = host.Type("T:Grasshopper2.Parameters.IParameter");

    // --- [DATA]

    internal ImmutableArray<ISymbol> RegularAdders { get; } = host.Members("P:Grasshopper2.Components.ModularInputAdder.RegularAdder", "P:Grasshopper2.Components.ModularOutputAdder.RegularAdder");

    internal ImmutableArray<(IFieldSymbol Access, ImmutableArray<IMethodSymbol> Reads, ImmutableArray<IMethodSymbol> Writes)> Accesses
        => field.IsDefault ? field = [
            .. from row in s_accesses
               from access in host.Members($"F:Grasshopper2.Parameters.Access.{row.Level}").OfType<IFieldSymbol>()
               select (access, GetMethods(DataAccess, [$"Get{row.Level}", .. row.Reads]), GetMethods(DataAccess, [$"Set{row.Level}", .. row.Writes])),
        ] : field;

    internal ImmutableArray<ISymbol> AccessVariability { get; } = host.Members(
        "P:Grasshopper2.Parameters.IParameter.AccessVariability", "P:Grasshopper2.Parameters.AbstractParameter.AccessVariability");

    internal ImmutableDictionary<object, ImmutableArray<ISymbol>> Variations
        => field ??= (from variant in host.Type("T:Grasshopper2.Parameters.AccessVariability")?.GetMembers().OfType<IFieldSymbol>() ?? []
                      where variant.ConstantValue is not null
                      let levels = variant.Name.Split(["And"], StringSplitOptions.None)
                      select (Value: variant.ConstantValue, Accesses: ImmutableArray.CreateRange<ISymbol>(
                          Accesses.Select(static row => row.Access).Where(access => levels.Contains($"{access.Name}s", StringComparer.Ordinal)))))
            .ToImmutableDictionary(static row => row.Value, static row => row.Accesses);

    internal ImmutableArray<ISymbol> TreeProperties(params ImmutableArray<string> names)
        => [.. from owner in host.Members("T:Grasshopper2.Data.ITree", "T:Grasshopper2.Data.Tree", "T:Grasshopper2.Data.Tree`1").OfType<INamedTypeSymbol>()
                from name in names
                from property in owner.GetMembers(name).OfType<IPropertySymbol>()
                select property];

    internal ImmutableArray<ISymbol> TreeEdits {
        get {
            ImmutableArray<ISymbol> trees = host.Members(
                "T:Grasshopper2.Data.Tree`1", "T:Grasshopper2.Data.ITree", "T:Grasshopper2.Data.Twig`1", "T:Grasshopper2.Data.ITwig",
                "T:Grasshopper2.Data.Path", "T:Grasshopper2.Data.Paths", "T:Grasshopper2.Data.Modifiers", "T:Grasshopper2.Data.Meta.MetaData");
            return [
                .. from owner in trees.OfType<INamedTypeSymbol>()
                   from method in owner.GetMembers().OfType<IMethodSymbol>()
                   where method is { MethodKind: MethodKind.Ordinary, IsStatic: false }
                       && (IsSame(owner, method.ReturnType) || (IsOneOf(method.ReturnType, trees) && owner.AllInterfaces.Any(contract => IsSame(contract, method.ReturnType))))
                   select method,
            ];
        }
    }
}
