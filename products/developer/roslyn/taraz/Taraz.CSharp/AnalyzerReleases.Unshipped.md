### New Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
TRZ1026 | LanguageExt | Error | IndexedIter. Include the Foldable module entry point.
TRZ1027 | LanguageExt | Error | QuadraticTraversal. Identify the outer effect of a traversal.
TRZ1028 | LanguageExt | Error | EarlyRun. Recognize an explicitly empty environment.
TRZ1029 | LanguageExt | Error | DiscardedValue. Require a discard and an unobservable computation.
TRZ1109 | Thinktecture | Error | SpanKeyLookup. Preserve named and reordered arguments.
TRZ1303 | Mapperly | Error | RedundantMemberMapping. Use bound mapping attributes and accessors.
TRZ3023 | CSharp | Error | ForwardingMethod. Reuse bound declarations along forwarding chains.
TRZ3024 | CSharp | Error | BorrowedMemoryEscape. Require evidence for every owner.
TRZ3025 | CSharp | Error | AdvancedBufferView. Follow from-end indices and coalescing assignments.
TRZ3026 | CSharp | Error | SvdVectors. Distinguish a name from a vector read.
TRZ3027 | CSharp | Error | IntegralParity. Resolve count and length contracts.
TRZ3028 | CSharp | Error | GraphPartition. Limit graph construction to the partitioning block.
TRZ3029 | CSharp | Error | CoalescedStream. Recognize both zero-based range forms.
TRZ3030 | CSharp | Error | WindowProjection. Include left and right partial windows.
TRZ3031 | CSharp | Error | ClockProjection. Recognize UTC DateTime projections.
TRZ3032 | CSharp | Error | TensorPredicate. Resolve the generic math contract.
TRZ3033 | CSharp | Error | QuantityProjection. Match scalar conversions by signature.
TRZ3035 | CSharp | Error | DerivativeElement. Match the derivative rank.
TRZ3036 | CSharp | Error | KdTreeCosine. Follow the selected distance through locals.
TRZ3037 | CSharp | Error | DuplicateBody. Group bound bodies by signature and operations.
TRZ3038 | CSharp | Error | StaleInitializer. Preserve initializer evaluation and accessor contracts.
TRZ3039 | CSharp | Error | WidenedProduct. Apply the shift count mask before computing the width.
TRZ3040 | CSharp | Error | DroppedOutcome. Follow the successful side of a guard.
TRZ3041 | CSharp | Error | MissingAccessorTarget. Match generic arity and return passing mode.
TRZ3042 | CSharp | Error | BypassedFactory. Scope constructor validation to construction.
TRZ3043 | CSharp | Error | TeardownConstruction. Share getter storage analysis.
TRZ3044 | CSharp | Error | DisposableProperty. Ignore returns inside local functions.
TRZ3045 | CSharp | Error | NamedValue. Keep captured switch syntax.
TRZ3046 | CSharp | Error | UnownedTemporary. Include asynchronous disposal contracts.
TRZ3047 | CSharp | Error | NestingDepth. Read the diagnostic label from the source line.
TRZ3048 | CSharp | Error | DroppedStructEdit. Recognize defensive copies and source writes.
TRZ3049 | CSharp | Error | QueryKeywordName. Use the compiler query vocabulary.
TRZ3050 | CSharp | Error | ArrowPlacement. Use the configured tab width and nearby line break.
TRZ3111 | CSharp | Error | TrySiblingAcross. Analyze each forwarding method once.
TRZ3124 | CSharp | Error | DegreesToRadians. Include half-precision angles.
TRZ3125 | CSharp | Error | RadiansToDegrees. Include half-precision angles.
TRZ3126 | CSharp | Error | Fill. Include descending full-buffer loops.
TRZ3127 | CSharp | Error | SaturatingConversion. Cover narrower signed and unsigned destinations.
TRZ3128 | CSharp | Error | StaticAppKitState. Distinguish runtime access from compile-time names.

### Removed Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
TRZ1021 | Code.LanguageExt | Error | PreludeShadow
TRZ3010 | Code.CSharp | Error | QualifiedName
TRZ3022 | Code.CSharp | Error | AliasQualifier
TRZ3116 | Code.CSharp | Error | EscapeCharacter

### Changed Rules

Rule ID | New Category | New Severity | Old Category | Old Severity | Notes
--------|--------------|--------------|--------------|--------------|-------
TRZ1001 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1003 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1004 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1005 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1007 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1008 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1009 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1011 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1012 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1013 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1015 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1017 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1018 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1019 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1020 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1022 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1023 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1024 | LanguageExt | Error | Code.LanguageExt | Error | Category drops the package prefix
TRZ1101 | Thinktecture | Error | Code.Thinktecture | Error | Category drops the package prefix
TRZ1104 | Thinktecture | Error | Code.Thinktecture | Error | Category drops the package prefix
TRZ1107 | Thinktecture | Error | Code.Thinktecture | Error | Category drops the package prefix
TRZ1108 | Thinktecture | Error | Code.Thinktecture | Error | Category drops the package prefix
TRZ1301 | Mapperly | Error | Code.Mapperly | Error | Category drops the package prefix
TRZ1302 | Mapperly | Error | Code.Mapperly | Error | Category drops the package prefix
TRZ3001 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3002 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3004 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3007 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3009 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3012 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3013 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3014 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3015 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3016 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3017 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3018 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3020 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3021 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3101 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3102 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3103 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3104 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3105 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3110 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3115 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3117 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3118 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3119 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3120 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3121 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3122 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
TRZ3123 | CSharp | Error | Code.CSharp | Error | Category drops the package prefix
