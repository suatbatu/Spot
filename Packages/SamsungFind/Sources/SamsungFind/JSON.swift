import Foundation

/// Samsung's answers read leniently: anything missing, null or of another type is just absent.
struct JSON {
    let value: Any?

    init(_ value: Any?) {
        self.value = value is NSNull ? nil : value
    }

    /// Nil when this is not JSON with an object at the top.
    init?(object data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        value = object
    }

    subscript(key: String) -> JSON {
        JSON((value as? [String: Any])?[key])
    }

    var array: [JSON]? {
        (value as? [Any])?.map { JSON($0) }
    }

    /// Text or a number as text, trimmed; nil when there is nothing in it.
    var text: String? {
        let raw: String? = if let string = value as? String {
            string
        } else if let number = value as? NSNumber, !isBoolean(number) {
            number.stringValue
        } else {
            nil
        }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    var isTrue: Bool {
        (value as? NSNumber).map { isBoolean($0) && $0.boolValue } ?? false
    }

    /// Samsung sends most numbers as text.
    var number: Double? {
        text.flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
    }

    private func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}

func jsonData(_ object: [String: Any]) throws -> Data {
    // Without the escaped slashes, which Samsung's own apps do not send either
    try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
}
