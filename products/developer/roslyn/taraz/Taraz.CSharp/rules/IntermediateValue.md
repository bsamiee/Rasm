# [TRZ3055]

Value built whole for readers that take one part of it, read that part directly.

Every read counts, through a local and a query `let` included, and one read of the whole value keeps it. `nameof` reads nothing. `ImageEncoder`, `ImageDecoder`, and `PngFormat` rows in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt` add an image library. Each library has its own direct member:

| [INDEX] | [LIBRARY]                 | [BUILT]                             | [DIRECT]                                |
| :-----: | :------------------------ | :---------------------------------- | :-------------------------------------- |
|  [01]   | MathNet.Numerics          | `Svd` with vectors                  | `computeVectors: false`                 |
|  [02]   | HyperJet                  | `GetGradient`, `GetHessian`         | `G`, `H` at a constant index            |
|  [03]   | QuikGraph                 | Undirected graph partitioned once   | `ForestDisjointSet<T>`                  |
|  [04]   | RecyclableMemoryStream    | `GetBuffer` read to its full length | `GetReadOnlySequence`                   |
|  [05]   | SkiaSharp, System.Drawing | PNG decoded where it was encoded    | Pixel copy                              |
|  [06]   | UnitsNet                  | `ToUnit`, `ConvertToUnit`           | `As`, `ConvertValue`                    |
|  [07]   | SuperLinq                 | Windows projected at once           | Window overload that takes a projection |

Cases that stay:
- Graphs filled in another function, or whose vertex and edge results are read
- Pooled buffers held in a local when the stream can change before the read
- Encoded streams a later write can replace, `CopyTo` and `CopyToAsync` included
- Converters derived from `UnitConverter`, which can change the scalar conversion
- `WindowLeft` and `WindowRight` projections past index zero, as either can yield a single element

## [01]-[REPORTS]

```csharp
Svd<double> spectrum = matrix.Svd(computeVectors: true);
(int, double) measures = (spectrum.Rank, spectrum.ConditionNumber);

double first = jet.GetGradient()[0];

UndirectedGraph<int, SUndirectedEdge<int>> adjacent = new();
adjacent.AddVertexRange(vertices);
foreach (SUndirectedEdge<int> pair in pairs) adjacent.AddEdge(pair);
int groups = adjacent.ConnectedComponents(labels);

byte[] buffer = stream.GetBuffer();
ulong digest = XxHash64.HashToUInt64(buffer.AsSpan(0, (int)stream.Length));

SKImage? copy = SKImage.FromEncodedData(image.Encode(SKEncodedImageFormat.Png, 100));

QuantityValue width = length.ToUnit(unit).Value;

int[] changes = samples.Window(2).Select(static pair => pair[1] - pair[0]).ToArray();
```

## [02]-[KEEPS]

```csharp
Svd<double> decomposition = matrix.Svd();
Matrix<double> solved = decomposition.Solve(rhs);

double[] gradient = jet.GetGradient();
double slope = gradient[0] + gradient[1];

(int Components, IUndirectedGraph<int, SUndirectedEdge<int>> Graph) partition = (graph.ConnectedComponents(labels), graph);

ReadOnlySpan<byte> held = stream.GetBuffer().AsSpan(0, (int)stream.Length);

Length converted = length.ToUnit(unit);

IList<int>[] windows = samples.Window(2).Select(static pair => pair).ToArray();
```
