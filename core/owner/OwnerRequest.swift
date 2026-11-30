import Foundation

/// A request on the owner's control socket, `{"verb": ..., ...}` on one line, parsed once where it comes in: what each
/// handler needs, typed, or the reason it is malformed.
enum OwnerRequest {
    case stop
    case exec(argv: [String])
    case helper(HelperQuery)
    case put(path: String, mode: Int?)
    case get(path: String)
    case resize(width: Int, height: Int)
    case recordStart(RecordStart)
    case recordStop
    case tweak(name: String)
    case clipboardGet
    case clipboardSet(String)
    case commit(mode: Owner.CommitMode?, path: String?, onStop: Bool)
    case info
    case logs
    /// `shot`, `click`, `move`, `type`, and `key`.
    case display(DisplayRequest)

    /// A `record` request's start: where, how often, for how long, and what.
    struct RecordStart {
        let path: String
        let fps: Int
        let maxSeconds: Int
        let crop: CGRect?
        let clicks: Bool
    }

    /// What a `helper` request asks for: the helper's instance ID, also held as `wait --reboot`'s baseline
    /// (`helper-remember`), or with the one held (`helper-baseline`).
    enum HelperQuery {
        case instance
        case remember
        case baseline
    }

    /// Why a request could not be parsed, for its `error:` reply.
    struct Malformed: Error {
        let message: String
    }

    init(_ line: String) throws(Malformed) {
        guard let body = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let verb = body["verb"] as? String else {
            throw Malformed(message: "malformed request")
        }
        switch verb {
        case "stop":
            self = .stop
        case "exec":
            guard let argv = body["argv"] as? [String], !argv.isEmpty else { throw Malformed(message: "no command given") }
            self = .exec(argv: argv)
        case "helper":
            self = .helper(.instance)
        case "helper-remember":
            self = .helper(.remember)
        case "helper-baseline":
            self = .helper(.baseline)
        case "put", "get":
            guard let path = body["path"] as? String, !path.isEmpty else { throw Malformed(message: "\(verb) needs a path") }
            self = verb == "put" ? .put(path: path, mode: body["mode"] as? Int) : .get(path: path)
        case "resize":
            guard let size = body["size"] as? [Int], size.count == 2 else { throw Malformed(message: "resize needs a size") }
            self = .resize(width: size[0], height: size[1])
        case "record":
            if body["stop"] as? Bool == true {
                self = .recordStop
                return
            }
            guard let path = body["path"] as? String, let fps = body["fps"] as? Int, let maxSeconds = body["maxSeconds"] as? Int else {
                throw Malformed(message: "record needs a path")
            }
            var crop: CGRect?
            if let box = body["crop"] {
                guard let sides = box as? [Int], sides.count == 4 else { throw Malformed(message: "record's crop needs X, Y, W, and H") }
                crop = CGRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3])
            }
            self = .recordStart(RecordStart(path: path, fps: fps, maxSeconds: maxSeconds, crop: crop, clicks: body["clicks"] as? Bool == true))
        case "tweak":
            guard let name = body["name"] as? String else { throw Malformed(message: "tweak needs a name") }
            self = .tweak(name: name)
        case "clipboard":
            switch body["action"] as? String {
            case "get":
                self = .clipboardGet
            case "set":
                guard let text = body["text"] as? String else { throw Malformed(message: "clipboard set needs text") }
                self = .clipboardSet(text)
            default:
                throw Malformed(message: "clipboard needs an action, get or set")
            }
        case "commit":
            // No mode is the shorthand: a sibling for a VM that keeps the layer's changes, else a child.
            var mode: Owner.CommitMode?
            if let text = body["mode"] as? String {
                guard let parsed = Owner.CommitMode(rawValue: text) else { throw Malformed(message: "unknown commit mode '\(text)'") }
                mode = parsed
            }
            self = .commit(mode: mode, path: body["path"] as? String, onStop: body["onStop"] as? Bool == true)
        case "info":
            self = .info
        case "logs":
            self = .logs
        case "shot", "click", "move", "type", "key":
            do {
                self = .display(try DisplayRequest(verb: verb, body))
            } catch {
                throw Malformed(message: (error as? CLIError)?.message ?? "\(error)")
            }
        default:
            throw Malformed(message: "unknown request '\(verb)'")
        }
    }
}
