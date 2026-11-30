import Foundation

/// Where terrarium keeps what it keeps: the support directory and what is in it. The front-end sets `support` once, at
/// startup, before it calls anything else in the core; the core never reads the environment.
public enum Paths {
    /// `~/Library/Application Support/terrarium`.
    public static let standardSupport = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/terrarium", isDirectory: true)

    /// The support directory. A front-end replaces it before use (the CLI reads `$TERRARIUM_SUPPORT`, as the tests do).
    public nonisolated(unsafe) static var support = standardSupport

    /// The image store.
    static var images: URL { child("images") }
    /// The layer store, `layers/NAME.layer`.
    static var layers: URL { child("layers") }
    /// Each running VM's state, `vms/<id>/`.
    static var vms: URL { child("vms") }
    /// Downloaded and built media that recipes reuse.
    static var cache: URL { child("cache") }
    /// Records of attached disk images, ejected at startup when their process is gone.
    static var attached: URL { child("attached") }
    /// A record of each of the last few VMs that ended, `deceased/<id>.json`.
    static var deceased: URL { child("deceased") }
    /// The files of VMs whose scheduled commit failed, `unsaved/<id>/`.
    static var unsaved: URL { child("unsaved") }
    /// Named networks: each one's definition, `networks/NAME.json`, and while it is up, its holder's serialization and locks.
    static var networks: URL { child("networks") }

    /// Made, when missing, for this account alone (0700): it holds guests' disks, layers, and passwords. One that exists is
    /// left as it is.
    private nonisolated(unsafe) static var made: URL?

    private static func child(_ name: String) -> URL {
        if made != support {
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            made = support
        }
        return support.appendingPathComponent(name, isDirectory: true)
    }

    /// Makes a layer's partial bundle beside its target for this account alone, refusing anything already at its path (as
    /// another account could put there in a shared directory), so what is cloned into it is readable by this account only.
    static func makePrivateDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else {
            throw CLIError.failure("cannot make \(url.path): \(String(cString: strerror(errno)))")
        }
    }
}
