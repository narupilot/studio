import SwiftUI
import AppKit

/// Stable native chrome. Only the content of an active column is mounted.
/// Playhead ticks and media deliveries never rebuild the split/toolbar hierarchy.
struct WorkspaceWindow: NSViewControllerRepresentable {
    let session: Session
    let jobs: Jobs
    func makeNSViewController(context:Context) -> WorkspaceController {
        WorkspaceController(session:session,jobs:jobs)
    }
    func updateNSViewController(_ controller:WorkspaceController,context:Context) {}
}

/// SwiftUI owns the window. AppKit owns its toolbar and split items. Bind
/// AppKit directly to the window's session, not to an incidental redraw of
/// a SwiftUI parent, which can be skipped when the split hosts invalidate.
private struct WindowChrome:Equatable {
    let space:Space
    let title:String
    let hasRoute,sidebar,inspector,gallery,clean,running:Bool
    let latest:UUID?
    @MainActor init(_ s:Session, _ jobs:Jobs) {
        space=s.space
        title=s.title
        hasRoute = !s.opened.isEmpty
        sidebar=s.showsSidebar
        inspector=s.showsInspector
        gallery=s.catalog.gallery
        clean=s.clean
        running=jobs.list.contains(where:{$0.task != nil})
        latest=jobs.list.first?.id
    }
}

@MainActor final class WorkspaceController: NSSplitViewController, NSToolbarDelegate {
    private typealias ID = NSToolbarItem.Identifier
    private enum Item {
        static let sidebar = ID("naru.sidebar")
        static let divider = ID("naru.divider")
        static let spaces = ID("naru.workspaces")
        static let library = ID("naru.library")
        static let addRoute = ID("naru.addRoute")
        static let layout = ID("naru.layout")
        static let addPanel = ID("naru.addPanel")
        static let preview = ID("naru.preview")
        static let export = ID("naru.export")
        static let jobs = ID("naru.jobs")
        static let inspector = ID("naru.inspector")
    }
    private var state: WindowChrome
    private let session:Session
    private let jobs:Jobs
    private let bar = NSToolbar(identifier:"naru.workspace")
    private let jobPopover=NSPopover()
    private let items: [ID] = [Item.sidebar,Item.divider,.flexibleSpace,Item.spaces,.flexibleSpace,
        Item.library,Item.addRoute,Item.layout,Item.addPanel,Item.preview,Item.export,
        .space,Item.jobs,Item.inspector]
    private let context: [ID:Space] = [Item.library:.library,Item.addRoute:.library,
        Item.layout:.bench,Item.addPanel:.bench,Item.preview:.studio,Item.export:.studio]
    private lazy var navigator = NSToolbarItemGroup(itemIdentifier:Item.spaces,
        titles:Space.allCases.map(\.rawValue),selectionMode:.selectOne,labels:nil,target:self,action:#selector(changeSpace(_:)))
    private lazy var libraryViews = NSToolbarItemGroup(itemIdentifier:Item.library,
        images:[symbol("list.bullet","목록"),symbol("square.grid.2x2","갤러리")],selectionMode:.selectOne,
        labels:["목록","갤러리"],target:self,action:#selector(changeLibraryView(_:)))

    init(session:Session,jobs:Jobs) {
        self.session=session
        self.jobs=jobs
        state=WindowChrome(session,jobs)
        super.init(nibName:nil,bundle:nil)
    }
    required init?(coder: NSCoder) { nil }

    private func column<Content: View>(_ content: Content) -> NSViewController {
        let host = NSHostingController(rootView:content)
        host.sizingOptions = []
        return host
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        let side = NSSplitViewItem(sidebarWithViewController:column(WorkspaceSidebar(s:session)))
        side.minimumThickness = 204
        side.maximumThickness = 380
        side.preferredThicknessFraction = 0.18
        side.canCollapse = true
        side.allowsFullHeightLayout = true
        side.isCollapsed = !state.sidebar
        let work = NSSplitViewItem(viewController:column(WorkspaceContent(s:session)))
        work.minimumThickness = 370
        let inspector = NSSplitViewItem(inspectorWithViewController:column(WorkspaceInspector(s:session)))
        inspector.minimumThickness = 245
        inspector.maximumThickness = 420
        inspector.preferredThicknessFraction = 0.22
        inspector.canCollapse = true
        inspector.isCollapsed = !state.inspector
        for item in [side,inspector] {
            item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
            item.holdingPriority = .defaultHigh
        }
        splitViewItems = [side,work,inspector]
        splitView.autosaveName = "naru.split.widths"
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.centeredItemIdentifiers = [Item.spaces]
        navigator.selectedIndex = Space.allCases.firstIndex(of:state.space) ?? 0
        navigator.label = "작업공간"
        navigator.visibilityPriority = .high
        libraryViews.label = "보기"
        libraryViews.selectedIndex = state.gallery ? 1 : 0
        // Collapse the old workspace's columns before the first content layout.
        // Deferring this until the next run loop lays out every panel twice.
        session.didChangeSpace = { [weak self] in
            guard let self else { return }
            let next = WindowChrome(self.session, self.jobs)
            if self.state != next { self.update(next) }
        }
        observeChrome()
    }
    private func observeChrome() {
        let next=withObservationTracking {
            WindowChrome(session,jobs)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeChrome() }
        }
        if next != state {update(next)}
    }
    override func viewWillAppear() {
        super.viewWillAppear()
        guard let window=view.window else{return}
        window.toolbarStyle = .unified
        window.title = "naru studio"
        window.subtitle = state.space == .library ? "Library" : state.title
        window.toolbar = bar
        bar.isVisible = !state.clean
    }
    private var restoreToolbar=true
    private func setPreview(_ clean:Bool) {
        if clean {restoreToolbar=bar.isVisible;jobPopover.close()}
        bar.isVisible = !clean && restoreToolbar
        guard let window=view.window else{return}
        window.titleVisibility=clean ? .hidden:.visible
        window.titlebarAppearsTransparent=clean
        for button:NSWindow.ButtonType in [.closeButton,.miniaturizeButton,.zoomButton] {
            window.standardWindowButton(button)?.isHidden=clean
        }
    }
    private func update(_ next: WindowChrome) {
        let old=state
        state=next
        guard isViewLoaded else{return}
        #if DEBUG
        if old.space != next.space {LoadMetrics.signpost("split")}
        #endif
        if old.clean != next.clean {setPreview(next.clean)}
        let columns=splitViewItems
        guard columns.count==3 else{return}
        if columns[0].isCollapsed == next.sidebar {columns[0].isCollapsed = !next.sidebar}
        if columns[2].isCollapsed == next.inspector {columns[2].isCollapsed = !next.inspector}
        if old.space != next.space || old.title != next.title {
            view.window?.subtitle = next.space == .library ? "Library" : next.title
        }
        if old.space != next.space || old.hasRoute != next.hasRoute {
            navigator.selectedIndex = Space.allCases.firstIndex(of:next.space) ?? 0
            for item in bar.items where context[item.itemIdentifier] != nil {configure(item)}
        }
        #if DEBUG
        if old.space != next.space {LoadMetrics.signpost("toolbar")}
        #endif
        if old.gallery != next.gallery {libraryViews.selectedIndex = next.gallery ? 1 : 0}
        if let item=bar.items.first(where:{$0.itemIdentifier==Item.jobs}) {
            if old.running != next.running {
                item.image=symbol(next.running ? "clock.arrow.circlepath" : "checklist","작업 센터")
            }
            if !next.clean,bar.isVisible,old.latest != next.latest,next.running,!jobPopover.isShown,view.window?.isKeyWindow==true {
                showJobs(item)
            }
        }
    }
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] { items }
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] { items }
    private func symbol(_ name:String,_ title:String) -> NSImage {
        NSImage(systemSymbolName:name,accessibilityDescription:title) ?? NSImage()
    }
    private func action(_ id:ID,_ title:String,_ image:String,_ selector:Selector?,enabled:Bool=true) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier:id)
        item.label=title
        item.toolTip=title
        item.image=symbol(image,title)
        item.target=self
        item.action=selector
        item.autovalidates=false
        item.isEnabled=enabled
        return item
    }
    private func menu(_ id:ID,_ title:String,_ image:String,_ titles:[String],_ selector:Selector,
                      enabled:Bool=true) -> NSToolbarItem {
        let item=NSMenuToolbarItem(itemIdentifier:id)
        item.label=title
        item.toolTip=title
        item.image=symbol(image,title)
        item.autovalidates=false
        item.isEnabled=enabled
        let list=NSMenu(title:title)
        for (index,label) in titles.enumerated() {
            if label.isEmpty {list.addItem(.separator());continue}
            let option=list.addItem(withTitle:label,action:selector,keyEquivalent:"")
            option.tag=index
            option.target=self
            if selector == #selector(addPanel(_:)) {option.image=symbol(BenchKind.allCases[index].icon,label)}
        }
        item.menu=list
        item.showsIndicator=true
        return item
    }
    private func configure(_ item:NSToolbarItem) {
        guard let owner=context[item.itemIdentifier] else{return}
        let hidden=owner != state.space
        if item.isHidden != hidden {item.isHidden=hidden}
        let enabled=owner == .library || state.hasRoute
        if item.isEnabled != enabled {item.isEnabled=enabled}
    }
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier id:NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag:Bool) -> NSToolbarItem? {
        let item=makeItem(id)
        if let item {configure(item)}
        return item
    }
    private func makeItem(_ id:ID) -> NSToolbarItem? {
        switch id {
        case Item.sidebar: return action(id,"사이드바 전환","sidebar.left",#selector(showSidebar))
        case Item.inspector: return action(id,"속성 패널 전환","sidebar.right",#selector(showInspector))
        case Item.divider: return NSTrackingSeparatorToolbarItem(identifier:id,splitView:splitView,dividerIndex:0)
        case Item.spaces: return navigator
        case Item.jobs:
            return action(id,"작업 센터",state.running ? "clock.arrow.circlepath" : "checklist",#selector(showJobs(_:)))
        case Item.library:return libraryViews
        case Item.layout:
            return menu(id,"패널 배치","rectangle.split.3x1",
                ["카메라","다중 카메라","다중 그래프","영상과 그래프","주행 개요","카메라와 버드아이","Mici 카메라","","저장한 배치","현재 배치 저장"],
                #selector(preset(_:)),enabled:state.hasRoute)
        case Item.preview:return action(id,"미리보기","eye",#selector(preview),enabled:state.hasRoute)
        case Item.addRoute:return menu(id,"가져오기","plus",["폴더 또는 파일 참조…","라이브러리로 복사…","기기에서 가져오기…"],#selector(choose(_:)))
        case Item.addPanel:return menu(id,"패널 추가","plus",BenchKind.allCases.map(\.title),#selector(addPanel(_:)),enabled:state.hasRoute)
        case Item.export:return action(id,"영상 내보내기","square.and.arrow.up",#selector(exportMovie),enabled:state.hasRoute)
        default:return nil
        }
    }
    private func index(_ sender:AnyObject,in group:NSToolbarItemGroup) -> Int {
        if let control=sender as? NSSegmentedControl {return control.selectedSegment}
        return group.subitems.firstIndex(where:{$0 === sender}) ?? group.selectedIndex
    }
    @objc private func changeSpace(_ sender:AnyObject) {
        let selected=index(sender,in:navigator)
        if Space.allCases.indices.contains(selected) {session.space=Space.allCases[selected]}
    }
    @objc private func changeLibraryView(_ sender:AnyObject) {session.catalog.gallery=index(sender,in:libraryViews)==1}
    @objc private func showJobs(_ sender:NSToolbarItem) {
        if jobPopover.isShown {jobPopover.performClose(nil);return}
        jobPopover.behavior = .transient
        jobPopover.contentViewController=NSHostingController(rootView:JobList(jobs:jobs))
        jobPopover.show(relativeTo:sender)
    }
    @objc private func showSidebar() { session.toggleSidebar() }
    @objc private func showInspector() { session.inspector.toggle() }
    @objc private func preview() { session.preview() }
    @objc private func exportMovie() { session.exportSheet=true }
    @objc private func preset(_ item:NSMenuItem) {
        switch item.tag {
        case 5: session.bench.preset(6)
        case 6: session.bench.preset(7)
        case 8: session.bench.preset(5)
        case 9: session.bench.save()
        default: session.bench.preset(item.tag)
        }
    }
    @objc private func addPanel(_ item:NSMenuItem) {
        if BenchKind.allCases.indices.contains(item.tag) {session.bench.add(BenchKind.allCases[item.tag])}
    }
    @objc private func choose(_ item:NSMenuItem) {
        if item.tag==2 {session.devices=true} else {session.choose(copy:item.tag==1)}
    }
}
