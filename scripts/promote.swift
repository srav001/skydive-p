// Promote a verified artifact on its own filesystem. Unlike mv, these
// operations never treat a destination that appeared meanwhile as a folder
// to copy into. A failed app update leaves the previous build in place.
import Darwin
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}

// Match macOS's notion of identity, not just the bundle ID or a certificate name.
// This also rejects signed-to-ad-hoc downgrades and silent certificate rotation.
func signature(_ path: String) -> (SecStaticCode, SecRequirement) {
    var code: SecStaticCode?
    var requirement: SecRequirement?
    guard Bundle(path: path)?.bundleIdentifier == "dev.srav001.Skydive",
          SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
          let code, SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess,
          let requirement else { fail("Cannot verify the Skydive identity at \(path).") }
    return (code, requirement)
}

let args = CommandLine.arguments
guard args.count == 4, ["new", "file", "app"].contains(args[1]) else {
    fail("Usage: swift promote.swift new|file|app source destination")
}
let mode = args[1], source = args[2], target = args[3]
let existing = try? FileManager.default.attributesOfItem(atPath: target)[.type] as? FileAttributeType
let flags: Int32
var lease: Int32 = -1
defer { if lease >= 0 { close(lease) } }
switch (mode, existing) {
case ("file", .typeRegular): flags = 0
case ("app", .typeDirectory):
    lease = open(target + "/Contents/MacOS/Skydive", O_RDONLY | O_EXLOCK | O_NONBLOCK)
    guard lease >= 0 else {
        if errno == EWOULDBLOCK { fail("Quit Skydive before replacing the running app, then rebuild.") }
        fail("Cannot verify the installed executable: " + String(cString: strerror(errno)))
    }
    let (old, previous) = signature(target)
    let (new, next) = signature(source)
    guard SecStaticCodeCheckValidity(new, [], previous) == errSecSuccess,
          SecStaticCodeCheckValidity(old, [], next) == errSecSuccess else {
        fail("Signing identity changed. Keeping the existing Skydive and its permissions. Use the original signing identity.")
    }
    // The old build moves to the temporary path, cleaned up by the caller.
    flags = RENAME_SWAP
case (_, nil): flags = RENAME_EXCL
default: fail("Existing item left untouched at \(target).")
}
if renamex_np(source, target, UInt32(flags)) != 0 {
    fail("Could not install \(target): " + String(cString: strerror(errno)))
}
