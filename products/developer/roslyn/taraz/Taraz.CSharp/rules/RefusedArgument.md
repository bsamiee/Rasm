# [TRZ3051]

Members can refuse values their parameter type accepts. Pass a value inside the member's contract. The message states what the member does with the refused value.

Locals, casts, and branches count. A report needs every value that reaches the parameter to match one row.

Rows come from each additional file named `Arguments.txt` or `Arguments.<name>.txt`, one `<member>;<parameter>;<refused>;<effect>` per line. Property rows name `value` as the parameter, and a row over an enum type names the type its values convert to. `|` separates alternatives, `&` joins conditions, and `!` negates one:

| [INDEX] | [CONDITION]                    | [MATCHES]                                                 |
| :-----: | :----------------------------- | :-------------------------------------------------------- |
|  [01]   | `<id>`                         | Read, call, or constant of a member, or a value of a type |
|  [02]   | `<`, `<=`, `>`, `>=`, `=`      | Constant compared with a number or another parameter      |
|  [03]   | `=null`, `=true`, `=NaN`       | Constant equal to the literal                             |
|  [04]   | `default`, `literal`           | Default value, or a literal                               |
|  [05]   | `exact`                        | Value with a runtime type known at compile time           |
|  [06]   | `direct`                       | Call that cannot reach an override                        |
|  [07]   | `from <condition>`             | Value before its casts                                    |
|  [08]   | `on <condition>`               | Receiver or operand the value comes from                  |
|  [09]   | `after <id>`                   | Value the member ran on before the call                   |
|  [10]   | `each <condition>`             | Element of a created collection                           |
|  [11]   | `with <parameter> <condition>` | Another argument of the call                              |
|  [12]   | `static`                       | Static read-only field or property that stores its value  |
|  [13]   | `matches <pattern>`            | Constant text matching a regular expression               |

## [01]-[REPORTS]

```csharp
KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.CosineDistance);
```

```csharp
const double tolerance = -0.01;
double[]? solved = matrix.BackSolve(tolerance, rhs);
```

```csharp
joined.Append(new Mesh[] { first, null!, last });
```

```csharp
LocalTimePattern pattern = LocalTimePattern.CreateWithInvariantCulture("H");
char typed = (char)ConsoleKey.OemMinus;
```

## [02]-[KEEPS]

```csharp
KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
double angle = KDTree.CosineDistance(points[0], points[1]);
```

```csharp
double[]? solved = matrix.BackSolve(0.01, rhs);
joined.Append(parts.OfType<Mesh>());
```

```csharp
LocalTimePattern pattern = LocalTimePattern.CreateWithInvariantCulture("%H");
char typed = (char)ConsoleKey.A;
```
