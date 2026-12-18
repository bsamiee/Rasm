# [TRZ3130]

Delegate call prepared from its target method's parameters, read them from the delegate type.

Delegates closed over a first argument take one parameter fewer than their target, and a contravariant target declares wider parameter types.

## [01]-[REPORTS]

```csharp
internal static object? Run(Delegate handler, Func<Type, object?> supply)
    => handler.DynamicInvoke([.. handler.Method.GetParameters().Select(parameter => supply(parameter.ParameterType))]);
```

## [02]-[KEEPS]

```csharp
internal static object? Run(Delegate handler, Func<Type, object?> supply)
    => handler.DynamicInvoke([.. handler.GetType().GetMethod("Invoke")!.GetParameters().Select(parameter => supply(parameter.ParameterType))]);
```
