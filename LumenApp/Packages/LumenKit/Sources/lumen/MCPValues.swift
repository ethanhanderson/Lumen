import Foundation
import LumenComponents
import MCP

/// The one place that converts between the SDK's `MCP.Value` and the scene model's `JSONValue`.
enum MCPValues {
    static func jsonValue(_ value: Value) -> JSONValue {
        switch value {
        case .null: return .null
        case .bool(let flag): return .bool(flag)
        case .int(let number): return .number(Double(number))
        case .double(let number): return .number(number)
        case .string(let text): return .string(text)
        case .data(_, let data): return .string(data.base64EncodedString())
        case .array(let items): return .array(items.map(jsonValue))
        case .object(let fields): return .object(fields.mapValues(jsonValue))
        }
    }

    static func value(_ json: JSONValue) -> Value {
        switch json {
        case .null: return .null
        case .bool(let flag): return .bool(flag)
        case .number(let number): return whole(number).map(Value.int) ?? .double(number)
        case .string(let text): return .string(text)
        case .array(let items): return .array(items.map(value))
        case .object(let fields): return .object(fields.mapValues(value))
        }
    }

    /// The `Int` of a number that has no fraction and fits a JSON integer exactly.
    private static func whole(_ number: Double) -> Int? {
        guard number.rounded() == number, abs(number) < 9_007_199_254_740_992 else { return nil }
        return Int(number)
    }
}
