import LumenComponents

struct LiveParameterEdit: Equatable, Identifiable, Sendable {
    var id: Int
    var name: String
    var nodeID: String?
    var value: JSONValue
}

struct SceneParameter: Identifiable, Equatable {
    var id: String
    var nodeTitle: String
    var nodePath: [Int]
    var key: String
    var value: JSONValue
    var nodeID: String?
}

enum SceneParameters {
    static func list(_ document: SceneDocument) -> [SceneParameter] {
        var rows: [SceneParameter] = []
        walk(document.root, path: [], into: &rows)
        return rows
    }

    static func set(_ value: JSONValue, path: [Int], key: String, on document: inout SceneDocument) {
        write(&document.root, path: path, key: key, value: value)
    }

    private static func walk(_ node: SceneNode, path: [Int], into rows: inout [SceneParameter]) {
        let title = node.id ?? node.type
        for key in node.props.keys.sorted() {
            guard let value = node.props[key] else { continue }
            append(value, key: key, title: title, path: path, into: &rows)
        }
        for (index, child) in node.children.enumerated() {
            walk(child, path: path + [index], into: &rows)
        }
    }

    private static func append(
        _ value: JSONValue,
        key: String,
        title: String,
        path: [Int],
        into rows: inout [SceneParameter]
    ) {
        switch value {
        case .string, .number, .bool:
            rows.append(SceneParameter(
                id: "\(path.map(String.init).joined(separator: ".")):\(key)",
                nodeTitle: title,
                nodePath: path,
                key: key,
                value: value,
                nodeID: nil
            ))
        case .object(let fields):
            for childKey in fields.keys.sorted() {
                guard let child = fields[childKey] else { continue }
                if case .number = child {
                    let nested = "\(key).\(childKey)"
                    rows.append(SceneParameter(
                        id: "\(path.map(String.init).joined(separator: ".")):\(nested)",
                        nodeTitle: title,
                        nodePath: path,
                        key: nested,
                        value: child,
                        nodeID: nil
                    ))
                }
            }
        case .array, .null:
            break
        }
    }

    private static func write(_ node: inout SceneNode, path: [Int], key: String, value: JSONValue) {
        guard let index = path.first else {
            assign(&node, key: key, value: value)
            return
        }
        var rest = path
        rest.removeFirst()
        guard node.children.indices.contains(index) else { return }
        write(&node.children[index], path: rest, key: key, value: value)
    }

    private static func assign(_ node: inout SceneNode, key: String, value: JSONValue) {
        let parts = key.split(separator: ".").map(String.init)
        if parts.count == 2 {
            var fields: [String: JSONValue] = [:]
            if case .object(let current) = node.props[parts[0]] {
                fields = current
            }
            fields[parts[1]] = value
            node.props[parts[0]] = .object(fields)
            return
        }
        node.props[key] = value
    }
}
