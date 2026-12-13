def renamed($i): (.name, .data.name) |= "\(.)-\($i)";
.graph.nodes |= ([.[]] as $nodes | reduce (range($k) as $i | $nodes[] | renamed($i)) as $n ({}; setpath([$n.name]; $n)))
