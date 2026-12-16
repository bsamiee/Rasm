### New Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
TRZ1026 | Code.LanguageExt | Error | IndexedIter. Include the Foldable module entry point.
TRZ1027 | Code.LanguageExt | Error | QuadraticTraversal. Identify the outer effect of a traversal.
TRZ1028 | Code.LanguageExt | Error | EarlyRun. Recognize an explicitly empty environment.
TRZ1029 | Code.LanguageExt | Error | DiscardedValue. Require a discard and an unobservable computation.
TRZ1109 | Code.Thinktecture | Error | SpanKeyLookup. Preserve named and reordered arguments.
TRZ1303 | Code.Mapperly | Error | RedundantMemberMapping. Use bound mapping attributes and accessors.
TRZ3023 | Code.CSharp | Error | ForwardingMethod. Reuse bound declarations along forwarding chains.
TRZ3024 | Code.CSharp | Error | BorrowedMemoryEscape. Require evidence for every owner.
TRZ3025 | Code.CSharp | Error | AdvancedBufferView. Follow from-end indices and coalescing assignments.
TRZ3026 | Code.CSharp | Error | SvdVectors. Distinguish a name from a vector read.
TRZ3027 | Code.CSharp | Error | IntegralParity. Resolve count and length contracts.
TRZ3028 | Code.CSharp | Error | GraphPartition. Limit graph construction to the partitioning block.
TRZ3029 | Code.CSharp | Error | CoalescedStream. Recognize both zero-based range forms.
TRZ3030 | Code.CSharp | Error | WindowProjection. Include left and right partial windows.
TRZ3031 | Code.CSharp | Error | ClockProjection. Recognize UTC DateTime projections.
TRZ3032 | Code.CSharp | Error | TensorPredicate. Resolve the generic math contract.
TRZ3033 | Code.CSharp | Error | QuantityProjection. Match scalar conversions by signature.
TRZ3035 | Code.CSharp | Error | DerivativeElement. Match the derivative rank.
TRZ3036 | Code.CSharp | Error | KdTreeCosine. Follow the selected distance through locals.
TRZ3037 | Code.CSharp | Error | DuplicateBody. Group bound bodies by signature and operations.
TRZ3038 | Code.CSharp | Error | StaleInitializer. Preserve initializer evaluation and accessor contracts.
TRZ3039 | Code.CSharp | Error | WidenedProduct. Apply the shift count mask before computing the width.
TRZ3040 | Code.CSharp | Error | DroppedOutcome. Follow the successful side of a guard.
TRZ3041 | Code.CSharp | Error | MissingAccessorTarget. Match generic arity and return passing mode.
TRZ3042 | Code.CSharp | Error | BypassedFactory. Scope constructor validation to construction.
TRZ3043 | Code.CSharp | Error | TeardownConstruction. Share getter storage analysis.
TRZ3044 | Code.CSharp | Error | DisposableProperty. Ignore returns inside local functions.
TRZ3045 | Code.CSharp | Error | NamedValue. Keep captured switch syntax.
TRZ3046 | Code.CSharp | Error | UnownedTemporary. Include asynchronous disposal contracts.
TRZ3047 | Code.CSharp | Error | NestingDepth. Read the diagnostic label from the source line.
TRZ3048 | Code.CSharp | Error | DroppedStructEdit. Recognize defensive copies and source writes.
TRZ3049 | Code.CSharp | Error | QueryKeywordName. Use the compiler query vocabulary.
TRZ3050 | Code.CSharp | Error | ArrowPlacement. Use the configured tab width and nearby line break.
TRZ3111 | Code.CSharp | Error | TrySiblingAcross. Analyze each forwarding method once.
TRZ3124 | Code.CSharp | Error | DegreesToRadians. Include half-precision angles.
TRZ3125 | Code.CSharp | Error | RadiansToDegrees. Include half-precision angles.
TRZ3126 | Code.CSharp | Error | Fill. Include descending full-buffer loops.
TRZ3127 | Code.CSharp | Error | SaturatingConversion. Cover narrower signed and unsigned destinations.
TRZ3128 | Code.CSharp | Error | StaticAppKitState. Distinguish runtime access from compile-time names.

### Removed Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
TRZ1021 | Code.LanguageExt | Error | PreludeShadow
TRZ3010 | Code.CSharp | Error | QualifiedName
TRZ3022 | Code.CSharp | Error | AliasQualifier
TRZ3116 | Code.CSharp | Error | EscapeCharacter
