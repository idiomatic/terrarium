import Foundation

/// `start` and `run`: validate the request, then hand the VM to an owner process.
public enum Launch {
    static func prepare(_ inv: Invocation) throws -> BootRequest {
        let by = inv.values["by"] ?? (inv.verb.name == "run" ? "window" : "cli")
        if let problem = byProblem(by) { throw CLIError.usage(problem) }
        // Names and KEYs are checked before the image or layer is looked for, like the other options.
        var seen: Set<String> = []
        for text in inv.lists["network"] ?? [] {
            let name = try Networks.parseJoin(text, defaultKey: "vm").name
            guard seen.insert(name).inserted else { throw CLIError.usage("--network \(name) is given twice: a VM joins a network once") }
        }
        // Windows' display driver keeps the guest at 1024x768, whatever size the host offers.
        let retinaWindows = CLIError.usage("--retina does not apply to Windows guests: their display driver keeps them at 1024x768")
        if inv.flags.contains("retina"), inv.values["install"] == InstallRecipe.windows.rawValue { throw retinaWindows }
        var request = try prepareBoot(inv)
        request.by = by
        // A KEY defaults to the name of what the VM started from, so the same layer takes the same role.
        let started = request.layer.map { $0.deletingPathExtension().lastPathComponent } ?? request.image.map { Store.baseName(of: $0.name) } ?? "vm"
        for text in inv.lists["network"] ?? [] {
            request.networks.append(try Networks.parseJoin(text, defaultKey: Networks.defaultKey(from: started)))
        }
        // A Linux guest sets up only its first NIC, so it is told to use DHCP on the others once its helper answers.
        if !request.networks.isEmpty, request.recipe?.isInstall != true, request.manifest.map({ $0.guest == .linux }) ?? (request.recipe != nil),
           !request.tweaks.contains("linux/network-dhcp") {
            request.tweaks.append("linux/network-dhcp")
        }
        if request.resources.density == .retina {
            if request.manifest?.guest == .windows { throw retinaWindows }
            // GNOME draws at 1x on any display, so a Linux guest with a helper is told to scale.
            if request.recipe?.isInstall != true, request.manifest.map({ $0.guest == .linux }) ?? (request.recipe != nil),
               !request.tweaks.contains("linux/gnome-scale-2x") {
                request.tweaks.append("linux/gnome-scale-2x")
            }
        }
        return request
    }

    /// Why NAME cannot label a VM: `ps` separates its columns with spaces.
    public static func byProblem(_ name: String) -> String? {
        guard (1...64).contains(name.utf8.count), name.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            return "--by must be 1 to 64 printable ASCII characters, with no spaces"
        }
        return nil
    }

    private static func prepareBoot(_ inv: Invocation) throws -> BootRequest {
        let recipe = try Recipe.parse(install: inv.values["install"], provision: inv.values["provision"])
        let install = recipe?.install
        let nocloud = recipe == .provision(.nocloud)
        guard let reference = inv.values["image"] else { throw CLIError.usage("missing IMAGE or LAYER") }
        // A layer is a bundle in the store or at a path; anything else is a stored image. Which one settles the options that
        // apply; that it exists is found after them.
        let onLayer = LayerStore.isPath(reference) || FileManager.default.fileExists(atPath: LayerStore.location(reference).path)
        let ephemeral = inv.flags.contains("ephemeral")
        let saveAs = inv.values["save"], clone = inv.values["clone"], continues = inv.flags.contains("continue")
        guard [ephemeral, saveAs != nil, clone != nil, continues].filter({ $0 }).count <= 1 else {
            throw CLIError.usage("--ephemeral, --save, --clone, and --continue are alternatives: say once what becomes of the VM's work")
        }
        let keepDelta = clone != nil || continues
        let save: SaveChoice = ephemeral ? .ephemeral : saveAs.map { .child(LayerStore.location($0)) } ?? clone.map { .sibling(LayerStore.location($0)) } ?? .unsaid
        let resources = Resources(memoryMB: inv.values["memory"].flatMap { Int($0) }, cpus: inv.values["cpus"].flatMap { Int($0) },
                                  density: inv.flags.contains("retina") ? .retina : .standard)
        try resources.check()
        let password = inv.values["password"]
        let user = inv.values["user"]
        if keepDelta && !onLayer { throw CLIError.usage("--clone and --continue apply to a layer: an image has no delta of its own") }
        if let user {
            guard install == .windows || install == .macos else { throw CLIError.usage("--user applies to --install windows or macos") }
            if let problem = Recipe.userNameProblem(user) { throw CLIError.usage(problem) }
            guard install != .macos || inv.flags.contains("accept-license") else {
                throw CLIError.usage("--user with --install macos needs --accept-license: the guest agrees to Apple's license while it creates the account")
            }
        }
        if install == .macos, inv.flags.contains("accept-license"), user == nil {
            throw CLIError.usage("--accept-license with --install macos needs --user USERNAME: the guest agrees to Apple's license while it creates the account")
        }
        if let password {
            guard install != nil || nocloud else { throw CLIError.usage("--password applies to --install, or --provision nocloud") }
            guard install != .macos || user != nil else {
                throw CLIError.usage("--password with --install macos needs --user, which has the guest create the account")
            }
            try checkPassword(password)
            if nocloud { try checkTypable(password) }
            guard !onLayer else {
                throw CLIError.usage("--password sets the password when installing; an installed system keeps its own")
            }
        }
        var diskGB: Int?
        if let text = inv.values["disk"] {
            guard let least = install?.defaultDiskGB else { throw CLIError.usage("--disk applies to --install") }
            guard !onLayer else { throw CLIError.usage("--disk sets the size when installing; an installed system keeps its own") }
            guard let size = Int(text), (least...Recipe.maxDiskGB).contains(size) else {
                throw CLIError.usage("--disk must be a whole number of GB from \(least) to \(Recipe.maxDiskGB) for --install \(install!.rawValue)")
            }
            diskGB = size
        }
        let accept = inv.flags.contains("accept-license")
        if accept {
            guard install == .windows || install == .macos else { throw CLIError.usage("--accept-license applies to --install windows or macos") }
            guard !onLayer else {
                throw CLIError.usage("--accept-license applies when installing; an installed system has accepted already")
            }
        }
        let tweakNames = inv.lists["tweak"] ?? []
        if !tweakNames.isEmpty {
            guard install == nil || install == .macos else { throw CLIError.usage("--tweak does not apply to --install \(install!.rawValue), which only macos takes; save the install with --save CHILDLAYER, then start LAYER --tweak TWEAK") }
            guard install == nil || user != nil else { throw CLIError.usage("--tweak with --install macos needs --user and --accept-license: the helper runs tweaks, and only an account lets terrarium install it") }
        }
        let target = try LayerStore.target(reference)
        // A layer carries its own disk and helper, and needs no image or recipe.
        if case .layer(let bundle) = target {
            guard recipe == nil else { throw CLIError.usage("a layer boots by itself: no --install or --provision") }
            let manifest = try LayerManifest.read(bundle)
            let tweaks = try Tweaks.resolve(tweakNames, for: manifest.guest).map(\.fullName)
            return BootRequest(layer: bundle, manifest: manifest, save: continues ? .continues(bundle) : save, resources: resources, tweaks: tweaks)
        }
        guard case .image(let image) = target else { throw CLIError.failure("no stored image or layer '\(reference)'") }
        guard !isQcow2(image.url) else {
            throw CLIError.failure("\(image.name) is a qcow2 image, which cannot boot; remove it with rmi and pull a raw image")
        }
        if let kind = Store.installer(image), install?.rawValue != kind {
            throw CLIError.usage(installerAdvice(image.name, kind))
        }
        // An image is a live Linux image (Windows and macOS need `--install`); a macOS install's tweaks run on the guest it makes.
        let tweaks = try Tweaks.resolve(tweakNames, for: install == .macos ? .macos : .linux).map(\.fullName)
        return BootRequest(image: image, save: save, recipe: recipe, resources: resources, user: user, password: password, diskGB: diskGB, acceptLicense: accept, tweaks: tweaks)
    }

    /// Checks, before anything starts, that the layer a VM will save can be saved, and reserves nothing: the VM's process does.
    static func checkSave(_ request: BootRequest) throws {
        for join in request.networks { try Networks.checkKey(join.name, key: join.key) }
        guard let target = request.save.target else { return }
        try Owner.checkSaveTarget(target, startedFrom: request.save.keepsDelta ? request.layer : nil)
        guard LayerLock.isFree(target) else {
            throw CLIError.failure("\(target.lastPathComponent) is already the target of another VM or squash: wait for it to finish, or name another layer")
        }
    }

    /// Why an installer image cannot be booted as it is, and how to install it.
    static func installerAdvice(_ name: String, _ kind: String) -> String {
        switch kind {
        case "macos":
            return "\(name) is a macOS restore image, which only --install macos boots; to create an account, add --user USERNAME --accept-license (--accept-license is your agreement to Apple's license, given per install)"
        default:
            return "\(name) is a Windows installer, which only --install windows boots (booted alone it shows a black screen); add --accept-license, your agreement to Microsoft's license, given per install: without it Setup stops at the license page"
        }
    }

    /// Runs the VM in this process, in a window, until it stops.
    static func run(_ inv: Invocation) throws -> Never {
        var request = try prepare(inv)
        try checkSave(request)
        guard let makeUI = Backend.windowFactory else { throw CLIError.failure("this build has no window to show") }
        // `--password -` reads the password here, once the rest is checked, in this process, so no argument of any process
        // holds it.
        if request.password == "-" {
            let password = try passwordFromInput()
            try checkPassword(password)
            if request.recipe == .provision(.nocloud) { try checkTypable(password) }
            request.password = password
        }
        Owner.serve(id: try Runtime.newID(), request: request, makeUI: makeUI)
    }

    static func checkPassword(_ password: String) throws {
        guard !password.isEmpty else { throw CLIError.usage("--password must not be empty") }
        // A newline would end it early for `chpasswd` and `sudo -S`, and other control characters are no better.
        guard !password.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw CLIError.usage("--password must not contain control characters")
        }
    }

    /// The nocloud recipe types the password over VNC, so it must be US keyboard characters.
    static func checkTypable(_ password: String) throws {
        do { _ = try Input.text(password) } catch { throw CLIError.usage("--password with --provision nocloud must be US keyboard characters, which are typed at the console") }
    }

    /// One line from standard input; on a terminal, a prompt without echo. `readpassphrase(3)`, unlike `getpass(3)`, takes
    /// a buffer of any size, so a line that fills it can be refused instead of cut.
    private static func passwordFromInput() throws -> String {
        let line: String?
        if isatty(STDIN_FILENO) != 0 {
            var buffer = [CChar](repeating: 0, count: 4096)
            guard readpassphrase("Password: ", &buffer, buffer.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) != nil else {
                throw CLIError.usage("--password -: cannot read the password")
            }
            guard strlen(buffer) < buffer.count - 1 else { throw CLIError.usage("--password -: the password is too long") }
            line = String(cString: buffer)
        } else {
            line = readLine(strippingNewline: true)
        }
        guard let line else { throw CLIError.usage("--password -: no password on standard input") }
        return line
    }

    /// The detached owner process that `start` spawns. Arguments: `__serve ID IMAGE|- RECIPE|- MEMORY|- CPUS|- given|- accept|- USERNAME|- TWEAKS|- DISK|- LAYER|- keep|- SAVE|- BY NETWORKS|- DENSITY`,
    /// `given` meaning the caller's password is in `vms/ID/given-password`; the tweaks separated by commas; LAYER is the layer's path, `keep` is `--clone` or `--continue`, SAVE is the layer
    /// to save when the VM stops, BY is `--by`, NETWORKS the networks to join, `NAME:KEY` separated by commas, and DENSITY `standard` or
    /// `retina`.
    public static func serve(_ args: [String]) throws -> Never {
        guard args.count >= 17, let density = DisplayDensity(rawValue: args[16]) else {
            throw CLIError.usage("__serve takes ID IMAGE RECIPE MEMORY CPUS PASSWORD ACCEPT USERNAME TWEAKS DISK LAYER KEEP SAVE BY NETWORKS DENSITY")
        }
        let image = args[2] == "-" ? nil : try Store.resolve(args[2])
        let layer = args[11] == "-" ? nil : URL(fileURLWithPath: args[11])
        // `start` always says what becomes of the work, so a VM with no target was asked to discard it.
        let target = args[13] == "-" ? nil : URL(fileURLWithPath: args[13])
        let save: SaveChoice = switch (args[12] == "keep", target) {
        case (_, nil): .ephemeral
        case (true, let target?): target.standardizedFileURL == layer?.standardizedFileURL ? .continues(target) : .sibling(target)
        case (false, let target?): .child(target)
        }
        var request = BootRequest(
            image: image, layer: layer, manifest: try layer.map(LayerManifest.read), save: save,
            recipe: Recipe(encoded: args[3]), resources: Resources(memoryMB: Int(args[4]), cpus: Int(args[5]), density: density),
            user: args[8] == "-" ? nil : args[8],
            password: args[6] == "given" ? try takeGivenPassword(args[1]) : nil,
            diskGB: Int(args[10]),
            acceptLicense: args[7] == "accept",
            tweaks: args[9] == "-" ? [] : args[9].split(separator: ",").map(String.init), by: args[14])
        request.networks = args[15] == "-" ? [] : args[15].split(separator: ",").compactMap {
            let parts = $0.split(separator: ":", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        Owner.serve(id: args[1], request: request, makeUI: nil)
    }

    /// The file through which `start` hands the caller's password to the VM's process: an argument would show in `/bin/ps`
    /// to every account on the Mac.
    private static func givenPasswordFile(_ id: String) -> URL { Runtime.dir(id).appendingPathComponent("given-password") }

    /// Writes the caller's password for the VM's process, readable by this account alone (in a 0700 directory, too).
    private static func givePassword(_ password: String, to id: String) throws {
        let fd = open(givenPasswordFile(id).path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CLIError.failure("cannot pass the password to the VM's process: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        let bytes = Array(password.utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else { throw CLIError.failure("cannot pass the password to the VM's process") }
    }

    /// Reads the password `start` gave, and removes its file, so it is kept only in memory.
    private static func takeGivenPassword(_ id: String) throws -> String {
        let file = givenPasswordFile(id)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let password = try? String(contentsOf: file, encoding: .utf8), !password.isEmpty else {
            throw CLIError.failure("the password start gave is missing")
        }
        return password
    }

    /// The account a VM's recipe made and the random password it generated (kept in `vms/<id>/`, read from there while the VM
    /// runs); nil when the password was the caller's or no recipe made one. `inv` is the `start` that began it.
    public static func credentials(of id: String, _ inv: Invocation) -> (user: String, password: String)? {
        let accounts = ["alpine": "root", "nocloud": "root", "windows": inv.values["user"] ?? Recipe.defaultUser, "macos": inv.values["user"] ?? ""]
        for (name, user) in accounts where !user.isEmpty {
            let file = Runtime.dir(id).appendingPathComponent("\(name)-password")
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            return (user, text.trimmingCharacters(in: .newlines))
        }
        return nil
    }

    /// Starts a detached owner process and returns the VM's ID once the VM is running.
    /// `progress` receives the owner's notes as they are written (default: the terminal's standard error).
    public static func start(_ inv: Invocation, progress: ((String) -> Void)? = nil) throws -> String {
        guard inv.values["password"] != "-" else { throw CLIError.usage("--password - reads the password from standard input, for run only") }
        let request = try prepare(inv)
        let recipe = request.recipe
        // A headless VM nobody can ask must say what becomes of its work.
        guard request.save != .unsaid else {
            throw CLIError.usage("start needs to know what becomes of the VM's work: --ephemeral, --save CHILDLAYER, --clone SIBLINGLAYER, or --continue")
        }
        // Checked now, so a bad target fails before an install starts, as in `run`.
        try checkSave(request)
        func say(_ text: String) {
            if let progress { progress(text + "\n") } else { FileHandle.standardError.write(Data((text + "\n").utf8)) }
        }
        let id = try Runtime.newID()
        let log = Runtime.dir(id).appendingPathComponent("serve.log")
        if let password = request.password { try givePassword(password, to: id) }
        var arguments: [String] = ["__serve", id, request.image?.name ?? "-", recipe?.encoded ?? "-"]
        arguments += [request.resources.memoryMB.map(String.init) ?? "-", request.resources.cpus.map(String.init) ?? "-"]
        arguments += [request.password == nil ? "-" : "given", request.acceptLicense ? "accept" : "-", request.user ?? "-"]
        arguments += [request.tweaks.isEmpty ? "-" : request.tweaks.joined(separator: ","), request.diskGB.map(String.init) ?? "-"]
        arguments += [request.layer?.path ?? "-", request.save.keepsDelta ? "keep" : "-", request.save.target?.path ?? "-", request.by]
        arguments.append(request.networks.isEmpty ? "-" : request.networks.map { "\($0.name):\($0.key)" }.joined(separator: ","))
        arguments.append(request.resources.density.rawValue)
        let pid = try spawnDetached(arguments, log: log)

        // A Windows install downloads drivers and builds media the first time, which takes minutes. Until `start` returns,
        // the owner is this process's child and is told dead only by reaping it, so its PID cannot be another's meanwhile.
        func ownerEnded() -> Bool {
            var status: Int32 = 0
            return waitpid(pid, &status, WNOHANG) == pid
        }
        // Tweaks wait for the helper, which a booting guest takes minutes to start.
        let limit = recipe == .install(.windows) || recipe == .install(.macos) ? 12_000 : request.tweaks.isEmpty ? 600 : 7_000
        var offset = 0
        var seen = ""
        for _ in 0..<limit {
            if let info = Runtime.read(id), info.state.started {
                // Notes written just before the state changed (an account's password, say) are still unread.
                usleep(300_000)
                if let output = try? Data(contentsOf: log), output.count > offset {
                    let fresh = Data(output[offset...])
                    if let progress { progress(String(decoding: fresh, as: UTF8.self)) } else { FileHandle.standardError.write(fresh) }
                }
                // A guest that stops itself at once (firmware finds nothing to boot) is a failure, not a VM that vanishes.
                for _ in 0..<15 {
                    usleep(100_000)
                    if ownerEnded() || Runtime.read(id) == nil {
                        Runtime.remove(id)
                        throw CLIError.failure("the guest stopped itself within two seconds of starting (is the image bootable?)")
                    }
                }
                // A parent that stays alive (the MCP server) must reap the owner when it exits, or it lingers as a zombie,
                // which `kill(pid, 0)` still reports as alive. A short-lived `start` exits first and launchd adopts the owner.
                // The wait lasts as long as the VM, so it gets a thread of its own rather than one of the global queue's.
                Thread.detachNewThread {
                    var status: Int32 = 0
                    waitpid(pid, &status, 0)
                }
                return id
            }
            // Show the owner's progress notes as they are written.
            if let output = try? Data(contentsOf: log), output.count > offset {
                let fresh = output[offset...]
                seen = String(decoding: output, as: UTF8.self)
                if let progress { progress(String(decoding: fresh, as: UTF8.self)) } else { FileHandle.standardError.write(Data(fresh)) }
                offset = output.count
            }
            if ownerEnded() {
                // The owner removes its directory (and this log) when it fails, so the last text read is what there is.
                let output = (try? String(contentsOf: log, encoding: .utf8)) ?? seen
                let lines = output.split(separator: "\n").map(String.init)
                // An owner that failed before its log was read leaves why in its record of how it ended.
                let recorded = Runtime.deceased().first { $0.id == id }.map { "terrarium: " + $0.reason }
                let last = lines.last ?? recorded ?? "the VM's process exited"
                Runtime.remove(id)
                // A caller that is shown the notes as they come (the terminal) needs only the last line; one that gets them
                // separately (a progress callback) needs a failed tweak's output with the line that says it failed.
                let tweakLines = lines.reversed().prefix { $0.hasPrefix("terrarium: tweak ") }.reversed()
                if progress != nil, tweakLines.count > 1 { throw CLIError.failure(tweakLines.map { String($0.dropFirst(11)) }.joined(separator: "\n")) }
                throw CLIError.failure(last.hasPrefix("terrarium: ") ? String(last.dropFirst(11)) : last)
            }
            usleep(100_000)
        }
        // The owner is told to stop and given ten seconds, then killed; its directory goes only once it has.
        kill(pid, SIGTERM)
        var ended = false
        for _ in 0..<100 where !ended {
            usleep(100_000)
            ended = ownerEnded()
        }
        if !ended {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
        }
        Runtime.remove(id)
        throw CLIError.failure("the VM did not start in time")
    }

    /// Saves a VM's delta as a layer, now or when it stops; returns the layer's path.
    static func commit(_ inv: Invocation) throws -> String {
        let info = try Runtime.resolve(inv.values["vm"]!)
        let given = [inv.values["layer"], inv.values["save"], inv.values["clone"]].compactMap { $0 }
        let continues = inv.flags.contains("continue"), ephemeral = inv.flags.contains("ephemeral")
        guard given.count + (continues ? 1 : 0) + (ephemeral ? 1 : 0) == 1 else {
            throw CLIError.usage("commit needs exactly one of LAYER, --save CHILDLAYER, --clone SIBLINGLAYER, --continue, and --ephemeral")
        }
        if ephemeral && inv.flags.contains("on-stop") { throw CLIError.usage("--ephemeral applies when the VM stops: it takes no --on-stop") }
        var request: [String: Any] = ["verb": "commit", "onStop": inv.flags.contains("on-stop")]
        if let layer = given.first { request["path"] = LayerStore.location(layer).path }
        if inv.values["save"] != nil { request["mode"] = "save" }
        if inv.values["clone"] != nil { request["mode"] = "clone" }
        if continues { request["mode"] = "continue" }
        if ephemeral { request["mode"] = "ephemeral" }
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        // A commit clones the layer's files, which can take minutes across volumes: wait for it.
        return String(decoding: try controlRequest(Runtime.socketPath(info.id), line, timeout: 0), as: UTF8.self)
    }

    static func stop(_ reference: String) throws -> String {
        let info = try Runtime.resolve(reference)
        // The reply waits for a scheduled commit, which can take minutes to copy; a VM that does not answer is sent SIGTERM,
        // which stops it as `stop` does, so a scheduled commit is waited for then too.
        let answer = try? controlExchange(Runtime.socketPath(info.id), #"{"verb":"stop"}"#, timeout: 0)
        if answer == nil { kill(info.pid, SIGTERM) }
        var waited = 0
        while processIsAlive(info.pid) {
            guard waited < 100 || Runtime.read(info.id)?.saveTo != nil else { throw CLIError.failure("VM \(info.id) did not stop") }
            usleep(100_000)
            waited += 1
        }
        if case .failure(let error) = answer { throw error }
        return info.id
    }
}
