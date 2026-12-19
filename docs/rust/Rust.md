# Rust

Edition 2024 is the baseline for capture and temporary-scope rules. Nightly examples identify their gates against rustc `1.103.0-nightly (f80689d74, 2026-12-19)`. A library's runtime stabilization, const stabilization, language feature gate and compiler flag each govern a different use. [Edition 2024](https://doc.rust-lang.org/edition-guide/rust-2024/index.html) · [December compiler and library source](https://github.com/rust-lang/rust/tree/f80689d74)

## Final encodings and interpreter-selected representations

### Object algebras and representation polymorphism

`motif` describes two disks and their union. The caller chooses an interpreter by supplying `G`, and the implementation of `Geometry` chooses the representation of every intermediate result. The same term can compute a support value, build a spatial index or emit instructions.

```rust
type V = [f64; 2];

trait Geometry {
    type Shape;

    fn disk(&self, r: f64) -> Self::Shape;
    fn translate(&self, delta: V, s: Self::Shape) -> Self::Shape;
    fn union(&self, a: Self::Shape, b: Self::Shape) -> Self::Shape;
}

fn motif<G: Geometry>(g: &G, r: f64, delta: V) -> G::Shape {
    g.union(g.disk(r), g.translate(delta, g.disk(r)))
}
```

The operations form the **signature**, `G::Shape` is its **carrier**, and an implementation supplies an interpretation. The term is a **final encoding** of a single-sorted language. It can evaluate without allocating a syntax tree. Declare new operations in extension traits over a common carrier family. A term requiring clipping adds a clipping bound, and an evaluator that interprets only unions remains usable for the original term. The **expression problem** is whether new operations and new interpreters can be added independently. Adding a required method to the original trait expands every implementation's contract.

### Support functions as abstract interpretation

For fixed direction `d`, `h(S,d) = sup { d · p | p ∈ S }` maps union to maximum and translation to addition of a dot product. The two operations close over a single scalar, so the interpreter can discard geometry at every node. The identities use exact arithmetic. The implementation uses rounded operations on finite inputs and assumes nonnegative radii and finite intermediates.

```rust
struct Support(V);

impl Geometry for Support {
    type Shape = f64;

    fn disk(&self, r: f64) -> f64 {
        r * self.0[0].hypot(self.0[1])
    }

    fn translate(&self, [x, y]: V, s: f64) -> f64 {
        self.0[0].mul_add(x, self.0[1].mul_add(y, s))
    }

    fn union(&self, a: f64, b: f64) -> f64 {
        a.max(b)
    }
}
```

Four axis directions give an axis-aligned bounding box. All directions identify the closed convex hull, so a point in the gap between disjoint disks is indistinguishable from a point in their hull. Addition of an intersection operation requires a richer carrier for exact supports. Taking the minimum of the two supports gives an upper bound on the intersection's support.

### Product algebras and the banana split law

Pair the interpreters operation by operation and send each the corresponding child projection. The **banana split law** equates the resulting fold with the pair of separate folds on a finite tree under the pure algebra laws.

```rust
impl<A: Geometry, B: Geometry> Geometry for (A, B) {
    type Shape = (A::Shape, B::Shape);

    fn disk(&self, r: f64) -> Self::Shape {
        (self.0.disk(r), self.1.disk(r))
    }

    fn translate(&self, d: V, (x, y): Self::Shape) -> Self::Shape {
        (self.0.translate(d, x), self.1.translate(d, y))
    }

    fn union(&self, (a, b): Self::Shape, (c, d): Self::Shape) -> Self::Shape {
        (self.0.union(a, c), self.1.union(b, d))
    }
}

fn extent(r: f64, delta: V, [x, y]: V) -> (f64, f64) {
    let (neg_min, max) = motif(&(Support([-x, -y]), Support([x, y])), r, delta);
    (-neg_min, max)
}
```

A single traversal performs both sets of arithmetic. The same construction can pair instruction emission with a cost estimate. If emission consults cost before choosing a representation, use a **zygomorphism** whose main algebra receives auxiliary child summaries. A product of effectful interpreters interleaves their calls. Separate traversals can therefore observe different log order, failure order and peak allocation.

### Indexed carriers and higher-order abstract syntax

A **generic associated type** (GAT) indexes the carrier by object-language type. `select` requires a Boolean condition and alternatives with the same index. `bind` asks the interpreter to supply the value seen in the body. A GAT can erase its index, so keeping `E<bool>` distinct from `E<f64>` is a property of the interpretation.

```rust
trait Terms {
    type E<T>;

    fn lt(&self, a: Self::E<f64>, b: Self::E<f64>) -> Self::E<bool>;
    fn select<T>(
        &self, p: Self::E<bool>,
        yes: impl FnOnce() -> Self::E<T>,
        no: impl FnOnce() -> Self::E<T>,
    ) -> Self::E<T>;
    fn bind<A, B>(
        &self, value: Self::E<A>,
        body: impl FnOnce(Self::E<A>) -> Self::E<B>,
    ) -> Self::E<B>;
}
```

With `type E<T> = T`, an evaluator calls the selected thunk. With `type E<T> = NodeId<T>`, a compiler can call both thunks to build two blocks and emit a conditional transfer. An incidental host effect in a thunk thus runs at interpretation or construction time, depending on the backend. An operation in the signature lets each interpreter assign its own execution semantics to the effect. Passing a bound variable into a host closure is **higher-order abstract syntax** (HOAS). `FnOnce` limits the number of body invocations. A reusable node ID, a borrowable value or an explicit duplication operation determines whether the program can refer to the variable twice.

[Typed final interpreters](https://okmij.org/ftp/tagless-final/) · [Generic associated types](https://doc.rust-lang.org/reference/items/associated-items.html#associated-types) · [A real associated result family in Serde](https://docs.rs/serde/latest/serde/trait.Serializer.html) · [Tupling laws](https://maartenfokkinga.github.io/utwente/mmf91m.pdf)

## Recursive data and fusion

### Initial algebras and base functors

An **initial encoding** gives a compiler an inspectable term for structural equality, reordering or serialization. Abstract `Layer<R>` over the recursive position. `Box<Tree>` gives each child a boxed owner, `Id` gives children arena identity, and `A` gives the algebra their interpreted results. The variants describe one layer in all three representations.

```rust
enum Layer<R> {
    Disk(f64),
    Translate(V, R),
    Union(R, R),
}

impl<R> Layer<R> {
    fn map<T>(self, mut f: impl FnMut(R) -> T) -> Layer<T> {
        match self {
            Self::Disk(r) => Layer::Disk(r),
            Self::Translate(d, a) => Layer::Translate(d, f(a)),
            Self::Union(a, b) => Layer::Union(f(a), f(b)),
        }
    }
}

struct Tree(Layer<Box<Tree>>);
```

`Tree ≅ Layer<Box<Tree>>` closes the recursive type. The base functor's `map` isolates knowledge of which variant fields are children. Its laws use pure, total transformations. With `FnMut`, visiting the left child first is observable.

### Hylomorphisms and deforestation

An algebra collapses one interpreted layer as `Layer<A> → A`. A coalgebra expands a seed as `S → Layer<S>`. A **hylomorphism** composes them without constructing an intermediate tree. Each activation retains the pending work for its layer.

```rust
fn hylo<S, A>(
    seed: S,
    expand: &impl Fn(S) -> Layer<S>,
    reduce: &impl Fn(Layer<A>) -> A,
) -> A {
    reduce(expand(seed).map(|s| hylo(s, expand, reduce)))
}

fn interpret<G: Geometry>(g: &G, layer: Layer<G::Shape>) -> G::Shape {
    match layer {
        Layer::Disk(r) => g.disk(r),
        Layer::Translate(d, s) => g.translate(d, s),
        Layer::Union(a, b) => g.union(a, b),
    }
}
```

`hylo(tree, &|t: Tree| t.0.map(|p| *p), &|n| interpret(&g, n))` is a catamorphism over an owned tree. A procedural seed can instead subdivide a region until its error estimate meets a tolerance and interpret each leaf immediately. The coalgebra supplies a terminating descent. Native stack depth still follows the longest dependency chain, and two visits to the same seed expand it twice.

| Scheme | Information available at a node | Consequence |
|---|---|---|
| **Catamorphism** | `Layer<A> → A` | Child summaries suffice. Bounding volumes and postorder instruction emission fit. |
| **Paramorphism** | `Layer<(Subtree, A)> → A` | A rewrite can return an original child unchanged. Borrowed trees or shared handles avoid cloning the original beside the result. |
| **Zygomorphism** | An auxiliary `Layer<B> → B` and a main `Layer<(B, A)> → A` | A cost-aware rewrite consumes each child’s estimate and rewrite. The estimate can remain independent. |
| **Histomorphism** | `Layer<Annotated<A>> → A` where each annotation retains its descendants | A recurrence can consult grandchildren. Retained history costs space and does not deduplicate shared subproblems by identity. |
| **Anamorphism / apomorphism** | `S → Layer<S>` or `S → Layer<ReuseOrSeed>` | The latter can splice a complete subtree without descending into it. |
| **Fold fusion** | A homomorphism `h` satisfies `h ∘ a = b ∘ map(h)` | Then `h ∘ fold(a) = fold(b)` on finite trees under the pure laws. A lossy conversion or different overflow behavior can invalidate the equation. |

### Defunctionalization, graph reduction and equality saturation

A deep evaluator can express pending work as continuations. **Defunctionalization** replaces a finite family of continuation closures with data. In a union evaluator, `Visit(Id)` descends, `AfterLeft { right: Id }` starts the right subtree after the left value arrives, and `Join(Value)` retains that left value until combination. A trampoline dispatches frames from a program-owned stack. Recursive ownership can still overflow the native stack during destruction. An arena of `Layer<Id>` removes that second recursion.

**Hash-consing** interns structurally equal nodes under an explicit equality. A topologically ordered DAG with a result slot per node computes each context-independent summary once. A support summary computed with a fixed query direction can use node identity alone. An evaluator that pushes rotations downward can visit the same child with two directions, so it needs context in the key or a carrier that represents the function of direction. A generation detects reuse of a slot within one arena. A brand prevents confusion between arenas.

An **e-graph** represents equivalence classes of expressions. Congruence closure merges parents with the same operator and equivalent children. An `egg::Analysis` can propagate facts that justify rewrites, such as whether a translation is finite. An `Extractor` chooses a representative under a cost function. Floating-point reassociation needs a stated arithmetic model. A tree-size objective charges twice for a shared child and can select a poor DAG.

[Recursion schemes](https://maartenfokkinga.github.io/utwente/mmf91m.pdf) · [Stack-safe Rust frames](https://docs.rs/recursion/latest/recursion/trait.MappableFrame.html) · [e-class analysis](https://docs.rs/egg/latest/egg/trait.Analysis.html) · [Extraction costs](https://docs.rs/egg/latest/egg/trait.CostFunction.html)

## Type-directed dispatch

### Ad hoc polymorphism · projected output · coherence

Rust’s binary operator model is an open relation `(Self, Rhs) ↦ Output`. A local `Affine` can implement `Mul<Point, Output = Point>` and `Mul<Affine, Output = Affine>`. Translation affects points, linear action applies to vectors, and multiplying transformations composes them. The two input types select the implementation. The result follows from that selection. Two implementations differing only in `Output` overlap. A default `Rhs = Self` is a default type argument, independent of default methods and specialization.

A generic method can expose the same relation without assigning an arithmetic meaning. `trait Apply<Input> { type Output; fn apply(&self, x: Input) -> Self::Output; }` admits free composition. The intermediate type is a projection, never a second independently supplied parameter.

```rust
trait Apply<X> {
    type Output;
    fn apply(&self, x: X) -> Self::Output;
}

struct Then<F, G>(F, G);

impl<X, F, G> Apply<X> for Then<F, G>
where
    F: Apply<X>,
    G: Apply<F::Output>,
{
    type Output = <G as Apply<F::Output>>::Output;

    fn apply(&self, x: X) -> Self::Output {
        self.1.apply(self.0.apply(x))
    }
}
```

**Dictionary passing** is the useful mental model. The selected implementations provide the operations. A concrete chain can monomorphize into direct calls. A runtime-configurable chain needs a common carrier, a finite sum of cases, or erasure at a chosen cut. `dyn Apply<X, Output = Y>` fixes both ends. Erasing before composition can erase the evidence needed to choose the next implementation.

### Heterogeneous lists · witness indices · structural recursion

Removing one state from a heterogeneous product can change the type of the remaining product. Encode the product as nested pairs with `()` at the end. A naïve head impl and recursive tail impl overlap whenever the head has the requested type. Make the **proof of position** an additional input. The impl heads are then disjoint, and each successful extraction computes a new remainder type.

```rust
struct Here;
struct There<I>(std::marker::PhantomData<I>);

trait Pluck<T, I>: Sized {
    type Rest;
    fn pluck(self) -> (T, Self::Rest);
}

impl<T, Tail> Pluck<T, Here> for (T, Tail) {
    type Rest = Tail;
    fn pluck(self) -> (T, Tail) { self }
}

impl<T, H, Tail, I> Pluck<T, There<I>> for (H, Tail)
where
    Tail: Pluck<T, I>,
{
    type Rest = (H, Tail::Rest);

    fn pluck(self) -> (T, Self::Rest) {
        let (value, rest) = self.1.pluck();
        (value, (self.0, rest))
    }
}
```

`Pluck::<u16, There<Here>>::pluck((false, (7u16, ())))` has type `(u16, (bool, ()))`. With two occurrences of `u16`, unconstrained position inference is ambiguous. That ambiguity is semantically correct. A named key or an explicit witness is required. This is the basis for **type-directed projection**, **HList sculpting**, and consumption of a heterogeneous capability set. Long products multiply trait obligations and diagnostic size. A runtime schema belongs in a different representation.

### Higher-ranked subtyping · variance of evidence

`fn(&str)` abbreviates `for<'a> fn(&'a str)`. It is a subtype of `fn(&'static str)`, even though both function-pointer types themselves satisfy `'static`. A covariant `Unique<T>` keyed by `TypeId::of::<T>()` can therefore be coerced from one key to another **without running the second constructor**. The uniqueness invariant fails. A field `PhantomData<fn(T) -> T>` makes the parameter invariant without modeling ownership of a `T`. That last choice also affects auto traits and drop checking.

| Form | Dispatch or storage consequence |
|---|---|
| `<D as Decode<F>>::Record` | Fully qualified associated projection. Disambiguates the implementation before selecting its member. |
| `for<'a> Fn(&'a T) -> &'a U` | A single callable must preserve the borrow relation at every caller-selected lifetime. A single outer `'a` is a weaker promise. |
| `impl Trait` in argument position | Anonymous generic parameter. Two occurrences are independent. A repeated named parameter expresses equality. |
| `&dyn Trait`, `Box<dyn Trait>` | Erasure and ownership are independent. The former needs no box. A supertrait upcast can change vtable metadata. |
| `Receiver<Target = T>` · `arbitrary_self_types` | Nightly method lookup can follow a custom receiver chain even when the wrapper cannot yield an ordinary dereference. Inherent method collisions become API constraints. |
| `T: ?Sized` · `DynMetadata<T>` | Permit a dynamically sized pointee. Pointer metadata depends on the pointee, e.g. a slice length or a trait-object vtable. `ptr_metadata` gates direct metadata APIs. |

[Operator projection](https://doc.rust-lang.org/std/ops/trait.Mul.html) · [Indexed plucking in Frunk](https://docs.rs/frunk/latest/frunk/hlist/trait.Plucker.html) · [TypeId variance](https://doc.rust-lang.org/std/any/struct.TypeId.html#danger-of-improper-variance) · [Arbitrary receivers](https://doc.rust-lang.org/nightly/unstable-book/language-features/arbitrary-self-types.html) · [Metadata](https://doc.rust-lang.org/nightly/std/ptr/trait.Pointee.html)

## Lending type families and continuation erasure

A front-coded dictionary stores `(keep_bytes, suffix)` records. Decoding `(0, "car"), (3, "t"), (2, "t")` produces `car`, `cart`, `cat` in one reusable buffer. An ordinary `Iterator<Item = &str>` could expose storage borrowed from outside the iterator. Here the next record overwrites a buffer owned by the cursor, so the return must depend on the borrow of the current call. A GAT expresses that dependency while permitting other implementations to return mapped slices, guards, or owned rows.

```rust
use std::ops::ControlFlow;

pub trait Rows {
    type Error;
    type Row<'a>: AsRef<str>
    where
        Self: 'a;

    fn next(&mut self) -> Result<Option<Self::Row<'_>>, Self::Error>;
}

pub struct FrontCoded<'src> {
    pub edits: std::slice::Iter<'src, (usize, &'src str)>,
    pub prefix: String,
}

#[derive(Debug)]
pub struct InvalidPrefix(pub usize);

impl Rows for FrontCoded<'_> {
    type Error = InvalidPrefix;
    type Row<'a> = &'a str where Self: 'a;

    fn next(&mut self) -> Result<Option<Self::Row<'_>>, Self::Error> {
        let Self { edits, prefix } = self;
        edits
            .next()
            .map(move |&(keep, suffix)| {
                prefix.get(..keep).ok_or(InvalidPrefix(keep))?;
                prefix.truncate(keep);
                prefix.push_str(suffix);
                Ok(prefix.as_str())
            })
            .transpose()
    }
}

pub trait VisitRows<B, E> {
    fn next_with(
        &mut self,
        visit: &mut dyn for<'a> FnMut(&'a str) -> ControlFlow<B>,
    ) -> Result<Option<ControlFlow<B>>, E>;
}

pub struct ByVisitor<T>(pub T);

impl<T: Rows, B> VisitRows<B, T::Error> for ByVisitor<T> {
    fn next_with(
        &mut self,
        visit: &mut dyn for<'a> FnMut(&'a str) -> ControlFlow<B>,
    ) -> Result<Option<ControlFlow<B>>, T::Error> {
        self.0.next().map(|row| row.map(|row| visit(row.as_ref())))
    }
}
```

A lending row borrowed from `prefix` prevents another `next` until its last use. The input lifetime `'src` describes who owns the compressed records. The GAT index describes which call owns the decoder’s scratch access. On an invalid byte boundary the malformed edit has already been consumed and the prior prefix is unchanged. A format whose subsequent records depend on that malformed edit may require a separate poisoned state or a caller contract ending traversal at the first error.

The trait bound lives on the family under its own well-formedness condition. Moving it to a generic consumer as `for<'a> R::Row<'a>: AsRef<str>` is attractive when a family is unconstrained. Higher-ranked projection bounds can imply `'static` under the default solver on rustc 1.102.0-nightly, including ordinary lenders that borrow local buffers. A family that publishes `Row<'a>: AsRef<str> where Self: 'a` supplies the bound where the projection exists. If the family is already published without that bound, accept a conversion operation or put the scoped view on a separate interface. [GAT well-formedness](https://doc.rust-lang.org/reference/items/associated-items.html#required-where-clauses-on-generic-associated-types), [higher-ranked projection limitation](https://blog.rust-lang.org/2022/10/28/gats-stabilization/).

`dyn Rows` cannot carry the unbound family `Row<'a>` through an ordinary dyn-compatible vtable. `dyn VisitRows<Found, DecodeError>` fixes both answer types outside every row borrow, so each backend can erase the row while its concrete ownership and destruction semantics remain local. The callback can return a previously owned `Found` or copy selected bytes into it. It cannot return borrowed scratch through `B`. The cost is continuation-shaped control and an indirect call where the object is used. The adapter newtype also avoids occupying the implementation space of every type that implements `Rows`. [Dyn compatibility](https://doc.rust-lang.org/reference/items/traits.html#dyn-compatibility), [higher-ranked trait bounds](https://doc.rust-lang.org/reference/trait-bounds.html#higher-ranked-trait-bounds).

## Generativity, variance, and scoped capabilities

A permission to name a position inside a partition must establish both origin and the validity of that position for the partition’s immutable layout. A lifetime parameter by itself gives a scope relation. Combine a fresh higher-ranked binder, invariant use, and private construction to make cross-instance mixing fail even for two invocations on the same allocation.

```rust
mod partition {
    use std::marker::PhantomData;

    type Brand<'id> = PhantomData<fn(&'id ()) -> &'id ()>;

    pub struct Partition<'data, 'id, T> {
        parts: &'data [&'data [T]],
        brand: Brand<'id>,
    }

    pub struct Slot<'id> {
        index: usize,
        brand: Brand<'id>,
    }

    pub fn scope<'data, T, R>(
        parts: &'data [&'data [T]],
        use_parts: impl for<'id> FnOnce(Partition<'data, 'id, T>) -> R,
    ) -> R {
        use_parts(Partition { parts, brand: PhantomData })
    }

    impl<'data, 'id, T> Partition<'data, 'id, T> {
        pub fn resolve(&self, index: usize) -> Option<Slot<'id>> {
            self.parts
                .get(index)
                .map(|_| Slot { index, brand: PhantomData })
        }

        pub fn take(&self, slot: Slot<'id>) -> &'data [T] {
            self.parts[slot.index]
        }
    }
}
```

The function-pointer marker puts `'id` in contravariant input and covariant output positions. Invariance prevents coercion to a common shorter brand. The callback quantifies inside its bound, while `R` and the data lifetime already exist outside it. Returning the slice is legal because its lifetime is attached to the external allocation. Returning `Slot<'id>` through `R` or handing an outer slot to an inner scope would require exporting or equating a fresh placeholder. Using a shared-borrow marker alone would make the parameter covariant. [Subtyping and variance](https://doc.rust-lang.org/reference/subtyping.html), [GhostCell’s generative token](https://docs.rs/ghost-cell/latest/ghost_cell/ghost_cell/struct.GhostToken.html#method.new).

`Slot` is affine. `take` consumes a slot. A caller may discard it or resolve the same position again. A mutable partition needs a policy for index reuse, which the brand cannot encode. One design allows reordering only with an exclusive borrow that a view retains. Another keeps a stable index space and attaches a runtime generation to each reusable slot. An async continuation can retain its brand through a borrowed future within the scope, but a detached future cannot escape as `R` if its type depends on that brand.

## Consumer composition and algebraic algorithms

### Transducers · contravariance · internal iteration

A reducing function has shape `(S, B) → ControlFlow<E, S>`. A projection `A → Option<B>` can pull that consumer back to one over `A`. The input type moves **contravariantly**. The state and early-exit algebra remain untouched. The same transform works for a parser callback, an ordered tree walk or a pull iterator’s `try_fold`.

```rust
use std::ops::ControlFlow::{self, Break, Continue};

fn select<A, B, S, E>(
    mut project: impl FnMut(A) -> Option<B>,
    mut step: impl FnMut(S, B) -> ControlFlow<E, S>,
) -> impl FnMut(S, A) -> ControlFlow<E, S> {
    move |state, a| match project(a) {
        Some(b) => step(state, b),
        None => Continue(state),
    }
}

fn crossing(
    readings: &mut impl Iterator<Item = Option<u64>>,
    budget: u128,
) -> ControlFlow<u128, u128> {
    readings.try_fold(
        0u128,
        select(std::convert::identity, |sum: u128, delta: u64| {
            match sum + u128::from(delta) {
                next if next > budget => Break(next),
                next => Continue(next),
            }
        }),
    )
}
```

The stop value carries the total including the crossing sample. The source remains at the next item. The accumulator assumes representable totals. A transform that buffers a final incomplete group requires a **completion operation** in addition to `step`. An effectful transform needs an explicit rule for cancellation and partial output. A product of two consumers requires an answer to a further question. Does one break stop both, or freeze one and continue the other?

**Internal iteration** hands control of traversal to the producer. The consumer specifies a step. **External iteration** hands the caller a resumable cursor. Overriding `Iterator::try_fold` can bypass the cost of per-item adapter dispatch while preserving short-circuiting, but implementing that generic method directly still requires naming the gated `Try` bound. The caller can use it on stable Rust.

### Semiring polymorphism · path algebra

In a directed acyclic graph, the recurrence `value[v] = ⨁ (value[u] ⊗ weight[u,v])` over incoming edges separates **alternative** from **extension**. A different semiring changes what the same traversal computes. The additive identity encodes an unreachable vertex. The multiplicative identity initializes the source’s empty path.

| Interpretation | Alternative ⊕ | Extension ⊗ | Zero / one |
|---|---|---|---|
| Boolean reachability | OR | AND | false / true |
| Path multiplicity | addition | multiplication | 0 / 1 |
| Tropical shortest distance | minimum | addition | +∞ / 0 |
| Max-plus critical path | maximum | addition | −∞ / 0 |
| Viterbi log score | maximum | addition of log weights | −∞ / 0 |
| Total log mass | log-sum-exp | addition of log weights | −∞ / 0 |

For min-plus over bounded integers, `Option<Cost>` can distinguish infinity from the greatest finite cost. Its derived order puts `None` **first**, so a derived `min` picks the wrong answer. Define addition of alternatives explicitly. Decide separately what overflowing a finite extension means. Counting preserves parallel edge multiplicity. Reachability is idempotent and can collapse parallel edges. Cyclic graphs need another evaluation strategy, and unrestricted path counting may diverge. The algebra changes which graph transformations are legal.

### Parallel folds · partition law · numerical reproducibility

A sequential fold can be parallelized by summarizing partitions when `summary(xs ++ ys) = merge(summary(xs), summary(ys))` and the empty summary is an identity. **Associativity** permits regrouping. **Commutativity** additionally permits permutation. **Idempotence** permits duplicate contributions. A right-biased latest-update map is associative under a fixed order and loses meaning under arbitrary reordering.

Rayon’s `Producer` divides input, `Consumer` divides the reducing work, `Folder` accumulates within a partition, and `Reducer` joins partition results. `map_init` creates state as work splits. Its cardinality is unrelated to any promise of one scratch buffer per worker. `IndexedParallelIterator` carries exact partition positions. A filtering step loses that guarantee. Exact compaction can instead count by block, prefix-scan block counts, then write each block into a disjoint range.

For reproducible floating-point reductions, a fixed partition tree fixes one rounding schedule. A mathematically associative merge can still round differently when the partitioning changes. Compensated local sums reduce error, but merging those states requires a defined algorithm. A deterministic sum across arbitrary partitions needs stronger arithmetic, such as an exact accumulator for the supported input range and a single final rounding.

[Iterator folding](https://doc.rust-lang.org/std/iter/trait.Iterator.html#method.try_fold) · [Semiring parsing](https://aclanthology.org/J99-4004/) · [Rayon plumbing](https://docs.rs/rayon/latest/rayon/iter/plumbing/index.html) · [Parallel scans](https://www.cs.cmu.edu/~guyb/papers/Ble93.pdf)

## Canonical event streams

### Ordered merge · join-semilattice · run-length encoding

An occlusion profile is a piecewise-constant map over half-open intervals. Its value at a coordinate is the maximum visible rank, or `None` for empty space. Store only **change points**. An order on `(priority, source_id)` makes ties deterministic. The caller supplies the rank type. A second rendering policy can supply a different order without changing the sweep.

```rust
use itertools::{EitherOrBoth, Itertools};
use std::ops::Range;

pub struct Profile<R>(Vec<(i64, Option<R>)>);

impl<R: Copy + Ord> Profile<R> {
    pub fn span(range: Range<i64>, rank: R) -> Self {
        Self((!range.is_empty())
            .then(|| vec![(range.start, Some(rank)), (range.end, None)])
            .unwrap_or_default())
    }

    pub fn overlay(self, other: Self) -> Self {
        use EitherOrBoth::{Both, Left, Right};

        Self(self.0.into_iter()
            .merge_join_by(other.0, |a, b| a.0.cmp(&b.0))
            .scan([None; 2], |active, event| {
                let (x, next) = match event {
                    Left((x, a)) => (x, [a, active[1]]),
                    Right((x, b)) => (x, [active[0], b]),
                    Both((x, a), (_, b)) => (x, [a, b]),
                };
                *active = next;
                Some((x, next[0].max(next[1])))
            })
            .dedup_by_key(|&(_, rank)| rank)
            .collect())
    }

    pub fn visible<'p>(
        &'p self, viewport: &Range<i64>,
    ) -> impl Iterator<Item = (Range<i64>, R)> + use<'p, R> {
        let Range { start, end } = *viewport;
        let first = self.0.partition_point(|e| e.0 <= start).saturating_sub(1);
        let last = self.0.partition_point(|e| e.0 < end);
        self.0[first.min(last)..last.saturating_add(1).min(self.0.len())]
            .array_windows()
            .filter_map(move |[(x, rank), (y, _)]| {
                let clip = start.max(*x)..end.min(*y);
                (!clip.is_empty()).then_some((clip, (*rank)?))
            })
    }
}
```

`EitherOrBoth` distinguishes an absent event from a present event whose payload is `None`. At a shared coordinate, `Both` updates both operands **before** exposing their maximum. Deduplication retains the first knot of each constant run. The scanner owns exactly two active values. No active set is needed because each operand was already summarized.

For `A = 0..8`, `B = 2..6` and `C = 6..10` with `A < B < C`, the canonical knots are `0:A, 2:B, 6:C, 10:None`. B’s end and C’s start coincide. Exposing the left event first could invent a spurious reappearance of A. The endpoint at 8 disappears. A query for `4..9` returns `4..6:B` and `6..9:C`. The predecessor knot establishes coverage at the left edge. `use<'p, R>` frees the temporary viewport immediately.

**Reassociation.** A merge costs `O(m + n)` in input knots. Left-folding singleton profiles can be quadratic. Balanced merging takes at most `O(n log n)` for `n` initial spans because a level cannot create more knots than it consumes. Pointwise maximum is associative, commutative and idempotent. A left-biased tie rule could keep associativity while losing commutativity. Worker-local source numbers would change the order itself.

**Information loss.** The winner is a sufficient statistic for subsequent maximum overlays. Arbitrary layer deletion would require the suppressed runners-up. Partial transparency needs a richer composition law. For a single flat batch with deletions, a sorted endpoint sweep with an active multiset can be the better representation.

[Itertools 0.16 · merge join](https://docs.rs/itertools/0.16.0/itertools/trait.Itertools.html#method.merge_join_by) · [Consecutive deduplication](https://docs.rs/itertools/0.16.0/itertools/trait.Itertools.html#method.dedup_by_key) · [Slice partitioning](https://doc.rust-lang.org/std/primitive.slice.html#method.partition_point) · [Precise capturing](https://doc.rust-lang.org/reference/types/impl-trait.html#precise-capturing)

## Residual composition and resumable cursors

A source can produce a value, fail decoding, or encounter a legitimate visitor stop. A single `Result<bool, E>` pushes stop payload, processed count, and position into side state. `ControlFlow<Stop, Position>` makes the stop part of the traversal result. `Result<ControlFlow<Stop, Position>, E>` retains two independent outcomes when I/O or decoding can also fail. The boundary that owns error context decides which order of carriers it needs.

An ordered cursor can encode whether the failing item has been consumed. `try_fold` takes `&mut self` and an accumulator transformer. A break after receiving an item has consumed that item, while the retained iterator can still supply its successors. Returning a record with the break is deliberate when subsequent processing must reconsider that record. An ordinary `collect::<Result<Vec<_>, _>>()` consumes its iterator argument by value, but a caller can lend `&mut I` to retain the underlying cursor. `flatten` on results discards errors via the `IntoIterator` interpretation of `Result`. `transpose` preserves the distinction between failure and absence. [Iterator short-circuit contract](https://doc.rust-lang.org/std/iter/trait.Iterator.html#method.try_fold), [Result transposition](https://doc.rust-lang.org/std/result/enum.Result.html#method.transpose).

`Try::branch` separates continuation output from the carrier’s colored residual. `Result<T, E>` exposes a residual formed as `Result<!, E>`, while `ControlFlow<B, C>` uses `ControlFlow<B, !>`. The never type `!` occupies the success position. `Infallible` is its alias in this library line. Distinct residual constructors keep two unrelated early-exit protocols from implicitly converting just because their payloads have the same type. `FromResidual` is the conversion authority at the enclosing boundary. Stable `?` uses these mechanisms for established carriers, while `try_trait_v2` gates direct use of the generalized protocol. [Try](https://doc.rust-lang.org/std/ops/trait.Try.html), [FromResidual](https://doc.rust-lang.org/std/ops/trait.FromResidual.html).

### Two short-circuit protocols in one traversal

Take an iterator of decimal byte pairs. A malformed coordinate is an error. A pair meeting a threshold is a successful stopping witness. Only the prefix through the first witness may be inspected. The implementation uses a typed `try` expression to confine parse residuals to a smaller scope than traversal residuals.

```rust
#![feature(try_blocks_heterogeneous)]

use std::num::ParseIntError;
use std::ops::ControlFlow::{self, Break, Continue};

pub fn first_crossing<'a>(
    rows: &mut impl Iterator<Item = (&'a str, &'a str)>,
    limit: i64,
) -> Result<ControlFlow<(i64, i64), usize>, ParseIntError> {
    match rows.try_fold(0usize, |count, (a, b)| {
        match try bikeshed Result<(i64, i64), ParseIntError> {
            (a.parse()?, b.parse()?)
        } {
            Ok(pair) if pair.0 < limit && limit <= pair.1 => Break(Ok(pair)),
            Ok(_) => Continue(count + 1),
            Err(e) => Break(Err(e)),
        }
    }) {
        Break(result) => result.map(Break),
        Continue(count) => Ok(Continue(count)),
    }
}
```

Inside the fold the carrier is `ControlFlow<Result<Hit, Error>, Count>`. The final match distributes it into `Result<ControlFlow<Hit, Count>, Error>`. The order is deliberate. Both outcomes that must stop iteration inhabit `Break`. Neither an eagerly collected input nor `?` aimed at the outer function would express that evaluation schedule. `bikeshed` is the actual provisional spelling in these snapshots. [Heterogeneous try blocks](https://github.com/rust-lang/rust/issues/149488).

## Opaque types, return bounds and async lending

Return-position `impl Trait` gives identity to the selected hidden type. That identity is scoped to its declaration and generic substitution. A return-position opaque type in a trait, RPITIT, gives each implementation an anonymous associated return type. Callers can use the trait’s published bounds. They cannot write a stable projection naming that anonymous type to demand an additional bound. A GAT gives that projection a name. If its implementation contains an unnameable closure or native async state machine, a hand-written equivalent or erasure can provide a stable concrete associated type. The `impl_trait_in_assoc_type` experiment supplies an opaque type directly. [Opaque types and RPITIT](https://doc.rust-lang.org/reference/types/impl-trait.html), [opaque associated type tracking](https://github.com/rust-lang/rust/issues/63063).

| Interface | Consequence |
|---|---|
| `fn run(&self) -> impl Iterator<Item = Item>` | Consumers rely on declared capabilities. An implementation can pick an adapter without exposing its path |
| `type Iter<'a>: Iterator where Self: 'a` | Generic consumers can project `T::Iter<'a>` and constrain the family where an operation needs it |
| `type Iter<'a> = impl Iterator<Item = Item> where Self: 'a` | Gated associated opaque definition. The trait names the family and the impl hides its concrete return |
| `type Saved = impl Trait` with `#[define_opaque(Saved)]` | Gated reusable opaque alias. Defining items agree on one hidden type, distinct from independent RPITs |
| `impl Trait + use<'store, T>` | Permit capture only of named parameters. Type and const generics in scope must appear, so name an APIT parameter if necessary |
| `impl Trait + 'store` | Require the hidden type to outlive `'store`. Edition 2024 capture can still include unrelated lifetime parameters |
| `Pin<Box<dyn Future<Output = R> + Send + 'a>>` | Stable erased lifetime-dependent future, with boxing and virtual polling as part of the representation |

A borrowed callback that suspends has a family of call futures. With `impl for<'a> AsyncFnMut(&'a mut [u8])`, the returned future can borrow both the argument and the callable, and the next exclusive call must wait until the earlier future releases its borrow. With `impl for<'a> FnMut(&'a mut [u8]) -> F`, `F` is chosen outside the binder. It cannot express a different future type as a function of each argument borrow. A closure returning an async block can clone a handle into an independent owned future, while an async closure can lend its captured state. `move` describes how captures enter the closure. The capture’s use determines whether an ordinary closure implements `Fn`, `FnMut`, or only `FnOnce`. Its owned references can still borrow external storage. [Async closures and call families](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/), [closure types and async lending](https://doc.rust-lang.org/reference/types/closure.html).

A generic local backend can use a non-`Send` future even when the receiver itself is `Send`. The worker boundary needs a guarantee about the particular method’s hidden future. Return type notation on both snapshots binds precisely that operation without adding a `Send` guarantee to every implementation of the trait.

```rust
#![feature(return_type_notation)]

pub trait PageSource {
    type Error;

    async fn read(&self, offset: u64) -> Result<Vec<u8>, Self::Error>;
}

pub fn handoff<S>(
    source: S,
    offset: u64,
) -> impl Future<Output = Result<Vec<u8>, S::Error>> + Send + 'static
where
    S: PageSource + Send + 'static,
    S::read(..): Send,
{
    async move { source.read(offset).await }
}
```

A runtime asking for `Future::Output: Send + 'static` additionally needs a corresponding bound on `S::Error`. The future and eventual output can have different auto traits. An async block owning a `Send` receiver can still contain the `!Send` future returned by a method. Conversely when an implementation copies a key or clones an independent handle synchronously before building the future, the future can omit the receiver borrow altogether. That is a structural reason to publish `fn read(..) -> impl Future + Send` as the stable variant of the contract. A trait that publishes the stronger return contract globally rejects local-only implementations. [Return type notation](https://github.com/rust-lang/rust/issues/109417), [Tokio spawn requirements](https://docs.rs/tokio/latest/tokio/task/fn.spawn.html).

## Suspension, drop elaboration, and cancellation

A native future’s initial state holds its captures before first poll. Across an await, its suspended state retains the active child future and locals required after resumption or for destruction. An immutable by-reference capture can require `Sync` of the pointee before the async body runs. Dropping a handle inside the body cannot change what the initial state already stores. Put the transfer into a synchronous outer operation if the future must start with a smaller capture set.

A `!Send` guard used only in a nested block can end before the suspended state is formed. A guard bound in a match scrutinee or by an if/match temporary may survive a larger region than the last read. Borrow liveness and destructor scope are different analyses. A method call that takes `&self` can borrow the guard for a few instructions while the guard itself still needs destruction after await. Express the synchronization boundary by owning the borrowed answer in a separate block, then pass that answer into the suspendable stage. Edition 2024 narrows certain `if let` and block tail temporary scopes. An equivalent rewrite to `match` can intentionally restore the longer scrutinee lifetime. [Edition 2024 temporary scopes](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html), [if-let scope](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html), [destructors](https://doc.rust-lang.org/reference/destructors.html).

MIR records moves and conditional initialization of projected places. Drop elaboration inserts the paths needed to destroy only the fields initialized on that execution, including cleanup along unwind edges. A user-defined `Drop` can inspect the whole value, so moving an individual field out of such a type is restricted even when it would work for a non-`Drop` struct. A transaction value can use `Option<T>::take` to hand out a resource before guard destruction because the parent remains fully initialized in an explicit empty phase. An unwind handler must tolerate any partial progress published before the guard runs. A guard destructor cannot implement a requirement that safe clients finish a transaction, since safe code can forget it. [MIR drop elaboration](https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html), [drop check](https://doc.rust-lang.org/nomicon/dropck.html), [forget](https://doc.rust-lang.org/std/mem/fn.forget.html).

Pinning protects an address-sensitive pointee. Structural pin projection gives some fields the same contract as their pinned parent and leaves other fields movable, so deciding which fields project as pinned is part of the type's interface. `Pin<Box<F>>` owns a pinned allocation. Choosing `F = dyn Future<Output = T>` adds type erasure. `Pin<&mut F>` can instead project a pinned value with scoped storage. Moving either pointer need not move the pointee. Suspending with a borrow of an earlier field makes the pointee's movement relevant. [Pin and structural projection](https://doc.rust-lang.org/std/pin/#projections-and-structural-pinning).

The cancellation protocol follows ownership at the suspension point. A queue send future can own an unsent message and drop it when another branch wins a race. Await capacity separately, with the message held outside the future, when a losing branch must retain it. After the permit is obtained, transfer the message once and make the next milestone explicit. Reserving capacity can still lose its queue position when cancelled. An enqueue acknowledgement cannot establish that a worker processed the value. The same resource identity matters for middleware that polls one service instance ready and then calls a clone. Readiness can reserve capacity on the first value. Move that exact ready instance into the future, or call it before wrapping its returned future. [Tokio send and reserve](https://docs.rs/tokio/latest/tokio/sync/mpsc/struct.Sender.html), [Tower readiness and cloning](https://docs.rs/tower-service/latest/tower_service/trait.Service.html#be-careful-when-cloning-inner-services).

## Coherence, normalization and solver universes

In a public trait, generic parameters choose which implementation may apply, while associated types describe what follows once the implementation is selected. A type-directed plugin trait `Decode<Format>` permits a decoder to implement several formats. Its `Record` and `Error` projections can then follow each pairing. `Decode<Format, Record = T>` is the equality connecting a decoder to a transformation over `T`. A bound such as `Decode<Format, Record: Display>` instead asks whether the linked type satisfies a capability. [Associated types and bounds](https://doc.rust-lang.org/reference/items/associated-items.html#associated-types).

The parameter environment supplies clauses while a generic body is checked. A projection may remain rigid even if a particular downstream monomorphization could select a known implementation. Canonicalization separates inference variables from their local context. Solving under `for<'a>` introduces a placeholder in a new universe, so an outer unknown may not acquire a dependence on the placeholder. This is the compiler-side analogue of a scoped brand returning `R` selected outside the binder. Implied outlives bounds enter via well-formed reference types. Higher-ranked assumptions and generic associated projections remain significant solver work, and `-Znext-solver=globally` changes the experimental solver configuration rather than the public spelling of the API. [Canonicalization](https://rustc-dev-guide.rust-lang.org/traits/canonicalization.html), [goals and clauses](https://rustc-dev-guide.rust-lang.org/traits/goals-and-clauses.html).

The orphan rule is sensitive to order. A foreign trait with a local marker in a later argument can still reject an impl whose preceding self type is an uncovered parameter. A local extension trait can place a blanket implementation over every iterator, but the same crate or a downstream crate cannot then attach a conflicting implementation to an exceptional covered iterator. A named adapter spends one local type and preserves that implementation space. An explicit negative impl reserves an exclusion as a compatibility commitment. A missing impl open to downstream addition establishes no general negative bound. `min_specialization` limits which overlap is supported and cannot be treated as arbitrary runtime predicate dispatch. [Coherence and orphan rules](https://doc.rust-lang.org/reference/items/implementations.html#trait-implementation-coherence), [negative impls](https://github.com/rust-lang/rust/issues/68318), [specialization](https://github.com/rust-lang/rust/issues/31844).

| Diagnostic phase | Material observation |
|---|---|
| `-Zunpretty=expanded` | An expansion exhibits the generated declarations and impl heads. Pretty-printed text does not preserve full hygiene information |
| `-Zdump-mir=<filter>` | Borrow activation, drop paths, and call sites become explicit in the appropriate dump stage |
| `-Zpolonius=next` | Compare loan reasoning on an experimental borrow-checking configuration |
| `-Znext-solver=globally` | Compare obligation solving in bodies as well as coherence. A changed result can come from a nested projection or outlives goal |
| `-Zassumptions-on-binders` | Experimental higher-ranked outlives assumptions. December adds `min_coroutines` and `constraints` modes to the help text and the switch implies the global next solver |
| `-Zprint-mono-items` | Observe the concrete definitions selected for code generation. This cannot establish a throughput improvement |
| `--emit=llvm-ir` | Observe optimization of a concrete instantiation and target. Source-level borrowing and cleanup intent are better read from MIR |

IR stages are observably different for short surface expressions. `values.push(values.len())` reserves a two-phase mutable receiver loan, reads length, then activates the exclusive loan at the call. Rewriting to `Vec::push(&mut values, values.len())` creates an explicit mutable reference before evaluating the second argument and can be rejected. No change to call order is required to explain the difference. [Two-phase borrows](https://rustc-dev-guide.rust-lang.org/borrow-check/two_phase_borrows.html), [compiler overview](https://rustc-dev-guide.rust-lang.org/overview.html).

## Capture, reborrowing and data layout

### Capture modes · call traits · lifetime binders

The **capture path** is a place, possibly truncated to an ancestor. The **capture mode** determines how the environment obtains it. The **call trait** follows from what the body does with the environment. These three decisions are independent enough that a `move` closure can still implement `Fn`, and a closure with no `move` can be `FnOnce` because the body consumes a captured field.

| Spelling | Contract and edge case |
|---|---|
| `move \|x\| state.lookup(x)` | Own the captured place, possibly a reference. Repeated shared use permits `Fn`. A borrowed referent can still bound the environment’s lifetime. |
| `async move \|row\| sink.write(row).await` | Capture into an async closure. A call future may then reborrow the closure. `move \|row\| async move { … }` constructs an ordinary closure whose body transfers values into a separate future. |
| `for<'a> \|s: &'a str\| -> &'a str { s.trim() }` | `closure_lifetime_binder` places the universal binder on the literal. The explicit signature relates each returned borrow to that invocation. |
| `\|\| move(value)` | `move_expr` experiments with explicit capture of an individual value. Selecting an owned capture does not imply that repeated calls can move it out. |
| `x.use` · `use \|x\| …` | `ergonomic_clones` introduces capture behavior governed by `UseCloned`. In particular, cloning a reference-counted owner extends storage lifetime and modifies a counter. |
| `&raw const packed.field` | Construct a raw place pointer without first creating an unaligned reference. Closure precision can still truncate at the packed object. |
| `value.match { … }` · `deref!(pattern)` | `postfix_match` keeps a long producer next to its elimination. `deref_patterns` changes matching through supported smart pointers. The latter affects borrowing and movement. |

**Unique immutable capture** arises when a closure both needs shared access to a binding holding `&mut T` and mutates through it. An ordinary shared borrow of that binding would permit incompatible aliases. A mutable capture would require the binding itself to be mutable. This capture kind has no standalone type spelling. A dereference through a shared reference, a packed aggregate, indexing and an arbitrary `Deref` can change which prefix is captured. `Box` receives special treatment. Disjoint capture also changes when uncaptured siblings are dropped and which fields contribute to `Send`.

### Capability suppression · reborrow coercions

`SyncView<T>` is a useful inversion of the usual synchronization problem. It can be `Sync` for a `!Sync` payload because a shared view then provides no shared access to that payload. Exclusive access still reaches it. `SyncView::from_pin_mut` and `as_pin_mut` preserve the pinning relation. This solves an interface whose mutable worker field unnecessarily makes unrelated shared queries non-`Sync`. It supplies neither concurrent mutation nor permission to move a `!Send` value across threads.

- **Exclusive reborrow.** The nightly `reborrow` experiment introduces `#[derive(Reborrow)]` for eligible aggregates. A shorter exclusive reborrow disables use of the source for the overlapping lifetime. `#[derive(CoerceShared)]` with `#[coerce_shared(Target)]` describes the shared counterpart, whose target must be `Copy`. This is a loan, unlike an independently usable duplicate of an exclusive handle.
- **Size hierarchy.** In the experimental `sized_hierarchy`, `Sized: MetaSized` and `MetaSized: PointeeSized`. The first provides static size, the second a size derivable from pointer metadata, the third permits a pointee with no available size. A pointer operation that merely transports identity needs less evidence than one constructing a value or a slice.
- **Mobility and forgetting.** `move_trait` investigates `T: ?Move`. `forget_trait` explores restrictions on skipping destruction. The December library still labels parts of the latter design unsupported. Sound stable abstractions must tolerate safe forgetting and use the existing pin contract for address-sensitive values.
- **Drop checking.** A live use and a pending destructor impose different outlives requirements. `unsafe impl<#[may_dangle] T> Drop for …` under `dropck_eyepatch` weakens the requirements for an asserted unused parameter. Owned elements with drop glue can restore transitive obligations. Phantom ownership, variance and destructor access must agree.

[Capture modes](https://doc.rust-lang.org/reference/types/closure.html) · [Explicit binders](https://github.com/rust-lang/rust/issues/97362) · [Move expressions](https://github.com/rust-lang/rust/issues/155050) · [UseCloned](https://doc.rust-lang.org/nightly/std/clone/trait.UseCloned.html) · [SyncView](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/sync/sync_view.rs) · [Marker definitions](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/marker.rs) · [Drop checking](https://doc.rust-lang.org/nomicon/phantom-data.html)

## Provenance, validity and initialization

Representation restrictions belong where values cross between raw storage and a typed carrier. Variants of `Option<NonZeroU32>` have a documented niche guarantee, while a wrapper using `MaybeUninit<NonZeroU32>` allows bit patterns that remove the niche. An aggregate can grow or change layout without the wrapped field growing. `repr(transparent)` gives an eligible field’s layout and ABI to its wrapper. `repr(C)` selects representation rules for the marked aggregate while nested fields retain their own representations. A packed field can be unaligned, so indirect access starts with a raw borrow and uses an unaligned read where valid. An ordinary `&packed.field` already needs full reference alignment before any read happens. [Type layout](https://doc.rust-lang.org/reference/type-layout.html), [Option representation](https://doc.rust-lang.org/std/option/#representation), [raw borrow expressions](https://doc.rust-lang.org/reference/expressions/operator-expr.html#raw-borrow-operators).

Allocation provenance, bounds, and initialization stay independent. A node tag encoded in address bits can use `ptr.map_addr` to clear the tag while preserving provenance. Recovering a numerical address from arbitrary bytes establishes no allocation authority. A pointer from one array cannot describe a typed slice spanning two allocations merely because their addresses appear contiguous. A view split from one slice can establish non-overlap through its input borrow and range partition. Those facts justify the resulting reference interface independently of any data layout optimization. [Strict provenance](https://doc.rust-lang.org/std/ptr/index.html#strict-provenance), [slice from raw parts](https://doc.rust-lang.org/std/slice/fn.from_raw_parts.html).

A reusable decoder can fill `Vec::spare_capacity_mut` through `MaybeUninit<T>`, commit a prefix, and expose the initialized items with their normal drop obligations. If initialization fails at index `n`, the owner can publish the initialized prefix of length `n` or discard it. A guard that advances the initialized count only after placement can account for every owned value on unwind. `set_len` alone establishes no initialization. `TrustedLen` supports optimized allocation or filling under an unsafe length contract. The safe `ExactSizeIterator` contract cannot independently justify unsafe writes. [Vec spare capacity](https://doc.rust-lang.org/std/vec/struct.Vec.html#method.spare_capacity_mut), [MaybeUninit](https://doc.rust-lang.org/std/mem/union.MaybeUninit.html), [TrustedLen](https://doc.rust-lang.org/std/iter/trait.TrustedLen.html).

At a loadable boundary, `extern "C"` selects a function ABI. A Rust 2024 `unsafe extern "C"` declaration block warrants the actual function signatures. `#[unsafe(export_name = "...")]` selects a symbol and its global naming obligation, independently of the function ABI. A typed value sent across that boundary still needs a representation, allocation owner, valid bit patterns, and an unwind contract. `extern "C-unwind"` expresses the corresponding unwinding ABI. An opaque handle and separate consuming release function can keep allocator and destructor choices on the originating side. [External blocks](https://doc.rust-lang.org/reference/items/external-blocks.html), [ABI attributes](https://doc.rust-lang.org/reference/abi.html), [unwinding](https://doc.rust-lang.org/nomicon/ffi.html#ffi-and-unwinding).

## Const arguments, associated equality, and staging

A const parameter’s type and the language accepted for its argument are separate feature surfaces. `ConstParamTy` and `min_adt_const_params` admit eligible structural ADTs as parameter types. Passing a concrete `Window` can then choose an implementation or specialize a kernel. Constructing a `Window` that embeds a generic `N` requires generic const arguments, a different capability. The full and minimal const-item experiments use the same staged representation with different rules for what a symbolic term can contain.

```rust
#![feature(min_adt_const_params, gca_min_const_items, gca_adts)]

use std::gca;
use std::marker::ConstParamTy;

#[derive(PartialEq, Eq, ConstParamTy)]
pub struct Window {
    pub width: usize,
    pub overlap: bool,
}

pub struct Batch<const W: Window>;

pub fn rolling<const N: usize>() -> Batch<gca!(Window { width: N, overlap: true })> {
    Batch
}
```

On rustc 1.103.0-nightly this structural parameter requires the fields to be at least as visible as the struct. Hiding one field undermines the derive rather than imposing a runtime restriction. If a public type has to enforce a cross-field invariant, consider projecting an eligible closed enum policy or keeping the structural parameter beside the implementation and using a public constructor around the result. An ADT discriminant known at runtime still has to be matched before selecting a monomorphization. Static policies permit specialization without assigning independently repeated mode values to the hot loop. Generating a policy set still multiplies possible instances. [Structural const parameter tracking](https://github.com/rust-lang/rust/issues/154042), [generic ADT arguments](https://github.com/rust-lang/rust/issues/163420).

`gca!(N + 1)` is outside the expression subset of this experiment. The symbolic form can represent eligible constructors and paths. Const item bodies can compute arbitrary supported const expressions under `gca_const_items`. Treating such a body as an opaque constant lets the compiler defer evaluation, and independently computed constants can fail to unify generically even if they reduce to the same concrete value later. A transparent item defined as `gca!(N)` exposes the symbolic term itself. On the December snapshot, using that transparent generic item as an argument still needs `gca!(WIDTH::<N>)` in the argument position absent a corresponding macroless gate. [Const generics project design](https://blog.rust-lang.org/inside-rust/2026/10/02/generic-const-args-and-you/).

The associated form combines structural staging with dynamic choice. On both snapshots, the following uses `-Znext-solver=globally` and the two declared gates.

```rust
#![feature(gca_min_const_items, gca_const_items)]

use core::gca;

pub trait Tile {
    const WIDTH: usize;

    fn bytes(&self) -> [u8; gca!(Self::WIDTH)];
}

pub fn erase<const WIDTH: usize>(
    tile: &impl Tile<WIDTH = { WIDTH }>,
) -> &dyn Tile<WIDTH = { WIDTH }> {
    tile
}
```

Object construction fixes the width, so an indirect call still has a concrete array return shape. The implementation behavior remains erased. Turning `WIDTH` into a runtime scalar would affect result representation as well as dispatch. Stable Rust can move width to the trait parameter `Tile<const WIDTH: usize>` and write a dyn-compatible `fn bytes(&self) -> [u8; WIDTH]`. That expands the conceptual impl space because a single concrete type can now implement a family of `Tile<WIDTH>` relations. Associated const equality preserves the “width follows the implementation” relationship. `gca_const_items` is incomplete and combines with `gca_min_const_items` on these snapshots. [Associated const equality and full const item experiment](https://github.com/rust-lang/rust/issues/151972), [minimal const item experiment](https://github.com/rust-lang/rust/issues/132980).

| Stage | Mechanism | Boundary |
|---|---|---|
| Eligible structural parameter | `min_adt_const_params`, `ConstParamTy` | Controls the parameter type independently of which generic expressions may construct it |
| Symbolic constructor | `gca_adts` with `gca!(Ctor { field: N })` | Structural matching can reason about the constructor and its symbolic arguments |
| Transparent const item | `gca_min_const_items`, optionally `generic_const_items` for a templated free item | Define the right-hand side with `gca!(...)` and refer to a symbolic value |
| Opaque const item | `gca_const_items`, `gca_min_const_items`, next solver | Full const body evaluation can depend on instantiation and introduce post-monomorphization errors |
| Macroless spelling | `gca_macroless_args` and `gca_macroless_items` | Separate experiments in implicit insertion. They do not add arithmetic to the symbolic grammar |
| Alternate incomplete implementation | `generic_const_exprs` | Uses different machinery and well-formedness obligations for expressions such as `[T; N + 1]` |
| Const-capable trait call | `const_trait_impl` | Conditional constness constrains which implementation a call can use during CTFE, independently of type-level const equality |
| Const propagation | `const_try` | Permission to use `?` in eligible const contexts still requires the referenced operations to support const evaluation |

## Field views, refinement and visibility

A method taking `&self` initially requires a shared borrow of the receiver even if its body reads only one field. Closure disjoint capture can expose field precision to a closure’s environment. A separate view can expose precision at a function boundary. The stable representation is a reference aggregate or an explicit borrowed field parameter. The December `view_types` experiment can express a projected place and type directly.

```rust
#![feature(view_types)]

use std::view::{view_projection, view_type};

pub struct Frame {
    bytes: Vec<u8>,
    pub scratch: String,
}

type Bytes = view_type!(Frame.{ bytes });

pub fn input(frame: &Frame) -> &Bytes {
    &view_projection!(frame.{ bytes })
}
```

Returning the lone projected reference works on rustc `1.103.0-nightly (f80689d74)`. On that snapshot, directly reading `input.bytes.len()` through a reference of type `&Bytes` can fail later in optimized MIR validation. The borrow-checker path is also incomplete. On that snapshot, handing `&view_projection!(frame.{ bytes })` and `&mut frame.scratch` to one call can reach an internal compiler error in the place-conflict check for a view and a field. The existence of two syntactically disjoint projections therefore does not establish support for split borrows. November exposes `view_type!` behind `view_type_macro` with `view_types`. December uses `view_types` for both public projection wrappers. [November field-view source](https://github.com/rust-lang/rust/blob/3ef0c22cdb86ac42dc6b8f0f1ec36857daa6f2a1/library/core/src/view.rs), [December field-view source](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/view.rs), [tracking issue](https://github.com/rust-lang/rust/issues/155938).

A restricted pattern type is a validity and type-system experiment. `type Register = std::pat::pattern_type!(u8 is 0..=31);` describes a narrower scalar type. In the December snapshot, `accepted @ 0..=31` in a normal match over `u8` still binds `accepted` as `u8`. Passing it directly to a function expecting `Register` fails. The range pattern governs control flow without installing automatic refinement on the binding. November uses the `pattern_type_macro` wrapper gate in addition to `pattern_types`. December exposes the wrapper under `pattern_types` itself. [December pattern-type implementation](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/pat.rs), [pattern types tracking](https://github.com/rust-lang/rust/issues/123646).

| Form | Structural use |
|---|---|
| `pub mut(self) field: T` | `mut_restriction` publishes readable fields with restricted direct mutation. Interior mutability exposed by `T` is a separate capability |
| `pub impl(crate) trait T` | `impl_restriction` publishes a bound while reserving implementation authority. It does not grant specialization |
| `Stage { output: transform(input), ..stage }` | `type_changing_struct_update` can move fields with unchanged types across a type-changing transition. Fields whose types differ must be supplied |
| `Setting { required, .. }` | `default_field_values` fills omitted fields from declared const defaults independently of a `Default` trait implementation |
| `derive(...)` rule in `macro_rules!` | `macro_derive` experiments with declarative derive rules. This is separate from an attribute rule transforming its input item |
| `reuse` | `fn_delegation` expresses forwarded behavior. A receiver adaptation must preserve the actual delegate’s readiness, lifetimes, and return contract |
| `#[track_caller]` | Forward the caller location for relevant diagnostics. Coercing a track-caller function to a function pointer loses direct caller propagation |
| `#[diagnostic::on_unimplemented]` | Attach an explanation to trait obligation failure without adding a type-level requirement |
| `#[define_opaque(...)]` | Mark the defining uses of a gated opaque alias. A different opaque declaration has a separate identity even if its hidden type matches |

[Declarative macro matching](https://doc.rust-lang.org/reference/macros-by-example.html), [declarative attributes](https://github.com/rust-lang/rust/issues/143547), [restricted mutation and implementations](https://github.com/rust-lang/rust/issues/105077), [type-changing update](https://github.com/rust-lang/rust/issues/86555).

## Attribute grammars and reflection

### Declarative attributes · expansion sites

The first matcher of a nightly `attr` rule parses the attribute arguments. The second parses the annotated declaration. Its expansion **replaces** the declaration. A `derive()` rule emits additional items alongside the input. Only the former can directly rewrite a field’s visibility or replace its type.

```rust
#![feature(macro_attr)]

macro_rules! specialize {
    attr($($name:ident = $n:literal),+ $(,)?)
    ($vis:vis fn $kernel:ident<const $lanes:ident: usize>($x:ident: $ty:ty)
        -> $out:ty $body:block) => {
        $vis fn $kernel<const $lanes: usize>($x: $ty) -> $out $body
        $(
            $vis fn $name($x: $ty) -> $out {
                $kernel::<$n>($x)
            }
        )+
    };
}

#[specialize(narrow = 4, wide = 16)]
pub fn full_blocks<const N: usize>(len: usize) -> usize {
    len / N
}
```

This grammar covers one const parameter and a non-dependent wrapper signature. A type mentioning `N` in `$ty` or `$out` would be re-emitted outside its binder. Capturing the kernel and parameter names preserves their syntax context. The structural gain here is a set of **independently named items** from a single declaration. The literal matcher alone cannot prove nonzero widths. Specialization does not guarantee inlining or vectorization.

| Mechanism | Expansion boundary |
|---|---|
| `$e:expr` · `$p:pat_param` | Fragment parsing follows the macro definition’s edition. A forwarded expression is opaque to literal rematching. `tt`, `ident` and `lifetime` have special forwarding rules. |
| `$crate` · mixed-site hygiene | Resolve helpers in the defining crate independently of downstream naming. Visibility still applies. |
| `macro_metavar_expr` · `${count($x)}` · `${index()}` | Compute repetition metadata during expansion. Depth determines which sequence is counted or indexed. |
| `macro_metavar_expr_concat` · `${concat(get_, $field)}` | Synthesize an identifier in the expansion. The resulting item is subject to ordinary namespace and coherence rules. |
| `macro_derive` · `derive() (struct $n:ident $fields:tt)` | The rule covers a specific declaration grammar. Generics, where clauses and tuple forms need additional patterns or a richer parser. |
| `#[proc_macro_attribute]` · `#[proc_macro_derive(Name, attributes(...))]` | Procedural macros can parse rich syntax. Trait selection and type inference occur later. Derive helper attributes supply inert metadata to the derive. |
| `#[diagnostic::do_not_recommend]` | Exclude a misleading impl suggestion from diagnostics while retaining the implementation for selection. Useful on blanket forwarding impls that obscure the root obligation. |

### Compile-time reflection · type and member identity

On `nightly-2026-12-19`, `TypeId::info` returns the non-exhaustive `TypeKind`. Reflection queries such as `field` and `get_impl_fn_ty` are compile-time operations. Resolve an inherent function item and coerce it to a **typed function pointer** during constant evaluation.

```rust
#![feature(type_info)]

use std::any::TypeId;

struct Codec;

impl Codec {
    fn width(word: u32) -> u32 {
        u32::BITS - word.leading_zeros()
    }
}

const WIDTH: Option<fn(u32) -> u32> = match TypeId::of::<Codec>().get_impl_fn_ty("width") {
    Some(item) => item.fn_def_to_fn_ptr::<fn(u32) -> u32>(),
    None => None,
};
```

Direct `Codec::width` resolves at the use site. A metadata-driven registry can use reflection, accepting that a renamed member becomes absence. This lookup covers supported non-generic inherent items. An incompatible pointer signature also yields `None`. Function-item identity, function-pointer type and executable address are three distinct things.

- **Schema and layout.** `variants()`, `variant(i)`, `fields(i)` and `field(i, j)` traverse metadata. `FieldId::offset` describes a concrete layout. Serialization order, ABI stability and initialization of bytes do not follow from it.
- **Reflected attributes.** `#![register_tool(schema(reflect))]` with `register_tool` and `type_info` opts a tool namespace into `reflected_attrs()`. Raw documentation is available through `docs()`. An attribute string still needs interpretation.
- **Trait evidence.** `const { TypeId::of::<T>().trait_info_of::<dyn Trait>() }` requests implementation metadata for a sized source and a supported object type. Vtable metadata supplies neither valid data nor a borrow. Experimental `core::mem::type_info::of` can produce identities without the ordinary `'static` precondition. Feeding those identities into a registry whose soundness depends on that precondition is invalid.

[Attribute grammar · RFC 3697](https://rust-lang.github.io/rfcs/3697-declarative-attribute-macros.html) · [Derive grammar · RFC 3698](https://rust-lang.github.io/rfcs/3698-declarative-derive-macros.html) · [Matcher hygiene](https://doc.rust-lang.org/reference/macros-by-example.html) · [Concatenation](https://doc.rust-lang.org/nightly/unstable-book/language-features/macro-metavar-expr-concat.html) · [Reflection implementation](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/mem/type_info.rs) · [Trait metadata](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/any.rs#L773-L824)

## Kernel selection and lowering

### Shape-preserving APIs · explicit numeric policy

| Operation | Information retained |
|---|---|
| `xs.as_chunks::<N>()` · `array_windows::<N>()` | Disjoint arrays and remainder versus overlapping borrowed arrays. Both preserve the width at the type level. `N = 0` panics. |
| `slice.get_disjoint_mut([i, j, k])` | Establish bounds and non-overlap together and carry the result as an array of exclusive references. Its pairwise overlap cost matters for large batches. |
| `slice.select_nth_unstable_by` · `partition_point` | Selection partitions an unsorted slice without sorting either side. Binary partition search needs an already partitioned predicate. Equal keys require a tie policy if identity matters. |
| `Vec::extract_if(range, pred)` | Returns removed elements lazily. Dropping the iterator early retains unvisited elements. Its predicate can mutate items even when it keeps them. |
| `NonNull::try_cast_aligned::<U>` · `cast_slice(n)` | The first establishes alignment only. The second attaches a length in elements. Neither proves initialization, allocation extent or aliasing rights. Source stability is 1.101 for these operations. |
| `Alignment::new(n)` · `Alignment::of_val(x)` | Carry a nonzero power of two. The latter handles dynamically sized values. December’s library source marks the core API for its current release line. |
| `checked_cast::<D>` · `strict_cast::<D>` | `integer_casts` selects failure by `Option` or a guaranteed panic when the value cannot be represented. `wrapping_cast` and `saturating_cast` deliberately change out-of-range values. |
| `widen::<D>` · `checked_truncate::<D>` | `integer_widen_truncate` encodes the permitted width relation in the trait bound. Selection of a wider destination is a different obligation from checking a particular input. |
| `DropGuard::new(value, cleanup)` · `DropGuard::dismiss(g)` | Attach a consuming cleanup action. Dismissal gives the inner value back. An operation that must report cleanup failure still needs a result-bearing completion path. |

### Automatic differentiation · activity analysis

The experimental `autodiff` interface decorates a primal function and synthesizes a derivative entry point. `#[autodiff_forward(df, Dual, Const, Dual)]` on a two-scalar function propagates a tangent for its first input while holding the second fixed. `#[autodiff_reverse(df, Active, Active)]` on a scalar-to-scalar function takes an output adjoint seed and propagates it backward. A mutable aggregate can require **shadow storage** with `Duplicated` activity. Aliasing between primal and shadow buffers changes the computation.
The distinction is algorithmic. Forward mode computes a **Jacobian–vector product**. Reverse mode computes a **vector–Jacobian product** and may need values saved or recomputed from the forward pass. Choosing a mode follows the number of independent seed directions and the memory budget. Generating a derivative does not define a mathematical derivative at a branch discontinuity. These attributes require an Enzyme-enabled toolchain and `-Zautodiff=Enable`. `PrintTA` and `PrintAA` expose type and activity analysis.

### Call sites, branch topology and CPU features

| Form | What changes |
|---|---|
| `#[target_feature(enable = "avx2")]` | The annotated function may emit those instructions. A runtime-dispatched path must establish CPU support before entering it. Dispatch once per buffer, with a portable fallback. |
| `#[cfg(target_feature = "avx2")]` | Compile-time configuration of the crate. A per-function target attribute does not make that configuration true in its body. |
| `-C target-cpu=…` · `-C target-feature=+…` | Change code generation assumptions across the compilation unit. A generic dispatch fallback cannot repair unsupported instructions already introduced elsewhere. |
| `#[loop_match]` · `#[const_continue]` | The `loop_match` experiment permits a known successor in a matching state loop to jump directly to its target arm. This can remove repeated indirect dispatch while retaining state-machine semantics. |
| `#[cold]` · `#[inline(never)]` | Separate execution-frequency information from an inlining request. Cold error construction can be kept out of many generic instances by factoring it into a non-generic operation. |
| `-C lto=thin` · `-C codegen-units=…` | Cross-unit optimization and partitioning affect inlining visibility, duplicate specializations and build time. Neither supplies an API-level guarantee of fusion. |
| `-Zfmt-debug=none` | Changes the observable formatting of derived debug output. It is a behavioral choice for code-size experiments and can erase useful error detail. |

[Slice operations](https://doc.rust-lang.org/nightly/std/primitive.slice.html) · [NonNull](https://doc.rust-lang.org/nightly/std/ptr/struct.NonNull.html) · [Alignment](https://doc.rust-lang.org/nightly/std/mem/struct.Alignment.html) · [Integer policy definitions](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/num/uint_macros.rs#L4306-L4440) · [Autodiff](https://doc.rust-lang.org/nightly/std/autodiff/index.html) · [Compiler options](https://doc.rust-lang.org/nightly/unstable-book/compiler-flags/autodiff.html) · [Target features](https://doc.rust-lang.org/reference/attributes/codegen.html) · [Loop dispatch](https://doc.rust-lang.org/nightly/unstable-book/language-features/loop-match.html) · [Debug formatting](https://doc.rust-lang.org/nightly/unstable-book/compiler-flags/fmt-debug.html)

## Nightly features and standard-library APIs

Two compiler baselines distinguish changed spellings and API states, rustc `1.102.0-nightly (3ef0c22cd)` from `nightly-2026-11-12` and rustc `1.103.0-nightly (f80689d74)` from `nightly-2026-12-19`. A gate declaration, compiler `-Z` setting, library stability attribute, and const-stability attribute affect different operations. The following distinctions are snapshot-specific. [November compiler source](https://github.com/rust-lang/rust/tree/3ef0c22cd), [December compiler source](https://github.com/rust-lang/rust/tree/f80689d74).

| Feature or API | Material consequence |
|---|---|
| [`gen_blocks`](https://github.com/rust-lang/rust/issues/117078) | `gen move { …; yield item; … }` suspends a lazy producer with its live state. Historical references to generators can mean lower-level coroutines with resume and final return types instead |
| [`coroutines` and `coroutine_trait`](https://github.com/rust-lang/rust/issues/43122) | The explicit resume/yield/complete protocol can represent a general bidirectional state machine. Resume input and ordinary iterator arguments have different ownership and type relations |
| [`explicit_tail_calls`](https://github.com/rust-lang/rust/issues/112788) | `become f(args)` expresses a tail transfer. The incomplete implementation has restrictions on calls, ABI, and cleanup. A suspended producer preserves a continuation, while a tail transfer discards current control state |
| [`async_fn_in_dyn_trait`](https://github.com/rust-lang/rust/issues/133119) | Allows calls through a native async trait object on supporting snapshots. The erased call needs storage for a future whose concrete size depends on the implementation |
| [`async_iterator`](https://github.com/rust-lang/rust/issues/79024) | Experimental standard-library polling interface, separate from the ecosystem’s `Stream` trait |
| [`async_for_loop`](https://github.com/rust-lang/rust/issues/118898) | Async loop syntax depends on the matching iteration protocol. It does not provide lending items from arbitrary overlapping mutable state |
| [`async_drop`](https://github.com/rust-lang/rust/issues/126482) | Experimental asynchronous destruction. Explicit `close().await` can report recoverable completion and makes completion distinct from synchronous resource cleanup |
| [`array_try_map`](https://github.com/rust-lang/rust/issues/79711) | Fallible mapping preserves fixed cardinality in the success shape. A failed element can stop construction partway through the array |
| [`iter_next_chunk`](https://github.com/rust-lang/rust/issues/98326) | Take `N` fixed items or return an iterator over the consumed partial group |
| [`iter_map_windows`](https://github.com/rust-lang/rust/issues/87155) | Apply a function to transient overlapping windows of a general iterator. Stable `array_windows` instead borrows already contiguous slice storage |
| [`iterator_try_collect`](https://github.com/rust-lang/rust/issues/94047) | Compose a supported carrier with a collector while retaining access to the iterator. The failing item has already been received |
| [`iterator_try_reduce`](https://github.com/rust-lang/rust/issues/87053) | Empty input, successful reduction and residual are distinct outcomes |
| [`once_cell_try`](https://github.com/rust-lang/rust/issues/109737) | Initialization can fail without marking the cell initialized. Retrying can repeat effects outside the cell |
| [`portable_simd`](https://github.com/rust-lang/rust/issues/86656) | Specify lane-level calculation and masks independently of target intrinsics. Memory alignment, tails and FP error remain part of the kernel contract |
| [`allocator_ext`](https://github.com/rust-lang/rust/issues/163177) | Additional allocator interfaces have their own gate. Runtime allocator parameters such as `Vec<T, A>` are stable in the 1.100 library line |
| [`int_from_ascii`](https://github.com/rust-lang/rust/issues/134821) | November gates `u32::from_ascii_bytes`. December records the runtime method as stable in that compiler source, with const-call support separately gated |
| [`is_ok_err_or`](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/result.rs) | December `Result::is_ok_or` accepts all successes and evaluates a failure predicate. `is_err_or` accepts all failures and evaluates a success predicate |
| [`vec_repeat`](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/alloc/src/vec/mod.rs) | December exposes `Vec::repeat` and allocator-aware `repeat_in` behind this gate |
| [`type_info`](https://github.com/rust-lang/rust/issues/146922) | November `TypeId::info` returns `Type`. December returns `TypeKind`. Type information is a moving representation and independent of stable `Any` downcasting |

A suspended `gen` body keeps live state between iterations. A tail-recursive `become` can express a defunctionalized interpreter dispatch when each branch transfers control with no later work. It cannot eliminate the explicit pending work needed by a tree whose parent result depends on both children. That computation needs a continuation representation, a stack of pending frames, or a transformation that removes the intermediate tree. Treating ordinary recursive source syntax as a guaranteed tail call would add an unstated stack bound. [Generator blocks](https://doc.rust-lang.org/nightly/unstable-book/language-features/gen-blocks.html), [tail calls](https://doc.rust-lang.org/nightly/unstable-book/language-features/explicit-tail-calls.html).
