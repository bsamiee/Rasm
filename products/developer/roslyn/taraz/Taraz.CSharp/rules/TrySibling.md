# [TRZ3110]

Throwing member with a `Try` sibling, call the `Try` form.

Reports cover parsing, dictionary reads, `BinaryPrimitives` reads, and forwarding methods that receive a parameter of their caller. File and folder names can hold any text, so parsing one read from an enumerated folder also counts.

`ContainsKey` or a successful `TryGetValue` on the same receiver and key establishes membership, through a local copy as well. `Remove` can return true after deleting the entry. A length comparison or list pattern covering the bytes read establishes the length of a span.

Another thread can add a key between a read of an atom and its transition. Call `TryAdd` inside the transition when the key was tested outside it.

`Parse` methods a type declares can call the `Parse` of their parts.

## [01]-[REPORTS]

```csharp
int count = int.Parse(text);
int value = entries[key];
int missing = entries.Remove(key) ? entries[key] : 0;
```

```csharp
foreach (string path in Directory.EnumerateFiles(folder)) numbers.Add(int.Parse(Path.GetFileNameWithoutExtension(path)));
```

```csharp
if (cell.Value.Find(key).IsNone) cell.Swap(held => held.Add(key, value));
```

## [02]-[KEEPS]

```csharp
int count = int.TryParse(text, out int parsed) ? parsed : 0;
int value = entries.ContainsKey(key) ? entries[key] : 0;
int header = bytes.Length >= 4 ? BinaryPrimitives.ReadInt32LittleEndian(bytes) : 0;
```

```csharp
cell.Swap(held => held.TryAdd(key, value));
```
