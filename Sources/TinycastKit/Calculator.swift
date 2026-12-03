import Foundation

/// A live calculation shown as the first row of the launcher.
public struct Calculation: Equatable {
    public let expression: String
    public let value: Double
    public let display: String
    public let kind: String          // "arithmetic" | "conversion"
}

/// Arithmetic and unit conversion, evaluated locally. No network, no currency:
/// an offline rate table is not shipped, so rates are deliberately absent rather
/// than stale.
public enum Calculator {

    public static func evaluate(_ raw: String) -> Calculation? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        if let conversion = convertUnit(input) { return conversion }
        guard let value = arithmetic(input), value.isFinite else { return nil }
        return Calculation(expression: input, value: value,
                           display: format(value), kind: "arithmetic")
    }

    // MARK: - Formatting

    public static func format(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 6
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    // MARK: - Percent forms

    private static func percentForm(_ input: String) -> Double? {
        let lower = input.lowercased()
        // "20% of 250"
        if let range = lower.range(of: " of ") {
            let percentPart = String(lower[..<range.lowerBound]).replacingOccurrences(of: " ", with: "")
            let basePart = String(lower[range.upperBound...])
            guard percentPart.hasSuffix("%"),
                  let percent = Double(percentPart.dropLast()),
                  let base = Double(basePart) else { return nil }
            return base * percent / 100
        }
        // "250 + 10%" / "250 - 10%"
        for symbol in ["+", "-"] where lower.contains(symbol) {
            guard let range = lower.range(of: symbol, options: .backwards) else { continue }
            let left = String(lower[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let right = String(lower[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard right.hasSuffix("%"),
                  let base = Double(left),
                  let percent = Double(right.dropLast()) else { continue }
            return symbol == "+" ? base + base * percent / 100 : base - base * percent / 100
        }
        return nil
    }

    // MARK: - Arithmetic

    static func arithmetic(_ input: String) -> Double? {
        if let percent = percentForm(input) { return percent }
        // A bare "18%" is 0.18.
        if input.hasSuffix("%"), let number = Double(input.dropLast()) { return number / 100 }
        guard input.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789")) != nil else { return nil }
        guard let tokens = tokenize(input) else { return nil }
        guard let rpn = shunt(tokens) else { return nil }
        return evaluateRPN(rpn)
    }

    private enum Token: Equatable {
        case number(Double)
        case op(String)
        case function(String)
        case leftParen
        case rightParen
    }

    private static func tokenize(_ input: String) -> [Token]? {
        var tokens: [Token] = []
        var index = input.startIndex
        let lower = input.lowercased()

        while index < lower.endIndex {
            let character = lower[index]
            if character == " " { index = lower.index(after: index); continue }
            if character.isNumber || character == "." {
                var literal = ""
                while index < lower.endIndex, lower[index].isNumber || lower[index] == "." {
                    literal.append(lower[index])
                    index = lower.index(after: index)
                }
                guard let value = Double(literal) else { return nil }
                tokens.append(.number(value))
                continue
            }
            if character.isLetter {
                var word = ""
                while index < lower.endIndex, lower[index].isLetter {
                    word.append(lower[index])
                    index = lower.index(after: index)
                }
                switch word {
                case "pi": tokens.append(.number(Double.pi))
                case "e": tokens.append(.number(M_E))
                case "sqrt", "sin", "cos", "tan", "log", "ln", "abs", "asin", "acos", "atan":
                    tokens.append(.function(word))
                default: return nil
                }
                continue
            }
            switch character {
            case "+", "-", "*", "/", "^":
                tokens.append(.op(String(character)))
            case "(":
                tokens.append(.leftParen)
            case ")":
                tokens.append(.rightParen)
            default:
                return nil
            }
            index = lower.index(after: index)
        }
        return tokens
    }

    private static func precedence(_ value: String) -> Int {
        switch value {
        case "+", "-": return 1
        case "*", "/": return 2
        case "^": return 3
        default: return 0
        }
    }

    private static func shunt(_ tokens: [Token]) -> [Token]? {
        var output: [Token] = []
        var stack: [Token] = []
        var previous: Token?

        for token in tokens {
            switch token {
            case .number:
                output.append(token)
            case .function:
                stack.append(token)
            case .op(let value):
                // Unary minus after an operator or at the start.
                if value == "-", previous == nil || isOperatorOrLeftParen(previous!) {
                    output.append(.number(-1))
                    stack.append(.op("*"))
                    previous = token
                    continue
                }
                while let top = stack.last, shouldPop(top, value) {
                    output.append(stack.removeLast())
                }
                stack.append(token)
            case .leftParen:
                stack.append(token)
            case .rightParen:
                var matched = false
                while let top = stack.last {
                    if top == .leftParen { stack.removeLast(); matched = true; break }
                    output.append(stack.removeLast())
                }
                guard matched else { return nil }
                if case .function? = stack.last { output.append(stack.removeLast()) }
            }
            previous = token
        }
        while let top = stack.last {
            if top == .leftParen { return nil }
            output.append(stack.removeLast())
        }
        return output
    }

    private static func isOperatorOrLeftParen(_ token: Token) -> Bool {
        switch token {
        case .op: return true
        case .leftParen: return true
        default: return false
        }
    }

    private static func shouldPop(_ top: Token, _ incoming: String) -> Bool {
        switch top {
        case .op(let other):
            // ^ is right-associative.
            return incoming == "^" ? precedence(other) > precedence(incoming)
                                   : precedence(other) >= precedence(incoming)
        case .function:
            return true
        default:
            return false
        }
    }

    private static func evaluateRPN(_ tokens: [Token]) -> Double? {
        var stack: [Double] = []
        for token in tokens {
            switch token {
            case .number(let value):
                stack.append(value)
            case .op(let op):
                guard stack.count >= 2 else { return nil }
                let b = stack.removeLast()
                let a = stack.removeLast()
                switch op {
                case "+": stack.append(a + b)
                case "-": stack.append(a - b)
                case "*": stack.append(a * b)
                case "/": guard b != 0 else { return nil }; stack.append(a / b)
                case "^": stack.append(pow(a, b))
                default: return nil
                }
            case .function(let name):
                guard let value = stack.popLast() else { return nil }
                switch name {
                case "sqrt": guard value >= 0 else { return nil }; stack.append(value.squareRoot())
                case "sin": stack.append(sin(value * .pi / 180))   // degrees, like a desk calculator
                case "cos": stack.append(cos(value * .pi / 180))
                case "tan": stack.append(tan(value * .pi / 180))
                case "asin": stack.append(asin(value) * 180 / .pi)
                case "acos": stack.append(acos(value) * 180 / .pi)
                case "atan": stack.append(atan(value) * 180 / .pi)
                case "log": guard value > 0 else { return nil }; stack.append(log10(value))
                case "ln": guard value > 0 else { return nil }; stack.append(log(value))
                case "abs": stack.append(abs(value))
                default: return nil
                }
            case .leftParen, .rightParen:
                return nil
            }
        }
        return stack.count == 1 ? stack[0] : nil
    }

    // MARK: - Units

    private struct Unit {
        let canonical: String
        let factor: Double        // to the canonical unit
    }

    private static let units: [String: Unit] = [
        // length → metres
        "mm": Unit(canonical: "m", factor: 0.001),
        "cm": Unit(canonical: "m", factor: 0.01),
        "m": Unit(canonical: "m", factor: 1),
        "km": Unit(canonical: "m", factor: 1000),
        "in": Unit(canonical: "m", factor: 0.0254),
        "ft": Unit(canonical: "m", factor: 0.3048),
        "yd": Unit(canonical: "m", factor: 0.9144),
        "mi": Unit(canonical: "m", factor: 1609.344),
        // mass → kilograms
        "g": Unit(canonical: "kg", factor: 0.001),
        "kg": Unit(canonical: "kg", factor: 1),
        "oz": Unit(canonical: "kg", factor: 0.028349523125),
        "lb": Unit(canonical: "kg", factor: 0.45359237),
        // data → bytes
        "kb": Unit(canonical: "B", factor: 1024),
        "mb": Unit(canonical: "B", factor: 1024 * 1024),
        "gb": Unit(canonical: "B", factor: 1024 * 1024 * 1024),
        "tb": Unit(canonical: "B", factor: 1024 * 1024 * 1024 * 1024),
        // time → seconds
        "s": Unit(canonical: "s", factor: 1),
        "min": Unit(canonical: "s", factor: 60),
        "h": Unit(canonical: "s", factor: 3600),
        "day": Unit(canonical: "s", factor: 86400),
    ]

    private static func convertUnit(_ input: String) -> Calculation? {
        let lower = input.lowercased()
        let parts = lower.components(separatedBy: " to ")
        guard parts.count == 2 else { return nil }
        let left = parts[0].trimmingCharacters(in: .whitespaces)
        var target = parts[1].trimmingCharacters(in: .whitespaces)

        let leftParts = left.split(separator: " ").map(String.init)
        guard leftParts.count == 2, let amount = Double(leftParts[0]) else { return nil }
        var source = leftParts[1]
        if source == "°c" || source == "c" { source = "c" }
        if target == "°c" || target == "c" { target = "c" }
        if source == "°f" || source == "f" { source = "f" }
        if target == "°f" || target == "f" { target = "f" }

        // Temperature needs offsets, not a factor.
        if ["c", "f", "k"].contains(source), ["c", "f", "k"].contains(target) {
            let celsius: Double
            switch source {
            case "c": celsius = amount
            case "f": celsius = (amount - 32) * 5 / 9
            default: celsius = amount - 273.15
            }
            let result: Double
            switch target {
            case "c": result = celsius
            case "f": result = celsius * 9 / 5 + 32
            default: result = celsius + 273.15
            }
            return Calculation(expression: input, value: result,
                               display: "\(format(result))°\(target.uppercased())", kind: "conversion")
        }

        guard let sourceUnit = units[source], let targetUnit = units[target],
              sourceUnit.canonical == targetUnit.canonical else { return nil }
        let result = amount * sourceUnit.factor / targetUnit.factor
        return Calculation(expression: input, value: result,
                           display: "\(format(result)) \(target)", kind: "conversion")
    }
}
