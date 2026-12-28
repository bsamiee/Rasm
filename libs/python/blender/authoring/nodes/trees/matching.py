"""Which live node each step of a changed graph is."""

from collections.abc import Callable, Hashable, Iterable, Iterator, Mapping
from functools import partial
from itertools import starmap

from rasm.records.mappings import grouped
from rasm.records.traversal import reachable

# --- [OPERATIONS] -----------------------------------------------------------------------


def same_steps[D: Hashable, L: Hashable](
    fresh: Iterable[D],
    sources: Mapping[D, tuple[D, ...]],
    feeds: Callable[[D, L], Iterable[tuple[str, D]]],
    idle: Iterable[L],
    held: Mapping[L, tuple[tuple[str, L], ...]],
    known: Mapping[D, L],
    *,
    alike: Callable[[D, L], bool],
    kindred: Callable[[D, L], bool],
) -> dict[D, L]:
    """Finds the live node of every new step that stands where a live one stood, from the outputs down.

    A step stays the same node while it feeds the same socket of the same consumer, reads the same
    sources, or lies next to them past steps an edit inserted or removed. Steps that agree in mode go
    first, then those whose sources line up, then those of one kind alone.

    Args:
        fresh: New steps without a live node, in the order they are matched.
        sources: Nodes feeding every node of the new graph, in input order.
        feeds: Inputs of a new step as the sockets of a live node, each with the node feeding it.
        idle: Live nodes no new step has claimed.
        held: Inputs of every live node by socket, each with the node feeding it.
        known: Live nodes of the steps already settled.
        alike: Whether a step and a live node agree in kind and mode.
        kindred: Whether they agree in kind.

    Returns:
        Live node of each step matched here.
    """
    pending, spare, order = dict.fromkeys(fresh), dict.fromkeys(idle), list(known.items())
    consumers = grouped((source, step) for step, found in sources.items() for source in found)
    users = grouped((source, (socket, node)) for node, rows in held.items() for socket, source in rows)
    beneath = {node: tuple(source for _, source in rows) for node, rows in held.items()}

    def sides(step: D, node: L, /) -> Iterator[tuple[tuple[D, ...], tuple[L, ...]]]:
        """What feeds each socket of a settled pair, in the new graph and in the live tree."""
        live = grouped(held.get(node, ()))
        return ((found, live.get(socket, ())) for socket, found in grouped(feeds(step, node)).items())

    def in_place(step: D, node: L, /) -> bool:
        """Whether only the mode of a step changed, its sources being of the same kinds."""
        new, old = sources.get(step, ()), beneath.get(node, ())
        return kindred(step, node) and len(new) == len(old) and all(map(kindred, new, old))

    def paired(steps: Iterable[D], nodes: Iterable[L], test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        """First free live node each free step passes a test with."""
        nodes = tuple(nodes)
        return ((step, node) for step in steps if step in pending for node in [next((node for node in nodes if node in spare and test(step, node)), None)] if node is not None)

    def ends(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        return paired(filter(lambda step: step not in consumers, tuple(pending)), filter(lambda node: node not in users, tuple(spare)), test)

    def down(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        return (pair for step, node in order for new, old in sides(step, node) for pair in paired(new, old, test))

    def up(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        rows = ((step, node, above, users.get(node, ())) for step, node in order for above in consumers.get(step, ()) if above in pending)
        return (pair for step, _, above, live in rows for pair in paired((above,), (user for socket, user in live if user in spare and (socket, step) in feeds(above, user)), test))

    def past(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        """Looks beyond the steps an edit inserted or removed on each socket."""
        for step, node in order:
            for new, old in sides(step, node):
                further = tuple(reachable(filter(pending.__contains__, new), lambda each: filter(pending.__contains__, sources.get(each, ()))))
                yield from ((found, live) for live in old if live in spare for found in [next((each for each in further if each in pending and test(each, live)), None)] if found is not None)
                deeper = tuple(reachable(filter(spare.__contains__, old), lambda each: filter(spare.__contains__, beneath.get(each, ()))))
                yield from paired(new, deeper, test)

    def settled(rows: Iterator[tuple[D, L]], /) -> bool:
        before = len(order)
        for step, node in rows:
            if step in pending and node in spare:
                del pending[step], spare[node]
                order.append((step, node))
        return len(order) > before

    stages = tuple(starmap(partial, ((ends, alike), (down, alike), (up, alike), (down, in_place), (up, in_place), (past, alike), (ends, kindred), (down, kindred), (up, kindred), (past, kindred))))
    while pending and spare and any(settled(stage()) for stage in stages):
        pass
    return dict(order[len(known) :])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
