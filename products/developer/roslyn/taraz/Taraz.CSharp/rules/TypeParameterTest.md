# [TRZ3007]

A test for a concrete subtype ties a generic operation to one implementation of its constraint. Dispatch through the constraint when both types belong to the source assembly.

External interfaces and overrides can require runtime type dispatch, and their exemption covers patterns, casts, and type equality.

## [01]-[REPORTS]

```csharp
internal abstract record Stage;
internal sealed record Dither(int Levels) : Stage;

internal static class Stages {
    internal static bool Dithered<TState>(TState state) where TState : Stage => state is Dither;
    internal static bool Named<TState>() where TState : Stage => typeof(TState) == typeof(Dither);
}
```

## [02]-[KEEPS]

```csharp
internal sealed class StageConverter<TState> : JsonConverter<TState> where TState : Stage {
    public override bool CanConvert(Type typeToConvert) => typeof(TState) == typeof(Dither);
    public override TState? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => null;
    public override void Write(Utf8JsonWriter writer, TState value, JsonSerializerOptions options) { }
}
```
