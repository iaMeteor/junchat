//
// Copyright 2025 Element Creations Ltd.
// Copyright 2022-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Combine
import Compound
import QuickLook
import SwiftUI

class TimelineMediaPreviewController: QLPreviewController {
    private let context: TimelineMediaPreviewViewModel.Context
    
    private let headerHostingController: UIHostingController<HeaderView>
    private let detailsButtonHostingController: UIHostingController<DetailsButton>
    private let captionHostingController: UIHostingController<CaptionView>
    private let downloadIndicatorHostingController: UIHostingController<DownloadIndicatorView>
    private var detailsHostingController: UIHostingController<TimelineMediaPreviewDetailsView>?
    
    private var barButtonTimer: Timer?
    private let suppressedBarButtonItems = NSHashTable<UIBarButtonItem>.weakObjects()
    private let suppressedToolbars = NSHashTable<UIToolbar>.weakObjects()
    private var didSuppressBottomBar = false
    
    private var cancellables: Set<AnyCancellable> = []

    var isCurrentItemPrivacyControlled: Bool {
        if let previewItem = currentPreviewItem as? TimelineMediaPreviewItem.Media {
            return previewItem.timelineItem.properties.isPrivacyControlled
        }
        if case let .media(mediaItem) = context.viewState.currentItem {
            return mediaItem.timelineItem.properties.isPrivacyControlled
        }
        return false
    }
    
    private var navigationBar: UINavigationBar? {
        view.subviews.first?.subviews.first { $0 is UINavigationBar } as? UINavigationBar
    }

    private var bottomBarItemsContainer: UIView? {
        if #available(iOS 26, *) {
            view.subviews.first?.subviews.last?.subviews.first
        } else {
            view.subviews.first?.subviews.last { $0 is UIToolbar }
        }
    }

    private var pageScrollView: UIScrollView? {
        view.firstScrollView()
    }

    private var captionView: UIView {
        captionHostingController.view
    }
    
    override var overrideUserInterfaceStyle: UIUserInterfaceStyle {
        get { .dark }
        set { }
    }
    
    init(context: TimelineMediaPreviewViewModel.Context) {
        self.context = context
        
        headerHostingController = UIHostingController(rootView: HeaderView(context: context))
        headerHostingController.view.backgroundColor = .clear
        headerHostingController.sizingOptions = .intrinsicContentSize
        detailsButtonHostingController = UIHostingController(rootView: DetailsButton(context: context))
        detailsButtonHostingController.view.backgroundColor = .clear
        detailsButtonHostingController.sizingOptions = .intrinsicContentSize
        captionHostingController = UIHostingController(rootView: CaptionView(context: context))
        captionHostingController.view.backgroundColor = .clear
        captionHostingController.sizingOptions = .intrinsicContentSize
        downloadIndicatorHostingController = UIHostingController(rootView: DownloadIndicatorView(context: context))
        downloadIndicatorHostingController.view.backgroundColor = .clear
        downloadIndicatorHostingController.sizingOptions = .intrinsicContentSize
        
        super.init(nibName: nil, bundle: nil)
        
        view.addSubview(captionView)
        // Constraints added later as the toolbar isn't available yet.
        
        view.addSubview(downloadIndicatorHostingController.view)
        downloadIndicatorHostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            downloadIndicatorHostingController.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            downloadIndicatorHostingController.view.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        
        // Observation of currentPreviewItem doesn't work, so use the index instead.
        publisher(for: \.currentPreviewItemIndex)
            .sink { [weak self] _ in
                // This isn't removing duplicates which may try to download and/or write to disk concurrently????
                self?.loadCurrentItem()
            }
            .store(in: &cancellables)
        
        context.viewState.dataSource.previewItemsPaginationPublisher
            .sink { [weak self] in
                self?.handleUpdatedItems()
            }
            .store(in: &cancellables)
        
        context.viewState.previewControllerDriver
            .sink { [weak self] action in
                switch action {
                case .itemLoaded(let itemID):
                    self?.handleFileLoaded(itemID: itemID)
                case .showItemDetails(let mediaItem):
                    self?.presentMediaDetails(for: mediaItem)
                case .exportFile(let file):
                    self?.exportFile(file)
                case .authorizationRequired(let appMediator):
                    self?.presentAuthorizationRequiredAlert(appMediator: appMediator)
                case .dismissDetailsSheet:
                    self?.dismiss(animated: true)
                }
            }
            .store(in: &cancellables)
        
        dataSource = context.viewState.dataSource
        currentPreviewItemIndex = context.viewState.dataSource.initialItemIndex
    }
    
    @available(*, unavailable) required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    // MARK: Layout
    
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        
        if let bottomBarItemsContainer {
            // Using the toolbar's visibility doesn't work so check its frame.
            captionView.isHidden = if #available(iOS 26, *) {
                navigationBar?.topItem?.leftBarButtonItem?.frame(in: view) == nil
            } else {
                bottomBarItemsContainer.frame.minY >= view.frame.maxY
            }
            
            if captionView.constraints.isEmpty {
                captionHostingController.view.translatesAutoresizingMaskIntoConstraints = false
                
                let bottomConstraint = if #available(iOS 26, *) {
                    captionView.bottomAnchor.constraint(equalTo: bottomBarItemsContainer.safeAreaLayoutGuide.bottomAnchor, constant: -50)
                } else {
                    captionView.bottomAnchor.constraint(equalTo: bottomBarItemsContainer.topAnchor)
                }
                
                NSLayoutConstraint.activate([
                    bottomConstraint,
                    captionView.leadingAnchor.constraint(equalTo: bottomBarItemsContainer.leadingAnchor),
                    captionView.trailingAnchor.constraint(equalTo: bottomBarItemsContainer.trailingAnchor)
                ])
            }
        }
        
        navigationBar?.topItem?.titleView = headerHostingController.view
        
        updateBarButtons()
        
        // Ridiculous hack to undo the controller's attempt to replace our info button with the list button.
        if barButtonTimer == nil {
            barButtonTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.updateBarButtons()
            }
        }
    }
    
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        barButtonTimer?.invalidate()
        barButtonTimer = nil
    }

    override func present(_ viewControllerToPresent: UIViewController,
                          animated flag: Bool,
                          completion: (() -> Void)? = nil) {
        if isCurrentItemPrivacyControlled,
           Self.isBlockedPrivacyExportViewController(viewControllerToPresent) {
            MXLog.info("Suppressing system export presentation for privacy-controlled media preview")
            completion?()
            return
        }
        super.present(viewControllerToPresent, animated: flag, completion: completion)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if isCurrentItemPrivacyControlled, Self.isBlockedPrivacySelector(action) {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }
    
    private func updateBarButtons() {
        applyPrivacyChromePolicy(isPrivacyControlled: isCurrentItemPrivacyControlled,
                                 navigationBar: navigationBar,
                                 additionalNavigationItems: childNavigationItems,
                                 bottomBarContainer: bottomBarItemsContainer,
                                 toolbars: discoveredToolbars)
    }

    func applyPrivacyChromePolicy(isPrivacyControlled: Bool,
                                  navigationBar: UINavigationBar?,
                                  additionalNavigationItems: [UINavigationItem] = [],
                                  bottomBarContainer: UIView?,
                                  toolbars: [UIToolbar] = []) {
        if let topItem = navigationBar?.topItem,
           topItem.leftBarButtonItem?.customView == nil {
            let button = UIBarButtonItem(customView: detailsButtonHostingController.view)
            topItem.leftBarButtonItem = button
        }

        if isPrivacyControlled {
            suppressPrivacyChrome(navigationItems: uniqueNavigationItems(topItem: navigationBar?.topItem,
                                                                         additionalItems: additionalNavigationItems),
                                  bottomBarContainer: bottomBarContainer,
                                  toolbars: toolbars)
        } else {
            restoreSuppressedChrome(bottomBarContainer: bottomBarContainer)
        }
    }

    private func uniqueNavigationItems(topItem: UINavigationItem?,
                                       additionalItems: [UINavigationItem]) -> [UINavigationItem] {
        var navigationItems = [UINavigationItem]()
        if let topItem {
            navigationItems.append(topItem)
        }
        for item in additionalItems where !navigationItems.contains(where: { $0 === item }) {
            navigationItems.append(item)
        }
        return navigationItems
    }

    private func suppressPrivacyChrome(navigationItems: [UINavigationItem],
                                       bottomBarContainer: UIView?,
                                       toolbars: [UIToolbar]) {
        if let bottomBarContainer {
            bottomBarContainer.isHidden = true
            bottomBarContainer.alpha = 0
            bottomBarContainer.isUserInteractionEnabled = false
            didSuppressBottomBar = true
        }

        for toolbar in toolbars {
            toolbar.isHidden = true
            toolbar.alpha = 0
            toolbar.isUserInteractionEnabled = false
            suppressedToolbars.add(toolbar)
            suppressBarButtonItems(toolbar.items ?? [])
        }

        suppressBarButtonItems(toolbarItems ?? [])
        suppressBarButtonItems(children.flatMap { $0.toolbarItems ?? [] })

        for navigationItem in navigationItems {
            suppressNavigationItemExportButtons(in: navigationItem)
        }
    }

    private func suppressNavigationItemExportButtons(in navigationItem: UINavigationItem) {
        let detailsView = detailsButtonHostingController.view
        let items = Self.allBarButtonItems(in: navigationItem)
        let hasRecognizedDismissButton = items.contains(where: Self.isDismissBarButtonItem)
        for item in items {
            let shouldSuppress = Self.isShareOrExportBarButtonItem(item, customDetailsView: detailsView)
                || (hasRecognizedDismissButton && item.customView !== detailsView && !Self.isDismissBarButtonItem(item))
            if shouldSuppress {
                suppressBarButtonItem(item)
            }
        }
    }

    private func restoreSuppressedChrome(bottomBarContainer: UIView?) {
        if didSuppressBottomBar {
            bottomBarContainer?.isHidden = false
            bottomBarContainer?.alpha = 1
            bottomBarContainer?.isUserInteractionEnabled = true
            didSuppressBottomBar = false
        }

        for toolbar in suppressedToolbars.allObjects {
            toolbar.isHidden = false
            toolbar.alpha = 1
            toolbar.isUserInteractionEnabled = true
        }
        suppressedToolbars.removeAllObjects()

        for item in suppressedBarButtonItems.allObjects {
            item.isHidden = false
            item.isEnabled = true
        }
        suppressedBarButtonItems.removeAllObjects()
    }

    private func suppressBarButtonItems(_ items: [UIBarButtonItem]) {
        for item in items {
            suppressBarButtonItem(item)
        }
    }

    private func suppressBarButtonItem(_ item: UIBarButtonItem) {
        item.isHidden = true
        item.isEnabled = false
        suppressedBarButtonItems.add(item)
    }

    private var childNavigationItems: [UINavigationItem] {
        children.compactMap { ($0 as? UINavigationController)?.topViewController?.navigationItem }
    }

    private var discoveredToolbars: [UIToolbar] {
        var toolbars = [UIToolbar]()
        if let toolbar = bottomBarItemsContainer as? UIToolbar {
            toolbars.append(toolbar)
        }
        for child in children {
            if let navigationController = child as? UINavigationController,
               let toolbar = navigationController.toolbar,
               !toolbars.contains(where: { $0 === toolbar }) {
                toolbars.append(toolbar)
            }
        }
        for subview in view.subviews.first?.subviews ?? [] {
            if let toolbar = subview as? UIToolbar,
               !toolbars.contains(where: { $0 === toolbar }) {
                toolbars.append(toolbar)
            }
        }
        return toolbars
    }

    static func isBlockedPrivacyExportViewController(_ viewController: UIViewController) -> Bool {
        if viewController is UIActivityViewController || viewController is UIDocumentPickerViewController {
            return true
        }
        if let navigationController = viewController as? UINavigationController,
           let rootViewController = navigationController.viewControllers.first {
            return isBlockedPrivacyExportViewController(rootViewController)
        }
        return false
    }

    static func isBlockedPrivacySelector(_ action: Selector) -> Bool {
        let name = NSStringFromSelector(action).lowercased()
        return name == "copy:"
            || name == "cut:"
            || name.contains("share")
            || name.contains("export")
            || name.contains("print")
            || name.contains("save")
    }

    static func isDismissBarButtonItem(_ item: UIBarButtonItem) -> Bool {
        if item.style == .done {
            return true
        }
        if let actionName = item.action.map(NSStringFromSelector)?.lowercased(),
           actionName.contains("done") || actionName.contains("dismiss") || actionName.contains("close") {
            return true
        }
        if let primaryIdentifier = item.primaryAction?.identifier.rawValue.lowercased(),
           primaryIdentifier.contains("done") || primaryIdentifier.contains("dismiss") || primaryIdentifier.contains("close") {
            return true
        }
        if let identifier = item.accessibilityIdentifier?.lowercased(),
           identifier.contains("done") || identifier.contains("dismiss") || identifier.contains("close") {
            return true
        }
        if let title = item.title,
           title == L10n.actionDone || title == L10n.actionClose || title == "Done" || title == "Close" {
            return true
        }
        return false
    }

    static func isShareOrExportBarButtonItem(_ item: UIBarButtonItem, customDetailsView: UIView? = nil) -> Bool {
        if let customDetailsView, item.customView === customDetailsView {
            return false
        }
        if isDismissBarButtonItem(item) {
            return false
        }
        if item.menu != nil {
            return true
        }
        let blockedKeywords = ["action", "share", "activity", "export", "markup", "print", "save", "copy"]
        let metadata = [
            item.action.map(NSStringFromSelector)?.lowercased(),
            item.primaryAction?.identifier.rawValue.lowercased(),
            item.accessibilityIdentifier?.lowercased(),
            item.accessibilityLabel?.lowercased()
        ]
        return metadata.contains { value in
            guard let value else { return false }
            return blockedKeywords.contains { value.contains($0) }
        }
    }

    private static func allBarButtonItems(in navigationItem: UINavigationItem) -> [UIBarButtonItem] {
        var items = [UIBarButtonItem]()
        items.append(contentsOf: navigationItem.leftBarButtonItems ?? [])
        items.append(contentsOf: navigationItem.rightBarButtonItems ?? [])
        items.append(contentsOf: navigationItem.leadingItemGroups.flatMap(\.barButtonItems))
        items.append(contentsOf: navigationItem.centerItemGroups.flatMap(\.barButtonItems))
        items.append(contentsOf: navigationItem.trailingItemGroups.flatMap(\.barButtonItems))
        return items
    }
    
    // MARK: Item loading
    
    private func loadCurrentItem() {
        headerHostingController.view.sizeToFit() // Resizing isn't automatic in the toolbar 😒
        
        if let previewItem = currentPreviewItem as? TimelineMediaPreviewItem.Media {
            context.send(viewAction: .updateCurrentItem(.media(previewItem)))
        } else if let loadingItem = currentPreviewItem as? TimelineMediaPreviewItem.Loading {
            switch loadingItem.state {
            case .paginating:
                context.send(viewAction: .updateCurrentItem(.loading(loadingItem)))
            case .timelineStart:
                Task { await returnToIndex(context.viewState.dataSource.firstPreviewItemIndex) }
            case .timelineEnd:
                Task { await returnToIndex(context.viewState.dataSource.lastPreviewItemIndex) }
            }
        } else {
            MXLog.error("Unexpected preview item type: \(type(of: currentPreviewItem))")
        }
        updateBarButtons()
    }
    
    private func returnToIndex(_ index: Int) async {
        // Sleep to fix a bug where the update didn't take effect when the swipe velocity was slow.
        try? await Task.sleep(for: .seconds(0.1))
        
        currentPreviewItemIndex = index
        context.send(viewAction: .timelineEndReached)
    }
    
    private func handleUpdatedItems() {
        if currentPreviewItem is TimelineMediaPreviewItem.Loading {
            let dataSource = context.viewState.dataSource
            if dataSource.previewController(self, previewItemAt: currentPreviewItemIndex) is TimelineMediaPreviewItem.Media {
                refreshCurrentPreviewItem() // This will trigger loadCurrentItem automatically.
            }
        }
    }
    
    private func handleFileLoaded(itemID: TimelineItemIdentifier.EventOrTransactionID) {
        guard (currentPreviewItem as? TimelineMediaPreviewItem.Media)?.id == itemID else { return }
        
        // There's a bug where refreshCurrentPreviewItem completely breaks the QLPreviewController
        // if it's called whilst swiping between items. So don't let that happen.
        if let scrollView = pageScrollView, scrollView.isDragging || scrollView.isDecelerating {
            return
        }
        
        refreshCurrentPreviewItem()
    }
    
    // MARK: - Actions
    
    private func presentMediaDetails(for mediaItem: TimelineMediaPreviewItem.Media) {
        let safeArea = view.safeAreaInsets.bottom
        let sheetHeightBinding = Binding { safeArea } set: { [weak self] newValue, _ in
            self?.detailsHostingController?.sheetPresentationController?.detents = [.height(newValue + safeArea)]
        }
        
        let hostingController = UIHostingController(rootView: TimelineMediaPreviewDetailsView(item: mediaItem,
                                                                                              context: context,
                                                                                              sheetHeight: sheetHeightBinding))
        hostingController.view.backgroundColor = .compound.bgCanvasDefault
        hostingController.overrideUserInterfaceStyle = .dark
        hostingController.sheetPresentationController?.detents = [.height(safeArea)]
        hostingController.sheetPresentationController?.prefersGrabberVisible = true
        
        present(hostingController, animated: true)
        
        detailsHostingController = hostingController
    }
    
    private func exportFile(_ file: TimelineMediaPreviewFileExportPicker.File) {
        guard !isCurrentItemPrivacyControlled else { return }
        let hostingController = UIHostingController(rootView: TimelineMediaPreviewFileExportPicker(file: file))
        present(hostingController, animated: true)
    }
    
    private func presentAuthorizationRequiredAlert(appMediator: AppMediatorProtocol) {
        let alertController = UIAlertController(title: L10n.dialogPermissionPhotoLibraryTitleIos(InfoPlistReader.main.bundleDisplayName),
                                                message: nil,
                                                preferredStyle: .alert)
        alertController.addAction(.init(title: L10n.commonSettings, style: .default) { _ in appMediator.openAppSettings() })
        alertController.addAction(.init(title: L10n.actionCancel, style: .cancel))
        
        present(alertController, animated: true)
    }
}

// MARK: - Subviews

private struct HeaderView: View {
    @ObservedObject var context: TimelineMediaPreviewViewModel.Context
    private var currentItem: TimelineMediaPreviewItem {
        context.viewState.currentItem
    }
    
    var body: some View {
        switch currentItem {
        case .media(let mediaItem):
            VStack(spacing: 0) {
                Text(mediaItem.sender.displayName ?? mediaItem.sender.id)
                    .font(.compound.bodySMSemibold)
                    .foregroundStyle(.compound.textPrimary)
                Text(mediaItem.timestamp.formatted(date: .abbreviated, time: .omitted))
                    .font(.compound.bodyXS)
                    .foregroundStyle(.compound.textPrimary)
                    .textCase(.uppercase)
            }
            .fixedSize(horizontal: true, vertical: false)
        case .loading:
            Text(L10n.commonLoadingMore)
                .font(.compound.bodySMSemibold)
                .foregroundStyle(.compound.textPrimary)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct DetailsButton: View {
    @ObservedObject var context: TimelineMediaPreviewViewModel.Context
    private var currentItem: TimelineMediaPreviewItem {
        context.viewState.currentItem
    }
    
    var isHidden: Bool {
        switch currentItem {
        case .media: false
        case .loading: true
        }
    }
    
    var body: some View {
        if case .media(let mediaItem) = currentItem {
            Button { context.send(viewAction: .showItemDetails(mediaItem)) } label: {
                CompoundIcon(\.info)
            }
        }
    }
}

private struct CaptionView: View {
    @ObservedObject var context: TimelineMediaPreviewViewModel.Context
    private var currentItem: TimelineMediaPreviewItem {
        context.viewState.currentItem
    }

    var body: some View {
        if case let .media(mediaItem) = currentItem, mediaItem.hasCaption {
            CaptionScrollView(mediaItem: mediaItem)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct CaptionScrollView: View {
    private let maxHeight: CGFloat = 120
    
    let mediaItem: TimelineMediaPreviewItem.Media
    
    @State private var shouldShowFade = false
    
    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                captionContent
                    .background {
                        GeometryReader { geometry in
                            DispatchQueue.main.async {
                                shouldShowFade = geometry.size.height > maxHeight
                            }
                            return Color.clear
                        }
                    }
            }
            .frame(maxHeight: maxHeight)
            .padding(16)
            
            if shouldShowFade {
                LinearGradient(stops: [.init(color: .clear, location: 0.0),
                                       .init(color: .black.opacity(0.5), location: 1.0)],
                               startPoint: .top,
                               endPoint: .bottom)
                    .frame(height: 40)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            BlurEffectView(style: .systemChromeMaterial)
                .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var captionContent: some View {
        let isCopyAllowed = !mediaItem.timelineItem.properties.isPrivacyControlled
        if let formattedCaption = mediaItem.formattedCaption {
            FormattedBodyText(attributedString: formattedCaption, isCopyAllowed: isCopyAllowed)
        } else if let caption = mediaItem.caption {
            FormattedBodyText(text: caption, isCopyAllowed: isCopyAllowed)
        }
    }
}

private struct DownloadIndicatorView: View {
    @ObservedObject var context: TimelineMediaPreviewViewModel.Context
    private var currentItem: TimelineMediaPreviewItem {
        context.viewState.currentItem
    }
    
    private var shouldShowDownloadIndicator: Bool {
        switch currentItem {
        case .media(let mediaItem): mediaItem.fileHandle == nil
        case .loading(.paginatingBackwards), .loading(.paginatingForwards): true
        case .loading: false
        }
    }
    
    var body: some View {
        if case let .media(mediaItem) = currentItem, mediaItem.downloadError != nil {
            VStack(spacing: 24) {
                CompoundIcon(\.errorSolid, size: .custom(48), relativeTo: .compound.headingLG)
                    .foregroundStyle(.compound.iconCriticalPrimary)
                    .padding(.vertical, 24.5)
                    .padding(.horizontal, 28.5)
                
                VStack(spacing: 2) {
                    Text(L10n.commonDownloadFailed)
                        .font(.compound.headingMDBold)
                        .foregroundStyle(.compound.textPrimary)
                        .multilineTextAlignment(.center)
                    Text(L10n.screenMediaBrowserDownloadErrorMessage)
                        .font(.compound.bodyMD)
                        .foregroundStyle(.compound.textPrimary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 40)
            .background(.compound.bgSubtlePrimary, in: RoundedRectangle(cornerRadius: 14))
        } else if shouldShowDownloadIndicator {
            ProgressView()
                .controlSize(.large)
                .tint(.compound.iconPrimary)
        }
    }
}

// MARK: - Helpers

private extension UIView {
    func firstScrollView() -> UIScrollView? {
        for view in subviews {
            if let scrollView = view as? UIScrollView ?? view.firstScrollView() {
                return scrollView
            }
        }
        return nil
    }
}

private extension UISheetPresentationController.Detent {
    static func height(_ height: CGFloat) -> UISheetPresentationController.Detent {
        .custom { _ in height }
    }
}
