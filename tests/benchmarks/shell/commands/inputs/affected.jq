{affected: (reduce (.graph.nodes[] | .name as $name | .data.targets | objects | keys_unsorted[] | "\($name):\(.)") as $task ({}; setpath([$task]; {})))}
