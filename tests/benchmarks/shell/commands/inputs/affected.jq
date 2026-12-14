{affected: reduce (.graph.nodes[] | "\(.name):\(.data.targets | objects | keys_unsorted[])") as $k ({}; .[$k] = {})}
