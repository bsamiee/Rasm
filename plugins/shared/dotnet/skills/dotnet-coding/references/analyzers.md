# [ANALYZERS]

Covers Roslyn analyzers, which derive diagnostics and fix text from bound source, and code fixes, which apply that text to immutable document snapshots.

## [01]-[OWNERSHIP]

Checks go to the first owner able to state them, as each later owner costs a package and its upkeep:
1. SDK analyzers (`CA`, `IDE`, compiler `CS`) at the severity `AnalysisLevel` and the global config set
2. Analyzer packages (Meziantou, Roslynator, VS Threading, ErrorProne.NET), one owner per defect and every overlapping rule off
3. Taraz banned-symbol tables (`TNET0214`, `TRH0407`) for members banned by name, each line stating its replacement
4. Custom analyzer package for defects no package states: code standards of the libraries a codebase builds on, and traps of its host SDKs

Custom packages take one shape:
- Folders group analyzers by field (code standards, host SDKs), each field one category the descriptors name
- One file holds every `DiagnosticDescriptor`, its ID ranges grouped by field
- Code fixes compile into their analyzer's assembly, as compilers instantiate the `[DiagnosticAnalyzer]` types metadata names and load no fix
- Analyzer types each carry `[DiagnosticAnalyzer]`, as `Assembly.GetTypes` loads fix types and fails in a compiler without Workspaces
- `roslyn_correctness.assembly_reference_validation = relaxed` replaces RS1038, which reports any Workspaces reference, with RS1022 on analyzer types
- Banned-symbol, argument, null-result, and default member-role lists are embedded `Tables/*.txt` resources inside the analyzer assemblies, with Rhino tables skipped when the compilation references no Rhino/Grasshopper/Eto assembly and `BannedSymbols.Library.txt` scoped to non-plug-in libraries
- Referenced libraries declare member roles via `<AssemblyMetadata Include="Taraz.MemberRole" Value="<id>;<role>" />`, and callers or tests can still supply `AdditionalFiles` named `MemberRoles.*.txt`
- `CompilerVisibleProperty` and `CompilerVisibleItemMetadata` items expose MSBuild properties and metadata a rule reads through `AnalyzerConfigOptionsProvider`
- `DiagnosticSuppressor` serves sites of a vendor rule that stays on (`CA1034` on nested union cases, `CA1000` on static members a generator requires)
- Vendor rules a custom rule replaces whole are off in the global config, each row naming its owner

## [02]-[REGISTRATION]

Scope of a relationship selects its action:
- Grammar -> syntax node action
- Use of a bound member -> operation action
- Declaration -> symbol action
- Count over one member (nesting depth) -> code block action, one top-down walk where a node action measures each ancestor again
- Relationship within a body -> operation-block start and end
- Relationship within a type -> symbol start and end
- Aggregate across files -> compilation start and end, reported by builds alone

Compilation-start state holds resolved symbols and compilation-dependent caches, as one analyzer instance serves successive compilations:
- Types and members resolve there once by documentation id through `DocumentationCommentId`, compiler names through `GetSpecialType`
- `DocumentationCommentId` resolves no `O:` overload id, so the type resolves and supplies every method of that name
- Rules register with the symbols they require, and a missing dependency turns off its own rules alone
- Collecting actions run concurrently under `EnableConcurrentExecution` and write to concurrent storage, and end actions read it complete
- Cancellation can omit end actions, and a resource belongs to a scope that ends without them
- Contexts and operations supply the shared semantic model, and `Compilation.GetSemanticModel` creates another
- Rules joining facts across trees keep symbols and `SyntaxReference` values, never operations, and bind candidates alone again at compilation end
- Flow questions are answered inside the collecting callback, as a compilation-end context supplies no graph
- Descriptors reported at compilation end alone hold `WellKnownDiagnosticTags.CompilationEnd`, and a type-scoped rule reports live in editors
- `GeneratedCodeAnalysisFlags.Analyze` enables callbacks in generated code, and `ReportDiagnostics` controls findings located there
- `AnalyzerConfigOptionsProvider` answers per syntax tree and additional file, and global options hold none of those values
- Each rule group is one `[DiagnosticAnalyzer]`, which the driver skips when its options turn every rule off and times apart

## [03]-[BINDING]

Symbols compare through `SymbolEqualityComparer.Default`, or `IncludeNullability` where annotations affect the contract. Generic interfaces match by `OriginalDefinition`, then bind members of each constructed interface:

```csharp
internal static class Contracts {
    extension(INamedTypeSymbol type) {
        public ImmutableArray<ISymbol> Implementations(INamedTypeSymbol contract)
            => [.. type.AllInterfaces
                .Where(face => SymbolEqualityComparer.Default.Equals(face.OriginalDefinition, contract.OriginalDefinition))
                .SelectMany(static face => face.GetMembers())
                .Where(static member => member.Kind is SymbolKind.Method or SymbolKind.Property or SymbolKind.Event)
                .Select(type.FindImplementationForInterfaceMember)
                .OfType<ISymbol>()];
    }
}
```

`FindImplementationForInterfaceMember` receives constructed members and returns implicit, explicit, inherited, and default implementations, where `ExplicitInterfaceImplementations` lists explicit ones alone.

- `ReducedFrom` leads a reduced extension method to its declaration
- Call dispatch looks up `OriginalDefinition` in resolved symbols, and walks overridden and implemented members for virtual and interface ones alone
- `IArgumentOperation.Parameter` names the bound parameter under any argument spelling or order, and `ArgumentKind` marks defaults and expanded arrays
- `IArrayElementReferenceOperation.Indices` holds array indices, and indexer arguments sit on `IPropertyReferenceOperation`
- Equivalent expressions agree in selected overload, instantiated types, constant kind, and comparer
- `ConstantValue` is read before implicit conversions are removed, and decimal scale and floating-point bits stay distinct
- Property reads, indexers, conversions, and operators can run user code, and speculative binding proves binding alone
- `nameof` of a method group answers through `SymbolInfo.CandidateSymbols`, and `GetAwaitExpressionInfo` returns bound awaiter members
- Name filters reduce candidates, and symbol identity decides a match
- Lookups pass the one name they ask for (`LookupNamespacesAndTypes(position, name: written)`), as a lookup without a name lists every symbol in scope
- Incomplete editor input gives missing symbols and invalid operations, and a rule reports only resolved evidence

## [04]-[SCOPES_AND_FLOW]

Shared facts are collected once at their narrowest common scope, in place of a whole-body walk per operation:
- Callback contexts supply graphs the driver builds once per body and frees (`OperationAnalysisContext.GetControlFlowGraph`)
- Syntax filters run before a graph is asked for, and `ControlFlowGraph.Create` builds a second one the rule then owns
- `Descendants` and `DescendantsAndSelf` iterate with an explicit stack and enter nested functions unless `descendIntoChildren` stops them
- `OperationWalker` recurses, and a full walk filtered after the fact pays for every node a predicate would skip
- Nested functions take local-function or anonymous-function graphs from their parent graph
- Delegate targets and captured values follow the definitions reaching each invocation
- `ControlFlowGraph` holds lowered operations distinct from `OriginalOperation`, and one syntax span can name more than one of them
- `BasicBlock.BranchValue` is read beside block operations, initializers lower to assignments, and flow captures name intermediate values
- Reaching definitions replace overwritten values and join predecessors at each read, and an unknown incoming value differs from an unreachable read
- Exception regions supply paths normal successors omit, and a throwing branch without a destination takes them
- `FinallyRegions` run in order before a branch destination, and traversal state holds the remaining continuations

Recursive generic queries need a finite domain: summaries over type parameters and query modes join alternatives to a least fixed point, where a set of constructed types grows with each nested argument. Graph packages supply traversal, strongly connected components, and order.

## [05]-[CACHES]

Cached facts serve repeated consumers of the same semantic inputs:
- Keys hold constructed type, query mode, position, and flow continuation wherever one affects the answer
- Semantic models stay paired with their syntax tree and compilation, and `LookupSymbols` answers per source position
- Caches are state of the compilation start action, freed with its compilation, where a static table outlives every snapshot an editor analyzes
- Concurrent dictionary factories can rerun, and each computes one value holding every related fact
- `Lazy` caches a canceled computation as its exception, and a cache publishes completed answers alone, absence included
- `AdditionalTextValueProvider`, `SourceTextValueProvider`, and `SyntaxTreeValueProvider` cache a decode across compilations through `TryGetValue`
- Value providers take no cancellation token and turn a callback exception into a failed lookup
- Long traversals observe the callback token and propagate its cancellation to Roslyn

## [06]-[EDITS]

Analyzers write each fix as text and store it in the diagnostic, and code fixes apply stored text to their captured snapshot with no rule logic. Replacement text is the file's own source for each operand around the simplest member names that bind, so applied text needs no cleanup pass:

```csharp
internal static class Edits {
    extension(DiagnosticDescriptor rule) {
        public Diagnostic Rewriting(SyntaxNode target, string written, params object?[] arguments)
            => Diagnostic.Create(rule, target.GetLocation(), ImmutableDictionary<string, string?>.Empty.Add(nameof(TextChange.NewText), written), arguments);
    }

    extension(Diagnostic finding) {
        public ImmutableArray<TextChange> Stored
            => finding.Properties.TryGetValue(nameof(TextChange.NewText), out string? written) && written is not null ? [new(finding.Location.SourceSpan, written)] : [];
    }

    extension(SourceText text) {
        public SourceText Applied(ImmutableArray<Diagnostic> findings) => text.WithChanges(findings.SelectMany(static finding => finding.Stored));
    }
}
```

- Stored text adds no line, cast, parenthesis, type argument, declared name, or type name over replaced code, nor depth past the depth rule's limit
- Findings without such text report with no fix, and a rule whose every replacement names something its source lacks stores none
- Speculative binding at the target proves the written text selects the intended member and converted type through imports the file already has
- Rewrites keep evaluation count, argument order, argument names, conversions, and scope
- Operands are spans of the source, comments inside them included, and an operand needing parentheses at its new position stops the fix
- Removals take the separator, attribute list, or line belonging to the removed node alone, in dependency order across declarations
- Keyword member names print with `@` under `SymbolDisplayMiscellaneousOptions.EscapeKeywordIdentifiers`
- `SourceText.WithChanges` sorts its changes and throws on overlap, so an edit nested in another's operand applies first
- Edits overlapping without nesting wait for the next fix pass
- Diagnostic properties and additional locations survive from analyzer to fix, and message arguments do not
- `FixAllProvider.Create` runs independent document edits over document, project, and solution, and wider scopes are declared
- `BatchFixer` drops conflicting edits, and edits that overlap or share a declaration take one coordinated transformation
- Equivalence keys name the alternative a user picked, apart from the symbol at one site
- Edits of one finding across documents apply together or not at all, as a solution action under a provider owning that scope

## [07]-[LOADING]

Compiler and editor hosts own Roslyn and framework assembly identities, and a target framework states compile-time API alone:
- Compiler packages are referenced directly with `ExcludeAssets="runtime"`, and `PrivateAssets` stops propagation while runtime files still copy
- `GetTargetPath` of an analyzer project returns its dependencies through `TargetPathWithTargetPlatformMoniker`
- `RuntimeCopyLocalItems` supplies the resolved closure, and dependency rows take `IncludeRuntimeDependency="false"`
- `ResolveableAssembly="false"` on those rows keeps a consumer's compiler from referencing them
- Analyzer instances belong to their host, and MEF sharing attributes apply only in a host composing through that container

## [08]-[MEASUREMENT]

Analyzer cost is measured on a fresh driver over a compilation parsed, referenced, and generated before timing, as a reused `CompilationWithAnalyzers` returns retained results:

```csharp
internal static class Measurements {
    extension(Compilation compilation) {
        public IO<(AnalysisResult Result, Duration Elapsed, long Allocated)> Measured(
            ImmutableArray<DiagnosticAnalyzer> analyzers, CompilationWithAnalyzersOptions options, TimeProvider time)
            => from driver in IO.lift(() => compilation.WithAnalyzers(analyzers, options))
               from allocated in IO.lift(static () => GC.GetTotalAllocatedBytes(precise: true))
               from started in IO.lift(time.GetTimestamp)
               from result in IO.liftAsync(env => driver.GetAnalysisResultAsync(env.Token))
               from ended in IO.lift(time.GetTimestamp)
               from total in IO.lift(static () => GC.GetTotalAllocatedBytes(precise: true))
               select (result, time.GetElapsedTime(started, ended).ToDuration(), total - allocated);
    }
}
```

- Driver time includes compiler binding unless it ran before the driver was created, and a result states which
- Allocation counters are process-wide, and one isolated workload makes the interval attributable
- `LogAnalyzerExecutionTime` enables telemetry, which counts registered actions and overlaps timers across concurrent analyzers
- Build comparisons hold source, packages, worker count, and compiler server equal, and record wall time, CPU, and peak memory apart
- Workloads vary declaration depth, reference count, generic nesting, and graph cycles, and runs cover cold, warm, concurrent, and canceled analysis
- Faster analysis keeps diagnostic count, locations, and rewrites equal
