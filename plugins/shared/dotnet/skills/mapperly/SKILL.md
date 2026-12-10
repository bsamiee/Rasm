---
name: mapperly
description: "Use when writing or reviewing a Mapperly mapper, covering mapping at the host boundary"
---

# [DOTNET_MAPPERLY]

Covers mapping at the host boundary with `Riok.Mapperly`, which generates member assignments at build time and reports each unmapped member as a diagnostic.

Mapperly reads the compilation before other generators add to it:
- Members another generator emits are visible once a referenced assembly exposes them as metadata
- `ImplicitCast` and `MapNestedProperties` miss operators generated for a value object in the mapper's compilation
- Moving a generated type between projects can change automatic conversions, and an explicit mapping keeps them fixed

## [01]-[BOUNDARIES]

Adapters that reference both representations own one internal mapper per aggregate, the only code naming Mapperly or the external contract:
- Static partial mappers fit transformations without stored inputs, and instance mappers hold immutable and pure collaborators
- `[UseMapper]` on a collaborator that is a mapper brings its methods into scope
- Host objects the host copies (`Duplicate()`, a copy constructor) are their own snapshot, and a mapper maps a record a caller stores or compares
- Source method reads (`IsSelected()`) enter through one `[MapPropertyFromSource]` member each

| [INDEX] | [DIRECTION]                          | [MAPPERLY_ROLE]             | [REQUIRED_FORM]                              |
| :-----: | :----------------------------------- | :-------------------------- | :------------------------------------------- |
|  [01]   | External contract to raw input model | Structural mapping          | Validate the raw model before construction   |
|  [02]   | External contract to refined value   | None                        | Type's validating factory, error kept        |
|  [03]   | Validated components to aggregate    | Optional construction       | One constructor total over its components    |
|  [04]   | Value to transport or persistence    | Structural projection       | `Map` over the successful result             |
|  [05]   | Snapshot to next snapshot            | None                        | Named transition returning the next value    |
|  [06]   | Union to external case               | Structural mapping per case | Exhaustive `Switch`, one mapper call per arm |
|  [07]   | Mutable value to a caller's target   | Existing-target mapping     | Target that never escapes its creating scope |
|  [08]   | Persistence query to read model      | Expression projection       | Materialize before validation or effects     |

Mappers are total over their source, and the mapper method is the function a result context maps with (`item.Map(ItemMapper.ToDto)`), a nested context (`IO<Option<A>>`) at its innermost value.

## [02]-[CONFIGURATION]

MSBuild properties, one per option under a `Mapperly` prefix, configure every mapper of a project and name only what differs from the defaults:

```xml
<PropertyGroup Label="Mapperly">
    <MapperlyEnumMappingStrategy>ByName</MapperlyEnumMappingStrategy>
    <MapperlyAutoUserMappings>false</MapperlyAutoUserMappings>
    <MapperlyRequiredMappingStrategy>Target</MapperlyRequiredMappingStrategy>
    <MapperlyThrowOnPropertyMappingNullMismatch>true</MapperlyThrowOnPropertyMappingNullMismatch>
    <MapperlyEnabledConversions>Queryable, Enumerable, Dictionary, Span, Memory, EnumToEnum</MapperlyEnabledConversions>
</PropertyGroup>
```

MSBuild property, `[assembly: MapperDefaults]`, `[Mapper]`, and the per-method attributes apply in that order, each replacing the whole value before it:
- Mappers adding one conversion name their full `EnabledConversions` list
- `RequiredMappingStrategy.Target` reports nothing for a source member the record lacks, `Source` fits an existing host object, and `Both` a full copy
- Conversions left out of the list above parse, format, cast, or construct, and each one a mapper needs is a named user mapping
- Disabled conversions fall through to object-member mapping, which reports `RMG007` or `RMG008` for `string`, enum, and primitive targets
- Composite targets under a disabled conversion report `RMG013`, `RMG066`, or nothing
- `List` and `Dictionary` members with a differing element type map to empty collections once `Enumerable` and `Dictionary` are off
- Derived members map as a new base instance without `ImplicitCast`
- `MapperlyAbstractionsScope` set to `runtime` keeps the attributes in metadata for another assembly's mapper

Options with an effect their name leaves out:

| [INDEX] | [OPTION]                             | [EFFECT]                                                              |
| :-----: | :----------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `ThrowOnMappingNullMismatch`         | `false` returns `""`, `default`, or `new()`, and fills `init` members |
|  [02]   | `ThrowOnPropertyMappingNullMismatch` | `false` skips the assignment and keeps the target's value             |
|  [03]   | `AllowNullPropertyAssignment`        | `false` turns an existing-target mapping into a merge                 |
|  [04]   | `UseDeepCloning`                     | `false` shares the source reference with the target                   |
|  [05]   | `StackCloningStrategy`               | `PreserveOrder` adds `Reverse` before each `Stack<T>` constructor     |
|  [06]   | `NoExpressionInlining`               | Projections call the mapping method in place of inlining its body     |

## [03]-[USER_MAPPINGS]

User mappings own each conversion that formats, validates, or unwraps, and a generated mapping picks them by type pair:

```csharp
[Mapper]
internal static partial class ItemMapper {
    public static partial ItemDto ToDto(Item item);

    [UserMapping]
    private static string MapRange(Bounds range) => range.ToValue();

    [UserMapping]
    private static string MapListed(Instant listed) => InstantPattern.ExtendedIso.Format(listed);
}

internal sealed record Item(Guid Id, Bounds Range, decimal Amount, Instant ListedAt, Seq<Line> Lines);
internal sealed record ItemDto(Guid Id, string Range, decimal Amount, string ListedAt, IReadOnlyList<LineDto> Lines);
```

`Bounds` is a value object with a text `[ObjectFactory<string>]`, and `Enumerable` maps each `Line` of the `Seq` into the host contract's list.

- `[UserMapping]` is required under `AutoUserMappings = false`, and `Default` marks the pair's one default mapping
- Generic user mappings unwrap one container for every element type, and `Use` names one whose lookup finds no match
- Pairs shared between mappers belong in one `internal static class` under `[UseStaticMapper(typeof(T))]`, as `UseStaticMapper<T>` is CS0718 there
- Value objects leave as their key member or `ToValue()`, and enter through their validating factory
- Automatic `Create`, `Parse`, and explicit operators throw on input a factory rejects
- Additional parameters hold values the boundary resolved, fill the target member of their name, and flow into nested mappings and `Use` methods
- Configuration inclusion fits methods with one direction, member meaning, null policy, and omissions
- `ToStringMethod` takes a fixed format provider or an explicit culture parameter

Unions dispatch through their exhaustive `Switch`, with one mapped case per arm:

```csharp
internal static class Changes {
    public static ChangeDto ToDto(Change value) => value.Switch(added: ChangeMapper.ToDto, removed: ChangeMapper.ToDto);
}

[Mapper]
internal static partial class ChangeMapper {
    public static partial ChangeDto ToDto(Change.Added added);
    public static partial ChangeDto ToDto(Change.Removed removed);
}
```

`[MapDerivedType]`, generic, and runtime-target methods throw `ArgumentException` for an unregistered type, and fit a type set registered at run time.

## [04]-[MEMBERS]

Mapperly matches members by exact name, or by `PropertyNameMappingStrategy` (`CaseInsensitive`, `SnakeCase`, `UpperSnakeCase`), and flattens PascalCase paths (`Item.Owner.Id` to `ItemDto.OwnerId`). Attributes state each difference:

```csharp
[Mapper]
internal static partial class ProfileMapper {
    [MapProperty(nameof(Profile.FullName), nameof(ProfileDto.Name))]
    [MapperIgnoreSource(nameof(Profile.Secret), Justification = "Storage alone reads it")]
    [MapperIgnoreTarget(nameof(ProfileDto.Badge), Justification = "Presentation computes it")]
    public static partial ProfileDto ToDto(Profile profile);
}
```

- `nameof(@Item.Owner.Id)` yields the path `Owner.Id`, and a `string[]` takes path segments as written
- `[MapProperty]` unflattens, renames, formats (`StringFormat`, `FormatProvider`), and selects a mapping with `Use`
- `FormatProvider` names a mapper member marked `[FormatProvider]`, and one marked `Default = true` formats every other conversion
- `[MapNestedProperties]` brings every member under one path into scope, ranked after immediate members and automatic flattening
- `[MapValue]` assigns a constant, or the result of a method `Use` names
- `SuppressNullMismatchDiagnostic` fits only a source getter that never returns null
- Nullable sources of non-nullable targets report `RMG089` per member and `RMG090` per type, and a user mapping to `Option` crosses them
- Blank `Justification` values report `RMG096`

Enum pairs map by member name under `ByName`, and explicit pairs cover the rest:

```csharp
[Mapper]
internal static partial class StateMapper {
    [MapEnumValue(StoredState.InProgress, ExternalState.Active)]
    [MapEnumValue(StoredState.Done, ExternalState.Completed)]
    public static partial ExternalState ToExternal(StoredState state);
}

internal enum StoredState { Draft, InProgress, Done, Cancelled }
internal enum ExternalState { Active, Completed, Cancelled, Draft }
```

- `FallbackValue` of `[MapEnum]` replaces the throw for an unmapped value under `ByName` and `ByValueCheckDefined`
- `[MapEnumValue]` pairs take a string literal on either side, outside the naming strategy
- `EnumNamingStrategy` reads `DescriptionAttribute` or `EnumMemberAttribute` text, and falls back to the member name

## [05]-[OWNERSHIP]

Mapping form decides who owns the target while its members are written:

| [INDEX] | [FORM]             | [TARGET_STATE]                            | [CONSTRAINT]                                                 |
| :-----: | :----------------- | :---------------------------------------- | :----------------------------------------------------------- |
|  [01]   | New instance       | Mapper-owned until return                 | Constructor and `init` values precede writable assignments   |
|  [02]   | Object factory     | Factory result, then writable assignments | Constructor parameters and `init` members stay unmapped      |
|  [03]   | Existing target    | Caller-owned mutable value                | Collections add to their content                             |
|  [04]   | Reference handling | Identity graph under one handler          | Registration follows construction, precedes writable members |

- Immutable external records map through one total constructor, and `[MapperConstructor]` selects between equivalent ones
- Types with invariants that depend on assignments after construction take a hand-written factory
- Object factories are pure and synchronous, take at most one parameter, and the first matching signature wins
- Mapperly's `[ObjectFactory]` creates a target, and Thinktecture's `[ObjectFactory<T>]` converts a value object
- Direct assignment shares the source reference, valid where the whole reachable graph is immutable
- Existing-target methods return `void` and write to their second parameter, or the one `[MappingTarget]` marks
- Merges under `AllowNullPropertyAssignment = false` treat an omitted member and a cleared one alike
- `[MappingTargetOriginalValue]` hands a user mapping the target's current value, which it returns for a member an optional source omits

`UseReferenceHandling = true` maps graphs with cycles or shared identity through one `IReferenceHandler` per call, and needs the package's runtime assets:
- Constructor and `init` members run before registration and close no cycle
- Existing-target roots start unregistered, and a back-reference to one needs its pair registered first
- Parameters marked `[ReferenceHandler]` pass a handler into the mapping and its user mappings

## [06]-[PROJECTIONS]

Query projections are expression trees a provider translates, declared in the data adapter as `partial IQueryable<TTarget> ProjectToDto(this IQueryable<TSource> query)`, or as `partial Expression<Func<TSource, TTarget>>` where a query composes it:
- Member configuration comes from the element mapping with the same source and target pair
- Inlined user methods have an expression body, one return statement, or one local followed by a return, and others report `RMG068`
- `[MapperNoExpressionInlining]` keeps a method call the provider translates itself
- Additional parameters are immutable scalar query values
- Property-null options stay outside projections, and the read model matches storage nullability
- Object factories, existing targets, dictionaries, deep cloning, and reference handling stay in memory (`RMG029`)
- Enum strategies a provider cannot translate report `RMG032` and emit a value cast
- Unmatched derived projections return `default(TTarget)`
- Validation, LanguageExt composition, and effects run after `ToListAsync`

## [07]-[CONVERSIONS]

Generators try conversions in one order, and the first enabled match wins. `Use` mappings, nullable sources, and derived types precede it, and a new target instance with mapped members ends it:

| [INDEX] | [STEP] | [CONVERSION]                              | [CONDITION]                                                         |
| :-----: | :----: | :---------------------------------------- | :------------------------------------------------------------------ |
|  [01]   |   1    | Direct assignment                         | Identical types, immutable ones alone under `UseDeepCloning`        |
|  [02]   |   2    | `Queryable`                               | Both are `IQueryable<T>`                                            |
|  [03]   |   3    | `Dictionary`                              | Source of `KeyValuePair`, target a dictionary                       |
|  [04]   |   4    | `Span`                                    | Either is `Span<T>` or `ReadOnlySpan<T>`                            |
|  [05]   |   5    | `Memory`                                  | Either is `Memory<T>` or `ReadOnlyMemory<T>`                        |
|  [06]   |   6    | `Enumerable`                              | Both are `IEnumerable<T>`                                           |
|  [07]   |   7    | `ImplicitCast`                            | Implicit operator exists                                            |
|  [08]   |   8    | `ParseMethod`                             | Source is `string`, target has a static `Parse`                     |
|  [09]   |   9    | `Constructor`                             | Target has a constructor taking the source type                     |
|  [10]   |   10   | `StringToEnum`                            | Source is `string`, target is an enum                               |
|  [11]   |   11   | `EnumToString`                            | Source is an enum, target is `string`                               |
|  [12]   |   12   | `EnumToEnum`, `EnumUnderlyingType`        | Enum to enum or to its underlying type                              |
|  [13]   |   13   | `ExplicitCast`                            | Explicit operator exists, off by default                            |
|  [14]   |   14   | `ToStringMethod`                          | Target is `string`                                                  |
|  [15]   |   15   | `ToTargetMethod`                          | Source has an instance `ToTTarget()`                                |
|  [16]   |   16   | `StaticConvertMethods`, `DateTimeTo*Only` | Static `ToTTarget` on the source, `Create` or `From*` on the target |
|  [17]   |   17   | `Tuple`                                   | Target is a `ValueTuple`                                            |

`StaticConvertMethods` matches a value object's throwing `Create(TKey)`, and a factory under another name matches nothing on the list.

## [08]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                        | [CORRECT_FORM]                                                    |
| :-----: | :------------------------------------------------------------------ | :---------------------------------------------------------------- |
|  [01]   | Mapper conversion that calls `Create` or `Parse`                    | Validating factory outside the mapper                             |
|  [02]   | `MapDerivedType` or a partial `Switch` over a union                 | Exhaustive `Switch`, one mapper call per arm                      |
|  [03]   | Mapper method that builds or unwraps a LanguageExt result or effect | Mapper over the success value, `Map` keeps the context            |
|  [04]   | `ToString()` as the wire contract of a value object                 | Key member, or `ToValue` of an `[ObjectFactory<T>]`               |
|  [05]   | Existing-target mapping over a value the caller published           | New-instance mapping, or a target that never escapes              |
|  [06]   | Private `[UserMapping]` repeated in every mapper that needs it      | One `internal static class` behind `[UseStaticMapper(typeof(T))]` |
|  [07]   | Unsafe accessor over a private constructor or hidden member         | Refined type's declared factory, host's typed member              |
|  [08]   | Object factory that resolves services                               | Pure factory over its parameters                                  |
|  [09]   | Mapping method forwarding its source unchanged to another method    | `Use = nameof(@<owner>.<member>)` or a `[UseStaticMapper]` owner  |
|  [10]   | Assignments or an initializer copying source members one by one     | `partial` mapping, or existing-target `Update` for a host value   |
|  [11]   | User mapping returning a source member path                         | `[MapProperty]` naming source path and target member              |
|  [12]   | Record restating a host property bag the host copies                | Host copy as snapshot, mapper over the record a caller stores     |
|  [13]   | `Update` into a host object with ignored members per union case     | One closure per case folded in order                              |
