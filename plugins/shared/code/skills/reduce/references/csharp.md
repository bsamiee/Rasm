# [CSHARP]

Follow the target project's evaluated references, generated declarations, and host entry points.

## [01]-[SKILLS]

| [INDEX] | [TARGET]         | [SKILLS]                                      | [CONDITION]                                      |
| :-----: | :--------------- | :-------------------------------------------- | :----------------------------------------------- |
|  [01]   | Any C#           | `dotnet:dotnet-coding`                               | Always                                           |
|  [02]   | Core packages    | `dotnet:languageext`, `dotnet:thinktecture`   | Operations either package owns                  |
|  [03]   | Mapping          | `dotnet:mapperly`                             | Members copied between shapes by hand            |
|  [04]   | Buffers, kernels | `dotnet:dotnet-memory`                               | Span, buffer, or numeric loop written by hand    |
|  [05]   | Drawn UI         | `dotnet:dotnet-ui`                                   | Drawing, text layout, color, or Eto control code |
|  [06]   | Tests            | `code:test`, `rhino:rhino-testing` for Rhino suites | Test project, or pass changing one               |
|  [07]   | MSBuild          | `msbuild:antipatterns`, `msbuild:evaluation`  | `.csproj`, `.props`, `.targets`                  |
|  [08]   | Packages         | `msbuild:packaging`                           | `Directory.Packages.props`, `.slnx`              |

MSBuild `Using` items can introduce global imports such as `LanguageExt.Prelude` and Thinktecture. A file's own `using` directives show only part of its dependencies.

## [02]-[SOURCES]

Read the project's selected language version and target framework. Resolve reference assemblies through `project.assets.json` and follow conditional package versions through the evaluated MSBuild items.

- Packages: compare the BCL and relevant LanguageExt, Thinktecture, or Mapperly members with hand-written behavior
- Generated members: inspect the partial declaration for the relevant facet, such as `Items`, `Switch`, equality, validation, or logging
- Visibility: `EmitCompilerGeneratedFiles` exposes generator output on disk. A missing file alone says little about members in the compilation
- Host SDKs: XML documentation can omit types and members. Use assembly metadata and the host's registration rules for those cases

## [03]-[MAPPING]

Use Roslyn to resolve overloads, extensions, explicit implementations, attributes, partial declarations, and generated members. Derive effective visibility from the enclosing types and the member's own access.

Trace reflection through the arguments of `GetType` and the origin of names assembled at runtime. A generated read can be the only visible use of an item exposed by `Items`. Compare related names by the contracts they carry, including collection types beside their elements.

## [04]-[MECHANISMS]

Use nominal types, compiler synthesis, and generators to state behavior once. Choose forms supported by the project's evaluated `LangVersion`, reference assemblies, and analyzer settings.

[DECLARATIONS]:
- Records: positional `record` declares constructor, `init` properties, value equality, `Deconstruct`, `ToString`, and `with` in one line
- Equality: records compare members through `EqualityComparer<T>.Default`, `string`, `Seq`, and `HashMap` by content and arrays by reference
- Copies: `with { }` copies a record with named members changed, in place of a constructor call restating every unchanged member
- Options: `required` and `init` members with defaults replace a constructor parameter per option, and compiler refuses initializers missing one
- Primary constructors: class parameters replace fields and `this.x = x` lines, field or property initializers normalizing one parameter once
- Backing fields: `field` in accessors replaces a private field beside its property, normalizing in `init` and caching through `??=` on classes
- Nested names: cases nested in their base read as `Selection.Many` and `Command<TInvoke>.Run`, one name in place of an affix per case
- Arity: static classes beside a generic type of their name (`Item`, `Item<T>`) hold factories inferring it, as types key by name and arity
- Same name: properties take their type's name (`Gamut Gamut`), and static factories on their type (`X.Of`) replace `XFactory` or `CreateX`

[GENERATORS]:
- Partial: `partial` declarations take members their generator writes (Thinktecture, `[LoggerMessage]`, `[GeneratedRegex]`, `[JsonSerializable]`)
- Value objects: `[ValueObject<TKey>]` writes factories, equality, comparison, operators, `IParsable`, and key conversions from one key and its rule
- Composites: `[ComplexValueObject]` writes equality and factories, `[IgnoreMember]` and `[MemberEqualityComparer]` picking which members compare
- Text forms: `[ObjectFactory<string>]` with one `Validate` and one `ToValue` writes `Parse`, `TryParse`, `IParsable`, and serializer conversions
- Smart enums: `[SmartEnum]` items holding data and `[UseDelegateFromConstructor]` behavior replace an `enum` and a `switch` per reader
- Item sets: `Items` lists a set once, and generic code reaches `Items`, `Get`, and `TryGet` of every set through `ISmartEnum<TKey, T, TError>`
- Unions: `[RegularUnion]` partial records close nested `sealed` cases under a private constructor and an exhaustive `Switch`
- Language unions: `union X(A, B)` closes a union over existing types, and switch expressions missing a case fail CS8509
- Accessors: `[UnsafeAccessor]` extern methods read non-public host members by signature, in place of reflection over a name string

[RESULTS]:
- Absence: `Option<A>` with `Optional` at a nullable boundary replaces `null` returns, `bool Try*(out T)` pairs, and `IsSome` tests before an unwrap
- Failure: `Fin<A>` with `guard` and typed `Expected` errors replaces exceptions as outcomes, `(bool, T, string)` tuples, and `default` on failure
- Accumulation: tuple `Apply` and `Traverse` over `Fin` checks replace hand-written error lists, `Bind` and `TraverseM` stopping at first failure
- Effects: `IO.lift` at throwing host calls replaces `try` and `catch`, and `use` with `Bracket` a `finally` whose release finishes synchronously
- Collections: `Seq`, `HashMap` and `Map` support persistent updates and structural equality. `toSeq(input).Strict()` snapshots mutable input

[MEMBERS]:
- Patterns: type, property, extended property, relational, list, and tuple patterns in switch expressions replace `if` chains, casts, and `is` tests
- Lists: list patterns bind split parts (`text.Split(':') is [var paper, var model]`), in place of length tests and index reads
- Collections: `[.. head, item, .. option.ToSeq()]` builds a target-typed `Seq<T>`, `ImmutableArray<T>`, or span, in place of builders and `Concat`
- Params: `params ReadOnlySpan<T>` and `params Seq<T>` take lists of items or strategies, in place of an overload per count or array arguments
- Generic math: one member constrained on `INumber<T>` or `IBinaryInteger<T>` replaces a copy per numeric type, its limits read from `T`
- Static interface members: `static abstract` and `static virtual` members move per-type factories and constants onto their type, read as `T.Member`
- Extension members: `extension(<receiver>)` blocks give foreign types properties, operators, and members, in place of `GetX(x)` helpers and wrappers
- Static extensions: blocks with unnamed receiver (`extension(Command<Invoke>)`) add factories read as `Command<Invoke>.Toggle(...)`
- Caller information: `[CallerArgumentExpression]` and `[CallerMemberName]` derive a label from call text, in place of a caption string per call

[VISIBILITY]:
- Levels: `public` for API outside clients use, called here or not, `internal` for the rest, `file` for types one file reads, `private` for members
- Modifiers: read explicit access and apply C# defaults where a declaration omits the modifier
- Sealing: classes are `sealed` at every level, and a contract clients subclass is an `abstract` base
- Interfaces: explicit interface implementation keeps interface members off a type's public members

Host rules apply where a compiler or generator refuses a form:
- Extension blocks compile only inside a top-level, non-generic static class (CS9283), never nested in their concept's type or generic over it
- `file` applies to types alone (CS0106), and members their own file alone reads stay `private`
- Language unions require `IUnion` and `UnionAttribute` in the target's references. Thinktecture `[RegularUnion]` models a hierarchy of declared cases
- Types a validating factory gates keep a private constructor, as primary constructors compile `public`, `protected` on abstract types
- Thinktecture types refuse primary constructors (TTRESG043), as their generator owns a private one

## [05]-[PATTERNS]

C# code repeats patterns below, each a candidate a map confirms before any rebuild:

| [INDEX] | [PATTERN]                 | [LOOK_FOR]                                                 | [REBUILD]                                      |
| :-----: | :------------------------ | :--------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Operations beside types   | `Xs`, `XOps`, `XExtensions`, `XFactory` class over `X`     | Members, static factories, static extensions   |
|  [02]   | Hand-rolled equality      | `Equals` and `GetHashCode` over member tuple or comparer   | Record, `[ComplexValueObject]` members         |
|  [03]   | Repeated guards           | `guard` rule over one primitive across types               | One `[ValueObject<T>]` holding rule            |
|  [04]   | Hand-rolled results       | `bool Try*(out T)`, `null` lookup, `(bool, T)`, `IsSome ?` | `Option`, `Fin`, `Match`, tuple `Apply`        |
|  [05]   | Hand-rolled text forms    | `Parse` beside `ToString` override on one value type       | `[ObjectFactory<string>]`, `IParsable`         |
|  [06]   | Constructor boilerplate   | Fields set from parameters, field beside its property      | Primary constructor, record, `field`           |
|  [07]   | Enums with switches       | `enum` or key string branched in many members              | Smart enum items holding data, delegates       |
|  [08]   | Flags and kind fields     | Exclusive booleans, `is` tests, kind beside payload fields | `[RegularUnion]` record, nested `sealed` cases |
|  [09]   | Per-type copies           | Overloads differing by numeric type or per-type value      | Generic member, `static abstract` member       |
|  [10]   | Restated copies           | Constructor restating members, `List<T>` filled once       | `with`, collection expression                  |
|  [11]   | Interface per implementer | `IX` with one implementer                                  | `sealed` concrete type, `Func` value           |
|  [12]   | Visibility past readers   | `public` in product code, `internal` type one file reads   | `internal`, `file`, `private`                  |

Rows hold under conditions below:
- Row [01] -> generic `X<T>` takes static class `X` inferring `T`, and foreign `X` takes static extension block
- Row [01] -> operations a host calls by name (command, component, handler registration) stay where their registration reads them
- Row [01] -> group extension blocks by concept in a top-level, non-generic static class
- Row [02] -> records holding reference identity over mutable host graphs (`ReferenceEquals`, `RuntimeHelpers.GetHashCode`) keep their override
- Row [03] -> rules or bounds that depend on the owning type stay in its validating factory
- Row [04] -> host setters taking `null` read `ValueUnsafe` at their call, and host `Try*` calls convert to `Option` at their call alone
- Row [05] -> types no parser, serializer or binder reads keep their validating factory and text formatter
- Row [06] -> Thinktecture types and types a validating factory gates keep their private constructor
- Row [07] -> facts one consumer owns stay at its `Map`, and `enum` types a host or native API defines stay at their boundary
- Row [09] -> overloads a host registers by reflected signature (Grasshopper 2 `ConversionServer` conversions) stay one per signature
- Row [11] -> keep interfaces hosts or clients implement, static abstract constraints and interfaces that hide type arguments from consumers
- Row [12] -> types a host loads by reflection (plug-in, command, component) keep the level their loader reads
