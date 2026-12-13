using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Mappers {
    private static readonly ConditionalWeakTable<Compilation, Mappers> s_compilations = new();
    private readonly INamedTypeSymbol? _mapper;
    private readonly INamedTypeSymbol? _user;
    private readonly ImmutableArray<INamedTypeSymbol> _marks;
    private readonly ImmutableArray<INamedTypeSymbol> _uses;

    private Mappers(WellKnownTypeProvider types) {
        _mapper = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperAttribute");
        _user = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.UserMappingAttribute");
        _marks = [.. new[] { _user, types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.NamedMappingAttribute") }.OfType<INamedTypeSymbol>()];
        _uses = [
            .. new[] { "MapPropertyAttribute", "MapPropertyFromSourceAttribute", "MapValueAttribute" }
                .Select(name => types.GetOrCreateTypeByMetadataName($"Riok.Mapperly.Abstractions.{name}")).OfType<INamedTypeSymbol>(),
        ];
    }

    internal bool Present => _mapper is not null;

    internal static Mappers For(Compilation compilation) => s_compilations.GetValue(compilation, static held => new(WellKnownTypeProvider.GetOrCreate(held)));

    internal bool Mapping(IMethodSymbol method) =>
        method is { MethodKind: MethodKind.Ordinary, ContainingType: { } owner } && Marked(owner, _mapper) is not null
        && (method.GetAttributes().Any(data => Among(data.AttributeClass, _marks))
            || method is { IsPartialDefinition: true }
            || owner.GetMembers().Prepend(owner).SelectMany(static member => member.GetAttributes()).Where(data => Among(data.AttributeClass, _uses))
                .Any(data => data.NamedArguments.Any(named => named is { Key: "Use", Value.Value: string used } && string.Equals(used, method.Name, StringComparison.Ordinal))));

    internal bool Default(IMethodSymbol method) =>
        Marked(method, _user) is { } mark && !mark.NamedArguments.Any(static named => named is { Key: "Default", Value.Value: false });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MemberPathMappingAnalyzer() : RasmAnalyzer(Descriptors.MemberPathMapping) {
    protected override void Start(CompilationStartAnalysisContext start) {
        Mappers mappers = Mappers.For(start.Compilation);
        if (!mappers.Present) return;
        static bool Rooted(IOperation value, IParameterSymbol source, IBlockOperation body) =>
            Stripped(value) switch {
                IParameterReferenceOperation { Parameter: var held } => Same(held, source),
                IConditionalAccessInstanceOperation => true,
                ILocalReferenceOperation { Local: var local } => body.Descendants().OfType<IVariableDeclaratorOperation>().FirstOrDefault(declared => Same(declared.Symbol, local))?.Initializer?.Value is { } initial
                    && Accessed(initial, source, body),
                var held => Accessed(held, source, body),
            };
        static bool Accessed(IOperation value, IParameterSymbol source, IBlockOperation body) =>
            Stripped(value) switch {
                IMemberReferenceOperation { Member: IPropertySymbol or IFieldSymbol, Instance: { } instance } => Rooted(instance, source, body),
                IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var read } => Rooted(receiver, source, body) && Accessed(read, source, body),
                _ => false,
            };
        static bool Declared(IOperation step, IParameterSymbol source, IBlockOperation body) =>
            step is IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Initializer.Value: var initial }] }] } && Accessed(initial, source, body);
        start.RegisterOperationBlockAction(block =>
            (block.OwningSymbol is IMethodSymbol { IsPartialDefinition: false, PartialDefinitionPart: null, Parameters: [var source] } method
            && mappers.Mapping(method) && !mappers.Default(method)
            && block.OperationBlocks.OfType<IMethodBodyOperation>().Select(static held => held.BlockBody ?? held.ExpressionBody).OfType<IBlockOperation>().FirstOrDefault() is { } body
            && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray() is [.. var steps, IReturnOperation { ReturnedValue: { } returned }]
            && steps.All(step => Declared(step, source, body)) && Accessed(returned, source, body)
                ? [Diagnostic.Create(Descriptors.MemberPathMapping, returned.Syntax.GetLocation(), returned.Syntax)]
                : Enumerable.Empty<Diagnostic>()).ToList().ForEach(block.ReportDiagnostic));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WrappedMappingResultAnalyzer() : RasmAnalyzer(Descriptors.WrappedMappingResult) {
    private static readonly ImmutableArray<string> s_wrappers = [
        "Option", "OptionT", "Fin", "FinT", "Either", "EitherT", "Validation", "ValidationT", "Try", "TryT", "Reader", "ReaderT", "State", "StateT", "Writer", "WriterT",
        "Identity", "IdentityT", "IO", "Eff", "These", "ChronicleT", "RWST", "Free",
    ];

    private static readonly ImmutableArray<string> s_unwraps = ["Throw", "ValueUnsafe", "Run", "RunUnsafe", "RunAsync", "RunUnsafeAsync"];

    protected override void Start(CompilationStartAnalysisContext start) {
        Mappers mappers = Mappers.For(start.Compilation);
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        if (!mappers.Present || package.Option is not { } option) return;
        INamespaceSymbol core = option.ContainingNamespace;
        ImmutableArray<INamedTypeSymbol> wrappers = [
            .. s_wrappers.SelectMany(name => core.GetTypeMembers(name)),
            .. core.GetNamespaceMembers().Where(static held => held.Name is "Traits").SelectMany(static traits => traits.GetTypeMembers("K")),
        ];
        INamedTypeSymbol? unreachable = start.Compilation.GetTypeByMetadataName("System.Diagnostics.UnreachableException");
        bool Wrapper(ITypeSymbol type) => Among(type.OriginalDefinition, wrappers);
        bool Optional(ITypeSymbol type) => Same(type.OriginalDefinition, option);
        bool Exhausted(IOperation thrown) =>
            thrown is IThrowOperation { Exception: { } exception, Parent: ISwitchExpressionArmOperation { Pattern: IDiscardPatternOperation, Guard: null, Parent: ISwitchExpressionOperation switched } }
            && Stripped(exception) is IObjectCreationOperation { Type: { } created } && Same(created, unreachable)
            && switched.Arms.All(static arm => arm is { Guard: null, Pattern: IDiscardPatternOperation or ITypePatternOperation or IDeclarationPatternOperation or IConstantPatternOperation });
        SyntaxNode? Unwrapped(IOperation operation) =>
            operation switch {
                IInvocationOperation { TargetMethod: var called } call when s_unwraps.Contains(called.Name) && Same(called.ContainingAssembly, option.ContainingAssembly)
                    && !(called.Name is "ValueUnsafe" && Receiver(call) is { } receiver && Stripped(receiver) is IParameterReferenceOperation { Parameter.Type: var held } && Optional(held)) =>
                    call.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: var name } } ? name : call.Syntax,
                IThrowOperation thrown when !Exhausted(thrown) => thrown.Syntax,
                IConversionOperation { IsImplicit: false, Operand: var operand } conversion
                    when Stripped(operand) is IParameterReferenceOperation { Parameter.Type: var held } && Optional(held)
                        || Stripped(operand) is IInvocationOperation { TargetMethod.Name: "From" } => conversion.Syntax,
                _ => null,
            };
        start.RegisterSymbolAction(analysis =>
            (analysis.Symbol is IMethodSymbol method && mappers.Mapping(method)
                ? new[] { (Type: method.ReturnType, Allowed: !method.IsPartialDefinition && Optional(method.ReturnType)) }
                    .Concat(method.Parameters.Select(parameter => (Type: parameter.Type, Allowed: Optional(parameter.Type))))
                    .Where(held => !held.Allowed && Wrapper(held.Type))
                    .Select(held => Diagnostic.Create(Descriptors.WrappedMappingResult, method.Locations.FirstOrDefault(), held.Type.Name))
                : []).ToList().ForEach(analysis.ReportDiagnostic), SymbolKind.Method);
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) =>
            analysis.ContainingSymbol is IMethodSymbol method && mappers.Mapping(method) && Unwrapped(operation) is { } unwrapped
                ? [Diagnostic.Create(Descriptors.WrappedMappingResult, operation.Syntax.GetLocation(), unwrapped)]
                : []);
    }
}
