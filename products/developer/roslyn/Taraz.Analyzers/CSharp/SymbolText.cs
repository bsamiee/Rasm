using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeNameTextRule() : CompilationStartAnalyzer(Descriptors.TypeNameText) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type(typeof(Type)) is null ? [] : [new AnalyzerAction.CompilationEnd(() => new Names(host.Table(static held => new TypeNames(held))))];

    private sealed class TypeNames(CompilationStart host) {
        private readonly INamedTypeSymbol _text = host.Compilation.GetSpecialType(SpecialType.System_String);

        private INamedTypeSymbol? Reflected { get; } = host.Type(typeof(Type));

        private ImmutableArray<ISymbol> Spellings { get; } = Spelled(host.Type(typeof(Type)));

        private ImmutableArray<IMethodSymbol> Transforms { get; } = Members(
            host.Compilation.GetSpecialType(SpecialType.System_String),
            nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.Trim), nameof(string.TrimEnd), nameof(string.TrimStart));

        private ImmutableArray<IMethodSymbol> Failures { get; }
            = host.Table(static held => new LanguageExtSymbols(held)).Methods("ToFin", "ToValidation", "ToEither", "Fail", "fail", "guard", "guardnot");

        private LanguageExtSymbols Package { get; } = host.Table(static held => new LanguageExtSymbols(held));

        internal bool Source(IOperation found, CancellationToken token)
            => found switch {
                IPropertyReferenceOperation { Instance: var receiver, Property: var property } => Typed(receiver) && Overridden(property).Any(member => Among(member, Spellings)),
                IInvocationOperation { Instance: var receiver, TargetMethod: var method } => Typed(receiver) && Overridden(method).Any(member => Among(member, Spellings)),
                INameOfOperation { Argument.Syntax: var named, SemanticModel: { } model } => model.GetSymbolInfo(named, token).Symbol is ITypeParameterSymbol,
                _ => false,
            };

        internal bool Receives(IParameterReferenceOperation read)
            => !Written(read) && !Inside<INameOfOperation>(read)
            && (read.Parameter.Type is ITypeParameterSymbol || host.Compilation.ClassifyCommonConversion(_text, read.Parameter.Type) is { IsImplicit: true, IsUserDefined: false });

        internal ImmutableArray<ISymbol> Ahead(IOperation value, OperationAnalysisContext analysis)
            => [
                .. Reached<(IOperation? Value, DataFlow.Step? Along, ISymbol? End)>([(value, null, null)], row => row.Value is { } held ? Step(held, row.Along, analysis) : [])
                    .Select(static row => row.End).OfType<ISymbol>(),
            ];

        private IEnumerable<(IOperation? Value, DataFlow.Step? Along, ISymbol? End)> Step(IOperation value, DataFlow.Step? along, OperationAnalysisContext analysis)
            => Consumer(value) switch {
                IArgumentOperation { Parent: IObjectCreationOperation { Type: INamedTypeSymbol made } } when !Rendered(made) && !Failure(value) => [(null, null, made)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation, Parent: IObjectOrCollectionInitializerOperation { Parent.Type: INamedTypeSymbol made } }
                    when !Rendered(made) && !Failure(value) => [(null, null, made)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: { IsStatic: false, ContainingType: { IsRecord: true } made } stored } }
                    when Backed(stored, made) && !Rendered(made) && !Failure(value) => [(null, null, made)],
                (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation } or ISimpleAssignmentOperation { Target: ILocalReferenceOperation }) and var write
                    => host.Flow(write, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Carries(write is IVariableInitializerOperation { Parent: { } declarator } ? declarator : write, along)
                        .Select(static row => ((IOperation?)row.Read, row.Along, (ISymbol?)null)),
                IArgumentOperation { Parameter: { } parameter, Parent: IInvocationOperation call } when !Failure(value) && !Rendered(call.TargetMethod.ReturnType)
                    => [(null, null, parameter.OriginalDefinition)],
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call
                    when Stripped(receiver) == value && Among(method, Transforms) => [(call, along, null)],
                IInvocationOperation { Instance: { } receiver, TargetMethod.ContainingType.ExtensionParameter: { } given } when Stripped(receiver) == value
                    => [(null, null, given.OriginalDefinition)],
                IConditionalAccessOperation access when access.WhenNotNull == value
                    || (access.WhenNotNull is IInvocationOperation { TargetMethod: var method } && Among(method, Transforms))
                    => [(access, along, null)],
                (ICoalesceOperation or IConditionalOperation or IInterpolationOperation or IInterpolatedStringOperation
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, Type.SpecialType: SpecialType.System_String }) and var joined => [(joined, along, null)],
                _ => [],
            };

        internal bool Entered(IParameterReferenceOperation read, OperationAnalysisContext analysis)
            => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).IsEmpty;

        private bool Typed(IOperation? receiver) => receiver is not null && Reflected is not null && Derives(Stripped(receiver).Type, Reflected);

        private bool Rendered(ITypeSymbol made)
            => !IsInSource(made) || Package.Failure(made)
            || made.GetMembers(WellKnownMemberNames.ImplicitConversionName).OfType<IMethodSymbol>().Any(static conversion
                => conversion.Parameters is [{ Type.SpecialType: SpecialType.System_String }]);

        private bool Failure(IOperation value)
            => Inside<IThrowOperation>(value)
            || Ancestor<IArgumentOperation>(value, argument => argument.Parent is IInvocationOperation call && Among(call.TargetMethod, Failures)) is not null;

        private static bool Backed(ISymbol stored, INamedTypeSymbol made)
            => stored is IFieldSymbol || made.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, stored));

        private static ImmutableArray<ISymbol> Spelled(INamedTypeSymbol? type)
            => [
                .. Bases(type).SelectMany(static owner => owner.GetMembers())
                    .Where(static member => member is IPropertySymbol { Name: nameof(Type.Name) or nameof(Type.FullName) or nameof(Type.AssemblyQualifiedName) }),
                .. Members(type, nameof(ToString)).Where(static method => method.Parameters.IsEmpty),
            ];
    }

    private sealed class Names(TypeNames known) : CompilationAnalyzer {
        private readonly ConcurrentQueue<(SyntaxReference Site, ImmutableArray<ISymbol> Ends)> _sources = new();

        private readonly ConcurrentQueue<(ISymbol Parameter, ImmutableArray<ISymbol> Ends)> _passed = new();

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.NameOf, OperationKind.ParameterReference];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            if (found is IParameterReferenceOperation read && known.Receives(read) && known.Ahead(read, analysis) is { IsEmpty: false } passed && known.Entered(read, analysis))
                _passed.Enqueue((read.Parameter.OriginalDefinition, passed));
            else if (known.Source(found, analysis.CancellationToken) && known.Ahead(found, analysis) is { IsEmpty: false } ends)
                _sources.Enqueue((found.Syntax.GetReference(), ends));
        }

        internal override void End(CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> passed = _passed.SelectMany(static row => row.Ends.Select(end => (row.Parameter, End: end)))
                .ToLookup(static row => row.Parameter, static row => row.End, SymbolEqualityComparer.Default);
            foreach ((SyntaxNode site, INamedTypeSymbol made) in _sources.SelectMany(row
                => Reached(row.Ends, held => held is IParameterSymbol ? passed[held] : [], SymbolEqualityComparer.Default)
                    .OfType<INamedTypeSymbol>().Take(1).Select(made => (row.Site.GetSyntax(end.CancellationToken), made))))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeNameText, site.GetLocation(), site, made.Name));
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MissingAccessorTargetRule() : CompilationStartAnalyzer(Descriptors.MissingAccessorTarget) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        INamedTypeSymbol? accessor = runtime.Accessor;
        INamedTypeSymbol? stated = runtime.AccessorType;
        ISymbol? named = accessor?.GetMembers("Name").FirstOrDefault();
        IFieldSymbol? Item(string name) => runtime.AccessorKind?.GetMembers(name).OfType<IFieldSymbol>().FirstOrDefault();
        (IFieldSymbol? made, IFieldSymbol? method, IFieldSymbol? shared, IFieldSymbol? field, IFieldSymbol? global)
            = (Item("Constructor"), Item("Method"), Item("StaticMethod"), Item("Field"), Item("StaticField"));
        ImmutableArray<(IFieldSymbol? Kind, string Shown)> kinds = [
            (made, "constructor"), (method, "instance method"), (shared, "static method"), (field, "instance field"), (global, "static field"),
        ];
        INamedTypeSymbol? reference = accessor is null ? null : host.Whole.GetTypeByMetadataName(typeof(ReferenceAssemblyAttribute).FullName);
        INamedTypeSymbol? Spelled(string name)
            => name.Split([','], count: 2) is [var type, var assembly] && !type.Contains('[')
                && AssemblyIdentity.TryParseDisplayName(assembly.Trim(), out AssemblyIdentity? identity)
                && host.Whole.SourceModule.ReferencedAssemblySymbols.FirstOrDefault(held
                    => string.Equals(held.Identity.Name, identity.Name, StringComparison.OrdinalIgnoreCase)) is { } owner
                    ? owner.GetTypeByMetadataName(type.Trim())
                    : null;
        INamedTypeSymbol? Target(ITypeSymbol type, ImmutableArray<AttributeData> marks)
            => marks.FirstOrDefault(mark => Same(mark.AttributeClass, stated)) is { } mark
                ? mark.ConstructorArguments is [{ Value: string name }] ? Spelled(name) : null
                : type is INamedTypeSymbol { TypeKind: not TypeKind.Error } local && IsInSource(local) ? local
                : type is INamedTypeSymbol { TypeKind: not TypeKind.Error } held && held.OriginalDefinition.GetDocumentationCommentId() is { } id
                    ? DocumentationCommentId.GetFirstSymbolForDeclarationId(id, host.Whole) as INamedTypeSymbol
                    : null;
        bool MatchesSignature(ITypeSymbol declared, ITypeSymbol written, ImmutableArray<AttributeData> marks)
            => marks.Any(mark => Same(mark.AttributeClass, stated)) || Open(declared) || Open(written)
            || string.Equals(DocumentationCommentId.CreateReferenceId(declared), DocumentationCommentId.CreateReferenceId(written), StringComparison.Ordinal);
        bool Matched(ImmutableArray<IParameterSymbol> declared, ImmutableArray<IParameterSymbol> written)
            => declared.Length == written.Length
            && declared.Zip(written, (held, given) => (held.RefKind is RefKind.None) == (given.RefKind is RefKind.None)
                && MatchesSignature(held.Type, given.Type, given.GetAttributes())).All(static same => same);
        bool Declares(INamedTypeSymbol type, IFieldSymbol kind, string name, IMethodSymbol accessing)
            => Same(kind, made) ? type.InstanceConstructors.Any(found => Matched(found.Parameters, accessing.Parameters))
                : Same(kind, method) || Same(kind, shared) ? Members(type, name).Any(found => found.IsStatic == Same(kind, shared)
                    && found.Arity == accessing.Arity && (found.RefKind is RefKind.None) == (accessing.RefKind is RefKind.None)
                && Matched(found.Parameters, accessing.Parameters.RemoveAt(0)) && MatchesSignature(found.ReturnType, accessing.ReturnType, accessing.GetReturnTypeAttributes()))
                : type.GetMembers(name).Any(found => found.IsStatic == Same(kind, global) && found switch {
                    IFieldSymbol held => MatchesSignature(held.Type, accessing.ReturnType, accessing.GetReturnTypeAttributes()),
                    IEventSymbol raised => MatchesSignature(raised.Type, accessing.ReturnType, accessing.GetReturnTypeAttributes()),
                    _ => false,
                });
        return accessor is null ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol { IsExtern: true } accessing && Marked(accessing, accessor) is { ConstructorArguments: [{ Value: var value }] } mark
                    && kinds.FirstOrDefault(row => row.Kind is { } held && Equals(held.ConstantValue, value)) is { Kind: { } kind } row
                    && (Same(kind, made) ? Target(accessing.ReturnType, accessing.GetReturnTypeAttributes())
                        : accessing.Parameters is [var first, ..] ? Target(first.Type, first.GetAttributes()) : null) is { } type
                    && (IsInSource(type) || Marked(type.ContainingAssembly, reference) is null)
                        && (mark.Option(named).Value as string ?? accessing.Name) is var name && !Declares(type, kind, name, accessing))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.MissingAccessorTarget, accessing.Locations[0], accessing.Name, row.Shown, Same(kind, made) ? type.Name : name,
                        type.ToDisplayString(s_shown), $"{type.ContainingAssembly.Identity.Name} {type.ContainingAssembly.Identity.Version}"));
            }),
        ];
    }

    private static bool Open(ITypeSymbol type)
        => type switch {
            ITypeParameterSymbol => true,
            IArrayTypeSymbol { ElementType: var element } => Open(element),
            IPointerTypeSymbol { PointedAtType: var pointed } => Open(pointed),
            INamedTypeSymbol { TypeArguments: var arguments } => arguments.Any(Open),
            _ => false,
        };
}
