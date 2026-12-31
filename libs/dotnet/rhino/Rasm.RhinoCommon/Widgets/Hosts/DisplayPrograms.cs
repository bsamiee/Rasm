using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[System.Runtime.Versioning.SupportedOSPlatform("macos")]
internal sealed class DisplayPrograms(DisplayRows rows, DisplayIdentity identities) {
    internal readonly record struct Location(DisplayIdentity.Site Site, Option<uint> Self);

    internal readonly record struct Located<T>(T Value, Location Location) where T : class {
        public bool Equals(Located<T> other) => ReferenceEquals(Value, other.Value) && Location == other.Location;
        public override int GetHashCode() => HashCode.Combine(RuntimeHelpers.GetHashCode(Value), Location);
    }

    private static readonly Seq<(KeyModifiers Shortcut, NSEventModifierMask Mask)> s_modifiers = [
        (KeyModifiers.Shift, NSEventModifierMask.ShiftKeyMask), (KeyModifiers.Primary, NSEventModifierMask.CommandKeyMask),
        (KeyModifiers.Option, NSEventModifierMask.AlternateKeyMask), (KeyModifiers.Control, NSEventModifierMask.ControlKeyMask),
    ];

    internal static rhino_scalar Whole { get; } = new() { constant = 1d };

    private readonly Pool<rhino_component> _components = rows.Pool<rhino_component>(rhino_display_pool.components);
    private readonly Pool<rhino_detent> _detents = rows.Pool<rhino_detent>(rhino_display_pool.detents);
    private readonly Pool<double> _values = rows.Pool<double>(rhino_display_pool.values);
    private readonly Pool<rhino_operation> _operations = rows.Pool<rhino_operation>(rhino_display_pool.operations);
    private readonly Pool<rhino_scalar> _scalars = rows.Pool<rhino_scalar>(rhino_display_pool.scalars);

    private readonly OrderedDictionary<Key, (uint First, BoundComponents Codec)> _bounds = rows.Ordered<Key, (uint, BoundComponents)>();
    private readonly Dictionary<Located<Scalar>, rhino_range> _programs = rows.Cache<Located<Scalar>, rhino_range>();

    private readonly Dictionary<object, List<(DisplayIdentity.Site Site, uint Index)>> _indices
        = rows.Cache<object, List<(DisplayIdentity.Site, uint)>>(ReferenceEqualityComparer.Instance);

    private HashMap<(Key Pane, Key Control), SKRect> _controls;

    internal Location LocationOf { get; private set; }
    internal Seq<(uint First, BoundComponents Codec)> Bounds { get; private set; }

    internal ReadOnlyMemory<double> Values => _values.Held;

    // --- [BINDINGS]

    internal bool SameBindings(DisplayPrograms other) => _bounds.Keys.SequenceEqual(other._bounds.Keys);

    internal Option<ulong> Component(Key key, int index)
        => _bounds.TryGetValue(key, out (uint First, BoundComponents Codec) held) && index >= 0 && index < held.Codec.Count ? identities.Component(key, index) : None;

    internal void Controls(HashMap<(Key Pane, Key Control), SKRect> controls) => (_controls, Bounds, LocationOf) = (controls, [], default);

    internal void Register(WidgetPart part, uint index)
        => DisplayRows.Intern(_indices, part.Identity, static _ => []).Add((DisplayIdentity.Site.Of(part), index));

    internal Location Context(WidgetPart part, uint index)
        => new(DisplayIdentity.Site.Of(part), Conversions.Present(_indices[part.Identity].Count > 1, index));

    internal T In<T>(Location location, Func<T> lower) {
        Location prior = LocationOf;
        LocationOf = location;
        try {
            return lower();
        } finally {
            LocationOf = prior;
        }
    }

    internal void WriteComponents(DisplayStyles styles) {
        Bounds = toSeq(_bounds.Values).Strict();
        _components.Add(Bounds.Bind(held => held.Codec.Rows.Map((row, index) => (Row: row, Id: identities.Component(held.Codec.Bound.Key, index)))), item => {
            ComponentRow row = item.Row;
            return new rhino_component {
                id = item.Id,
                range = row.Range,
                soft = row.Soft,
                increment = row.Scale.Step,
                origin = row.Scale.Origin,
                whole = row.Scale.Whole.IfNone(0d),
                rest = Constant(row.Resting),
                detents = _detents.Add(row.Scale.Detents, mark => new rhino_detent { at = mark.At, name = styles.Text(mark.Title) }),
                low_refusal = styles.Text(row.Scale.Low),
                high_refusal = styles.Text(row.Scale.High),
                format = styles.Format(row.Format),
                flags = (row.Settable ? rhino_component_flags.none : rhino_component_flags.locked) | (row.Scale.Signed ? rhino_component_flags.mirrored : rhino_component_flags.none),
                curve = row.Scale.Curve.Lowered,
            };
        });
    }

    internal rhino_range Samples(Seq<double> values) => _scalars.Add(values, static value => new rhino_scalar { constant = value });

    internal rhino_range Constant(Option<double> value) => DisplayRows.Indexed(value, held => _scalars.Add(new rhino_scalar { constant = held }));

    internal uint First(Bound bound) => RangeOf(bound).first;

    internal rhino_range RangeOf(Bound bound)
        => rows.Settled(_bounds.TryGetValue(bound.Key, out (uint First, BoundComponents Codec) held)
            ? new rhino_range { first = held.First, count = (uint)held.Codec.Count }
            : BoundComponents.For(bound).Map(codec => {
                rhino_range added = _values.Add(codec.Values.AsSpan());
                _bounds[bound.Key] = (added.first, codec);
                return added;
            }));

    // --- [EMISSION]

    internal rhino_scalar Lowered(Scalar scalar)
        => scalar is Scalar.Constant { Amount: var constant } ? new() { constant = constant }
            : new() { program = DisplayRows.Intern(_programs, new Located<Scalar>(scalar, LocationOf), program => Emit(program.Value, leading: true)) };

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

    private rhino_range Append(Scalar operand, bool leading) {
        Located<Scalar> key = new(operand, LocationOf);
        return _programs.TryGetValue(key, out rhino_range held)
            ? leading && held.first + held.count == _operations.Rows.Length ? held : _operations.Add(_operations.Rows.Slice((int)held.first, (int)held.count))
            : _programs[key] = Emit(operand, leading);
    }

    private rhino_range Emit(Scalar scalar, bool leading) {
        uint start = (uint)_operations.Rows.Length;
        rhino_operation row = scalar switch {
            Scalar.Constant { Amount: var value } => new() { kind = rhino_operation_kind.constant, constant = value },
            Scalar.Read { Of: var bound, Component: var component, Kind: var kind } => new() { kind = kind, component = First(bound) + (uint)component },
            Scalar.Pane pane => _controls.Find((pane.Owner, pane.Control)).Map(box => new rhino_operation {
                kind = rhino_operation_kind.screen, axis = (uint)pane.Axis, constant = box.Left + box.Width * (float)pane.At.X, ordinate = box.Top + box.Height * (float)pane.At.Y,
            }).IfNone(new rhino_operation { kind = rhino_operation_kind.constant, constant = Point3d.Unset.X }),
            Scalar.ViewportPoint point => new() {
                kind = rhino_operation_kind.viewport_point, axis = (uint)point.Axis, constant = (float)(point.Axis is 0 ? point.At.X : point.At.Y),
            },
            Scalar.ViewportPlace place => new() {
                kind = rhino_operation_kind.viewport_place, axis = (uint)place.Axis, constant = (float)place.At.X, ordinate = (float)place.At.Y,
            },
            Scalar.Placed { Of: var part, Axis: var axis } => new() { kind = rhino_operation_kind.placed, component = Index(part), axis = (uint)axis },
            Scalar.Projected { Of: var part, Axis: var axis } => new() { kind = rhino_operation_kind.projected, component = Index(part), axis = (uint)axis },
            Scalar.Proximity { Of: var part, At: var at } => new() {
                second = at.Map(point => Operands(point.X, point.Y, point.Z)).IfNone(0u),
                kind = rhino_operation_kind.proximity, component = Index(part),
            },
            Scalar.PointAt { Of: var part } => new() { kind = rhino_operation_kind.point_at, component = Index(part) },
            Scalar.State { Of: var part, Test: var test } => new() {
                kind = rhino_operation_kind.state, component = Index(part), second = 1u + (uint)test.Lowered,
            },
            Scalar.StateWeight { Of: var part, States: var states } => new() {
                kind = rhino_operation_kind.state_weight, component = Index(part), second = states.Fold(0u, static (mask, state) => mask | (1u << (int)state.Lowered)),
            },
            Scalar.Seen { Of: var part } => new() { kind = rhino_operation_kind.seen, component = Index(part) },
            Scalar.Taken { First: var first, Second: var second } => new() { kind = rhino_operation_kind.taken, component = Index(first), second = Index(second) },
            Scalar.Applied { Operation: var operation, Left: var left, Right: var right } => Binary(operation, left, right),
            Scalar.Uniform { Kind: var kind, Modifiers: var modifiers } => new() {
                kind = kind, component = s_modifiers.Filter(key => modifiers.HasFlag(key.Shortcut)).Fold(0u, static (mask, key) => mask | (uint)key.Mask),
            },
        };
        return new() { first = start, count = 1u + _operations.Add(row) - start };

        rhino_operation Binary(rhino_operation_kind operation, Scalar left, Scalar right) {
            _ = Operands(left, right);
            return new() { kind = operation };
        }

        uint Operands(params ReadOnlySpan<Scalar> operands) {
            start = Append(operands[0], leading).first;
            foreach (Scalar operand in operands[1..]) _ = Append(operand, leading: false);
            return (uint)operands.Length;
        }
    }

    internal uint Index(WidgetPart part)
        => _indices.TryGetValue(part.Identity, out List<(DisplayIdentity.Site Site, uint Index)>? sites)
            ? DisplayIdentity.Site.Resolve(sites, DisplayIdentity.Site.Of(part), LocationOf.Site, static row => row.Site, row => LocationOf.Self == Some(row.Index))
                .Map(static row => row.Index).IfNone(() => rows.Failing(Fault.Of(RhinoReason.Mismatched, part.StableTarget), uint.MaxValue))
            : rows.Failing(Fault.Of(RhinoReason.Missing, typeof(WidgetPart)), uint.MaxValue);
}
