.graph.nodes |= INDEX(range($k) as $i | .[] | (.name, .data.name) |= "\(.)-\($i)"; .name)
