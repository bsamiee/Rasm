using Rasm.RhinoCommon.Widgets.Drawing;
using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using SkiaSharp;
using System.Runtime.InteropServices;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

[System.Runtime.Versioning.SupportedOSPlatform("macos")]
internal sealed class DisplayPrograms(DisplayRows rows, DisplayIdentity identities) {
    private readonly Pool<rhino_component> _components = rows.Pool<rhino_component>(rhino_display_pool.components);
    private readonly Pool<rhino_landmark> _landmarks = rows.Pool<rhino_landmark>(rhino_display_pool.landmarks);
    private readonly Pool<double> _values = rows.Pool<double>(rhino_display_pool.values);
    private readonly Pool<rhino_operation> _operations = rows.Pool<rhino_operation>(rhino_display_pool.operations);
    private readonly Pool<rhino_scalar> _scalars = rows.Pool<rhino_scalar>(rhino_display_pool.scalars);

    private readonly OrderedDictionary<Key, (uint First, BoundComponents Codec)> _bounds = rows.Ordered<Key, (uint, BoundComponents)>();
    private readonly Dictionary<Scalar, rhino_scalar> _programs = rows.Cache<Scalar, rhino_scalar>(ReferenceEqualityComparer.Instance);
    private readonly Dictionary<object, uint> _indices = rows.Cache<object, uint>(ReferenceEqualityComparer.Instance);
    private HashMap<(Key Pane, Key Control), SKRect> _controls;

    internal static readonly rhino_scalar Whole = new() { constant = 1d };

    internal Seq<(uint First, BoundComponents Codec)> Bounds => toSeq(_bounds.Values);

    internal ReadOnlyMemory<double> Values => _values.Held;

    internal bool SameBindings(DisplayPrograms other) => _bounds.Keys.SequenceEqual(other._bounds.Keys);

    internal Option<ulong> Component(Key key, int index)
        => _bounds.TryGetValue(key, out (uint First, BoundComponents Codec) held) && index < held.Codec.Count ? identities.Component(key, index) : None;

    internal void Controls(HashMap<(Key Pane, Key Control), SKRect> controls) => _controls = controls;

    internal void Register(WidgetPart part, uint index) => _indices.TryAdd(part.Identity, index);

    internal void WriteComponents(DisplayStyles styles)
        => _components.Add(Bounds.Bind(held => held.Codec.Rows.Map((row, index) => (Row: row, Id: identities.Component(held.Codec.Bound.Key, index)))), item => {
            ComponentRow row = item.Row;
            return new rhino_component {
                id = item.Id,
                range = row.Range,
                soft = row.Soft,
                increment = row.Scale.Step,
                origin = row.Scale.Origin,
                whole = row.Scale.Whole.IfNone(0d),
                rest = DisplayRows.Indexed(row.Resting, rest => _scalars.Add(new rhino_scalar { constant = rest })),
                landmarks = _landmarks.Add(row.Scale.Landmarks, mark => new rhino_landmark { at = mark.At, name = styles.Text(mark.Title) }),
                low_refusal = styles.Text(row.Scale.Low),
                high_refusal = styles.Text(row.Scale.High),
                format = styles.Format(row.Format),
                flags = (row.Settable ? rhino_component_flags.none : rhino_component_flags.locked) | (row.Scale.Signed ? rhino_component_flags.mirrored : rhino_component_flags.none),
                curve = row.Scale.Curve.Lowered,
            };
        });

    internal rhino_range Samples(Seq<double> values) => _scalars.Add(values, static value => new rhino_scalar { constant = value });

    internal rhino_range Constant(Option<double> value) => DisplayRows.Indexed(value, held => _scalars.Add(new rhino_scalar { constant = held }));

    internal uint First(Bound bound) => RangeOf(bound).first;

    internal rhino_range RangeOf(Bound bound)
        => rows.Settled<rhino_range>(_bounds.TryGetValue(bound.Key, out (uint First, BoundComponents Codec) held)
            ? new rhino_range { first = held.First, count = (uint)held.Codec.Count }
            : BoundComponents.For(bound).Map(codec => {
                rhino_range added = _values.Add(codec.Values.AsSpan());
                _bounds[bound.Key] = (added.first, codec);
                return added;
            }));

    internal rhino_scalar Lowered(Scalar scalar)
        => scalar is Scalar.Constant { Amount: var constant } ? new() { constant = constant }
        : DisplayRows.Intern(_programs, scalar, program => {
            uint first = (uint)_operations.Rows.Length;
            return new rhino_scalar { program = new() { first = first, count = Emit(program) - first } };
        });

    internal rhino_place Lowered(ScalarPoint place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    internal static rhino_place At(Point3d at) => new() { x = new() { constant = at.X }, y = new() { constant = at.Y }, z = new() { constant = at.Z } };

    internal rhino_range Lowered(Seq<Scalar> run) => _scalars.Add(run, Lowered);

    internal rhino_range Lowered<T>(Seq<T> sources, Func<T, rhino_place> place)
        => _scalars.Each(sources, source => {
            rhino_place at = place(source);
            _scalars.Add(MemoryMarshal.Cast<rhino_place, rhino_scalar>(new ReadOnlySpan<rhino_place>(in at)));
        });

    internal rhino_range Lowered(Seq<(Scalar From, Scalar To)> spans)
        => _scalars.Each(spans, span => {
            _scalars.Add(Lowered(span.From));
            _scalars.Add(Lowered(span.To));
        });

    private uint Emit(Scalar scalar) {
        rhino_operation row = scalar switch {
            Scalar.Constant { Amount: var value } => new() { kind = rhino_operation_kind.constant, constant = value },
            Scalar.Read { Of: var bound, Component: var component, Kind: var kind } => new() { kind = kind, component = First(bound) + (uint)component },
            Scalar.Pane pane => _controls.Find((pane.Owner, pane.Control)).Map(box => new rhino_operation {
                kind = rhino_operation_kind.screen, axis = (uint)pane.Axis, constant = box.Left + box.Width * (float)pane.At.X, ordinate = box.Top + box.Height * (float)pane.At.Y,
            }).IfNone(new rhino_operation { kind = rhino_operation_kind.constant, constant = Point3d.Unset.X }),
            Scalar.ViewportPoint point => new() {
                kind = rhino_operation_kind.viewport_point, axis = (uint)point.Axis, constant = (float)(point.Axis is 0 ? point.At.X : point.At.Y),
            },
            Scalar.Placed { Of: var part, Axis: var axis } => new() { kind = rhino_operation_kind.placed, component = Index(part), axis = (uint)axis },
            Scalar.Projected { Of: var part, Axis: var axis } => new() { kind = rhino_operation_kind.projected, component = Index(part), axis = (uint)axis },
            Scalar.Proximity { Of: var part, At: var at } => new() {
                second = at.Map(point => (uint)Seq(point.X, point.Y, point.Z).Map(Emit).Strict().Count).IfNone(0u),
                kind = rhino_operation_kind.proximity, component = Index(part),
            },
            Scalar.PointAt { Of: var part } => new() { kind = rhino_operation_kind.point_at, component = Index(part) },
            Scalar.State { Of: var part, Test: var test } => new() {
                kind = rhino_operation_kind.state, component = Index(part), second = test.Map(static state => 1u + (uint)state.Lowered).IfNone(0u),
            },
            Scalar.StateWeight { Of: var part, States: var states } => new() {
                kind = rhino_operation_kind.state_weight, component = Index(part), second = states.Fold(0u, static (mask, state) => mask | (1u << (int)state.Lowered)),
            },
            Scalar.Seen { Of: var part } => new() { kind = rhino_operation_kind.seen, component = Index(part) },
            Scalar.Taken { First: var first, Second: var second } => new() { kind = rhino_operation_kind.taken, component = Index(first), second = Index(second) },
            Scalar.Applied { Operation: var operation, Left: var left, Right: var right } => Binary(operation, left, right),
            Scalar.Uniform { Kind: var kind, Modifiers: var modifiers } => new() { kind = kind, component = HeldKeys.NativeModifiers(modifiers) },
        };
        return 1u + _operations.Add(row);

        rhino_operation Binary(rhino_operation_kind operation, Scalar left, Scalar right) {
            _ = Emit(left);
            _ = Emit(right);
            return new() { kind = operation };
        }
    }

    internal uint Index(WidgetPart part) => _indices.TryGetValue(part.Identity, out uint at) ? at : rows.Settled(Fin.Fail<uint>(Fault.Of(RhinoReason.Missing, typeof(WidgetPart))));
}
