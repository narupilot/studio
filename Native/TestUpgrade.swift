import AppKit

// Only on an ephemeral GitHub macOS runner with a clean home directory.
let env=ProcessInfo.processInfo.environment
guard env["GITHUB_ACTIONS"]=="true", env["RUNNER_ENVIRONMENT"]=="github-hosted",
      let tmp=env["RUNNER_TEMP"], let expected=env["EXPECTED_VERSION"] else {fatalError("Requires hosted runner")}
let path=URL(fileURLWithPath:tmp).appendingPathComponent("upgrade/naru studio.app")
let id="studio.narupilot.app"
let fm=FileManager.default
let catalog=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Naru/Catalog/catalog.json")
let defaults=UserDefaults(suiteName:id)!
let studio="naru.studio.document.v1"
let bench="bench.saved"
guard !fm.fileExists(atPath:catalog.path),defaults.data(forKey:studio)==nil,defaults.data(forKey:bench)==nil,
      NSRunningApplication.runningApplications(withBundleIdentifier:id).isEmpty else{fatalError("Expected a fresh runner")}
func version()->String? {
    let url=path.appendingPathComponent("Contents/Info.plist")
    return (NSDictionary(contentsOf:url)?["CFBundleShortVersionString"] as? String)
}
let from=version()
precondition(from != nil && from != expected)
let uuid=UUID().uuidString
let panel=Data("""
{"root":{"leaf":{"_0":"\(uuid)"}},"panels":["\(uuid)",{"id":"\(uuid)","kind":"camera","source":"Wide","cameraState":"live","paths":[],"fill":false,"zoom":1,"panX":0,"panY":0}]}
""".utf8)
let doc=Data("""
{"items":[{"id":"\(uuid)","name":"Speed","path":"carState.vEgo","kind":"계기","x":320,"y":450,"width":150,"height":90,"rotation":0,"anchorX":0.5,"anchorY":0.5,"opacity":1,"fontSize":24,"color":"민트","visible":true,"locked":false}]}
""".utf8)
defaults.set(true,forKey:"copyImport")
defaults.set(doc,forKey:studio)
defaults.set(panel,forKey:bench)
defaults.synchronize()
try fm.createDirectory(at:catalog.deletingLastPathComponent(),withIntermediateDirectories:true)
try Data(#"{"records":{},"collections":["Road tests"],"nextID":5}"#.utf8).write(to:catalog,options:.withoutOverwriting)
func wait(_ seconds:Int){ RunLoop.current.run(until:Date().addingTimeInterval(Double(seconds))) }
func start() throws -> NSRunningApplication {
    let open=Process()
    open.executableURL=URL(fileURLWithPath:"/usr/bin/open")
    open.arguments=["-n",path.path]
    try open.run();open.waitUntilExit()
    wait(6)
    guard let app=NSRunningApplication.runningApplications(withBundleIdentifier:id).first(where:{$0.bundleURL?.resolvingSymlinksInPath()==path.resolvingSymlinksInPath() || $0.bundleURL?.path==path.path}) else{fatalError("Launch failed")}
    print("Started",app.processIdentifier,version() ?? "?")
    return app
}
let first=try start()
// Sparkle itself must fetch, validate, stage, and replace. Never copy in the new bundle.
wait(55)
precondition(!first.isTerminated && version()==from)
precondition(first.terminate())
for _ in 0..<60 {
    wait(1)
    if version()==expected && first.isTerminated {break}
}
guard version()==expected else {fatalError("Sparkle did not install the expected release on quit")}
let second=try start()
precondition(!second.isTerminated && second.processIdentifier != first.processIdentifier)
defaults.synchronize()
precondition(defaults.bool(forKey:"copyImport") && defaults.data(forKey:bench)==panel && defaults.data(forKey:studio)==doc)
let saved=try JSONSerialization.jsonObject(with:Data(contentsOf:catalog)) as? [String:Any]
precondition(saved?["collections"] as? [String]==["Road tests"] && saved?["nextID"] as? Int==5)
print("PASS Sparkle install on quit, subsequent launch, preferences, catalog, layout and composition")
_ = second.terminate()
