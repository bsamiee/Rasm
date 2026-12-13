# [SERILOG]

`Serilog` adds one `IDestructuringPolicy` that unwraps a keyed smart enum and a simple value object to the key and an ad hoc union to its current `Value`. Every other type falls through to Serilog's own destructuring.

## [01]-[REGISTRATION]

`UsingThinktectureRuntimeExtensions` is an extension method on `LoggerDestructuringConfiguration` with an optional `TypesToRenderAsString renderAsString` parameter (default `None`) that registers the policy through `Destructure.With` and returns the `LoggerConfiguration` for chaining:
- Serilog takes the first policy that succeeds, the first `renderAsString` wins
- `UsingThinktectureRuntimeExtensions` runs once before `CreateLogger()`

```csharp
internal static class Logging {
    public static Logger Create(TypesToRenderAsString renderAsString) =>
        new LoggerConfiguration()
            .WriteTo.Console(outputTemplate: "{Message:j}{NewLine}", formatProvider: CultureInfo.InvariantCulture)
            .Destructure.UsingThinktectureRuntimeExtensions(renderAsString)
            .CreateLogger();
}
```

`{Message:j}` renders every captured property as JSON: a string scalar shows quotes, a number shows none, and a structure shows braces with a `$type` tag.

## [02]-[POLICY]

`TryDestructure` receives the boxed value and calls `MetadataLookup.Find` on its runtime type:
- Lookup walks base types, a smart enum item declared as a derived class unwraps to its key
- Types without metadata return `null` and the policy declines
- Keyed smart enums and simple value objects pass their key back to the pipeline, and ad hoc unions pass their `Value`
- Complex value objects, keyless smart enums, and regular unions return `null`, `TryDestructure` returns `false`
- Serilog reflection renders public instance properties of a declined value with a `$type` property
- Policy runs again on the inner value, and a union holding a smart enum unwraps through both layers
- Inner values without metadata reach reflection with the limits of any `{@Property}`
- Object factories never reach the log, the policy reads the key alone, a value object with a `string` factory that renders `42%` logs `42`

```csharp
[SmartEnum<string>]
internal sealed partial class Status {
    public static readonly Status Pending = new("Pending");
    public static readonly Status Paid = new("Paid");
}

[ValueObject<decimal>]
internal sealed partial class Amount;

[ComplexValueObject]
internal sealed partial class Bounds {
    public decimal Lower { get; }
    public decimal Upper { get; }
}

[AdHocUnion<Amount, string>]
internal sealed partial class AmountOrText;

[AdHocUnion<Bounds, int>]
internal sealed partial class BoundsOrNumber;

[AdHocUnion<Status, string>]
internal sealed partial class StatusOrText;

[SmartEnum]
internal sealed partial class Channel {
    public static readonly Channel Email = new(lineLimit: 998);

    public int LineLimit { get; }
}

[RegularUnion]
internal closed partial record Shape {
    internal sealed record Circle(double Radius) : Shape;
}

internal sealed record Entry(Status Status, Amount Total);

internal static class Families {
    private static readonly Amount Total = Amount.Create(99.95m);
    private static readonly Bounds Range = Bounds.Create(1m, 10m);

    public static IO<Unit> Log(Logger logger, string stored) =>
        Seq<(string Label, object Value)>(
                ("keyed smart enum", Status.Get(stored)),
                ("simple value object", Total),
                ("union holding string", (AmountOrText)"pending"),
                ("union holding value object", (AmountOrText)Total),
                ("union holding smart enum", (StatusOrText)Status.Paid),
                ("union holding complex value object", (BoundsOrNumber)Range),
                ("record with members", new Entry(Status.Paid, Total)),
                ("complex value object", Range),
                ("keyless smart enum", Channel.Email),
                ("regular union", new Shape.Circle(2.5)))
            .TraverseM(sample => IO.lift(() => logger.Information($"{sample.Label}: {{@Value}}", sample.Value)))
            .As()
            .Map(static _ => unit);
}
```

```text
keyed smart enum: "Paid"
simple value object: 99.95
union holding string: "pending"
union holding value object: 99.95
union holding smart enum: "Paid"
union holding complex value object: {"Lower": 1, "Upper": 10, "$type": "Bounds"}
record with members: {"Status": "Paid", "Total": 99.95, "$type": "Entry"}
complex value object: {"Lower": 1, "Upper": 10, "$type": "Bounds"}
keyless smart enum: {"LineLimit": 998, "$type": "Channel"}
regular union: {"Radius": 2.5, "$type": "Circle"}
```

- Unwrapped families render their inner value, as a scalar only when the inner value is one
- Records render through reflection with each member passing through the policy again
- Declined families render the public instance properties they declare

Without the policy, the same calls print:
- `{"Key": "Paid", "$type": "Status"}` for the smart enum
- `{"$type": "Amount"}` for the value object, the generated key member is a private field reflection never finds
- Every `IsX` and `AsX` accessor for an ad hoc union, with the inactive `AsX` throwing `InvalidOperationException` into the log line

## [03]-[DEPTH_LIMITS]

`ToMaximumDepth`, `ToMaximumCollectionCount`, and `ToMaximumStringLength` chain on `Destructure` and cap every destructuring, including a graph reached through an unwrapped value. Each unwrap by the policy re-enters the pipeline one level deeper, a generated value costs one depth level per layer, and a layer past the limit renders as `null`. Raise the limit by one for every generated layer between the log call and the key.

## [04]-[STRING_RENDERING]

`TypesToRenderAsString` names one flag per family (`SmartEnums`, `ValueObjects`, `AdHocUnions`):
- Flagged families render as `new ScalarValue(value)`, Serilog calls `ToString()` on the value when it writes the event
- Unflagged families unwrap as before
- No flag reaches a complex value object, a keyless smart enum, or a regular union, the policy declines them first

| [INDEX] | [INPUT]                          | `None`                     | `All`                         | `AdHocUnions`                 |
| :-----: | :------------------------------- | :------------------------- | :---------------------------- | :---------------------------- |
|  [01]   | Keyed smart enum                 | `"Paid"`                   | `"Paid"`                      | `"Paid"`                      |
|  [02]   | Simple value object              | `99.95`                    | `"99.95"`                     | `99.95`                       |
|  [03]   | Value object in union            | `99.95`                    | `"99.95"`                     | `"99.95"`                     |
|  [04]   | Complex value object in union    | Structure with `$type` tag | `"{ Lower = 1, Upper = 10 }"` | `"{ Lower = 1, Upper = 10 }"` |
|  [05]   | Value object with `SkipToString` | `3`                        | Full type name                | `3`                           |

- String-keyed smart enums print the same text under every setting, their `ToString()` returns the key
- Decimal keys change from a number to a string
- Unions under `AdHocUnions` stop unwrapping and render the active member's text through their generated `ToString()`
- Flags act per family and not per graph, a top-level `Amount` under `AdHocUnions` alone unwraps to a number
- `SkipToString = true` removes the generated `ToString()` override and keeps the generated `IFormattable`
- Interpolated strings and plain output templates print the key of a `SkipToString` type through `IFormattable`
- Serilog prints the full type name of a flagged `SkipToString` type with its namespace, a JSON sink exposes the type name first
- Nothing at runtime detects the case, a family receives its flag only when no type in it declares `SkipToString = true`
- `None` stays in place unless every type in the flagged family renders a meaningful `ToString()`

## [05]-[CAVEATS]

`@` selects destructuring, without it Serilog calls `ToString()` and the policy never runs:
- String-keyed smart enums print the same text either way
- Decimal value objects become a string
- Records collapse into one string (`"Entry { Status = Paid, Total = 99.95 }"`)
