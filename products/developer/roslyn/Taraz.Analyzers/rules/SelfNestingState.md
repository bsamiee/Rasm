# [TRZ3021]

Fixed-point state that wraps its last value each pass never equals it, so join each pass into a finite set.

An assignment or comparison inside a nested lambda or local function belongs to its own execution. It cannot establish a loop feedback path by itself.

## [01]-[REPORTS]

```csharp
Shape shape = start;
while (true) {
    Shape next = new Union(shape, step);
    if (next.Equals(shape)) break;
    shape = next;
}
```

## [02]-[KEEPS]

```csharp
Shape shape = start;
while (true) {
    Shape next = new Union(shape.Left, step);
    if (next.Equals(shape)) break;
    shape = next;
}
```
