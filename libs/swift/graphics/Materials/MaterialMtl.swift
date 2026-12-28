internal import OrderedCollections

// --- [READING] -------------------------------------------------------------------------

extension SurfaceGraph {
    package static func surfaces(ofMTL text: String) -> [Self] {
        let rows = text.replacing("\\\n", with: " ").split(whereSeparator: \.isNewline).map { line in line.prefix { letter in letter != "#" }.split(whereSeparator: \.isWhitespace).map { word in String(word) } }
        let groups = rows.filter { words in words.count > 1 || words.first == "newmtl" }.reduce(into: [[[String]]]()) { groups, words in
            switch words[0] {
            case "newmtl": groups.append([words])
            case _ where groups.isEmpty: ()
            default: groups[groups.count - 1].append(words)
            }
        }
        return groups.map { group in
            let rows = group.dropFirst().map { words in (words[0].lowercased(), Array(words.dropFirst())) }
            return MtlMaterial(rows: Dictionary(rows) { _, latest in latest }).surface(named: group[0].dropFirst().joined(separator: " "))
        }
    }
}

private struct MtlMaterial {
    private static let referenceWhite: Float = 203
    private static let options = ["-blendu": 1, "-blendv": 1, "-boost": 1, "-mm": 2, "-o": 3, "-s": 3, "-t": 3, "-texres": 1, "-clamp": 1, "-bm": 1, "-imfchan": 1, "-type": 1]
    private static let known: Set<String> = [
        "kd", "ks", "ka", "ns", "ni", "d", "tr", "ke", "pr", "pm", "ps", "pc", "pcr", "aniso", "illum", "map_kd", "map_pm", "map_pr", "map_d", "map_ke", "norm", "map_kn"
    ]

    let rows: [String: [String]]

    private func number(_ key: String) -> Float? { rows[key]?.first.flatMap { word in Float(word) } }

    private func color(_ key: String) -> SIMD3<Float>? {
        let lanes = (rows[key] ?? []).compactMap { word in Float(word) }
        return lanes.count == 1 ? SIMD3(repeating: lanes[0]) : lanes.count < 3 ? nil : SIMD3(lanes[0], lanes[1], lanes[2])
    }

    private static func file(of words: [String]) -> String {
        let rests = sequence(first: words[...]) { rest in
            rest.first.flatMap { word in options[word.lowercased()] }.map { count in
                let given = rest.dropFirst()
                return given.dropFirst(count == 3 ? given.prefix(3).prefix { word in Float(word) != nil }.count : count)
            }
        }
        return Array(rests).last?.joined(separator: " ") ?? ""
    }

    private func picture(_ key: String, isColor: Bool = false, into graph: inout SurfaceGraph) -> SurfaceGraph.Value? {
        rows[key].map { words in
            func pair(_ option: String, _ absent: Float) -> SIMD2<Float> {
                let lanes = words.drop { word in word != option }.dropFirst().prefix { word in Float(word) != nil }.compactMap { word in Float(word) }
                return SIMD2(lanes.first ?? absent, lanes.dropFirst().first ?? absent)
            }
            let edge = SurfaceGraph.Value.text(words.drop { word in word != "-clamp" }.dropFirst().first == "on" ? "clamp" : "periodic")
            return graph.add(
                "\(key) picture", "image", "vector4",
                [
                    "file": .file(Self.file(of: words), colorSpace: isColor ? "srgb_texture" : nil), "uvtiling": .pair(pair("-s", 1)), "uvoffset": .pair(-pair("-o", 0)), "uaddressmode": edge,
                    "vaddressmode": edge
                ])
        }
    }

    func surface(named name: String) -> SurfaceGraph {
        var graph = SurfaceGraph(name.isEmpty ? "material" : name)
        func lane(_ key: String, by factor: Float) -> SurfaceGraph.Value { graph.scaled(key, picture(key, into: &graph)?.outlet("r"), by: .number(factor)) }
        let polish = number("ns").map { exponent in (2 / (max(exponent, 0) + 2)).squareRoot().squareRoot() } ?? 0.5
        let normal = (picture("norm", into: &graph) ?? picture("map_kn", into: &graph)).map { map in graph.add("normal", "normalmap", "vector3", ["in": map]) }
        let tint = graph.scaled("map_kd", picture("map_kd", isColor: true, into: &graph), by: .color(color("kd") ?? SIMD3(repeating: 0.8)))
        let light = graph.scaled("map_ke", picture("map_ke", isColor: true, into: &graph), by: .color(color("ke") ?? .zero))
        let inputs: [(SurfaceGraph.Value?, String)] = [
            (tint, "base_color"), (lane("map_pm", by: number("pm") ?? (rows["map_pm"] == nil ? 0 : 1)), "base_metalness"),
            (lane("map_pr", by: number("pr") ?? (rows["map_pr"] == nil ? polish : 1)), "specular_roughness"), (number("ni").map(SurfaceGraph.Value.number), "specular_ior"),
            (lane("map_d", by: number("d") ?? number("tr").map { share in 1 - share } ?? 1), "geometry_opacity"), (light, "emission_color"), (.number(Self.referenceWhite), "emission_luminance"),
            (number("pc").map(SurfaceGraph.Value.number), "coat_weight"), (number("pcr").map(SurfaceGraph.Value.number), "coat_roughness"), (number("ps").map(SurfaceGraph.Value.number), "fuzz_weight"),
            (number("aniso").map(SurfaceGraph.Value.number), "specular_roughness_anisotropy"), (normal, "geometry_normal")
        ]
        graph.surface = graph.add("surface", "open_pbr_surface", "surfaceshader", OrderedDictionary(uniqueKeysWithValues: inputs.compactMap { value, port in value.map { value in (port, value) } }))
        graph.unread = rows.filter { key, _ in !Self.known.contains(key) }.map { key, words in "\(key) \(Self.file(of: words))" }.sorted()
        return graph
    }
}
