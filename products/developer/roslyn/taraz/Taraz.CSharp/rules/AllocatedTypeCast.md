# [TRZ3057]

`NSObject.Alloc` sends `alloc` to the requested class and wraps the pointer in a plain `NSObject`. A cast to a derived type throws, `as` gives null, and a type pattern never matches.

## [01]-[REPORTS]

```csharp
CALayer? layer = NSObject.Alloc(new Class(typeof(CALayer))) as CALayer;
```

## [02]-[KEEPS]

```csharp
NSObject plain = NSObject.Alloc(new Class(typeof(CALayer)));

CALayer layer = new();
```
