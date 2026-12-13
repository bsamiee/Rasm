# [FACTORY_PATHS]

One `Validate` and `ToValue` pair serves System.Text.Json, Newtonsoft.Json, MessagePack, model binding, and Entity Framework Core, each integration point reaches it on its own path:
- Generated `[JsonConverter]`, Newtonsoft `[JsonConverter]`, and `[MessagePackFormatter]` attributes bind the factory value type at compile time
- Registered converter factory, model binder provider, and value converter factory read the type's factories from its metadata at runtime

## [01]-[RUNTIME_SELECTION]

Each integration point filters the type's factories by its flag and value type and falls back to the key member when no factory matches, a type without a key member has no conversion at that point:

| [INDEX] | [INTEGRATION]                | [CONDITION]                                                      | [FALLBACK]                          |
| :-----: | :--------------------------- | :--------------------------------------------------------------- | :---------------------------------- |
|  [01]   | System.Text.Json             | `SystemTextJson` flag, `T` no ref struct or `ReadOnlySpan<char>` | Key member                          |
|  [02]   | Newtonsoft.Json, MessagePack | Matching flag, `T` no ref struct                                 | Key member                          |
|  [03]   | Entity Framework Core        | `UseWithEntityFramework = true`, `T` no `ReadOnlySpan<char>`     | Key member                          |
|  [04]   | Model binding                | `UseForModelBinding = true`, `T` no `ReadOnlySpan<char>`         | Key member                          |
|  [05]   | Serilog destructuring        | None                                                             | Key member, union value, or nothing |

`ISpanParsable<TSelf>` joins `IParsable<TSelf>` when the key member is span parsable or a `ReadOnlySpan<char>` factory exists:
- Span overloads of `Parse` and `TryParse` parse the key
- `Parse("express".AsSpan(), provider: null)` on an `int`-keyed type with a `string` factory throws `FormatException`

## [02]-[ENTITY_FRAMEWORK_READ_PATH]

`HasCorrespondingConstructor = true` declares a constructor with one parameter of type `T`, generated metadata holds the expression `static TSelf (T value) => new TSelf(value)`, and the value converter compiles it for reads while `UseConstructorForRead` is `true`:
- Rows read through the constructor materialize without `Validate` and without normalization, the stored value is trusted as it is
- Rows without a separator reach the instance as the constructor split them
- JSON, MessagePack, and model binding read through `Validate` in every case, Entity Framework Core alone uses the constructor
- 059 reports a missing constructor, 060 reports a smart enum with the setting
- Reads without the constructor, or under `UseConstructorForRead = false`, call `Validate`, and its error becomes a `ValidationException`
- `null` items from `Validate` for a non-null column become an exception that names the factory and the type
- Every write calls `ToValue`

```csharp
[ComplexValueObject(DefaultStringComparison = StringComparison.OrdinalIgnoreCase)]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.Json, UseWithEntityFramework = true, UseForModelBinding = true, HasCorrespondingConstructor = true)]
internal sealed partial class Location {
    public string Store { get; }
    public string Path { get; }

    private Location(string value) => (Store, Path) = Split(value);

    static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref string store, ref string path) =>
        (validationError, store, path) = (store.Trim(), path.Trim()) switch {
            ("", _) or (_, "") => (new ValidationError("store or path is blank"), store, path),
            (var held, _) when held.Contains(':', StringComparison.Ordinal) => (new ValidationError($"store '{held}' holds ':'"), store, path),
            var (held, at) => (null, held, at),
        };

    public static ValidationError? Validate(string? value, IFormatProvider? provider, out Location? item) =>
        value?.Split(':', 2) switch {
            [var store, var path] => Validate(store, path, out item),
            _ => Validate(value ?? "", "", out item),
        };

    public string ToValue() => $"{Store}:{Path}";

    private static (string Store, string Path) Split(string value) =>
        value.Split(':', 2) switch { [var store, var path] => (store, path), _ => (value, "") };
}
```

`string` `Validate` splits the text and delegates to the generated member `Validate`:
- Hook trims and rejects on the JSON, model binding, and `Parse` paths
- Reads of `" store :doc"` keep the padding through the constructor and trim it through `Validate`

`Configuration` passed to `UseThinktectureValueConverters`, `AddThinktectureValueConverters`, or `HasThinktectureValueConverter` sets column lengths, strategies skip a type with a factory flagged `UseWithEntityFramework`, and every other column length comes from `HasMaxLength`:

| [INDEX] | [SETTING]                             | [DEFAULT]                               | [EFFECT]                                           |
| :-----: | :------------------------------------ | :-------------------------------------- | :------------------------------------------------- |
|  [01]   | `UseConstructorForRead`               | `true`                                  | Factories with the constructor read through it     |
|  [02]   | `SmartEnums.MaxLengthStrategy`        | `DefaultSmartEnumMaxLengthStrategy`     | Longest string key, rounded up to a multiple of 10 |
|  [03]   | `KeyedValueObjects.MaxLengthStrategy` | `NoOpKeyedValueObjectMaxLengthStrategy` | No length                                          |

Length presets and strategies:
- `Configuration.NoMaxLength` is the preset that skips the length step for both families
- Default and no-op strategies expose one `Instance`
- `FixedSmartEnumMaxLengthStrategy` and `FixedKeyedValueObjectMaxLengthStrategy` set the one length an external schema states
- `CustomSmartEnumMaxLengthStrategy` takes a `Func<Type, Type, IReadOnlyList<ISmartEnumItem>, MaxLengthChange>`
- `CustomKeyedValueObjectMaxLengthStrategy` takes a `Func<Type, Type, MaxLengthChange>`
- `MaxLengthChange.None` leaves a column alone
- Strategy's second constructor argument `overwriteExistingMaxLength` replaces a length `HasMaxLength` set before

```csharp
Configuration keyWidth = new() {
    SmartEnums = new SmartEnumConfiguration {
        MaxLengthStrategy = new CustomSmartEnumMaxLengthStrategy(static (_, keyType, items) =>
            keyType == typeof(string) ? items.Max(static item => ((string)item.Key).Length) : MaxLengthChange.None),
    },
};
```

## [03]-[MULTIPLE_FACTORIES]

Factories with distinct `T` coexist on one type with one `Validate` and one `ToValue` per `T`:
- Second `ToValue` is an explicit interface member
- Factories sharing one integration point are 068 for `UseWithEntityFramework`, 069 for `UseForModelBinding`, and 070 for `UseForSerialization`

```csharp
[SmartEnum<int>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.Json, UseForModelBinding = true)]
[ObjectFactory<char>(UseForSerialization = SerializationFrameworks.MessagePack)]
internal sealed partial class Level {
    public static readonly Level Low = new(1, name: "low", symbol: 'L');
    public static readonly Level High = new(2, name: "high", symbol: 'H');

    private readonly string _name;
    private readonly char _symbol;

    public static ValidationError? Validate(string? value, IFormatProvider? provider, out Level? item) => Found(value, level => level._name == value, out item);
    public static ValidationError? Validate(char value, IFormatProvider? provider, out Level? item) => Found(value, level => level._symbol == value, out item);

    public string ToValue() => _name;
    char IConvertible<char>.ToValue() => _symbol;

    private static ValidationError? Found<T>(T value, Func<Level, bool> named, out Level? item) =>
        (item = Items.FirstOrDefault(named)) switch {
            null => new ValidationError($"'{value}' names no level"),
            _ => null,
        };
}
```

- Both JSON serializers write `"high"`
- MessagePack converts through the `char` factory and encodes `'H'` as code unit 72

## [04]-[SPAN_BASED_JSON]

`ReadOnlySpan<char>` factories flagged `SystemTextJson` receive the JSON string as a span through generated `ThinktectureSpanParsableJsonConverterFactory<TSelf, ValidationError>`:
- Reader transcodes values of at most 128 UTF-8 bytes on the stack and rents from `ArrayPool<char>.Shared` for longer ones
- Reader unescapes an escaped value first and rejects a token other than a string or a property name with `JsonException`
- `StringPool` of CommunityToolkit.HighPerformance returns the stored `string` for a repeated value

```csharp
using CommunityToolkit.HighPerformance.Buffers;

[ValueObject<string>(SkipIComparable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ObjectFactory<ReadOnlySpan<char>>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
internal sealed partial class Region {
    public static ValidationError? Validate(ReadOnlySpan<char> value, IFormatProvider? provider, out Region? item) =>
        Validate(StringPool.Shared.GetOrAdd(value), provider, out item);

    public ReadOnlySpan<char> ToValue() => _value;
}
```

- `ReadOnlySpan<char>` with `SystemTextJson` is the one supported ref-struct combination
- 078 reports a ref-struct factory with `UseWithEntityFramework` or `UseForModelBinding`, neither accepts a ref struct as a generic argument
- 108 warns when a ref-struct factory is flagged for a framework that ignores it, the generator binds the key member in the attributes for them
- `string` and `ReadOnlySpan<char>` factories on one type share no `SystemTextJson` flag (070)
- `Region` implements `ISpanParsable<Region>` through its parsable `string` key, `Region.Parse("eu".AsSpan(), null)` reaches the span `Validate`
- Plain classes with a span factory and no `string` factory implement neither `IParsable` nor `ISpanParsable`
- String-keyed smart enums read through the span converter without a factory, `DisableSpanBasedJsonConversion = true` returns to the string converter

## [05]-[POLYMORPHIC_DISCRIMINATOR]

Smart enums can be the discriminator of a polymorphic converter:
- Items name the case in the payload
- `[UseDelegateFromConstructor]` method with a `ref Utf8JsonReader` parameter reads the case back
- `ref` parameter makes the generator emit a nested delegate type

```csharp
internal closed record Shape;
internal sealed record Circle(double Radius) : Shape;
internal sealed record Square(double Side) : Shape;

[SmartEnum<string>]
internal sealed partial class ShapeKind {
    public static readonly ShapeKind Circle = new(nameof(Circle), Read<Circle>);
    public static readonly ShapeKind Square = new(nameof(Square), Read<Square>);

    [UseDelegateFromConstructor]
    public partial Shape? Read(ref Utf8JsonReader reader, JsonSerializerOptions options);

    private static Shape? Read<T>(ref Utf8JsonReader reader, JsonSerializerOptions options) where T : Shape =>
        JsonSerializer.Deserialize<T>(ref reader, options);
}
```
