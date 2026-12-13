def target: pick(.executor, .options.tree, .metadata.lineage, .configurations) | (.configurations | objects) |= map_values(pick(.presets));
.graph |= {nodes: (.nodes | map_values({name, data: (.data | pick(.name, .root, .tags, .metadata, .targets) | (.targets | objects) |= map_values(target))}))}
