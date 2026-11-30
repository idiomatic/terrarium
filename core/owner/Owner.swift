import DiskImageKit
import Foundation
import Virtualization

/// What a front-end shows of an owner: a window, say. The owner calls these on the main queue.
public protocol OwnerUI: AnyObject {
    /// The VM exists and is about to start: show it.
    func show()
    /// The owner's state, a scheduled commit, or a transient status changed.
    func stateChanged()
    /// The VM was replaced by a new one over the same files (a Windows reset, the end of a macOS install).
    func vmReplaced()
    /// The guest's display changed size, in pixels.
    func guestSizeChanged(_ size: CGSize)
    /// Runs the front-end's event loop; the owner exits by itself once the VM has stopped.
    func runLoop() -> Never
}

/// Makes the front-end for an owner; `run` needs one.
public typealias OwnerUIFactory = (Owner) -> OwnerUI

/// The process that owns a running VM: boots it, serves its control socket, and removes its state when it stops.
/// It has no windows of its own; a front-end attaches through `OwnerUI`.
public final class Owner: NSObject, VZVirtualMachineDelegate {
    /// The chain depth (files, the layer's own delta included) past which starting a layer notes that squashing would help.
    static let deepChain = 32
    public let id: String
    public let directory: URL
    /// Whether a front-end shows the VM (`run`) rather than the VM running hidden (`start`).
    public let windowed: Bool
    var ui: OwnerUI?
    /// When the last `click`, `move`, `type`, or `key` finished, which a `shot` lets settle.
    var lastInput = Date.distantPast
    static let settleTime: TimeInterval = 1
    /// Why the VM ended, as `ps --deceased` tells it: set where the end is known, else the last note says.
    var endReason: String?
    /// Where a scheduled commit saved the VM, if it did.
    var savedTo: String?
    /// The helper instance that `wait` last found, which `wait --reboot` waits to see replaced.
    var helperBaseline = ""
    var info: Runtime.Info { didSet { DispatchQueue.main.async { [self] in ui?.stateChanged() } } }
    public internal(set) var vm: VZVirtualMachine!
    var control: ControlServer?
    var vnc: PrivateVNC?
    public internal(set) var stopping = false
    /// The VM's delta as it was when the VM started or was last committed.
    var committedStamp: LayerStamp?
    /// Whether a commit is copying the layer, and the reply of a stop that waits for it to finish.
    public internal(set) var committing = false
    var stopAfterCommit: ((Data) -> Void)?
    /// A stop waits for the guest to write its disk when a save is scheduled; stops asked for meanwhile get their answer after.
    var flushing = false
    var flushed = false
    var stopAfterFlush: ((Data) -> Void)?
    /// Stops asked for once the VM is already stopping, answered with the first.
    var laterStops: [(Data) -> Void] = []
    /// Why a scheduled save failed, which `stop` is answered with.
    var saveFailure: String?
    var signals: [DispatchSourceSignal] = []
    /// Where to commit (the layer's bundle) once the VM has stopped.
    public internal(set) var saveOnStop: URL? {
        didSet {
            // `layers` lists the layer as pending while the VM runs.
            info.saveTo = saveOnStop?.path
            info.saveParent = saveOnStop == nil ? nil : plan.chain.last?.id
            try? Runtime.write(info)
            DispatchQueue.main.async { [self] in ui?.stateChanged() }
        }
    }
    /// Schedules the save made when the VM stops, or cancels it (nil); a name reserved at the start is released once the
    /// save no longer goes there, so another VM may take it.
    public func scheduleSave(_ target: URL?) {
        saveOnStop = target
        if let held = targetLock, held.target.standardizedFileURL != target?.standardizedFileURL {
            LayerLock.release(held.fd, held.target)
            targetLock = nil
        }
    }

    /// A status a front-end shows in place of the state, such as while committing.
    public internal(set) var transient: String? { didSet { DispatchQueue.main.async { [self] in ui?.stateChanged() } } }
    var plan = Plan()
    var disk: (any StackedImage)?
    /// The guest's network MAC address, which names its lease in the host's DHCP leases.
    var guestMAC: String?
    var baseURL: URL!
    /// How many times a Windows guest has reset and been restarted.
    var resets = 0
    /// Whether the thread that follows the guest's display size is running.
    var sizeWatching = false
    /// The pending report of the guest's size to `info`; a newer size replaces it.
    var reportWork: DispatchWorkItem?
    /// When the VM last started: a guest passes through firmware modes soon after.
    public internal(set) var vmStartedAt = Date()
    /// The guest display's size in pixels as configured, before the guest changes it: 2560x1600 with `--retina`.
    public var configuredDisplaySize: CGSize { CGSize(width: resources.density.width, height: resources.density.height) }
    /// The recording of the display, if one is running (see `record`), and whether one is starting.
    var recording: Recorder?
    var recordingStarts = false

    let resources: Resources
    let user: String?
    let password: String?
    let acceptLicense: Bool
    let diskGB: Int?
    let commitOnStop: URL?
    /// The `id` of the layer the VM started from, which a save that replaces it must still find; nil for an image.
    var startedID: String?
    /// What the layer records as the image it came from: the installer's name.
    let provenance: String
    /// The recipe the VM was started with, if any.
    let recipe: Recipe?
    /// The reservation of the layer this VM will save (see `LayerLock`), held until the process ends.
    var targetLock: (fd: Int32, target: URL)?
    /// The tweaks still to run once the helper answers (`<os>/<name>`), the first being the one running.
    var pendingTweaks: [String]
    /// Whether terrarium put a helper in the guest (a provisioned image, an installed guest, or a macOS install once its
    /// helper is in), so `ps` says `booting` until it answers and a save asks it to write the disk first.
    var helperExpected: Bool
    /// Whether a thread is waiting for the helper to answer.
    var helperWatching = false

    private init(id: String, request: BootRequest, windowed: Bool) {
        self.id = id
        self.directory = Runtime.dir(id)
        self.windowed = windowed
        self.resources = request.resources
        self.user = request.user
        self.password = request.password
        self.acceptLicense = request.acceptLicense
        self.diskGB = request.diskGB
        self.commitOnStop = request.save.target
        self.pendingTweaks = request.tweaks
        self.startedID = request.manifest?.id
        self.provenance = request.manifest?.installer ?? request.image?.name ?? "-"
        self.recipe = request.recipe
        self.helperExpected = request.layer != nil || request.recipe.map { !$0.isInstall } ?? false
        self.info = Runtime.Info(
            id: id, pid: getpid(), image: request.startedFrom, recipe: request.recipe?.encoded,
            windowed: windowed, state: .starting, started: Date(), by: request.by)
    }

    /// Boots the VM and never returns: runs until the VM stops. `run` calls this with a front-end (`makeUI`); `start`'s
    /// detached child without.
    static func serve(id: String, request: BootRequest, makeUI: OwnerUIFactory?) -> Never {
        let owner = Owner(id: id, request: request, windowed: makeUI != nil)
        do {
            try owner.boot(request, makeUI: makeUI)
        } catch {
            let message = (error as? CLIError)?.message ?? "\(error)"
            note("terrarium: \(message)")
            // Recorded before the directory goes, so `start` can say why after its log is gone.
            Runtime.bury(owner.info, status: 1, reason: message)
            Runtime.remove(id)
            if let targetLock = owner.targetLock { LayerLock.release(targetLock.fd, targetLock.target) }
            exit(1)
        }
        if let ui = owner.ui { ui.runLoop() }
        dispatchMain()
    }

    func boot(_ request: BootRequest, makeUI: OwnerUIFactory?) throws {
        // Signals are handled from the start, off the main queue, which building media can hold for minutes: until the VM
        // exists, a signal removes the VM's directory and exits (attached media are ejected by the next startup's sweep).
        signal(SIGPIPE, SIG_IGN)
        let booted = NSLock()
        var ready = false
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [unowned self] in
                booted.lock()
                let running = ready
                booted.unlock()
                if running {
                    DispatchQueue.main.async { [self] in stopAndExit(reply: nil) }
                } else {
                    note("terrarium: stopped before the VM started")
                    Runtime.remove(id)
                    exit(1)
                }
            }
            source.resume()
            signals.append(source)
        }
        defer {
            booted.lock()
            ready = vm != nil
            booted.unlock()
        }
        info.state = .preparing
        try Runtime.write(info)
        if var manifest = request.manifest, let layer = request.layer {
            // The manifest and the files are one snapshot, so a layer replaced meanwhile does not mix its old and new.
            var bundle = layer
            if let snapshot = LayerManifest.snapshot(layer, in: directory) {
                bundle = snapshot
                manifest = try LayerManifest.read(snapshot)
                startedID = manifest.id
            }
            plan = try manifest.plan(bundle: bundle, keepDelta: request.save.keepsDelta, in: directory)
            plan.source = layer
            plan.identity = bundle
            // Each layer adds a little to every uncached read; past this, squashing the chain is worth suggesting.
            if manifest.chain.count + 1 > Self.deepChain {
                note("terrarium: \(layer.deletingPathExtension().lastPathComponent) is \(manifest.chain.count + 1) layers deep; squash it to read faster")
            }
        } else if let recipe = request.recipe, let image = request.image {
            plan = try recipe.plan(image: image, user: user, password: password, acceptLicense: acceptLicense, diskGB: diskGB, in: directory)
        }
        // A VM that is not an install starts a chain at its image.
        if request.layer == nil, request.recipe?.isInstall != true, let image = request.image {
            plan.chain = [ChainFile(id: image.name, url: image.url, isImage: true)]
        }
        info.guest = guestOS
        if let target = commitOnStop {
            try checkSaveTarget(target)
            targetLock = (try LayerLock.acquire(target), target)
            saveOnStop = target
            note("the layer will be saved to \(target.path) when the VM stops")
        }
        guard let base = plan.baseDisk ?? request.image?.url else { throw CLIError.failure("no disk to boot") }
        baseURL = base
        let disk = try openDisk(base: baseURL, chain: plan.layerURLs, keepDelta: plan.keepDelta, source: plan.identity ?? plan.source, directory: directory)
        self.disk = disk
        committedStamp = layerStamp()
        // Joined before the configuration is made, which attaches a NIC to each; a KEY another VM holds fails the start.
        for join in request.networks {
            plan.networks.append(try Networks.join(join.name, key: join.key, vm: id))
        }
        let configuration = try makeConfiguration(disk: disk, directory: directory, plan: plan, resources: resources)
        guestMAC = macAddress(of: configuration)
        recordNetworks()
        watchNetworks()
        vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        info.state = .starting
        control = try ControlServer(path: Runtime.socketPath(id)) { [unowned self] request, reply in
            handle(request, reply)
        }
        if let makeUI {
            ui = makeUI(self)
            ui?.show()
        }
        if let restore = plan.mac?.restoreImage {
            installMacOS(from: restore) { [self] in startVM(first: true) }
        } else {
            startVM(first: true)
        }
    }

    func startVM(first: Bool) {
        let started: (Result<Void, Error>) -> Void = { [self] result in
            switch result {
            case .success:
                vnc = PrivateVNC(vm)
                trackGuestSize()
                // Tweaks run first; the VM counts as running once they have succeeded, and, when it has a helper, once that answers.
                let waitsForHelper = pendingTweaks.isEmpty && helperExpected
                info.state = !pendingTweaks.isEmpty ? .tweaking(nil) : waitsForHelper ? .booting : .running
                vmStartedAt = Date()
                try? Runtime.write(info)
                if waitsForHelper { watchHelper() }
                if first {
                    if windowed {
                        print(id)
                        fflush(stdout)
                    }
                    runScript()
                    runExpect()
                    // A macOS install's tweaks wait for its helper to be installed; a failed install fails them at once.
                    if plan.mac?.account != nil {
                        installHelperInBackground { [self] error in
                            guard let error else { return runPendingTweaks() }
                            guard !pendingTweaks.isEmpty, !stopping else { return }
                            failAndExit(["terrarium: tweak \(pendingTweaks[0]) failed (the helper was not installed: \(error))"])
                        }
                    } else {
                        runPendingTweaks()
                    }
                }
            case .failure(let error):
                note("terrarium: cannot start the VM: \(error.localizedDescription)")
                finish(1)
            }
        }
        if plan.kind == .macos { startMacOS(first: first, then: started) } else { vm.start(completionHandler: started) }
    }

    /// Reads the screen every two seconds and types each of the recipe's answers once its prompt shows, until the last is typed
    /// or seven minutes have passed. Runs once, in the background.
    func runExpect() {
        let steps = plan.expect
        guard !steps.isEmpty else { return }
        DispatchQueue.global().async { [self] in
            let deadline = Date().addingTimeInterval(420)
            var next = 0
            while next < steps.count, Date() < deadline {
                Thread.sleep(forTimeInterval: 2)
                let (port, stopped) = DispatchQueue.main.sync { (vnc?.port, stopping) }
                guard !stopped else { return }
                guard let port, let png = try? Display.perform(.shot, port: port) else { continue }
                let screen = ScreenText.read(png: png)
                // An optional prompt that the guest never showed is passed once a later one is on the screen.
                var index = next
                while index < steps.count, !ScreenText.shows(steps[index].text, in: screen), steps[index].optional { index += 1 }
                guard index < steps.count, ScreenText.shows(steps[index].text, in: screen) else { continue }
                switch steps[index].action {
                case .chord(let chord): _ = try? Display.perform(.key(chord, .tap), port: port)
                case .text(let text): _ = try? Display.perform(.type(text, interval: nil), port: port)
                }
                next = index + 1
                Thread.sleep(forTimeInterval: steps[index].settle)
            }
            if next < steps.count, !DispatchQueue.main.sync(execute: { stopping }) {
                note("terrarium: the console never showed \"\(steps[next].text)\"; the recipe's dialogue stopped there")
            }
        }
    }

    /// Types the recipe's keys over VNC, each at its time after the VM started. Runs once, in the background.
    func runScript() {
        let steps = plan.script
        guard !steps.isEmpty else { return }
        let begin = Date()
        DispatchQueue.global().async { [self] in
            for step in steps {
                let wait = step.at - Date().timeIntervalSince(begin)
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                var port: UInt16?
                for _ in 0..<20 where port == nil {
                    port = DispatchQueue.main.sync { vnc?.port }
                    if port == nil { Thread.sleep(forTimeInterval: 0.5) }
                }
                guard let port, !DispatchQueue.main.sync(execute: { stopping }) else { return }
                switch step.action {
                case .chord(let chord): _ = try? Display.perform(.key(chord, .tap), port: port)
                case .text(let text): _ = try? Display.perform(.type(text, interval: nil), port: port)
                }
            }
        }
    }

    /// A Windows guest's reset stops the VM with an error; start the guest again on the same disk, firmware variables, and media.
    func restart() {
        do {
            note("the Windows guest reset; restarting it")
            try replaceVM()
            info.state = .starting
            startVM(first: false)
        } catch {
            note("terrarium: cannot restart the VM: \((error as? CLIError)?.message ?? "\(error)")")
            finish(1)
        }
    }

    /// A new VM over the same files, for after the old one is finished with: a Windows guest that reset, or a macOS install.
    func replaceVM() throws {
        // The VNC server holds the old VM; stop it first, or the old VM stays alive and the new one cannot start.
        vnc?.stop()
        vnc = nil
        // The restarted guest has nothing held, so a held button is not pressed again by the next pointer event.
        Display.releaseAll()
        vm = nil
        // A new stack over the same files: the old VM's attachment may still hold the previous one.
        disk = nil
        let fresh = try reopenDisk(base: baseURL, chain: plan.layerURLs, directory: directory)
        disk = fresh
        let configuration = try makeConfiguration(disk: fresh, directory: directory, plan: plan, resources: resources)
        // The new NAT device has a new MAC address, which names the guest's lease; the named networks' keep theirs.
        guestMAC = macAddress(of: configuration)
        recordNetworks()
        vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        DispatchQueue.main.async { [self] in ui?.vmReplaced() }
    }

    /// Requests are one JSON object per line, `{"verb": ..., ...}`, parsed into an `OwnerRequest` before anything is done.
    func handle(_ line: String, _ reply: Reply) {
        let request: OwnerRequest
        do {
            request = try OwnerRequest(line)
        } catch {
            return reply(failed(error.message))
        }
        switch request {
        case .stop:
            stopAndExit(reply: reply.callAsFunction)
        case .exec(let argv):
            guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return reply(failed("the VM has no vsock device")) }
            device.__connect(toPort: HelperProtocol.port) { connection, _ in
                guard let connection else {
                    return reply(failed("the guest's helper is not reachable (vsock port \(HelperProtocol.port)); is it running?"))
                }
                DispatchQueue.global().async { HelperProtocol.relayExec(argv, over: connection, to: reply) }
            }
        case .helper(let query):
            guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return reply(failed("the VM has no vsock device")) }
            device.__connect(toPort: HelperProtocol.port) { connection, _ in
                guard let connection else { return reply(failed("the guest's helper does not answer yet")) }
                DispatchQueue.global().async {
                    guard let instance = HelperProtocol.instance(over: connection) else {
                        return reply(failed("the guest's helper does not answer yet"))
                    }
                    DispatchQueue.main.async {
                        switch query {
                        case .instance:
                            reply(ok(Data(instance.utf8)))
                        case .remember:
                            // Held as the instance `wait --reboot` waits to see replaced.
                            self.helperBaseline = instance
                            reply(ok(Data(instance.utf8)))
                        case .baseline:
                            reply(ok(Data("\(instance)\n\(self.helperBaseline)".utf8)))
                        }
                    }
                }
            }
        case .put(let path, let mode):
            var message: [String: Any] = ["path": path]
            if let mode { message["mode"] = mode }
            relayFile(message, reply) { HelperProtocol.relayPut($0, over: $1, to: reply) }
        case .get(let path):
            relayFile(["path": path], reply) { HelperProtocol.relayGet($0, over: $1, to: reply) }
        case .resize(let width, let height):
            guard let display = vm.graphicsDevices.first?.displays.first else { return reply(failed("the VM has no display to resize")) }
            do {
                try display.reconfigure(sizeInPixels: CGSize(width: width, height: height))
                reply(ok())
            } catch {
                reply(failed("the display cannot be resized: \(error.localizedDescription)"))
            }
        case .recordStart(let start):
            startRecording(start, reply)
        case .recordStop:
            stopRecording(reply)
        case .tweak(let name):
            runTweak(name, reply)
        case .clipboardGet:
            getClipboard { result in
                switch result {
                case .success(let text): reply(ok(Data(text.utf8)))
                case .failure(let error): reply(failed(error.message))
                }
            }
        case .clipboardSet(let text):
            setClipboard(text, typing: true) { result in
                switch result {
                case .success(.typed): reply(ok(Data("typed".utf8)))
                case .success(.helper): reply(ok())
                case .failure(let error): reply(failed(error.message))
                }
            }
        case .commit(let mode, let path, let onStop):
            commit(mode: mode, path: path, onStop: onStop, reply)
        case .info:
            reply(ok(Data("\(info.id) \(info.state)".utf8)))
        case .logs:
            reply(ok((try? Data(contentsOf: directory.appendingPathComponent("console.log"))) ?? Data()))
        case .display(let display):
            guard let port = vnc?.port else { return reply(failed("the VM's display is not ready")) }
            // A guest redraws seconds after an input: a screenshot waits until a second has passed since the last one.
            let isShot = if case .shot = display { true } else { false }
            let settle = isShot ? max(0, Owner.settleTime - Date().timeIntervalSince(lastInput)) : 0
            if !isShot { lastInput = Date() }
            DispatchQueue.global().async { [self] in
                if settle > 0 { Thread.sleep(forTimeInterval: settle) }
                defer { if !isShot { DispatchQueue.main.async { self.lastInput = Date() } } }
                do {
                    reply(ok(try Display.perform(display, port: port)))
                } catch {
                    reply(failed((error as? CLIError)?.message ?? "\(error)"))
                }
            }
        }
    }

    /// Passes a `put` or `get` to the guest's helper: MESSAGE is its request, and `relay` moves the file.
    private func relayFile(_ message: [String: Any], _ reply: Reply, relay: @escaping (Data, VZVirtioSocketConnection) -> Void) {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return reply(failed("the VM has no vsock device")) }
        let request = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        device.__connect(toPort: HelperProtocol.port) { connection, _ in
            guard let connection else {
                return reply(failed("the guest's helper is not reachable (vsock port \(HelperProtocol.port)); is it running?"))
            }
            DispatchQueue.global().async { relay(request, connection) }
        }
    }

    /// A `commit` request: MODE as the start options' words (nil, the shorthand), PATH the target, and ON_STOP to save when
    /// the VM stops rather than now.
    private func commit(mode: CommitMode?, path: String?, onStop: Bool, _ reply: Reply) {
        let kept = plan.keepDelta != nil
        switch mode {
        case .ephemeral:
            // Cancels a save scheduled at start or by an earlier commit; the VM's work is discarded when it stops.
            scheduleSave(nil)
            return reply(ok(Data("the VM's work will be discarded when it stops".utf8)))
        case .save where kept:
            return reply(failed("this VM started with --clone or --continue, so its delta already holds the layer's changes: use --clone or --continue, or the shorthand"))
        case .clone where !kept, .continue where !kept:
            return reply(failed("this VM did not start with --clone or --continue, so its delta lacks the layer's changes: it can be saved as a child (--save), not as \(mode!.rawValue)"))
        case .save, .clone, .continue, nil: break
        }
        let named = mode == .continue ? plan.source?.path : path
        guard let named else { return reply(failed("commit needs a layer")) }
        let target = URL(fileURLWithPath: named)
        if onStop {
            do {
                try checkSaveTarget(target)
                scheduleSave(target)
                reply(ok(Data(target.path.utf8)))
            } catch {
                reply(failed((error as? CLIError)?.message ?? "\(error)"))
            }
        } else if mode == .continue, continuesUnchanged(target) {
            reply(ok(Data("\(target.path)\nunchanged: the VM has written nothing since it started or was last saved, so the layer was not replaced".utf8)))
        } else {
            saveLayer(to: target) { result in
                switch result {
                case .success(let url): reply(ok(Data(url.path.utf8)))
                case .failure(let error): reply(failed((error as? CLIError)?.message ?? "\(error)"))
                }
            }
        }
    }

    /// What a `commit` request asks for, as its `mode`: the start options' own words.
    enum CommitMode: String {
        case save
        case clone
        case `continue`
        case ephemeral
    }

    public func stopAndExit(reply: ((Data) -> Void)?) {
        guard !stopping else {
            if let reply { laterStops.append(reply) }
            return
        }
        if committing {
            // Every stop asked for meanwhile gets its answer.
            let earlier = stopAfterCommit
            stopAfterCommit = { data in
                earlier?(data)
                reply?(data)
            }
            return
        }
        if flushing {
            let earlier = stopAfterFlush
            stopAfterFlush = { data in
                earlier?(data)
                reply?(data)
            }
            return
        }
        if saveOnStop != nil, !flushed {
            // The layer is saved after the VM stops, so the guest writes out what it holds first.
            flushing = true
            flushed = true
            stopAfterFlush = reply
            flushGuest { [self] in
                flushing = false
                let waiting = stopAfterFlush
                stopAfterFlush = nil
                stopAndExit(reply: waiting)
            }
            return
        }
        stopping = true
        endReason = endReason ?? (reply == nil ? "stopped by a signal, or by closing its window" : "stopped by stop")
        // The reply comes once a scheduled commit is saved, so a stopped VM's `stop` means its commit is done too.
        guard vm.canStop else { finish(0, reply: reply) }
        vm.stop { [self] _ in finish(0, reply: reply) }
    }

    /// Ends the owner once the VM has stopped: saves a scheduled commit, then removes the VM's state. A commit that cannot be
    /// saved, or that would save a VM that stopped with an error or an install that did not finish, is not lost: the VM's
    /// files are moved to `unsaved/<id>/` in the support directory instead.
    func finish(_ code: Int32, reply: ((Data) -> Void)? = nil) -> Never {
        // A recording is written out before anything else: its file is unplayable until it is finished.
        if let recording {
            Display.setRecorder(nil)
            note("terrarium: recorded \(recording.stop())")
            self.recording = nil
        }
        /// Answers a waiting `stop`, then exits.
        func end(_ status: Int32) -> Never {
            var reason = endReason ?? (lastNote.hasPrefix("terrarium: ") ? String(lastNote.dropFirst(11)) : lastNote)
            if status != 0, installFailed { reason = "the install did not finish" }
            if let savedTo { reason += "; saved to \(savedTo)" }
            Runtime.bury(info, status: status, reason: reason.isEmpty ? "ended" : reason)
            if let targetLock { LayerLock.release(targetLock.fd, targetLock.target) }
            // The VM stopped either way; a save that failed is the stop's error, so a caller does not take it as saved.
            let answer = saveFailure.map { failed("the VM stopped, but \($0)") } ?? ok()
            reply?(answer)
            laterStops.forEach { $0(answer) }
            control?.close()
            exit(status)
        }
        let installFailed = code == 0 && !installSucceeded()
        if let target = saveOnStop {
            // The VM has stopped, so the delta is quiescent.
            saveOnStop = nil
            if code != 0 || installFailed {
                saveFailure = "the \(installFailed ? "install did not finish" : "VM stopped with an error"), so the layer was not saved to \(target.path)"
                note("terrarium: " + saveFailure!)
                keepUnsaved()
                end(code == 0 ? 1 : code)
            } else if continuesUnchanged(target) {
                note("the VM wrote nothing, so \(target.path) was not replaced")
            } else {
                do {
                    if layerStamp() == committedStamp { note("the VM wrote nothing, so the layer holds the same changes as what it started from") }
                    let saved = try copyLayer(to: target).path
                    savedTo = saved
                    note("layer saved to \(saved)")
                } catch {
                    saveFailure = "the layer was not saved: \((error as? CLIError)?.message ?? "\(error)")"
                    note("terrarium: cannot save the layer: \((error as? CLIError)?.message ?? "\(error)")")
                    keepUnsaved()
                    end(1)
                }
            }
        }
        Runtime.remove(id)
        end(installFailed ? 1 : code)
    }

    /// Moves the VM's files out of `vms/`, where they would be removed, and says where they are; files that cannot be moved
    /// stay in `vms/<id>/`, marked so that nothing removes them.
    private func keepUnsaved() {
        let kept = Paths.unsaved.appendingPathComponent(id)
        // The clones of the layer's files only hold its blocks.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Plan.pinnedDirectory))
        do {
            try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: directory, to: kept)
            note("terrarium: the VM's files are kept in \(kept.path); remove them when they are no longer needed")
        } catch {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(Runtime.keepMarker).path, contents: nil)
            note("terrarium: cannot move the VM's files to \(kept.path) (\(error.localizedDescription)), so they stay in \(directory.path); remove it when they are no longer needed")
        }
    }

    /// Whether an install left word that it succeeded, read after the VM has stopped; the end of the install's log is shown
    /// when it did not. An install that leaves none, or whose medium cannot be read, counts as succeeded.
    private func installSucceeded() -> Bool {
        switch plan.installCheck {
        case nil:
            // A macOS install is unfinished until the installer's success handler has cleared the restore image.
            guard plan.mac?.restoreImage != nil else { return true }
            note("terrarium: the install did not finish")
            return false
        case .console(let line):
            let log = (try? String(contentsOf: directory.appendingPathComponent("console.log"), encoding: .utf8)) ?? ""
            if log.contains(line) { return true }
            return installFailed(log: log)
        case .file(let media, let marker, let logName):
            // The guest wrote this disk, so it is read in-process, never mounted.
            // `try?` would flatten "no marker" into "unreadable", so the two are told apart here.
            guard let volume = try? FATVolume(image: media), case .success(let found) = Result(catching: { try volume.file(marker) }) else {
                note("terrarium: cannot read the install's result; assuming it finished")
                return true
            }
            if found != nil { return true }
            let log: Data? = try? volume.file(logName)
            return installFailed(log: String(decoding: log ?? Data(), as: UTF8.self))
        }
    }

    private func installFailed(log: String) -> Bool {
        let tail = printable(log.split(whereSeparator: \.isNewline).suffix(15).joined(separator: "\n"))
        note(tail.isEmpty ? "terrarium: the install did not finish, and it left no log" : "terrarium: the install did not finish; the end of its log:\n" + tail)
        return false
    }

    // MARK: VZVirtualMachineDelegate

    public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        if !stopping {
            note("terrarium: the guest stopped itself")
            endReason = "the guest stopped itself (it powered off or halted)"
        }
        finish(0)
    }

    public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        if plan.kind == .windows && !stopping && resets < 10 {
            resets += 1
            note("the VM stopped: \(error)")
            // Let this callback return before the stopped VM is replaced.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in restart() }
            return
        }
        note("terrarium: the VM stopped: \(error.localizedDescription)")
        endReason = "the VM stopped with an error: \(error.localizedDescription)"
        finish(1)
    }
}
