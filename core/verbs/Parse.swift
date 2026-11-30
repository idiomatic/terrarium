import Foundation

/// A parsed command line: values by parameter or option name, flags, and passthrough arguments.
public struct Invocation {
    public let verb: Verb
    /// Text and choice values; whole numbers and points are in `integers` and `points`, parsed once where they came in.
    public var values: [String: String] = [:]
    public var integers: [String: Int] = [:]
    public var points: [String: Point] = [:]
    public var flags: Set<String> = []
    /// The values of repeatable options, in the order given.
    public var lists: [String: [String]] = [:]
    public var rest: [String] = []

    public init(verb: Verb) { self.verb = verb }

    public func point(_ name: String) -> (x: Int, y: Int)? { points[name].map { ($0.x, $0.y) } }

    /// Whether a value was given for NAME, of any kind.
    public func has(_ name: String) -> Bool { values[name] != nil || integers[name] != nil || points[name] != nil }

    /// Parses TEXT, given for NAME, by its kind, and keeps it as that type.
    public mutating func set(_ name: String, _ text: String, _ kind: Kind, _ label: String) throws {
        switch try Value(text, kind, label) {
        case .text(let string): values[name] = string
        case .integer(let n): integers[name] = n
        case .point(let p): points[name] = p
        }
    }
}

/// An `X,Y` pair of whole numbers.
public struct Point: Equatable, Sendable {
    public let x: Int
    public let y: Int
}

/// An argument's value, parsed by its kind.
public enum Value: Equatable {
    case text(String)
    case integer(Int)
    case point(Point)

    public init(_ text: String, _ kind: Kind, _ label: String) throws {
        switch kind {
        case .text:
            self = .text(text)
        case .integer:
            guard let n = Int(text), n > 0 else { throw CLIError.usage("\(label): expected a positive whole number, got '\(text)'") }
            self = .integer(n)
        case .point:
            let p = text.split(separator: ",", omittingEmptySubsequences: false).compactMap { Int($0) }
            guard p.count == 2 else { throw CLIError.usage("\(label): expected two integers like 10,20, got '\(text)'") }
            self = .point(Point(x: p[0], y: p[1]))
        case .choice(let allowed):
            guard allowed.contains(text) else {
                throw CLIError.usage("\(label): expected one of \(allowed.joined(separator: ", ")), got '\(text)'")
            }
            self = .text(text)
        }
    }
}

/// A repeatable option's value, which is text (`--tweak`, `--network`, `--reserve`).
public func listItem(_ text: String, _ kind: Kind, _ label: String) throws -> String {
    guard case .text(let string) = try Value(text, kind, label) else { throw CLIError.usage("\(label): expected text") }
    return string
}

/// Refuses a chord `key` would refuse, by the parse `key` itself uses, so the two cannot disagree.
public func checkChord(_ chord: String) throws {
    do {
        _ = try Input.chord(chord)
    } catch let error as CLIError {
        throw CLIError.usage("chord: \(error.message) (modifiers: \(chordModifiers.sorted().joined(separator: ", ")))")
    }
}

/// Builds an invocation from named arguments (an MCP `tools/call`), with the checks the command line gets.
/// Names are the parameters' and options' own, `vm` for the target VM, and `args` for passthrough arguments.
public func invocation(_ verb: Verb, arguments: [String: Any]) throws -> Invocation {
    func isBool(_ value: Any) -> Bool { (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }
    func text(_ value: Any, _ name: String) throws -> String {
        if let string = value as? String { return string }
        if !isBool(value), let number = value as? Int { return String(number) }
        throw CLIError.usage("\(name): expected a string or whole number")
    }
    var inv = Invocation(verb: verb)
    var unknown = Set(arguments.keys)
    for p in verb.positionals {
        unknown.remove(p.name)
        // JSON `null` is an argument left out, as clients send for optional ones.
        guard let value = arguments[p.name], !(value is NSNull) else {
            if p.optional { continue }
            throw CLIError.usage("missing \(p.name)")
        }
        let string = try text(value, p.name)
        if p.name == "chord" { try checkChord(string) }
        try inv.set(p.name, string, p.kind, p.name)
    }
    for o in verb.options {
        unknown.remove(o.name)
        guard let value = arguments[o.name], !(value is NSNull) else { continue }
        if o.metavar == nil {
            guard isBool(value), let on = value as? Bool else { throw CLIError.usage("\(o.name): expected true or false") }
            if on { inv.flags.insert(o.name) }
        } else if o.repeatable {
            guard let list = value as? [Any] else { throw CLIError.usage("\(o.name): expected a list of strings") }
            inv.lists[o.name] = try list.map { try listItem(try text($0, o.name), o.kind, o.name) }
        } else {
            try inv.set(o.name, try text(value, o.name), o.kind, o.name)
        }
    }
    if verb.passthrough != nil { unknown.remove("args") }
    if verb.passthrough != nil, let value = arguments["args"], !(value is NSNull) {
        guard let list = value as? [Any] else { throw CLIError.usage("args: expected a list of strings") }
        inv.rest = try list.map { try text($0, "args") }
    }
    if let extra = unknown.sorted().first { throw CLIError.usage("unknown argument '\(extra)'") }
    return inv
}
