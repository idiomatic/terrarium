import Foundation

/// What every verb and the code under it throws: a usage mistake or a failure with a message for the user.
public enum CLIError: Error {
    case help
    case usage(String)
    case failure(String)
    case notImplemented(String)
}

/// TEXT without control characters other than tab and newline, each shown as `?`: for text a guest wrote (an error from
/// its helper, an install's log) that terrarium prints itself, so it cannot send the terminal escape sequences.
public func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
        scalar == "\t" || scalar == "\n" || scalar.properties.generalCategory != .control ? scalar : "?"
    }))
}

extension CLIError {
    public var message: String {
        switch self {
        case .help: return "help requested"
        case .usage(let text), .failure(let text): return text
        case .notImplemented(let name): return "'\(name)' is not implemented yet"
        }
    }
}
