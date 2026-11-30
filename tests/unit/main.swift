import Foundation
@testable import TerrariumCore

// Unit checks of the core's pure helpers, through `@testable import` of `TerrariumCore` (`zig build test`).

var failures = 0

func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> Any = "") {
    print((ok ? "PASS " : "FAIL ") + label + (ok ? "" : "  -> \(detail())"))
    if !ok { failures += 1 }
}

// MARK: DHCP leases

let leases = """
{
    name=old
    ip_address=192.168.64.5
    hw_address=1,a:b:c:d:e:f
    lease=0x1
}
{
    name=other
    ip_address=192.168.64.6
    hw_address=1,1:2:3:4:5:6
    lease=0x2
}
{
    name=new
    ip_address=192.168.64.7
    hw_address=1,a:b:c:d:e:f
    lease=0x3
}
"""
let epoch = Date(timeIntervalSince1970: 0)
check("a lease is found by MAC address, written with leading zeros", Networks.lease(mac: "0a:0b:0c:0d:0e:0f", subnet: nil, text: leases, now: epoch) == "192.168.64.7")
check("the newest lease for a MAC address wins", Networks.lease(mac: "a:b:c:d:e:f", subnet: nil, text: leases, now: epoch) == "192.168.64.7")
check("an unknown MAC address has no lease", Networks.lease(mac: "aa:bb:cc:dd:ee:ff", subnet: nil, text: leases, now: epoch) == nil)
check("an expired lease is not used", Networks.lease(mac: "a:b:c:d:e:f", subnet: nil, text: leases, now: Date(timeIntervalSince1970: 3)) == nil)
check("a lease whose address is not IPv4 is not used", Networks.lease(mac: "a:b:c:d:e:f", subnet: nil, text: leases.replacingOccurrences(of: "192.168.64.7", with: "x -oProxyCommand=y"), now: epoch) == "192.168.64.5")
check("control characters in a guest's text are shown as ?", printable("a\u{1b}]52;c;x\u{07}b\tc\nd") == "a?]52;c;x?b\tc\nd")

// MARK: WIM edition index

func wim(_ xml: String) throws -> URL {
    var body = Data([0xFF, 0xFE]) + xml.data(using: .utf16LittleEndian)!
    var header = Data(count: 208)
    header.replaceSubrange(0..<8, with: Data("MSWIM\0\0\0".utf8))
    func put(_ value: Int, at offset: Int, bytes: Int) {
        for i in 0..<bytes { header[offset + i] = UInt8(value >> (8 * i) & 0xFF) }
    }
    put(body.count, at: 72, bytes: 7)
    header[79] = 0
    put(208, at: 80, bytes: 8)
    put(body.count, at: 88, bytes: 8)
    body = header + body
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("terrarium-unit-\(UUID().uuidString).wim")
    try body.write(to: url)
    return url
}
let editions = """
<WIM><IMAGE INDEX="1"><WINDOWS><EDITIONID>Core</EDITIONID></WINDOWS></IMAGE>\
<IMAGE INDEX="2"><WINDOWS><EDITIONID>Education</EDITIONID></WINDOWS></IMAGE>\
<IMAGE INDEX="3"><WINDOWS><EDITIONID>Professional</EDITIONID></WINDOWS></IMAGE></WIM>
"""
do {
    let withPro = try wim(editions)
    defer { try? FileManager.default.removeItem(at: withPro) }
    check("the WIM's Professional edition is chosen", try Recipe.wimEditionIndex(withPro) == 3)
    let withoutPro = try wim(editions.replacingOccurrences(of: "Professional", with: "Enterprise"))
    defer { try? FileManager.default.removeItem(at: withoutPro) }
    check("without a Professional edition, the first image is chosen", try Recipe.wimEditionIndex(withoutPro) == 1)
    let notWim = FileManager.default.temporaryDirectory.appendingPathComponent("terrarium-unit-\(UUID().uuidString).wim")
    try Data(count: 208).write(to: notWim)
    defer { try? FileManager.default.removeItem(at: notWim) }
    check("a file that is not a WIM is refused", (try? Recipe.wimEditionIndex(notWim)) == nil)
} catch {
    check("synthetic WIM files", false, error)
}
do {
    // An XML resource offset with its top bit set, which a signed integer read as negative.
    let near = try wim(editions)
    defer { try? FileManager.default.removeItem(at: near) }
    var bytes = try Data(contentsOf: near)
    bytes[87] = 0x80
    let far = FileManager.default.temporaryDirectory.appendingPathComponent("terrarium-unit-\(UUID().uuidString).wim")
    try bytes.write(to: far)
    defer { try? FileManager.default.removeItem(at: far) }
    check("a WIM whose image list lies past its end is refused, not a crash", (try? Recipe.wimEditionIndex(far)) == nil)
} catch {
    check("a WIM with a far offset", false, error)
}
let unclosed = String(repeating: #"<IMAGE INDEX="1">x"#, count: 200_000)
let began = Date()
check("unclosed images are read in linear time", Recipe.editionIndex(inWIMXML: unclosed) == nil && Date().timeIntervalSince(began) < 5, Date().timeIntervalSince(began))
let manyStarts = String(repeating: #"<IMAGE INDEX="1">x"#, count: 200_000) + "</IMAGE>"
let began2 = Date()
check("many starts and one end are read in linear time", Recipe.editionIndex(inWIMXML: manyStarts) == 1 && Date().timeIntervalSince(began2) < 5, Date().timeIntervalSince(began2))
check("an image inside another's body is read from its own start",
      Recipe.editionIndex(inWIMXML: #"<IMAGE INDEX="1"><IMAGE INDEX="2"><EDITIONID>Professional</EDITIONID></IMAGE>"#) == 2)


// MARK: Windows answer file

check("markup characters are escaped", Recipe.xmlEscaped(#"a&b<c>d"e'f"#) == "a&amp;b&lt;c&gt;d&quot;e&apos;f")
let answer = Recipe.answerFile("<p>@PASS@</p><o>@EULA@</o>", password: "x@EULA@&", acceptLicense: true)
check("a password holding a placeholder is kept as given", answer.contains("<p>x@EULA@&amp;</p>"), answer)
check("the license placeholder is filled once, outside the password", answer.contains("<o><HideEULAPage>true</HideEULAPage>"), answer)
check("without --accept-license the placeholder is empty", Recipe.answerFile("<o>@EULA@</o>", password: "p", acceptLicense: false) == "<o></o>")

let named = Recipe.answerFile("<n>@USER@</n><u>@USER@</u>", user: "art", password: "p", acceptLicense: false)
check("the user name fills every placeholder in the answer file", named == "<n>art</n><u>art</u>", named)
check("the default user is terra", Recipe.answerFile("@USER@", password: "p", acceptLicense: false) == "terra")
check("ordinary user names are accepted", ["art", "_svc", "A-b_9", String(repeating: "a", count: 20)].allSatisfy { Recipe.userNameProblem($0) == nil })
check("empty, long, spaced, leading-digit, and non-ASCII names are refused",
      ["", String(repeating: "a", count: 21), "a b", "1a", "-a", "é", "a\"b", "a<b"].allSatisfy { Recipe.userNameProblem($0) != nil })
check("system account names are refused in any case", ["root", "Administrator", "GUEST"].allSatisfy { Recipe.userNameProblem($0) != nil })

// MARK: recipes

for recipe in [Recipe.install(.alpine), .install(.windows), .provision(.alpine), .provision(.cloudInit), .provision(.combustion), .provision(.nocloud)] {
    check("\(recipe.encoded) round-trips", Recipe(encoded: recipe.encoded) == recipe)
}
check("--provision nocloud is accepted", (try? Recipe.parse(install: nil, provision: "nocloud")) == .provision(.nocloud))
check("an unknown provision recipe is refused", (try? Recipe.parse(install: nil, provision: "bogus")) == nil)
check("--install and --provision together are refused", (try? Recipe.parse(install: "alpine", provision: "alpine")) == nil)
let helper = Data((0..<300).map { UInt8($0 & 0xFF) })
let userData = Recipe.cloudInitUserData(helper: helper)
check("cloud-init user-data is a cloud-config", userData.hasPrefix("#cloud-config\n"), userData.prefix(40))
check("it carries the helper, base64", userData.contains("content: \(helper.base64EncodedString())\n"))
check("and enables the helper's unit", userData.contains("systemctl enable --now terrarium-helper.service"))
check("and has an OpenRC service for guests without systemd", userData.contains("path: /usr/local/lib/terrarium-helper.initd\n") && userData.contains("      #!/sbin/openrc-run\n") && userData.contains("rc-service terrarium-helper start"))
check("and limits cloud-init to NoCloud on those, so a later boot without CIDATA does not wait", userData.contains("datasource_list: [ NoCloud, None ]"))

// MARK: input

func keys(_ events: [(UInt32, Bool)]) -> [String] { events.map { String(format: "%@%x", $0.1 ? "+" : "-", $0.0) } }
do {
    let plus = try Input.chord("ctrl++")
    check("ctrl++ names the plus key under Control", plus.first.map { $0 == (0xffe3, true) } == true && plus.contains { $0.0 == 0x3d || $0.0 == 0x2b }, keys(plus))
    check("a chord of only '+' is the plus key", (try? Input.chord("+")) != nil)
    check("a chord ending in a lone '+' after a modifier still needs a key", (try? Input.chord("ctrl+")) == nil)
    check("checkChord accepts what the keyboard does: ctrl++, +, and modifiers in any case",
          ["ctrl++", "+", "CTRL+a", "Shift+Tab"].allSatisfy { (try? checkChord($0)) != nil })
    check("checkChord refuses what the keyboard does: ctrl+, a bad modifier, and an unknown key",
          ["ctrl+", "hyper+a", "ctrl+nosuchkey", ""].allSatisfy { (try? checkChord($0)) == nil && (try? Input.chord($0)) == nil })
    let execVerb = allVerbs.first { $0.name == "exec" }!
    let nullArgs = try? invocation(execVerb, arguments: ["vm": "zz", "command": "true", "args": NSNull()])
    check("an exec's args given as null count as left out", nullArgs?.rest == [], nullArgs.map { "\($0.rest)" } ?? "refused")
    let crlf = try Input.text("a\r\nb\rc")
    check("CRLF and CR type Return", crlf.filter { $0 == (0xff0d, true) }.count == 2, keys(crlf))
} catch {
    check("input", false, error)
}

// MARK: exit statuses and names

check("a negated signal is 128 plus the signal", HelperProtocol.status(fromExit: -9, guest: .linux) == 137)
check("-2^31 does not trap and stays as it is", HelperProtocol.status(fromExit: Int32.min, guest: .linux) == Int32.min)
check("a Windows code stays whole", HelperProtocol.status(fromExit: 256, guest: .linux) == 256)
check("a negative Windows code is no signal", HelperProtocol.status(fromExit: -9, guest: .windows) == -9)
check("the CLI exits 1 for codes outside 0 to 255", HelperProtocol.processStatus(256) == 1 && HelperProtocol.processStatus(-5) == 1 && HelperProtocol.processStatus(3) == 3)
let escaped = Pull.safeFileName(URL(string: "https://h/a/..%2F..%2Fx.img")!)
check("a URL's file name cannot hold a slash or start with a dot", !escaped.contains("/") && !escaped.hasPrefix("."), escaped)
check("a URL without a file name gets one", Pull.safeFileName(URL(string: "https://h/")!) == "download")

// MARK: tweaks

let header = Tweaks.header("#!/bin/sh\n# Does a thing: carefully.\n# timeout: 30\n# prose that is not a setting\n# Other-key: x y\necho hi\n# timeout: 99\n")
check("a tweak's first comment line is its description, even with a colon", header.description == "Does a thing: carefully.", header.description)
check("later key: value lines are settings; prose and capitalized keys are ignored", header.settings == ["timeout": "30"], header.settings)
check("a comment after the script's first command is not a setting", header.settings["timeout"] == "30")
check("a script with no comments has no description", Tweaks.header("echo hi\n").description.isEmpty)
let windowsScript = Tweaks.Script(tweak: Tweaks.catalog[0], text: "Write-Output 'é'", description: "", timeout: 10)
let encoded = windowsScript.argv.last.flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf16LittleEndian) }
check("a Windows tweak is PowerShell's -EncodedCommand, in UTF-16LE with progress off",
      windowsScript.argv.prefix(3) == ["powershell", "-NoProfile", "-NonInteractive"] && windowsScript.argv.contains("-EncodedCommand")
      && encoded == "$ProgressPreference = 'SilentlyContinue'\nWrite-Output 'é'", windowsScript.argv)
let shell = Tweaks.Script(tweak: Tweaks.Tweak(os: .linux, name: "t", section: "tw-t"), text: "echo hi\n", description: "", timeout: 10)
check("a Unix tweak is sh -c with the script", shell.argv == ["sh", "-c", "echo hi\n"], shell.argv)
check("a full name and a bare name find the same tweak", (try? Tweaks.resolve("windows/edge-quiet").name) == "edge-quiet" && (try? Tweaks.resolve("edge-quiet").os) == .windows)
func isUsageError(_ body: () throws -> Any) -> Bool {
    do { _ = try body(); return false } catch CLIError.usage { return true } catch { return false }
}
check("an unknown name is a usage error", isUsageError { try Tweaks.resolve("nosuch") })
check("a bare name two OSes have is ambiguous", isUsageError { try Tweaks.resolve("no-sleep") })
check("but the guest's own OS settles it", (try? Tweaks.resolve(["no-sleep"], for: .macos).first?.fullName) == "macos/no-sleep" && (try? Tweaks.resolve(["no-sleep"], for: .windows).first?.fullName) == "windows/no-sleep")
check("a tweak for another OS is refused", (try? Tweaks.resolve(["windows/edge-quiet"], for: .linux)) == nil)
check("and accepted for its own", (try? Tweaks.resolve(["edge-quiet"], for: .windows).count) == 1)
check("every catalog section name fits (16 characters)", Tweaks.catalog.allSatisfy { $0.section.utf8.count <= 16 })

// MARK: layers

let layerDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("terrarium-unit-\(getpid())")
try? FileManager.default.createDirectory(at: layerDirectory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: layerDirectory) }
let savedSupport = Paths.support
Paths.support = layerDirectory.appendingPathComponent("support")
defer { Paths.support = savedSupport }
let layerID = LayerManifest.newID()
check("a layer ID is 16 lowercase hex digits", layerID.count == 16 && layerID.allSatisfy { $0.isHexDigit && !$0.isUppercase }, layerID)
check("a bare name is a layer in the store", !LayerStore.isPath("win") && LayerStore.location("win") == Paths.layers.appendingPathComponent("win.layer", isDirectory: true))
check("an argument with a slash, a tilde, or .layer is a path", LayerStore.isPath("a/b") && LayerStore.isPath("~/x") && LayerStore.isPath("x.layer"))
check("a path gets .layer once", LayerStore.location("/tmp/x").lastPathComponent == "x.layer" && LayerStore.location("/tmp/x.layer").lastPathComponent == "x.layer")
check("a chain file is named by position, id, and kind", ChainFile(id: "abc", url: layerDirectory, isImage: false).name(at: 2) == "2-abc.asif" && ChainFile(id: "img-0123456789abcdef", url: layerDirectory, isImage: true).name(at: 0) == "0-img-0123456789abcdef.img")

func makeBundle(_ name: String, chain: [String], files: [String]) throws -> URL {
    let bundle = layerDirectory.appendingPathComponent("\(name).layer", isDirectory: true)
    try FileManager.default.createDirectory(at: bundle.appendingPathComponent(LayerManifest.chainDirectory), withIntermediateDirectories: true)
    for file in files { FileManager.default.createFile(atPath: bundle.appendingPathComponent(LayerManifest.chainDirectory).appendingPathComponent(file).path, contents: Data()) }
    try LayerManifest(guest: .linux, diskGB: 4, installer: "installer", id: LayerManifest.newID(), chain: chain).write(to: bundle)
    return bundle
}
let whole = try? makeBundle("whole", chain: ["aaaa", "bbbb"], files: ["0-aaaa.asif", "1-bbbb.asif"])
let manifestRead = whole.flatMap { try? LayerManifest.read($0) }
check("a layer's manifest reads back", manifestRead?.chain == ["aaaa", "bbbb"] && manifestRead?.guest == .linux && manifestRead?.version == LayerManifest.currentVersion)
check("its chain files are found, root first", whole.flatMap { w in manifestRead.flatMap { try? LayerStore.chainFiles(of: w, $0) } }?.map(\.id) == ["aaaa", "bbbb"])
let damaged = try? makeBundle("damaged", chain: ["aaaa", "bbbb"], files: ["0-aaaa.asif"])
let damagedManifest = damaged.flatMap { try? LayerManifest.read($0) }
check("a missing chain file is a damaged layer", damaged.flatMap { d in damagedManifest.map { (try? LayerStore.chainFiles(of: d, $0)) == nil } } == true)
let imageRooted = try? makeBundle("imaged", chain: ["alpine-0123456789abcdef"], files: ["0-alpine-0123456789abcdef.img"])
check("an image at the chain's root is told by its extension", imageRooted.flatMap { i in (try? LayerManifest.read(i)).flatMap { try? LayerStore.chainFiles(of: i, $0) } }?.first?.isImage == true)
let old = layerDirectory.appendingPathComponent("old.layer", isDirectory: true)
try? FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
try? Data(#"{"version":1,"guest":"windows","diskGB":40,"installer":"x","id":"0123456789abcdef"}"#.utf8).write(to: old.appendingPathComponent(LayerManifest.fileName))
check("a layer saved by an earlier terrarium is refused", (try? LayerManifest.read(old)) == nil)
check("a directory with no manifest is not a layer", (try? LayerManifest.read(layerDirectory)) == nil)

let target = layerDirectory.appendingPathComponent("t.layer", isDirectory: true)
check("a save into an existing directory passes", (try? Owner.checkSaveTarget(target, startedFrom: nil)) != nil)
try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
check("a save over an existing layer is refused", (try? Owner.checkSaveTarget(target, startedFrom: nil)) == nil)
check("unless the VM started from it with --clone or --continue", (try? Owner.checkSaveTarget(target, startedFrom: target)) != nil)
check("a save into a missing directory is refused", (try? Owner.checkSaveTarget(layerDirectory.appendingPathComponent("no/such/x.layer"), startedFrom: nil)) == nil)

let lockTarget = layerDirectory.appendingPathComponent("locked.layer", isDirectory: true)
check("a layer's name is free before a VM reserves it", LayerLock.isFree(lockTarget))
let held = try? LayerLock.acquire(lockTarget)
check("a VM reserves it", held != nil)
check("and then it is not free", !LayerLock.isFree(lockTarget))
check("a second reservation is refused, naming the layer", (try? LayerLock.acquire(lockTarget)) == nil)
if let held { LayerLock.release(held, lockTarget) }
check("releasing frees it and leaves no lock file", LayerLock.isFree(lockTarget) && !FileManager.default.fileExists(atPath: LayerLock.file(for: lockTarget).path))

// A chain of layers opens in order, and a delta opens over it.
let blank = layerDirectory.appendingPathComponent("blank.img")
FileManager.default.createFile(atPath: blank.path, contents: nil)
try? FileHandle(forWritingTo: blank).truncate(atOffset: 1 << 30)
let rootRun = layerDirectory.appendingPathComponent("root-run")
let childRun = layerDirectory.appendingPathComponent("child-run")
let keepRun = layerDirectory.appendingPathComponent("keep-run")
for directory in [rootRun, childRun, keepRun] { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
let rootStack = try? openDisk(base: blank, chain: [], keepDelta: nil, source: nil, directory: rootRun)
check("a root layer's delta opens over the base", rootStack?.layers.count == 2, rootStack?.layers.count as Any)
let rootDelta = layerDirectory.appendingPathComponent("root-delta.asif")
try? FileManager.default.copyItem(at: rootRun.appendingPathComponent(MacFiles.layer), to: rootDelta)
let childStack = try? openDisk(base: blank, chain: [rootDelta], keepDelta: nil, source: nil, directory: childRun)
check("a child's delta opens over its parent's", childStack?.layers.count == 3, childStack?.layers.count as Any)
let kept = try? openDisk(base: blank, chain: [], keepDelta: rootDelta, source: nil, directory: keepRun)
check("with a kept delta the VM's starts as a copy of the layer's", kept?.layers.count == 2 && FileManager.default.fileExists(atPath: keepRun.appendingPathComponent(MacFiles.layer).path), kept?.layers.count as Any)
let reopened = try? reopenDisk(base: blank, chain: [rootDelta], directory: childRun)
check("a VM's disk reopens over the same files", reopened?.layers.count == 3, reopened?.layers.count as Any)

// A VM snapshots the layer, so replacing the layer meanwhile changes nothing it reads.
let snapSource = layerDirectory.appendingPathComponent("snap.layer", isDirectory: true)
try? FileManager.default.createDirectory(at: snapSource.appendingPathComponent(LayerManifest.chainDirectory), withIntermediateDirectories: true)
try? LayerManifest(guest: .linux, diskGB: 4, installer: "x", id: "0123456789abcdef", chain: []).write(to: snapSource)
FileManager.default.createFile(atPath: snapSource.appendingPathComponent(LayerManifest.deltaFile).path, contents: Data("delta".utf8))
let snapRun = layerDirectory.appendingPathComponent("snap-run")
try? FileManager.default.createDirectory(at: snapRun, withIntermediateDirectories: true)
let snapshot = LayerManifest.snapshot(snapSource, in: snapRun)
check("a snapshot is a clone of the layer in the VM's directory", snapshot?.deletingLastPathComponent().lastPathComponent == Plan.pinnedDirectory, snapshot as Any)
try? FileManager.default.removeItem(at: snapSource)
check("and it holds the manifest and delta after the layer is removed", snapshot.flatMap { try? LayerManifest.read($0) }?.id == "0123456789abcdef" && snapshot.flatMap { try? Data(contentsOf: $0.appendingPathComponent(LayerManifest.deltaFile)) } == Data("delta".utf8))

// MARK: screen text

check("a prompt is found in OCR text, whatever the case and spacing", ScreenText.shows("password:", in: "localhost login: root Password :"))
check("and with a letter misread", ScreenText.shows("password:", in: "localhost login: root Passuord: -"))
check("a long phrase may miss two characters", ScreenText.shows("new root password", in: "■ please enter the nev root passvord (empty to skip)"))
check("a prompt that is not there is not found", !ScreenText.shows("password:", in: "localhost login: _"))
check("a short phrase must match whole", !ScreenText.shows("login:", in: "reached target login prompts"))
check("a screen with nothing on it shows nothing", !ScreenText.shows("press any key", in: ""))

// MARK: installer images

let imageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("terrarium-installer-\(getpid())")
try? FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true)
func storedImage(_ name: String, _ bytes: Data) -> Store.Image {
    let url = imageDirectory.appendingPathComponent(name)
    try? bytes.write(to: url)
    return Store.Image(name: name, url: url, size: bytes.count, onDisk: bytes.count, created: Date())
}
func utf16(_ text: String, bigEndian: Bool) -> Data { Data(text.utf16.flatMap { bigEndian ? [0, UInt8($0)] : [UInt8($0), 0] }) }
let zeros = Data(count: 4096)
check("a zip file is a macOS installer", Store.installer(storedImage("restore", Data([0x50, 0x4B, 0x03, 0x04]) + zeros)) == "macos")
check("an ISO listing install.wim in UTF-16 is a Windows installer", Store.installer(storedImage("win-le", zeros + utf16("install.wim", bigEndian: false) + zeros)) == "windows")
check("so is one with it in UTF-16 big endian", Store.installer(storedImage("win-be", zeros + utf16("install.wim", bigEndian: true) + zeros)) == "windows")
check("or in ASCII, in either case", Store.installer(storedImage("win-ascii", zeros + Data("INSTALL.WIM;1".utf8) + zeros)) == "windows")
check("any other image is not told from a live one", Store.installer(storedImage("other", zeros)) == nil)
try? FileManager.default.removeItem(at: imageDirectory)

// MARK: squash --onto

let imageChain = ["alpine-0123456789abcdef", "aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"]
let imageFiles = [ChainFile(id: imageChain[0], url: URL(fileURLWithPath: "/x/0.img"), isImage: true)]
    + imageChain.dropFirst().map { ChainFile(id: $0, url: URL(fileURLWithPath: "/x/\($0).asif"), isImage: false) }
check("squash keeps the image at the root by default", (try? Squash.keptCount(nil, chain: imageChain, files: imageFiles)) == 1)
check("squash over a blank disk keeps nothing by default", (try? Squash.keptCount(nil, chain: ["cccccccccccccccc"], files: [ChainFile(id: "cccccccccccccccc", url: URL(fileURLWithPath: "/x/c.asif"), isImage: false)])) == 0)
check("--onto an id keeps the chain through it", (try? Squash.keptCount("aaaaaaaaaaaaaaaa", chain: imageChain, files: imageFiles)) == 2)
check("--onto the parent keeps the whole chain", (try? Squash.keptCount("bbbbbbbbbbbbbbbb", chain: imageChain, files: imageFiles)) == 3)
check("--onto something outside the chain is refused", (try? Squash.keptCount("dddddddddddddddd", chain: imageChain, files: imageFiles)) == nil)

// MARK: work in progress

check("a partial's owner is the PID at the end of its name",
      Store.partialOwner("alpine.img.partial.4242.1", inLayers: false) == 4242 && Store.partialOwner("drivers.iso.partial.77", inLayers: false) == 77
      && Store.partialOwner("build-12", inLayers: false) == 12 && Store.partialOwner(".base.layer.partial.9", inLayers: true) == 9)
check("a name with .partial. inside it is no partial",
      Store.partialOwner("test.partial.4242.layer", inLayers: true) == nil && Store.partialOwner("test.partial.4242.layer", inLayers: false) == nil
      && Store.partialOwner("disk.partial.img", inLayers: false) == nil && Store.partialOwner("base.layer.partial.9", inLayers: true) == nil
      && Store.partialOwner("x.partial.1.2.3", inLayers: false) == nil)

// MARK: named networks

let mac1 = Networks.mac(network: "lab", key: "client1"), mac2 = Networks.mac(network: "lab", key: "client2")
let firstOctets = [mac1, mac2, Networks.mac(network: "other", key: "client1")].map { UInt8($0.prefix(2), radix: 16)! }
check("a derived MAC is locally administered and not multicast", firstOctets.allSatisfy { $0 & 0x03 == 0x02 }, [mac1, mac2])
check("it is the same every time, and differs by KEY and by network",
      Networks.mac(network: "lab", key: "client1") == mac1 && mac1 != mac2 && mac1 != Networks.mac(network: "other", key: "client1"))
check("a subnet is masked to its network", Networks.parseSubnet("192.168.200.77/24").map { Networks.formatIPv4($0.address) } == "192.168.200.0")
check("a subnet outside /8 to /30, or malformed, is refused",
      Networks.parseSubnet("10.0.0.0/31") == nil && Networks.parseSubnet("10.0.0.0/7") == nil && Networks.parseSubnet("300.1.1.0/24") == nil && Networks.parseSubnet("10.0.0.0") == nil)
check("a subnet holds its hosts, not its network or broadcast address, nor another's",
      Networks.contains("192.168.200.0/24", "192.168.200.11") && !Networks.contains("192.168.200.0/24", "192.168.200.0")
      && !Networks.contains("192.168.200.0/24", "192.168.200.255") && !Networks.contains("192.168.200.0/24", "192.168.201.11"))
check("names and KEYs are 1 to 32 letters, digits, _, or -, starting with a letter or digit",
      Networks.nameProblem("lab-1_a", "x") == nil && Networks.nameProblem("-lab", "x") != nil && Networks.nameProblem("a b", "x") != nil
      && Networks.nameProblem(String(repeating: "a", count: 33), "x") != nil && Networks.nameProblem("", "x") != nil)
check("a default KEY is made from the starting point's name", Networks.defaultKey(from: "alpine-3.24.4") == "alpine-3-24-4" && Networks.defaultKey(from: "...") == "vm")
check("NAME alone takes the default KEY, NAME:KEY its own",
      (try? Networks.parseJoin("lab", defaultKey: "base"))! == ("lab", "base") && (try? Networks.parseJoin("lab:client2", defaultKey: "base"))! == ("lab", "client2")
      && (try? Networks.parseJoin("lab:", defaultKey: "base")) == nil)
check("guests' MAC forms are normalized", NetworkVerbs.normalized("FA-3E-C8-5F-11-B0") == "fa:3e:c8:5f:11:b0" && NetworkVerbs.normalized("2:0:a:b:c:d") == "02:00:0a:0b:0c:0d")
let now = Date(timeIntervalSince1970: 2_000_000_000)
let leaseText = """
{
	ip_address=192.168.200.5
	hw_address=1,2a:0:0:0:0:1
	lease=0x77359300
}
{
	ip_address=192.168.200.6
	hw_address=1,2a:0:0:0:0:1
	lease=0x773594ff
}
{
	ip_address=192.168.128.9
	hw_address=1,2a:0:0:0:0:1
	lease=0x77359600
}
{
	ip_address=192.168.200.7
	hw_address=1,2a:0:0:0:0:1
	lease=0x10
}
"""
check("a lease is the newest unexpired one in the subnet",
      Networks.lease(mac: "2a:00:00:00:00:01", subnet: "192.168.200.0/24", text: leaseText, now: now) == "192.168.200.6")
check("without a subnet, the newest unexpired anywhere", Networks.lease(mac: "2a:00:00:00:00:01", subnet: nil, text: leaseText, now: now) == "192.168.128.9")
check("expired leases and other MACs count for nothing",
      Networks.lease(mac: "2a:00:00:00:00:01", subnet: nil, text: leaseText, now: Date(timeIntervalSince1970: 2_100_000_000)) == nil
      && Networks.lease(mac: "2a:00:00:00:00:02", subnet: nil, text: leaseText, now: now) == nil)

// MARK: VNC authentication

// The expected answer is DES-ECB of bytes 0 to 15 under the key 0e86ceceeef64e26 ("password", each byte's bits reversed),
// as `openssl enc -des-ecb -nopad` computes it.
check("VNC authentication answers a challenge as RFC 6143 says",
      RFB.answer(Array(0..<16), password: "password") == [184, 102, 146, 65, 37, 200, 238, 187, 157, 235, 193, 219, 97, 197, 56, 226],
      RFB.answer(Array(0..<16), password: "password"))
check("a password is cut at eight characters", RFB.answer(Array(0..<16), password: "passwordXYZ") == RFB.answer(Array(0..<16), password: "password"))

// MARK: record

check("--crop takes four whole numbers", Remote.parseCrop("0, 40,1024,720") == [0, 40, 1024, 720])
check("--crop refuses a negative corner, a side under 16, and a wrong count",
      Remote.parseCrop("-1,0,100,100") == nil && Remote.parseCrop("0,0,15,100") == nil && Remote.parseCrop("0,0,100") == nil && Remote.parseCrop("a,b,c,d") == nil)
check("a frame of another shape is fitted with bars, centered", Recorder.fit(CGSize(width: 1000, height: 500), in: CGSize(width: 1000, height: 1000)) == CGRect(x: 0, y: 250, width: 1000, height: 500))
check("a frame of the same shape fills the output", Recorder.fit(CGSize(width: 2048, height: 1536), in: CGSize(width: 1024, height: 768)) == CGRect(x: 0, y: 0, width: 1024, height: 768))

// MARK: free space while expanding an image

do {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("sparse-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: out) }
    let (every, keep) = (SparseWriter.checkEvery, SparseWriter.keepFree)
    SparseWriter.checkEvery = 1 << 20
    SparseWriter.keepFree = UInt64.max / 2
    defer { (SparseWriter.checkEvery, SparseWriter.keepFree) = (every, keep) }
    let writer = try SparseWriter(out)
    var refused = false
    for _ in 0..<4 {
        do { try writer.write(Data(repeating: 1, count: 1 << 20)) } catch { refused = "\(error)".contains("free"); break }
    }
    check("an image that would leave too little free space is refused while it is written", refused)
} catch {
    check("a sparse writer", false, error)
}

// MARK: a guest's console log

do {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("console-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: url) }
    FileManager.default.createFile(atPath: url.path, contents: Data("earlier boot\n".utf8))
    let console = try ConsoleLog(appendingTo: try FileHandle(forWritingTo: url), limit: 100)
    for _ in 0..<10 { try console.input.write(contentsOf: Data(repeating: 0x78, count: 50)) }
    try console.input.close()
    var text = ""
    for _ in 0..<50 {
        text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if text.hasSuffix("limit\n") { break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    check("a console log keeps what was there, and stops at its limit", text.hasPrefix("earlier boot\nxxx") && text.utf8.count == 100 + "\nterrarium: the console log stops here, at its limit\n".utf8.count, text.utf8.count)
} catch {
    check("a console log", false, error)
}

// MARK: FAT volumes a guest wrote, read in-process

/// A raw disk of one FAT volume, made as a recipe's media are, holding the files given.
func fatImage(_ fs: String, size: String, files: [String: Data]) -> URL? {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fat-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let image = dir.appendingPathComponent("b.img")
    let mount = dir.appendingPathComponent("m")
    try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
    guard (try? runProgram("/usr/sbin/diskutil", ["image", "create", "blank", "--fs", fs, "--volumeName", "TERRARIUM", "--size", size, "--format", "RAW", image.path])) != nil,
          let attached = try? Attached.attach(image, mountPoint: mount) else { return nil }
    for (name, data) in files { FileManager.default.createFile(atPath: mount.appendingPathComponent(name).path, contents: data) }
    Attached.eject(attached)
    return image
}

let log = Data((1...20000).map { "line \($0)\n" }.joined().utf8)
for (fs, size) in [("FAT16", "128m"), ("FAT32", "600m")] {
    guard let image = fatImage("MS-DOS", size: size, files: ["install.log": log, "install.ok": Data("ok\r\n".utf8)]),
          let volume = try? FATVolume(image: image) else { check("\(fs): an image is made and read", false); continue }
    check("\(fs): it is read as \(fs)", volume.fat32 == (fs == "FAT32"))
    check("\(fs): a file of many clusters is read whole", (try? volume.file("install.log")) == log)
    check("\(fs): a name matches in any case", (try? volume.file("INSTALL.OK")) == Data("ok\r\n".utf8))
    if case .success(nil) = Result(catching: { try volume.file("other.txt") }) { check("\(fs): a missing file is nil", true) } else { check("\(fs): a missing file is nil", false) }
    check("\(fs): a file is cut at the limit", (try? volume.file("install.log", limit: 100))?.map(\.count) == 100)
    try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
}
if let image = fatImage("MS-DOS", size: "600m", files: ["install.log": log]), let handle = try? FileHandle(forUpdating: image) {
    // Point the FAT32 entries of clusters 3 on at cluster 3, so any chain through them loops, finding the FAT from the boot sector.
    let gpt = [UInt8]((try? Data(contentsOf: image, options: .alwaysMapped))!.prefix(1 << 20))
    let entries = Int(gpt[512 + 72]) | Int(gpt[512 + 73]) << 8
    let start = (Int(gpt[entries * 512 + 32]) | Int(gpt[entries * 512 + 33]) << 8 | Int(gpt[entries * 512 + 34]) << 16) * 512
    try? handle.seek(toOffset: UInt64(start))
    let boot = [UInt8]((try? handle.read(upToCount: 512)) ?? Data())
    let fat = start + (Int(boot[14]) | Int(boot[15]) << 8) * 512
    try? handle.seek(toOffset: UInt64(fat + 3 * 4))
    try? handle.write(contentsOf: Data((0..<100_000).flatMap { _ in [UInt8(3), 0, 0, 0] }))
    try? handle.close()
    // A file's size bounds what is read, so the loop ends; the bytes are not the file's.
    let looped = try? FATVolume(image: image).file("install.log")
    check("a cluster chain that loops ends", looped.flatMap { $0 } != log)
    try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
}
if let image = fatImage("MS-DOS", size: "128m", files: [:]), let handle = try? FileHandle(forUpdating: image) {
    try? handle.truncate(atOffset: 1 << 20)
    try? handle.close()
    check("a truncated volume is refused", (try? FATVolume(image: image)) == nil)
    try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
}
let notFAT = FileManager.default.temporaryDirectory.appendingPathComponent("notfat-\(UUID().uuidString)")
FileManager.default.createFile(atPath: notFAT.path, contents: Data(count: 1 << 20))
check("a disk of zeros is not FAT", (try? FATVolume(image: notFAT)) == nil)
try? FileManager.default.removeItem(at: notFAT)

print("\n\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
