# [EXPRESSIONS]

## [01]-[ALGEBRA]

Each node is a frozen record of class, operands over enabled inputs, mode settings, and enabled output. Python operators build Math records, and lowering derives content keys in dependency order:

```python
type Value = bool | int | float | str | tuple[float, ...] | bpy.types.ID
type Operand = Expr | Value | None


class Expr(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    kind: type[bpy.types.Node]
    inputs: tuple[Operand, ...] = ()
    settings: tuple[tuple[str, Value], ...] = ()
    output: int = 0

    def _math(self, operation: "rna_enums.NodeMathItems", *others: Operand, reflected: bool = False) -> Self:
        return type(self)(kind=bpy.types.ShaderNodeMath, inputs=(*others, self) if reflected else (self, *others), settings=(("operation", operation),))

    __add__ = partialmethod(_math, "ADD")
    __radd__ = partialmethod(_math, "ADD", reflected=True)
    __sub__ = partialmethod(_math, "SUBTRACT")
    __rsub__ = partialmethod(_math, "SUBTRACT", reflected=True)
    __mul__ = partialmethod(_math, "MULTIPLY")
    __rmul__ = partialmethod(_math, "MULTIPLY", reflected=True)
    __truediv__ = partialmethod(_math, "DIVIDE")
    __rtruediv__ = partialmethod(_math, "DIVIDE", reflected=True)
    __pow__ = partialmethod(_math, "POWER")
    __rpow__ = partialmethod(_math, "POWER", reflected=True)
    __neg__ = partialmethod(_math, "MULTIPLY", -1.0)
    __abs__ = partialmethod(_math, "ABSOLUTE")
    __floor__ = partialmethod(_math, "FLOOR")
    __ceil__ = partialmethod(_math, "CEIL")
```

`position * 2.0 + Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(None, None, abs(height) + 1))` over `position = Expr(kind=bpy.types.GeometryNodeInputPosition)` and `height = Expr(kind=bpy.types.ShaderNodeSeparateXYZ, inputs=(position,), output=2)` is one graph value:
- `kind.__name__` names the built-in node type
- `inputs` and `output` count sockets `settings` enables: Math `ABSOLUTE` takes one operand, Vector Math `DOT_PRODUCT` output 0 is `Value`
- `None` operands keep an input's default (`inputs=(coordinates, None, 4.0)`)
- Operators bind operations Math and Vector Math both hold, Vector Math lacking `FLOORED_MODULO`, `TRUNC`, and the comparisons
- `-expr` multiplies by -1, and `abs`, `math.floor`, and `math.ceil` dispatch to `__abs__`, `__floor__`, and `__ceil__`
- `eq=False` hashes expressions by identity, so one shared by many operands lowers once, and content keys digest after each dependency
- Keys include class, settings, and each operand's key and selected output, equal content keys sharing one node
- Keys leave out a record's own `output`, Separate XYZ read at `output=0` and `output=2` staying one node
- ID constants and settings encode native module paths, including type, library, and embedded owner
- Each lowering recomputes keys from current ID paths, renamed IDs rekeying dependent expressions
- Group nodes are records with `settings=(("node_tree", group),)`, bodies lowering with Group Output sockets as roots
- `Expr(kind=bpy.types.NodeGroupInput, output=n)` reads group input `n` inside a body
- Geometry, shader, and compositor trees take Math, Vector Math, Mix, and Separate XYZ

## [02]-[LOWERING]

Lowering walks expressions through `ordered`, sources first, reuses the node each key marks, creates the rest, links what `tree.links` lacks, and removes marked nodes the graph no longer reaches:

```python
def lowered(tree: bpy.types.NodeTree, roots: Mapping[bpy.types.NodeSocket, Expr], /, *, mark: str = Expr.__name__) -> Result[tuple[bpy.types.Node, ...], Faults]:
    def encoded(value: object) -> tuple[object, ...]:
        match value:
            case bpy.types.NodeSocket(node=bpy.types.Node() as node, identifier=identifier):
                return node[mark], identifier
            case bpy.types.ID():
                return (value.path_from_module(),)
            case _:
                raise TypeError(value)

    def cells(operand: bpy.types.NodeSocket | Operand) -> NDArray[np.object_]:
        return np.array(operand.path_resolve("default_value") if isinstance(operand, bpy.types.NodeSocket) else operand, dtype=object)

    def created(key: str, kind: type[bpy.types.Node], settings: tuple[tuple[str, Value], ...]) -> bpy.types.Node:
        node = tree.nodes.new(kind.__name__)
        seq.iter(settings, lambda setting: setattr(node, *setting))
        node[mark] = key
        return node

    @cache
    def placed(key: str, kind: type[bpy.types.Node], settings: tuple[tuple[str, Value], ...]) -> bpy.types.Node:
        return held.get(key) or created(key, kind, settings)

    @cache
    def built(expr: Expr) -> tuple[bpy.types.Node, tuple[bpy.types.NodeSocket | Operand, ...]]:
        operands = tuple(output(operand) if isinstance(operand, Expr) else operand for operand in expr.inputs)
        kind = bpy.types.ShaderNodeVectorMath if expr.kind is bpy.types.ShaderNodeMath and any(cells(operand).ndim for operand in operands) else expr.kind
        return placed(blake2b(msgspec.msgpack.encode((kind.__name__, operands, expr.settings), enc_hook=encoded)).hexdigest(), kind, expr.settings), operands

    def output(expr: Expr) -> bpy.types.NodeSocket:
        return tuple(socket for socket in built(expr)[0].outputs if socket.enabled)[expr.output]

    def stored(socket: bpy.types.NodeSocket, operand: Operand) -> Result[None, Faults]:
        value = np.broadcast_to(cells(operand), cells(socket).shape).tolist()
        return catch(setattr, exception=TypeError)(socket, "default_value", value).map_error(partial(Fault.of, Reason.INVALID, socket.path_from_id("default_value")))

    marked = tuple(node for node in tree.nodes if isinstance(node.get(mark), str))
    held = {node[mark]: node for node in reversed(marked)}
    linked = frozenset((link.from_socket, link.to_socket) for link in tree.links)
    lowering = {expr: built(expr) for expr in ordered(roots.values(), lambda expr: (operand for operand in expr.inputs if isinstance(operand, Expr)))}
    inputs = {
        **{socket: operand for node, operands in lowering.values() for socket, operand in zip((entry for entry in node.inputs if entry.enabled), operands, strict=False)},
        **{target: output(expr) for target, expr in roots.items()},
    }
    seq.iter(((source, target) for target, source in inputs.items() if isinstance(source, bpy.types.NodeSocket) and (source, target) not in linked), lambda pair: tree.links.new(*pair))
    seq.iter(frozenset(marked).difference(node for node, _ in lowering.values()), tree.nodes.remove)
    fresh = dict.fromkeys(node for node, _ in lowering.values() if node[mark] not in held)
    constants = ((socket, operand) for socket, operand in inputs.items() if socket.node in fresh and operand is not None and not isinstance(operand, bpy.types.NodeSocket))
    return accumulated(starmap(stored, constants)).map(lambda _: tuple(fresh))
```

`lowered(tree, {set_position.inputs["Position"]: graph})` returns the nodes it created for a layout to place:
- Math records lower to Vector Math once an operand holds components (vector, color, or rotation output, tuple constant)
- Scalar writes to vector `default_value` raise `TypeError`
- `np.broadcast_to(...).tolist()` fills every vector component and alpha, and passes scalars, strings, and IDs through
- Settings and constants reach created nodes alone, the key standing for them on a held node
- `links.new` on a linked pair tags the tree, and lowering compares links against one `tree.links` pass
- Sockets hash and compare equal across wrapper rebuilds and key the `linked` set
- Repeat lowerings of an unchanged graph write nothing and fire no depsgraph update
- Edits rekey the edited record and every record downstream, upstream nodes keeping their nodes, links, and positions
- Removal compares each marked node against the one its key reached, dropping stale nodes and duplicate holders in one pass and leaving unmarked nodes
- `mark` names the owner, and graphs sharing one tree take a mark each
- Refused classes raise `RuntimeError` at `nodes.new` and refused settings `TypeError` as a defect in the graph, refused constants returning faults
